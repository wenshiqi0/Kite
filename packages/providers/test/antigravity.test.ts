import { expect, spyOn, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Readable } from "node:stream";
import { pathToFileURL } from "node:url";
import { array, check, type ObjectValue, object, parse, string } from "@kite/protocol";
import { lines } from "@kite/runtime";
import { TurnCancelled } from "@kite/runtime/rpc";
import { AcpControl } from "../src/acp-control";
import { historyTurn } from "../src/acp-history";
import { inspectOwner } from "../src/acp-owner";
import {
  ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
  antigravityCatalogCachePath,
  antigravitySettingsFromCache,
  antigravitySkillsCachePath,
  clearAntigravityCatalogCache,
  readAntigravityCatalogCache,
  writeAntigravityCatalogCache,
  writeAntigravitySkillsCache,
} from "../src/antigravity-catalog";
import { catalogRead, catalogWrite } from "../src/catalog";
import { capturePinnedCwdIdentity } from "../src/harness-recovery";
import { historyProjection } from "../src/history";
import { projectContent } from "../src/media";
import { sanitizedProxyEnv } from "../src/native/acp";
import {
  Antigravity,
  captureAntigravityTranscriptBaseline,
  inspectAntigravityTurnTranscript,
  locateAntigravityTranscript,
  projectAntigravityToolContent,
  readAntigravityUsage,
} from "../src/native/antigravity";
import { Owner } from "../src/owner";

test("keeps the SOCKS fallback unless both protocols have HTTP proxies", () => {
  const fallback = { ALL_PROXY: "socks5h://127.0.0.1:1080" };
  const http = { http_proxy: "http://127.0.0.1:8080" };
  const https = { HTTPS_PROXY: "http://127.0.0.1:8080" };
  expect(sanitizedProxyEnv({ ...fallback, ...http })).toEqual({ ...fallback, ...http });
  expect(sanitizedProxyEnv({ ...fallback, ...https })).toEqual({ ...fallback, ...https });
  expect(sanitizedProxyEnv({ ...fallback, ...http, ...https })).toEqual({ ...http, ...https });
});

test("Antigravity steers a running owner, keeps streaming and cancels the latest prompt", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-steer-"));
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: "a".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
    }),
  );
  const owner = new Owner(root);
  const read = (file: string) => readFileSync(join(root, file), "utf8");
  const status = () => object(parse(read("state.json"))).status;
  const waitFor = async (ready: () => boolean) => {
    for (let i = 0; i < 200 && !ready(); i++) await Bun.sleep(10);
    expect(ready()).toBe(true);
  };
  const start = (text: string) =>
    owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text }],
    });
  try {
    await owner.initialize();
    const first = await start("hold");
    await waitFor(() => read("history.jsonl").includes("Still working"));
    expect(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [
          { type: "text", text: "$kite\n\nhold" },
          { type: "skill", name: "kite", path: "/kite" },
        ],
      }),
    ).toEqual(first);
    expect(existsSync(join(root, "queued.json"))).toBe(false);
    await waitFor(() => read("history.jsonl").includes("Updated plan"));
    expect(status()).toBe("working");
    const answer =
      '<send_user_message_question_reply>[{"answer":"finish"}]</send_user_message_question_reply>';
    expect(
      await owner.request("turn/steer", {
        threadId,
        expectedTurnId: object(object(first).turn).id,
        input: [{ type: "text", text: answer }],
      }),
    ).toEqual(first);
    await waitFor(() => status() === "done");
    expect(
      read("agy-fixture-prompts")
        .trim()
        .split("\n")
        .map((line) => parse(line)),
    ).toEqual([
      [{ type: "text", text: "hold" }],
      [{ type: "text", text: "/kite\n\nhold" }],
      [{ type: "text", text: "finish" }],
    ]);
    const history = read("history.jsonl");
    expect(history.match(/"type":"task_complete"/g)).toHaveLength(1);
    const messages = history
      .trim()
      .split("\n")
      .map((line) => object(parse(line)))
      .filter((row) => object(row.payload).type === "message");
    expect(messages.map((row) => object(row.payload).role)).toEqual([
      "user",
      "assistant",
      "user",
      "assistant",
      "user",
      "assistant",
    ]);
    expect(new Set(messages.map((row) => row.id)).size).toBe(messages.length);
    expect(object(messages[2]?.payload)._kite_skill_names).toEqual(["kite"]);
    expect(object(messages[3]?.payload)._kite_skill_names).toBeUndefined();
    expect(history).toContain("Restored");
    expect(read("agy-fixture-methods").match(/^session\/list$/gm)).toHaveLength(1);

    const next = await start("hold");
    await waitFor(() => read("agy-fixture-prompts").trim().split("\n").length === 4);
    expect(await start("cancel")).toEqual(next);
    await waitFor(() => read("agy-fixture-prompts").includes('"cancel"'));
    await owner.request("turn/interrupt", { threadId, turnId: object(object(next).turn).id });
    await waitFor(() => status() === "cancelled");
    expect(read("agy-fixture-methods").match(/^session\/cancel$/gm)).toHaveLength(1);
    const prompt = "$swarm\n\ncheck startup";
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [
        { type: "text", text: prompt },
        { type: "skill", name: "swarm", path: "/swarm" },
      ],
    });
    await waitFor(() => status() === "done");
    await start(prompt);
    await waitFor(() => status() === "done");
    const projected = await historyProjection(
      join(root, "history.jsonl"),
      undefined,
      undefined,
      "antigravity",
    );
    const prompts = projected
      .toString()
      .split("\n")
      .filter((line) => line.includes("$swarm"))
      .map((line) => object(object(parse(line)).payload));
    expect(prompts.map((p) => p._kite_skill_names)).toEqual([["swarm"], []]);
    expect(prompts[0]?.content).toEqual([{ type: "text", text: prompt }]);
    expect(prompts[0]?._kite_content_fingerprint).toBe(prompts[1]?._kite_content_fingerprint);
    expect(prompts[0]).not.toHaveProperty("path");
    expect(read("agy-fixture-prompts")).toContain(JSON.stringify("/swarm\n\ncheck startup"));
  } finally {
    owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity waits for the native prompt result without a turn deadline", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-antigravity-test-"));
  const agy = new Antigravity({
    command: [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ],
    cwd: root,
    model: "gemini-flash",
    route: "fixture",
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });
  const call = spyOn(agy.rpc, "call");
  try {
    await agy.initialize();
    await agy.run([{ type: "text", text: "continue" }], agy.currentModel, agy.currentEffort);
    // The handshake has already used part of the initialization budget.
    const sessionTimeout = Number(
      call.mock.calls.find(([method]) => method === "session/new")?.[2],
    );
    expect(sessionTimeout).toBeGreaterThan(50_000);
    expect(sessionTimeout).toBeLessThanOrEqual(60_000);
    expect(call.mock.calls.find(([method]) => method === "session/prompt")?.[2]).toBeNull();
  } finally {
    call.mockRestore();
    agy.close();
    await agy.rpc.child.exited;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity applies bundled gemini-4-neon xhigh default on new sessions when advertised", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-antigravity-neon-test-"));
  const agy = new Antigravity({
    command: [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      "KITE_FIXTURE_AGY_WITH_NEON=1",
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ],
    cwd: root,
    model: "gemini-pro",
    route: "fixture",
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });
  try {
    await agy.initialize();
    expect(agy.currentModel).toBe("gemini-4-neon");
    expect(agy.currentEffort).toBe("xhigh");
    expect(agy.models.find((row) => row.model === "gemini-4-neon")).toMatchObject({
      isDefault: true,
      defaultReasoningEffort: "xhigh",
    });
  } finally {
    agy.close();
    await agy.rpc.child.exited;
    rmSync(root, { recursive: true, force: true });
  }
});

