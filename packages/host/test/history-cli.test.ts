import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
import { object, parse } from "@kite/protocol";
import { run } from "@kite/runtime";

const cli = join(import.meta.dir, "../src/cli.ts");
const roots: string[] = [];

afterEach(() => {
  while (roots.length) rmSync(roots.pop() as string, { recursive: true, force: true });
});

async function runCli(home: string, args: string[], input?: string) {
  return run([process.execPath, cli, ...args], {
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: home,
    },
    ...(input === undefined ? {} : { input }),
    timeout: 15_000,
    allowFailure: true,
  });
}

test("unified host CLI history handles codex, claude and harness providers and rejects harness-history", async () => {
  const home = mkdtempSync(join(tmpdir(), "kite-history-cli-"));
  roots.push(home);
  const thread = "12345678-1234-1234-1234-123456789abc";

  // Pending before log exists
  const pending = await runCli(home, ["history", "--provider", "codex", "--thread", thread]);
  expect(pending.code).toBe(0);
  expect(pending.stdout.toString()).toBe("kite-history-pending-v1\n");

  // Codex rollout
  const codexDir = join(home, ".codex/sessions/2026/12/29");
  mkdirSync(codexDir, { recursive: true });
  writeFileSync(
    join(codexDir, `rollout-2026-12-29-${thread}.jsonl`),
    `${JSON.stringify({
      type: "response_item",
      payload: {
        id: "m1",
        type: "message",
        role: "assistant",
        content: [{ type: "output_text", text: "Hello from Codex" }],
      },
    })}\n`,
  );
  const codexFirst = await runCli(home, [
    "history",
    "--provider",
    "codex",
    "--thread",
    thread,
    "--history-window",
    "latest",
    "--lazy-tool-details",
    "--known-controls",
    "",
  ]);
  expect(codexFirst.code, codexFirst.stderr.toString()).toBe(0);
  const nl1 = codexFirst.stdout.indexOf(10);
  const nl2 = codexFirst.stdout.indexOf(10, nl1 + 1);
  expect(codexFirst.stdout.subarray(0, nl1).toString()).toBe("kite-history-v1");
  const stamp = codexFirst.stdout.subarray(nl1 + 1, nl2).toString();
  expect(stamp.endsWith(":media-v3")).toBe(true);
  const codexBody = gunzipSync(codexFirst.stdout.subarray(nl2 + 1)).toString();
  expect(codexBody).toContain("Hello from Codex");

  // Unchanged stamp returns header only
  const codexCached = await runCli(home, [
    "history",
    "--provider",
    "codex",
    "--thread",
    thread,
    "--name",
    stamp,
  ]);
  expect(codexCached.code).toBe(0);
  expect(codexCached.stdout.toString()).toBe(`kite-history-v1\n${stamp}\n`);

  // Claude log
  const claudeDir = join(home, ".claude/projects/demo");
  mkdirSync(claudeDir, { recursive: true });
  writeFileSync(
    join(claudeDir, "claude-1.jsonl"),
    `${JSON.stringify({
      uuid: "c1",
      type: "assistant",
      message: { content: [{ type: "text", text: "Hello from Claude" }] },
    })}\n`,
  );
  const claude = await runCli(home, ["history", "--provider", "claude", "--thread", "claude-1"]);
  expect(claude.code, claude.stderr.toString()).toBe(0);
  const cnl2 = claude.stdout.indexOf(10, claude.stdout.indexOf(10) + 1);
  expect(gunzipSync(claude.stdout.subarray(cnl2 + 1)).toString()).toContain("Hello from Claude");

  // Managed harness log
  const agyDir = join(home, ".local/state/kite/harnesses", thread);
  mkdirSync(agyDir, { recursive: true });
  writeFileSync(
    join(agyDir, "history.jsonl"),
    `${JSON.stringify({
      type: "response_item",
      payload: {
        id: "a1",
        type: "message",
        role: "assistant",
        content: [{ type: "output_text", text: "Hello from Antigravity" }],
      },
    })}\n`,
  );
  const agy = await runCli(home, ["history", "--provider", "antigravity", "--thread", thread]);
  expect(agy.code, agy.stderr.toString()).toBe(0);
  const anl2 = agy.stdout.indexOf(10, agy.stdout.indexOf(10) + 1);
  expect(gunzipSync(agy.stdout.subarray(anl2 + 1)).toString()).toContain("Hello from Antigravity");

  // Legacy harness-history action is removed
  const removed = await runCli(home, ["harness-history", "--thread", thread]);
  expect(removed.code).not.toBe(0);
});

