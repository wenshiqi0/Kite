import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cpuTopology,
  isUnsupportedOomPolicyError,
  MIN_CGROUP,
  prepareMemoryLimit,
  reclaimableMemory,
  SLICE,
  startTransientScope,
  startTransientScopeArgs,
} from "../src/resources";

const MIB = 1024 * 1024;

test("resident usage excludes unmapped cache regardless of active-file status", () => {
  expect(
    reclaimableMemory(128 * MIB, {
      file: 96 * MIB,
      inactive_file: 16 * MIB,
      active_file: 80 * MIB,
      slab_reclaimable: 4 * MIB,
    }),
  ).toBe(100 * MIB);
});

test("mapped files, tmpfs and pending writes remain charged", () => {
  expect(
    reclaimableMemory(128 * MIB, {
      file: 96 * MIB,
      shmem: 16 * MIB,
      file_mapped: 8 * MIB,
      file_dirty: 4 * MIB,
      file_writeback: 2 * MIB,
      slab_reclaimable: 2 * MIB,
    }),
  ).toBe(68 * MIB);
  expect(reclaimableMemory(128 * MIB, {})).toBe(0);
  expect(reclaimableMemory(32 * MIB, { file: 128 * MIB })).toBe(32 * MIB);
  expect(
    reclaimableMemory(64 * MIB, {
      file: 32 * MIB,
      shmem: 32 * MIB,
      file_mapped: 16 * MIB,
    }),
  ).toBe(0);
});

function fixture(current: number, maximum: number, file: number): string {
  const path = mkdtempSync(join(tmpdir(), "kite-memory-limit-"));
  writeFileSync(join(path, "memory.max"), String(maximum));
  writeFileSync(join(path, "memory.current"), String(current));
  writeFileSync(join(path, "memory.stat"), `file ${file}\n`);
  return path;
}

test("reasserting or raising a full kernel limit does not invalidate enforcement", async () => {
  const path = fixture(128 * MIB, 128 * MIB, 96 * MIB);
  try {
    await prepareMemoryLimit(path, 128 * MIB);
    await prepareMemoryLimit(path, 256 * MIB);
    expect(existsSync(join(path, "memory.reclaim"))).toBe(false);
  } finally {
    rmSync(path, { recursive: true });
  }
});

test("unsafe shrink is refused before reclaim or changing the kernel limit", async () => {
  const path = fixture(224 * MIB, 256 * MIB, 16 * MIB);
  try {
    await expect(prepareMemoryLimit(path, 128 * MIB)).rejects.toThrow("resident use");
    expect(existsSync(join(path, "memory.reclaim"))).toBe(false);
    expect(readFileSync(join(path, "memory.max"), "utf8")).toBe(String(256 * MIB));
  } finally {
    rmSync(path, { recursive: true });
  }
});

test("failed cache reclaim cannot apply a lower kernel limit", async () => {
  const path = fixture(224 * MIB, 256 * MIB, 192 * MIB);
  try {
    await expect(prepareMemoryLimit(path, 128 * MIB)).rejects.toThrow("could not be reclaimed");
    expect(readFileSync(join(path, "memory.reclaim"), "utf8")).toBe(
      `${96 * MIB + MIN_CGROUP} swappiness=0\n`,
    );
    expect(readFileSync(join(path, "memory.max"), "utf8")).toBe(String(256 * MIB));
  } finally {
    rmSync(path, { recursive: true });
  }
});

test("cpuTopology separates physical cores from logical threads via sysfs and cpuinfo", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-cpu-topo-"));
  try {
    const sysRoot = join(root, "sys"),
      procRoot = join(root, "proc");
    for (let cpu = 0; cpu < 16; cpu += 1) {
      const core = cpu % 8,
        topo = join(sysRoot, `devices/system/cpu/cpu${cpu}/topology`);
      mkdirSync(topo, { recursive: true });
      writeFileSync(join(topo, "core_cpus_list"), `${core},${core + 8}\n`);
      writeFileSync(join(topo, "physical_package_id"), "0\n");
      writeFileSync(join(topo, "core_id"), `${core}\n`);
    }
    expect(cpuTopology({ sysRoot, procRoot, logicalCpus: 16 })).toEqual({
      cpu_cores: 8,
      cpu_threads: 16,
    });

    const cpuinfoProc = join(root, "proc-only");
    mkdirSync(cpuinfoProc, { recursive: true });
    let cpuinfo = "";
    for (let cpu = 0; cpu < 12; cpu += 1) {
      cpuinfo += `processor\t: ${cpu}\nphysical id\t: 0\nsiblings\t: 12\ncore id\t\t: ${cpu % 6}\ncpu cores\t: 6\n\n`;
    }
    writeFileSync(join(cpuinfoProc, "cpuinfo"), cpuinfo);
    expect(
      cpuTopology({ sysRoot: join(root, "missing-sys"), procRoot: cpuinfoProc, logicalCpus: 12 }),
    ).toEqual({
      cpu_cores: 6,
      cpu_threads: 12,
    });

    expect(
      cpuTopology({
        sysRoot: join(root, "missing-sys"),
        procRoot: join(root, "missing-proc"),
        logicalCpus: 4,
      }),
    ).toEqual({
      cpu_cores: 4,
      cpu_threads: 4,
    });
  } finally {
    rmSync(root, { recursive: true });
  }
});

