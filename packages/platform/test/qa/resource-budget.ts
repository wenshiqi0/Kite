/** Kernel verification on a unique transient slice and disposable native child. */
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { check, object, parse } from "@kite/protocol";
import { run } from "@kite/runtime";
import {
  attachScope,
  busArgs,
  diagnoseScopeOom,
  prepareMemoryLimit,
  proc,
  readScopeOomKills,
  reclaimableMemory,
  scopeName,
} from "../../src/index";

const cacheRoot = join(homedir(), ".cache");
mkdirSync(cacheRoot, { recursive: true });
const unit = `kitequotaqa${crypto.randomUUID().replaceAll("-", "").slice(0, 12)}.slice`,
  limit = 256 * 1024 * 1024,
  residentLimit = 64 * 1024 * 1024,
  root = mkdtempSync(join(cacheRoot, "kite-memory-probe-"));
const helper = resolve(process.env.CARGO_TARGET_DIR || "target", "debug/examples/resource_probe");
const child = Bun.spawn([helper, join(root, "cache")], {
  stdin: "pipe",
  stdout: "pipe",
  stderr: "inherit",
  detached: true,
});
let scope = "",
  oomScope = "",
  sigkillScope = "";
let oomParent: Bun.Subprocess<"pipe", "pipe", "inherit"> | undefined;
let sigkillSibling: Bun.Subprocess<"ignore", "ignore", "inherit"> | undefined;
const call = (...args: string[]) => run(["systemctl", "--user", ...args]);
const showUnit = async (target: string): Promise<Record<string, string>> => {
  const result = await run(
    [
      "systemctl",
      "--user",
      "show",
      target,
      "-p",
      "LoadState",
      "-p",
      "ActiveState",
      "-p",
      "SubState",
      "-p",
      "Result",
      "-p",
      "OOMPolicy",
      "-p",
      "Delegate",
      "-p",
      "ControlGroup",
    ],
    { allowFailure: true },
  );
  return Object.fromEntries(
    result.stdout
      .toString()
      .trim()
      .split("\n")
      .filter((s) => s.includes("="))
      .map((s) => {
        const at = s.indexOf("=");
        return [s.slice(0, at), s.slice(at + 1)];
      }),
  );
};
const readEvents = (dir: string): Record<string, number> =>
  Object.fromEntries(
    readFileSync(`${dir}/memory.events`, "utf8")
      .trim()
      .split("\n")
      .map((s) => {
        const [k, v] = s.split(" ");
        return [k, Number(v)];
      }),
  );
