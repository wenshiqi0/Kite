import { expect, test } from "bun:test";
import {
  acpSystemPromptMeta,
  antigravityMcpServers,
  antigravitySessionMeta,
  antigravitySystemPromptAppendSupported,
  clearCallerBinding,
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
  expect(KITE_SYSTEM_PROMPT).toContain("kite_session_title");
  expect(KITE_SYSTEM_PROMPT).toContain("// Purpose:");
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

test("KITE_SYSTEM_PROMPT separates current work from user-approved standalone investigations", () => {
  expect(KITE_SYSTEM_PROMPT).toContain("Never launch harness-local subagents");
  expect(KITE_SYSTEM_PROMPT).toMatch(/current task.*spawn child sessions.*summarize/);
  expect(KITE_SYSTEM_PROMPT).toMatch(/binds the parent.*KITE_SESSION_ID.*CODEX_THREAD_ID/);
  expect(KITE_SYSTEM_PROMPT).toMatch(/unrelated issue.*impact.*Ask whether.*top-level session/);
  expect(KITE_SYSTEM_PROMPT).toContain("Do not pursue it here or as a child");
  expect(KITE_SYSTEM_PROMPT).toMatch(
    /`standalone: true`.*`--standalone`.*only after user approval/,
  );
  expect(KITE_SYSTEM_PROMPT).toMatch(/explicitly requests an independent session.*directly/);
  expect(KITE_SYSTEM_PROMPT).toMatch(/structured user-question tool.*standalone proposals/);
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

  // Respects --include-default-customizations and --include_default_customizations false/0 variants.
  for (const command of [
    ["agy", "acp", "--include-default-customizations=false"],
    ["agy", "acp", "--include-default-customizations=FALSE"],
    ["agy", "acp", "--include-default-customizations=0"],
    ["agy", "acp", "--include-default-customizations", "False"],
    ["agy", "acp", "--include-default-customizations", "0"],
    ["agy", "acp", "--include_default_customizations=false"],
    ["agy", "acp", "--include_default_customizations=0"],
    ["agy", "acp", "--include_default_customizations", "FALSE"],
    ["agy", "acp", "--include_default_customizations", "0"],
  ]) {
    expect(antigravityMcpServers(env, opts(fullGlobal, command)).map((s) => s.name)).toEqual([
      "kite",
      "kite_acp",
      "knowledge",
    ]);
  }
  // Last --include-default-customizations flag wins.
  expect(
    antigravityMcpServers(
      env,
      opts(fullGlobal, [
        "agy",
        "acp",
        "--include-default-customizations=false",
        "--include-default-customizations=true",
      ]),
    ),
  ).toEqual([]);

  // Non-stdio transport or override fields fail open, while explicit type: "stdio" matches.
  const transportAndOverrideGlobal = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"], type: "stdio" },
      kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"], cwd: "/tmp/other" },
      knowledge: {
        command: "/home/u/.local/bin/kite-setup",
        args: ["outline", "mcp"],
        type: "http",
      },
    },
  });
  expect(antigravityMcpServers(env, opts(transportAndOverrideGlobal)).map((s) => s.name)).toEqual([
    "kite_acp",
    "knowledge",
  ]);

  for (const field of [
    { url: "https://example.com/mcp" },
    { httpUrl: "https://example.com/mcp" },
    { serverUrl: "https://example.com/mcp" },
    { cwd: "/other" },
    { type: "sse" },
    { type: "" },
  ]) {
    const configWithOverride = JSON.stringify({
      mcpServers: {
        kite: { command: "/home/u/.local/bin/kite", args: ["mcp"], ...field },
        kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"] },
        knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
      },
    });
    expect(antigravityMcpServers(env, opts(configWithOverride)).map((s) => s.name)).toEqual([
      "kite",
    ]);
  }

  // Extra or non-string env keys (such as stale OUTLINE_URL / OUTLINE_API_KEY) fail open.
  const staleEnvGlobal = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"], env: { DEBUG: 1 } },
      kite_acp: {
        command: "/home/u/.local/bin/kite",
        args: ["acp", "mcp"],
        env: { EXTRA_FLAG: "1" },
      },
      knowledge: {
        command: "/home/u/.local/bin/kite-setup",
        args: ["outline", "mcp"],
        env: { OUTLINE_URL: "https://stale.example", OUTLINE_API_KEY: "stale_key" },
      },
    },
  });
  expect(antigravityMcpServers(env, opts(staleEnvGlobal)).map((s) => s.name)).toEqual([
    "kite",
    "kite_acp",
    "knowledge",
  ]);
  // Extra env key matching process env still deduplicates.
  const matchingExtraEnvGlobal = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"], env: { EXTRA_FLAG: "1" } },
      kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"] },
      knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
    },
  });
  expect(antigravityMcpServers({ ...env, EXTRA_FLAG: "1" }, opts(matchingExtraEnvGlobal))).toEqual(
    [],
  );
  // Stale KITE_SESSION_ID in global config fails open even when session env omits KITE_SESSION_ID.
  const staleSessionIdGlobal = JSON.stringify({
    mcpServers: {
      kite: {
        command: "/home/u/.local/bin/kite",
        args: ["mcp"],
        env: { KITE_SESSION_ID: "stale" },
      },
      kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"] },
      knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
    },
  });
  expect(antigravityMcpServers({}, opts(staleSessionIdGlobal)).map((s) => s.name)).toEqual([
    "kite",
  ]);

  // Last absolute --gemini-dir / --gemini_dir wins.
  const lookedUpPaths: string[] = [];
  const multiDirResult = antigravityMcpServers(env, {
    command: [
      "agy",
      "acp",
      "--gemini-dir",
      "/first/gemini",
      "--gemini_dir=/second/gemini",
      "--gemini-dir",
      "relative/ignored",
    ],
    which: () => null,
    exists: (p) => existing.has(p),
    homeDir: "/home/u",
    readText: (p) => {
      lookedUpPaths.push(p);
      return p === "/second/gemini/config/mcp_config.json" ? fullGlobal : null;
    },
  });
  expect(lookedUpPaths).toEqual(["/second/gemini/config/mcp_config.json"]);
  expect(multiDirResult).toEqual([]);

  // When options.homeDir is omitted, env / /usr/bin/env HOME=/abs/path locates mcp_config.json.
  for (const command of [
    ["env", "HOME=/isolated/home", "agy", "acp"],
    ["/usr/bin/env", "-u", "FOO", "BAR=1", "HOME=/first/home", "HOME=/isolated/home", "agy", "acp"],
  ]) {
    const paths: string[] = [];
    const deduped = antigravityMcpServers(
      { ...env, KITE_CLI_PATH: "/custom/kite", KITE_DISABLE_KNOWLEDGE_MCP: "1" },
      {
        command,
        exists: (p) => p === "/custom/kite",
        readText: (p) => {
          paths.push(p);
          return p === "/isolated/home/.gemini/config/mcp_config.json"
            ? JSON.stringify({
                mcpServers: {
                  kite: { command: "/custom/kite", args: ["mcp"] },
                  kite_acp: { command: "/custom/kite", args: ["acp", "mcp"] },
                },
              })
            : null;
        },
      },
    );
    expect(paths).toEqual(["/isolated/home/.gemini/config/mcp_config.json"]);
    expect(deduped).toEqual([]);
  }
  // HOME=... appearing after the command executable is NOT treated as an env assignment.
  const nonEnvPaths: string[] = [];
  antigravityMcpServers(
    { ...env, KITE_CLI_PATH: "/custom/kite", KITE_DISABLE_KNOWLEDGE_MCP: "1" },
    {
      command: ["env", "agy", "HOME=/wrong/home"],
      exists: (p) => p === "/custom/kite",
      readText: (p) => {
        nonEnvPaths.push(p);
        return null;
      },
    },
  );
  expect(nonEnvPaths[0]).not.toBe("/wrong/home/.gemini/config/mcp_config.json");

  // Malformed JSON fails open and keeps all injections.
  expect(antigravityMcpServers(env, opts("{bad json")).map((s) => s.name)).toEqual([
    "kite",
    "kite_acp",
    "knowledge",
  ]);
});

