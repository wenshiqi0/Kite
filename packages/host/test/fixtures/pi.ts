import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { array, type ObjectValue, object, optionalString, parse, string } from "@kite/protocol";
import { home } from "@kite/runtime";

function flagValue(args: string[], flag: string): string | undefined {
  const index = args.indexOf(flag);
  if (index >= 0 && index + 1 < args.length) return args[index + 1];
  const prefix = `${flag}=`;
  const found = args.find((arg) => arg.startsWith(prefix));
  return found ? found.slice(prefix.length) : undefined;
}

const argv = process.argv.slice(2);
const noSession = argv.includes("--no-session");
const sessionDirArg = flagValue(argv, "--session-dir");
const sessionArg = flagValue(argv, "--session");
const appendPromptArg = flagValue(argv, "--append-system-prompt");
const extensionArg = flagValue(argv, "--extension");
const policyFile = process.env.KITE_PI_POLICY_FILE || "";

const launchLog = join(home(), "pi-fixture-launches.jsonl");
const traceLog = join(home(), "pi-fixture-trace.jsonl");

appendFileSync(
  launchLog,
  `${JSON.stringify({
    pid: process.pid,
    argv,
    noSession,
    sessionDir: sessionDirArg ?? null,
    session: sessionArg ?? null,
    appendPrompt:
      appendPromptArg && existsSync(appendPromptArg) ? readFileSync(appendPromptArg, "utf8") : null,
    extension: extensionArg && existsSync(extensionArg) ? readFileSync(extensionArg, "utf8") : null,
    policyFile: policyFile || null,
  })}\n`,
);

function readPolicy(): "turbo" | "default" {
  if (!policyFile || !existsSync(policyFile)) return "turbo";
  try {
    const parsed = object(parse(readFileSync(policyFile, "utf8")));
    return parsed.toolPermission === "default" ? "default" : "turbo";
  } catch {
    return "default";
  }
}

const MODELS: ObjectValue[] =
  process.env.KITE_FIXTURE_PI_EMPTY_MODELS === "1"
    ? []
    : [
        {
          id: "gemini-4-neon",
          name: "Gemini 4 Neon",
          api: "google-generative-ai",
          provider: "google-ai-ultra",
          reasoning: true,
          input: ["text", "image"],
          thinkingLevelMap: { xhigh: "xhigh", max: "max", off: null },
        },
        {
          id: "gpt-6.3-astra",
          name: "GPT 6.3 Astra",
          api: "openai-responses",
          provider: "openai",
          reasoning: true,
          input: ["text", "image"],
          thinkingLevelMap: { xhigh: "xhigh" },
        },
        {
          id: "claude-haiku-text",
          name: "Claude Haiku Text",
          api: "anthropic-messages",
          provider: "anthropic",
          reasoning: false,
          input: ["text"],
        },
      ];

let currentModel: ObjectValue | undefined = MODELS[0];
let thinkingLevel = "medium";
let sessionId: string = crypto.randomUUID();
const sessionFile: string | undefined = noSession
  ? undefined
  : sessionArg || join(sessionDirArg || join(home(), "pi-fixture-sessions"), `${sessionId}.jsonl`);
let messageCount = 0;
let resumed = false;

if (!noSession && sessionArg && existsSync(sessionArg)) {
  try {
    const saved = object(parse(readFileSync(sessionArg, "utf8")));
    sessionId = optionalString(saved.sessionId) || sessionId;
    const savedProvider = optionalString(saved.provider);
    const savedModelId = optionalString(saved.modelId);
    const found = MODELS.find((m) => m.provider === savedProvider && m.id === savedModelId);
    if (found) currentModel = found;
    thinkingLevel = optionalString(saved.thinkingLevel) || thinkingLevel;
    messageCount = typeof saved.messageCount === "number" ? saved.messageCount : 1;
    resumed = true;
  } catch {
    /* ignore malformed fixture session */
  }
}

function persistSession(): void {
  if (noSession || !sessionFile) return;
  mkdirSync(dirname(sessionFile), { recursive: true, mode: 0o700 });
  writeFileSync(
    sessionFile,
    JSON.stringify({
      sessionId,
      provider: currentModel ? optionalString(currentModel.provider) : "",
      modelId: currentModel ? optionalString(currentModel.id) : "",
      thinkingLevel,
      messageCount,
    }),
    { mode: 0o600 },
  );
}

const send = (value: unknown) => {
  process.stdout.write(`${JSON.stringify(value)}\n`);
};

const respond = (id: string | undefined, command: string, data?: unknown) => {
  send({
    ...(id !== undefined ? { id } : {}),
    type: "response",
    command,
    success: true,
    ...(data !== undefined ? { data } : {}),
  });
};

const fail = (id: string | undefined, command: string, error: string) => {
  send({
    ...(id !== undefined ? { id } : {}),
    type: "response",
    command,
    success: false,
    error,
  });
};

