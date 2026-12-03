import { expect, spyOn, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { sanitizedProxyEnv } from "../src/native/acp";
import { Antigravity } from "../src/native/antigravity";

test("keeps the SOCKS fallback unless both protocols have HTTP proxies", () => {
  const fallback = { ALL_PROXY: "socks5h://127.0.0.1:1080" };
  const http = { http_proxy: "http://127.0.0.1:8080" };
  const https = { HTTPS_PROXY: "http://127.0.0.1:8080" };
  expect(sanitizedProxyEnv({ ...fallback, ...http })).toEqual({ ...fallback, ...http });
  expect(sanitizedProxyEnv({ ...fallback, ...https })).toEqual({ ...fallback, ...https });
  expect(sanitizedProxyEnv({ ...fallback, ...http, ...https })).toEqual({ ...http, ...https });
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
