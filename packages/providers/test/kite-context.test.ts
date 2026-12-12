import { expect, test } from "bun:test";
import {
  acpSystemPromptMeta,
  antigravitySessionMeta,
  antigravitySystemPromptAppendSupported,
  codexConfigOverrides,
  KITE_SHARED_MEMORY_PROMPT,
  KITE_SYSTEM_PROMPT,
  kiteCliPath,
  kiteMcpServers,
  kiteSetupPath,
  kiteSystemPrompt,
  knowledgeConfigured,
  renderProjectMemoryIndex,
} from "../src/kite-context";

test("KITE_SYSTEM_PROMPT covers subtasks, runtime defaults, host/desktop, shared memory, and structured questions", () => {
  expect(KITE_SYSTEM_PROMPT).toContain("kite acp");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_*");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_answer");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_decide");
  expect(KITE_SYSTEM_PROMPT).toContain("Only the root asks the user");
  expect(KITE_SYSTEM_PROMPT).toContain("ask in your own session first");
  expect(KITE_SYSTEM_PROMPT).toContain("antigravity/gemini-4-neon/xhigh");
  expect(KITE_SYSTEM_PROMPT).toContain("gpt-6.2-sol/max");
  expect(KITE_SYSTEM_PROMPT).toContain("kite desktop");
  expect(KITE_SYSTEM_PROMPT).toContain("structured user-question tool");
  expect(KITE_SYSTEM_PROMPT).toContain(KITE_SHARED_MEMORY_PROMPT);
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("list_index");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("decision");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("pitfall");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("expected_revision");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("repo-relative");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("Never record facts derivable");
});

test("kiteCliPath prefers KITE_CLI_PATH, then ~/.local/bin/kite, then PATH", () => {
  const existing = new Set(["/custom/kite", "/home/u/.local/bin/kite"]);
  expect(
    kiteCliPath(
      { KITE_CLI_PATH: "/custom/kite" },
      () => "/usr/bin/kite",
      (p) => existing.has(p),
      "/home/u",
    ),
  ).toBe("/custom/kite");
  expect(
    kiteCliPath(
      {},
      () => "/usr/bin/kite",
      (p) => existing.has(p),
      "/home/u",
    ),
  ).toBe("/home/u/.local/bin/kite");
  expect(
    kiteCliPath(
      {},
      () => "/usr/bin/kite",
      () => false,
      "/home/u",
    ),
  ).toBe("/usr/bin/kite");
  expect(
    kiteCliPath(
      { KITE_CLI_PATH: "relative/kite" },
      () => "/usr/bin/kite",
      () => true,
      "/home/u",
    ),
  ).toBeNull();
});

test("kiteSetupPath and knowledgeConfigured resolve Outline setup cleanly", () => {
  const existing = new Set(["/home/u/.local/bin/kite-setup", "/home/u/.config/kite/outline.json"]);
  expect(
    kiteSetupPath(
      {},
      () => null,
      (p) => existing.has(p),
      "/home/u",
    ),
  ).toBe("/home/u/.local/bin/kite-setup");
  expect(knowledgeConfigured({}, (p) => existing.has(p), "/home/u")).toBe(true);
  expect(
    knowledgeConfigured(
      { OUTLINE_URL: "https://outline.ts.net", OUTLINE_API_KEY: "ol_api_123" },
      () => false,
      "/home/u",
    ),
  ).toBe(true);
  expect(knowledgeConfigured({}, () => false, "/home/u")).toBe(false);
});

test("kiteMcpServers injects kite and kite_acp and conditionally adds knowledge MCP", () => {
  const servers = kiteMcpServers(
    { KITE_SESSION_ID: "a".repeat(32) },
    () => "/usr/local/bin/kite",
    () => false,
    "/home/u",
  );
  expect(servers).toEqual([
    {
      name: "kite",
      command: "/usr/local/bin/kite",
      args: ["mcp"],
      env: [{ name: "KITE_SESSION_ID", value: "a".repeat(32) }],
    },
    {
      name: "kite_acp",
      command: "/usr/local/bin/kite",
      args: ["acp", "mcp"],
      env: [{ name: "KITE_SESSION_ID", value: "a".repeat(32) }],
    },
  ]);

  const existing = new Set([
    "/home/u/.local/bin/kite",
    "/home/u/.local/bin/kite-setup",
    "/home/u/.config/kite/outline.json",
  ]);
  const withKnowledge = kiteMcpServers(
    {},
    () => null,
    (p) => existing.has(p),
    "/home/u",
  );
  expect(withKnowledge.map((s) => s.name)).toEqual(["kite", "kite_acp", "knowledge"]);
  expect(withKnowledge[2]).toEqual({
    name: "knowledge",
    command: "/home/u/.local/bin/kite-setup",
    args: ["outline", "mcp"],
    env: [],
  });

  const disabledKnowledge = kiteMcpServers(
    { KITE_DISABLE_KNOWLEDGE_MCP: "1" },
    () => null,
    (p) => existing.has(p),
    "/home/u",
  );
  expect(disabledKnowledge.map((s) => s.name)).toEqual(["kite", "kite_acp"]);

  expect(
    kiteMcpServers(
      { KITE_DISABLE_MCP_INJECTION: "1" },
      () => "/usr/local/bin/kite",
      () => true,
      "/home/u",
    ),
  ).toEqual([]);

  expect(
    kiteMcpServers(
      {},
      () => null,
      () => false,
      "/home/u",
    ),
  ).toEqual([]);
});

