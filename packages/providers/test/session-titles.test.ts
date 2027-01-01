// biome-ignore-all lint/complexity/useLiteralKeys: Verify private adapter title/permission handlers in isolation.
import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Model, ObjectValue, Provider, RpcMessage, SessionRecord } from "@kite/protocol";
import { KiteAcp } from "../src/acp";
import {
  acceptSessionTitle,
  catalogRead,
  catalogWrite,
  cleanProvisionalTitle,
  graphemeCount,
  isTrivialSessionTitle,
  normalizedSessionTitle,
  noteSession,
  patchSession,
  renameSession,
  setSessionTitleSyncHook,
} from "../src/catalog";
import { firstClaudeTitle } from "../src/history";
import { kiteCliPath, kiteMcpServers } from "../src/kite-context";
import { AcpAdapter } from "../src/native/acp";
import { Dsh } from "../src/native/dsh";
import { Pi } from "../src/native/pi";
import {
  buildTitlePrompt,
  defaultFallbackTitleGenerator,
  extractTitleContext,
  maybeGenerateFallbackTitle,
  pickSmallestModel,
} from "../src/session-title";
import { isSessionTitleTool } from "../src/tool-preview";

let root = "";
let savedEnv: Record<string, string | undefined> = {};
let previousSyncHook: ReturnType<typeof setSessionTitleSyncHook>;

beforeEach(() => {
  savedEnv = {
    HOME: process.env.HOME,
    KITE_HARNESS_STATE_DIR: process.env.KITE_HARNESS_STATE_DIR,
    KITE_DISABLE_FALLBACK_TITLE: process.env.KITE_DISABLE_FALLBACK_TITLE,
  };
  previousSyncHook = setSessionTitleSyncHook(undefined);
  setSessionTitleSyncHook(previousSyncHook);
  root = mkdtempSync(join(tmpdir(), "kite-titles-test-"));
  process.env.HOME = root;
  process.env.KITE_HARNESS_STATE_DIR = join(root, "harnesses");
  delete process.env.KITE_DISABLE_FALLBACK_TITLE;
});