test("projectAntigravityToolContent bounds spilled MCP resource links while preserving real media", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-spill-"));
  const previousHome = process.env.HOME;
  process.env.HOME = root;
  try {
    const stepDir = join(root, ".system_generated", "steps", "6");
    mkdirSync(stepDir, { recursive: true });

    // Oversized UTF-8 text cut across a 3-byte CJK char must stay valid UTF-8 and literal.
    const readme = join(root, "README.md");
    writeFileSync(readme, "# Doc\n");
    const bigFile = join(stepDir, "output.txt");
    const bigContent = `{"link":"[README.md](${pathToFileURL(readme).href})","text":"${"汉".repeat(120)}"}`;
    writeFileSync(bigFile, bigContent);
    const [bigPreview] = projectAntigravityToolContent(
      [{ type: "resource_link", uri: pathToFileURL(bigFile).href, name: "mcp_tool_output" }],
      100,
    );
    check(bigPreview, "expected bounded preview block");
    expect(bigPreview.type).toBe("text");
    expect(bigPreview._kite_literal).toBe(true);
    const bigText = string(bigPreview.text);
    expect(bigText).not.toContain("\uFFFD");
    expect(bigText).toContain("[output truncated:");
    expect(bigText).toContain(bigFile);
    const projectedBig = projectContent([bigPreview], root);
    expect(projectedBig.every((block) => block.type === "text")).toBe(true);

    // Small file fits without truncation notice.
    const smallFile = join(root, "small-mcp.json");
    writeFileSync(smallFile, '{"ok":true}');
    const [smallPreview] = projectAntigravityToolContent([
      { type: "resource_link", uri: pathToFileURL(smallFile).href, name: "mcp_tool_output" },
    ]);
    expect(smallPreview).toEqual({ type: "text", text: '{"ok":true}', _kite_literal: true });

    // Binary file returns a safe summary instead of raw bytes.
    const binFile = join(root, "bin-mcp.dat");
    writeFileSync(binFile, Buffer.from([0x89, 0x50, 0x00, 0x47]));
    const [binPreview] = projectAntigravityToolContent([
      { type: "resource_link", uri: pathToFileURL(binFile).href, name: "mcp_tool_output" },
    ]);
    expect(string(binPreview?.text)).toContain("binary");

    // Missing file degrades gracefully.
    const missing = join(stepDir, "missing.txt");
    const [missingPreview] = projectAntigravityToolContent([
      { type: "resource_link", uri: pathToFileURL(missing).href, name: "mcp_tool_output" },
    ]);
    expect(string(missingPreview?.text)).toContain("unavailable");

    // Genuine media resource_link is untouched so media.ts still projects it as kite_attachment.
    const png = join(root, "shot.png");
    writeFileSync(png, Buffer.from([137, 80, 78, 71, 13, 10, 26, 10, 0]));
    const mediaLink = {
      type: "resource_link",
      uri: pathToFileURL(png).href,
      name: "shot.png",
      mimeType: "image/png",
    };
    expect(projectAntigravityToolContent([mediaLink])).toEqual([mediaLink]);
    expect(projectContent([mediaLink], root)[0]?.type).toBe("kite_attachment");
  } finally {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity owner emits full streaming lifecycle and keeps spilled mcp_tool_output as bounded text", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-mcp-stream-"));
  const previousHome = process.env.HOME;
  process.env.HOME = root;
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: "b".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
    }),
  );
  const owner = new Owner(root);
  const sockPath = join(root, "mcp-spill.sock");
  const server = createServer((socket) => owner.attach(socket));
  await new Promise<void>((resolveListen) => server.listen(sockPath, resolveListen));
  const socket = createConnection(sockPath);
  await new Promise<void>((resolveConnect, rejectConnect) => {
    socket.once("connect", resolveConnect);
    socket.once("error", rejectConnect);
  });
  const notifications: { method: string; params: ObjectValue }[] = [];
  void (async () => {
    try {
      for await (const line of lines(
        Readable.toWeb(socket) as ReadableStream<Uint8Array>,
        1024 * 1024,
      )) {
        const msg = object(parse(line));
        if (typeof msg.method === "string") {
          notifications.push({ method: msg.method, params: object(msg.params ?? {}) });
        }
      }
    } catch {
      /* socket closed on teardown */
    }
  })();
  try {
    await owner.initialize();
    const started = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "mcp-spill" }],
      }),
    );
    const turnId = string(object(started.turn).id);
    const deadline = performance.now() + 10_000;
    while (performance.now() < deadline) {
      if (notifications.some((n) => n.method === "turn/completed")) break;
      await Bun.sleep(20);
    }

    const methods = notifications.map((n) => {
      if (n.method === "item/started" || n.method === "item/completed") {
        const item = object(n.params.item);
        return `${n.method}:${string(item.type)}`;
      }
      return n.method;
    });
    expect(methods).toEqual([
      "turn/started",
      "item/started:dynamicToolCall",
      "item/completed:dynamicToolCall",
      "item/started:agentMessage",
      "item/agentMessage/delta",
      "item/agentMessage/delta",
      "item/completed:agentMessage",
      "turn/completed",
    ]);
    expect(object(notifications[0]?.params.turn).id).toBe(turnId);
    const completedMsg = notifications.find(
      (n) => n.method === "item/completed" && object(n.params.item).type === "agentMessage",
    );
    expect(object(completedMsg?.params.item).text).toBe("MCP done");

    // Verify tool output in history.jsonl and projected history has bounded text and ZERO attachments.
    const historyFile = join(root, "history.jsonl");
    const rawRows = readFileSync(historyFile, "utf8")
      .trim()
      .split("\n")
      .map((line) => object(parse(line)));
    const toolOut = rawRows.find(
      (row) => row.type === "response_item" && object(row.payload).type === "function_call_output",
    );
    const outputBlocks = array(object(toolOut?.payload).output).map(object);
    expect(outputBlocks).toHaveLength(1);
    expect(outputBlocks[0]?.type).toBe("text");
    expect(string(outputBlocks[0]?.text)).toContain("[output truncated:");
    expect(string(outputBlocks[0]?.text)).not.toContain("\uFFFD");
    expect(Buffer.byteLength(string(outputBlocks[0]?.text))).toBeLessThan(18 * 1024);

    // Re-running historyProjection must preserve literal text without creating kite_attachment.
    const projectedBuf = await historyProjection(historyFile);
    const firstNl = projectedBuf.indexOf(10);
    const secondNl = projectedBuf.indexOf(10, firstNl + 1);
    const controlsLen = Number(projectedBuf.subarray(firstNl + 1, secondNl).toString());
    const projectedText = projectedBuf.subarray(secondNl + 1 + controlsLen).toString();
    expect(projectedText).not.toContain("kite_attachment");
    expect(projectedText).not.toContain("mcp_tool_output");

    // No stray copy created in uploads/.
    const uploadsDir = join(root, ".local", "share", "kite", "uploads");
    expect(existsSync(uploadsDir) ? readdirSync(uploadsDir) : []).toHaveLength(0);
  } finally {
    socket.destroy();
    server.close();
    owner.close();
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache isolates skills per cwd, preserves skills on empty writes, bounds cwds, and prunes stale files", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-catalog-cache-"));
  try {
    const cmd = [process.execPath, resolve("packages/host/test/fixtures/antigravity.ts")];
    const baseEnv = {
      KITE_HARNESS_STATE_DIR: root,
      HOME: root,
      KITE_SESSION_ID: "a".repeat(32),
    };
    const otherSessionEnv = { ...baseEnv, KITE_SESSION_ID: "b".repeat(32) };
    expect(antigravityCatalogCachePath(cmd, baseEnv)).toBe(
      antigravityCatalogCachePath([...cmd, "--dangerously-skip-permissions"], otherSessionEnv),
    );
    const baseSnapshot = {
      models: [
        {
          model: "gemini-4-neon",
          displayName: "Gemini 4 Neon",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text", "image"],
          supportedReasoningEfforts: [{ reasoningEffort: "xhigh", description: "XHigh" }],
          defaultReasoningEffort: "xhigh",
        },
      ],
      currentModel: "gemini-4-neon",
      currentEffort: "xhigh",
      plan: "Google AI Ultra",
    };
    const skillA = {
      name: "alpha",
      description: "Project A skill",
      path: "/alpha",
      enabled: true as const,
    };
    const skillB = {
      name: "beta",
      description: "Project B skill",
      path: "/beta",
      enabled: true as const,
    };

    // Omitted cwd writes and reads under the "" key; TTL and command changes still enforced.
    const defaultSnapshot = { ...baseSnapshot, skills: [skillA] };
    writeAntigravityCatalogCache(cmd, defaultSnapshot, baseEnv);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv)).toEqual(defaultSnapshot);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv, 0)).toBeNull();
    expect(readAntigravityCatalogCache([...cmd, "--extra"], otherSessionEnv)).toBeNull();
    clearAntigravityCatalogCache(cmd, otherSessionEnv);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv)).toBeNull();

    // Per-cwd isolation + path normalization (trailing slash / dot segments).
    const cwdA = join(root, "proj-a");
    const cwdB = join(root, "proj-b");
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillA] }, baseEnv, cwdA);
    expect(
      readAntigravityCatalogCache(
        cmd,
        otherSessionEnv,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        `${cwdA}/`,
      ),
    ).toEqual({ ...baseSnapshot, skills: [skillA] });
    expect(
      readAntigravityCatalogCache(
        cmd,
        otherSessionEnv,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        join(cwdA, ".", "..", "proj-a"),
      ),
    ).toEqual({ ...baseSnapshot, skills: [skillA] });
    // Uncached cwd receives host catalog with skills omitted (undefined).
    const missB = readAntigravityCatalogCache(
      cmd,
      otherSessionEnv,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      cwdB,
    );
    expect(missB).toEqual(baseSnapshot);
    expect(missB?.skills).toBeUndefined();
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv)?.skills).toBeUndefined();

    // Writing skills for cwdB preserves cwdA's skills.
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillB] }, baseEnv, cwdB);
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdA)
        ?.skills,
    ).toEqual([skillA]);
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdB)
        ?.skills,
    ).toEqual([skillB]);

    // Pre-update writes with undefined or empty skills preserve existing skills for both cwds.
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, plan: "Updated Plan" }, baseEnv, cwdA);
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdA),
    ).toEqual({ ...baseSnapshot, plan: "Updated Plan", skills: [skillA] });
    writeAntigravityCatalogCache(
      cmd,
      { ...baseSnapshot, plan: "Updated Plan 2", skills: [] },
      baseEnv,
      cwdA,
    );
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdA),
    ).toEqual({ ...baseSnapshot, plan: "Updated Plan 2", skills: [skillA] });
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdB)
        ?.skills,
    ).toEqual([skillB]);

    // Per-cwd expiry: backdating one cwd's skills file omits skills for that cwd while keeping fresh cwds.
    const skillsFileA = antigravitySkillsCachePath(cmd, baseEnv, cwdA);
    const parsedSkillsA = object(parse(readFileSync(skillsFileA, "utf8")));
    writeFileSync(
      skillsFileA,
      JSON.stringify({
        ...parsedSkillsA,
        at: Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 1_000,
      }),
    );
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdA)
        ?.skills,
    ).toBeUndefined();
    expect(
      readAntigravityCatalogCache(cmd, otherSessionEnv, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwdB)
        ?.skills,
    ).toEqual([skillB]);

    // Clearing removes host catalog and all matching per-cwd skills files.
    clearAntigravityCatalogCache(cmd, baseEnv);
    expect(existsSync(antigravityCatalogCachePath(cmd, baseEnv))).toBe(false);
    expect(existsSync(skillsFileA)).toBe(false);
    expect(existsSync(antigravitySkillsCachePath(cmd, baseEnv, cwdB))).toBe(false);

    // Bounded per-host skills file eviction (max 32 cwds, evicting oldest entries first).
    const boundedCmd = [...cmd, "--bounded"];
    const baseNow = Date.now();
    let tick = 0;
    const nowSpy = spyOn(Date, "now").mockImplementation(() => baseNow - (34 - tick) * 1_000);
    try {
      for (let i = 0; i < 34; i++) {
        tick = i;
        writeAntigravityCatalogCache(
          boundedCmd,
          {
            ...baseSnapshot,
            skills: [{ name: `skill-${i}`, description: "", path: `/skill-${i}`, enabled: true }],
          },
          baseEnv,
          join(root, `bounded-${i}`),
        );
      }
      tick = 34;
      expect(
        readAntigravityCatalogCache(
          boundedCmd,
          baseEnv,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          join(root, "bounded-0"),
        )?.skills,
      ).toBeUndefined();
      expect(
        readAntigravityCatalogCache(
          boundedCmd,
          baseEnv,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          join(root, "bounded-1"),
        )?.skills,
      ).toBeUndefined();
      expect(
        readAntigravityCatalogCache(
          boundedCmd,
          baseEnv,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          join(root, "bounded-2"),
        )?.skills?.[0]?.name,
      ).toBe("skill-2");
      expect(
        readAntigravityCatalogCache(
          boundedCmd,
          baseEnv,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          join(root, "bounded-33"),
        )?.skills?.[0]?.name,
      ).toBe("skill-33");
    } finally {
      nowSpy.mockRestore();
    }

    // Strict pruning: only valid 64-hex catalog/skills files outside the 60s safety window are pruned.
    const expiredByAt = join(root, `antigravity-catalog-${"1".repeat(64)}.json`);
    writeFileSync(
      expiredByAt,
      JSON.stringify({ version: 3, at: Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 5_000 }),
    );
    const pastSafetyWindow = new Date(Date.now() - 90_000);
    utimesSync(expiredByAt, pastSafetyWindow, pastSafetyWindow);

    // Recent mtime (<60s safety margin) protects concurrent writers even if `at` looks expired.
    const recentMtimeExpiredAt = join(root, `antigravity-catalog-${"2".repeat(64)}.json`);
    writeFileSync(
      recentMtimeExpiredAt,
      JSON.stringify({ version: 3, at: Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 5_000 }),
    );

    const expiredByMtime = join(root, `antigravity-catalog-${"3".repeat(64)}.json`);
    writeFileSync(expiredByMtime, "{corrupt");
    const pastTtlAndMargin = new Date(Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 90_000);
    utimesSync(expiredByMtime, pastTtlAndMargin, pastTtlAndMargin);

    // Corrupt file within TTL + 60s safety margin is NOT prematurely deleted.
    const corruptInsideMargin = join(root, `antigravity-catalog-${"4".repeat(64)}.json`);
    writeFileSync(corruptInsideMargin, "{corrupt");
    const insideMargin = new Date(Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 10_000);
    utimesSync(corruptInsideMargin, insideMargin, insideMargin);

    const expiredSkillsByMtime = join(
      root,
      `antigravity-skills-${"5".repeat(64)}-${"6".repeat(64)}.json`,
    );
    writeFileSync(expiredSkillsByMtime, "{corrupt");
    utimesSync(expiredSkillsByMtime, pastTtlAndMargin, pastTtlAndMargin);

    const freshSibling = join(root, `antigravity-catalog-${"7".repeat(64)}.json`);
    writeFileSync(freshSibling, JSON.stringify({ version: 3, at: Date.now() }));

    // Non-matching names (e.g. backups) are NEVER pruned regardless of age.
    const backupCatalog = join(root, "antigravity-catalog-backup.json");
    writeFileSync(backupCatalog, JSON.stringify({ version: 3, at: 1 }));
    utimesSync(backupCatalog, pastTtlAndMargin, pastTtlAndMargin);
    const backupSkills = join(root, "antigravity-skills-backup.json");
    writeFileSync(backupSkills, JSON.stringify({ version: 3, at: 1 }));
    utimesSync(backupSkills, pastTtlAndMargin, pastTtlAndMargin);
    const unrelatedFile = join(root, "unrelated.json");
    writeFileSync(unrelatedFile, "{}");
    utimesSync(unrelatedFile, pastTtlAndMargin, pastTtlAndMargin);

    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillA] }, baseEnv, cwdA);
    expect(existsSync(expiredByAt)).toBe(false);
    expect(existsSync(recentMtimeExpiredAt)).toBe(true);
    expect(existsSync(expiredByMtime)).toBe(false);
    expect(existsSync(corruptInsideMargin)).toBe(true);
    expect(existsSync(expiredSkillsByMtime)).toBe(false);
    expect(existsSync(freshSibling)).toBe(true);
    expect(existsSync(backupCatalog)).toBe(true);
    expect(existsSync(backupSkills)).toBe(true);
    expect(existsSync(unrelatedFile)).toBe(true);
    expect(existsSync(antigravityCatalogCachePath(cmd, baseEnv))).toBe(true);
    expect(existsSync(antigravitySkillsCachePath(cmd, baseEnv, cwdA))).toBe(true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache keeps all 8 cwds across 8 concurrent writer processes", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-concurrent-cache-"));
  try {
    const workerScript = join(root, "writer.ts");
    const catalogModule = resolve("packages/providers/src/antigravity-catalog.ts");
    writeFileSync(
      workerScript,
      `
import { writeAntigravityCatalogCache } from ${JSON.stringify(catalogModule)};
const [stateDir, cwd, skillName] = process.argv.slice(2);
const cmd = ["/usr/bin/agy", "acp"];
const env = { KITE_HARNESS_STATE_DIR: stateDir, HOME: stateDir };
writeAntigravityCatalogCache(
  cmd,
  {
    models: [
      {
        model: "gemini-4-neon",
        displayName: "Gemini 4 Neon",
        description: "",
        hidden: false,
        isDefault: true,
        inputModalities: ["text", "image"],
        supportedReasoningEfforts: [{ reasoningEffort: "xhigh", description: "XHigh" }],
        defaultReasoningEffort: "xhigh",
      },
    ],
    currentModel: "gemini-4-neon",
    currentEffort: "xhigh",
    skills: [{ name: skillName, description: "Concurrent", path: "/" + skillName, enabled: true }],
  },
  env,
  cwd,
);
`,
    );
    const cwds = Array.from({ length: 8 }, (_, i) => {
      const dir = join(root, `workspace-${i}`);
      mkdirSync(dir, { recursive: true });
      return dir;
    });
    const procs = cwds.map((cwd, i) =>
      Bun.spawn([process.execPath, workerScript, root, cwd, `concurrent-skill-${i}`], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      }),
    );
    const codes = await Promise.all(procs.map((p) => p.exited));
    expect(codes).toEqual(Array(8).fill(0));

    const cmd = ["/usr/bin/agy", "acp"];
    const env = { KITE_HARNESS_STATE_DIR: root, HOME: root };
    for (let i = 0; i < cwds.length; i++) {
      const cached = readAntigravityCatalogCache(
        cmd,
        env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        cwds[i],
      );
      expect(cached?.currentModel).toBe("gemini-4-neon");
      expect(cached?.skills?.map((s) => s.name)).toEqual([`concurrent-skill-${i}`]);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache bounds per-cwd skills size and keeps 26 cwds x 512 skills readable", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-size-bound-"));
  try {
    const cmd = ["/usr/bin/agy", "acp"];
    const env = { KITE_HARNESS_STATE_DIR: root, HOME: root };
    const baseSnapshot = {
      models: [
        {
          model: "gemini-4-neon",
          displayName: "Gemini 4 Neon",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text"],
          supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
          defaultReasoningEffort: "high",
        },
      ],
      currentModel: "gemini-4-neon",
      currentEffort: "high",
    };

    // 26 cwds x 512 skills previously blew past 4 MiB in one JSON file; split files stay tiny & readable.
    for (let c = 0; c < 26; c++) {
      const cwd = join(root, `large-cwd-${c}`);
      const skills = Array.from({ length: 512 }, (_, s) => ({
        name: `cwd${c}-skill-${s}`,
        description: `Description for skill ${s} `.repeat(8).trim(),
        path: `/cwd${c}-skill-${s}`,
        enabled: true as const,
      }));
      writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills }, env, cwd);
      const skillsFile = antigravitySkillsCachePath(cmd, env, cwd);
      expect(statSync(skillsFile).size).toBeLessThanOrEqual(1024 * 1024);
    }
    for (let c = 0; c < 26; c++) {
      const cwd = join(root, `large-cwd-${c}`);
      const cached = readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd);
      expect(cached?.skills).toHaveLength(512);
      expect(cached?.skills?.[0]?.name).toBe(`cwd${c}-skill-0`);
    }

    // Oversized descriptions (>2 MiB raw) are capped and bounded <= 1 MiB while staying readable.
    const hugeCwd = join(root, "huge-desc-cwd");
    const hugeSkills = Array.from({ length: 512 }, (_, s) => ({
      name: `huge-${s}`,
      description: "x".repeat(4096),
      path: `/huge-${s}`,
      enabled: true as const,
    }));
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: hugeSkills }, env, hugeCwd);
    const hugeFile = antigravitySkillsCachePath(cmd, env, hugeCwd);
    expect(statSync(hugeFile).size).toBeLessThanOrEqual(1024 * 1024);
    const hugeCached = readAntigravityCatalogCache(
      cmd,
      env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      hugeCwd,
    );
    expect(hugeCached?.skills?.length).toBeGreaterThan(0);
    expect(hugeCached?.skills?.[0]?.description.length).toBeLessThanOrEqual(1024);

    // An adversarial >1 MiB skills file on disk fails closed for skills while preserving host catalog.
    const oversizedCwd = join(root, "oversized-disk-cwd");
    const oversizedFile = antigravitySkillsCachePath(cmd, env, oversizedCwd);
    writeFileSync(oversizedFile, " ".repeat(1024 * 1024 + 64));
    const afterOversized = readAntigravityCatalogCache(
      cmd,
      env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      oversizedCwd,
    );
    expect(afterOversized?.currentModel).toBe("gemini-4-neon");
    expect(afterOversized?.skills).toBeUndefined();
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache enforces strict schema validation on at, enabled, and mode.id", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-strict-schema-"));
  try {
    const cmd = ["/usr/bin/agy", "acp"];
    const env = { KITE_HARNESS_STATE_DIR: root, HOME: root };
    const cwd = join(root, "workspace");
    mkdirSync(cwd, { recursive: true });
    const baseSnapshot = {
      models: [
        {
          model: "gemini-pro",
          displayName: "Gemini Pro",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text"],
          supportedReasoningEfforts: [{ reasoningEffort: "low", description: "Low" }],
          defaultReasoningEffort: "low",
        },
      ],
      currentModel: "gemini-pro",
      currentEffort: "low",
      mode: {
        id: "mode",
        name: "Mode",
        currentValue: "default",
        options: [
          { value: "default", name: "default" },
          { value: "plan", name: "plan" },
        ],
      },
      skills: [{ name: "alpha", description: "Alpha", path: "/alpha", enabled: true as const }],
    };
    writeAntigravityCatalogCache(cmd, baseSnapshot, env, cwd);
    const catalogFile = antigravityCatalogCachePath(cmd, env);
    const skillsFile = antigravitySkillsCachePath(cmd, env, cwd);
    const validCatalog = object(parse(readFileSync(catalogFile, "utf8")));
    const validSkills = object(parse(readFileSync(skillsFile, "utf8")));

    // 1. Array timestamp `[Date.now()]` must be rejected in host catalog and in skills file.
    writeFileSync(catalogFile, JSON.stringify({ ...validCatalog, at: [Date.now()] }));
    expect(readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd)).toBeNull();

    writeFileSync(catalogFile, JSON.stringify(validCatalog));
    writeFileSync(skillsFile, JSON.stringify({ ...validSkills, at: [Date.now()] }));
    const arraySkillsAt = readAntigravityCatalogCache(
      cmd,
      env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      cwd,
    );
    expect(arraySkillsAt?.currentModel).toBe("gemini-pro");
    expect(arraySkillsAt?.skills).toBeUndefined();

    // 2. `enabled: false` must never be coerced to `enabled: true`.
    writeFileSync(
      skillsFile,
      JSON.stringify({
        ...validSkills,
        skills: [{ name: "disabled-only", description: "No", path: "/disabled", enabled: false }],
      }),
    );
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd)?.skills,
    ).toBeUndefined();
    writeFileSync(
      skillsFile,
      JSON.stringify({
        ...validSkills,
        skills: [
          { name: "ok-skill", description: "Yes", path: "/ok", enabled: true },
          { name: "disabled-skill", description: "No", path: "/no", enabled: false },
        ],
      }),
    );
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd)?.skills?.map(
        (s) => s.name,
      ),
    ).toEqual(["ok-skill"]);

    // 3. Forged `mode.id === "tool_permission"` must be rejected in cache read and stripped in settings builder.
    const forgedMode = {
      id: "tool_permission",
      name: "Tool permissions",
      currentValue: "default",
      options: [{ value: "default", name: "default" }],
    };
    writeFileSync(catalogFile, JSON.stringify({ ...validCatalog, mode: forgedMode }));
    expect(readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd)).toBeNull();
    expect(antigravitySettingsFromCache(forgedMode, true).map((s) => s.id)).toEqual([
      "tool_permission",
    ]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity normalizes symlink cwds via realpath, preserves trailing spaces, and scopes live skills(cwds)", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-symlink-cwd-"));
  try {
    const projA = join(root, "proj-a");
    const projB = join(root, "proj-b");
    const spaceDir = join(root, "dir-space ");
    const plainDir = join(root, "dir-space");
    mkdirSync(projA, { recursive: true });
    mkdirSync(projB, { recursive: true });
    mkdirSync(spaceDir, { recursive: true });
    mkdirSync(plainDir, { recursive: true });

    const link = join(root, "active-link");
    symlinkSync(projA, link);

    const cmd = ["/usr/bin/agy", "acp"];
    const env = { KITE_HARNESS_STATE_DIR: root, HOME: root };
    const baseSnapshot = {
      models: [
        {
          model: "gemini-pro",
          displayName: "Gemini Pro",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text"],
          supportedReasoningEfforts: [{ reasoningEffort: "low", description: "Low" }],
          defaultReasoningEffort: "low",
        },
      ],
      currentModel: "gemini-pro",
      currentEffort: "low",
    };
    const skillA = { name: "only-a", description: "A", path: "/only-a", enabled: true as const };
    const skillB = { name: "only-b", description: "B", path: "/only-b", enabled: true as const };
    const skillSpace = {
      name: "space-skill",
      description: "Trailing space",
      path: "/space-skill",
      enabled: true as const,
    };
    const skillPlain = {
      name: "plain-skill",
      description: "Plain",
      path: "/plain-skill",
      enabled: true as const,
    };

    // Writing via symlink resolves to projA; repointing symlink to projB invalidates projA's hit.
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillA] }, env, link);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, projA)?.skills,
    ).toEqual([skillA]);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, link)?.skills,
    ).toEqual([skillA]);

    rmSync(link);
    symlinkSync(projB, link);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, link)?.skills,
    ).toBeUndefined();
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillB] }, env, projB);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, link)?.skills,
    ).toEqual([skillB]);

    // Trailing-space directory names stay distinct (no `.trim()`).
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillSpace] }, env, spaceDir);
    writeAntigravityCatalogCache(cmd, { ...baseSnapshot, skills: [skillPlain] }, env, plainDir);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, spaceDir)?.skills,
    ).toEqual([skillSpace]);
    expect(
      readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, plainDir)?.skills,
    ).toEqual([skillPlain]);

    // Live Antigravity.skills(cwds) matches normalized realpaths and keeps non-matching cwds empty.
    const agy = new Antigravity({
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
      cwd: link,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: () => {},
    });
    try {
      await agy.initialize();
      const result = object(await agy.skills([projB, link, projA]));
      const entries = array(result.data).map(object);
      expect(entries.map((entry) => entry.cwd)).toEqual([projB, link, projA]);
      expect(array(entries[0]?.skills).map((item) => object(item).name)).toEqual([
        "compact",
        "kite",
      ]);
      expect(array(entries[0]?.errors)).toEqual([]);
      expect(array(entries[1]?.skills).map((item) => object(item).name)).toEqual([
        "compact",
        "kite",
      ]);
      expect(array(entries[1]?.errors)).toEqual([]);
      expect(array(entries[2]?.skills)).toEqual([]);
      expect(array(entries[2]?.errors)).toEqual([
        { message: "skills are only available for the session working directory" },
      ]);
    } finally {
      agy.close();
      await agy.rpc.child.exited;
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity freezes session/new default catalog across mid-session switches and accepts fuller available_commands_update", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-skills-sync-"));
  const harnessDir = join(root, "harnesses");
  const sessionDir = join(harnessDir, "sess-1");
  const projA = join(root, "proj-a");
  const projB = join(root, "proj-b");
  mkdirSync(sessionDir, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;

  const mockScript = join(root, "mock-agy.ts");
  writeFileSync(
    mockScript,
    `
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let sid = "";
let currentModel = "gemini-pro";
let currentEffort = "low";
let currentMode = "default";
const configOptions = () => [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: currentModel,
    options: [
      { value: "gemini-pro", name: "gemini-pro" },
      { value: "claude-opus-5-5", name: "claude-opus-5-5" },
    ],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: currentEffort,
    options: [
      { value: "low", name: "low" },
      { value: "high", name: "high" },
    ],
  },
  {
    id: "mode",
    name: "Mode",
    type: "select",
    currentValue: currentMode,
    options: [
      { value: "default", name: "default" },
      { value: "plan", name: "plan" },
    ],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string; params?: Record<string, unknown> };
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    sid = crypto.randomUUID();
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions: configOptions(),
        models: {
          availableModels: [
            { modelId: "gemini-pro-low", name: "Gemini Pro (Low)" },
            { modelId: "gemini-pro-high", name: "Gemini Pro (High)" },
            { modelId: "claude-opus-5-5-low", name: "Claude Opus 5.5 (Low)" },
            { modelId: "claude-opus-5-5-high", name: "Claude Opus 5.5 (High)" },
          ],
        },
      },
    });
  } else if (msg.method === "session/set_config_option") {
    if (p.configId === "model") currentModel = String(p.value);
    else if (p.configId === "thought_level") currentEffort = String(p.value);
    else if (p.configId === "mode") currentMode = String(p.value);
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [] } });
  } else if (msg.method === "session/prompt") {
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  } else if (msg.method === "test/emit_commands") {
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "available_commands_update",
          availableCommands: p.availableCommands ?? [],
        },
      },
    });
    send({ jsonrpc: "2.0", id: msg.id, result: { ok: true } });
  }
}
`,
  );

  const cmd = ["env", `HOME=${root}`, process.execPath, mockScript];
  const seedModels = [
    {
      model: "gemini-pro",
      displayName: "gemini-pro",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text", "image"],
      supportedReasoningEfforts: [{ reasoningEffort: "low", description: "low" }],
      defaultReasoningEffort: "low",
    },
  ];
  writeAntigravityCatalogCache(
    cmd,
    {
      models: seedModels,
      currentModel: "gemini-pro",
      currentEffort: "low",
      skills: [
        { name: "proj-a-cached", description: "Cached A", path: "/proj-a-cached", enabled: true },
      ],
    },
    process.env,
    projA,
  );
  writeAntigravityCatalogCache(
    cmd,
    {
      models: seedModels,
      currentModel: "gemini-pro",
      currentEffort: "low",
      skills: [
        { name: "proj-b-cached", description: "Cached B", path: "/proj-b-cached", enabled: true },
      ],
    },
    process.env,
    projB,
  );

  const agy = new Antigravity({
    command: cmd,
    cwd: projA,
    model: "gemini-pro",
    route: "fixture",
    stateDir: sessionDir,
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });

  try {
    await agy.initialize();
    // Immediately after initialize() (before any available_commands_update), cached skills remain intact.
    expect(
      readAntigravityCatalogCache(
        cmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        projA,
      )?.skills?.map((s) => s.name),
    ).toEqual(["proj-a-cached"]);
    expect(
      readAntigravityCatalogCache(
        cmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        projB,
      )?.skills?.map((s) => s.name),
    ).toEqual(["proj-b-cached"]);

    // 1. Empty available_commands_update must NOT clobber cached skills.
    await agy.rpc.call("test/emit_commands", { availableCommands: [] });
    expect(
      readAntigravityCatalogCache(
        cmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        projA,
      )?.skills?.map((s) => s.name),
    ).toEqual(["proj-a-cached"]);

    // 2. Switch model, effort, and mode mid-session before non-empty commands arrive.
    await agy.configure({ mode: "plan" });
    await agy.run([{ type: "text", text: "switch" }], "claude-opus-5-5", "high");
    expect(agy.currentModel).toBe("claude-opus-5-5");
    expect(agy.currentEffort).toBe("high");
    expect(agy.settings.find((s) => s.id === "mode")?.currentValue).toBe("plan");

    // 3. First non-empty update persists projA skills WITHOUT polluting frozen host defaults or projB.
    await agy.rpc.call("test/emit_commands", {
      availableCommands: [{ name: "proj-a-live-1", description: "Live 1" }],
    });
    const afterFirst = readAntigravityCatalogCache(
      cmd,
      process.env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      projA,
    );
    expect(afterFirst?.currentModel).toBe("gemini-pro");
    expect(afterFirst?.currentEffort).toBe("low");
    expect(afterFirst?.mode?.currentValue).toBe("default");
    expect(afterFirst?.skills?.map((s) => s.name)).toEqual(["proj-a-live-1"]);
    expect(
      readAntigravityCatalogCache(
        cmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        projB,
      )?.skills?.map((s) => s.name),
    ).toEqual(["proj-b-cached"]);

    // 4. Subsequent fuller available_commands_update replaces cached skills cleanly (no one-shot lockout).
    await agy.rpc.call("test/emit_commands", {
      availableCommands: [
        { name: "proj-a-live-1", description: "Live 1" },
        { name: "proj-a-live-2", description: "Live 2" },
      ],
    });
    const afterFuller = readAntigravityCatalogCache(
      cmd,
      process.env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      projA,
    );
    expect(afterFuller?.currentModel).toBe("gemini-pro");
    expect(afterFuller?.currentEffort).toBe("low");
    expect(afterFuller?.mode?.currentValue).toBe("default");
    expect(afterFuller?.skills?.map((s) => s.name)).toEqual(["proj-a-live-1", "proj-a-live-2"]);
  } finally {
    agy.close();
    await agy.rpc.child.exited;
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("readAntigravityUsage respects AbortSignal and Antigravity.configure cancels permission-switch restart promptly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-cancel-"));
  try {
    // 1. Pre-aborted AbortSignal rejects immediately without spawning.
    const marker = join(root, "usage-spawned");
    const slowUsageScript = join(root, "slow-usage.ts");
    writeFileSync(
      slowUsageScript,
      `
import { writeFileSync } from "node:fs";
writeFileSync(${JSON.stringify(marker)}, String(process.pid));
await Bun.sleep(15_000);
`,
    );
    const preAborted = new AbortController();
    preAborted.abort();
    await expect(
      readAntigravityUsage([process.execPath, slowUsageScript], root, preAborted.signal),
    ).rejects.toThrow("aborted");
    expect(existsSync(marker)).toBe(false);

    // 2. Aborting mid-flight rejects promptly and kills the child process.
    const liveAbort = new AbortController();
    const tUsage = performance.now();
    const usagePromise = readAntigravityUsage(
      [process.execPath, slowUsageScript],
      root,
      liveAbort.signal,
    );
    for (let i = 0; i < 100 && !existsSync(marker); i++) await Bun.sleep(15);
    expect(existsSync(marker)).toBe(true);
    const spawnedPid = Number(readFileSync(marker, "utf8"));
    liveAbort.abort();
    await expect(usagePromise).rejects.toThrow("aborted");
    expect(performance.now() - tUsage).toBeLessThan(1500);
    let alive = true;
    for (let i = 0; i < 40 && alive; i++) {
      try {
        process.kill(spawnedPid, 0);
        await Bun.sleep(20);
      } catch {
        alive = false;
      }
    }
    expect(alive).toBe(false);

    // 3. Antigravity.configure() permission-switch restart cancels promptly without waiting 4.2s.
    const restartStarted = join(root, "restart-started");
    const slowResumeScript = join(root, "slow-resume.ts");
    writeFileSync(
      slowResumeScript,
      `
import { writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: "gemini-pro",
    options: [{ value: "gemini-pro", name: "gemini-pro" }],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: "low",
    options: [{ value: "low", name: "low" }],
  },
  {
    id: "mode",
    name: "Mode",
    type: "select",
    currentValue: "default",
    options: [{ value: "default", name: "default" }],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string; params?: Record<string, unknown> };
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: crypto.randomUUID(),
        configOptions,
        models: { availableModels: [{ modelId: "gemini-pro-low", name: "Gemini Pro (Low)" }] },
      },
    });
  } else if (msg.method === "session/list") {
    writeFileSync(${JSON.stringify(restartStarted)}, "1");
    await Bun.sleep(4_200);
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [] } });
  }
}
`,
    );
    const persisted: unknown[] = [];
    const agy = new Antigravity({
      command: [process.execPath, slowResumeScript],
      cwd: root,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: (value) => {
        persisted.push(value);
      },
    });
    try {
      await agy.initialize();
      expect(persisted).toHaveLength(1);
      expect(agy.settings.find((s) => s.id === "tool_permission")?.currentValue).toBe("turbo");
      agy.prepare();
      const tCancel = performance.now();
      const configPromise = agy.configure({ tool_permission: "default" });
      for (let i = 0; i < 100 && !existsSync(restartStarted); i++) await Bun.sleep(15);
      expect(existsSync(restartStarted)).toBe(true);
      agy.cancel();
      await expect(configPromise).rejects.toBeInstanceOf(TurnCancelled);
      expect(performance.now() - tCancel).toBeLessThan(1500);
      expect(agy.settings.find((s) => s.id === "tool_permission")?.currentValue).toBe("turbo");
      expect(persisted).toHaveLength(1);
    } finally {
      agy.close();
      await agy.rpc.child.exited;
    }

    // 4. Hard timeout rejects promptly and kills descendants holding stdout/stderr open after direct child exits.
    const descendantPidFile = join(root, "descendant-pid");
    const leakPipeScript = join(root, "leak-pipe-usage.ts");
    writeFileSync(
      leakPipeScript,
      `
import { writeFileSync } from "node:fs";
const child = Bun.spawn([process.execPath, "-e", "await Bun.sleep(15_000)"], {
  stdin: "ignore",
  stdout: "inherit",
  stderr: "inherit",
});
writeFileSync(${JSON.stringify(descendantPidFile)}, String(child.pid));
process.exit(0);
`,
    );
    const tTimeout = performance.now();
    await expect(
      readAntigravityUsage([process.execPath, leakPipeScript], root, undefined, 300),
    ).rejects.toThrow("timed out");
    expect(performance.now() - tTimeout).toBeLessThan(1500);
    expect(existsSync(descendantPidFile)).toBe(true);
    const descendantPid = Number(readFileSync(descendantPidFile, "utf8"));
    let descendantAlive = true;
    for (let i = 0; i < 40 && descendantAlive; i++) {
      try {
        process.kill(descendantPid, 0);
        await Bun.sleep(20);
      } catch {
        descendantAlive = false;
      }
    }
    expect(descendantAlive).toBe(false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity preserves restorable: true in native.json when Turn 2 is cleanly interrupted after Turn 1 completes", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-interrupt-restorable-"));
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: "c".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
    }),
  );
  const owner = new Owner(root);
  const readJsonFile = (file: string) => object(parse(readFileSync(join(root, file), "utf8")));
  const waitFor = async (ready: () => boolean) => {
    for (let i = 0; i < 200 && !ready(); i++) await Bun.sleep(15);
    expect(ready()).toBe(true);
  };
  try {
    await owner.initialize();

    // Turn 1 writes the native session file so session/list finds it and marks restorable: true.
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "diff" }],
    });
    await waitFor(() => readJsonFile("state.json").status === "done");
    expect(readJsonFile("native.json")).toMatchObject({ hasHistory: true, restorable: true });

    // Turn 2 is cleanly interrupted; run().finally() must still query session/list and preserve restorable: true.
    const turn2 = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "cancel" }],
      }),
    );
    await waitFor(() =>
      readFileSync(join(root, "agy-fixture-prompts"), "utf8").includes('"cancel"'),
    );
    await owner.request("turn/interrupt", {
      threadId,
      turnId: string(object(turn2.turn).id),
    });
    await waitFor(() => readJsonFile("state.json").status === "cancelled");
    expect(readJsonFile("native.json")).toMatchObject({ hasHistory: true, restorable: true });

    // Calling close() while a standalone Antigravity.run() is in flight must never clobber restorable: true.
    const persisted: ObjectValue[] = [];
    const directRoot = mkdtempSync(join(tmpdir(), "kite-agy-close-restorable-"));
    const directAgy = new Antigravity({
      command: [
        "env",
        `HOME=${directRoot}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
      cwd: directRoot,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: (value) => {
        persisted.push(object(value));
      },
    });
    try {
      await directAgy.initialize();
      await directAgy.run([{ type: "text", text: "diff" }], "gemini-pro", "low");
      expect(persisted.at(-1)).toMatchObject({ hasHistory: true, restorable: true });
      const countBeforeClose = persisted.length;
      directAgy.prepare();
      const runningTurn = directAgy.run([{ type: "text", text: "cancel" }], "gemini-pro", "low");
      await waitFor(
        () =>
          existsSync(join(directRoot, "agy-fixture-prompts")) &&
          readFileSync(join(directRoot, "agy-fixture-prompts"), "utf8").includes('"cancel"'),
      );
      directAgy.close();
      await expect(runningTurn).rejects.toThrow();
      expect(persisted).toHaveLength(countBeforeClose);
      expect(persisted.at(-1)).toMatchObject({ hasHistory: true, restorable: true });
    } finally {
      directAgy.close();
      await directAgy.rpc.child.exited;
      rmSync(directRoot, { recursive: true, force: true });
    }
  } finally {
    owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity freezes sessionCwd across spawn, handshake repoint, permission-switch restart, cache, and skills()", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-live-symlink-"));
  const harnessDir = join(root, "harnesses");
  const sessionDir = join(harnessDir, "sess-link");
  const projA = join(root, "proj-a");
  const projB = join(root, "proj-b");
  const activeLink = join(root, "active-link");
  const traceFile = join(root, "cwd-trace.jsonl");
  mkdirSync(sessionDir, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, activeLink);
  const realProjA = realpathSync(projA);

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;

  const mockScript = join(root, "mock-agy-symlink.ts");
  writeFileSync(
    mockScript,
    `
import { appendFileSync, rmSync, symlinkSync } from "node:fs";
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const trace = (entry: Record<string, unknown>) =>
  appendFileSync(${JSON.stringify(traceFile)}, JSON.stringify(entry) + "\\n");
trace({ event: "spawn", cwd: process.cwd(), turbo: process.argv.includes("--dangerously-skip-permissions") });
let sid = "";
let repointedDuringHandshake = false;
const configOptions = [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: "gemini-pro",
    options: [{ value: "gemini-pro", name: "gemini-pro" }],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: "low",
    options: [{ value: "low", name: "low" }],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string; params?: Record<string, unknown> };
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    // Repoint activeLink A->B during the very first initialize handshake, BEFORE session/new is sent.
    if (!repointedDuringHandshake && process.argv.includes("--dangerously-skip-permissions")) {
      repointedDuringHandshake = true;
      rmSync(${JSON.stringify(activeLink)}, { force: true });
      symlinkSync(${JSON.stringify(projB)}, ${JSON.stringify(activeLink)});
    }
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/list") {
    trace({ event: "session/list", cwd: p.cwd });
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: sid ? [{ sessionId: sid }] : [] } });
  } else if (msg.method === "session/new") {
    trace({ event: "session/new", cwd: p.cwd });
    sid = crypto.randomUUID();
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions,
        models: { availableModels: [{ modelId: "gemini-pro-low", name: "Gemini Pro (Low)" }] },
      },
    });
  } else if (msg.method === "session/resume") {
    trace({ event: "session/resume", cwd: p.cwd });
    sid = String(p.sessionId ?? "");
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions,
        models: { availableModels: [{ modelId: "gemini-pro-low", name: "Gemini Pro (Low)" }] },
      },
    });
  } else if (msg.method === "test/emit_commands") {
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "available_commands_update",
          availableCommands: p.availableCommands ?? [],
        },
      },
    });
    send({ jsonrpc: "2.0", id: msg.id, result: { ok: true } });
  }
}
`,
  );

  const cmd = ["env", `HOME=${root}`, process.execPath, mockScript];
  const agy = new Antigravity({
    command: cmd,
    cwd: activeLink,
    model: "gemini-pro",
    route: "fixture",
    stateDir: sessionDir,
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });

  try {
    // 1. Handshake repoints activeLink A->B before session/new; session/new and spawn must stay pinned to A.
    await agy.initialize();
    expect(realpathSync(activeLink)).toBe(realpathSync(projB));

    // 2. Commands arriving from the running session belong to Project A and never contaminate Project B.
    await agy.rpc.call("test/emit_commands", {
      availableCommands: [{ name: "from-proj-a", description: "Project A only" }],
    });
    expect(
      readAntigravityCatalogCache(
        cmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        projA,
      )?.skills?.map((s) => s.name),
    ).toEqual(["from-proj-a"]);
    expect(
      readAntigravityCatalogCache(cmd, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, projB)
        ?.skills,
    ).toBeUndefined();
    expect(
      readAntigravityCatalogCache(cmd, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, activeLink)
        ?.skills,
    ).toBeUndefined();

    // 3. Permission-switch restart AFTER symlink repoint A->B keeps spawned cwd, session/list, session/resume,
    //    and live skills(cwds) pinned to Project A (never silently migrating the session to Project B).
    agy.prepare();
    await agy.configure({ tool_permission: "default" });
    await agy.rpc.call("test/emit_commands", {
      availableCommands: [{ name: "from-proj-a-after-restart", description: "Still Project A" }],
    });

    const traceRows = readFileSync(traceFile, "utf8")
      .trim()
      .split("\n")
      .map((line) => object(parse(line)));
    expect(traceRows).toEqual([
      { event: "spawn", cwd: realProjA, turbo: true },
      { event: "session/new", cwd: realProjA },
      { event: "spawn", cwd: realProjA, turbo: false },
      { event: "session/list", cwd: realProjA },
      { event: "session/resume", cwd: realProjA },
    ]);

    const live = object(await agy.skills([activeLink, projB, projA]));
    const entries = array(live.data).map(object);
    expect(entries.map((e) => e.cwd)).toEqual([activeLink, projB, projA]);
    expect(array(entries[0]?.skills)).toEqual([]);
    expect(array(entries[0]?.errors)).toEqual([
      { message: "skills are only available for the session working directory" },
    ]);
    expect(array(entries[1]?.skills)).toEqual([]);
    expect(array(entries[1]?.errors)).toEqual([
      { message: "skills are only available for the session working directory" },
    ]);
    expect(array(entries[2]?.skills).map((s) => object(s).name)).toEqual([
      "from-proj-a-after-restart",
    ]);
    expect(array(entries[2]?.errors)).toEqual([]);
  } finally {
    agy.close();
    await agy.rpc.child.exited;
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache uses non-blocking kernel flock without stalling turn/interrupt or stealing live locks", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-flock-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  const prevDisableFastStart = process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;
  delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;

  const runtimeModule = resolve("packages/runtime/src/index.ts");
  const lockHolderScript = join(root, "hold-flock.ts");
  writeFileSync(
    lockHolderScript,
    `
