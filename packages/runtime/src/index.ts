import { dlopen, FFIType, ptr } from "bun:ffi";
import { createHash, randomUUID } from "node:crypto";
import {
  chmodSync,
  closeSync,
  constants,
  existsSync,
  fstatSync,
  fsyncSync,
  linkSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, resolve } from "node:path";
import { check, type Json, parse } from "@kite/protocol";
import { darwinContext, darwinProcess } from "./darwin";
export const home = () => process.env.HOME || homedir();
export const sha256 = (value: string | Uint8Array) =>
  createHash("sha256").update(value).digest("hex");
export const sleep = (ms: number) => Bun.sleep(ms);
export function privateDir(path: string): string {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  const info = lstatSync(path);
  check(info.isDirectory() && info.uid === process.getuid?.(), "invalid private directory");
  if ((info.mode & 0o7777) !== 0o700) chmodSync(path, 0o700);
  return path;
}
export function syncDirectory(dirPath: string): void {
  const dir = openSync(dirPath, constants.O_RDONLY);
  try {
    fsyncSync(dir);
  } finally {
    closeSync(dir);
  }
}
export interface StagedAtomicFile {
  readonly committed: boolean;
  commit(): void;
  /** True iff the target path still refers to the exact inode and bytes committed by this handle. */
  matchesTarget(): boolean;
  cleanup(): void;
}
export function stageAtomicBytes(
  path: string,
  data: Uint8Array,
  syncDir: (dirPath: string) => void = syncDirectory,
): StagedAtomicFile {
  const tmp = `${path}.${randomUUID()}.pending`;
  const expected = Buffer.from(data);
  let stagedDev = 0;
  let stagedIno = 0;
  const fd = openSync(tmp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
  try {
    try {
      writeFileSync(fd, expected);
      fsyncSync(fd);
      const info = fstatSync(fd);
      stagedDev = info.dev;
      stagedIno = info.ino;
    } finally {
      closeSync(fd);
    }
  } catch (error) {
    if (existsSync(tmp)) unlinkSync(tmp);
    throw error;
  }
  let renamed = false;
  let cleaned = false;
  return {
    get committed() {
      return renamed;
    },
    commit() {
      if (renamed) return;
      renameSync(tmp, path);
      renamed = true;
      syncDir(dirname(path));
    },
    matchesTarget() {
      if (!renamed) return false;
      try {
        const current = lstatSync(path);
        if (!current.isFile()) return false;
        if (current.dev !== stagedDev || current.ino !== stagedIno) return false;
        return Buffer.compare(readFileSync(path), expected) === 0;
      } catch {
        return false;
      }
    },
    cleanup() {
      if (!renamed && !cleaned && existsSync(tmp)) unlinkSync(tmp);
      cleaned = true;
    },
  };
}
export function atomic(path: string, value: unknown): void {
  atomicBytes(path, Buffer.from(JSON.stringify(value)));
}
export function atomicBytes(path: string, data: Uint8Array): void {
  const staged = stageAtomicBytes(path, data);
  try {
    staged.commit();
  } finally {
    staged.cleanup();
  }
}
/** Atomically create `path` with `data` only if `path` does not exist (never overwrites). */
export function atomicBytesIfAbsent(path: string, data: Uint8Array): boolean {
  const tmp = `${path}.${randomUUID()}.pending`;
  const fd = openSync(tmp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
  try {
    try {
      writeFileSync(fd, data);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    try {
      linkSync(tmp, path);
    } catch (error) {
      if ((error as NodeJS.ErrnoException)?.code === "EEXIST") return false;
      throw error;
    }
    unlinkSync(tmp);
    syncDirectory(dirname(path));
    return true;
  } finally {
    if (existsSync(tmp)) unlinkSync(tmp);
  }
}
export function readJson(path: string, limit = 1024 * 1024, privateFile = false): Json {
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    check(
      info.isFile() &&
        info.size <= limit &&
        (!privateFile || (info.uid === process.getuid?.() && !(info.mode & 0o077))),
      "invalid JSON file",
    );
    return parse(readFileSync(fd, "utf8"));
  } finally {
    closeSync(fd);
  }
}
const loadLibc = () =>
  dlopen(process.platform === "darwin" ? "/usr/lib/libSystem.B.dylib" : "libc.so.6", {
    flock: { args: [FFIType.i32, FFIType.i32], returns: FFIType.i32 },
    getpgid: { args: [FFIType.i32], returns: FFIType.i32 },
    sysconf: { args: [FFIType.i32], returns: FFIType.i64 },
    execvp: { args: [FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
    openat: { args: [FFIType.i32, FFIType.ptr, FFIType.i32], returns: FFIType.i32 },
  });
// Bun compiles FFI bindings on dlopen. Keep one handle per runtime, including
// while multiple independent locks are held. File descriptors remain per call.
let library: ReturnType<typeof loadLibc> | undefined;
function libc() {
  library ??= loadLibc();
  return library;
}

function tryLockMode(path: string, mode: number): (() => void) | undefined {
  const lib = libc();
  const fd = openSync(path, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
  if (lib.symbols.flock(fd, mode | 4) !== 0) {
    closeSync(fd);
    return undefined;
  }
  return () => {
    lib.symbols.flock(fd, 8);
    closeSync(fd);
  };
}
export function tryLock(path: string): (() => void) | undefined {
  return tryLockMode(path, 2);
}
export function tryLockShared(path: string): (() => void) | undefined {
  return tryLockMode(path, 1);
}
export async function acquireLock(path: string, timeout = 30_000): Promise<() => void> {
  const deadline = Date.now() + timeout;
  let release = tryLock(path);
  while (!release) {
    check(Date.now() < deadline, "lock timed out");
    await sleep(20);
    release = tryLock(path);
  }
  return release;
}
export function acquireLockSync(path: string, timeout = 30_000): () => void {
  const deadline = Date.now() + timeout;
  let release = tryLock(path);
  while (!release) {
    check(Date.now() < deadline, "lock timed out");
    Bun.sleepSync(20);
    release = tryLock(path);
  }
  return release;
}
export function lockedSharedSync<T>(path: string, fn: () => T, timeout = 30_000): T {
  const deadline = Date.now() + timeout;
  let release = tryLockShared(path);
  while (!release) {
    check(Date.now() < deadline, "lock timed out");
    Bun.sleepSync(20);
    release = tryLockShared(path);
  }
  try {
    return fn();
  } finally {
    release();
  }
}
export async function locked<T>(
  path: string,
  fn: () => T | Promise<T>,
  timeout = 30_000,
): Promise<T> {
  const release = await acquireLock(path, timeout);
  try {
    return await fn();
  } finally {
    release();
  }
}
export function pgid(pid: number): number {
  return libc().symbols.getpgid(pid);
}
export function clockTicks(): number {
  return Number(libc().symbols.sysconf(2));
}
export function exec(command: string[], env?: NodeJS.ProcessEnv): never {
  check(command.length > 0, "command required");
  if (env) {
    for (const key of Object.keys(process.env)) if (!(key in env)) delete process.env[key];
    Object.assign(process.env, env);
  }
  const buffers = command.map((s) => {
    check(!s.includes("\0"), "invalid argv");
    return Buffer.from(`${s}\0`);
  });
  const argv = new BigUint64Array([...buffers.map((b) => BigInt(ptr(b))), 0n]);
  const first = buffers[0];
  check(first, "command required");
  libc().symbols.execvp(ptr(first), ptr(argv));
  throw new Error("exec failed");
}
export function startTicks(pid: number): string | undefined {
  if (process.platform === "darwin") return darwinProcess(pid)?.started;
  try {
    return readFileSync(`/proc/${pid}/stat`, "utf8").split(") ").at(-1)?.split(/\s+/)[19];
  } catch {
    return undefined;
  }
}
export function live(pid: number, ticks: string): boolean {
  if (process.platform === "darwin") {
    const p = darwinProcess(pid);
    return p?.started === ticks && p.status !== 5;
  }
  try {
    return (
      startTicks(pid) === ticks &&
      !readFileSync(`/proc/${pid}/status`, "utf8").includes("State:\tZ")
    );
  } catch {
    return false;
  }
}
export function stopped(pid: number): boolean {
  if (process.platform === "darwin") return darwinProcess(pid)?.status === 4;
  return ["T", "t"].includes(
    readFileSync(`/proc/${pid}/stat`, "utf8").split(") ").at(-1)?.split(/\s+/)[0] || "",
  );
}
export function processContext(pid: number): {
  argv: string[];
  environment: Record<string, string>;
  cwd: string;
} {
  if (process.platform === "darwin") return darwinContext(pid);
  const environment = Object.fromEntries(
    readFileSync(`/proc/${pid}/environ`)
      .toString()
      .split("\0")
      .filter((s) => s.includes("="))
      .map((s) => {
        const at = s.indexOf("=");
        return [s.slice(0, at), s.slice(at + 1)];
      }),
  );
  return {
    argv: linuxArgv(pid),
    environment,
    cwd: realpathSync(`/proc/${pid}/cwd`),
  };
}
function linuxArgv(pid: number): string[] {
  const args = readFileSync(`/proc/${pid}/cmdline`).toString().split("\0");
  // /proc includes an argv terminator; a real empty argument is still retained.
  if (args.at(-1) === "") args.pop();
  return args;
}
export function processArgv(pid: number): string[] {
  return process.platform === "darwin" ? darwinContext(pid).argv : linuxArgv(pid);
}
/** Open relative to an already checked directory without following the final symlink. */
export function readOwnedAt(directory: number, name: string, limit: number): Buffer {
  check(
    name.length > 0 && !/[\0/\\]/.test(name) && name !== "." && name !== "..",
    "invalid relative filename",
  );
  const lib = libc(),
    path = Buffer.from(`${name}\0`);
  const fd = lib.symbols.openat(
    directory,
    ptr(path),
    constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK,
  );
  check(fd >= 0, "owned file unavailable");
  try {
    const info = fstatSync(fd);
    check(
      info.isFile() &&
        info.uid === process.getuid?.() &&
        !(info.mode & 0o077) &&
        info.size > 0 &&
        info.size <= limit,
      "invalid owned file",
    );
    const bytes = readFileSync(fd);
    check(bytes.length === info.size, "file changed during read");
    return bytes;
  } finally {
    closeSync(fd);
  }
}
export function processStartedMs(started: string): number {
  if (process.platform === "darwin") return Math.trunc(Number(started) / 1000);
  const boot = Number(
    readFileSync("/proc/stat", "utf8")
      .split("\n")
      .find((s) => s.startsWith("btime "))
      ?.split(/\s+/)[1],
  );
  return Math.trunc((boot + Number(started) / clockTicks()) * 1000);
}
export function same(a: unknown, b: unknown): boolean {
  const normalize = (v: unknown): unknown =>
    Array.isArray(v)
      ? v.map(normalize)
      : v && typeof v === "object"
        ? Object.fromEntries(
            Object.entries(v)
              .sort(([a], [b]) => a.localeCompare(b))
              .map(([k, val]) => [k, normalize(val)]),
          )
        : v;
  return JSON.stringify(normalize(a)) === JSON.stringify(normalize(b));
}
export async function bounded(stream: ReadableStream<Uint8Array>, limit: number): Promise<Buffer> {
  const reader = stream.getReader();
  const rows: Uint8Array[] = [];
  let count = 0;
  try {
    while (true) {
      const r = await reader.read();
      if (r.done) break;
      count += r.value.byteLength;
      check(count <= limit, "stream exceeds limit");
      rows.push(r.value);
    }
    return Buffer.concat(rows);
  } catch (error) {
    await reader.cancel().catch(() => {});
    throw error;
  } finally {
    reader.releaseLock();
  }
}
export async function input(limit: number): Promise<Buffer> {
  return bounded(Bun.stdin.stream(), limit);
}
export async function* lines(
  stream: ReadableStream<Uint8Array>,
  limit: number,
): AsyncGenerator<string> {
  let pending = Buffer.alloc(0);
  for await (const data of stream) {
    pending = Buffer.concat([pending, data]);
    let at = pending.indexOf(10);
    while (at >= 0) {
      check(at <= limit, "line exceeds limit");
      yield pending.subarray(0, at).toString();
      pending = pending.subarray(at + 1);
      at = pending.indexOf(10);
    }
    check(pending.length <= limit, "line exceeds limit");
  }
  check(pending.length === 0, "incomplete JSONL record");
}
export interface RunOptions {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  input?: string | Uint8Array;
  timeout?: number;
  limit?: number;
  allowFailure?: boolean;
}
export async function run(
  command: string[],
  options: RunOptions = {},
): Promise<{ stdout: Buffer; stderr: Buffer; code: number }> {
  const child = Bun.spawn(command, {
    stdin:
      options.input === undefined
        ? "ignore"
        : typeof options.input === "string"
          ? Buffer.from(options.input)
          : options.input,
    stdout: "pipe",
    stderr: "pipe",
    ...(options.cwd ? { cwd: options.cwd } : {}),
    env: options.env ?? process.env,
  });
  const timer = setTimeout(() => child.kill("SIGKILL"), options.timeout ?? 8000);
  try {
    const [stdout, stderr, code] = await Promise.all([
      bounded(child.stdout, options.limit ?? 4 * 1024 * 1024),
      bounded(child.stderr, 65536),
      child.exited,
    ]);
    check(options.allowFailure || code === 0, "host command failed");
    return { stdout, stderr, code };
  } catch (error) {
    child.kill("SIGKILL");
    throw error;
  } finally {
    clearTimeout(timer);
  }
}
export function entry(): string {
  return resolve(process.env.KITE_HOST_BACKEND_PATH || process.argv[1] || "");
}
export const selfCommand = (...args: string[]) => [process.execPath, entry(), ...args];
export function requireOwnedFile(path: string, limit: number): Buffer {
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    check(
      info.isFile() && info.uid === process.getuid?.() && info.size > 0 && info.size <= limit,
      "invalid owned file",
    );
    const data = readFileSync(fd);
    check(data.length === info.size, "file changed during read");
    return data;
  } finally {
    closeSync(fd);
  }
}
export function directoryIsPrivate(path: string): boolean {
  const s = statSync(path);
  return s.isDirectory() && s.uid === process.getuid?.() && (s.mode & 0o077) === 0;
}