test("renderProjectMemoryIndex filters project + global, enforces caps, and fails open", () => {
  const cacheJson = JSON.stringify({
    version: 2,
    synced_at: "2026-12-07T12:00:00Z",
    entries: [
      {
        id: "k1",
        project: "kite",
        kind: "pitfall",
        status: "verified",
        title: "PulseAudio",
        trigger: "排查音频崩溃时",
        summary: "保持 stream_audio = enabled",
        updated_at: "2026-12-07T10:00:00Z",
      },
      {
        id: "k-draft",
        project: "kite",
        kind: "pitfall",
        status: "draft",
        title: "Draft ignored",
        trigger: "Draft",
        summary: "Should not appear",
        updated_at: "2026-12-07T11:00:00Z",
      },
      {
        id: "k-other",
        project: "other",
        kind: "decision",
        status: "verified",
        title: "Other project",
        trigger: "Other",
        summary: "Should not appear",
        updated_at: "2026-12-07T11:00:00Z",
      },
      {
        id: "g1",
        project: "global",
        kind: "convention",
        status: "verified",
        title: "Evidence rule",
        trigger: "回答排查问题时",
        summary: "必须给出具体文件与行号证据",
        updated_at: "2026-12-06T09:00:00Z",
      },
    ],
  });

  const block = renderProjectMemoryIndex({
    cwd: "/Users/wenshiqi/Documents/workspace/kite",
    homeDir: "/home/u",
    env: {},
    readText: (p) => (p === "/home/u/.cache/kite/knowledge-index.json" ? cacheJson : null),
  });
  expect(block).not.toBeNull();
  expect(block).toContain("<kite-shared-memory-index>");
  expect(block).toContain("[k1] (pitfall | kite)");
  expect(block).toContain("[g1] (convention | global)");
  expect(block).not.toContain("k-draft");
  expect(block).not.toContain("k-other");

  // Fails open on corrupt JSON or missing file
  expect(
    renderProjectMemoryIndex({
      cwd: "/Users/wenshiqi/Documents/workspace/kite",
      homeDir: "/home/u",
      env: {},
      readText: () => "{broken json",
    }),
  ).toBeNull();

  // Enforces 20-entry and 3072-byte hard caps
  const manyEntries = Array.from({ length: 40 }, (_, i) => ({
    id: `m-${i}`,
    project: "kite",
    kind: "decision",
    status: "verified",
    title: `Title ${i}`,
    trigger: `Trigger condition number ${i} with enough detail`,
    summary: `Summary conclusion number ${i} with enough detail to exercise byte cap`,
    updated_at: `2026-12-07T10:${String(i % 60).padStart(2, "0")}:00Z`,
  }));
  const capped = renderProjectMemoryIndex({
    cwd: "/repo/kite",
    homeDir: "/home/u",
    env: {},
    readText: () => JSON.stringify({ version: 2, entries: manyEntries }),
  });
  expect(capped).not.toBeNull();
  const cappedText = capped ?? "";
  const cappedLines = cappedText.split("\n").filter((l) => l.startsWith("- ["));
  expect(cappedLines.length).toBeLessThanOrEqual(20);
  expect(Buffer.byteLength(cappedText, "utf8")).toBeLessThanOrEqual(3072);

  const fullPrompt = kiteSystemPrompt({
    cwd: "/repo/kite",
    homeDir: "/home/u",
    env: {},
    readText: () => cacheJson,
  });
  expect(fullPrompt).toContain(KITE_SYSTEM_PROMPT);
  expect(fullPrompt).toContain("<kite-shared-memory-index>");
});

test("system prompt metadata is capability-gated for Antigravity and generic ACP", () => {
  expect(antigravitySystemPromptAppendSupported({})).toBe(false);
  expect(
    antigravitySystemPromptAppendSupported({
      _meta: { antigravity: { systemPrompt: { append: true } } },
    }),
  ).toBe(true);
  expect(antigravitySessionMeta(false)).toBeUndefined();
  expect(antigravitySessionMeta(true)).toEqual({
    antigravity: { systemPrompt: { append: KITE_SYSTEM_PROMPT } },
  });

  expect(acpSystemPromptMeta({})).toBeUndefined();
  expect(acpSystemPromptMeta({ _meta: { systemPrompt: { append: true } } })).toEqual({
    systemPrompt: {
      mode: "append",
      content: [{ type: "text", text: KITE_SYSTEM_PROMPT }],
    },
  });
});

test("codexConfigOverrides emits runtime model defaults, developer_instructions, and Kite MCP overrides", () => {
  const args = codexConfigOverrides(
    {},
    () => "/home/u/.local/bin/kite",
    () => false,
    "/home/u",
  );
  expect(args).toEqual([
    "-c",
    'model="gpt-6.2-sol"',
    "-c",
    'model_reasoning_effort="max"',
    "-c",
    `developer_instructions=${JSON.stringify(KITE_SYSTEM_PROMPT)}`,
    "-c",
    'mcp_servers.kite.command="/home/u/.local/bin/kite"',
    "-c",
    'mcp_servers.kite.args=["mcp"]',
    "-c",
    'mcp_servers.kite_acp.command="/home/u/.local/bin/kite"',
    "-c",
    'mcp_servers.kite_acp.args=["acp","mcp"]',
  ]);

  const existing = new Set([
    "/home/u/.local/bin/kite",
    "/home/u/.local/bin/kite-setup",
    "/home/u/.config/kite/outline.json",
  ]);
  const withKnowledge = codexConfigOverrides(
    {},
    () => null,
    (p) => existing.has(p),
    "/home/u",
  );
  expect(withKnowledge).toContain('mcp_servers.knowledge.command="/home/u/.local/bin/kite-setup"');
  expect(withKnowledge).toContain('mcp_servers.knowledge.args=["outline","mcp"]');
});