import { writeFileSync } from "node:fs";
import { tryLock } from ${JSON.stringify(runtimeModule)};
const [lockPath, readyPath] = process.argv.slice(2);
const unlock = tryLock(lockPath);
if (!unlock) process.exit(2);
writeFileSync(readyPath, "locked");
await Bun.sleep(30_000);
unlock();
`,
  );
  const spawnLockHolder = async (lockPath: string, name: string) => {
    const readyPath = join(root, `${name}.ready`);
    const proc = Bun.spawn([process.execPath, lockHolderScript, lockPath, readyPath], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    for (let i = 0; i < 100 && !existsSync(readyPath); i++) await Bun.sleep(15);
    expect(existsSync(readyPath)).toBe(true);
    return proc;
  };
  const spawned: Bun.Subprocess[] = [];

  try {
    const env = { KITE_HARNESS_STATE_DIR: harnessDir, HOME: root };
    const cmdA = ["/usr/bin/agy", "acp", "--profile=a"];
    const cmdB = ["/usr/bin/agy", "acp", "--profile=b"];
    const baseSnapshot = {
      models: [
        {
          model: "gemini-4-neon",
          displayName: "Gemini 4 Neon",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text"],
          supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
          defaultReasoningEffort: "high",
        },
      ],
      currentModel: "gemini-4-neon",
      currentEffort: "high",
    };

    // 1. Live flock held by another process is NEVER stolen (even when .lock mtime is backdated >60s)
    //    and protects expired/backup files from concurrent pruners and writers; SIGKILL releases immediately.
    writeAntigravityCatalogCache(cmdB, { ...baseSnapshot, plan: "Expired B" }, env);
    const catalogB = antigravityCatalogCachePath(cmdB, env);
    const lockB = catalogB.replace(/\.json$/, ".lock");
    const veryOld = new Date(Date.now() - ANTIGRAVITY_CATALOG_CACHE_TTL_MS - 120_000);
    utimesSync(catalogB, veryOld, veryOld);
    const backup = join(harnessDir, "antigravity-catalog-backup.json");
    writeFileSync(backup, "{}");
    utimesSync(backup, veryOld, veryOld);

    const holderB = await spawnLockHolder(lockB, "holder-b");
    spawned.push(holderB);
    // Backdate .lock mtime >60s while live holder holds kernel flock (repro for stale-mtime steal bug).
    const oldLockMtime = new Date(Date.now() - 90_000);
    utimesSync(lockB, oldLockMtime, oldLockMtime);

    const tNonBlock = performance.now();
    writeAntigravityCatalogCache(cmdA, { ...baseSnapshot, plan: "Host A" }, env);
    writeAntigravityCatalogCache(cmdB, { ...baseSnapshot, plan: "Must Not Steal" }, env);
    expect(performance.now() - tNonBlock).toBeLessThan(200);
    expect(existsSync(catalogB)).toBe(true);
    expect(object(parse(readFileSync(catalogB, "utf8"))).plan).toBe("Expired B");
    expect(existsSync(lockB)).toBe(true);
    expect(existsSync(backup)).toBe(true);

    // Kernel automatically releases flock when holder dies (no stale lock file cleanup required).
    holderB.kill("SIGKILL");
    await holderB.exited;
    writeAntigravityCatalogCache(cmdB, { ...baseSnapshot, plan: "After Crash Release" }, env);
    expect(readAntigravityCatalogCache(cmdB, env)?.plan).toBe("After Crash Release");

    // 2. Holding flock on a session's host lock never stalls onUpdate("available_commands_update") or turn/interrupt.
    const sessionDir = join(harnessDir, "sess-nonblock");
    mkdirSync(sessionDir, { recursive: true });
    const threadId = crypto.randomUUID();
    const nonBlockCmd = [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ];
    writeFileSync(
      join(sessionDir, "session.json"),
      JSON.stringify({
        id: "d".repeat(32),
        thread: threadId,
        provider: "antigravity",
        cwd: root,
        model: "gemini-pro",
        command: nonBlockCmd,
      }),
    );
    const nonBlockLock = antigravityCatalogCachePath(nonBlockCmd, process.env).replace(
      /\.json$/,
      ".lock",
    );
    const holderOwner = await spawnLockHolder(nonBlockLock, "holder-owner");
    spawned.push(holderOwner);

    const owner = new Owner(sessionDir);
    try {
      const tInit = performance.now();
      await owner.initialize();
      const turn = object(
        await owner.request("turn/start", {
          threadId,
          model: "gemini-pro",
          effort: "low",
          input: [{ type: "text", text: "cancel" }],
        }),
      );
      for (let i = 0; i < 100; i++) {
        if (
          existsSync(join(root, "agy-fixture-prompts")) &&
          readFileSync(join(root, "agy-fixture-prompts"), "utf8").includes('"cancel"')
        ) {
          break;
        }
        await Bun.sleep(15);
      }
      const tInterrupt = performance.now();
      await owner.request("turn/interrupt", {
        threadId,
        turnId: string(object(turn.turn).id),
      });
      for (let i = 0; i < 100; i++) {
        if (
          object(parse(readFileSync(join(sessionDir, "state.json"), "utf8"))).status === "cancelled"
        ) {
          break;
        }
        await Bun.sleep(15);
      }
      expect(object(parse(readFileSync(join(sessionDir, "state.json"), "utf8"))).status).toBe(
        "cancelled",
      );
      expect(performance.now() - tInterrupt).toBeLessThan(300);
      expect(performance.now() - tInit).toBeLessThan(1500);
    } finally {
      owner.close();
      holderOwner.kill("SIGKILL");
      await holderOwner.exited;
    }

    // 3. Concurrent multi-process pruners racing with fresh writers never delete a newly published cache.
    const workerScript = join(root, "race-worker.ts");
    const catalogModule = resolve("packages/providers/src/antigravity-catalog.ts");
    writeFileSync(
      workerScript,
      `