test("antigravityMcpServers evaluates full env wrapper semantics and fails open on unknown flags", () => {
  const existing = new Set([
    "/home/u/.local/bin/kite",
    "/home/u/.local/bin/kite-setup",
    "/home/u/.config/kite/outline.json",
  ]);
  const baseEnv = {
    HOME: "/home/u",
    KITE_SESSION_ID: "a".repeat(32),
    OUTLINE_URL: "https://outline.example",
    OUTLINE_API_KEY: "ol_secret_123",
  };
  const globalWithoutEnv = JSON.stringify({
    mcpServers: {
      kite: { command: "/home/u/.local/bin/kite", args: ["mcp"] },
      kite_acp: { command: "/home/u/.local/bin/kite", args: ["acp", "mcp"] },
      knowledge: { command: "/home/u/.local/bin/kite-setup", args: ["outline", "mcp"] },
    },
  });
  const runWith = (
    command: string[],
    configText: string = globalWithoutEnv,
    env: NodeJS.ProcessEnv = baseEnv,
  ) => {
    const readPaths: string[] = [];
    const servers = antigravityMcpServers(env, {
      command,
      which: () => null,
      exists: (p) => existing.has(p),
      homeDir: undefined,
      readText: (p) => {
        readPaths.push(p);
        return p === "/isolated/.gemini/config/mcp_config.json" ? configText : null;
      },
    });
    return { servers, readPaths };
  };

  // Repro 1: `-u KITE_SESSION_ID` (and `-uNAME`, `--unset=NAME`, `--unset NAME`) strips KITE_SESSION_ID
  // from child env, so global kite/kite_acp do NOT inherit it and must still be injected,
  // while knowledge still inherits OUTLINE_URL + OUTLINE_API_KEY and deduplicates.
  for (const command of [
    ["/usr/bin/env", "-u", "KITE_SESSION_ID", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "-uKITE_SESSION_ID", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "--unset=KITE_SESSION_ID", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "--unset", "KITE_SESSION_ID", "HOME=/isolated", "agy", "acp"],
  ]) {
    const { servers, readPaths } = runWith(command);
    expect(readPaths).toEqual(["/isolated/.gemini/config/mcp_config.json"]);
    expect(servers.map((s) => s.name)).toEqual(["kite", "kite_acp"]);
  }

  // Repro 2: `KITE_SESSION_ID=other` overrides child env to a different value -> kite/kite_acp injected.
  for (const command of [
    ["/usr/bin/env", "HOME=/isolated", "KITE_SESSION_ID=other", "agy", "acp"],
    ["/usr/bin/env", "--", "HOME=/isolated", "KITE_SESSION_ID=other", "agy", "acp"],
  ]) {
    const { servers, readPaths } = runWith(command);
    expect(readPaths).toEqual(["/isolated/.gemini/config/mcp_config.json"]);
    expect(servers.map((s) => s.name)).toEqual(["kite", "kite_acp"]);
  }

  // Repro 3: `-i` / `--ignore-environment` / `-` clears KITE_SESSION_ID + OUTLINE_* -> all 3 injected.
  for (const command of [
    ["/usr/bin/env", "-i", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "--ignore-environment", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "-", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "-iu", "UNUSED", "HOME=/isolated", "agy", "acp"],
  ]) {
    const { servers, readPaths } = runWith(command);
    expect(readPaths).toEqual(["/isolated/.gemini/config/mcp_config.json"]);
    expect(servers.map((s) => s.name)).toEqual(["kite", "kite_acp", "knowledge"]);
  }

  // `-u OUTLINE_URL` / `-u OUTLINE_API_KEY` prevents knowledge deduplication while keeping kite deduped.
  for (const command of [
    ["/usr/bin/env", "-u", "OUTLINE_URL", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "-u", "OUTLINE_API_KEY", "HOME=/isolated", "agy", "acp"],
    ["/usr/bin/env", "HOME=/isolated", "OUTLINE_URL=https://other.example", "agy", "acp"],
  ]) {
    const { servers, readPaths } = runWith(command);
    expect(readPaths).toEqual(["/isolated/.gemini/config/mcp_config.json"]);
    expect(servers.map((s) => s.name)).toEqual(["knowledge"]);
  }

  // Global entry explicitly setting the required env still deduplicates even when wrapper unset it.
  const explicitGlobal = JSON.stringify({
    mcpServers: {
      kite: {
        command: "/home/u/.local/bin/kite",
        args: ["mcp"],
        env: { KITE_SESSION_ID: baseEnv.KITE_SESSION_ID },
      },
      kite_acp: {
        command: "/home/u/.local/bin/kite",
        args: ["acp", "mcp"],
        env: { KITE_SESSION_ID: baseEnv.KITE_SESSION_ID },
      },
      knowledge: {
        command: "/home/u/.local/bin/kite-setup",
        args: ["outline", "mcp"],
        env: { OUTLINE_URL: baseEnv.OUTLINE_URL, OUTLINE_API_KEY: baseEnv.OUTLINE_API_KEY },
      },
    },
  });
  expect(
    runWith(["/usr/bin/env", "-i", "HOME=/isolated", "agy", "acp"], explicitGlobal).servers,
  ).toEqual([]);

  // `--` separator still applies assignments and deduplicates when child inherits everything needed.
  expect(runWith(["/usr/bin/env", "--", "HOME=/isolated", "agy", "acp"]).servers).toEqual([]);

  // Unknown/complex flags (`-S`, `--split-string`, `-C`, `--chdir`, `-P`) or malformed `-u` or cleared HOME fail open.
  for (const command of [
    ["/usr/bin/env", "-S", "HOME=/isolated agy acp"],
    ["/usr/bin/env", "--split-string=HOME=/isolated agy acp"],
    ["/usr/bin/env", "-C", "/isolated", "agy", "acp"],
    ["/usr/bin/env", "--chdir=/isolated", "agy", "acp"],
    ["/usr/bin/env", "-P", "/usr/bin", "agy", "acp"],
    ["/usr/bin/env", "-u"],
    ["/usr/bin/env", "--unset"],
    ["/usr/bin/env", "--unset="],
    ["/usr/bin/env", "-u", "HOME", "agy", "acp"],
    ["/usr/bin/env", "-i", "agy", "acp"],
    ["/usr/bin/env", "HOME=relative/dir", "agy", "acp"],
  ]) {
    const readPaths: string[] = [];
    const servers = antigravityMcpServers(baseEnv, {
      command,
      which: () => null,
      exists: (p) => existing.has(p),
      readText: (p) => {
        readPaths.push(p);
        return explicitGlobal;
      },
    });
    expect(readPaths).toEqual([]);
    expect(servers.map((s) => s.name)).toEqual(["kite", "kite_acp", "knowledge"]);
  }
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

test("a managed owner starts with one fresh identity even when launched from Codex", () => {
  const env: NodeJS.ProcessEnv = {
    HOME: "/home/u",
    KITE_SESSION_ID: "old",
    CODEX_THREAD_ID: "old-thread",
    KITE_CODEX_MCP_SOCKET: "/tmp/old.sock",
  };
  clearCallerBinding(env);
  expect(env).toEqual({ HOME: "/home/u" });
  env.KITE_SESSION_ID = "b".repeat(32);
  const acp = kiteMcpServers(
    env,
    () => "/bin/kite",
    () => false,
    env.HOME,
  ).find((s) => s.name === "kite_acp");
  expect(acp?.env).toEqual([{ name: "KITE_SESSION_ID", value: env.KITE_SESSION_ID }]);
});

test("only Codex's kite_acp MCP receives the fresh owner socket, never the launcher's IDs", () => {
  const env = { KITE_SESSION_ID: "a".repeat(32), CODEX_THREAD_ID: "other-thread" };
  const overrides = (disabled: boolean) =>
    codexConfigOverrides(
      { ...env, KITE_DISABLE_MCP_INJECTION: disabled ? "1" : "0" },
      () => "/bin/kite",
      () => false,
      "/home/u",
      undefined,
      "/tmp/current.sock",
    );
  expect(overrides(false).filter((s) => s.includes(".env."))).toEqual([
    'mcp_servers.kite_acp.env.KITE_CODEX_MCP_SOCKET="/tmp/current.sock"',
  ]);
  expect(overrides(true).some((s) => s.includes("current.sock"))).toBe(false);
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
