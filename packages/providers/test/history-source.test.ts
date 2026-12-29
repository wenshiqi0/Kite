import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { harnessDirectory } from "../src/harness";
import { resolveHistorySource } from "../src/history-source";

const roots: string[] = [];
const savedEnv = {
  HOME: process.env.HOME,
  CODEX_HOME: process.env.CODEX_HOME,
  CLAUDE_CONFIG_DIR: process.env.CLAUDE_CONFIG_DIR,
  KITE_HARNESS_STATE_DIR: process.env.KITE_HARNESS_STATE_DIR,
};

function makeHome(): string {
  const root = mkdtempSync(join(tmpdir(), "kite-history-source-"));
  roots.push(root);
  process.env.HOME = root;
  delete process.env.CODEX_HOME;
  delete process.env.CLAUDE_CONFIG_DIR;
  delete process.env.KITE_HARNESS_STATE_DIR;
  return root;
}

afterEach(() => {
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  while (roots.length) rmSync(roots.pop() as string, { recursive: true, force: true });
});

test("resolveHistorySource unifies harness, codex and claude lookup with containment checks", async () => {
  const root = makeHome();
  const thread = "12345678-1234-1234-1234-123456789abc";

  // 1. Managed harness (pending -> present -> rejects path kind / symlink escape)
  expect(await resolveHistorySource({ provider: "antigravity", kind: "id", value: thread })).toBe(
    null,
  );
  const harnessDir = harnessDirectory(thread);
  mkdirSync(harnessDir, { recursive: true });
  const harnessLog = join(harnessDir, "history.jsonl");
  writeFileSync(harnessLog, '{"type":"response_item"}\n');
  const resolvedHarness = await resolveHistorySource({
    provider: "antigravity",
    kind: "id",
    value: thread,
  });
  expect(resolvedHarness?.file.endsWith("/history.jsonl")).toBe(true);
  expect(resolvedHarness?.native).toBe(false);
  expect(resolveHistorySource({ provider: "pi", kind: "path", value: harnessLog })).rejects.toThrow(
    "managed harness history requires thread id",
  );

  // 2. Codex active, archived, path, missing inside root (pending), and escape rejection
  const codexActive = join(root, ".codex/sessions/2026/12/29");
  const codexArchived = join(root, ".codex/archived_sessions");
  mkdirSync(codexActive, { recursive: true });
  mkdirSync(codexArchived, { recursive: true });
  const activeLog = join(codexActive, `rollout-2026-12-29-${thread}.jsonl`);
  writeFileSync(activeLog, '{"type":"response_item"}\n');
  const resolvedCodex = await resolveHistorySource({
    provider: "codex",
    kind: "id",
    value: thread,
  });
  expect(resolvedCodex?.file.endsWith(`rollout-2026-12-29-${thread}.jsonl`)).toBe(true);
  expect(resolvedCodex?.native).toBe(false);

  const archivedThread = "22345678-1234-1234-1234-123456789abc";
  const archivedLog = join(codexArchived, `rollout-2026-12-29-${archivedThread}.jsonl`);
  writeFileSync(archivedLog, '{"type":"response_item"}\n');
  expect(
    await resolveHistorySource({
      provider: "codex",
      kind: "id",
      value: archivedThread,
      includeArchived: false,
      allowNativeFallback: false,
    }),
  ).toBe(null);
  const resolvedArchived = await resolveHistorySource({
    provider: "codex",
    kind: "id",
    value: archivedThread,
    includeArchived: true,
    allowNativeFallback: false,
  });
  expect(resolvedArchived?.file.endsWith(`rollout-2026-12-29-${archivedThread}.jsonl`)).toBe(true);

  expect(
    await resolveHistorySource({
      provider: "codex",
      kind: "path",
      value: join(codexActive, "rollout-missing.jsonl"),
    }),
  ).toBe(null);
  expect(
    resolveHistorySource({
      provider: "codex",
      kind: "path",
      value: join(root, "outside.jsonl"),
    }),
  ).rejects.toThrow("invalid history source");

  const secret = join(root, "secret.jsonl");
  writeFileSync(secret, "secret\n");
  const symlinkEscape = join(codexActive, "rollout-escape.jsonl");
  symlinkSync(secret, symlinkEscape);
  expect(
    resolveHistorySource({ provider: "codex", kind: "path", value: symlinkEscape }),
  ).rejects.toThrow("invalid history source");

  // 3. Claude id, path, missing inside projects (pending), and escape rejection
  const claudeDir = join(root, ".claude/projects/demo");
  mkdirSync(claudeDir, { recursive: true });
  const claudeLog = join(claudeDir, "claude-session-1.jsonl");
  writeFileSync(claudeLog, '{"type":"user"}\n');
  const resolvedClaudeId = await resolveHistorySource({
    provider: "claude",
    kind: "id",
    value: "claude-session-1",
  });
  expect(resolvedClaudeId?.file.endsWith("/claude-session-1.jsonl")).toBe(true);
  const resolvedClaudePath = await resolveHistorySource({
    provider: "claude",
    kind: "path",
    value: claudeLog,
  });
  expect(resolvedClaudePath?.file).toBe(resolvedClaudeId?.file);
  expect(
    await resolveHistorySource({
      provider: "claude",
      kind: "path",
      value: join(claudeDir, "not-yet-created.jsonl"),
    }),
  ).toBe(null);
  expect(
    resolveHistorySource({
      provider: "claude",
      kind: "path",
      value: join(root, ".claude/settings.jsonl"),
    }),
  ).rejects.toThrow("invalid history source");

  // 4. Unknown provider rejected
  expect(resolveHistorySource({ provider: "unknown", kind: "id", value: thread })).rejects.toThrow(
    "invalid history provider",
  );
});
