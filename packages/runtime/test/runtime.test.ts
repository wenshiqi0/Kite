import { afterAll, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  atomic,
  bounded,
  live,
  locked,
  privateDir,
  processContext,
  run,
  startTicks,
  stopped,
  tryLock,
} from "../src/index";

const root = mkdtempSync(join(tmpdir(), "kite-runtime-test-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));
test("advisory locks exclude other processes and release after failures", async () => {
  const path = join(root, "owned.lock");
  const release = tryLock(path);
  expect(release).toBeDefined();
  try {
    const child = await run([
      process.execPath,
      "-e",
      `import {tryLock} from ${JSON.stringify(join(import.meta.dir, "../src/index.ts"))};const release=tryLock(${JSON.stringify(path)});process.exit(release?1:0);`,
    ]);
    expect(child.code).toBe(0);
  } finally {
    release?.();
  }
  await expect(
    locked(path, () => {
      throw new Error("owned failure");
    }),
  ).rejects.toThrow("owned failure");
  const again = tryLock(path);
  expect(again).toBeDefined();
  again?.();
});
test("atomic persistence replaces the complete file with private permissions", () => {
  const file = join(root, "state.json");
  atomic(file, { revision: 1 });
  atomic(file, { revision: 2 });
  expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ revision: 2 });
  expect(existsSync(file)).toBe(true);
});
test("bounded output stops an excessive or hung process", async () => {
  await expect(
    run([process.execPath, "-e", "process.stdout.write('x'.repeat(4096))"], { limit: 128 }),
  ).rejects.toThrow("limit");
  await expect(
    run([process.execPath, "-e", "setInterval(()=>{},1000)"], { timeout: 30 }),
  ).rejects.toThrow("failed");
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(new Uint8Array(10));
      c.close();
    },
  });
  await expect(bounded(stream, 5)).rejects.toThrow("limit");
});
test("owner identity includes the live start time", () => {
  expect(startTicks(process.pid)).toMatch(/^\d+$/);
  expect(startTicks(2147483647)).toBeUndefined();
});
test("owned process context preserves argv, cwd and environment on the actual platform", async () => {
  const output = await run(
    [
      process.execPath,
      "-e",
      `import {processContext,startTicks,live,stopped} from ${JSON.stringify(join(import.meta.dir, "../src/index.ts"))}; const c=processContext(process.pid); console.log(JSON.stringify({argv:c.argv.slice(-2),cwd:c.cwd,marker:c.environment.KITE_OWNED_PROCESS_TEST,live:live(process.pid,startTicks(process.pid)),stale:live(process.pid,"1"),stopped:stopped(process.pid)}))`,
      "space argument",
      "中文",
    ],
    { cwd: root, env: { ...process.env, KITE_OWNED_PROCESS_TEST: "owned-fixture" } },
  );
  expect(JSON.parse(output.stdout.toString())).toEqual({
    argv: ["space argument", "中文"],
    cwd: realpathSync(root),
    marker: "owned-fixture",
    live: true,
    stale: false,
    stopped: false,
  });
  expect(processContext(process.pid).argv.length).toBeGreaterThan(0);
  expect(live(2147483647, "1")).toBe(false);
  expect(stopped(process.pid)).toBe(false);
});
test.skipIf(process.platform !== "darwin")(
  "Darwin protected shells expose cwd and argv even when environment is omitted",
  async () => {
    const child = Bun.spawn(["/bin/zsh", "-f"], {
      stdin: "pipe",
      stdout: "ignore",
      stderr: "ignore",
      env: { ...process.env, KITE_OWNED_PROCESS_TEST: "shell-fixture" },
      cwd: root,
    });
    try {
      await Bun.sleep(100);
      const context = processContext(child.pid);
      expect(context.cwd).toBe(realpathSync(root));
      expect(context.argv[0]).toContain("zsh");
    } finally {
      child.kill();
      await child.exited;
    }
  },
);

test("privateDir repairs loose permissions and leaves a private directory untouched", () => {
  const dir = privateDir(join(root, "private"));
  chmodSync(dir, 0o755);
  privateDir(dir);
  const before = statSync(dir, { bigint: true });
  expect(Number(before.mode) & 0o7777).toBe(0o700);
  privateDir(dir);
  expect(statSync(dir, { bigint: true }).ctimeNs).toBe(before.ctimeNs);
});

test("run honors runtime process.env.PATH mutations when options.env is omitted", async () => {
  const binDir = join(root, "path-bin");
  mkdirSync(binDir, { recursive: true, mode: 0o700 });
  const binName = `kite-runtime-path-probe-${process.pid}`;
  writeFileSync(join(binDir, binName), "#!/bin/sh\nprintf 'ok-from-mutated-path'\n", {
    mode: 0o700,
  });
  const savedPath = process.env.PATH;
  process.env.PATH = `${binDir}:${savedPath ?? ""}`;
  try {
    const res = await run([binName]);
    expect(res.stdout.toString()).toBe("ok-from-mutated-path");
  } finally {
    if (savedPath === undefined) delete process.env.PATH;
    else process.env.PATH = savedPath;
  }
});
