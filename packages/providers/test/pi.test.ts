import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  array,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  string,
} from "@kite/protocol";
import { TurnCancelled } from "@kite/runtime/rpc";
import { RECOVERY_CONTEXT_OPEN } from "../src/harness-recovery";
import {
  Pi,
  parsePiCommands,
  piModelCatalog,
  piThinkingLevels,
  promptForPi,
  readStrictJsonl,
  splitPiModelId,
} from "../src/native/pi";
import { Owner } from "../src/owner";

const fixture = resolve("packages/host/test/fixtures/pi.ts");

function piCommand(homeDir: string, extraEnv: Record<string, string> = {}): string[] {
  return [
    "env",
    `HOME=${homeDir}`,
    ...Object.entries(extraEnv).map(([k, v]) => `${k}=${v}`),
    process.execPath,
    fixture,
    "--mode",
    "rpc",
  ];
}

test("readStrictJsonl splits only on LF, strips optional CR, preserves U+2028/U+2029 and split UTF-8", async () => {
  const rec1 = JSON.stringify({ text: "a\u2028b\u2029c" });
  const rec2 = JSON.stringify({ emoji: "🚀π中文" });
  const raw = Buffer.from(`${rec1}\r\n${rec2}\n`, "utf8");
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      // Feed tiny chunks so multi-byte UTF-8 and CRLF cross chunk boundaries.
      for (let i = 0; i < raw.length; i += 3) {
        controller.enqueue(raw.subarray(i, Math.min(i + 3, raw.length)));
      }
      controller.close();
    },
  });
  const collected: string[] = [];
  for await (const line of readStrictJsonl(stream)) collected.push(line);
  expect(collected).toEqual([rec1, rec2]);
  expect(object(parse(string(collected[0]))).text).toBe("a\u2028b\u2029c");
  expect(object(parse(string(collected[1]))).emoji).toBe("🚀π中文");
});

test("piThinkingLevels, splitPiModelId, and piModelCatalog map multi-provider models and cap to 512", () => {
  expect(splitPiModelId("openrouter/anthropic/claude-sonnet-4")).toEqual({
    provider: "openrouter",
    modelId: "anthropic/claude-sonnet-4",
  });
  expect(() => splitPiModelId("no-slash")).toThrow("invalid Pi model ID");

  expect(piThinkingLevels({ reasoning: false })).toEqual([]);
  expect(piThinkingLevels({ reasoning: true })).toEqual([
    "off",
    "minimal",
    "low",
    "medium",
    "high",
  ]);
  expect(
    piThinkingLevels({
      reasoning: true,
      thinkingLevelMap: { off: null, xhigh: "xhigh", max: "max" },
    }),
  ).toEqual(["minimal", "low", "medium", "high", "xhigh", "max"]);

  const many: ObjectValue[] = Array.from({ length: 600 }, (_, i) => ({
    id: `model-${i}`,
    name: `Model ${i}`,
    provider: i === 599 ? "openai" : "catalog",
    reasoning: i % 2 === 0,
    input: ["text"],
  }));
  const catalog = piModelCatalog(many, "openai/model-599", "high", "openai", "model-599");
  expect(catalog).toHaveLength(512);
  expect(catalog.find((m) => m.model === "openai/model-599")).toMatchObject({
    displayName: "Model 599 (openai)",
    isDefault: true,
  });
});

test("parsePiCommands and promptForPi handle skills, templates, images, question replies, and recovery context", () => {
  const parsed = parsePiCommands([
    {
      name: "skill:pdf-tools",
      description: "Read PDFs",
      source: "skill",
      sourceInfo: { path: "/home/user/.agents/skills/pdf-tools/SKILL.md" },
    },
    {
      name: "fix-tests",
      description: "Fix tests",
      source: "prompt",
      sourceInfo: { path: "/project/.pi/prompts/fix-tests.md" },
    },
    {
      name: "mcp",
      description: "Manage MCP",
      source: "extension",
      sourceInfo: { path: "builtin:mcp" },
    },
  ]);
  expect(parsed.skills).toEqual([
    {
      name: "skill:pdf-tools",
      description: "Read PDFs",
      path: "/home/user/.agents/skills/pdf-tools/SKILL.md",
      enabled: true,
      interface: { displayName: "pdf-tools" },
    },
    {
      name: "fix-tests",
      description: "Fix tests",
      path: "/project/.pi/prompts/fix-tests.md",
      enabled: true,
    },
    {
      name: "mcp",
      description: "Manage MCP",
      path: "/mcp",
      enabled: true,
    },
  ]);

  expect(
    promptForPi(
      [
        { type: "text", text: `${RECOVERY_CONTEXT_OPEN}\nrecovered\n</kite-recovery-context>` },
        { type: "text", text: "$skill:pdf-tools\n\nextract report.pdf" },
        {
          type: "skill",
          name: "skill:pdf-tools",
          path: "/home/user/.agents/skills/pdf-tools/SKILL.md",
        },
        { type: "image", mimeType: "image/png", data: "aGVsbG8=" },
      ],
      parsed.sources,
    ),
  ).toEqual({
    message: `${RECOVERY_CONTEXT_OPEN}\nrecovered\n</kite-recovery-context>\n\n/skill:pdf-tools\n\nextract report.pdf`,
    images: [{ type: "image", mimeType: "image/png", data: "aGVsbG8=" }],
  });

  expect(
    promptForPi(
      [
        { type: "text", text: "$pdf-tools\n\ncheck file" },
        { type: "skill", name: "pdf-tools", path: "/skills/pdf-tools/SKILL.md" },
      ],
      parsed.sources,
    ),
  ).toEqual({ message: "/skill:pdf-tools\n\ncheck file" });

  expect(
    promptForPi([
      {
        type: "text",
        text: '<send_user_message_question_reply>[{"answer":"ship it"}]</send_user_message_question_reply>',
      },
    ]),
  ).toEqual({ message: "ship it" });
});

