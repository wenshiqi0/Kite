import { afterAll, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { object, type RpcMessage, type SessionRecord } from "@kite/protocol";
import { startTicks } from "@kite/runtime";
import { connectBackend } from "../src/acp-backend";
import { catalogWrite } from "../src/catalog";
import { readCodexTurnApprovalPolicy, registryPath } from "../src/codex";
import { harnessDirectory } from "../src/harness";
import { connectPaneRpc, resolvePaneEndpoint } from "../src/pane-transport";

const root = mkdtempSync(join(tmpdir(), "kite-pane-transport-"));
chmodSync(root, 0o700);
afterAll(() => rmSync(root, { recursive: true, force: true }));

test("resolvePaneEndpoint and connectPaneRpc unify harness NDJSON and Codex WebSocket transports in-process", async () => {
  const saved = {
    HOME: process.env.HOME,
    KITE_HARNESS_STATE_DIR: process.env.KITE_HARNESS_STATE_DIR,
    KITE_ENABLE_ANTIGRAVITY: process.env.KITE_ENABLE_ANTIGRAVITY,
    KITE_ANTIGRAVITY_COMMAND: process.env.KITE_ANTIGRAVITY_COMMAND,
    KITE_AGENT_RESOURCE_CONTROL: process.env.KITE_AGENT_RESOURCE_CONTROL,
  };
  const dir = mkdtempSync(join(root, "unified-"));
  chmodSync(dir, 0o700);
  const harnessStateDir = join(dir, "harnesses");
  mkdirSync(harnessStateDir, { recursive: true, mode: 0o700 });
  process.env.HOME = dir;
  process.env.KITE_HARNESS_STATE_DIR = harnessStateDir;
  process.env.KITE_ENABLE_ANTIGRAVITY = "1";
  process.env.KITE_ANTIGRAVITY_COMMAND = JSON.stringify([process.execPath, "-e", "0"]);
  process.env.KITE_AGENT_RESOURCE_CONTROL = "0";

  const harnessThread = "11111111-2222-4333-8444-555555555555";
  const harnessPane = `kite-harness-${harnessThread}`;
  const hDir = harnessDirectory(harnessThread);
  mkdirSync(hDir, { recursive: true, mode: 0o700 });
  const ownerSock = join(hDir, "owner.sock");

  const codexThread = "66666666-7777-4888-8999-aaaaaaaaaaaa";
  const codexPane = `codex:${codexThread}`;
  const codexSock = join(dir, "codex-unified.sock");

  let harnessClientSock: import("node:net").Socket | undefined;
  const harnessServer = createServer((socket) => {
    harnessClientSock = socket;
    let buf = "";
    socket.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      for (;;) {
        const nl = buf.indexOf("\n");
        if (nl < 0) break;
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (!line.trim()) continue;
        const msg = JSON.parse(line) as { id?: number; method?: string };
        if (msg.id === undefined) continue;
        if (msg.method === "initialize") {
          socket.write(
            `${JSON.stringify({ id: msg.id, result: { serverInfo: { name: "kite-harness", version: "2" } } })}\n`,
          );
        } else if (msg.method === "model/list") {
          socket.write(
            `${JSON.stringify({
              id: msg.id,
              result: {
                data: [
                  {
                    model: "gemini-4-neon",
                    displayName: "Gemini 4 Neon",
                    isDefault: true,
                    defaultReasoningEffort: "high",
                    supportedReasoningEfforts: [{ reasoningEffort: "high" }],
                  },
                ],
                nextCursor: null,
              },
            })}\n`,
          );
        } else if (msg.method === "config/read") {
          socket.write(
            `${JSON.stringify({
              id: msg.id,
              result: {
                config: {
                  model: "gemini-4-neon",
                  model_reasoning_effort: "high",
                  session_settings: [],
                },
              },
            })}\n`,
          );
        } else if (msg.method === "thread/resume") {
          socket.write(
            `${JSON.stringify({
              id: msg.id,
              result: { thread: { id: harnessThread, status: { type: "idle" } } },
            })}\n`,
          );
        } else {
          socket.write(`${JSON.stringify({ id: msg.id, result: { ok: msg.method } })}\n`);
        }
      }
    });
  });

  const codexServer = Bun.serve({
    unix: codexSock,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (msg.id === undefined) return;
        ws.send(JSON.stringify({ id: msg.id, result: { ok: msg.method } }));
      },
    },
  });
  chmodSync(codexSock, 0o600);

  const ownerProc = Bun.spawn(
    [process.execPath, "-e", "setInterval(() => {}, 1000)", "app-server", `unix://${codexSock}`],
    { stdout: "ignore", stderr: "ignore" },
  );

  try {
    await new Promise<void>((resolve, reject) => {
      harnessServer.once("error", reject);
      harnessServer.listen(ownerSock, resolve);
    });
    chmodSync(ownerSock, 0o600);

    const ticks = startTicks(ownerProc.pid) ?? "";
    expect(ticks).toBeTruthy();
    writeFileSync(
      registryPath(codexPane),
      JSON.stringify({
        protocol: 1,
        pane: codexPane,
        pid: ownerProc.pid,
        start_ticks: ticks,
        socket: codexSock,
        last_open_ms: Date.now(),
      }),
    );

    // 1. Canonical endpoint resolution
    expect(resolvePaneEndpoint(harnessPane)).toEqual({
      kind: "harness",
      pane: harnessPane,
      thread: harnessThread,
      socket: ownerSock,
    });
    expect(resolvePaneEndpoint(codexPane)).toMatchObject({
      kind: "codex",
      pane: codexPane,
      socket: codexSock,
    });
    expect(() => resolvePaneEndpoint("invalid:pane")).toThrow();

    // 2. Direct in-process connectPaneRpc for managed harness (NDJSON)
    let harnessClosed = 0;
    const hRpc = connectPaneRpc(harnessPane, {
      onClose: () => {
        harnessClosed += 1;
      },
    });
    expect(object(await hRpc.call("initialize", {})).serverInfo).toEqual({
      name: "kite-harness",
      version: "2",
    });
    hRpc.close();
    expect(harnessClosed).toBe(1);

    // 3. Direct in-process connectPaneRpc for Codex (WS + approvalPolicy observation + custom onWrite)
    const observedWrites: string[] = [];
    const cRpc = connectPaneRpc(codexPane, { onWrite: (line) => observedWrites.push(line) });
    await cRpc.call("turn/start", { threadId: codexThread, approvalPolicy: "never" });
    expect(readCodexTurnApprovalPolicy(codexPane, codexThread)).toBe("never");
    expect(observedWrites).toHaveLength(1);
    cRpc.close();

    // 4. connectBackend for a managed harness connects directly to owner.sock (no proxy child)
    const harnessRecord: SessionRecord = {
      id: "a".repeat(32),
      provider: "antigravity",
      title: "Direct Harness Connect",
      cwd: dir,
      archived: false,
      pane_id: harnessPane,
      terminal_id: harnessPane,
      workspace_id: harnessPane,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: harnessThread },
    };
    writeFileSync(
      join(hDir, "session.json"),
      JSON.stringify({
        id: harnessRecord.id,
        thread: harnessThread,
        provider: "antigravity",
        route: "",
        cwd: dir,
        title: harnessRecord.title,
        command: [process.execPath, "-e", "0"],
        model: "",
      }),
    );
    writeFileSync(
      join(hDir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "idle",
        revision: 1,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
      }),
    );
    await catalogWrite({ revision: 0, sessions: [harnessRecord] });

    const events: RpcMessage[] = [];
    const backend = await connectBackend(
      harnessRecord,
      "none",
      (msg) => events.push(msg),
      () => {},
    );
    expect(backend.thread).toBe(harnessThread);
    expect(backend.model).toBe("gemini-4-neon");
    expect(backend.status).toBe("idle");

    // Closing owner.sock emits _kite/backend_closed cleanly.
    harnessClientSock?.end();
    for (let i = 0; i < 40 && !events.some((e) => e.method === "_kite/backend_closed"); i++) {
      await Bun.sleep(15);
    }
    expect(events).toContainEqual({
      method: "_kite/backend_closed",
      params: { threadId: harnessThread },
    });
    backend.close();
  } finally {
    await new Promise<void>((resolve) => harnessServer.close(() => resolve()));
    codexServer.stop(true);
    ownerProc.kill("SIGTERM");
    await ownerProc.exited;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});