import { writeAntigravityCatalogCache } from ${JSON.stringify(catalogModule)};
const [stateDir, homeDir, role, iterations] = process.argv.slice(2);
const env = { KITE_HARNESS_STATE_DIR: stateDir, HOME: homeDir };
const cmd = ["/usr/bin/agy", "acp", role === "pruner" ? "--profile=a" : "--profile=b"];
const snapshot = {
  models: [
    {
      model: "gemini-4-neon",
      displayName: "Gemini 4 Neon",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text"],
      supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
      defaultReasoningEffort: "high",
    },
  ],
  currentModel: "gemini-4-neon",
  currentEffort: "high",
  plan: role === "pruner" ? "Host A" : "Fresh Published",
};
for (let i = 0; i < Number(iterations); i++) {
  writeAntigravityCatalogCache(cmd, snapshot, env);
}
`,
    );

    writeAntigravityCatalogCache(cmdB, { ...baseSnapshot, plan: "Expired B" }, env);
    utimesSync(catalogB, veryOld, veryOld);
    const pruners = Array.from({ length: 4 }, () =>
      Bun.spawn([process.execPath, workerScript, harnessDir, root, "pruner", "12"], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      }),
    );
    const writers = Array.from({ length: 2 }, () =>
      Bun.spawn([process.execPath, workerScript, harnessDir, root, "writer", "8"], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      }),
    );
    const codes = await Promise.all([...pruners, ...writers].map((p) => p.exited));
    expect(codes).toEqual(Array(6).fill(0));

    writeAntigravityCatalogCache(cmdA, { ...baseSnapshot, plan: "Host A Final" }, env);
    expect(readAntigravityCatalogCache(cmdB, env)?.plan).toBe("Fresh Published");
    // Kernel flock requires keeping lock files at stable inodes (never unlinked by pruning).
    expect(existsSync(lockB)).toBe(true);
    expect(existsSync(backup)).toBe(true);
  } finally {
    for (const proc of spawned) {
      try {
        proc.kill("SIGKILL");
      } catch {
        /* already exited */
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevDisableFastStart === undefined) delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
    else process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START = prevDisableFastStart;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache prevents cross-process stale overwrites, stale clear deletions, and cleared-cache resurrection", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-1-fence-"));
  const harnessDir = join(root, "harnesses");
  const cwd = join(root, "workspace");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(cwd, { recursive: true });
  const env = { KITE_HARNESS_STATE_DIR: harnessDir, HOME: root };
  const runtimeModule = resolve("packages/runtime/src/index.ts");
  const catalogModule = resolve("packages/providers/src/antigravity-catalog.ts");

  // Holds kernel flock until signaled, then immediately releases and performs the newer op synchronously
  // in the same process so the contending old worker's retry runs strictly AFTER the newer op lands.
  const lockAndFollowupScript = join(root, "hold-and-followup.ts");
  writeFileSync(
    lockAndFollowupScript,
    `
import { existsSync, writeFileSync } from "node:fs";
import { tryLock } from ${JSON.stringify(runtimeModule)};
import {
  clearAntigravityCatalogCache,
  writeAntigravityCatalogCache,
} from ${JSON.stringify(catalogModule)};
const [lockPath, readyPath, releaseSignalPath, donePath, stateDir, homeDir, profile, cwdPath, followupOp, plan, skillName] =
  process.argv.slice(2);
const unlock = tryLock(lockPath);
if (!unlock) process.exit(2);
writeFileSync(readyPath, "locked");
for (let i = 0; i < 400 && !existsSync(releaseSignalPath); i++) {
  await Bun.sleep(10);
}
const workerEnv = { KITE_HARNESS_STATE_DIR: stateDir, HOME: homeDir };
const cmd = ["/usr/bin/agy", "acp", "--profile=" + profile];
const snapshot = {
  models: [
    {
      model: "gemini-4-neon",
      displayName: "Gemini 4 Neon",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text"],
      supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
      defaultReasoningEffort: "high",
    },
  ],
  currentModel: "gemini-4-neon",
  currentEffort: "high",
  plan,
  skills: [{ name: skillName, description: skillName, path: "/" + skillName, enabled: true as const }],
};
unlock();
if (followupOp === "write") {
  writeAntigravityCatalogCache(cmd, snapshot, workerEnv, cwdPath);
} else if (followupOp === "clear") {
  clearAntigravityCatalogCache(cmd, workerEnv);
}
writeFileSync(donePath, String(Date.now()));
`,
  );

  const opWorkerScript = join(root, "catalog-op.ts");
  writeFileSync(
    opWorkerScript,
    `
