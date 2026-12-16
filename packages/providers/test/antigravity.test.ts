import { expect, spyOn, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Readable } from "node:stream";
import { pathToFileURL } from "node:url";
import { array, check, type ObjectValue, object, parse, string } from "@kite/protocol";
import { lines } from "@kite/runtime";
import {
  antigravityCatalogCachePath,
  clearAntigravityCatalogCache,
  readAntigravityCatalogCache,
  writeAntigravityCatalogCache,
} from "../src/antigravity-catalog";
import { historyProjection } from "../src/history";
import { projectContent } from "../src/media";
import { sanitizedProxyEnv } from "../src/native/acp";
import { Antigravity, projectAntigravityToolContent } from "../src/native/antigravity";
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
    expect(history).toContain("Restored");
    expect(read("agy-fixture-methods").match(/^session\/list$/gm)).toHaveLength(1);

    const next = await start("hold");
    await waitFor(() => read("agy-fixture-prompts").trim().split("\n").length === 4);
    expect(await start("cancel")).toEqual(next);
    await waitFor(() => read("agy-fixture-prompts").includes('"cancel"'));
    await owner.request("turn/interrupt", { threadId, turnId: object(object(next).turn).id });
    await waitFor(() => status() === "cancelled");
    expect(read("agy-fixture-methods").match(/^session\/cancel$/gm)).toHaveLength(1);
    await start("continue");
    await waitFor(() => status() === "done");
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
    expect(call.mock.calls.find(([method]) => method === "session/new")?.[2]).toBe(20_000);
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
      "item/started:commandExecution",
      "item/completed:commandExecution",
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

test("Antigravity catalog cache ignores KITE_SESSION_ID, enforces TTL, and respects command changes", () => {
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
    const snapshot = {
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
      skills: [
        { name: "kite", description: "Operate Kite", path: "/kite", enabled: true as const },
      ],
    };
    writeAntigravityCatalogCache(cmd, snapshot, baseEnv);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv)).toEqual(snapshot);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv, 0)).toBeNull();
    expect(readAntigravityCatalogCache([...cmd, "--extra"], otherSessionEnv)).toBeNull();
    clearAntigravityCatalogCache(cmd, otherSessionEnv);
    expect(readAntigravityCatalogCache(cmd, otherSessionEnv)).toBeNull();
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity fast-start serves cached catalog immediately, runs first turn after background boot, and handles interrupt/close/auth-failure cleanly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-fast-start-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;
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
      const c = readAntigravityCatalogCache([
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        fixturePath,
      ]);
      if (c && c.skills.length > 0) break;
      await Bun.sleep(25);
    }
    const coldCache = readAntigravityCatalogCache([
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      process.execPath,
      fixturePath,
    ]);
    expect(coldCache).not.toBeNull();
    expect(coldCache?.skills.map((s) => s.name)).toContain("kite");
    // Seed the identical cache snapshot for the slow-login command fingerprint.
    if (coldCache) writeAntigravityCatalogCache(slowCmd, coldCache);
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
    if (coldCache) writeAntigravityCatalogCache(unauthCmd, coldCache);
    expect(readAntigravityCatalogCache(unauthCmd)).not.toBeNull();
    const unauth = makeSession("unauth", "4".repeat(32), ["KITE_FIXTURE_AGY_SIGNED_IN=0"]);
    owners.push(unauth.owner);
    await unauth.owner.initialize();
    for (let i = 0; i < 100 && readAntigravityCatalogCache(unauthCmd) !== null; i++) {
      await Bun.sleep(20);
    }
    expect(readAntigravityCatalogCache(unauthCmd)).toBeNull();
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
    rmSync(root, { recursive: true, force: true });
  }
}, 20_000);