test("Pi inspect probe uses --no-session, skips persistence, and fails when model catalog is empty", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-pi-probe-"));
  let persisted = false;
  const probe = new Pi({
    command: piCommand(root),
    cwd: root,
    model: "",
    route: "",
    inspect: true,
    event: () => {},
    permission: () => {},
    persist: () => {
      persisted = true;
    },
  });
  try {
    await probe.initialize();
    expect(persisted).toBe(false);
    expect(probe.models.map((m) => m.model)).toEqual([
      "google-ai-ultra/gemini-4-neon",
      "openai/gpt-6.3-astra",
      "anthropic/claude-haiku-text",
    ]);
    expect(probe.models[0]?.supportedReasoningEfforts.map((e) => e.reasoningEffort)).toEqual([
      "minimal",
      "low",
      "medium",
      "high",
      "xhigh",
      "max",
    ]);
    expect(probe.models[2]?.supportedReasoningEfforts).toEqual([]);
    const launches = readFileSync(join(root, "pi-fixture-launches.jsonl"), "utf8")
      .trim()
      .split("\n")
      .map((l) => object(parse(l)));
    expect(launches[0]?.noSession).toBe(true);
    expect(launches[0]?.appendPrompt).toBeNull();
    expect(launches[0]?.extension).toBeNull();
  } finally {
    probe.close();
    await probe.child?.exited;
  }

  const emptyProbe = new Pi({
    command: piCommand(root, { KITE_FIXTURE_PI_EMPTY_MODELS: "1" }),
    cwd: root,
    model: "",
    route: "",
    inspect: true,
    event: () => {},
    permission: () => {},
    persist: () => {},
  });
  try {
    await expect(emptyProbe.initialize()).rejects.toThrow("Pi model catalog unavailable");
  } finally {
    emptyProbe.close();
    await emptyProbe.child?.exited;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Pi adapter streams text/tools/images/skills, handles retries, errors, dialogs, toggle, and cold resume", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-pi-adapter-"));
  const stateDir = join(root, "state");
  const events: ObjectValue[] = [];
  const permissions: ObjectValue[] = [];
  let saved: Json | undefined;

  const adapter = new Pi({
    command: piCommand(root),
    cwd: root,
    model: "gpt-6.3-astra",
    route: "openai",
    stateDir,
    event: (ev) => events.push(ev),
    permission: (req) => permissions.push(req),
    persist: (val) => {
      saved = val;
    },
  });

  try {
    await adapter.initialize();
    // Configured KITE_PI_PROVIDER + KITE_PI_MODEL applied on new session.
    expect(adapter.currentModel).toBe("openai/gpt-6.3-astra");
    expect(adapter.settings).toMatchObject([{ id: "tool_permission", currentValue: "turbo" }]);

    const launches = readFileSync(join(root, "pi-fixture-launches.jsonl"), "utf8")
      .trim()
      .split("\n")
      .map((l) => object(parse(l)));
    expect(launches).toHaveLength(1);
    expect(launches[0]?.noSession).toBe(false);
    expect(optionalString(launches[0]?.appendPrompt)).toContain("Kite-managed session");
    expect(optionalString(launches[0]?.extension)).toContain("registerMcpServer");
    expect(optionalString(launches[0]?.extension)).toContain('pi.on("tool_call"');
    expect(launches[0]?.sessionDir).toBe(join(stateDir, "pi-sessions"));

    // Skills list via get_commands
    const skillList = await adapter.skills([root]);
    const rows = array(object(array(skillList.data)[0]).skills).map(object);
    expect(rows.map((r) => r.name)).toEqual(["skill:kite", "fix-tests", "mcp"]);
    expect(rows[0]?.interface).toEqual({ displayName: "kite" });

    // Image + skill prompt + thinking level switch + private thought suppression
    events.length = 0;
    await adapter.run(
      [
        { type: "text", text: "$skill:kite\n\ncheck image" },
        { type: "skill", name: "skill:kite", path: "/skills/kite/SKILL.md" },
        { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
      ],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    const assistantText = events
      .filter((e) => e.type === "assistant/message")
      .map((e) => optionalString(object(e.data).delta))
      .join("");
    expect(assistantText).toContain(
      "google-ai-ultra/gemini-4-neon xhigh images=1 msg=/skill:kite\n\ncheck image",
    );
    expect(assistantText).not.toContain("PRIVATE_PI_THOUGHT");
    expect(object(saved)).toMatchObject({
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    });

    // Strict LF framing with Unicode U+2028 / U+2029 inside JSON payload
    events.length = 0;
    await adapter.run(
      [{ type: "text", text: "unicode_sep" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    expect(
      events
        .filter((e) => e.type === "assistant/message")
        .map((e) => optionalString(object(e.data).delta))
        .join(""),
    ).toBe("line1\u2028line2\u2029end");

    // Auto-retry recovery clears intermediate error
    events.length = 0;
    await adapter.run(
      [{ type: "text", text: "retry_then_ok" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    expect(
      events
        .filter((e) => e.type === "assistant/message")
        .map((e) => optionalString(object(e.data).delta))
        .join(""),
    ).toBe("Recovered after retry");

    // Handled extension command resolves without waiting for agent_settled
    await adapter.run(
      [{ type: "text", text: "handled_cmd" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );

    // Fatal turn error rejects run()
    await expect(
      adapter.run([{ type: "text", text: "fail" }], "google-ai-ultra/gemini-4-neon", "xhigh"),
    ).rejects.toThrow("Provider fatal error");

    // Turbo mode runs mutating tool without requesting approval
    events.length = 0;
    permissions.length = 0;
    await adapter.run(
      [{ type: "text", text: "approve" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    expect(permissions).toHaveLength(0);
    expect(events.some((e) => e.type === "tool/call")).toBe(true);
    expect(events.some((e) => e.type === "tool/result")).toBe(true);

    // Toggle tool_permission to "default" dynamically WITHOUT restarting subprocess
    const pidBefore = adapter.child?.pid;
    await adapter.configure({ tool_permission: "default" });
    expect(adapter.child?.pid).toBe(pidBefore);
    expect(object(saved).toolPermission).toBe("default");

    // In default mode, approve emits confirm dialog -> decline -> error tool result + continuation
    events.length = 0;
    permissions.length = 0;
    const approveTurn = adapter.run(
      [{ type: "text", text: "approve" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    for (let i = 0; i < 100 && permissions.length === 0; i++) await Bun.sleep(10);
    expect(permissions).toHaveLength(1);
    const req = permissions[0];
    expect(req).toBeDefined();
    expect(object(object(req?.params).toolCall)).toMatchObject({
      toolCallId: "pi-tool-1",
      title: "bash",
      rawInput: { command: "printf kite-pi-fixture" },
    });
    await adapter.approve(object(req), false);
    await approveTurn;
    const toolResult = events.find((e) => e.type === "tool/result");
    expect(object(object(toolResult?.data).message)).toMatchObject({
      toolCallId: "pi-tool-1",
      isError: true,
      exitCode: 1,
    });

    // Select & input extension_ui_request dialogs
    permissions.length = 0;
    events.length = 0;
    const selectTurn = adapter.run(
      [{ type: "text", text: "select_dialog" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    for (let i = 0; i < 100 && permissions.length === 0; i++) await Bun.sleep(10);
    await adapter.approve(object(permissions[0]), true);
    await selectTurn;
    expect(
      events
        .filter((e) => e.type === "assistant/message")
        .map((e) => optionalString(object(e.data).delta))
        .join(""),
    ).toBe("select:Allow once");

    permissions.length = 0;
    events.length = 0;
    const inputTurn = adapter.run(
      [{ type: "text", text: "input_dialog" }],
      "google-ai-ultra/gemini-4-neon",
      "xhigh",
    );
    for (let i = 0; i < 100 && permissions.length === 0; i++) await Bun.sleep(10);
    await adapter.approve(object(permissions[0]), false);
    await inputTurn;
    expect(
      events
        .filter((e) => e.type === "assistant/message")
        .map((e) => optionalString(object(e.data).delta))
        .join(""),
    ).toBe("input:cancelled");
  } finally {
    adapter.close();
    await adapter.child?.exited;
  }

  // Cold-start resume preserves sessionFile, sessionId, model, thinkingLevel, and toolPermission
  events.length = 0;
  const resumed = new Pi({
    command: piCommand(root),
    cwd: root,
    model: "",
    route: "",
    stateDir,
    saved: object(saved),
    event: (ev) => events.push(ev),
    permission: () => {},
    persist: (val) => {
      saved = val;
    },
  });
  try {
    await resumed.initialize();
    expect(resumed.currentModel).toBe("google-ai-ultra/gemini-4-neon");
    expect(resumed.currentEffort).toBe("xhigh");
    expect(resumed.settings[0]?.currentValue).toBe("default");
    await resumed.run(
      [{ type: "text", text: "after-resume" }],
      resumed.currentModel,
      resumed.currentEffort,
    );
    expect(
      events
        .filter((e) => e.type === "assistant/message")
        .map((e) => optionalString(object(e.data).delta))
        .join(""),
    ).toContain("Restored true google-ai-ultra/gemini-4-neon xhigh images=0 msg=after-resume");
  } finally {
    resumed.close();
    await resumed.child?.exited;
  }

  // Fail closed when saved session file is deleted after history exists
  const savedFile = string(object(saved).sessionFile);
  expect(existsSync(savedFile)).toBe(true);
  rmSync(savedFile);
  const missing = new Pi({
    command: piCommand(root),
    cwd: root,
    model: "",
    route: "",
    stateDir,
    saved: object(saved),
    event: () => {},
    permission: () => {},
    persist: () => {},
  });
  try {
    await expect(missing.initialize()).rejects.toThrow("saved Pi session is missing");
  } finally {
    missing.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Pi steers a running Owner, splits messages cleanly, and aborts via turn/interrupt", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-pi-owner-steer-"));
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: "b".repeat(32),
      thread: threadId,
      provider: "pi",
      cwd: root,
      model: "",
      route: "",
      command: piCommand(root),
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
      model: "google-ai-ultra/gemini-4-neon",
      effort: "medium",
      input: [{ type: "text", text }],
    });

  try {
    await owner.initialize();
    const first = await start("hold");
    await waitFor(() => read("history.jsonl").includes("Still working"));

    // Mid-turn steer with skill block delivers directly via Pi RPC `steer`, without queueing
    expect(
      await owner.request("turn/start", {
        threadId,
        model: "google-ai-ultra/gemini-4-neon",
        effort: "medium",
        input: [
          { type: "text", text: "$skill:kite\n\nadjust" },
          { type: "skill", name: "skill:kite", path: "/skills/kite/SKILL.md" },
        ],
      }),
    ).toEqual(first);
    expect(existsSync(join(root, "queued.json"))).toBe(false);
    await waitFor(() => read("history.jsonl").includes("Steered /skill:kite"));
    expect(status()).toBe("working");

    // Second steer finishes the turn
    expect(
      await owner.request("turn/steer", {
        threadId,
        expectedTurnId: object(object(first).turn).id,
        input: [{ type: "text", text: "finish" }],
      }),
    ).toEqual(first);
    await waitFor(() => status() === "done");

    const history = read("history.jsonl");
    expect(history).not.toContain("PRIVATE_PI_THOUGHT");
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

    // Abort active turn cleanly via turn/interrupt -> clear_queue + abort
    const next = await start("cancel");
    await waitFor(() =>
      readFileSync(join(root, "pi-fixture-trace.jsonl"), "utf8").includes('"message":"cancel"'),
    );
    await owner.request("turn/interrupt", { threadId, turnId: object(object(next).turn).id });
    await waitFor(() => status() === "cancelled");
    const trace = readFileSync(join(root, "pi-fixture-trace.jsonl"), "utf8");
    expect(trace).toContain('"type":"clear_queue"');
    expect(trace).toContain('"type":"abort"');

    // Follow-up turn succeeds after cancellation
    await start("continue");
    await waitFor(() => status() === "done");
    expect(read("history.jsonl")).toContain("msg=continue");
  } finally {
    owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Pi cancel() before run() throws TurnCancelled cleanly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-pi-cancel-pre-"));
  const adapter = new Pi({
    command: piCommand(root),
    cwd: root,
    model: "",
    route: "",
    stateDir: join(root, "state"),
    event: () => {},
    permission: () => {},
    persist: () => {},
  });
  try {
    await adapter.initialize();
    adapter.prepare();
    adapter.cancel();
    await expect(
      adapter.run([{ type: "text", text: "hi" }], adapter.currentModel, adapter.currentEffort),
    ).rejects.toBeInstanceOf(TurnCancelled);
  } finally {
    adapter.close();
    await adapter.child?.exited;
    rmSync(root, { recursive: true, force: true });
  }
});
