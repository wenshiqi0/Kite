import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { catalogRead, catalogWrite } from "../src/catalog";
import {
  MAX_GIT_DIFF_STAT_BYTES,
  MAX_GIT_STATUS_BYTES,
  MAX_HANDOFF_BRIEF_BYTES,
  MAX_RECENT_SUMMARY_BYTES,
  scrubHandoffText,
  sessionHandoffBrief,
} from "../src/handoff";

const tempDirs: string[] = [];
const originalHome = process.env.HOME;

afterEach(() => {
  process.env.HOME = originalHome;
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function sandboxHome(): string {
  const dir = mkdtempSync(join(tmpdir(), "kite-handoff-test-"));
  tempDirs.push(dir);
  process.env.HOME = dir;
  return dir;
}

async function git(cwd: string, ...args: string[]): Promise<void> {
  const proc = Bun.spawn(["git", "-C", cwd, ...args], {
    stdin: "ignore",
    stdout: "ignore",
    stderr: "pipe",
  });
  const code = await proc.exited;
  if (code !== 0) {
    throw new Error(`git ${args.join(" ")} failed: ${await new Response(proc.stderr).text()}`);
  }
}

test("sessionHandoffBrief extracts bounded Git metadata and public turns without tool dumps or secrets", async () => {
  const root = sandboxHome();
  const repo = join(root, "demo-repo");
  mkdirSync(repo, { recursive: true });
  await git(repo, "init");
  writeFileSync(join(repo, "README.md"), "# Demo\ninitial line\n");
  await git(repo, "add", "README.md");
  await git(
    repo,
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "commit",
    "-m",
    "init",
  );
  // Modify tracked file + add normal untracked file + add sensitive dotfiles that MUST be excluded.
  writeFileSync(join(repo, "README.md"), "# Demo\nUNIQUE_RAW_PATCH_BODY_DO_NOT_LEAK\n");
  writeFileSync(join(repo, "notes.txt"), "todo\n");
  writeFileSync(join(repo, ".env"), "OPENAI_API_KEY=sk-proj-supersecretvalue1234567890\n");
  writeFileSync(
    join(repo, "deploy.pem"),
    "-----BEGIN PRIVATE KEY-----\nSECRET\n-----END PRIVATE KEY-----\n",
  );

  const sessionId = "a".repeat(32);
  const threadId = "12345678-1234-4234-8234-1234567890ab";
  const harnessDir = join(root, ".local/state/kite/harnesses", threadId);
  mkdirSync(harnessDir, { recursive: true });
  writeFileSync(
    join(harnessDir, "history.jsonl"),
    `${[
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [
            {
              type: "input_text",
              text: "Fix the auth middleware using Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload.sig and sk-proj-1234567890abcdefghijklmnop",
            },
          ],
        },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "function_call",
          call_id: "call-1",
          name: "exec_command",
          arguments: '{"command":"cat /etc/passwd"}',
        },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "function_call_output",
          call_id: "call-1",
          output: "TOOL_OUTPUT_DUMP_MUST_NOT_APPEAR_IN_SUMMARY",
        },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          phase: "analysis",
          content: [{ type: "output_text", text: "INTERNAL_REASONING_MUST_NOT_APPEAR" }],
        },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [
            { type: "output_text", text: "Updated README and isolated the auth middleware fix." },
          ],
        },
      }),
    ].join("\n")}\n`,
  );

  const written = await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "antigravity",
        title: "Auth middleware fix",
        cwd: repo,
        reference: {
          source: "kite:harness",
          agent: "antigravity",
          kind: "id",
          value: threadId,
        },
      },
    ],
  });
  expect("conflict" in written).toBe(false);

  const brief = await sessionHandoffBrief(sessionId, "none");
  expect(brief.session_id).toBe(sessionId);
  expect(brief.title).toBe("Auth middleware fix");
  expect(brief.provider).toBe("antigravity");
  expect(brief.cwd).toBe(repo);
  expect(brief.git_workspace).toMatchObject({ repo_name: "demo-repo", linked: false });
  expect(brief.git_status_summary).toContain("README.md");
  expect(brief.git_status_summary).toContain("notes.txt");
  expect(brief.git_status_summary).not.toContain(".env");
  expect(brief.git_status_summary).not.toContain("deploy.pem");
  expect(brief.git_diff_stat).toContain("README.md");
  expect(brief.git_diff_stat).not.toContain("UNIQUE_RAW_PATCH_BODY_DO_NOT_LEAK");
  expect(brief.recent_summary).toContain("Fix the auth middleware");
  expect(brief.recent_summary).toContain("Updated README and isolated the auth middleware fix.");
  expect(brief.recent_summary).toContain("Bearer [REDACTED]");
  expect(brief.recent_summary).toContain("[REDACTED]");
  expect(brief.recent_summary).not.toContain("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9");
  expect(brief.recent_summary).not.toContain("sk-proj-1234567890abcdefghijklmnop");
  expect(brief.recent_summary).not.toContain("TOOL_OUTPUT_DUMP_MUST_NOT_APPEAR_IN_SUMMARY");
  expect(brief.recent_summary).not.toContain("INTERNAL_REASONING_MUST_NOT_APPEAR");
  expect(brief.suggested_prompt).toContain("Auth middleware fix");
  expect(brief.suggested_prompt).toContain("demo-repo");
  expect(Buffer.byteLength(brief.git_status_summary ?? "", "utf8")).toBeLessThanOrEqual(
    MAX_GIT_STATUS_BYTES,
  );
  expect(Buffer.byteLength(brief.git_diff_stat ?? "", "utf8")).toBeLessThanOrEqual(
    MAX_GIT_DIFF_STAT_BYTES,
  );
  expect(Buffer.byteLength(brief.recent_summary, "utf8")).toBeLessThanOrEqual(
    MAX_RECENT_SUMMARY_BYTES,
  );
  expect(Buffer.byteLength(JSON.stringify(brief), "utf8")).toBeLessThanOrEqual(
    MAX_HANDOFF_BRIEF_BYTES,
  );
});