try {
  const reader = child.stdout.getReader();
  let buffered = "";
  const line = async (stage: string) => {
    while (!buffered.includes("\n")) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const value = await Promise.race([
        reader.read(),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error("owned allocation peer timed out")), 10_000);
        }),
      ]).finally(() => clearTimeout(timer));
      check(!value.done, `owned allocation peer exited during ${stage}`);
      buffered += Buffer.from(value.value).toString();
    }
    const end = buffered.indexOf("\n"),
      result = buffered.slice(0, end);
    buffered = buffered.slice(end + 1);
    return result;
  };
  check((await line("startup")) === "ready", "owned allocation peer unavailable");
  const fact = proc(child.pid);
  scope = scopeName("hc:qa", child.pid, fact.started);
  await call(
    "set-property",
    "--runtime",
    unit,
    "MemoryAccounting=yes",
    `MemoryMax=${limit}`,
    `MemoryHigh=${limit}`,
    "MemorySwapMax=0",
  );
  await call("start", unit);
  await attachScope(scope, [fact], true, unit);
  const cgroup = proc(child.pid).cgroup;
  check(
    cgroup.includes(`/${unit}/`) && cgroup.endsWith(`/${scope}`),
    "owned process adoption failed",
  );
  const lateChild = Bun.spawn(["sleep", "30"], { stdout: "ignore", stderr: "inherit" });
  try {
    await attachScope(scope, [proc(lateChild.pid)], true, unit);
    check(proc(lateChild.pid).cgroup === cgroup, "late Core process adoption failed");
  } finally {
    lateChild.kill();
    await lateChild.exited;
  }
  const parent = `/sys/fs/cgroup${cgroup.slice(0, cgroup.lastIndexOf("/"))}`;
  check(
    readFileSync(`${parent}/memory.max`, "utf8").trim() === String(limit),
    "kernel memory limit differs",
  );
  const memory = () => {
    const stats = Object.fromEntries(
      readFileSync(`${parent}/memory.stat`, "utf8")
        .trim()
        .split("\n")
        .map((s) => {
          const [key, value] = s.split(" ");
          return [key, Number(value)];
        }),
    );
    const current = Number(readFileSync(`${parent}/memory.current`, "utf8")),
      cache = reclaimableMemory(current, stats);
    return { current, cache, resident: current - cache };
  };
  child.stdin.write("cache\n");
  check((await line("cache")) === "cached", "owned cache fixture failed");
  const cached = memory();
  check(
    cached.current > residentLimit && cached.resident < residentLimit / 2,
    "file cache was charged as resident memory",
  );
  await prepareMemoryLimit(parent, residentLimit);
  await call(
    "set-property",
    "--runtime",
    unit,
    `MemoryMax=${residentLimit}`,
    `MemoryHigh=${residentLimit}`,
  );
  check(
    readFileSync(`${parent}/memory.max`, "utf8").trim() === String(residentLimit),
    "safe cache-backed shrink did not reach the kernel",
  );
  child.stdin.write("resident\n");
  check(
    (await line("resident")) === "resident",
    "cache prevented a resident allocation within budget",
  );
  const allocated = memory();
  check(
    allocated.resident >= 32 * 1024 * 1024 && allocated.resident <= residentLimit,
    "resident allocation was not charged to the real budget",
  );
  child.stdin.write("oom\n");
  child.stdin.end();
  const timeout = setTimeout(() => child.kill("SIGKILL"), 8000);
  const code = await child.exited;
  clearTimeout(timeout);
  reader.releaseLock();
  const events = readEvents(parent);
  check(
    code !== 0 && (events.oom_kill ?? 0) > 0,
    "disposable allocation was not bounded by the kernel",
  );
  const sliceOomBefore = events.oom_kill ?? 0;

  // Verify Enhancement 1 cold-start OOM diagnosis on Stage 1's dead OOM scope.
  await Bun.sleep(300);
  const stage1Diag = await diagnoseScopeOom(
    {
      budget_unit: scope,
      slice_oom_kills: 0,
      scope_oom_kills: 0,
      memory_limit_bytes: residentLimit,
    },
    { sliceDir: parent },
  );
  check(
    stage1Diag.oom_detected &&
      stage1Diag.source === "scope_journal" &&
      stage1Diag.memory_peak_bytes !== null &&
      stage1Diag.memory_peak_bytes > 0 &&
      stage1Diag.memory_limit_bytes === residentLimit,
    `Stage 1 cold-start OOM diagnosis failed: ${JSON.stringify(stage1Diag)}`,
  );

  // Start a non-OOM sibling scope BEFORE Stage 2's child OOM so the parent slice
  // oom_kill increments while this sibling is alive (false-positive guard check).
  sigkillSibling = Bun.spawn(["sleep", "60"], {
    stdin: "ignore",
    stdout: "ignore",
    stderr: "inherit",
    detached: true,
  });
  const sigkillFact = proc(sigkillSibling.pid);
  sigkillScope = scopeName("kite-harness-qa-sigkill", sigkillSibling.pid, sigkillFact.started);
  await attachScope(sigkillScope, [sigkillFact], false, unit);
  const sigkillStartedAtMs = Date.now();
  check(
    readScopeOomKills(sigkillScope, { sliceDir: parent }) === 0,
    "sibling scope started with non-zero oom_kill counter",
  );

  // Stage 2: non-Core scope (Delegate=no, OOMPolicy=continue) must isolate
  // child OOM kills without stopping the surviving parent or breaking cleanup.
  const survivorScript = [
    "echo ready",
    "while IFS= read -r cmd; do",
    '  case "$cmd" in',
    "    hog)",
    '      "$1" "$2" >/dev/null <<EOF',
    "oom",
    "EOF",
    '      echo "hog_rc=$?"',
    "      ;;",
    "    orphan)",
    "      sleep 60 </dev/null >/dev/null 2>&1 &",
    '      echo "orphan_pid=$!"',
    "      ;;",
    "    ping)",
    "      echo pong",
    "      ;;",
    "  esac",
    "done",
  ].join("\n");
  oomParent = Bun.spawn(["/bin/sh", "-c", survivorScript, "sh", helper, join(root, "oom-cache")], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    detached: true,
  });
  const oomReader = oomParent.stdout.getReader();
  let oomBuffered = "";
  const oomLine = async (stage: string) => {
    while (!oomBuffered.includes("\n")) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const value = await Promise.race([
        oomReader.read(),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error(`OOM survivor timed out at ${stage}`)), 10_000);
        }),
      ]).finally(() => clearTimeout(timer));
      check(!value.done, `OOM survivor exited prematurely during ${stage}`);
      oomBuffered += Buffer.from(value.value).toString();
    }
    const end = oomBuffered.indexOf("\n"),
      result = oomBuffered.slice(0, end);
    oomBuffered = oomBuffered.slice(end + 1);
    return result;
  };
  check((await oomLine("startup")) === "ready", "OOM survivor failed to start");
  const parentFact = proc(oomParent.pid);
  oomScope = scopeName("kite-harness-qa", oomParent.pid, parentFact.started);
  await attachScope(oomScope, [parentFact], false, unit);
  const oomScopeCgroup = proc(oomParent.pid).cgroup;
  check(
    oomScopeCgroup.includes(`/${unit}/`) && oomScopeCgroup.endsWith(`/${oomScope}`),
    "non-Core scope adoption failed",
  );
  const oomScopeInfoBefore = await showUnit(oomScope);
  check(oomScopeInfoBefore.Delegate === "no", "non-Core scope unexpectedly enabled Delegate");
  check(
    oomScopeInfoBefore.OOMPolicy === "continue",
    `expected OOMPolicy=continue on non-Core scope, got ${oomScopeInfoBefore.OOMPolicy}`,
  );
  const oomScopeDir = `/sys/fs/cgroup${oomScopeCgroup}`;
  check(
    readFileSync(`${oomScopeDir}/memory.oom.group`, "utf8").trim() === "0",
    "expected memory.oom.group=0 under OOMPolicy=continue",
  );
  check(
    readScopeOomKills(oomScope, { sliceDir: parent }) === 0,
    "non-Core scope started with non-zero oom_kill counter",
  );
  oomParent.stdin.write("hog\n");
  const hogReport = await oomLine("hog");
  check(hogReport === "hog_rc=137", `expected child OOM SIGKILL (137), got ${hogReport}`);
  await Bun.sleep(1500);
  check(oomParent.exitCode === null, "surviving parent exited after child OOM");
  oomParent.stdin.write("ping\n");
  check((await oomLine("ping")) === "pong", "surviving parent stopped responding after child OOM");
  const oomScopeInfoAfter = await showUnit(oomScope);
  check(
    oomScopeInfoAfter.ActiveState === "active" &&
      oomScopeInfoAfter.SubState === "running" &&
      oomScopeInfoAfter.Result === "success" &&
      proc(oomParent.pid).cgroup === oomScopeCgroup,
    "scope did not remain active and running after child OOM",
  );
  const liveScopeOomKills = readScopeOomKills(oomScope, { sliceDir: parent });
  const liveSiblingOomKills = readScopeOomKills(sigkillScope, { sliceDir: parent });
  check(
    liveScopeOomKills !== null && liveScopeOomKills >= 1 && liveSiblingOomKills === 0,
    `expected scope-only oom_kill isolation (target=${liveScopeOomKills}, sibling=${liveSiblingOomKills})`,
  );
  const scopeEvents = readEvents(oomScopeDir),
    sliceEventsAfter = readEvents(parent);
  check(
    (scopeEvents.oom_kill ?? 0) >= 1 && (scopeEvents.oom_group_kill ?? 0) === 0,
    "scope memory.events did not reflect isolated single-process OOM kill",
  );
  check(
    (sliceEventsAfter.oom_kill ?? 0) > sliceOomBefore,
    "parent slice hierarchical memory.events oom_kill did not increment",
  );

  // Stage 3: plain SIGKILL of sibling scope despite slice oom_kill delta >= 1 must NOT diagnose OOM.
  sigkillSibling.kill("SIGKILL");
  await sigkillSibling.exited;
  await Bun.sleep(300);
  const sigkillDiag = await diagnoseScopeOom(
    {
      budget_unit: sigkillScope,
      slice_oom_kills: sliceOomBefore,
      scope_oom_kills: 0,
      memory_limit_bytes: residentLimit,
      started_at_ms: sigkillStartedAtMs,
    },
    { sliceDir: parent },
  );
  check(
    !sigkillDiag.oom_detected &&
      sigkillDiag.source === "none" &&
      sigkillDiag.slice_oom_delta !== null &&
      sigkillDiag.slice_oom_delta >= 1,
    `sibling SIGKILL scope falsely diagnosed as OOM: ${JSON.stringify(sigkillDiag)}`,
  );

  oomParent.stdin.write("orphan\n");
  const orphanLine = await oomLine("orphan");
  const orphanPid = Number(orphanLine.replace(/^orphan_pid=/, ""));
  check(Number.isSafeInteger(orphanPid) && orphanPid > 1, `invalid orphan PID: ${orphanLine}`);
  const procsBeforeKill = readFileSync(`${oomScopeDir}/cgroup.procs`, "utf8").trim().split(/\s+/);
  check(
    procsBeforeKill.includes(String(oomParent.pid)) && procsBeforeKill.includes(String(orphanPid)),
    "orphan process was not tracked in OOMPolicy=continue scope",
  );
  oomReader.releaseLock();
  await run(busArgs("KillUnit", "ssi", oomScope, "all", 15));
  const killTimer = setTimeout(() => oomParent?.kill("SIGKILL"), 5000);
  await oomParent.exited;
  clearTimeout(killTimer);
  const orphanDeadline = Date.now() + 3000;
  let orphanDead = false;
  while (Date.now() < orphanDeadline) {
    try {
      proc(orphanPid);
      await Bun.sleep(50);
    } catch {
      orphanDead = true;
      break;
    }
  }
  check(orphanDead, "orphan process survived post-OOM KillUnit");
  const collectDeadline = Date.now() + 3000;
  let collected = false;
  while (Date.now() < collectDeadline) {
    if ((await showUnit(oomScope)).LoadState === "not-found") {
      collected = true;
      break;
    }
    await Bun.sleep(50);
  }
  check(collected, "CollectMode=inactive-or-failed did not unload scope after post-OOM KillUnit");

  console.log(
    JSON.stringify(
      object(
        parse(
          JSON.stringify({
            isolated_fixture: true,
            kernel_enforced: true,
            late_process_adopted: true,
            oom_kills: sliceEventsAfter.oom_kill ?? 0,
            limit_bytes: residentLimit,
            cached_bytes_before_shrink: cached.cache,
            resident_bytes_before_shrink: cached.resident,
            resident_bytes_after_allocation: allocated.resident,
            cache_reclaimed_before_shrink: true,
            oom_policy_continue_verified: true,
            oom_parent_survived: true,
            oom_group_kill: scopeEvents.oom_group_kill ?? 0,
            slice_oom_kills_incremented: (sliceEventsAfter.oom_kill ?? 0) > sliceOomBefore,
            post_oom_kill_and_collect_verified: true,
            live_scope_oom_kills_isolated: true,
            cold_start_oom_diagnosis_verified: true,
            cold_start_oom_peak_bytes: stage1Diag.memory_peak_bytes,
            sibling_sigkill_false_positive_blocked: true,
          }),
        ),
      ),
    ),
  );
} finally {
  if (child.exitCode === null) child.kill("SIGKILL");
  if (oomParent && oomParent.exitCode === null) oomParent.kill("SIGKILL");
  if (sigkillSibling && sigkillSibling.exitCode === null) sigkillSibling.kill("SIGKILL");
  if (scope) await call("stop", scope).catch(() => {});
  if (oomScope) await call("stop", oomScope).catch(() => {});
  if (sigkillScope) await call("stop", sigkillScope).catch(() => {});
  await call("stop", unit).catch(() => {});
  await call("reset-failed", unit).catch(() => {});
  await call("revert", unit).catch(() => {});
  rmSync(root, { recursive: true });
}
