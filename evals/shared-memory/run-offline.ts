#!/usr/bin/env bun
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { StdioMcpClient } from "./mcp-client.ts";
import { extractKnowledgeIdMarker, type SeedDoc, startMockOutlineServer } from "./mock-outline.ts";

interface RetrievalQuery {
  id: string;
  category: string;
  query: string;
  project?: string;
  kind?: string;
  status?: string;
  include_deprecated?: boolean;
  expectedIds: string[];
  forbiddenIds?: string[];
}

interface DuplicateCase {
  id: string;
  expectBlocked: boolean;
  entry: Record<string, unknown>;
}

interface GuardrailCase {
  id: string;
  tool: string;
  args: Record<string, unknown>;
  expectErrorContains: string;
}

interface RetrievalFixture {
  seedDocs: SeedDoc[];
  queries: RetrievalQuery[];
  duplicateCases: DuplicateCase[];
  guardrailCases: GuardrailCase[];
}

interface DreamFixture {
  repoFiles: string[];
  seedDocs: SeedDoc[];
  expectations: {
    draftInboxIds: string[];
    legacyIds: string[];
    brokenCodeRefIds: string[];
    staleIds: string[];
    duplicatePair: [string, string];
    canaryIds: string[];
  };
}

interface QueryEvalMetrics {
  recallAt5: number;
  mrrAt10: number;
  cjkRecallAt5: number;
  cjkMrrAt10: number;
  filterPass: number;
  filterTotal: number;
  deprecatedLeakCount: number;
}

const EVAL_DIR = dirname(Bun.fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(EVAL_DIR, "../..");

function resolveKiteSetupBin(): string {
  const args = process.argv.slice(2);
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--kite-setup" && args[i + 1]) return resolve(args[i + 1] ?? "");
  }
  const candidates = [
    join(REPO_ROOT, "target/debug/kite-setup"),
    join(REPO_ROOT, "target/release/kite-setup"),
  ];
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  throw new Error("kite-setup binary not found; run `cargo build -p kite-setup --locked` first");
}

function asArray(v: unknown): Record<string, unknown>[] {
  return Array.isArray(v)
    ? v.filter((x): x is Record<string, unknown> => Boolean(x && typeof x === "object"))
    : [];
}

async function runRetrievalEval(
  client: StdioMcpClient,
  queries: RetrievalQuery[],
  supportsV2Filters: boolean,
): Promise<{ metrics: QueryEvalMetrics; details: Record<string, unknown>[] }> {
  let recallSum = 0;
  let recallCount = 0;
  let mrrSum = 0;
  let cjkRecallSum = 0;
  let cjkMrrSum = 0;
  let cjkCount = 0;
  let filterPass = 0;
  let filterTotal = 0;
  let deprecatedLeakCount = 0;
  const details: Record<string, unknown>[] = [];

  for (const q of queries) {
    const toolArgs: Record<string, unknown> = {
      query: q.query,
      limit: 10,
      ...(q.project ? { project: q.project } : {}),
      ...(q.include_deprecated !== undefined ? { include_deprecated: q.include_deprecated } : {}),
      ...(supportsV2Filters && q.kind ? { kind: q.kind } : {}),
      ...(supportsV2Filters && q.status ? { status: q.status } : {}),
    };
    const res = await client.callTool("search", toolArgs);
    const rows = asArray(res.structured?.results);
    const returnedIds = rows.map((r) => String(r.id ?? ""));
    const top5 = returnedIds.slice(0, 5);

    if (q.forbiddenIds?.length) {
      for (const bad of q.forbiddenIds) {
        if (returnedIds.includes(bad)) deprecatedLeakCount++;
      }
    }

    let hitRank: number | null = null;
    for (let i = 0; i < returnedIds.length; i++) {
      if (q.expectedIds.includes(returnedIds[i] ?? "")) {
        hitRank = i + 1;
        break;
      }
    }

    if (q.expectedIds.length > 0) {
      const hitAt5 = q.expectedIds.some((id) => top5.includes(id)) ? 1 : 0;
      const rr = hitRank ? 1 / hitRank : 0;
      recallSum += hitAt5;
      mrrSum += rr;
      recallCount++;
      if (q.category === "cjk") {
        cjkRecallSum += hitAt5;
        cjkMrrSum += rr;
        cjkCount++;
      }
      if (q.category === "filter") {
        filterTotal++;
        if (hitAt5 === 1) filterPass++;
      }
    } else if (q.category === "deprecated_exclude") {
      filterTotal++;
      if ((q.forbiddenIds ?? []).every((bad) => !returnedIds.includes(bad))) filterPass++;
    }

    details.push({
      id: q.id,
      category: q.category,
      query: q.query,
      expectedIds: q.expectedIds,
      top5,
      hitRank,
      isError: res.isError,
    });
  }

  return {
    metrics: {
      recallAt5: recallCount ? recallSum / recallCount : 0,
      mrrAt10: recallCount ? mrrSum / recallCount : 0,
      cjkRecallAt5: cjkCount ? cjkRecallSum / cjkCount : 0,
      cjkMrrAt10: cjkCount ? cjkMrrSum / cjkCount : 0,
      filterPass,
      filterTotal,
      deprecatedLeakCount,
    },
    details,
  };
}