test("sessionHandoffBrief works cleanly for non-Git directories and enforces hard size limits on huge histories", async () => {
  const root = sandboxHome();
  const workdir = join(root, "plain-dir");
  mkdirSync(workdir, { recursive: true });
  const sessionId = "b".repeat(32);
  const threadId = "22345678-1234-4234-8234-1234567890ab";
  const harnessDir = join(root, ".local/state/kite/harnesses", threadId);
  mkdirSync(harnessDir, { recursive: true });
  const hugeLines: string[] = [];
  for (let i = 0; i < 40; i++) {
    hugeLines.push(
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: i % 2 === 0 ? "user" : "assistant",
          content: [{ type: "text", text: `Turn ${i}: ${"x".repeat(4000)}` }],
        },
      }),
    );
  }
  writeFileSync(join(harnessDir, "history.jsonl"), `${hugeLines.join("\n")}\n`);

  await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "ply",
        title: "Non-git session",
        cwd: workdir,
        reference: { source: "kite:harness", agent: "ply", kind: "id", value: threadId },
      },
    ],
  });

  const brief = await sessionHandoffBrief(sessionId, "none");
  expect(brief.git_workspace).toBeUndefined();
  expect(brief.git_status_summary).toBeUndefined();
  expect(brief.git_diff_stat).toBeUndefined();
  expect(brief.recent_summary).toContain("Turn 39:");
  expect(Buffer.byteLength(brief.recent_summary, "utf8")).toBeLessThanOrEqual(
    MAX_RECENT_SUMMARY_BYTES,
  );
  expect(Buffer.byteLength(JSON.stringify(brief), "utf8")).toBeLessThanOrEqual(
    MAX_HANDOFF_BRIEF_BYTES,
  );

  await expect(sessionHandoffBrief("not-a-valid-id")).rejects.toThrow("invalid session ID");
  await expect(sessionHandoffBrief("c".repeat(32))).rejects.toThrow("session not found");
});