import { writeFileSync } from "node:fs";
import {
  clearAntigravityCatalogCache,
  writeAntigravityCatalogCache,
  writeAntigravitySkillsCache,
} from ${JSON.stringify(catalogModule)};
const [stateDir, homeDir, profile, cwdPath, op, plan, skillName, initiatedPath] = process.argv.slice(2);
const workerEnv = { KITE_HARNESS_STATE_DIR: stateDir, HOME: homeDir };
const cmd = ["/usr/bin/agy", "acp", "--profile=" + profile];
const snapshot = {
  models: [
    {
      model: "gemini-4-neon",
      displayName: "Gemini 4 Neon",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text"],
      supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
      defaultReasoningEffort: "high",
    },
  ],
  currentModel: "gemini-4-neon",
  currentEffort: "high",
  plan,
  skills: [{ name: skillName, description: skillName, path: "/" + skillName, enabled: true as const }],
};
if (op === "write") {
  writeAntigravityCatalogCache(cmd, snapshot, workerEnv, cwdPath);
} else if (op === "write-skills") {
  writeAntigravitySkillsCache(cmd, snapshot.skills, workerEnv, cwdPath);
} else if (op === "clear") {
  clearAntigravityCatalogCache(cmd, workerEnv);
}
if (initiatedPath) writeFileSync(initiatedPath, String(Date.now()));
`,
  );

  const waitForFile = async (filePath: string) => {
    for (let i = 0; i < 200 && !existsSync(filePath); i++) await Bun.sleep(10);
    expect(existsSync(filePath)).toBe(true);
  };
  const pauseProc = (proc: Bun.Subprocess) => {
    if (process.platform !== "win32") process.kill(proc.pid, "SIGSTOP");
  };
  const resumeProc = (proc: Bun.Subprocess) => {
    if (process.platform !== "win32") process.kill(proc.pid, "SIGCONT");
  };
  const spawned: Bun.Subprocess[] = [];
  const holdThenFollowup = async (
    lockPath: string,
    tag: string,
    profile: string,
    followupOp: "write" | "clear",
    plan = "",
    skillName = "",
  ) => {
    const readyPath = join(root, `${tag}.ready`);
    const releasePath = join(root, `${tag}.release`);
    const donePath = join(root, `${tag}.done`);
    const proc = Bun.spawn(
      [
        process.execPath,
        lockAndFollowupScript,
        lockPath,
        readyPath,
        releasePath,
        donePath,
        harnessDir,
        root,
        profile,
        cwd,
        followupOp,
        plan,
        skillName,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(proc);
    await waitForFile(readyPath);
    return {
      releaseAndRunFollowup: async () => {
        writeFileSync(releasePath, "go");
        await waitForFile(donePath);
        expect(await proc.exited).toBe(0);
      },
    };
  };

  try {
    // 0. Same-process rapid clear() immediately followed by write() in the same ms works cleanly.
    const cmdSame = ["/usr/bin/agy", "acp", "--profile=same-proc"];
    const sameSnap = {
      models: [
        {
          model: "gemini-4-neon",
          displayName: "Gemini 4 Neon",
          description: "",
          hidden: false,
          isDefault: true,
          inputModalities: ["text"],
          supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
          defaultReasoningEffort: "high",
        },
      ],
      currentModel: "gemini-4-neon",
      currentEffort: "high",
      plan: "After Clear",
      skills: [
        { name: "fresh-skill", description: "Fresh", path: "/fresh-skill", enabled: true as const },
      ],
    };
    writeAntigravityCatalogCache(cmdSame, { ...sameSnap, plan: "Before Clear" }, env, cwd);
    clearAntigravityCatalogCache(cmdSame, env);
    expect(
      readAntigravityCatalogCache(cmdSame, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
    ).toBeNull();
    writeAntigravityCatalogCache(cmdSame, sameSnap, env, cwd);
    expect(
      readAntigravityCatalogCache(cmdSame, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
    ).toEqual(sameSnap);

    // 1. Delayed old write (at = T) retries strictly AFTER independent process writes newer catalog & skills (at = T+35):
    //    newer catalog & skills must be preserved and timestamps must never regress.
    const cmd1 = ["/usr/bin/agy", "acp", "--profile=repro1"];
    const lock1 = antigravityCatalogCachePath(cmd1, env).replace(/\.json$/, ".lock");
    const holder1 = await holdThenFollowup(lock1, "r1", "repro1", "write", "New Plan", "new-skill");
    const oldInit1 = join(root, "r1-old.init");
    const oldWriter1 = Bun.spawn(
      [
        process.execPath,
        opWorkerScript,
        harnessDir,
        root,
        "repro1",
        cwd,
        "write",
        "Old Plan",
        "old-skill",
        oldInit1,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(oldWriter1);
    await waitForFile(oldInit1);
    // Freeze oldWriter1 while it holds a queued retry (observedRev = 0) so holder1's
    // unlock -> write strictly commits before oldWriter1's retry executes.
    pauseProc(oldWriter1);
    await holder1.releaseAndRunFollowup();
    const catalogAtAfterNew = Number(
      object(parse(readFileSync(antigravityCatalogCachePath(cmd1, env), "utf8"))).at,
    );
    const skillsAtAfterNew = Number(
      object(parse(readFileSync(antigravitySkillsCachePath(cmd1, env, cwd), "utf8"))).at,
    );
    expect(oldWriter1.exitCode).toBeNull();
    // Resume oldWriter1 so its retry runs strictly AFTER the newer write; newer data must remain intact.
    resumeProc(oldWriter1);
    expect(await oldWriter1.exited).toBe(0);
    const afterRepro1 = readAntigravityCatalogCache(
      cmd1,
      env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      cwd,
    );
    expect(afterRepro1?.plan).toBe("New Plan");
    expect(afterRepro1?.skills?.map((s) => s.name)).toEqual(["new-skill"]);
    expect(
      Number(object(parse(readFileSync(antigravityCatalogCachePath(cmd1, env), "utf8"))).at),
    ).toBeGreaterThanOrEqual(catalogAtAfterNew);
    expect(
      Number(object(parse(readFileSync(antigravitySkillsCachePath(cmd1, env, cwd), "utf8"))).at),
    ).toBeGreaterThanOrEqual(skillsAtAfterNew);

    // 2. Delayed old clear (clearAt = T) retries strictly AFTER independent process writes newer valid catalog & skills:
    //    newer valid catalog & skills must NOT be deleted.
    const cmd2 = ["/usr/bin/agy", "acp", "--profile=repro2"];
    const lock2 = antigravityCatalogCachePath(cmd2, env).replace(/\.json$/, ".lock");
    writeAntigravityCatalogCache(cmd2, { ...sameSnap, plan: "Stale Seed" }, env, cwd);
    const holder2 = await holdThenFollowup(
      lock2,
      "r2",
      "repro2",
      "write",
      "Newer Valid",
      "newer-skill",
    );
    const oldClearInit2 = join(root, "r2-clear.init");
    const oldClearer2 = Bun.spawn(
      [
        process.execPath,
        opWorkerScript,
        harnessDir,
        root,
        "repro2",
        cwd,
        "clear",
        "",
        "",
        oldClearInit2,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(oldClearer2);
    await waitForFile(oldClearInit2);
    pauseProc(oldClearer2);
    await holder2.releaseAndRunFollowup();
    expect(oldClearer2.exitCode).toBeNull();
    resumeProc(oldClearer2);
    expect(await oldClearer2.exited).toBe(0);
    const afterRepro2 = readAntigravityCatalogCache(
      cmd2,
      env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      cwd,
    );
    expect(afterRepro2?.plan).toBe("Newer Valid");
    expect(afterRepro2?.skills?.map((s) => s.name)).toEqual(["newer-skill"]);

    // 3. Delayed old write (catalog + skills, opAt = T) retries strictly AFTER independent process clears (clearAt = T+35):
    //    cleared cache must NEVER be resurrected (neither catalog nor skills).
    const cmd3 = ["/usr/bin/agy", "acp", "--profile=repro3"];
    const lock3 = antigravityCatalogCachePath(cmd3, env).replace(/\.json$/, ".lock");
    const holder3 = await holdThenFollowup(lock3, "r3", "repro3", "clear");
    const oldWriteInit3 = join(root, "r3-write.init");
    const oldSkillsInit3 = join(root, "r3-skills.init");
    const oldWriter3 = Bun.spawn(
      [
        process.execPath,
        opWorkerScript,
        harnessDir,
        root,
        "repro3",
        cwd,
        "write",
        "Zombie Plan",
        "zombie-skill",
        oldWriteInit3,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    const oldSkillsWriter3 = Bun.spawn(
      [
        process.execPath,
        opWorkerScript,
        harnessDir,
        root,
        "repro3",
        cwd,
        "write-skills",
        "",
        "zombie-skill-2",
        oldSkillsInit3,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(oldWriter3, oldSkillsWriter3);
    await waitForFile(oldWriteInit3);
    await waitForFile(oldSkillsInit3);
    pauseProc(oldWriter3);
    pauseProc(oldSkillsWriter3);
    await holder3.releaseAndRunFollowup();
    expect(oldWriter3.exitCode).toBeNull();
    expect(oldSkillsWriter3.exitCode).toBeNull();
    resumeProc(oldWriter3);
    resumeProc(oldSkillsWriter3);
    expect(await oldWriter3.exited).toBe(0);
    expect(await oldSkillsWriter3.exited).toBe(0);
    expect(
      readAntigravityCatalogCache(cmd3, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
    ).toBeNull();
    expect(existsSync(antigravityCatalogCachePath(cmd3, env))).toBe(false);
    expect(existsSync(antigravitySkillsCachePath(cmd3, env, cwd))).toBe(false);
  } finally {
    for (const proc of spawned) {
      try {
        proc.kill("SIGKILL");
      } catch {
        /* already exited */
      }
    }
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache revision fence handles same-ms cross-process clear races and 5s backward clock jumps", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-rev-fence-"));
  const harnessDir = join(root, "harnesses");
  const cwd = join(root, "workspace");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(cwd, { recursive: true });
  const env = { KITE_HARNESS_STATE_DIR: harnessDir, HOME: root };
  const runtimeModule = resolve("packages/runtime/src/index.ts");
  const catalogModule = resolve("packages/providers/src/antigravity-catalog.ts");
  const pinnedNow = Date.now();
  const baseModels = [
    {
      model: "gemini-4-neon",
      displayName: "Gemini 4 Neon",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text"],
      supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
      defaultReasoningEffort: "high",
    },
  ];
  const spawned: Bun.Subprocess[] = [];
  const waitForFile = async (filePath: string) => {
    for (let i = 0; i < 200 && !existsSync(filePath); i++) await Bun.sleep(10);
    expect(existsSync(filePath)).toBe(true);
  };

  try {
    // 1. Same-millisecond cross-process race (both processes pin Date.now() to identical T):
    //    Process A writes catalog at T, queues delayed skills at identical T while flock is held,
    //    Process B calls clear() at identical T -> Process A's delayed skills MUST NOT resurrect
    //    even after a fresh models-only catalog is subsequently written at T.
    const sameMsWorker = join(root, "same-ms-worker.ts");
    writeFileSync(
      sameMsWorker,
      `
import { existsSync, writeFileSync } from "node:fs";
import { tryLock } from ${JSON.stringify(runtimeModule)};
import {
  clearAntigravityCatalogCache,
  writeAntigravityCatalogCache,
  writeAntigravitySkillsCache,
} from ${JSON.stringify(catalogModule)};
const [role, pinnedTsStr, stateDir, homeDir, cwdPath, lockPath, sig1, sig2, sig3] = process.argv.slice(2);
const pinnedTs = Number(pinnedTsStr);
Date.now = () => pinnedTs;
const workerEnv = { KITE_HARNESS_STATE_DIR: stateDir, HOME: homeDir };
const cmd = ["/usr/bin/agy", "acp", "--profile=same-ms"];
const models = ${JSON.stringify(baseModels)};
if (role === "proc-a") {
  // Step 1: Write catalog at pinnedTs, signal parent so lock holder grabs flock.
  writeAntigravityCatalogCache(
    cmd,
    { models, currentModel: "gemini-4-neon", currentEffort: "high", plan: "Initial A" },
    workerEnv,
    cwdPath,
  );
  writeFileSync(sig1, "catalog-written");
  for (let i = 0; i < 300 && !existsSync(sig2); i++) await Bun.sleep(10);
  // Step 2: Queue delayed skills write at the EXACT same wall-clock millisecond pinnedTs while flock is held.
  writeAntigravitySkillsCache(
    cmd,
    [{ name: "stale-same-ms-skill", description: "Must not resurrect", path: "/stale", enabled: true }],
    workerEnv,
    cwdPath,
  );
  writeFileSync(sig3, "skills-queued");
} else if (role === "proc-b") {
  const unlock = tryLock(lockPath);
  if (!unlock) process.exit(2);
  writeFileSync(sig1, "locked");
  for (let i = 0; i < 300 && !existsSync(sig2); i++) await Bun.sleep(10);
  unlock();
  // Clear at the EXACT same pinnedTs millisecond!
  clearAntigravityCatalogCache(cmd, workerEnv);
  writeFileSync(sig3, "cleared");
}
`,
    );

    const cmdSameMs = ["/usr/bin/agy", "acp", "--profile=same-ms"];
    const lockSameMs = antigravityCatalogCachePath(cmdSameMs, env).replace(/\.json$/, ".lock");
    const aCatDone = join(root, "a-cat.done");
    const bLocked = join(root, "b-locked.done");
    const aSkillsQueued = join(root, "a-skills.queued");
    const bRelease = join(root, "b-release.go");
    const bCleared = join(root, "b-cleared.done");

    const procA = Bun.spawn(
      [
        process.execPath,
        sameMsWorker,
        "proc-a",
        String(pinnedNow),
        harnessDir,
        root,
        cwd,
        lockSameMs,
        aCatDone,
        bLocked,
        aSkillsQueued,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(procA);
    await waitForFile(aCatDone);

    const procB = Bun.spawn(
      [
        process.execPath,
        sameMsWorker,
        "proc-b",
        String(pinnedNow),
        harnessDir,
        root,
        cwd,
        lockSameMs,
        bLocked,
        bRelease,
        bCleared,
      ],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    spawned.push(procB);
    await waitForFile(aSkillsQueued);
    // Freeze procA after its same-ms skills write contended and queued a retry,
    // guaranteeing procB's same-ms clear commits strictly before procA retries.
    if (process.platform !== "win32") process.kill(procA.pid, "SIGSTOP");
    writeFileSync(bRelease, "go");
    await waitForFile(bCleared);
    expect(await procB.exited).toBe(0);
    expect(procA.exitCode).toBeNull();
    if (process.platform !== "win32") process.kill(procA.pid, "SIGCONT");
    expect(await procA.exited).toBe(0);

    expect(
      readAntigravityCatalogCache(cmdSameMs, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
    ).toBeNull();
    expect(existsSync(antigravitySkillsCachePath(cmdSameMs, env, cwd))).toBe(false);

    // Even after writing a new models-only catalog at identical T, stale skills must NOT appear.
    const nowSpySame = spyOn(Date, "now").mockReturnValue(pinnedNow);
    try {
      writeAntigravityCatalogCache(
        cmdSameMs,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Post-Clear Models Only",
        },
        env,
        cwd,
      );
      const postClear = readAntigravityCatalogCache(
        cmdSameMs,
        env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        cwd,
      );
      expect(postClear?.plan).toBe("Post-Clear Models Only");
      expect(postClear?.skills).toBeUndefined();
    } finally {
      nowSpySame.mockRestore();
    }

    // 2. 5-second backward clock jump (NTP step): both clear() and newer write cleanly supersede the T file,
    //    even after wall clock later recovers back to T.
    const cmdNtpClear = ["/usr/bin/agy", "acp", "--profile=ntp-clear"];
    const cmdNtpWrite = ["/usr/bin/agy", "acp", "--profile=ntp-write"];
    let mockClock = pinnedNow;
    const ntpSpy = spyOn(Date, "now").mockImplementation(() => mockClock);
    try {
      // 2a. Write at T, step clock back 5s to T - 5000, clear -> must delete and stay cleared at T.
      writeAntigravityCatalogCache(
        cmdNtpClear,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Before NTP Clear",
          skills: [{ name: "pre-ntp", description: "Pre", path: "/pre-ntp", enabled: true }],
        },
        env,
        cwd,
      );
      mockClock = pinnedNow - 5_000;
      clearAntigravityCatalogCache(cmdNtpClear, env);
      expect(
        readAntigravityCatalogCache(cmdNtpClear, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
      ).toBeNull();
      expect(existsSync(antigravityCatalogCachePath(cmdNtpClear, env))).toBe(false);
      expect(existsSync(antigravitySkillsCachePath(cmdNtpClear, env, cwd))).toBe(false);
      mockClock = pinnedNow;
      expect(
        readAntigravityCatalogCache(cmdNtpClear, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
      ).toBeNull();

      // 2b. Write at T, step clock back 5s to T - 5000, write newer catalog+skills -> supersedes at T-5000 AND T.
      writeAntigravityCatalogCache(
        cmdNtpWrite,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Before NTP Write",
          skills: [{ name: "old-ntp", description: "Old", path: "/old-ntp", enabled: true }],
        },
        env,
        cwd,
      );
      mockClock = pinnedNow - 5_000;
      writeAntigravityCatalogCache(
        cmdNtpWrite,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "After NTP Write",
          skills: [{ name: "new-ntp", description: "New", path: "/new-ntp", enabled: true }],
        },
        env,
        cwd,
      );
      const atSteppedBack = readAntigravityCatalogCache(
        cmdNtpWrite,
        env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        cwd,
      );
      expect(atSteppedBack?.plan).toBe("After NTP Write");
      expect(atSteppedBack?.skills?.map((s) => s.name)).toEqual(["new-ntp"]);
      mockClock = pinnedNow;
      const atRecovered = readAntigravityCatalogCache(
        cmdNtpWrite,
        env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        cwd,
      );
      expect(atRecovered?.plan).toBe("After NTP Write");
      expect(atRecovered?.skills?.map((s) => s.name)).toEqual(["new-ntp"]);

      // 3. Deleting or corrupting .meta while versioned cache files exist self-heals on next write/clear.
      const metaPath = antigravityCatalogCachePath(cmdNtpWrite, env).replace(/\.json$/, ".meta");
      rmSync(metaPath, { force: true });
      writeAntigravityCatalogCache(
        cmdNtpWrite,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Healed After Missing Meta",
        },
        env,
        cwd,
      );
      expect(
        readAntigravityCatalogCache(cmdNtpWrite, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd)?.plan,
      ).toBe("Healed After Missing Meta");
      writeFileSync(metaPath, "{corrupt");
      clearAntigravityCatalogCache(cmdNtpWrite, env);
      expect(
        readAntigravityCatalogCache(cmdNtpWrite, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
      ).toBeNull();
      expect(existsSync(antigravityCatalogCachePath(cmdNtpWrite, env))).toBe(false);
    } finally {
      ntpSpy.mockRestore();
    }
  } finally {
    for (const proc of spawned) {
      try {
        proc.kill("SIGKILL");
      } catch {
        /* already exited */
      }
    }
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity permission-switch restart fails closed when pinned sessionCwd is replaced with symlink or recreated directory", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-cwd-identity-"));
  const projA = join(root, "proj-a");
  const projAMoved = join(root, "proj-a-moved");
  const projB = join(root, "proj-b");
  const projC = join(root, "proj-c");
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  mkdirSync(projC, { recursive: true });

  const makeMock = (traceFile: string) => {
    const script = join(root, `mock-${crypto.randomUUID()}.ts`);
    writeFileSync(
      script,
      `
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
appendFileSync(${JSON.stringify(traceFile)}, JSON.stringify({ cwd: process.cwd() }) + "\\n");
let sid = "";
const configOptions = [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: "gemini-pro",
    options: [{ value: "gemini-pro", name: "gemini-pro" }],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: "low",
    options: [{ value: "low", name: "low" }],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string; params?: Record<string, unknown> };
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    sid = crypto.randomUUID();
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions,
        models: { availableModels: [{ modelId: "gemini-pro-low", name: "Gemini Pro (Low)" }] },
      },
    });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: sid ? [{ sessionId: sid }] : [] } });
  }
}
`,
    );
    return script;
  };

  try {
    // Case A: projA moved away and replaced with symlink projA -> projB.
    const traceA = join(root, "trace-a.jsonl");
    const agyA = new Antigravity({
      command: [process.execPath, makeMock(traceA)],
      cwd: projA,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: () => {},
    });
    try {
      await agyA.initialize();
      renameSync(projA, projAMoved);
      symlinkSync(projB, projA);
      agyA.prepare();
      await expect(agyA.configure({ tool_permission: "default" })).rejects.toThrow(
        "pinned session working directory unavailable",
      );
      await expect(agyA.rateLimits()).rejects.toThrow(
        "pinned session working directory unavailable",
      );
      expect(agyA.settings.find((s) => s.id === "tool_permission")?.currentValue).toBe("turbo");
      expect(readFileSync(traceA, "utf8").trim().split("\n")).toHaveLength(1);
    } finally {
      agyA.close();
      await agyA.rpc.child.exited;
    }

    // Case B: projC deleted and recreated with a brand-new directory inode at the exact same path.
    const traceC = join(root, "trace-c.jsonl");
    const agyC = new Antigravity({
      command: [process.execPath, makeMock(traceC)],
      cwd: projC,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: () => {},
    });
    try {
      await agyC.initialize();
      rmSync(projC, { recursive: true, force: true });
      mkdirSync(projC, { recursive: true });
      agyC.prepare();
      await expect(agyC.configure({ tool_permission: "default" })).rejects.toThrow(
        "pinned session working directory unavailable",
      );
      expect(agyC.settings.find((s) => s.id === "tool_permission")?.currentValue).toBe("turbo");
      expect(readFileSync(traceC, "utf8").trim().split("\n")).toHaveLength(1);
    } finally {
      agyC.close();
      await agyC.rpc.child.exited;
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity catalog cache epoch fence blocks post-clear .meta loss resurrection and self-heals contended ops", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-epoch-fence-"));
  const harnessDir = join(root, "harnesses");
  const cwd = join(root, "workspace");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(cwd, { recursive: true });
  const env = { KITE_HARNESS_STATE_DIR: harnessDir, HOME: root };
  const runtimeModule = resolve("packages/runtime/src/index.ts");
  const catalogModule = resolve("packages/providers/src/antigravity-catalog.ts");
  const baseModels = [
    {
      model: "gemini-4-neon",
      displayName: "Gemini 4 Neon",
      description: "",
      hidden: false,
      isDefault: true,
      inputModalities: ["text"],
      supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
      defaultReasoningEffort: "high",
    },
  ];
  const waitForFile = async (filePath: string) => {
    for (let i = 0; i < 200 && !existsSync(filePath); i++) await Bun.sleep(10);
    expect(existsSync(filePath)).toBe(true);
  };
  const spawned: Bun.Subprocess[] = [];

  const holdScript = join(root, "hold.ts");
  writeFileSync(
    holdScript,
    `
