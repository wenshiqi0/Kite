import { afterEach, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { array, object, parse, string } from "@kite/protocol";
import { PROBE_CACHE_TTL_MS, PROBE_INVENTORY_CACHE_TTL_MS, providers } from "../src/harness";

const roots: string[] = [];
const freshDir = (prefix: string) => {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  roots.push(dir);
  return dir;
};

afterEach(() => {
  while (roots.length > 0) {
    const dir = roots.pop();
    if (dir) rmSync(dir, { recursive: true, force: true });
  }
});

async function withEnv<T>(
  overrides: Record<string, string | undefined>,
  fn: () => Promise<T>,
): Promise<T> {
  const keys = new Set<string>([
    ...Object.keys(overrides),
    ...Object.keys(process.env).filter(
      (k) =>
        k.startsWith("KITE_") ||
        ["DEEPSEEK_API_KEY", "MIMO_API_KEY", "GEMINI_API_KEY", "DSH_HOME", "AGY_ADC_AUTH"].includes(
          k,
        ),
    ),
  ]);
  const saved = new Map<string, string | undefined>();
  for (const key of keys) saved.set(key, process.env[key]);
  for (const key of keys) {
    if (!(key in overrides)) delete process.env[key];
  }
  for (const [key, value] of Object.entries(overrides)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  try {
    return await fn();
  } finally {
    for (const [key, value] of saved.entries()) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
}

test("passive providers scan skips live ACP/RPC probes for ply, dsh, antigravity, and pi while validating static config", async () => {
  const dir = freshDir("kite-harness-passive-");
  const stateDir = join(dir, "state");
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const launches = join(dir, "launches.log");
  const trap = join(dir, "trap.ts");
  writeFileSync(
    trap,
    `import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(launches)}, "spawned\\n");
process.exit(1);
`,
  );
  const baseEnv: Record<string, string | undefined> = {
    HOME: dir,
    PATH: binDir,
    KITE_HARNESS_STATE_DIR: stateDir,
    DEEPSEEK_API_KEY: "test-deepseek-key",
    KITE_ENABLE_PLY: "1",
    KITE_PLY_MODEL: "deepseek-v4-flash",
    KITE_PLY_COMMAND: JSON.stringify([process.execPath, trap, "ply"]),
    KITE_ENABLE_DSH: "1",
    KITE_DSH_MODEL: "deepseek-v4-flash",
    KITE_DSH_COMMAND: JSON.stringify([process.execPath, trap, "dsh"]),
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([process.execPath, trap, "antigravity"]),
    KITE_ENABLE_PI: "1",
    KITE_PI_COMMAND: JSON.stringify([process.execPath, trap, "pi"]),
  };

  await withEnv(baseEnv, async () => {
    const rows = (await providers({ checkAntigravityAuth: false })).map(object);
    expect(rows.map((r) => r.id).sort()).toEqual(["antigravity", "dsh", "pi", "ply"]);
    expect(rows.find((r) => r.id === "pi")).toEqual({
      id: "pi",
      managed_chat: true,
      models: true,
      attachments: true,
      skills: true,
      usage: false,
      pause: false,
      terminal: false,
      release: true,
    });
    expect(existsSync(launches)).toBe(false);
  });

  await withEnv({ ...baseEnv, DEEPSEEK_API_KEY: undefined }, async () => {
    const rows = (await providers({ checkAntigravityAuth: false })).map(object);
    expect(rows.map((r) => r.id).sort()).toEqual(["antigravity", "pi"]);
    expect(existsSync(launches)).toBe(false);
  });

  await withEnv(
    { ...baseEnv, KITE_PLY_PROVIDER: "custom-route", KITE_PLY_HEALTH_URL: undefined },
    async () => {
      const rows = (await providers({ checkAntigravityAuth: false })).map(object);
      expect(rows.map((r) => r.id).sort()).toEqual(["antigravity", "dsh", "pi"]);
      expect(existsSync(launches)).toBe(false);
    },
  );

  await withEnv(
    { ...baseEnv, KITE_ENABLE_PLY: "0", KITE_ENABLE_DSH: "0", KITE_ENABLE_PI: "0" },
    async () => {
      const rows = (await providers({ checkAntigravityAuth: false })).map(object);
      expect(rows.map((r) => r.id)).toEqual(["antigravity"]);
      expect(existsSync(launches)).toBe(false);
    },
  );
});

test("providers cache honors extended TTL and invalidates immediately on binary or script changes", async () => {
  expect(PROBE_CACHE_TTL_MS).toBeGreaterThanOrEqual(5 * 60 * 1000);
  expect(PROBE_INVENTORY_CACHE_TTL_MS).toBeGreaterThanOrEqual(5 * 60 * 1000);

  const dir = freshDir("kite-harness-cache-");
  const stateDir = join(dir, "state");
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const launches = join(dir, "live-launches.log");
  const wrapper = join(dir, "ply-wrapper.ts");
  const fixture = resolve("packages/host/test/fixtures/native.ts");
  const writeWrapper = (tag: string) =>
    writeFileSync(
      wrapper,
      `// ${tag}
import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(launches)}, "${tag}\\n");
const child = Bun.spawn([process.execPath, ${JSON.stringify(fixture)}, "ply"], {
  stdin: "inherit",
  stdout: "inherit",
  stderr: "inherit",
});
process.exit(await child.exited);
`,
    );
  writeWrapper("v1");

  const health = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
  });

  try {
    const liveEnv: Record<string, string | undefined> = {
      HOME: dir,
      PATH: binDir,
      KITE_HARNESS_STATE_DIR: stateDir,
      DEEPSEEK_API_KEY: "owned-fixture",
      KITE_ENABLE_PLY: "1",
      KITE_PLY_MODEL: "fixture-model",
      KITE_PLY_PROVIDER: "fixture",
      KITE_PLY_HEALTH_URL: `http://127.0.0.1:${health.port}/models`,
      KITE_PLY_COMMAND: JSON.stringify([process.execPath, wrapper]),
      KITE_ENABLE_DSH: "0",
      KITE_ENABLE_ANTIGRAVITY: "0",
      KITE_ENABLE_PI: "0",
    };

    const launchCount = () =>
      existsSync(launches) ? readFileSync(launches, "utf8").trim().split("\n").length : 0;

    await withEnv(liveEnv, async () => {
      const first = (await providers({ checkAntigravityAuth: true })).map(object);
      expect(first.map((r) => r.id)).toEqual(["ply"]);
      expect(launchCount()).toBe(1);

      const cacheFiles = readdirSync(stateDir).filter(
        (name) =>
          name.startsWith("probe-") &&
          !name.startsWith("probe-inventory-") &&
          name.endsWith(".json"),
      );
      expect(cacheFiles).toHaveLength(1);
      const cachePath = join(stateDir, string(cacheFiles[0]));

      // Backdate by 2 minutes (past legacy 20s TTL, inside extended 5-minute TTL) -> still cached.
      const saved = object(parse(readFileSync(cachePath, "utf8")));
      writeFileSync(cachePath, JSON.stringify({ ...saved, at: Date.now() - 120_000 }));
      const stillCached = (await providers({ checkAntigravityAuth: true })).map(object);
      expect(stillCached.map((r) => r.id)).toEqual(["ply"]);
      expect(launchCount()).toBe(1);

      // Backdate past PROBE_CACHE_TTL_MS -> cache expires and re-probes.
      writeFileSync(
        cachePath,
        JSON.stringify({ ...saved, at: Date.now() - (PROBE_CACHE_TTL_MS + 1000) }),
      );
      const refreshed = (await providers({ checkAntigravityAuth: true })).map(object);
      expect(refreshed.map((r) => r.id)).toEqual(["ply"]);
      expect(launchCount()).toBe(2);

      // Modifying the script on disk without changing env invalidates cache immediately.
      writeWrapper("v2-updated-script");
      const invalidated = (await providers({ checkAntigravityAuth: true })).map(object);
      expect(invalidated.map((r) => r.id)).toEqual(["ply"]);
      expect(launchCount()).toBe(3);
    });

    // Installing or removing a provider binary on PATH invalidates passive cache immediately.
    const passiveEnv: Record<string, string | undefined> = {
      HOME: dir,
      PATH: binDir,
      KITE_HARNESS_STATE_DIR: stateDir,
      KITE_ENABLE_PLY: "0",
      KITE_ENABLE_DSH: "0",
      KITE_ENABLE_ANTIGRAVITY: "0",
      KITE_ENABLE_PI: "0",
    };
    await withEnv(passiveEnv, async () => {
      expect((await providers({ checkAntigravityAuth: false })).map((r) => object(r).id)).toEqual(
        [],
      );
      const fakeCodex = join(binDir, "codex");
      writeFileSync(fakeCodex, "#!/bin/sh\necho 0.200.0\n");
      chmodSync(fakeCodex, 0o700);
      expect((await providers({ checkAntigravityAuth: false })).map((r) => object(r).id)).toEqual([
        "codex",
      ]);
      rmSync(fakeCodex);
      expect((await providers({ checkAntigravityAuth: false })).map((r) => object(r).id)).toEqual(
        [],
      );
    });
  } finally {
    health.stop(true);
  }
});

test("concurrent live probes coalesce in-process and across processes without a thundering herd", async () => {
  const dir = freshDir("kite-harness-singleflight-");
  const binDir = join(dir, "bin");
  mkdirSync(binDir, { recursive: true });
  const launches = join(dir, "slow-launches.log");
  const wrapper = join(dir, "slow-ply.ts");
  const fixture = resolve("packages/host/test/fixtures/native.ts");
  writeFileSync(
    wrapper,
    `import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(launches)}, \`\${process.pid}\\n\`);
await Bun.sleep(200);
const child = Bun.spawn([process.execPath, ${JSON.stringify(fixture)}, "ply"], {
  stdin: "inherit",
  stdout: "inherit",
  stderr: "inherit",
});
process.exit(await child.exited);
`,
  );

  const health = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
  });

  const launchCount = () =>
    existsSync(launches) ? readFileSync(launches, "utf8").trim().split("\n").length : 0;

  try {
    const stateInProcess = join(dir, "state-in-process");
    const baseEnv: Record<string, string | undefined> = {
      HOME: dir,
      PATH: binDir,
      KITE_HARNESS_STATE_DIR: stateInProcess,
      DEEPSEEK_API_KEY: "owned-fixture",
      KITE_ENABLE_PLY: "1",
      KITE_PLY_MODEL: "fixture-model",
      KITE_PLY_PROVIDER: "fixture",
      KITE_PLY_HEALTH_URL: `http://127.0.0.1:${health.port}/models`,
      KITE_PLY_COMMAND: JSON.stringify([process.execPath, wrapper]),
      KITE_ENABLE_DSH: "0",
      KITE_ENABLE_ANTIGRAVITY: "0",
      KITE_ENABLE_PI: "0",
    };

    // 1. In-process single-flight coalescing.
    await withEnv(baseEnv, async () => {
      const results = await Promise.all(
        Array.from({ length: 5 }, () => providers({ checkAntigravityAuth: true })),
      );
      for (const rows of results) {
        expect(rows.map((r) => object(r).id)).toEqual(["ply"]);
      }
      expect(launchCount()).toBe(1);
    });

    // 2. Cross-process lock coalescing against a cold cache.
    rmSync(launches, { force: true });
    const stateCrossProcess = join(dir, "state-cross-process");
    const harnessModule = join(import.meta.dir, "../src/harness.ts");
    const childEnv: NodeJS.ProcessEnv = {
      ...process.env,
      HOME: dir,
      PATH: binDir,
      KITE_HARNESS_STATE_DIR: stateCrossProcess,
      DEEPSEEK_API_KEY: "owned-fixture",
      KITE_ENABLE_PLY: "1",
      KITE_PLY_MODEL: "fixture-model",
      KITE_PLY_PROVIDER: "fixture",
      KITE_PLY_HEALTH_URL: `http://127.0.0.1:${health.port}/models`,
      KITE_PLY_COMMAND: JSON.stringify([process.execPath, wrapper]),
      KITE_ENABLE_DSH: "0",
      KITE_ENABLE_ANTIGRAVITY: "0",
      KITE_ENABLE_PI: "0",
    };
    const children = Array.from({ length: 4 }, () =>
      Bun.spawn(
        [
          process.execPath,
          "-e",
          `import { providers } from ${JSON.stringify(harnessModule)}; console.log(JSON.stringify(await providers({ checkAntigravityAuth: true })));`,
        ],
        { env: childEnv, stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      ),
    );
    const outputs = await Promise.all(
      children.map(async (child) => ({
        code: await child.exited,
        stdout: await new Response(child.stdout).text(),
        stderr: await new Response(child.stderr).text(),
      })),
    );
    for (const out of outputs) {
      expect(out.code, out.stderr).toBe(0);
      expect(array(parse(out.stdout)).map((r) => object(r).id)).toEqual(["ply"]);
    }
    expect(launchCount()).toBe(1);
  } finally {
    health.stop(true);
  }
}, 15_000);