test("catalogWrite persists validated handoff provenance on creation and preserves it across legacy CAS writes", async () => {
  sandboxHome();
  const sessionId = "d".repeat(32);
  const handoff = {
    from_host_id: "host-h255",
    from_machine: "wen-h255",
    from_session_id: "e".repeat(32),
    from_provider: "antigravity",
    from_title: "Original session",
    handed_off_at_ms: 1733900000123,
  };

  const first = await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "codex",
        title: "Handed off draft",
        cwd: "/tmp",
        reference: null,
        handoff,
      },
    ],
  });
  expect("conflict" in first).toBe(false);
  if ("conflict" in first) throw new Error("unexpected conflict");
  expect(first.sessions[0]?.handoff).toEqual(handoff);

  // Legacy client write that omits `handoff` MUST preserve existing provenance.
  const second = await catalogWrite({
    revision: first.revision,
    sessions: [
      {
        id: sessionId,
        provider: "codex",
        title: "Handed off draft (renamed)",
        cwd: "/tmp",
        reference: null,
      },
    ],
  });
  expect("conflict" in second).toBe(false);
  const stored = await catalogRead();
  expect(stored.sessions[0]?.title).toBe("Handed off draft (renamed)");
  expect(stored.sessions[0]?.handoff).toEqual(handoff);

  // Invalid handoff metadata is rejected.
  await expect(
    catalogWrite({
      revision: stored.revision,
      sessions: [
        {
          id: "f".repeat(32),
          provider: "codex",
          title: "Bad handoff",
          cwd: "/tmp",
          reference: null,
          handoff: {
            from_session_id: "e".repeat(32),
            from_provider: "codex",
            handed_off_at_ms: -1,
          },
        },
      ],
    }),
  ).rejects.toThrow("invalid handoff timestamp");
});

test("scrubHandoffText redacts private keys, tokens, and inline secrets", () => {
  const input =
    "SECRET_KEY=supersecretvalue987654321\n-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\nghp_1234567890abcdefghij";
  const cleaned = scrubHandoffText(input);
  expect(cleaned).toContain("SECRET_KEY=[REDACTED]");
  expect(cleaned).toContain("[REDACTED_PRIVATE_KEY]");
  expect(cleaned).toContain("[REDACTED]");
  expect(cleaned).not.toContain("supersecretvalue987654321");
  expect(cleaned).not.toContain("ghp_1234567890abcdefghij");
});

test("sessionHandoffBrief extracts public text from Claude JSONL while stripping tool_use, tool_result, and thinking blocks", async () => {
  const root = sandboxHome();
  const claudeDir = join(root, ".claude/projects/demo");
  mkdirSync(claudeDir, { recursive: true });
  const claudeUuid = "33345678-1234-4234-8234-1234567890ab";
  writeFileSync(
    join(claudeDir, `${claudeUuid}.jsonl`),
    `${[
      JSON.stringify({
        type: "user",
        message: {
          role: "user",
          content: [{ type: "text", text: "Audit the push notification pipeline" }],
        },
      }),
      JSON.stringify({
        type: "assistant",
        message: {
          role: "assistant",
          content: [
            { type: "thinking", thinking: "PRIVATE_THINKING_BLOCK" },
            { type: "tool_use", id: "t1", name: "Bash", input: { command: "env" } },
            { type: "text", text: "Completed the UnifiedPush audit; cold wake-up passes." },
          ],
        },
      }),
      JSON.stringify({
        type: "user",
        message: {
          role: "user",
          content: [{ type: "tool_result", tool_use_id: "t1", content: "SECRET_TOOL_RESULT" }],
        },
      }),
    ].join("\n")}\n`,
  );

  const sessionId = "1".repeat(32);
  await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "claude",
        title: "Claude audit",
        cwd: root,
        reference: { source: "kite:claude", agent: "claude", kind: "id", value: claudeUuid },
      },
    ],
  });

  const brief = await sessionHandoffBrief(sessionId, "none");
  expect(brief.recent_summary).toContain("Audit the push notification pipeline");
  expect(brief.recent_summary).toContain("Completed the UnifiedPush audit");
  expect(brief.recent_summary).not.toContain("PRIVATE_THINKING_BLOCK");
  expect(brief.recent_summary).not.toContain("SECRET_TOOL_RESULT");
});

