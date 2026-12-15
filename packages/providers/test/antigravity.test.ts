import { expect, spyOn, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { object, parse } from "@kite/protocol";
import { sanitizedProxyEnv } from "../src/native/acp";
import { Antigravity } from "../src/native/antigravity";
import { Owner } from "../src/owner";

test("keeps the SOCKS fallback unless both protocols have HTTP proxies", () => {
  const fallback = { ALL_PROXY: "socks5h://127.0.0.1:1080" };
  const http = { http_proxy: "http://127.0.0.1:8080" };
  const https = { HTTPS_PROXY: "http://127.0.0.1:8080" };
  expect(sanitizedProxyEnv({ ...fallback, ...http })).toEqual({ ...fallback, ...http });
  expect(sanitizedProxyEnv({ ...fallback, ...https })).toEqual({ ...fallback, ...https });
  expect(sanitizedProxyEnv({ ...fallback, ...http, ...https })).toEqual({ ...http, ...https });
});

test("Antigravity steers a running owner, keeps streaming and cancels the latest prompt", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-steer-"));
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(root, "session.json"),
    JSON.stringify({
      id: "a".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "gemini-pro",
      command: [
        "env",
        `HOME=${root}`,
        "KITE_FIXTURE_AGY_SIGNED_IN=1",
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ],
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
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text }],
    });
  try {
    await owner.initialize();
    const first = await start("hold");
    await waitFor(() => read("history.jsonl").includes("Still working"));
    expect(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [
          { type: "text", text: "$kite\n\nhold" },
          { type: "skill", name: "kite", path: "/kite" },
        ],
      }),
    ).toEqual(first);
    expect(existsSync(join(root, "queued.json"))).toBe(false);
    await waitFor(() => read("history.jsonl").includes("Updated plan"));
    expect(status()).toBe("working");
    const answer =
      '<send_user_message_question_reply>[{"answer":"finish"}]</send_user_message_question_reply>';
    expect(
      await owner.request("turn/steer", {
        threadId,
        expectedTurnId: object(object(first).turn).id,
        input: [{ type: "text", text: answer }],
      }),
    ).toEqual(first);
    await waitFor(() => status() === "done");
    expect(
      read("agy-fixture-prompts")
        .trim()
        .split("\n")
        .map((line) => parse(line)),
    ).toEqual([
      [{ type: "text", text: "hold" }],
      [{ type: "text", text: "/kite\n\nhold" }],
      [{ type: "text", text: "finish" }],
    ]);
    const history = read("history.jsonl");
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
    expect(history).toContain("Restored");
    expect(read("agy-fixture-methods").match(/^session\/list$/gm)).toHaveLength(2);

    const next = await start("hold");
    await waitFor(() => read("agy-fixture-prompts").trim().split("\n").length === 4);
    expect(await start("cancel")).toEqual(next);
    await waitFor(() => read("agy-fixture-prompts").includes('"cancel"'));
    await owner.request("turn/interrupt", { threadId, turnId: object(object(next).turn).id });
    await waitFor(() => status() === "cancelled");
    expect(read("agy-fixture-methods").match(/^session\/cancel$/gm)).toHaveLength(1);
    await start("continue");
    await waitFor(() => status() === "done");
  } finally {
    owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity waits for the native prompt result without a turn deadline", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-antigravity-test-"));
  const agy = new Antigravity({
    command: [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ],
    cwd: root,
    model: "gemini-flash",
    route: "fixture",
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });
  const call = spyOn(agy.rpc, "call");
  try {
    await agy.initialize();
    await agy.run([{ type: "text", text: "continue" }], agy.currentModel, agy.currentEffort);
    expect(call.mock.calls.find(([method]) => method === "session/new")?.[2]).toBe(20_000);
    expect(call.mock.calls.find(([method]) => method === "session/prompt")?.[2]).toBeNull();
  } finally {
    call.mockRestore();
    agy.close();
    await agy.rpc.child.exited;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Antigravity applies bundled gemini-4-neon xhigh default on new sessions when advertised", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-antigravity-neon-test-"));
  const agy = new Antigravity({
    command: [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      "KITE_FIXTURE_AGY_WITH_NEON=1",
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ],
    cwd: root,
    model: "gemini-pro",
    route: "fixture",
    event: () => {},
    permission: () => {
      throw new Error("unexpected permission request");
    },
    persist: () => {},
  });
  try {
    await agy.initialize();
    expect(agy.currentModel).toBe("gemini-4-neon");
    expect(agy.currentEffort).toBe("xhigh");
    expect(agy.models.find((row) => row.model === "gemini-4-neon")).toMatchObject({
      isDefault: true,
      defaultReasoningEffort: "xhigh",
    });
  } finally {
    agy.close();
    await agy.rpc.child.exited;
    rmSync(root, { recursive: true, force: true });
  }
});
