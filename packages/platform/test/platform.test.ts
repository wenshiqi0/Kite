import { ptr } from "bun:ffi";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { inflateSync } from "node:zlib";
import { readJson } from "@kite/runtime";
import { HOST_PLATFORM_DISPLAY_TIMEOUT_MS } from "../src/captured-display";
import {
  desktop,
  encodeBoundedBgraPng,
  MAX_HANDOFF_IMAGE,
  sessionEnvironment,
  x11Bytes,
} from "../src/desktop";
import { payload } from "../src/push";
import {
  descendants,
  insideBudget,
  ledger,
  liveLegacy,
  type ProcessFact,
  resourceRoot,
  scopeName,
  userManagerCgroup,
} from "../src/resources";

let root = "",
  home: string | undefined;
beforeEach(() => {
  home = process.env.HOME;
  root = mkdtempSync(join(tmpdir(), "kite-platform-test-"));
  process.env.HOME = root;
});
afterEach(() => {
  if (home === undefined) delete process.env.HOME;
  else process.env.HOME = home;
  rmSync(root, { recursive: true, force: true });
});
const proc = (pid: number, ppid: number, started = String(pid)): ProcessFact => ({
  pid,
  ppid,
  started,
  uid: 1000,
  name: "owned",
  ticks: 0,
  rss: 1,
  reserved: 2,
  cgroup: "/user.slice/kite-agents.slice/owned.scope",
});
test("Mac capture display probe timeout accommodates sleeping-display wake within SSH budget", () => {
  expect(HOST_PLATFORM_DISPLAY_TIMEOUT_MS).toBeGreaterThanOrEqual(5000);
  expect(HOST_PLATFORM_DISPLAY_TIMEOUT_MS).toBeLessThan(10000);
});
test("empty X11 properties do not enter Bun's zero-length FFI conversion", () => {
  const storage = Buffer.from([1, 2, 3]);
  expect(x11Bytes(ptr(storage), 0)).toEqual(Buffer.alloc(0));
  expect(x11Bytes(ptr(storage), 3)).toEqual(storage);
});
test("resource adoption follows every descendant and PID start identity", () => {
  const table = new Map([
    [2, proc(2, 1)],
    [3, proc(3, 2)],
    [4, proc(4, 3)],
    [5, proc(5, 1)],
  ]);
  expect(descendants(table, [2]).map((p) => p.pid)).toEqual([2, 3, 4]);
  expect(insideBudget(proc(2, 1))).toBe(true);
  expect(
    liveLegacy(
      {
        version: 1,
        units: {},
        legacy: {
          "2:old": { pid: 2, started: "old", reserved: 20 },
          "3:3": { pid: 3, started: "3", reserved: 10 },
        },
      },
      table,
    ),
  ).toEqual({ "3:3": { pid: 3, started: "3", reserved: 10 } });
  expect(scopeName("owned", 2, "300")).toBe("kite-agent-2-300.scope");
});
test("invalid memory ledgers are refused and preserved", () => {
  const file = join(resourceRoot(), "budget.json"),
    raw = JSON.stringify({
      version: 1,
      legacy: { bad: { pid: 2, started: "3", reserved: 10 } },
      units: {},
    });
  writeFileSync(file, raw);
  expect(() => ledger()).toThrow("invalid legacy");
  expect(readFileSync(file, "utf8")).toBe(raw);
});
test("credentials require private non-symlink files", () => {
  const file = join(root, "account.json");
  writeFileSync(file, '{"owned":true}', { mode: 0o600 });
  expect(readJson(file, 65536, true)).toEqual({ owned: true });
  chmodSync(file, 0o644);
  expect(() => readJson(file, 65536, true)).toThrow();
  chmodSync(file, 0o600);
  symlinkSync(file, join(root, "link"));
  expect(() => readJson(join(root, "link"), 65536, true)).toThrow();
});
test("push contains only bounded event identity and validates event kinds", () => {
  const body = payload(
    { host_id: "owned-host", token: "fixture-token" },
    { id: "a".repeat(64), kind: "completed", session_id: "owned-session", created_ms: 123 },
  );
  expect(JSON.stringify(body)).toContain("owned-host/");
  expect(JSON.stringify(body)).not.toContain("prompt");
  expect(() =>
    payload(
      { host_id: "../escape", token: "fixture-token" },
      { id: "a".repeat(64), kind: "completed" },
    ),
  ).toThrow();
  expect(() => payload({ host_id: "owned" }, { id: "a".repeat(64), kind: "invented" })).toThrow();
});
test.skipIf(process.platform !== "linux")(
  "desktop environment removes supervisor and agent identity variables",
  () => {
    const previous = { ...process.env };
    try {
      process.env.DISPLAY = ":98765";
      delete process.env.XDG_SESSION_TYPE;
      process.env.HC_TERMINAL_ID = "owned-pane";
      process.env.NOTIFY_SOCKET = "owned-notify";
      process.env.CODEX_THREAD_ID = "owned-thread";
      process.env.KITE_SESSION_ID = "owned-kite-session";
      process.env.KITE_CODEX_MCP_SOCKET = "/private/owner.sock";
      process.env.KITE_DESKTOP_LOCK_TOKEN = "a".repeat(32);
      process.env.CHROME_USER_DATA_DIR = "/owned/profile";
      const env = sessionEnvironment();
      expect(env.HC_TERMINAL_ID).toBeUndefined();
      expect(env.NOTIFY_SOCKET).toBeUndefined();
      expect(env.CODEX_THREAD_ID).toBeUndefined();
      expect(env.KITE_SESSION_ID).toBeUndefined();
      expect(env.KITE_CODEX_MCP_SOCKET).toBeUndefined();
      expect(env.KITE_DESKTOP_LOCK_TOKEN).toBeUndefined();
      expect(env.CHROME_USER_DATA_DIR).toBeUndefined();
    } finally {
      for (const k of Object.keys(process.env)) if (!(k in previous)) delete process.env[k];
      Object.assign(process.env, previous);
    }
  },
);

