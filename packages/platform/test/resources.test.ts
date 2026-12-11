import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cpuTopology, MIN_CGROUP, prepareMemoryLimit, reclaimableMemory } from "../src/resources";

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