test("startTransientScopeArgs encodes OOMPolicy=continue and exact property counts", () => {
  expect(
    startTransientScopeArgs("kite-agent-101-202.scope", [101, 202], {
      core: false,
      oomPolicy: "continue",
    }),
  ).toEqual([
    "kite-agent-101-202.scope",
    "fail",
    5,
    "Description",
    "s",
    "Kite managed agent",
    "Slice",
    "s",
    SLICE,
    "CollectMode",
    "s",
    "inactive-or-failed",
    "OOMPolicy",
    "s",
    "continue",
    "PIDs",
    "au",
    2,
    101,
    202,
    0,
  ]);

  expect(
    startTransientScopeArgs("kite-agent-303-404.scope", [303], {
      core: true,
      slice: "kite-custom.slice",
      oomPolicy: "continue",
    }),
  ).toEqual([
    "kite-agent-303-404.scope",
    "fail",
    6,
    "Delegate",
    "b",
    "true",
    "Description",
    "s",
    "Kite managed agent",
    "Slice",
    "s",
    "kite-custom.slice",
    "CollectMode",
    "s",
    "inactive-or-failed",
    "OOMPolicy",
    "s",
    "continue",
    "PIDs",
    "au",
    1,
    303,
    0,
  ]);

  expect(
    startTransientScopeArgs("kite-agent-505-606.scope", [505], {
      core: false,
    }),
  ).toEqual([
    "kite-agent-505-606.scope",
    "fail",
    4,
    "Description",
    "s",
    "Kite managed agent",
    "Slice",
    "s",
    SLICE,
    "CollectMode",
    "s",
    "inactive-or-failed",
    "PIDs",
    "au",
    1,
    505,
    0,
  ]);

  expect(
    startTransientScopeArgs("kite-agent-707-808.scope", [707], {
      core: true,
    }),
  ).toEqual([
    "kite-agent-707-808.scope",
    "fail",
    5,
    "Delegate",
    "b",
    "true",
    "Description",
    "s",
    "Kite managed agent",
    "Slice",
    "s",
    SLICE,
    "CollectMode",
    "s",
    "inactive-or-failed",
    "PIDs",
    "au",
    1,
    707,
    0,
  ]);
});

test("isUnsupportedOomPolicyError matches only OOMPolicy property rejection", () => {
  expect(
    isUnsupportedOomPolicyError("Call failed: Cannot set property OOMPolicy, or unknown property."),
  ).toBe(true);
  expect(
    isUnsupportedOomPolicyError("org.freedesktop.DBus.Error.PropertyReadOnly: OOMPolicy"),
  ).toBe(true);
  expect(isUnsupportedOomPolicyError("Unknown property 'OOMPolicy'")).toBe(true);
  expect(
    isUnsupportedOomPolicyError("Call failed: Unit kite-agent-1-2.scope already exists."),
  ).toBe(false);
  expect(
    isUnsupportedOomPolicyError("Call failed: Cannot set property Delegate, or unknown property."),
  ).toBe(false);
  expect(isUnsupportedOomPolicyError("Call failed: Access denied")).toBe(false);
  expect(isUnsupportedOomPolicyError("")).toBe(false);
});

test("startTransientScope sets OOMPolicy=continue and falls back only on systemd < 253 rejection", async () => {
  const calls: string[][] = [];
  await startTransientScope("kite-agent-10-20.scope", [10], false, SLICE, async (args) => {
    calls.push(args);
    return { code: 0, stderr: Buffer.alloc(0) };
  });
  expect(calls).toHaveLength(1);
  expect(calls[0]).toContain("OOMPolicy");
  expect(calls[0]).toContain("continue");
  expect(calls[0]).not.toContain("Delegate");

  const coreCalls: string[][] = [];
  await startTransientScope("kite-agent-11-22.scope", [11], true, SLICE, async (args) => {
    coreCalls.push(args);
    return { code: 0, stderr: Buffer.alloc(0) };
  });
  expect(coreCalls).toHaveLength(1);
  expect(coreCalls[0]).toContain("Delegate");
  expect(coreCalls[0]).toContain("OOMPolicy");
  expect(coreCalls[0]).toContain("continue");

  const fallbackCalls: string[][] = [];
  await startTransientScope("kite-agent-30-40.scope", [30], true, SLICE, async (args) => {
    fallbackCalls.push(args);
    if (fallbackCalls.length === 1) {
      return {
        code: 1,
        stderr: Buffer.from("Call failed: Cannot set property OOMPolicy, or unknown property.\n"),
      };
    }
    return { code: 0, stderr: Buffer.alloc(0) };
  });
  expect(fallbackCalls).toHaveLength(2);
  expect(fallbackCalls[0]).toContain("OOMPolicy");
  expect(fallbackCalls[0]).toContain("Delegate");
  expect(fallbackCalls[1]).not.toContain("OOMPolicy");
  expect(fallbackCalls[1]).toContain("Delegate");
  expect(fallbackCalls[1]).toContain("5");

  const failClosedCalls: string[][] = [];
  await expect(
    startTransientScope("kite-agent-50-60.scope", [50], false, SLICE, async (args) => {
      failClosedCalls.push(args);
      return {
        code: 1,
        stderr: Buffer.from("Call failed: Unit kite-agent-50-60.scope already exists.\n"),
      };
    }),
  ).rejects.toThrow("systemd StartTransientUnit failed for kite-agent-50-60.scope");
  expect(failClosedCalls).toHaveLength(1);

  const retryFailCalls: string[][] = [];
  await expect(
    startTransientScope("kite-agent-70-80.scope", [70], false, SLICE, async (args) => {
      retryFailCalls.push(args);
      if (retryFailCalls.length === 1) {
        return {
          code: 1,
          stderr: Buffer.from("Call failed: Cannot set property OOMPolicy, or unknown property.\n"),
        };
      }
      return { code: 1, stderr: Buffer.from("Call failed: No such process\n") };
    }),
  ).rejects.toThrow("systemd StartTransientUnit failed for kite-agent-70-80.scope: Call failed");
  expect(retryFailCalls).toHaveLength(2);
});