test("sampling uses the user manager outside the app slice", async () => {
  const manager = "/user.slice/user-1000.slice/user@1000.service";
  let queries = 0;
  const lookup = async () => {
    queries++;
    return manager;
  };
  expect(await userManagerCgroup(`${manager}/app.slice/kite-node.service`, lookup)).toBe(manager);
  expect(queries).toBe(0);
  expect(
    await userManagerCgroup(`${manager}/kite.slice/kite-agents.slice/kite-agent-1-2.scope`, lookup),
  ).toBe(manager);
  expect(await userManagerCgroup(undefined, lookup)).toBe(manager);
  expect(queries).toBe(2);
});

test("desktop handoff encodes valid bounded PNG and downscales when exceeding budget", () => {
  // Construct deterministic noisy BGRA image so full-resolution PNG exceeds a tight byte cap.
  const width = 128,
    height = 128,
    stride = width * 4,
    raw = Buffer.alloc(stride * height);
  let seed = 0x12345678;
  for (let i = 0; i < raw.length; i += 4) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    raw[i] = seed & 0xff;
    raw[i + 1] = (seed >>> 8) & 0xff;
    raw[i + 2] = (seed >>> 16) & 0xff;
    raw[i + 3] = 255;
  }
  const full = encodeBoundedBgraPng(raw, width, height, stride, MAX_HANDOFF_IMAGE);
  expect(full.width).toBe(width);
  expect(full.height).toBe(height);
  expect(full.png.subarray(0, 8)).toEqual(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));

  // Decode IHDR/IDAT and verify Sub-filtered PNG reconstructs exact RGB pixels from BGRA input.
  const idatOffset = 8 + 4 + 4 + 13 + 4; // signature + IHDR chunk
  const idatLen = full.png.readUInt32BE(idatOffset);
  expect(full.png.subarray(idatOffset + 4, idatOffset + 8).toString()).toBe("IDAT");
  const inflated = inflateSync(full.png.subarray(idatOffset + 8, idatOffset + 8 + idatLen));
  const rowBytes = 1 + width * 3;
  expect(inflated.length).toBe(height * rowBytes);
  const samplePoints: readonly [number, number][] = [
    [0, 0],
    [0, 1],
    [17, 42],
    [height - 1, width - 1],
  ];
  for (const [r, c] of samplePoints) {
    const rowStart = r * rowBytes;
    expect(inflated[rowStart]).toBe(1);
    let pr = 0,
      pg = 0,
      pb = 0;
    for (let x = 0; x <= c; x++) {
      pr = (pr + (inflated[rowStart + 1 + x * 3] ?? 0)) & 0xff;
      pg = (pg + (inflated[rowStart + 1 + x * 3 + 1] ?? 0)) & 0xff;
      pb = (pb + (inflated[rowStart + 1 + x * 3 + 2] ?? 0)) & 0xff;
    }
    const src = r * stride + c * 4;
    expect([pr, pg, pb]).toEqual([raw[src + 2] ?? 0, raw[src + 1] ?? 0, raw[src] ?? 0]);
  }

  // Force downscaling with a tight budget smaller than full-res PNG.
  const budget = Math.max(1024, Math.floor(full.png.length / 2));
  const scaled = encodeBoundedBgraPng(raw, width, height, stride, budget);
  expect(scaled.png.length).toBeLessThanOrEqual(budget);
  expect(scaled.width).toBeLessThan(width);
  expect(scaled.height).toBeLessThan(height);
  expect(scaled.png.subarray(0, 8)).toEqual(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));

  // Reject impossible byte cap cleanly.
  expect(() => encodeBoundedBgraPng(raw, width, height, stride, 32)).toThrow(
    "screenshot_too_large",
  );
});

test("desktop handoff gracefully reports available:false when DISPLAY is unset or Wayland", async () => {
  const prevDisplay = process.env.DISPLAY,
    prevSession = process.env.XDG_SESSION_TYPE;
  try {
    delete process.env.DISPLAY;
    delete process.env.XDG_SESSION_TYPE;
    const missing = (await desktop({ action: "handoff" })) as Record<string, unknown>;
    expect(missing.ok).toBe(true);
    const missingResult = missing.result as Record<string, unknown>;
    expect(missingResult.available).toBe(false);
    expect(missingResult.reason).toBe(
      process.platform === "darwin"
        ? "agent_desktop_actions_unavailable_on_macos"
        : "display_not_configured",
    );
    expect(typeof missingResult.captured_ms).toBe("number");

    if (process.platform === "linux") {
      process.env.DISPLAY = ":98765";
      process.env.XDG_SESSION_TYPE = "wayland";
      const wayland = (await desktop({ action: "handoff" })) as Record<string, unknown>;
      expect(wayland.ok).toBe(true);
      const waylandResult = wayland.result as Record<string, unknown>;
      expect(waylandResult.available).toBe(false);
      expect(waylandResult.reason).toBe("wayland_session_unsupported");
    }
  } finally {
    if (prevDisplay === undefined) delete process.env.DISPLAY;
    else process.env.DISPLAY = prevDisplay;
    if (prevSession === undefined) delete process.env.XDG_SESSION_TYPE;
    else process.env.XDG_SESSION_TYPE = prevSession;
  }
});
