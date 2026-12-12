/** Deterministic native protocol peer; never reaches a real model or credentials. */
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { array, check, type Json, type ObjectValue, object, parse, string } from "@kite/protocol";
import { lines } from "@kite/runtime";

const mode = process.argv[2] || "ply",
  model = "fixture-model",
  route = "fixture",
  id = JSON.stringify([route, model]);
let session = "fixture-native-session",
  effort = "high",
  policy = "ask";
const traceArg = process.argv.indexOf("--startup-trace");
const startupTrace = traceArg >= 0 ? process.argv[traceArg + 1] : undefined;
let counter = 0;
let record = "";
const pending = new Map<string, { resolve: () => void; reject: () => void }>();
let active: number | string | null = null;
for (const flag of ["--record", "--patch"]) {
  const at = process.argv.indexOf(flag);
  if (at < 0) continue;
  const path = process.argv[at + 1];
  check(path, "fixture path missing");
  if (flag === "--record") record = path;
  else {
    const patch = array(parse(readFileSync(path, "utf8")));
    const config = object(object(array(object(patch[1]).insert)[0]).config);
    writeFileSync(
      string(config.output),
      JSON.stringify({
        models: [
          {
            model: id,
            displayName: "Fixture native model",
            description: "",
            hidden: false,
            isDefault: true,
            inputModalities: ["text", "image"],
            supportedReasoningEfforts: [
              { reasoningEffort: "off", description: "Off" },
              { reasoningEffort: "high", description: "High" },
            ],
            defaultReasoningEffort: "high",
          },
        ],
      }),
    );
  }
}
const send = (value: unknown) => process.stdout.write(`${JSON.stringify(value)}\n`);
const config = () => [
  { id: "model", currentValue: id },
  { id: "reasoning_effort", currentValue: effort },
  {
    id: "approval_mode",
    name: "Tool approval",
    type: "select",
    category: "permissions",
    currentValue: policy,
    options: ["ask", "risk", "bypass"].map((value) => ({ value, name: value })),
  },
];
async function request(method: string, p: ObjectValue, rid: string | number): Promise<Json> {
  if (startupTrace) {
    const count = Array.isArray(p.mcpServers) ? ` ${p.mcpServers.length}` : "";
    appendFileSync(startupTrace, `${method}${count}\n`);
  }
  if (method === "initialize")
    return mode === "dsh"
      ? {
          agentInfo: { name: "deepseek-harness-acp" },
          agentCapabilities: { promptCapabilities: { image: true } },
        }
      : {
          protocolVersion: 1,
          agentInfo: { name: "ply", ...(startupTrace ? { version: "0.1.0" } : {}) },
          agentCapabilities: {
            loadSession: true,
            promptCapabilities: { image: true },
            ...(startupTrace ? { mcpCapabilities: { http: false, sse: false } } : {}),
          },
          _meta: {
            ply: {
              models: [
                {
                  id,
                  name: "Fixture native model",
                  input: ["text", "image"],
                  efforts: ["off", "high"],
                  defaultEffort: "high",
                },
              ],
            },
          },
        };
  if (method === "session/new" || method === "session/resume" || method === "session/load") {
    session = typeof p.sessionId === "string" ? p.sessionId : session;
    return { sessionId: session, configOptions: config() };
  }
  if (method === "session/set_config_option") {
    if (p.configId === "reasoning_effort") effort = string(p.value);
    if (p.configId === "approval_mode") {
      check(["ask", "risk", "bypass"].includes(string(p.value)), "invalid permission mode");
      policy = string(p.value);
    }
    return { configOptions: config() };
  }
  if (method === "session/prompt") {
    active = rid;
    counter++;
    const blocks = array(p.prompt);
    const text = blocks
        .map(object)
        .filter((b) => b.type === "text")
        .map((b) => string(b.text))
        .join("\n"),
      call = `call-${counter}`;
    if (record)
      appendFileSync(
        record,
        `${JSON.stringify({ event: "spawn", kiteSessionId: process.env.KITE_SESSION_ID, fiber: { id: call, plugin: "bash", input: { owned: true } } })}\n`,
      );
    send({
      method: "session/update",
      params: {
        sessionId: session,
        update: {
          sessionUpdate: "tool_call",
          toolCallId: call,
          title: "bash",
          rawInput: { command: "df -h\nfree -h", cwd: process.cwd() },
        },
      },
    });
    if (text.includes("delay")) await Bun.sleep(100);
    if (text.includes("approve") && policy !== "bypass")
      await new Promise<void>((resolve, reject) => {
        pending.set(call, { resolve, reject });
        send({
          id: `permit-${call}`,
          method: "session/request_permission",
          params: {
            sessionId: session,
            toolCall: { toolCallId: call },
            options: [
              { kind: "allow_once", optionId: "allow" },
              { kind: "reject_once", optionId: "deny" },
            ],
          },
        });
      });
    if (text.includes("wait"))
      await new Promise<void>((resolve, reject) => pending.set("waiting", { resolve, reject }));
    const output = `native-${counter}:${text}:${blocks.some((v) => object(v).type === "image") ? "pixels" : "text"}:policy-${policy}`;
    if (record)
      appendFileSync(
        record,
        `${JSON.stringify({ event: "exit", id: call, exit: { status: "done", output: { owned: true } } })}\n`,
      );
    send({
      method: "session/update",
      params: {
        sessionId: session,
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: call,
          status: "completed",
          rawOutput: { exitCode: 0 },
          content: [{ type: "content", content: { type: "text", text: "owned result" } }],
        },
      },
    });
    if (text.includes("owned-multimodal")) {
      const image = { type: "image", mimeType: "image/png", data: "iVBORw0KGgoA" };
      const content = text.includes("media-only")
        ? [image]
        : [
            { type: "text", text: "Be" },
            { type: "text", text: "fore" },
            image,
            { type: "audio", mimeType: "audio/wav", data: "UklGRi1vd25lZA==" },
            { type: "text", text: "After" },
          ];
      for (const block of content)
        send({
          method: "session/update",
          params: {
            sessionId: session,
            update: { sessionUpdate: "agent_message_chunk", content: block },
          },
        });
      return { stopReason: "end_turn" };
    }
    send({
      method: "session/update",
      params: {
        sessionId: session,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId: `message-${counter}`,
          content: { type: "text", text: output },
        },
      },
    });
    return { stopReason: "end_turn" };
  }
  return {};
}
for await (const line of lines(Bun.stdin.stream(), 40 * 1024 * 1024)) {
  const value = object(parse(line));
  const method = value.method;
  if (method === "session/cancel") {
    for (const p of pending.values()) p.reject();
    pending.clear();
    continue;
  }
  if (method === undefined && value.id !== undefined) {
    for (const p of pending.values()) p.resolve();
    pending.clear();
    continue;
  }
  if (value.id !== undefined && (typeof value.id === "string" || typeof value.id === "number")) {
    const rid = value.id;
    void request(string(method), object(value.params ?? {}), rid)
      .then((result) => send({ id: rid, result }))
      .catch(() =>
        send(
          mode === "ply" && method === "session/prompt"
            ? { id: rid, result: { stopReason: "cancelled" } }
            : { id: rid, error: { code: -32800, message: "cancelled" } },
        ),
      );
  }
}
void active;