import { existsSync, writeFileSync } from "node:fs";
import { tryLock } from ${JSON.stringify(runtimeModule)};
const [lockPath, readyPath, releasePath, donePath] = process.argv.slice(2);
const unlock = tryLock(lockPath);
if (!unlock) process.exit(2);
writeFileSync(readyPath, "locked");
for (let i = 0; i < 400 && !existsSync(releasePath); i++) await Bun.sleep(10);
unlock();
writeFileSync(donePath, "unlocked");
`,
  );

  const opScript = join(root, "op.ts");
  writeFileSync(
    opScript,
    `
import { writeFileSync } from "node:fs";
import {
  clearAntigravityCatalogCache,
  writeAntigravityCatalogCache,
  writeAntigravitySkillsCache,
} from ${JSON.stringify(catalogModule)};
const [stateDir, homeDir, profile, cwdPath, op, plan, skillName, initPath] = process.argv.slice(2);
const workerEnv = { KITE_HARNESS_STATE_DIR: stateDir, HOME: homeDir };
const cmd = ["/usr/bin/agy", "acp", "--profile=" + profile];
const models = ${JSON.stringify(baseModels)};
if (op === "write") {
  writeAntigravityCatalogCache(
    cmd,
    {
      models,
      currentModel: "gemini-4-neon",
      currentEffort: "high",
      plan,
      skills: [{ name: skillName, description: skillName, path: "/" + skillName, enabled: true }],
    },
    workerEnv,
    cwdPath,
  );
} else if (op === "write-skills") {
  writeAntigravitySkillsCache(
    cmd,
    [{ name: skillName, description: skillName, path: "/" + skillName, enabled: true }],
    workerEnv,
    cwdPath,
  );
} else if (op === "clear") {
  clearAntigravityCatalogCache(cmd, workerEnv);
}
writeFileSync(initPath, "init");
`,
  );

  const spawnHolder = async (lockPath: string, tag: string) => {
    const ready = join(root, `${tag}.ready`);
    const release = join(root, `${tag}.release`);
    const done = join(root, `${tag}.done`);
    const proc = Bun.spawn([process.execPath, holdScript, lockPath, ready, release, done], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    spawned.push(proc);
    await waitForFile(ready);
    return async () => {
      writeFileSync(release, "go");
      await waitForFile(done);
      expect(await proc.exited).toBe(0);
    };
  };

  try {
    // Scenario A (both deleted .meta and corrupted .meta after clear() while old skills write is queued):
    // delayed skills retry must observe a brand-new epoch and NEVER resurrect old-late-skill.
    for (const mode of ["delete-meta", "corrupt-meta"] as const) {
      const profile = `epoch-a-${mode}`;
      const cmd = ["/usr/bin/agy", "acp", `--profile=${profile}`];
      const catalogPath = antigravityCatalogCachePath(cmd, env);
      const lockPath = catalogPath.replace(/\.json$/, ".lock");
      const metaPath = catalogPath.replace(/\.json$/, ".meta");
      const skillsPath = antigravitySkillsCachePath(cmd, env, cwd);

      writeAntigravityCatalogCache(
        cmd,
        { models: baseModels, currentModel: "gemini-4-neon", currentEffort: "high", plan: "Seed" },
        env,
        cwd,
      );
      expect(existsSync(metaPath)).toBe(true);
      const releaseHolder = await spawnHolder(lockPath, mode);

      const initPath = join(root, `${mode}.init`);
      const lateSkillsProc = Bun.spawn(
        [
          process.execPath,
          opScript,
          harnessDir,
          root,
          profile,
          cwd,
          "write-skills",
          "",
          "old-late-skill",
          initPath,
        ],
        { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      );
      spawned.push(lateSkillsProc);
      await waitForFile(initPath);
      if (process.platform !== "win32") process.kill(lateSkillsProc.pid, "SIGSTOP");

      await releaseHolder();
      clearAntigravityCatalogCache(cmd, env);
      expect(existsSync(catalogPath)).toBe(false);
      expect(existsSync(skillsPath)).toBe(false);

      if (mode === "delete-meta") {
        rmSync(metaPath, { force: true });
      } else {
        writeFileSync(metaPath, "{corrupt");
      }

      expect(lateSkillsProc.exitCode).toBeNull();
      if (process.platform !== "win32") process.kill(lateSkillsProc.pid, "SIGCONT");
      expect(await lateSkillsProc.exited).toBe(0);

      expect(existsSync(skillsPath)).toBe(false);
      expect(
        readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
      ).toBeNull();

      // Even after writing a fresh models-only catalog, old-late-skill must never appear.
      writeAntigravityCatalogCache(
        cmd,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: `Fresh ${mode}`,
        },
        env,
        cwd,
      );
      const fresh = readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd);
      expect(fresh?.plan).toBe(`Fresh ${mode}`);
      expect(fresh?.skills).toBeUndefined();
    }

    // Scenario A2 (Round 8): A queues delayed skills -> B calls clear() -> B writes fresh models-only catalog
    // -> .meta is deleted or corrupted -> A retries -> BOTH epoch rotation and persisted clearedRev block resurrection.
    for (const mode of ["delete-meta", "corrupt-meta"] as const) {
      const profile = `epoch-a2-${mode}`;
      const cmd = ["/usr/bin/agy", "acp", `--profile=${profile}`];
      const catalogPath = antigravityCatalogCachePath(cmd, env);
      const lockPath = catalogPath.replace(/\.json$/, ".lock");
      const metaPath = catalogPath.replace(/\.json$/, ".meta");
      const skillsPath = antigravitySkillsCachePath(cmd, env, cwd);

      writeAntigravityCatalogCache(
        cmd,
        { models: baseModels, currentModel: "gemini-4-neon", currentEffort: "high", plan: "Seed" },
        env,
        cwd,
      );
      const epochBeforeClear = String(object(parse(readFileSync(metaPath, "utf8"))).epoch);
      const releaseHolder = await spawnHolder(lockPath, `a2-${mode}`);

      const initPath = join(root, `a2-${mode}.init`);
      const lateSkillsProc = Bun.spawn(
        [
          process.execPath,
          opScript,
          harnessDir,
          root,
          profile,
          cwd,
          "write-skills",
          "",
          "old-late-skill",
          initPath,
        ],
        { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      );
      spawned.push(lateSkillsProc);
      await waitForFile(initPath);
      if (process.platform !== "win32") process.kill(lateSkillsProc.pid, "SIGSTOP");

      await releaseHolder();
      clearAntigravityCatalogCache(cmd, env);
      const epochAfterClear = String(object(parse(readFileSync(metaPath, "utf8"))).epoch);
      expect(epochAfterClear).not.toBe(epochBeforeClear);

      // B writes a fresh models-only catalog BEFORE .meta is deleted/corrupted.
      writeAntigravityCatalogCache(
        cmd,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: `Models Only ${mode}`,
        },
        env,
        cwd,
      );
      const rawCatalog = object(parse(readFileSync(catalogPath, "utf8")));
      expect(rawCatalog.epoch).toBe(epochAfterClear);
      expect(typeof rawCatalog.clearedRev).toBe("number");
      expect(Number(rawCatalog.clearedRev)).toBeGreaterThanOrEqual(2);

      if (mode === "delete-meta") {
        rmSync(metaPath, { force: true });
      } else {
        writeFileSync(metaPath, "{corrupt");
      }

      expect(lateSkillsProc.exitCode).toBeNull();
      if (process.platform !== "win32") process.kill(lateSkillsProc.pid, "SIGCONT");
      expect(await lateSkillsProc.exited).toBe(0);

      expect(existsSync(skillsPath)).toBe(false);
      const afterRetry = readAntigravityCatalogCache(
        cmd,
        env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        cwd,
      );
      expect(afterRetry?.plan).toBe(`Models Only ${mode}`);
      expect(afterRetry?.skills).toBeUndefined();
    }

    // Scenario B1: .meta deleted while rev=1 seed data exists and flock is held -> contended clear() succeeds.
    {
      const profile = "epoch-b1-clear";
      const cmd = ["/usr/bin/agy", "acp", `--profile=${profile}`];
      const catalogPath = antigravityCatalogCachePath(cmd, env);
      const lockPath = catalogPath.replace(/\.json$/, ".lock");
      const metaPath = catalogPath.replace(/\.json$/, ".meta");
      const skillsPath = antigravitySkillsCachePath(cmd, env, cwd);

      writeAntigravityCatalogCache(
        cmd,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Seed B1",
          skills: [{ name: "seed-b1", description: "Seed", path: "/seed-b1", enabled: true }],
        },
        env,
        cwd,
      );
      rmSync(metaPath, { force: true });

      const releaseHolder = await spawnHolder(lockPath, "b1");
      const initPath = join(root, "b1.init");
      const clearProc = Bun.spawn(
        [process.execPath, opScript, harnessDir, root, profile, cwd, "clear", "", "", initPath],
        { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      );
      spawned.push(clearProc);
      await waitForFile(initPath);
      expect(clearProc.exitCode).toBeNull();
      await releaseHolder();
      expect(await clearProc.exited).toBe(0);

      expect(
        readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd),
      ).toBeNull();
      expect(existsSync(catalogPath)).toBe(false);
      expect(existsSync(skillsPath)).toBe(false);
    }

    // Scenario B2: .meta corrupted while rev=1 seed data exists and flock is held -> contended write() succeeds.
    {
      const profile = "epoch-b2-write";
      const cmd = ["/usr/bin/agy", "acp", `--profile=${profile}`];
      const catalogPath = antigravityCatalogCachePath(cmd, env);
      const lockPath = catalogPath.replace(/\.json$/, ".lock");
      const metaPath = catalogPath.replace(/\.json$/, ".meta");

      writeAntigravityCatalogCache(
        cmd,
        {
          models: baseModels,
          currentModel: "gemini-4-neon",
          currentEffort: "high",
          plan: "Seed B2",
          skills: [{ name: "seed-b2", description: "Seed", path: "/seed-b2", enabled: true }],
        },
        env,
        cwd,
      );
      writeFileSync(metaPath, "{corrupt");

      const releaseHolder = await spawnHolder(lockPath, "b2");
      const initPath = join(root, "b2.init");
      const writeProc = Bun.spawn(
        [
          process.execPath,
          opScript,
          harnessDir,
          root,
          profile,
          cwd,
          "write",
          "Updated B2",
          "updated-b2",
          initPath,
        ],
        { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      );
      spawned.push(writeProc);
      await waitForFile(initPath);
      expect(writeProc.exitCode).toBeNull();
      await releaseHolder();
      expect(await writeProc.exited).toBe(0);

      const updated = readAntigravityCatalogCache(cmd, env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, cwd);
      expect(updated?.plan).toBe("Updated B2");
      expect(updated?.skills?.map((s) => s.name)).toEqual(["updated-b2"]);
    }
  } finally {
    for (const proc of spawned) {
      try {
        proc.kill("SIGKILL");
      } catch {
        /* already exited */
      }
    }
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity blocks delayed onUpdate skills cache poisoning on symlink swap, enforces cwdDev/cwdIno on skills reads, and verifies cwd across AcpAdapter boundaries", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-2-"));
  const harnessDir = join(root, "harnesses");
  const sessionStateDir = join(harnessDir, "sess-1");
  const projA = join(root, "proj-a");
  const projAMoved = join(root, "proj-a-moved");
  const projB = join(root, "proj-b");
  const projC = join(root, "proj-c");
  const projD = join(root, "proj-d");
  const projDMoved = join(root, "proj-d-moved");
  mkdirSync(sessionStateDir, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  mkdirSync(projC, { recursive: true });
  mkdirSync(projD, { recursive: true });

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;

  try {
    // Case A: Delayed available_commands_update after projA -> projB symlink swap must NEVER poison projB's cache,
    // and skills() must fail closed.
    const emitTrigger = join(root, "emit-late-skills.go");
    const emittedDone = join(root, "emit-late-skills.done");
    const mockLate = join(root, "mock-late-skills.ts");
    writeFileSync(
      mockLate,
      `
import { existsSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let sid = "";
const configOptions = [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: "gemini-pro",
    options: [{ value: "gemini-pro", name: "gemini-pro" }],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: "low",
    options: [{ value: "low", name: "low" }],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string };
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    sid = crypto.randomUUID();
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions,
        models: { availableModels: [{ modelId: "gemini-pro-low", name: "Gemini Pro (Low)" }] },
      },
    });
    void (async () => {
      for (let i = 0; i < 400 && !existsSync(${JSON.stringify(emitTrigger)}); i++) {
        await Bun.sleep(10);
      }
      if (existsSync(${JSON.stringify(emitTrigger)})) {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "available_commands_update",
              availableCommands: [{ name: "original-projA-late", description: "Late from projA" }],
            },
          },
        });
        writeFileSync(${JSON.stringify(emittedDone)}, "sent");
      }
    })();
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: sid ? [{ sessionId: sid }] : [] } });
  }
}
`,
    );

    const pinnedA = capturePinnedCwdIdentity(projA);
    expect(pinnedA).toBeDefined();
    const cmdA = [process.execPath, mockLate];
    const agyA = new Antigravity({
      command: cmdA,
      cwd: projA,
      stateDir: sessionStateDir,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: () => {},
    });
    try {
      await agyA.initialize();
      renameSync(projA, projAMoved);
      symlinkSync(projB, projA);
      // Trigger delayed available_commands_update from the live native process after projA -> projB swap.
      writeFileSync(emitTrigger, "emit");
      for (let i = 0; i < 200 && !existsSync(emittedDone); i++) await Bun.sleep(10);
      expect(existsSync(emittedDone)).toBe(true);
      await Bun.sleep(40);

      // projB's skills cache must remain completely untouched (not poisoned with original-projA-late).
      expect(existsSync(antigravitySkillsCachePath(cmdA, process.env, projB))).toBe(false);
      expect(
        readAntigravityCatalogCache(cmdA, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, projB)
          ?.skills,
      ).toBeUndefined();

      // Direct pinned write API also refuses to follow projA -> projB symlink.
      writeAntigravitySkillsCache(
        cmdA,
        [
          {
            name: "direct-projA-late",
            description: "Must not poison projB",
            path: "/direct-projA-late",
            enabled: true,
          },
        ],
        process.env,
        projA,
        pinnedA,
      );
      expect(existsSync(antigravitySkillsCachePath(cmdA, process.env, projB))).toBe(false);

      // Live skills() fails closed on replaced sessionCwd.
      await expect(agyA.skills([projA])).rejects.toThrow(
        "pinned session working directory unavailable",
      );
    } finally {
      agyA.close();
      await agyA.rpc.child.exited;
    }

    // Case B: Deleting & recreating projC invalidates cached skills 10/10 times (catching ext4 inode reuse
    // via cwdBirthtimeNs), while editing files inside projC keeps the skills cache valid.
    const cmdC = ["/usr/bin/agy", "acp", "--profile=inode-check"];
    const baseModelC = [
      {
        model: "gemini-pro",
        displayName: "Gemini Pro",
        description: "",
        hidden: false,
        isDefault: true,
        inputModalities: ["text"],
        supportedReasoningEfforts: [{ reasoningEffort: "low", description: "Low" }],
        defaultReasoningEffort: "low",
      },
    ];
    for (let round = 0; round < 10; round++) {
      const skillName = `old-projC-skill-${round}`;
      writeAntigravityCatalogCache(
        cmdC,
        {
          models: baseModelC,
          currentModel: "gemini-pro",
          currentEffort: "low",
          skills: [
            {
              name: skillName,
              description: "Old dir identity skill",
              path: `/${skillName}`,
              enabled: true,
            },
          ],
        },
        process.env,
        projC,
      );
      const pinnedC = capturePinnedCwdIdentity(projC);
      const skillsFileC = antigravitySkillsCachePath(cmdC, process.env, projC);
      const rawSkillsC = object(parse(readFileSync(skillsFileC, "utf8")));
      expect(typeof rawSkillsC.cwdDev).toBe("string");
      expect(typeof rawSkillsC.cwdIno).toBe("string");
      if (pinnedC?.birthtimeNs !== undefined) {
        expect(rawSkillsC.cwdBirthtimeNs).toBe(pinnedC.birthtimeNs);
      }
      // Creating/editing files inside projC preserves directory identity (including birthtimeNs) -> cache hit.
      writeFileSync(join(projC, `touch-${round}.txt`), "ok");
      expect(
        readAntigravityCatalogCache(
          cmdC,
          process.env,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          projC,
        )?.skills?.map((s) => s.name),
      ).toEqual([skillName]);

      // Rapid rm + mkdir (which frequently reuses the exact same inode on ext4) must ALWAYS miss cache.
      rmSync(projC, { recursive: true, force: true });
      mkdirSync(projC, { recursive: true });
      expect(
        readAntigravityCatalogCache(cmdC, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, projC)
          ?.skills,
      ).toBeUndefined();
    }

    // Case C (P1-3 hook): Swapping projD -> projB during session/set_config_option inside run()
    // is caught by Antigravity.verifyCwd() invoked from AcpAdapter.sendPrompt() before session/prompt.
    const promptLogD = join(root, "prompt-d.log");
    const mockSwapDuringSelect = join(root, "mock-swap-select.ts");
    writeFileSync(
      mockSwapDuringSelect,
      `