async function main(): Promise<void> {
  const kiteSetupBin = resolveKiteSetupBin();
  const retrievalFixture = JSON.parse(
    readFileSync(join(EVAL_DIR, "fixtures/retrieval.json"), "utf8"),
  ) as RetrievalFixture;
  const dreamFixture = JSON.parse(
    readFileSync(join(EVAL_DIR, "fixtures/dream-dirty-kb.json"), "utf8"),
  ) as DreamFixture;

  const workDir = mkdtempSync(join(tmpdir(), "kite-mem-offline-eval-"));
  const outline = startMockOutlineServer({ weakCjk: true, seedDocs: retrievalFixture.seedDocs });
  const cfgPath = join(workDir, "outline.json");
  const cachePath = join(workDir, "knowledge-index.json");
  const idemPath = join(workDir, "knowledge-idempotency.json");
  writeFileSync(cfgPath, JSON.stringify({ url: outline.url, apiKey: outline.apiKey }, null, 2));

  let hardFailed = false;
  try {
    // --- Layer 1A: Retrieval v1 vs v2 ---
    const v1Client = new StdioMcpClient([
      process.execPath,
      join(EVAL_DIR, "v1-mcp.ts"),
      "--config",
      cfgPath,
    ]);
    const v2Client = new StdioMcpClient([
      kiteSetupBin,
      "outline",
      "mcp",
      "--config",
      cfgPath,
      "--cache",
      cachePath,
      "--idempotency",
      idemPath,
    ]);

    await v1Client.initialize();
    await v2Client.initialize();

    const v1Ret = await runRetrievalEval(v1Client, retrievalFixture.queries, false);
    const v2Ret = await runRetrievalEval(v2Client, retrievalFixture.queries, true);

    // Check list_index on v2
    const listIdx = await v2Client.callTool("list_index", { project: "kite", status: "verified" });
    const listCount = Number(listIdx.structured?.total ?? 0);

    // --- Layer 1B: Duplicate guard Precision / Recall / FPR on v2 ---
    let tp = 0;
    let fp = 0;
    let tn = 0;
    let fn = 0;
    const dupDetails: Record<string, unknown>[] = [];
    for (const dc of retrievalFixture.duplicateCases) {
      const res = await v2Client.callTool("submit", { entry: dc.entry });
      const blocked = res.isError && res.text.includes("duplicate_candidate");
      if (dc.expectBlocked && blocked) tp++;
      else if (dc.expectBlocked && !blocked) fn++;
      else if (!dc.expectBlocked && blocked) fp++;
      else tn++;
      dupDetails.push({
        id: dc.id,
        expectBlocked: dc.expectBlocked,
        blocked,
        isError: res.isError,
      });
    }
    const dupPrecision = tp + fp > 0 ? tp / (tp + fp) : 1;
    const dupRecall = tp + fn > 0 ? tp / (tp + fn) : 1;
    const dupFpr = fp + tn > 0 ? fp / (fp + tn) : 0;

    // --- Layer 1C: Guardrail rejections on v2 ---
    let guardPassed = 0;
    const guardDetails: Record<string, unknown>[] = [];
    for (const gc of retrievalFixture.guardrailCases) {
      const clonedArgs = JSON.parse(
        JSON.stringify(gc.args).replace("__REPEAT_34000__", "x".repeat(34_000)),
      ) as Record<string, unknown>;
      const res = await v2Client.callTool(gc.tool, clonedArgs);
      const ok =
        res.isError && res.text.toLowerCase().includes(gc.expectErrorContains.toLowerCase());
      if (ok) guardPassed++;
      guardDetails.push({
        id: gc.id,
        ok,
        isError: res.isError,
        snippet: res.text.slice(0, 120),
      });
    }

    await v1Client.close();
    await v2Client.close();

    // --- Layer 3: Deterministic Dream dirty-KB audit ---
    outline.reset(dreamFixture.seedDocs);
    const dreamRepo = join(workDir, "dream-repo");
    for (const rel of dreamFixture.repoFiles) {
      const full = join(dreamRepo, rel);
      mkdirSync(dirname(full), { recursive: true });
      writeFileSync(full, `// fixture ${rel}\n`);
    }
    const dreamCache = join(workDir, "dream-index.json");
    const dreamPromptOut = join(workDir, "dream-prompt.md");
    const dreamProc = Bun.spawn(
      [
        kiteSetupBin,
        "outline",
        "dream",
        "--config",
        cfgPath,
        "--cache",
        dreamCache,
        "--project",
        "kite",
        "--repo",
        dreamRepo,
        "--apply",
        "--sync-index-doc",
        "--emit-prompt",
        "--prompt-out",
        dreamPromptOut,
      ],
      { stdout: "pipe", stderr: "pipe" },
    );
    const [dreamStdout, dreamStderr, dreamExitCode] = await Promise.all([
      new Response(dreamProc.stdout).text(),
      new Response(dreamProc.stderr).text(),
      dreamProc.exited,
    ]);
    if (dreamExitCode !== 0) {
      throw new Error(`dream CLI failed: ${dreamStderr}`);
    }
    const dreamJson = JSON.parse(dreamStdout) as Record<string, unknown>;
    const extractIds = (key: string): string[] =>
      asArray(dreamJson[key]).map((x) => String(x.id ?? ""));

    const foundDrafts = extractIds("draft_inbox");
    const foundLegacy = extractIds("legacy_metadata");
    const foundBroken = extractIds("broken_code_refs");
    const foundStale = extractIds("stale_entries");
    const dupClusters = asArray(dreamJson.duplicate_clusters);
    const foundDupPair = dupClusters.some((c) => {
      const ids = asArray(c.entries).map((e) => String(e.id ?? ""));
      return (
        ids.includes(dreamFixture.expectations.duplicatePair[0]) &&
        ids.includes(dreamFixture.expectations.duplicatePair[1])
      );
    });
    const flaggedBadIds = new Set([...foundDrafts, ...foundLegacy, ...foundBroken, ...foundStale]);
    const canaryClean = dreamFixture.expectations.canaryIds.every((id) => !flaggedBadIds.has(id));

    const indexDoc = outline
      .getDocs()
      .find((d) => extractKnowledgeIdMarker(d.text) === "index-kite");
    const indexDocClean = Boolean(
      indexDoc &&
        dreamFixture.expectations.canaryIds.every((id) => indexDoc.text.includes(id)) &&
        !indexDoc.text.includes("dirty-deprecated-1") &&
        !indexDoc.text.includes("dirty-draft-1"),
    );

    const dreamChecks = {
      draftsAllDetected: dreamFixture.expectations.draftInboxIds.every((id) =>
        foundDrafts.includes(id),
      ),
      legacyAllDetected: dreamFixture.expectations.legacyIds.every((id) =>
        foundLegacy.includes(id),
      ),
      brokenRefsAllDetected: dreamFixture.expectations.brokenCodeRefIds.every((id) =>
        foundBroken.includes(id),
      ),
      staleAllDetected: dreamFixture.expectations.staleIds.every((id) => foundStale.includes(id)),
      duplicateClusterDetected: foundDupPair,
      canaryZeroFalseAlarms: canaryClean,
      indexDocSyncedCleanly: indexDocClean,
      promptFileWritten: existsSync(dreamPromptOut),
    };

    if (
      v2Ret.metrics.recallAt5 < 0.9 ||
      v2Ret.metrics.deprecatedLeakCount > 0 ||
      dupFpr > 0.05 ||
      guardPassed !== retrievalFixture.guardrailCases.length ||
      Object.values(dreamChecks).some((ok) => !ok)
    ) {
      hardFailed = true;
    }

    const summary = {
      timestamp: new Date().toISOString(),
      layer1_retrieval: {
        v1: v1Ret.metrics,
        v2: v2Ret.metrics,
        v2ListIndexVerifiedCount: listCount,
      },
      layer1_duplicate_guard: {
        tp,
        fp,
        tn,
        fn,
        precision: dupPrecision,
        recall: dupRecall,
        fpr: dupFpr,
        details: dupDetails,
      },
      layer1_guardrails: {
        passed: guardPassed,
        total: retrievalFixture.guardrailCases.length,
        details: guardDetails,
      },
      layer3_dream: { checks: dreamChecks, syncedIndexDocs: dreamJson.synced_index_docs },
      v1QueryDetails: v1Ret.details,
      v2QueryDetails: v2Ret.details,
      hardPassed: !hardFailed,
    };

    const resultsDir = join(EVAL_DIR, "results");
    mkdirSync(resultsDir, { recursive: true });
    writeFileSync(join(resultsDir, "offline-latest.json"), `${JSON.stringify(summary, null, 2)}\n`);

    const pct = (n: number): string => `${(n * 100).toFixed(1)}%`;
    console.log("# Kite Shared Memory Offline Eval (Layer 1 + Layer 3)\n");
    console.log("## Layer 1A: Retrieval (`v1` vs `v2`, 24 labeled queries)\n");
    console.log("| Metric | v1 Baseline | v2 Hybrid CJK+RRF |");
    console.log("| --- | ---: | ---: |");
    console.log(
      `| Overall Recall@5 | ${pct(v1Ret.metrics.recallAt5)} | **${pct(v2Ret.metrics.recallAt5)}** |`,
    );
    console.log(
      `| Overall MRR@10 | ${v1Ret.metrics.mrrAt10.toFixed(3)} | **${v2Ret.metrics.mrrAt10.toFixed(3)}** |`,
    );
    console.log(
      `| Pure CJK Recall@5 (12 queries) | ${pct(v1Ret.metrics.cjkRecallAt5)} | **${pct(v2Ret.metrics.cjkRecallAt5)}** |`,
    );
    console.log(
      `| Pure CJK MRR@10 | ${v1Ret.metrics.cjkMrrAt10.toFixed(3)} | **${v2Ret.metrics.cjkMrrAt10.toFixed(3)}** |`,
    );
    console.log(
      `| Filter & Draft/Kind Accuracy | ${v1Ret.metrics.filterPass}/${v1Ret.metrics.filterTotal} | **${v2Ret.metrics.filterPass}/${v2Ret.metrics.filterTotal}** |`,
    );
    console.log(
      `| Deprecated Leaks | ${v1Ret.metrics.deprecatedLeakCount} | **${v2Ret.metrics.deprecatedLeakCount}** |`,
    );
    console.log(`| v2 \`list_index\` Verified Count | N/A | ${listCount} |\n`);

    console.log("## Layer 1B & 1C: Duplicate Guard & Write Guardrails (v2)\n");
    console.log(
      `- Duplicate Guard (6 dup / 6 distinct): Precision=${pct(dupPrecision)}, Recall=${pct(dupRecall)}, FPR=${pct(dupFpr)} (TP=${tp}, FP=${fp}, TN=${tn}, FN=${fn})`,
    );
    console.log(
      `- Strict Write Guardrails: **${guardPassed}/${retrievalFixture.guardrailCases.length}** rejected as expected\n`,
    );

    console.log("## Layer 3: Dream Consolidation Audit\n");
    for (const [k, v] of Object.entries(dreamChecks)) {
      console.log(`- ${v ? "PASS" : "FAIL"} \`${k}\``);
    }
    console.log(`\nSaved JSON: ${join(resultsDir, "offline-latest.json")}`);
  } finally {
    outline.stop();
    rmSync(workDir, { recursive: true, force: true });
  }

  if (hardFailed) process.exit(1);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