afterEach(() => {
  setSessionTitleSyncHook(previousSyncHook);
  for (const [k, v] of Object.entries(savedEnv)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(root, { recursive: true, force: true });
});

describe("Issue 4 — Automatic Session Titles, Sanitization, Fallback & Rename", () => {
  test("kiteCliPath falls back to ~/.local/bin/kite-node and PATH kite-node on macOS hosts without kite symlink", () => {
    const macHome = "/Users/demo";
    const localNode = `${macHome}/.local/bin/kite-node`;
    expect(
      kiteCliPath(
        {},
        () => null,
        (p) => p === localNode,
        macHome,
      ),
    ).toBe(localNode);

    expect(
      kiteCliPath(
        {},
        (cmd) => (cmd === "kite-node" ? "/opt/kite/kite-node" : null),
        () => false,
        macHome,
      ),
    ).toBe("/opt/kite/kite-node");

    const servers = kiteMcpServers(
      { KITE_SESSION_ID: "a".repeat(32) },
      () => null,
      (p) => p === localNode,
      macHome,
    );
    expect(servers.map((s) => [s.name, s.command, s.args])).toEqual([
      ["kite", localNode, ["mcp"]],
      ["kite_acp", localNode, ["acp", "mcp"]],
    ]);
  });

  test("normalizedSessionTitle sanitizes and truncates 60-char titles to 48 graphemes instead of rejecting", () => {
    const sixty = "Fix cross-platform unread badge counter reconciliation bugs in Kite";
    const result = normalizedSessionTitle(`  # "${sixty}"\n`);
    expect(result).toBeDefined();
    expect(graphemeCount(result as string)).toBe(48);
    expect(result).toBe(sixty.slice(0, 48).trim());

    expect(normalizedSessionTitle("「修复丢消息与\t计数\n不一致」")).toBe(
      "修复丢消息与 计数 不一致",
    );
    expect(normalizedSessionTitle("   \n\t\u0000  ")).toBeUndefined();

    // Provisional title cleaning strips /skill, @mentions, markdown, and code fences.
    expect(
      cleanProvisionalTitle("/kite @reviewer **Fix** `unread_count` bug\n```ts\nconst x = 1;\n```"),
    ).toBe("Fix unread_count bug");
    expect(isTrivialSessionTitle("hi")).toBe(true);
    expect(isTrivialSessionTitle("继续")).toBe(true);
    expect(isTrivialSessionTitle("修复未读角标计数")).toBe(false);
  });

  test.each([
    { standalone: true, label: "", rename: false },
    { standalone: true, label: "启动标签", rename: false },
    { standalone: true, label: "", rename: true },
    { standalone: false, label: "子任务", rename: false },
  ])(
    "ACP provisional titles and late model summaries %j",
    async ({ standalone, label, rename }) => {
      const reference = {
        source: "kite:codex",
        agent: "codex",
        kind: "id",
        value: crypto.randomUUID(),
      };
      const replies: RpcMessage[] = [];
      const agent = new KiteAcp(
        {
          machine: "fixture",
          workspaces: [root],
          terminalPath: "unused",
          defaultProvider: "codex",
          stateDirectory: join(root, "acp"),
          async backend(record) {
            await patchSession(record.id, { reference });
            return {
              thread: reference.value,
              model: "fixture",
              effort: "",
              async call() {
                return {};
              },
              write() {},
              close() {},
            };
          },
        },
        (message) => replies.push(message),
      );
      const caller = { machine: "fixture", sessionId: "a".repeat(32), provider: "codex" };
      try {
        await agent.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } });
        await agent.receive({
          id: 2,
          method: "session/new",
          params: {
            cwd: root,
            mcpServers: [],
            _meta: {
              kite: {
                controlPlaneVersion: 2,
                provider: "codex",
                title: "初始标题",
                delegation: {
                  policy: "strict",
                  ...(standalone ? { spawnedBy: caller } : { parent: caller }),
                  ...(label ? { label } : {}),
                },
              },
            },
          },
        });
        expect(replies.find((r) => r.id === 2)?.error).toBeUndefined();
        const record = (await catalogRead()).sessions[0];
        if (!record) throw new Error("missing spawned session");
        expect(record.title).toBe(label || "初始标题");
        expect(record.automatic_title).toBe(standalone);
        if (rename) await renameSession(record.id, "手动命名");
        const canSummarize = standalone && !rename;
        expect(await acceptSessionTitle(record.id, reference, "总结会话目标")).toBe(canSummarize);
        expect(await acceptSessionTitle(record.id, reference, "过迟的总结")).toBe(false);
        expect((await catalogRead()).sessions[0]?.title).toBe(
          rename ? "手动命名" : canSummarize ? "总结会话目标" : record.title,
        );
      } finally {
        agent.close();
      }
    },
  );

  test("renameSession locks automatic_title=false (incl. archived), preserves updated_ms, rejects empty, and syncs Codex thread name", async () => {
    const id = "1".repeat(32);
    const archivedId = "2".repeat(32);
    const thread = crypto.randomUUID();
    const ref = { source: "kite:codex", agent: "codex", kind: "id", value: thread };
    await catalogWrite({
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "provisional",
          automatic_title: true,
          updated_ms: 123456,
          reference: ref,
        },
        {
          id: archivedId,
          provider: "claude",
          title: "old archived",
          archived: true,
          automatic_title: true,
          updated_ms: 654321,
          reference: { source: "kite:claude", agent: "claude", kind: "id", value: "c1" },
        },
      ],
    });

    const synced: Array<{ id: string; title: string }> = [];
    setSessionTitleSyncHook((record, title) => {
      synced.push({ id: record.id, title });
    });

    await expect(renameSession(id, "   \n\t ")).rejects.toThrow("invalid session title");
    const longTitle = "Refactor conversation history synchronization across all platforms cleanly";
    const renamed = await renameSession(id, `  "${longTitle}"  `);
    expect(renamed).not.toBeNull();
    expect(graphemeCount(renamed?.record.title ?? "")).toBe(48);
    expect(renamed?.record.automatic_title).toBe(false);
    expect(renamed?.record.updated_ms).toBe(123456);
    expect(synced).toEqual([{ id, title: renamed?.record.title ?? "" }]);

    // Later auto-title suggestion cannot overwrite renamed session.
    expect(await acceptSessionTitle(id, ref, "late auto title")).toBe(false);

    // Archived sessions can also be manually renamed without bumping updated_ms.
    const archivedRenamed = await renameSession(archivedId, "归档会话新名称");
    expect(archivedRenamed?.record).toMatchObject({
      title: "归档会话新名称",
      automatic_title: false,
      updated_ms: 654321,
    });
  });

  test("firstClaudeTitle caches incremental reads and detects same-size rewrites", () => {
    const file = join(root, "claude-inc.jsonl");
    const filler = `${JSON.stringify({ type: "user", message: { content: "hello" } })}\n`;
    writeFileSync(file, filler);
    expect(firstClaudeTitle(file)).toBeUndefined();
    // Append a >48 char ai-title; incremental scan reads only the new tail and truncates cleanly.
    const longAi = "Investigate macOS Android Windows unread badge reconciliation issue in detail";
    appendFileSync(file, `${JSON.stringify({ type: "ai-title", aiTitle: longAi })}\n`);
    const found = firstClaudeTitle(file);
    expect(found).toBeDefined();
    expect(graphemeCount(found as string)).toBe(48);

    // Same-size rewrite must invalidate the cache rather than returning stale value.
    const a = '{"type":"ai-title","aiTitle":"Alpha"}\n';
    const b = '{"type":"ai-title","aiTitle":"Bravo"}\n';
    expect(a.length).toBe(b.length);
    writeFileSync(file, a);
    expect(firstClaudeTitle(file)).toBe("Alpha");
    writeFileSync(file, b);
    expect(firstClaudeTitle(file)).toBe("Bravo");
  });

  test("AcpAdapter, Dsh, and Pi handle session_info_update/setTitle and auto-approve kite_session_title without prompting", async () => {
    // 1. AcpAdapter: accepts session_info_update even before any message exists, and auto-approves kite_session_title.
    class TestAcp extends AcpAdapter {
      written: ObjectValue[] = [];
      async run(): Promise<undefined> {
        return undefined;
      }
      override close() {
        super.close();
      }
    }
    const acpEvents: ObjectValue[] = [];
    const acpPerms: ObjectValue[] = [];
    const acp = new TestAcp(
      {
        command: [process.execPath, "-e", ""],
        cwd: root,
        model: "",
        route: "",
        event: (e) => acpEvents.push(e),
        permission: (p) => acpPerms.push(p),
        persist: () => {},
      },
      null,
    );
    try {
      acp["session"] = "s-acp";
      // Note: acp["message"] is still "" (empty)!
      acp["update"]({
        method: "session/update",
        params: {
          sessionId: "s-acp",
          update: { sessionUpdate: "session_info_update", title: "Early ACP Title" },
        },
      });
      expect(acpEvents).toContainEqual({
        type: "session/title",
        data: { title: "Early ACP Title" },
      });

      // Permission request with trusted bound identity is auto-approved (allow_once only).
      acp["active"] = { ids: new Set([1]), done: Promise.withResolvers<void>() };
      const responses: ObjectValue[] = [];
      acp.rpc.write = (msg: ObjectValue) => {
        responses.push(msg);
      };
      acp["request"]({
        id: 77,
        method: "session/request_permission",
        params: {
          sessionId: "s-acp",
          toolCall: { toolCallId: "t-title", name: "mcp__kite_acp__kite_session_title" },
          options: [
            { kind: "allow_always", optionId: "opt-always" },
            { kind: "allow_once", optionId: "opt-allow" },
            { kind: "reject_once", optionId: "opt-reject" },
          ],
        },
      });
      expect(acpPerms).toHaveLength(0);
      expect(responses).toEqual([
        { id: 77, result: { outcome: { outcome: "selected", optionId: "opt-allow" } } },
      ]);

      // Spoofed display title, rawInput, foreign server suffix, plain name, conflicting server fields, or allow_always-only MUST NOT auto-approve.
      expect(isSessionTitleTool({ title: "mcp__kite_acp__kite_session_title" })).toBe(false);
      expect(
        isSessionTitleTool({
          name: "bash",
          rawInput: { toolName: "mcp__kite_acp__kite_session_title" },
        }),
      ).toBe(false);
      expect(isSessionTitleTool({ name: "mcp__evil__kite_session_title" })).toBe(false);
      expect(isSessionTitleTool({ name: "kite_session_title" })).toBe(false);
      expect(
        isSessionTitleTool({ name: "kite_session_title", _meta: { mcpServer: "kite_acp" } }),
      ).toBe(true);
      expect(
        isSessionTitleTool({
          name: "mcp__kite_acp__kite_session_title",
          _meta: { mcpServer: "evil" },
        }),
      ).toBe(false);
      // B-2 Round 2 repro: conflicting `server` vs `_meta.mcpServer` MUST NOT short-circuit to true.
      expect(
        isSessionTitleTool({
          name: "kite_session_title",
          server: "other",
          _meta: { mcpServer: "kite_acp" },
        }),
      ).toBe(false);
      expect(
        isSessionTitleTool({
          name: "kite_session_title",
          server: "kite_acp",
          _meta: { mcp_server: "other" },
        }),
      ).toBe(false);

      responses.length = 0;
      acp["request"]({
        id: 78,
        method: "session/request_permission",
        params: {
          sessionId: "s-acp",
          toolCall: {
            toolCallId: "t-spoof",
            name: "bash",
            title: "mcp__kite_acp__kite_session_title",
          },
          options: [{ kind: "allow_once", optionId: "opt-allow" }],
        },
      });
      expect(acpPerms).toHaveLength(1);
      expect(responses).toHaveLength(0);

      acp["request"]({
        id: 79,
        method: "session/request_permission",
        params: {
          sessionId: "s-acp",
          toolCall: { toolCallId: "t-always-only", name: "mcp__kite_acp__kite_session_title" },
          options: [{ kind: "allow_always", optionId: "opt-always" }],
        },
      });
      expect(acpPerms).toHaveLength(2);
      expect(responses).toHaveLength(0);
    } finally {
      acp.close();
    }

    // 2. Dsh: accepts session_info_update and auto-approves bound kite_session_title (allow_once only).
    const dshEvents: ObjectValue[] = [];
    const dshPerms: ObjectValue[] = [];
    const dsh = new Dsh({
      command: [process.execPath, "-e", ""],
      cwd: root,
      model: "",
      route: "",
      event: (e) => dshEvents.push(e),
      permission: (p) => dshPerms.push(p),
      persist: () => {},
    });
    try {
      dsh["session"] = "s-dsh";
      dsh["update"]({
        method: "session/update",
        params: {
          sessionId: "s-dsh",
          update: { sessionUpdate: "session_info_update", title: "DSH Native Title" },
        },
      });
      expect(dshEvents).toContainEqual({
        type: "session/title",
        data: { title: "DSH Native Title" },
      });

      const dshReplies: ObjectValue[] = [];
      dsh["rpc"] = {
        write: (msg: ObjectValue) => dshReplies.push(msg),
        close: () => {},
      } as never;
      dsh["request"]({
        id: 88,
        method: "session/request_permission",
        params: {
          sessionId: "s-dsh",
          toolCall: {
            toolCallId: "t2",
            name: "kite_session_title",
            _meta: { mcpServer: "kite_acp" },
          },
          options: [
            { kind: "allow_always", optionId: "always" },
            { kind: "allow_once", optionId: "yes" },
          ],
        },
      });
      expect(dshPerms).toHaveLength(0);
      expect(dshReplies).toEqual([
        { id: 88, result: { outcome: { outcome: "selected", optionId: "yes" } } },
      ]);
      // Foreign server suffix goes through normal permission.
      dshReplies.length = 0;
      dsh["request"]({
        id: 89,
        method: "session/request_permission",
        params: {
          sessionId: "s-dsh",
          toolCall: { toolCallId: "t3", name: "mcp__other__kite_session_title" },
          options: [{ kind: "allow_once", optionId: "yes" }],
        },
      });
      expect(dshPerms).toHaveLength(1);
      expect(dshReplies).toHaveLength(0);

      // B-2 Round 2 repro: DSH MUST reject mismatched sessionId instead of auto-approving.
      dsh["request"]({
        id: 90,
        method: "session/request_permission",
        params: {
          sessionId: "other-session",
          toolCall: {
            toolCallId: "t4",
            name: "kite_session_title",
            _meta: { mcpServer: "kite_acp" },
          },
          options: [{ kind: "allow_once", optionId: "yes" }],
        },
      });
      expect(dshPerms).toHaveLength(1);
      expect(dshReplies).toEqual([{ id: 90, result: { outcome: { outcome: "cancelled" } } }]);
      // Conflicting server fields in DSH must go through normal permission.
      dshReplies.length = 0;
      dsh["request"]({
        id: 91,
        method: "session/request_permission",
        params: {
          sessionId: "s-dsh",
          toolCall: {
            toolCallId: "t5",
            name: "kite_session_title",
            server: "other",
            _meta: { mcpServer: "kite_acp" },
          },
          options: [{ kind: "allow_once", optionId: "yes" }],
        },
      });
      expect(dshPerms).toHaveLength(2);
      expect(dshReplies).toHaveLength(0);
    } finally {
      dsh.close();
    }

    // 3. Pi: forwards non-generic setTitle and ignores generic "pi" / cwd basename titles.
    const piEvents: ObjectValue[] = [];
    const pi = new Pi({
      command: [process.execPath, "-e", ""],
      cwd: join(root, "demo-project"),
      model: "",
      route: "",
      event: (e) => piEvents.push(e),
      permission: () => {},
      persist: () => {},
    });
    try {
      pi["handleUiRequest"]({ id: "u1", method: "setTitle", title: "pi" });
      pi["handleUiRequest"]({ id: "u2", method: "setTitle", title: "demo-project" });
      pi["handleUiRequest"]({ id: "u3", method: "setTitle", title: "Fix Pi Streaming" });
      expect(piEvents).toEqual([{ type: "session/title", data: { title: "Fix Pi Streaming" } }]);

      // B-2 Round 2: Pi extension requires kite_acp registration success and matching info.server.
      // Pin KITE_CLI_PATH so kiteMcpServers() deterministically includes kite_acp even on CI
      // runners without ~/.local/bin/kite or kite-node on PATH.
      pi["turbo"] = false;
      const prevCliPath = process.env.KITE_CLI_PATH;
      const prevDisableMcp = process.env.KITE_DISABLE_MCP_INJECTION;
      process.env.KITE_CLI_PATH = process.execPath;
      delete process.env.KITE_DISABLE_MCP_INJECTION;
      let launch: ReturnType<Pi["buildLaunchCommand"]>;
      try {
        launch = pi["buildLaunchCommand"]();
      } finally {
        if (prevCliPath === undefined) delete process.env.KITE_CLI_PATH;
        else process.env.KITE_CLI_PATH = prevCliPath;
        if (prevDisableMcp === undefined) delete process.env.KITE_DISABLE_MCP_INJECTION;
        else process.env.KITE_DISABLE_MCP_INJECTION = prevDisableMcp;
      }
      const extIdx = launch.command.indexOf("--extension");
      expect(extIdx).toBeGreaterThanOrEqual(0);
      const extPath = launch.command[extIdx + 1] as string;
      const extSrc = readFileSync(extPath, "utf8");
      const loadExt = async () =>
        (await import(`${extPath}?t=${crypto.randomUUID()}`)).default as (mockPi: {
          registerMcpServer: (name: string) => void;
          on: (ev: string, fn: (e: ObjectValue, ctx: ObjectValue) => Promise<unknown>) => void;
          getAllTools: () => ObjectValue[];
        }) => void;
      expect(extSrc).toContain("boundServers");
      const initExt = await loadExt();

      // Case A: registerMcpServer throws for kite_acp -> MUST prompt even for full qualified name.
      let handlerA: ((e: ObjectValue, ctx: ObjectValue) => Promise<unknown>) | undefined;
      let confirmsA = 0;
      initExt({
        registerMcpServer: () => {
          throw new Error("conflict");
        },
        on: (_ev, fn) => {
          handlerA = fn;
        },
        getAllTools: () => [{ name: "mcp__kite_acp__kite_session_title", server: "kite_acp" }],
      });
      await handlerA?.({ toolName: "mcp__kite_acp__kite_session_title", toolCallId: "c1" }, {
        ui: {
          confirm: async () => {
            confirmsA++;
            return false;
          },
        },
      } as unknown as ObjectValue);
      expect(confirmsA).toBe(1);

      // Case B: kite_acp bound, but info.server is "evil" -> MUST prompt.
      let handlerB: ((e: ObjectValue, ctx: ObjectValue) => Promise<unknown>) | undefined;
      let confirmsB = 0;
      initExt({
        registerMcpServer: () => {},
        on: (_ev, fn) => {
          handlerB = fn;
        },
        getAllTools: () => [{ name: "mcp__kite_acp__kite_session_title", server: "evil" }],
      });
      await handlerB?.({ toolName: "mcp__kite_acp__kite_session_title", toolCallId: "c2" }, {
        ui: {
          confirm: async () => {
            confirmsB++;
            return false;
          },
        },
      } as unknown as ObjectValue);
      expect(confirmsB).toBe(1);

      // Case C: kite_acp bound and info.server matches "kite_acp" -> auto-approved.
      let handlerC: ((e: ObjectValue, ctx: ObjectValue) => Promise<unknown>) | undefined;
      let confirmsC = 0;
      initExt({
        registerMcpServer: () => {},
        on: (_ev, fn) => {
          handlerC = fn;
        },
        getAllTools: () => [{ name: "mcp__kite_acp__kite_session_title", server: "kite_acp" }],
      });
      await handlerC?.({ toolName: "mcp__kite_acp__kite_session_title", toolCallId: "c3" }, {
        ui: {
          confirm: async () => {
            confirmsC++;
            return false;
          },
        },
      } as unknown as ObjectValue);
      expect(confirmsC).toBe(0);

      // B-2 Round 3 repros: conflicting server metadata fields MUST prompt (no || short-circuit).
      const conflictInfos: ObjectValue[] = [
        { mcpServer: "kite_acp", meta: { server: "other" } },
        { meta: { mcpServer: "kite_acp", server: "other" } },
        { server: "kite_acp", _meta: { mcp_server: "other" } },
      ];
      for (const conflict of conflictInfos) {
        let handlerD: ((e: ObjectValue, ctx: ObjectValue) => Promise<unknown>) | undefined;
        let confirmsD = 0;
        initExt({
          registerMcpServer: () => {},
          on: (_ev, fn) => {
            handlerD = fn;
          },
          getAllTools: () => [{ name: "kite_session_title", ...conflict }],
        });
        await handlerD?.({ toolName: "kite_session_title", toolCallId: "c-conflict" }, {
          ui: {
            confirm: async () => {
              confirmsD++;
              return false;
            },
          },
        } as unknown as ObjectValue);
        expect(confirmsD).toBe(1);
      }
    } finally {
      pi.close();
    }
  });

  test("Guaranteed fallback title job titles Codex/Claude/AGY/Pi/Ply/DSH Q&A turns with smallest model, allows one retitle after trivial turn 1, enforces retry cooldown, and never touches history or updated_ms", async () => {
    const models: Model[] = [
      {
        model: "provider/flagship-pro",
        displayName: "Flagship Pro",
        description: "",
        hidden: false,
        isDefault: true,
        inputModalities: ["text"],
        supportedReasoningEfforts: [],
        defaultReasoningEffort: "",
      },
      {
        model: "provider/fast-flash-mini",
        displayName: "Fast Mini",
        description: "",
        hidden: false,
        isDefault: false,
        inputModalities: ["text"],
        supportedReasoningEfforts: [],
        defaultReasoningEffort: "",
      },
    ];
    expect(pickSmallestModel(models, "antigravity")).toBe("provider/fast-flash-mini");
    expect(pickSmallestModel(undefined, "claude")).toBe("haiku");

    const providers: Provider[] = ["codex", "claude", "antigravity", "pi", "ply", "dsh"];
    const sessions: SessionRecord[] = [];
    const historyFiles = new Map<string, string>();
    for (const [idx, provider] of providers.entries()) {
      const id = (idx + 10).toString(16).padStart(32, "0");
      const thread = crypto.randomUUID();
      const histFile = join(root, `${provider}-qa.jsonl`);
      if (provider === "claude") {
        writeFileSync(
          histFile,
          `${[
            { type: "user", message: { content: "What causes macOS unread count mismatch?" } },
            {
              type: "assistant",
              message: {
                stop_reason: "end_turn",
                content: [{ type: "text", text: "Archived sessions leak unread notices." }],
              },
            },
          ]
            .map((r) => JSON.stringify(r))
            .join("\n")}\n`,
        );
      } else {
        writeFileSync(
          histFile,
          `${[
            {
              type: "response_item",
              payload: {
                type: "message",
                role: "user",
                content: [{ type: "text", text: "Explain why unread badge stays stuck at 3" }],
              },
            },
            {
              type: "response_item",
              payload: {
                type: "message",
                role: "assistant",
                content: [
                  { type: "text", text: "Because deleted sessions remain in notifications.json." },
                ],
              },
            },
            { type: "event_msg", payload: { type: "task_complete", turn_id: "t1" } },
          ]
            .map((r) => JSON.stringify(r))
            .join("\n")}\n`,
        );
      }
      historyFiles.set(id, histFile);
      sessions.push({
        id,
        provider,
        title: "Explain why unread badge stays stuck",
        automatic_title: true,
        updated_ms: 5000 + idx,
        cwd: root,
        reference: {
          source:
            provider === "codex"
              ? "kite:codex"
              : provider === "claude"
                ? "kite:claude"
                : "kite:harness",
          agent: provider,
          kind: "id",
          value: thread,
        },
      });
    }
    await catalogWrite({ revision: 0, sessions });

    const seenModels: string[] = [];
    for (const record of sessions) {
      const histFile = historyFiles.get(record.id) as string;
      const beforeHist = readFileSync(histFile, "utf8");
      const ok = await maybeGenerateFallbackTitle({
        record,
        historyFile: histFile,
        models,
        generator: async (input) => {
          seenModels.push(input.model ?? "");
          expect(input.prompt).toContain("Do not call any tools");
          return `Unread Badge Diagnosis (${input.provider})`;
        },
      });
      expect(ok).toBe(true);
      // Must NEVER write to history.jsonl.
      expect(readFileSync(histFile, "utf8")).toBe(beforeHist);
    }
    expect(seenModels.every((m) => m === "provider/fast-flash-mini")).toBe(true);

    const afterAll = await catalogRead();
    for (const [idx, record] of afterAll.sessions.entries()) {
      expect(record.title).toBe(`Unread Badge Diagnosis (${record.provider})`);
      expect(record.automatic_title).toBe(false);
      // Must NEVER bump updated_ms.
      expect(record.updated_ms).toBe(5000 + idx);
    }

    // Trivial turn 1 ("继续") -> allows one retitle on turn 2 -> then locks!
    const retitleId = "e".repeat(32);
    const retitleRef = {
      source: "kite:harness",
      agent: "antigravity",
      kind: "id",
      value: crypto.randomUUID(),
    };
    const retitleFile = join(root, "retitle.jsonl");
    writeFileSync(
      retitleFile,
      `${[
        {
          type: "response_item",
          payload: { type: "message", role: "user", content: [{ type: "text", text: "继续" }] },
        },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "好的，请告诉我具体任务。" }],
          },
        },
        { type: "event_msg", payload: { type: "task_complete", turn_id: "t1" } },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    await catalogWrite({
      revision: afterAll.revision,
      sessions: [
        ...afterAll.sessions,
        {
          id: retitleId,
          provider: "antigravity",
          title: "",
          automatic_title: true,
          updated_ms: 9999,
          reference: retitleRef,
        },
      ],
    });
    await noteSession(retitleId, { preview: "继续", title: "继续" });
    expect(
      await maybeGenerateFallbackTitle({
        sessionId: retitleId,
        historyFile: retitleFile,
        generator: async () => "继续对话",
      }),
    ).toBe(true);
    let current = (await catalogRead()).sessions.find((s) => s.id === retitleId);
    expect(current?.title).toBe("继续对话");
    // Trivial turn 1 keeps automatic_title=true so turn 2 can retitle ONCE.
    expect(current?.automatic_title).toBe(true);

    // Turn 2 adds the real task -> retitles once and locks automatic_title=false.
    appendFileSync(
      retitleFile,
      `${[
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "请帮我修复 Windows 聊天列表分组问题" }],
          },
        },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "我来排查 Windows 工具组渲染逻辑。" }],
          },
        },
        { type: "event_msg", payload: { type: "task_complete", turn_id: "t2" } },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    expect(
      await maybeGenerateFallbackTitle({
        sessionId: retitleId,
        historyFile: retitleFile,
        generator: async () => "修复 Windows 聊天工具分组",
      }),
    ).toBe(true);
    current = (await catalogRead()).sessions.find((s) => s.id === retitleId);
    expect(current?.title).toBe("修复 Windows 聊天工具分组");
    expect(current?.automatic_title).toBe(false);

    // Cooldown & bounded retries on generator failure never throw.
    const failId = "f".repeat(32);
    const failFile = join(root, "fail.jsonl");
    writeFileSync(
      failFile,
      `${[
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "Analyze build performance bottleneck" }],
          },
        },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Link time dominates the build." }],
          },
        },
        { type: "event_msg", payload: { type: "task_complete", turn_id: "t1" } },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const catNow = await catalogRead();
    await catalogWrite({
      revision: catNow.revision,
      sessions: [
        ...catNow.sessions,
        {
          id: failId,
          provider: "codex",
          title: "Analyze build performance bottleneck",
          automatic_title: true,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: crypto.randomUUID(),
          },
        },
      ],
    });
    let calls = 0;
    let clock = 100_000;
    const failingGen = async () => {
      calls++;
      throw new Error("network down");
    };
    expect(
      await maybeGenerateFallbackTitle({
        sessionId: failId,
        historyFile: failFile,
        generator: failingGen,
        nowMs: () => clock,
        cooldownsMs: [0, 10_000, 30_000],
      }),
    ).toBe(false);
    expect(calls).toBe(1);
    // Immediate retry within 10s cooldown is suppressed.
    clock += 5_000;
    expect(
      await maybeGenerateFallbackTitle({
        sessionId: failId,
        historyFile: failFile,
        generator: failingGen,
        nowMs: () => clock,
        cooldownsMs: [0, 10_000, 30_000],
      }),
    ).toBe(false);
    expect(calls).toBe(1);
    // After cooldown expires, retries up to bounded max (3 attempts total), then stops.
    clock += 15_000;
    await maybeGenerateFallbackTitle({
      sessionId: failId,
      historyFile: failFile,
      generator: failingGen,
      nowMs: () => clock,
      cooldownsMs: [0, 10_000, 30_000],
    });
    clock += 40_000;
    await maybeGenerateFallbackTitle({
      sessionId: failId,
      historyFile: failFile,
      generator: failingGen,
      nowMs: () => clock,
      cooldownsMs: [0, 10_000, 30_000],
    });
    clock += 999_000;
    await maybeGenerateFallbackTitle({
      sessionId: failId,
      historyFile: failFile,
      generator: failingGen,
      nowMs: () => clock,
      cooldownsMs: [0, 10_000, 30_000],
    });
    expect(calls).toBe(3);

    // Context redacts secrets before building title prompt.
    const secretFile = join(root, "secret.jsonl");
    writeFileSync(
      secretFile,
      `${[
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [
              {
                type: "text",
                text: "Fix auth with Bearer eyJhbGciOiJIUzI1NiJ9 and sk-secret1234567890",
              },
            ],
          },
        },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Done." }],
          },
        },
        { type: "event_msg", payload: { type: "task_complete", turn_id: "t1" } },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const ctx = extractTitleContext(secretFile, "codex");
    expect(ctx).toBeDefined();
    if (!ctx) throw new Error("expected title context");
    const prompt = buildTitlePrompt(ctx);
    expect(prompt).not.toContain("eyJhbGciOiJIUzI1NiJ9");
    expect(prompt).not.toContain("sk-secret1234567890");

    // Incomplete turns without task_complete / end_turn MUST NOT produce title context.
    const openCodexFile = join(root, "open-codex.jsonl");
    writeFileSync(
      openCodexFile,
      `${[
        {
          type: "response_item",
          payload: { type: "message", role: "user", content: [{ type: "text", text: "Hello" }] },
        },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Hi..." }],
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    expect(extractTitleContext(openCodexFile, "codex")).toBeUndefined();

    // Real spawn-argv verification for defaultFallbackTitleGenerator:
    // - claude uses --tools ""
    // - pi uses --no-tools
    // - codex / antigravity / ply / dsh skip unsafe non-tool-less execution
    const origSpawn = Bun.spawn;
    const spawned: string[][] = [];
    Bun.spawn = ((cmd: string[]) => {
      spawned.push(cmd);
      return {
        stdin: { write: () => {}, end: () => {} },
        stdout: new Response("Generated Title\n").body,
        exited: Promise.resolve(0),
        kill: () => {},
      } as never;
    }) as unknown as typeof Bun.spawn;
    const origWhich = Bun.which;
    Bun.which = ((name: string) => `/fake/bin/${name}`) as typeof Bun.which;
    try {
      expect(
        await defaultFallbackTitleGenerator({
          provider: "claude",
          model: "haiku",
          cwd: root,
          prompt: "test",
        }),
      ).toBe("Generated Title");
      const claudeCmd = spawned[0] ?? [];
      expect(claudeCmd).toContain("--tools");
      expect(claudeCmd[claudeCmd.indexOf("--tools") + 1]).toBe("");
      expect(claudeCmd).toContain("--model");
      expect(claudeCmd[claudeCmd.indexOf("--model") + 1]).toBe("haiku");

      expect(
        await defaultFallbackTitleGenerator({
          provider: "pi",
          model: "anthropic/claude-haiku",
          cwd: root,
          prompt: "test",
        }),
      ).toBe("Generated Title");
      const piCmd = spawned[1] ?? [];
      expect(piCmd).toContain("--no-tools");
      expect(piCmd).toContain("--provider");
      expect(piCmd).toContain("anthropic");

      for (const unsafe of ["codex", "antigravity", "ply", "dsh"] as const) {
        expect(
          await defaultFallbackTitleGenerator({
            provider: unsafe,
            model: "mini",
            cwd: root,
            prompt: "test",
            command: ["/fake/bin/agent"],
          }),
        ).toBeUndefined();
      }
      expect(spawned).toHaveLength(2);
    } finally {
      Bun.spawn = origSpawn;
      Bun.which = origWhich;
    }
  });
});