test("sessionHandoffBrief preserves initial user request across >1 MiB tool dumps, 512 KiB+1 boundaries, 8 KiB budget trims, UTF-8 chunk boundaries, and strips injected context", async () => {
  const root = sandboxHome();
  const repo = join(root, "billing-api");
  mkdirSync(repo, { recursive: true });
  const sessionId = "2".repeat(32);
  const threadId = "44345678-1234-4234-8234-1234567890ab";
  const harnessDir = join(root, ".local/state/kite/harnesses", threadId);
  mkdirSync(harnessDir, { recursive: true });

  const lines: string[] = [
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "user",
        content: [
          {
            type: "input_text",
            text: 'ORIGINAL_ANCHOR_GOAL: Verify billing delivery by feature without unrelated fixes.\n\n<kite-working-anchor rev="r1" authority="read-only-data">\nINTERNAL_ANCHOR_MUST_BE_STRIPPED\n</kite-working-anchor>',
          },
        ],
      },
    }),
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "assistant",
        content: [
          { type: "output_text", text: "Understood, checking billing feature status first." },
        ],
      },
    }),
  ];
  // Push >1.2 MiB of tool dumps to exceed the 512 KiB tail window.
  for (let i = 0; i < 12; i++) {
    lines.push(
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "function_call_output",
          call_id: `dump-${i}`,
          output: `DUMP_${i}_${"D".repeat(100_000)}`,
        },
      }),
    );
  }
  lines.push(
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "user",
        content: [{ type: "input_text", text: "Latest turn: confirm shared staging gap only." }],
      },
    }),
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "assistant",
        content: [
          { type: "output_text", text: "Shared staging gap isolated to billing search sort." },
        ],
      },
    }),
  );
  writeFileSync(join(harnessDir, "history.jsonl"), `${lines.join("\n")}\n`);

  // Write a matching local todo-context.json cache in sandbox HOME.
  const cacheDir = join(root, ".cache/kite");
  mkdirSync(cacheDir, { recursive: true });
  writeFileSync(
    join(cacheDir, "todo-context.json"),
    JSON.stringify({
      version: 1,
      revision: "rev-handoff-1",
      as_of: Math.floor(Date.now() / 1000),
      utc_offset_minutes: 480,
      execution_enabled: false,
      features: [
        {
          feature_id: "release::结算（Billing）",
          name: "结算（Billing）",
          list: "release",
          scope_class: "release_cycle",
          repos: ["billing-api"],
          delivery_status: "verifying",
          remaining_gaps: [
            {
              id: 1,
              project: "billing-api",
              title: "共享预发复验",
              next: "只核对未合入缺口",
              status: "verifying",
              source: "session:peer-east:33333333",
            },
          ],
          updated: Math.floor(Date.now() / 1000),
        },
      ],
    }),
  );

  await catalogWrite({
    revision: 0,
    sessions: [
      {
        id: sessionId,
        provider: "antigravity",
        title: "结算功能交接",
        cwd: repo,
        reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
      },
    ],
  });

  const brief = await sessionHandoffBrief(sessionId, "none");
  expect(brief.recent_summary).toContain("ORIGINAL_ANCHOR_GOAL");
  expect(brief.recent_summary).toContain("Shared staging gap isolated to billing search sort.");
  expect(brief.recent_summary).not.toContain("DUMP_0_");
  expect(brief.recent_summary).not.toContain("INTERNAL_ANCHOR_MUST_BE_STRIPPED");
  expect(brief.suggested_prompt).toContain(
    '<kite-todo-context version="1" mode="focused" authority="read-only-data"',
  );
  expect(brief.suggested_prompt).toContain("共享预发复验");
  expect(Buffer.byteLength(brief.recent_summary, "utf8")).toBeLessThanOrEqual(
    MAX_RECENT_SUMMARY_BYTES,
  );
  expect(Buffer.byteLength(JSON.stringify(brief), "utf8")).toBeLessThanOrEqual(
    MAX_HANDOFF_BRIEF_BYTES,
  );

  // Edge 1: file size exactly 512 KiB + 1 byte where line 1 is the initial user prompt straddling byte 1,
  // plus multi-byte UTF-8 Chinese text crossing the 256 KiB read chunk boundary.
  const edgeId = "3".repeat(32);
  const edgeThread = "66345678-1234-4234-8234-1234567890ab";
  const edgeDir = join(root, ".local/state/kite/harnesses", edgeThread);
  mkdirSync(edgeDir, { recursive: true });
  const line1 = JSON.stringify({
    type: "response_item",
    payload: {
      type: "message",
      role: "user",
      content: [{ type: "input_text", text: "BOUNDARY_FIRST_GOAL: 保持中文首问完整不丢失" }],
    },
  });
  const tailLine = JSON.stringify({
    type: "response_item",
    payload: {
      type: "message",
      role: "assistant",
      content: [{ type: "output_text", text: "中文回复边界完整验证通过。" }],
    },
  });
  // Construct padding so total file size is strictly 512 KiB + 1 byte (tailStart = 1).
  const fixedBytes = Buffer.byteLength(`${line1}\n\n${tailLine}\n`, "utf8");
  const padPayloadPrefix = JSON.stringify({
    type: "response_item",
    payload: { type: "function_call_output", call_id: "pad", output: "" },
  });
  const padOverhead = Buffer.byteLength(padPayloadPrefix, "utf8");
  const targetSize = 512 * 1024 + 1;
  const fillCount = Math.max(0, targetSize - fixedBytes - padOverhead);
  const padLine = JSON.stringify({
    type: "response_item",
    payload: { type: "function_call_output", call_id: "pad", output: "P".repeat(fillCount) },
  });
  const boundaryFile = `${line1}\n${padLine}\n${tailLine}\n`;
  expect(Buffer.byteLength(boundaryFile, "utf8")).toBe(targetSize);
  writeFileSync(join(edgeDir, "history.jsonl"), boundaryFile);

  // Edge 2: 8 public turns of ~1500 bytes each (> 8 KiB) must still retain Initial user request after budget trim,
  // AND multi-byte UTF-8 across 256 KiB chunk boundary must decode without replacement character U+FFFD.
  const trimId = "4".repeat(32);
  const trimThread = "77345678-1234-4234-8234-1234567890ab";
  const trimDir = join(root, ".local/state/kite/harnesses", trimThread);
  mkdirSync(trimDir, { recursive: true });
  const trimLines: string[] = [
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "user",
        content: [{ type: "input_text", text: `TRIM_ANCHOR_GOAL: ${"甲".repeat(450)}` }],
      },
    }),
  ];
  // Add a prefix line placing Chinese UTF-8 right across the 256 KiB boundary before 7 more public turns.
  const chunkPad = JSON.stringify({
    type: "response_item",
    payload: {
      type: "function_call_output",
      call_id: "utf8-pad",
      output: "A".repeat(256 * 1024 - 1600),
    },
  });
  trimLines.push(
    chunkPad,
    JSON.stringify({
      type: "response_item",
      payload: {
        type: "message",
        role: "assistant",
        content: [{ type: "output_text", text: `跨块中文校验：${"汉".repeat(300)}` }],
      },
    }),
  );
  for (let i = 1; i <= 7; i++) {
    trimLines.push(
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: i % 2 === 1 ? "assistant" : "user",
          content: [{ type: "text", text: `PublicTurn-${i}: ${"B".repeat(1400)}` }],
        },
      }),
    );
  }
  writeFileSync(join(trimDir, "history.jsonl"), `${trimLines.join("\n")}\n`);

  const cur = await catalogRead();
  await catalogWrite({
    revision: cur.revision,
    sessions: [
      ...cur.sessions,
      {
        id: edgeId,
        provider: "antigravity",
        title: "512KiB+1 boundary",
        cwd: root,
        reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: edgeThread },
      },
      {
        id: trimId,
        provider: "antigravity",
        title: "8KiB trim anchor",
        cwd: root,
        reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: trimThread },
      },
    ],
  });

  const edgeBrief = await sessionHandoffBrief(edgeId, "none");
  expect(edgeBrief.recent_summary).toContain("BOUNDARY_FIRST_GOAL: 保持中文首问完整不丢失");
  expect(edgeBrief.recent_summary).toContain("中文回复边界完整验证通过。");
  expect(edgeBrief.recent_summary).not.toContain("\uFFFD");

  const trimBrief = await sessionHandoffBrief(trimId, "none");
  expect(trimBrief.recent_summary).toContain("Initial user request: TRIM_ANCHOR_GOAL:");
  expect(trimBrief.recent_summary).toContain("PublicTurn-7:");
  expect(trimBrief.recent_summary).not.toContain("\uFFFD");
  expect(Buffer.byteLength(trimBrief.recent_summary, "utf8")).toBeLessThanOrEqual(
    MAX_RECENT_SUMMARY_BYTES,
  );
});
