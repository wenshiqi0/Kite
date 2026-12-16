import { expect, test } from "bun:test";
import {
  acpSystemPromptMeta,
  antigravityMcpServers,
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

const diskWarning = "- WARNING — The workspace disk has 20 GiB or less available.";

test("KITE_SYSTEM_PROMPT covers subtasks, runtime defaults, host/desktop, shared memory, and structured questions", () => {
  expect(KITE_SYSTEM_PROMPT).toContain("kite acp");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_*");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_list");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_read");
  expect(KITE_SYSTEM_PROMPT).toContain("recentTurns");
  expect(KITE_SYSTEM_PROMPT).toContain("do not fall back to SSH");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_answer");
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_decide");
  expect(KITE_SYSTEM_PROMPT).toContain("Only the root asks the user");
  expect(KITE_SYSTEM_PROMPT).toContain("ask in your own session first");
  expect(KITE_SYSTEM_PROMPT).toContain("antigravity/gemini-4-neon/xhigh");
  expect(KITE_SYSTEM_PROMPT).toContain("gpt-6.2-sol/max");
  expect(KITE_SYSTEM_PROMPT).toContain("kite desktop");
  expect(KITE_SYSTEM_PROMPT).not.toMatch(/disk|large writes/i);
  expect(KITE_SYSTEM_PROMPT).toContain("structured user-question tool");
  expect(KITE_SYSTEM_PROMPT).toContain(KITE_SHARED_MEMORY_PROMPT);
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("list_index");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("decision");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("pitfall");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("expected_revision");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("repo-relative");
  expect(KITE_SHARED_MEMORY_PROMPT).toContain("Never record facts derivable");
});

test("disk changes preserve prompt bytes and warn only at or below 20 GiB on any volume", () => {
  const cwd = "/private/workspace";
  const paths: string[] = [];
  const blocksPerGiB = 2 ** 30 / 4096;
  const threshold = 20 * blocksPerGiB;
  const render = (totalGiB: number, bavail: number) =>
    kiteSystemPrompt({
      cwd,
      env: { KITE_DISABLE_KNOWLEDGE_MCP: "1" },
      statfs: (path) => {
        paths.push(path);
        return { blocks: totalGiB * blocksPerGiB, bsize: 4096, bavail };
      },
    });
  const normal = render(100, 62 * blocksPerGiB);
  expect(normal).toBe(KITE_SYSTEM_PROMPT);
  expect(render(930, threshold + 1)).toBe(normal);
  const warning = render(100, threshold);
  expect(warning).toBe(`${KITE_SYSTEM_PROMPT}\n${diskWarning}`);
  expect(render(220, threshold - 1)).toBe(warning);
  expect(render(930, 0)).toBe(warning);
  expect(render(100, threshold + 1)).toBe(normal);
  expect(paths).toEqual(Array(6).fill(cwd));
});

test("unavailable or invalid disk stats never prevent prompt creation", () => {
  const cwd = "/missing";
  const readText = () => null;
  for (const statfs of [
    () => {
      throw new Error("unreadable filesystem");
    },
    () => ({ blocks: 0, bsize: 4096, bavail: 0 }),
    () => ({ blocks: 100, bsize: 0, bavail: 5 }),
    () => ({ blocks: 100, bsize: 4096, bavail: Number.NaN }),
  ]) {
    expect(kiteSystemPrompt({ cwd, readText, statfs })).toBe(KITE_SYSTEM_PROMPT);
  }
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

test("antigravityMcpServers omits entries identically configured in global mcp_config.json", () => {
  const existing = new Set([
    "/home/u/.local/bin/kite",
    "/home/u/.local/bin/kite-setup",
    "/home/u/.config/kite/outline.json",
  ]);
  const env = { KITE_SESSION_ID: "a".repeat(32) };
  const opts = (configText: string | null, command?: string[]) => ({
    command,
    which: () => null,
    exists: (p: string) => existing.has(p),
    homeDir: "/home/u",
    readText: (p: string) => (p === "/home/u/.gemini/config/mcp_config.json" ? configText : null),
  });

  // Missing global config injects all servers.
  expect(antigravityMcpServers(env, opts(null)).map((s) => s.name)).toEqual([
    "kite",
    "kite_acp",
    "knowledge",
  ]);

  // Identical active global config deduplicates all three.
  const fullGlobal = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"] },
      kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"] },
      knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
    },
  });
  expect(antigravityMcpServers(env, opts(fullGlobal))).toEqual([]);

  // Disabled, mismatched command/args, or conflicting env override still injects.
  const partialGlobal = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"], disabled: true },
      kite_acp: {
        command: "/home/u/.local/bin/kite",
        args: ["acp", "mcp"],
        env: { KITE_SESSION_ID: "b".repeat(32) },
      },
      knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
    },
  });
  expect(antigravityMcpServers(env, opts(partialGlobal)).map((s) => s.name)).toEqual([
    "kite",
    "kite_acp",
  ]);

  // Respects --include-default-customizations=false by keeping all injections.
  expect(
    antigravityMcpServers(
      env,
      opts(fullGlobal, ["agy", "acp", "--include-default-customizations=false"]),
    ).map((s) => s.name),
  ).toEqual(["kite", "kite_acp", "knowledge"]);

  // Malformed JSON fails open and keeps all injections.
  expect(antigravityMcpServers(env, opts("{bad json")).map((s) => s.name)).toEqual([
    "kite",
    "kite_acp",
    "knowledge",
  ]);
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

  const render = (freeGiB: number) =>
    kiteSystemPrompt({
      cwd: "/repo/kite",
      homeDir: "/home/u",
      env: {},
      readText: () => cacheJson,
      statfs: () => ({ blocks: 100 * 2 ** 20, bsize: 1024, bavail: freeGiB * 2 ** 20 }),
    });
  const prefix = `${KITE_SYSTEM_PROMPT}\n\n${block}`;
  expect(render(21)).toBe(prefix);
  expect(render(20)).toBe(`${prefix}\n${diskWarning}`);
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

test("boolean ACP prompt support gates the disk lookup and prompt together", () => {
  let reads = 0;
  const options = {
    cwd: "/repo",
    readText: () => null,
    statfs: () => {
      reads++;
      return { blocks: 1024, bsize: 4096, bavail: 50 };
    },
  };
  expect(acpSystemPromptMeta({ _meta: { systemPrompt: false } }, options)).toBeUndefined();
  expect(antigravitySessionMeta(false, options)).toBeUndefined();
  expect(reads).toBe(0);
  expect(acpSystemPromptMeta({ _meta: { systemPrompt: true } }, options)).toEqual({
    systemPrompt: {
      mode: "append",
      content: [{ type: "text", text: `${KITE_SYSTEM_PROMPT}\n${diskWarning}` }],
    },
  });
  expect(reads).toBe(1);
  expect(antigravitySessionMeta(true, options)).toEqual({
    antigravity: { systemPrompt: { append: `${KITE_SYSTEM_PROMPT}\n${diskWarning}` } },
  });
  expect(reads).toBe(2);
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