test("catalog-read --compressed --name and session-facts --compressed natively compress without shell wrappers", async () => {
  const home = mkdtempSync(join(tmpdir(), "kite-catalog-cli-"));
  roots.push(home);

  const first = await runCli(home, ["catalog-read", "--compressed", "--name", ""]);
  expect(first.code, first.stderr.toString()).toBe(0);
  const n1 = first.stdout.indexOf(10);
  const n2 = first.stdout.indexOf(10, n1 + 1);
  const n3 = first.stdout.indexOf(10, n2 + 1);
  expect(first.stdout.subarray(0, n1).toString()).toBe("kite-catalog-v1");
  const stamp = first.stdout.subarray(n1 + 1, n2).toString();
  expect(stamp).toMatch(/^[0-9a-f]{64}$/);
  const decoded = object(parse(gunzipSync(first.stdout.subarray(n3 + 1)).toString()));
  expect(decoded.sessions).toEqual([]);

  const unchanged = await runCli(home, ["catalog-read", "--compressed", "--name", stamp]);
  expect(unchanged.code).toBe(0);
  const u3 = unchanged.stdout.indexOf(
    10,
    unchanged.stdout.indexOf(10, unchanged.stdout.indexOf(10) + 1) + 1,
  );
  expect(unchanged.stdout.subarray(u3 + 1).length).toBe(0);

  const facts = await runCli(home, ["session-facts", "--terminal-path", "none", "--compressed"]);
  expect(facts.code, facts.stderr.toString()).toBe(0);
  expect(object(parse(gunzipSync(facts.stdout).toString())).facts).toEqual([]);
});

test("catalog-rename CLI sanitizes, truncates, locks automatic_title=false, preserves updated_ms and rejects empty", async () => {
  const home = mkdtempSync(join(tmpdir(), "kite-rename-cli-"));
  roots.push(home);
  const id = "9".repeat(32);
  const write = await runCli(
    home,
    ["catalog-write"],
    JSON.stringify({
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "initial",
          automatic_title: true,
          updated_ms: 424242,
        },
      ],
    }),
  );
  expect(write.code, write.stderr.toString()).toBe(0);

  const empty = await runCli(
    home,
    ["catalog-rename", "--id", id],
    JSON.stringify({ title: "  \n\t " }),
  );
  expect(empty.code).not.toBe(0);

  const longTitle = "Rename session over RPC with more than forty eight graphemes cleanly";
  const ok = await runCli(
    home,
    ["catalog-rename", "--id", id],
    JSON.stringify({ title: `  "${longTitle}"\n` }),
  );
  expect(ok.code, ok.stderr.toString()).toBe(0);
  const receipt = object(parse(ok.stdout.toString()));
  expect(receipt.revision).toBe(2);
  expect(object(receipt.record)).toMatchObject({
    id,
    title: longTitle.slice(0, 48).trim(),
    automatic_title: false,
    updated_ms: 424242,
  });

  const missing = await runCli(
    home,
    ["catalog-rename", "--id", "8".repeat(32)],
    JSON.stringify({ title: "Missing" }),
  );
  expect(missing.code).toBe(0);
  expect(parse(missing.stdout.toString())).toBeNull();
});

test("catalog-archive CLI atomically toggles archived, is idempotent, preserves updated_ms and validates flag", async () => {
  const home = mkdtempSync(join(tmpdir(), "kite-archive-cli-"));
  roots.push(home);
  const id = "7".repeat(32);
  const write = await runCli(
    home,
    ["catalog-write"],
    JSON.stringify({
      revision: 0,
      sessions: [
        {
          id,
          provider: "claude",
          title: "Atomic Archive",
          archived: false,
          updated_ms: 919191,
        },
      ],
    }),
  );
  expect(write.code, write.stderr.toString()).toBe(0);

  const badFlag = await runCli(home, ["catalog-archive", "--id", id, "--archived", "yes"]);
  expect(badFlag.code).not.toBe(0);

  const archived = await runCli(home, ["catalog-archive", "--id", id, "--archived", "true"]);
  expect(archived.code, archived.stderr.toString()).toBe(0);
  const archivedReceipt = object(parse(archived.stdout.toString()));
  expect(archivedReceipt.revision).toBe(2);
  expect(object(archivedReceipt.record)).toMatchObject({
    id,
    archived: true,
    updated_ms: 919191,
  });

  // Idempotent repeat does not bump revision.
  const repeat = await runCli(home, ["catalog-archive", "--id", id, "--archived", "true"]);
  expect(repeat.code, repeat.stderr.toString()).toBe(0);
  expect(object(parse(repeat.stdout.toString())).revision).toBe(2);

  // Unarchive flips back cleanly and bumps revision.
  const unarchived = await runCli(home, ["catalog-archive", "--id", id, "--archived", "false"]);
  expect(unarchived.code, unarchived.stderr.toString()).toBe(0);
  const unarchivedReceipt = object(parse(unarchived.stdout.toString()));
  expect(unarchivedReceipt.revision).toBe(3);
  expect(object(unarchivedReceipt.record)).toMatchObject({
    id,
    archived: false,
    updated_ms: 919191,
  });

  // Missing session returns null cleanly.
  const missing = await runCli(home, [
    "catalog-archive",
    "--id",
    "6".repeat(32),
    "--archived",
    "true",
  ]);
  expect(missing.code, missing.stderr.toString()).toBe(0);
  expect(parse(missing.stdout.toString())).toBeNull();
});