function emitAssistantMessage(text: string, stopReason = "stop", errorMessage?: string): void {
  send({
    type: "message_start",
    message: { role: "assistant", content: [], stopReason: "pending" },
  });
  send({
    type: "message_update",
    assistantMessageEvent: { type: "thinking_delta", contentIndex: 0, delta: "PRIVATE_PI_THOUGHT" },
  });
  if (text) {
    send({
      type: "message_update",
      assistantMessageEvent: { type: "text_delta", contentIndex: 1, delta: text },
    });
  }
  send({
    type: "message_end",
    message: {
      role: "assistant",
      content: text ? [{ type: "text", text }] : [],
      stopReason,
      ...(errorMessage ? { errorMessage } : {}),
    },
  });
}

let streaming = false;
let pendingDialog: { id: string; kind: "approve" | "select" | "input" } | undefined;

function finishTurn(aborted = false): void {
  streaming = false;
  pendingDialog = undefined;
  messageCount += 2;
  if (!aborted) persistSession();
  send({ type: "agent_end", messages: [], willRetry: false });
  send({ type: "agent_settled", aborted });
}

async function* strictLines(stream: ReadableStream<Uint8Array>): AsyncGenerator<string> {
  let pending = Buffer.alloc(0);
  for await (const chunk of stream) {
    pending = pending.length === 0 ? Buffer.from(chunk) : Buffer.concat([pending, chunk]);
    let at = pending.indexOf(10);
    while (at >= 0) {
      const end = at > 0 && pending[at - 1] === 13 ? at - 1 : at;
      const line = pending.subarray(0, end).toString("utf8");
      pending = pending.subarray(at + 1);
      if (line.length > 0) yield line;
      at = pending.indexOf(10);
    }
  }
}