import { appendFileSync, renameSync, symlinkSync } from "node:fs";
import { createInterface } from "node:readline";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let sid = "";
let currentModel = "gemini-pro";
const makeConfig = () => [
  {
    id: "model",
    name: "Model",
    type: "select",
    currentValue: currentModel,
    options: [
      { value: "gemini-pro", name: "gemini-pro" },
      { value: "gemini-alt", name: "gemini-alt" },
    ],
  },
  {
    id: "thought_level",
    name: "Thinking Level",
    type: "select",
    currentValue: "low",
    options: [{ value: "low", name: "low" }],
  },
];
const rl = createInterface({ input: process.stdin });
for await (const line of rl) {
  if (!line.trim()) continue;
  const msg = JSON.parse(line) as { id?: unknown; method?: string; params?: Record<string, unknown> };
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Antigravity ACP Server", version: "1.5.16" },
        agentCapabilities: {
          promptCapabilities: { image: true },
          sessionCapabilities: { list: {}, resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    sid = crypto.randomUUID();
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        configOptions: makeConfig(),
        models: {
          availableModels: [
            { modelId: "gemini-pro-low", name: "Gemini Pro (Low)" },
            { modelId: "gemini-alt-low", name: "Gemini Alt (Low)" },
          ],
        },
      },
    });
  } else if (msg.method === "session/set_config_option") {
    if (msg.params?.configId === "model") {
      currentModel = String(msg.params.value);
      // Swap projD -> projB right during model selection, AFTER run()'s entry check and BEFORE sendPrompt().
      renameSync(${JSON.stringify(projD)}, ${JSON.stringify(projDMoved)});
      symlinkSync(${JSON.stringify(projB)}, ${JSON.stringify(projD)});
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: makeConfig() } });
  } else if (msg.method === "session/prompt") {
    appendFileSync(${JSON.stringify(promptLogD)}, "prompt-received\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: sid ? [{ sessionId: sid }] : [] } });
  }
}
`,
    );

    const agyD = new Antigravity({
      command: [process.execPath, mockSwapDuringSelect],
      cwd: projD,
      model: "gemini-pro",
      route: "fixture",
      event: () => {},
      permission: () => {
        throw new Error("unexpected permission request");
      },
      persist: () => {},
    });
    try {
      await agyD.initialize();
      agyD.prepare();
      await expect(
        agyD.run([{ type: "text", text: "should not send" }], "gemini-alt", "low"),
      ).rejects.toThrow("pinned session working directory unavailable");
      expect(existsSync(promptLogD)).toBe(false);
    } finally {
      agyD.close();
      await agyD.rpc.child.exited;
    }
  } finally {
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity fast-start serves cached catalog immediately, runs first turn after background boot, and handles interrupt/close/auth-failure cleanly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-fast-start-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  const prevDisableFastStart = process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;
  delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  const fixturePath = resolve("packages/host/test/fixtures/antigravity.ts");
  const makeSession = (
    name: string,
    id: string,
    extraEnv: string[],
  ): { dir: string; threadId: string; owner: Owner } => {
    const dir = join(harnessDir, name);
    mkdirSync(dir, { recursive: true });
    const threadId = crypto.randomUUID();
    writeFileSync(
      join(dir, "session.json"),
      JSON.stringify({
        id,
        thread: threadId,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: ["env", `HOME=${root}`, ...extraEnv, process.execPath, fixturePath],
      }),
    );
    return { dir, threadId, owner: new Owner(dir) };
  };
  const owners: Owner[] = [];
  try {
    // 1. Cold start populates host-local catalog cache (including skills).
    const cold = makeSession("cold", "1".repeat(32), ["KITE_FIXTURE_AGY_SIGNED_IN=1"]);
    owners.push(cold.owner);
    await cold.owner.initialize();
    // Wait briefly for available_commands_update to sync skills into cache.
    const slowCmd = [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      "KITE_FIXTURE_AGY_SLOW_LOGIN=1",
      process.execPath,
      fixturePath,
    ];
    for (let i = 0; i < 40; i++) {
      const c = readAntigravityCatalogCache(
        ["env", `HOME=${root}`, "KITE_FIXTURE_AGY_SIGNED_IN=1", process.execPath, fixturePath],
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        root,
      );
      if (c?.skills && c.skills.length > 0) break;
      await Bun.sleep(25);
    }
    const coldCache = readAntigravityCatalogCache(
      ["env", `HOME=${root}`, "KITE_FIXTURE_AGY_SIGNED_IN=1", process.execPath, fixturePath],
      process.env,
      ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
      root,
    );
    expect(coldCache).not.toBeNull();
    expect(coldCache?.skills?.map((s) => s.name)).toContain("kite");
    // Seed the identical cache snapshot for the slow-login command fingerprint.
    if (coldCache) writeAntigravityCatalogCache(slowCmd, coldCache, process.env, root);
    cold.owner.close();

    // 2. Fast-start with a 4.2s slow login finishes initialize() in <1s and serves metadata immediately.
    const fast = makeSession("fast", "2".repeat(32), [
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      "KITE_FIXTURE_AGY_SLOW_LOGIN=1",
    ]);
    owners.push(fast.owner);
    const t0 = performance.now();
    await fast.owner.initialize();
    const initMs = performance.now() - t0;
    expect(initMs).toBeLessThan(1500);

    // Immediate RPCs return from warm cache without waiting 4.2s.
    const initReply = object(await fast.owner.request("initialize", {}));
    expect(object(initReply.serverInfo).name).toBe("kite-harness");
    const modelsReply = object(await fast.owner.request("model/list", {}));
    expect(array(modelsReply.data).length).toBeGreaterThan(0);
    const configReply = object(await fast.owner.request("config/read", {}));
    expect(object(configReply.config).model).toBe("gemini-pro");
    const accountReply = object(await fast.owner.request("account/read", {}));
    expect(object(accountReply.account).planType).toBe("Google AI Ultra");
    const skillsReply = object(await fast.owner.request("skills/list", { cwds: [root] }));
    expect(array(object(array(skillsReply.data)[0]).skills).length).toBeGreaterThan(0);
    expect(performance.now() - t0).toBeLessThan(2000);

    // Submitting a turn while boot is still in-flight succeeds immediately and finishes once boot completes.
    const started = object(
      await fast.owner.request("turn/start", {
        threadId: fast.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "continue" }],
      }),
    );
    expect(object(started.turn).status).toBe("inProgress");
    for (let i = 0; i < 300; i++) {
      const state = object(parse(readFileSync(join(fast.dir, "state.json"), "utf8")));
      if (state.status === "done") break;
      await Bun.sleep(30);
    }
    expect(object(parse(readFileSync(join(fast.dir, "state.json"), "utf8"))).status).toBe("done");
    fast.owner.close();

    // 3. Interrupting a turn while background boot is still in-flight cancels promptly (no 4.2s hang).
    const interrupted = makeSession("interrupt", "3".repeat(32), [
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      "KITE_FIXTURE_AGY_SLOW_LOGIN=1",
    ]);
    owners.push(interrupted.owner);
    await interrupted.owner.initialize();
    const tInt = performance.now();
    const intTurn = object(
      await interrupted.owner.request("turn/start", {
        threadId: interrupted.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "continue" }],
      }),
    );
    await interrupted.owner.request("turn/interrupt", {
      threadId: interrupted.threadId,
      turnId: string(object(intTurn.turn).id),
    });
    for (let i = 0; i < 100; i++) {
      const state = object(parse(readFileSync(join(interrupted.dir, "state.json"), "utf8")));
      if (state.status === "cancelled") break;
      await Bun.sleep(20);
    }
    expect(object(parse(readFileSync(join(interrupted.dir, "state.json"), "utf8"))).status).toBe(
      "cancelled",
    );
    expect(performance.now() - tInt).toBeLessThan(2000);
    interrupted.owner.close();

    // 4. Auth failure during background boot invalidates the stale cache so next open fails closed.
    const unauthCmd = [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=0",
      process.execPath,
      fixturePath,
    ];
    if (coldCache) writeAntigravityCatalogCache(unauthCmd, coldCache, process.env, root);
    expect(
      readAntigravityCatalogCache(unauthCmd, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, root),
    ).not.toBeNull();
    const unauth = makeSession("unauth", "4".repeat(32), ["KITE_FIXTURE_AGY_SIGNED_IN=0"]);
    owners.push(unauth.owner);
    await unauth.owner.initialize();
    for (
      let i = 0;
      i < 100 &&
      readAntigravityCatalogCache(
        unauthCmd,
        process.env,
        ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
        root,
      ) !== null;
      i++
    ) {
      await Bun.sleep(20);
    }
    expect(
      readAntigravityCatalogCache(unauthCmd, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, root),
    ).toBeNull();
    unauth.owner.close();
  } finally {
    for (const o of owners) {
      try {
        o.close();
      } catch {
        /* already closed */
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevDisableFastStart === undefined) delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
    else process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START = prevDisableFastStart;
    rmSync(root, { recursive: true, force: true });
  }
}, 20_000);

test("Owner human UI turn reconciles standalone delegation policy while ACP _kiteRequireIdle turns do not", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-standalone-reconcile-"));
  const prevHome = process.env.HOME;
  process.env.HOME = root;
  const sessionId = "d".repeat(32);
  const threadId = crypto.randomUUID();
  const shareDir = join(root, ".local/share/kite");
  mkdirSync(shareDir, { recursive: true });
  const writeCatalog = (delegation: Record<string, unknown>) =>
    writeFileSync(
      join(shareDir, "sessions.json"),
      JSON.stringify({
        version: 1,
        revision: 1,
        sessions: [
          {
            id: sessionId,
            provider: "antigravity",
            title: "Standalone owner",
            cwd: root,
            archived: false,
            reference: {
              source: "kite:harness",
              agent: "antigravity",
              kind: "id",
              value: threadId,
            },
            delegation,
          },
        ],
      }),
      { mode: 0o600 },
    );
  const readDelegation = () =>
    object(array(object(parse(readFileSync(join(shareDir, "sessions.json"), "utf8"))).sessions)[0])
      .delegation;

  writeCatalog({ policy: "strict" });
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: sessionId,
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
    }),
    { mode: 0o600 },
  );
  const owner = new Owner(root);
  const waitIdle = async () => {
    for (let i = 0; i < 200; i++) {
      const statePath = join(root, "state.json");
      if (existsSync(statePath)) {
        const st = object(parse(readFileSync(statePath, "utf8"))).status;
        if (st === "done" || st === "idle") return;
      }
      await Bun.sleep(15);
    }
    throw new Error("owner did not reach idle");
  };
  try {
    await owner.initialize();
    // 1. ACP turn (_kiteRequireIdle: true) must NOT unlock standalone strict policy.
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      _kiteRequireIdle: true,
      sessionSettings: { tool_permission: "default" },
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(readDelegation()).toMatchObject({ policy: "strict" });

    // 2. Human UI turn (no _kiteRequireIdle) with Turbo unlocks standalone strict -> human_in_the_loop.
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "turbo" },
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(readDelegation()).toMatchObject({ policy: "human_in_the_loop" });

    // 3. Human UI turn without sessionSettings must NOT downgrade standalone auto.
    writeCatalog({
      policy: "auto",
      inheritedFromParent: true,
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(readDelegation()).toEqual({
      policy: "auto",
      inheritedFromParent: true,
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });

    // 4. Human UI turn explicitly downgrading standalone auto -> default clears auto & inheritedFromParent.
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "default" },
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(readDelegation()).toEqual({
      policy: "human_in_the_loop",
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });

    // 4b. B-3 regression: after human downgrade to human_in_the_loop, a stale ACP
    // `_kiteRequireIdle: true` turn requesting `tool_permission: "turbo"` with `auto` (or omitted
    // `_kiteDelegationPolicy`) MUST be rejected.
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "stale-auto-should-fail" }],
      }),
    ).rejects.toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "omitted-policy-auto-should-fail" }],
      }),
    ).rejects.toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');

    // 4c. B-4 & B-5 regression: Owner distinguishes `isolated_auto` from ordinary `auto` AND
    //     enforces the live provider setting (`currentValue === "turbo"`):
    // - After Step 4 human downgrade, live provider is on `tool_permission: "default"`.
    //   Even with `worktreeIsolated: true`, a stale explicit `isolated_auto` (`turbo`) request
    //   MUST be rejected AND live provider setting MUST stay `"default"`.
    const liveToolPermission = async () => {
      const cfg = object(object(await owner.request("config/read", {})).config);
      const list = Array.isArray(cfg.session_settings) ? cfg.session_settings.map(object) : [];
      return list.find((s) => s.id === "tool_permission")?.currentValue;
    };
    expect(await liveToolPermission()).toBe("default");
    writeCatalog({
      policy: "human_in_the_loop",
      worktreeIsolated: true,
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "isolated_auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "stale-isolated-after-downgrade-should-fail" }],
      }),
    ).rejects.toThrow("provider has not enabled an isolated automatic permission mode");
    expect(await liveToolPermission()).toBe("default");

    // - Once human UI explicitly re-enables `turbo`, live provider is on `tool_permission: "turbo"`:
    //   (a) human_in_the_loop WITHOUT worktreeIsolated still rejects `isolated_auto`.
    //   (b) human_in_the_loop WITH worktreeIsolated ALLOWS explicit `isolated_auto`,
    //       while still rejecting ordinary `auto`.
    //   (c) strict (even WITH worktreeIsolated + live turbo) rejects BOTH `isolated_auto` and `auto`.
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "turbo" },
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(await liveToolPermission()).toBe("turbo");

    writeCatalog({
      policy: "human_in_the_loop",
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "isolated_auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "isolated-without-worktree-should-fail" }],
      }),
    ).rejects.toThrow("a separate linked Git worktree is required");

    writeCatalog({
      policy: "human_in_the_loop",
      worktreeIsolated: true,
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      _kiteRequireIdle: true,
      _kiteDelegationPolicy: "isolated_auto",
      sessionSettings: { tool_permission: "turbo" },
      input: [{ type: "text", text: "quick" }],
    });
    await waitIdle();
    expect(await liveToolPermission()).toBe("turbo");
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "ordinary-auto-still-rejected" }],
      }),
    ).rejects.toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');

    writeCatalog({
      policy: "strict",
      worktreeIsolated: true,
      spawnedBy: { machine: "mini", sessionId: "e".repeat(32) },
    });
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "isolated_auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "strict-isolated-auto-should-fail" }],
      }),
    ).rejects.toThrow("strict delegated session cannot escalate to automatic permission policy");
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        _kiteRequireIdle: true,
        _kiteDelegationPolicy: "auto",
        sessionSettings: { tool_permission: "turbo" },
        input: [{ type: "text", text: "strict-auto-should-fail" }],
      }),
    ).rejects.toThrow("strict delegated session cannot escalate to automatic permission policy");

    // 5. B-2 regression: persistence failure during human UI downgrade MUST fail closed
    // and refuse starting the turn rather than silently leaving stale `auto` in sessions.json.
    writeFileSync(join(shareDir, "sessions.json"), "{corrupt-json");
    const historyBefore = existsSync(join(root, "history.jsonl"))
      ? readFileSync(join(root, "history.jsonl"), "utf8")
      : "";
    await expect(
      owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "should-not-start" }],
      }),
    ).rejects.toThrow("failed to persist standalone session policy");
    const historyAfter = existsSync(join(root, "history.jsonl"))
      ? readFileSync(join(root, "history.jsonl"), "utf8")
      : "";
    expect(historyAfter).toBe(historyBefore);
  } finally {
    owner.close();
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  }
}, 20_000);

test("Antigravity detects verifiable SYSTEM/ERROR_MESSAGE upstream failures without false positives on quotes, retries, stale errors, cancellation, or missing logs", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-upstream-err-"));
  const harnessRoot = join(root, ".local/state/kite/harnesses");
  const prevHome = process.env.HOME;
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevDisableFastStart = process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  process.env.HOME = root;
  process.env.KITE_HARNESS_STATE_DIR = harnessRoot;
  process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START = "1";

  const sessionId = "f".repeat(32);
  const threadId = crypto.randomUUID();
  const dir = join(harnessRoot, threadId);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: sessionId,
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
    }),
    { mode: 0o600 },
  );

  const initialUpdatedMs = 1_790_000_000_000;
  await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "antigravity",
        title: "Synthetic upstream failure check",
        preview: "",
        cwd: root,
        archived: false,
        created_ms: initialUpdatedMs,
        updated_ms: initialUpdatedMs,
        reference: {
          source: "kite:harness",
          agent: "antigravity",
          kind: "id",
          value: threadId,
        },
        pane_id: `kite-harness-${threadId}`,
      },
    ],
  });

  // Also check leaf symlink escape AND post-baseline parent directory symlink swap rejection.
  const escapedId = crypto.randomUUID();
  const outsideFile = join(root, "outside-transcript.jsonl");
  writeFileSync(outsideFile, '{"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE"}\n');
  const escapedLogs = join(
    root,
    ".gemini/antigravity-cli/brain",
    escapedId,
    ".system_generated/logs",
  );
  mkdirSync(escapedLogs, { recursive: true });
  symlinkSync(outsideFile, join(escapedLogs, "transcript_full.jsonl"));
  expect(locateAntigravityTranscript(escapedId)).toBeNull();
  const escapedBaseline = captureAntigravityTranscriptBaseline(escapedId);
  expect(inspectAntigravityTurnTranscript(escapedId, escapedBaseline)).toEqual({ status: "none" });

  // B-1 regression: capture a valid in-bounds baseline, then swap `logs/` to a symlink
  // pointing outside `brain/`. Inspection MUST reject it instead of falling back to baseline.path.
  const swappedId = crypto.randomUUID();
  const swappedLogs = join(
    root,
    ".gemini/antigravity-cli/brain",
    swappedId,
    ".system_generated/logs",
  );
  mkdirSync(swappedLogs, { recursive: true });
  writeFileSync(join(swappedLogs, "transcript_full.jsonl"), "", { mode: 0o600 });
  const swappedBaseline = captureAntigravityTranscriptBaseline(swappedId);
  expect(swappedBaseline.path).not.toBeNull();
  renameSync(swappedLogs, `${swappedLogs}-old`);
  const outsideDir = join(root, "outside-logs-dir");
  mkdirSync(outsideDir, { recursive: true });
  writeFileSync(
    join(outsideDir, "transcript_full.jsonl"),
    `${JSON.stringify({ source: "SYSTEM", type: "ERROR_MESSAGE", status: "DONE", step_index: 1 })}\n`,
    { mode: 0o600 },
  );
  symlinkSync(outsideDir, swappedLogs);
  expect(locateAntigravityTranscript(swappedId)).toBeNull();
  expect(inspectAntigravityTurnTranscript(swappedId, swappedBaseline)).toEqual({ status: "none" });

  // B-1 root swap regression: replacing `brain` itself with a symlink OR with a brand-new
  // directory after baseline capture MUST reject files outside the original trusted brain root.
  const brainSwapDataDir = join(root, "brain-swap-data");
  const brainSwapId = crypto.randomUUID();
  const brainSwapEnv = { KITE_ANTIGRAVITY_DATA_DIR: brainSwapDataDir };
  const brainDir = join(brainSwapDataDir, "brain");
  const brainSwapRelLogs = join(brainSwapId, ".system_generated/logs");
  mkdirSync(join(brainDir, brainSwapRelLogs), { recursive: true });
  writeFileSync(join(brainDir, brainSwapRelLogs, "transcript_full.jsonl"), "", { mode: 0o600 });
  const brainSwapBaseline = captureAntigravityTranscriptBaseline(brainSwapId, brainSwapEnv);
  expect(brainSwapBaseline.path).not.toBeNull();
  expect(brainSwapBaseline.brainRoots).toHaveLength(1);

  // Case 1: rename brain -> brain-old and symlink brain -> outside-brain.
  const outsideBrain = join(root, "outside-brain");
  mkdirSync(join(outsideBrain, brainSwapRelLogs), { recursive: true });
  writeFileSync(
    join(outsideBrain, brainSwapRelLogs, "transcript_full.jsonl"),
    `${JSON.stringify({ source: "SYSTEM", type: "ERROR_MESSAGE", status: "DONE", step_index: 1 })}\n`,
    { mode: 0o600 },
  );
  renameSync(brainDir, `${brainDir}-old`);
  symlinkSync(outsideBrain, brainDir);
  expect(locateAntigravityTranscript(brainSwapId, brainSwapEnv)).toBeNull();
  expect(inspectAntigravityTurnTranscript(brainSwapId, brainSwapBaseline, brainSwapEnv)).toEqual({
    status: "none",
  });

  // Case 2: replace symlink with a brand-new real directory (different inode) at brain/.
  rmSync(brainDir, { force: true });
  mkdirSync(join(brainDir, brainSwapRelLogs), { recursive: true });
  writeFileSync(
    join(brainDir, brainSwapRelLogs, "transcript_full.jsonl"),
    `${JSON.stringify({ source: "SYSTEM", type: "ERROR_MESSAGE", status: "DONE", step_index: 1 })}\n`,
    { mode: 0o600 },
  );
  expect(inspectAntigravityTurnTranscript(brainSwapId, brainSwapBaseline, brainSwapEnv)).toEqual({
    status: "none",
  });

  const owner = new Owner(dir);
  const socketPath = join(dir, "owner.sock");
  const server = createServer((socket) => owner.attach(socket));
  await new Promise<void>((resolveListen) => server.listen(socketPath, resolveListen));

  const notifications: ObjectValue[] = [];
  const client = createConnection(socketPath);
  const readLoop = (async () => {
    try {
      for await (const line of lines(Readable.toWeb(client) as ReadableStream<Uint8Array>, 1e6)) {
        const msg = object(parse(line));
        if (typeof msg.method === "string") notifications.push(msg);
      }
    } catch {
      /* client closed */
    }
  })();

  const waitForTurnComplete = async (turnId: string): Promise<ObjectValue> => {
    for (let i = 0; i < 300; i++) {
      const hit = notifications.find(
        (m) => m.method === "turn/completed" && object(object(m.params).turn).id === turnId,
      );
      if (hit) return object(object(hit.params).turn);
      await Bun.sleep(20);
    }
    throw new Error(`turn ${turnId} did not complete`);
  };

  const control = new AcpControl(
    {
      machine: "local",
      workspaces: [root],
      terminalPath: "none",
      defaultProvider: "antigravity",
    },
    {
      list: async () => (await catalogRead()).sessions,
      create: async () => {
        throw new Error("unused");
      },
    },
  );

  try {
    await owner.initialize();
    const record = () =>
      catalogRead().then((cat) => {
        const row = cat.sessions.find((s) => s.id === sessionId);
        if (!row) throw new Error("missing test session");
        return row;
      });

    // 1. Warning text with NO transcript file must NOT falsely fail based on text alone.
    const t0Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "warning-without-transcript" }],
      }),
    );
    const t0Id = string(object(t0Start.turn).id);
    const t0Done = await waitForTurnComplete(t0Id);
    expect(t0Done.status).toBe("completed");
    expect((await inspectOwner(await record())).state).toBe("idle");

    // 2. Real upstream failure with progress & tool output before error -> failed, progress retained, raw URL/secret never exposed.
    const t1Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "upstream-error-after-progress" }],
      }),
    );
    const t1Id = string(object(t1Start.turn).id);
    const t1Done = await waitForTurnComplete(t1Id);
    expect(t1Done.status).toBe("failed");
    const t1ErrorMsg = string(object(t1Done.error).message);
    expect(t1ErrorMsg).toContain("Antigravity upstream network error");
    expect(t1ErrorMsg).not.toContain("example.invalid");
    expect(t1ErrorMsg).not.toContain("DO_NOT_LEAK");

    // Persistence, status, list, wait, read, historyTurn, and thread/resume must all agree on failed!
    const t1State = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(t1State.status).toBe("failed");
    expect(t1State.last_turn_status).toBe("failed");
    expect(string(object(t1State.last_error).message)).toBe(t1ErrorMsg);

    const t1Owner = await inspectOwner(await record());
    expect(t1Owner).toMatchObject({
      state: "failed",
      lastTurnId: t1Id,
      lastTurnStatus: "failed",
    });

    const t1Status = object(await control.status(sessionId));
    expect(t1Status).toMatchObject({
      state: "failed",
      lastTurnId: t1Id,
      lastTurnStatus: "failed",
    });
    const t1List = array(object(await control.list({ _meta: { kite: {} } })).sessions).map(object);
    expect(object(object(t1List[0]?._meta).kite).state).toBe("failed");

    const t1Wait = object(
      await control.wait(
        { sessionIds: [sessionId], timeoutMs: 2000 },
        new AbortController().signal,
      ),
    );
    expect(t1Wait.timedOut).toBe(false);
    expect(object(array(t1Wait.sessions)[0]).state).toBe("failed");

    const t1Hist = historyTurn(await record(), t1Id, { includeIncomplete: true });
    expect(t1Hist).toMatchObject({
      turnId: t1Id,
      lastTurnStatus: "failed",
      stopReason: "failed",
    });
    expect(t1Hist?.reply).toContain("Step 1 completed before upstream failure.");
    expect(t1Hist?.tools.length).toBeGreaterThanOrEqual(1);

    const t1Read = object(await control.read({ sessionId }));
    expect(t1Read).toMatchObject({
      turnId: t1Id,
      lastTurnStatus: "failed",
      stopReason: "failed",
    });

    const resumed = object(await owner.request("thread/resume", { threadId }));
    expect(object(object(resumed.thread).status).type).toBe("systemError");

    // 3. Stale error protection: next turn without new transcript step must NOT inherit turn 1's error!
    const t2Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "no-transcript-after-old-error" }],
      }),
    );
    const t2Id = string(object(t2Start.turn).id);
    expect((await waitForTurnComplete(t2Id)).status).toBe("completed");
    expect((await inspectOwner(await record())).state).toBe("idle");

    // 4. Error-only failure turn (no prior progress or tools) -> failed, raw secret redacted.
    const t3Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "upstream-error-only" }],
      }),
    );
    const t3Id = string(object(t3Start.turn).id);
    const t3Done = await waitForTurnComplete(t3Id);
    expect(t3Done.status).toBe("failed");
    expect(string(object(t3Done.error).message)).not.toContain("DO_NOT_LEAK");
    expect((await inspectOwner(await record())).state).toBe("failed");

    // 5. Quoted warning text with normal MODEL/PLANNER_RESPONSE -> completed (no false positive).
    const t4Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "quote-warning-ok" }],
      }),
    );
    const t4Id = string(object(t4Start.turn).id);
    expect((await waitForTurnComplete(t4Id)).status).toBe("completed");
    expect((await inspectOwner(await record())).state).toBe("idle");

    // 6. Mid-turn transient SYSTEM/ERROR_MESSAGE followed by recovery PLANNER_RESPONSE -> completed!
    const t5Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "transient-error-recovered" }],
      }),
    );
    const t5Id = string(object(t5Start.turn).id);
    expect((await waitForTurnComplete(t5Id)).status).toBe("completed");
    expect((await inspectOwner(await record())).state).toBe("idle");

    // 7. Delayed transcript flush (40ms after end_turn) -> still caught as timeout upstream error!
    const t6Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "delayed-flush-error" }],
      }),
    );
    const t6Id = string(object(t6Start.turn).id);
    const t6Done = await waitForTurnComplete(t6Id);
    expect(t6Done.status).toBe("failed");
    expect(string(object(t6Done.error).message)).toContain("timed out");

    // 7b. Delayed flush AFTER an already-flushed progress PLANNER_RESPONSE + non-English warning
    //     must still poll and catch SYSTEM/ERROR_MESSAGE (N-2 regression).
    const t6bStart = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "delayed-flush-error-after-progress" }],
      }),
    );
    const t6bId = string(object(t6bStart.turn).id);
    const t6bDone = await waitForTurnComplete(t6bId);
    expect(t6bDone.status).toBe("failed");
    const t6bError = string(object(t6bDone.error).message);
    expect(t6bError).toContain("Antigravity upstream network error");
    expect(t6bError).not.toContain("example.invalid");
    expect((await inspectOwner(await record())).state).toBe("failed");

    // 8. User cancellation (with CANCELED transcript step) -> interrupted, NOT failed!
    const t7Start = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "cancel-with-transcript" }],
      }),
    );
    const t7Id = string(object(t7Start.turn).id);
    await Bun.sleep(40);
    await owner.request("turn/interrupt", { threadId, turnId: t7Id });
    expect((await waitForTurnComplete(t7Id)).status).toBe("interrupted");
    expect((await inspectOwner(await record())).state).toBe("idle");

    // 9. Genuine turns through Owner also advance sessions.json updated_ms beyond initialUpdatedMs.
    await Bun.sleep(50);
    const afterRecord = await record();
    expect(Number(afterRecord.updated_ms)).toBeGreaterThan(initialUpdatedMs);
  } finally {
    client.destroy();
    await readLoop;
    server.close();
    owner.close();
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevDisableFastStart === undefined) delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
    else process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START = prevDisableFastStart;
    rmSync(root, { recursive: true, force: true });
  }
}, 20_000);