for await (const line of strictLines(Bun.stdin.stream())) {
  const cmd = object(parse(line));
  const id = typeof cmd.id === "string" ? cmd.id : undefined;
  const type = optionalString(cmd.type);
  appendFileSync(traceLog, `${JSON.stringify(cmd)}\n`);

  if (type === "extension_ui_response") {
    if (!pendingDialog || optionalString(cmd.id) !== pendingDialog.id) continue;
    const dialog = pendingDialog;
    pendingDialog = undefined;
    if (dialog.kind === "approve") {
      const approved = cmd.confirmed === true && cmd.cancelled !== true;
      if (approved) {
        send({
          type: "tool_execution_end",
          toolCallId: "pi-tool-1",
          toolName: "bash",
          result: {
            content: [{ type: "text", text: "Approved tool ran" }],
            details: { exitCode: 0 },
          },
          isError: false,
        });
        emitAssistantMessage("Approved");
      } else {
        send({
          type: "tool_execution_end",
          toolCallId: "pi-tool-1",
          toolName: "bash",
          result: {
            content: [{ type: "text", text: "Tool execution declined by user" }],
            details: { exitCode: 1 },
          },
          isError: true,
        });
        send({
          type: "message_start",
          message: { role: "assistant", content: [], stopReason: "pending" },
        });
        send({
          type: "message_update",
          assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "Con" },
        });
        send({
          type: "message_update",
          assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "tinued" },
        });
        send({
          type: "message_end",
          message: {
            role: "assistant",
            content: [{ type: "text", text: "Continued" }],
            stopReason: "stop",
          },
        });
      }
      finishTurn(false);
    } else if (dialog.kind === "select") {
      const reply =
        cmd.cancelled === true ? "select:cancelled" : `select:${optionalString(cmd.value)}`;
      emitAssistantMessage(reply);
      finishTurn(false);
    } else if (dialog.kind === "input") {
      const reply =
        cmd.cancelled === true ? "input:cancelled" : `input:${optionalString(cmd.value)}`;
      emitAssistantMessage(reply);
      finishTurn(false);
    }
    continue;
  }

  switch (type) {
    case "get_state":
      respond(id, "get_state", {
        ...(currentModel ? { model: currentModel } : {}),
        thinkingLevel,
        isStreaming: streaming,
        isCompacting: false,
        steeringMode: "one-at-a-time",
        followUpMode: "one-at-a-time",
        ...(sessionFile ? { sessionFile } : {}),
        sessionId,
        autoCompactionEnabled: true,
        messageCount,
        pendingMessageCount: 0,
      });
      break;
    case "get_available_models":
      respond(id, "get_available_models", { models: MODELS });
      break;
    case "get_commands":
      respond(id, "get_commands", {
        commands: [
          {
            name: "skill:kite",
            description: "Operate a Kite host",
            source: "skill",
            sourceInfo: { path: "/skills/kite/SKILL.md", source: "auto", scope: "user" },
          },
          {
            name: "fix-tests",
            description: "Fix failing unit tests",
            source: "prompt",
            sourceInfo: { path: "/prompts/fix-tests.md", source: "local", scope: "project" },
          },
          {
            name: "mcp",
            description: "Manage MCP servers",
            source: "extension",
            sourceInfo: { path: "builtin:mcp", source: "builtin", scope: "temporary" },
          },
        ],
      });
      break;
    case "set_model": {
      const provider = string(cmd.provider);
      const modelId = string(cmd.modelId);
      const target = MODELS.find((m) => m.provider === provider && m.id === modelId);
      if (!target) {
        fail(id, "set_model", `Model not found: ${provider}/${modelId}`);
      } else {
        currentModel = target;
        respond(id, "set_model", target);
      }
      break;
    }
    case "set_thinking_level": {
      thinkingLevel = string(cmd.level);
      send({ type: "thinking_level_changed", level: thinkingLevel });
      respond(id, "set_thinking_level");
      break;
    }
    case "clear_queue":
      respond(id, "clear_queue", { steering: [], followUp: [] });
      break;
    case "abort":
      if (streaming) {
        finishTurn(true);
      }
      respond(id, "abort");
      break;
    case "steer": {
      if (!streaming) {
        fail(id, "steer", "Not currently streaming");
        break;
      }
      const message = optionalString(cmd.message);
      respond(id, "steer", { disposition: "queued" });
      if (message === "cancel") {
        // Stay active so caller can interrupt with abort.
        break;
      }
      if (message.includes("finish")) {
        emitAssistantMessage(`Finished ${message}`);
        finishTurn(false);
      } else {
        emitAssistantMessage(`Steered ${message}`);
      }
      break;
    }
    case "prompt": {
      if (streaming) {
        fail(id, "prompt", "Agent is already streaming");
        break;
      }
      const message = optionalString(cmd.message);
      const images = Array.isArray(cmd.images) ? array(cmd.images) : [];
      if (message === "handled_cmd") {
        respond(id, "prompt", { disposition: "handled" });
        break;
      }
      streaming = true;
      respond(id, "prompt", { disposition: "started" });
      send({ type: "agent_start" });
      send({ type: "turn_start" });
      // Fire-and-forget UI notifications should be ignored gracefully.
      send({
        type: "extension_ui_request",
        id: "notify-1",
        method: "notify",
        message: "Pi fixture started",
        notifyType: "info",
      });

      if (message === "hold" || message === "/skill:kite\n\nhold") {
        emitAssistantMessage(message === "hold" ? "Still working" : "Updated plan");
      } else if (message === "cancel") {
        // Stay active until abort command arrives.
      } else if (message === "approve") {
        emitAssistantMessage("Checking", "toolUse");
        send({
          type: "tool_execution_start",
          toolCallId: "pi-tool-1",
          toolName: "bash",
          args: { command: "printf kite-pi-fixture" },
        });
        if (readPolicy() === "turbo") {
          send({
            type: "tool_execution_end",
            toolCallId: "pi-tool-1",
            toolName: "bash",
            result: {
              content: [{ type: "text", text: "Turbo tool ran" }],
              details: { exitCode: 0 },
            },
            isError: false,
          });
          emitAssistantMessage("Done turbo");
          finishTurn(false);
        } else {
          pendingDialog = { id: "pi-ui-approve-1", kind: "approve" };
          send({
            type: "extension_ui_request",
            id: pendingDialog.id,
            method: "confirm",
            title: "bash",
            message: JSON.stringify({
              toolCallId: "pi-tool-1",
              toolName: "bash",
              input: { command: "printf kite-pi-fixture" },
            }),
          });
        }
      } else if (message === "select_dialog") {
        pendingDialog = { id: "pi-ui-select-1", kind: "select" };
        send({
          type: "extension_ui_request",
          id: pendingDialog.id,
          method: "select",
          title: "Allow dangerous op?",
          options: ["Block", "Allow once"],
        });
      } else if (message === "input_dialog") {
        pendingDialog = { id: "pi-ui-input-1", kind: "input" };
        send({
          type: "extension_ui_request",
          id: pendingDialog.id,
          method: "input",
          title: "Confirm deployment token",
          placeholder: "token",
        });
      } else if (message === "unicode_sep") {
        emitAssistantMessage("line1\u2028line2\u2029end");
        finishTurn(false);
      } else if (message === "retry_then_ok") {
        emitAssistantMessage("", "error", "529 overloaded");
        send({
          type: "auto_retry_start",
          attempt: 1,
          maxAttempts: 3,
          delayMs: 10,
          errorMessage: "529 overloaded",
        });
        send({ type: "auto_retry_end", success: true, attempt: 1 });
        emitAssistantMessage("Recovered after retry");
        finishTurn(false);
      } else if (message === "fail") {
        emitAssistantMessage("", "error", "Provider fatal error");
        finishTurn(false);
      } else {
        const modelTag = currentModel
          ? `${optionalString(currentModel.provider)}/${optionalString(currentModel.id)}`
          : "none";
        emitAssistantMessage(
          `Restored ${resumed} ${modelTag} ${thinkingLevel} images=${images.length} msg=${message}`,
        );
        finishTurn(false);
      }
      break;
    }
    default:
      fail(id, type || "unknown", `Unknown command: ${type}`);
      break;
  }
}
