import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  attachCoreTerminal,
  authoritativeBudget,
  budgetCommand,
  configure,
  cpuTopology,
  currentScopeOomBaseline,
  diagnoseScopeOom,
  isUnsupportedOomPolicyError,
  liveLegacyTargeted,
  MIN_CGROUP,
  nativeExecHarnessCommand,
  parseScopeOomJournal,
  prepareMemoryLimit,
  proc,
  processTree,
  readScopeOomKills,
  reclaimableMemory,
  resolveKiteNodeBinary,
  resolveUserManagerCgroup,
  resourceRoot,
  SLICE,
  sliceMatchesConfig,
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

test("currentScopeOomBaseline reads scope and slice OOM counters, falls back to budget.json, and fails safe", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-oom-baseline-"));
  try {
    const cgRoot = join(root, "cgroup");
    const unit = "kite-agent-101-2020.scope";
    const cgRel = `/user.slice/user-1000.slice/user@1000.service/kite.slice/${SLICE}/${unit}`;
    const sliceDir = join(
      cgRoot,
      `/user.slice/user-1000.slice/user@1000.service/kite.slice/${SLICE}`,
    );
    const scopeDir = join(sliceDir, unit);
    mkdirSync(scopeDir, { recursive: true });
    writeFileSync(join(sliceDir, "memory.events"), "low 0\nhigh 1\nmax 10\noom 3\noom_kill 3\n");
    writeFileSync(join(sliceDir, "memory.max"), String(10 * 1024 * MIB));
    writeFileSync(join(scopeDir, "memory.events"), "low 0\noom_kill 1\noom_group_kill 0\n");

    const procCg = join(root, "self-cgroup");
    writeFileSync(procCg, `0::${cgRel}\n`);

    expect(
      currentScopeOomBaseline({
        cgroupRoot: cgRoot,
        procSelfCgroup: procCg,
        nowMs: 1700000000123,
        platform: "linux",
      }),
    ).toEqual({
      budget_unit: unit,
      slice_oom_kills: 3,
      scope_oom_kills: 1,
      memory_limit_bytes: 10 * 1024 * MIB,
      sampled_at_ms: 1700000000123,
    });

    // Falls back to budget.json limit_bytes when memory.max is "max".
    writeFileSync(join(sliceDir, "memory.max"), "max\n");
    const ledgerPath = join(root, "budget.json");
    writeFileSync(
      ledgerPath,
      JSON.stringify({ version: 1, legacy: {}, units: {}, limit_bytes: 8 * 1024 * MIB }),
    );
    expect(
      currentScopeOomBaseline({
        cgroupRoot: cgRoot,
        procSelfCgroup: procCg,
        budgetLedgerPath: ledgerPath,
        nowMs: 1700000000456,
        platform: "linux",
      })?.memory_limit_bytes,
    ).toBe(8 * 1024 * MIB);

    // Returns null outside kite-agent-*.scope, on non-Linux, or on missing /proc/self/cgroup.
    const appProcCg = join(root, "app-cgroup");
    writeFileSync(
      appProcCg,
      "0::/user.slice/user-1000.slice/user@1000.service/app.slice/kite-node.service\n",
    );
    expect(
      currentScopeOomBaseline({ cgroupRoot: cgRoot, procSelfCgroup: appProcCg, platform: "linux" }),
    ).toBeNull();
    expect(
      currentScopeOomBaseline({ cgroupRoot: cgRoot, procSelfCgroup: procCg, platform: "darwin" }),
    ).toBeNull();
    expect(
      currentScopeOomBaseline({
        cgroupRoot: cgRoot,
        procSelfCgroup: join(root, "missing"),
        platform: "linux",
      }),
    ).toBeNull();
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("readScopeOomKills reads only the target scope and excludes sibling scopes and parent slice", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-scope-oom-kills-"));
  try {
    const cgRoot = join(root, "cgroup");
    const sliceDir = join(
      cgRoot,
      `/user.slice/user-1000.slice/user@1000.service/kite.slice/${SLICE}`,
    );
    const targetUnit = "kite-agent-201-3030.scope";
    const siblingUnit = "kite-agent-202-4040.scope";
    mkdirSync(join(sliceDir, targetUnit), { recursive: true });
    mkdirSync(join(sliceDir, siblingUnit), { recursive: true });
    writeFileSync(join(sliceDir, "memory.events"), "oom_kill 9\n");
    writeFileSync(join(sliceDir, targetUnit, "memory.events"), "oom_kill 0\n");
    writeFileSync(join(sliceDir, siblingUnit, "memory.events"), "oom_kill 9\n");

    const procCg = join(root, "self-cgroup");
    writeFileSync(
      procCg,
      `0::/user.slice/user-1000.slice/user@1000.service/kite.slice/${SLICE}/${targetUnit}\n`,
    );

    expect(
      readScopeOomKills(targetUnit, {
        cgroupRoot: cgRoot,
        procSelfCgroup: procCg,
        platform: "linux",
      }),
    ).toBe(0);
    expect(
      readScopeOomKills(siblingUnit, {
        cgroupRoot: cgRoot,
        procSelfCgroup: procCg,
        platform: "linux",
      }),
    ).toBe(9);
    expect(readScopeOomKills(targetUnit, { sliceDir, platform: "linux" })).toBe(0);

    writeFileSync(join(sliceDir, targetUnit, "memory.events"), "oom_kill 2\n");
    expect(readScopeOomKills(targetUnit, { sliceDir, platform: "linux" })).toBe(2);

    // Rejects invalid unit names, traversal, non-Linux, and missing scope cleanly.
    expect(readScopeOomKills("../kite-agents.slice", { sliceDir, platform: "linux" })).toBeNull();
    expect(readScopeOomKills("--all", { sliceDir, platform: "linux" })).toBeNull();
    expect(readScopeOomKills("kite-agent-999-1.scope", { sliceDir, platform: "linux" })).toBeNull();
    expect(readScopeOomKills(targetUnit, { sliceDir, platform: "darwin" })).toBeNull();

    // Cgroup-namespaced user manager mounted at "/" (/app.slice/... or /kite.slice/...).
    const nsRoot = join(root, "ns-cgroup");
    const nsScopeDir = join(nsRoot, "kite.slice", SLICE, targetUnit);
    mkdirSync(nsScopeDir, { recursive: true });
    writeFileSync(join(nsScopeDir, "memory.events"), "oom_kill 4\n");
    const nsProcCg = join(root, "ns-self-cgroup");
    writeFileSync(nsProcCg, "0::/app.slice/kite-node.service\n");
    expect(
      readScopeOomKills(targetUnit, {
        cgroupRoot: nsRoot,
        procSelfCgroup: nsProcCg,
        platform: "linux",
      }),
    ).toBe(4);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("parseScopeOomJournal handles systemd JSON, plain-text peak units, and timestamp/baseline filtering", () => {
  const continueRootOomJson = [
    JSON.stringify({
      MESSAGE: "Started kite-agent-10-20.scope - Kite managed agent.",
      MESSAGE_ID: "39f53479d3a045ac8e11786248231fbf",
      __REALTIME_TIMESTAMP: "1797306562590614",
    }),
    JSON.stringify({
      MESSAGE: "kite-agent-10-20.scope: A process of this unit has been killed by the OOM killer.",
      MESSAGE_ID: "fe6faa94e7774663a0da52717891d8ef",
      __REALTIME_TIMESTAMP: "1797306563012049",
    }),
    JSON.stringify({
      MESSAGE: "kite-agent-10-20.scope: Consumed 32ms CPU time, 64.2M memory peak.",
      MESSAGE_ID: "ae8f7b866b0347b9af31fe1c80b127c0",
      MEMORY_PEAK: "67354624",
      __REALTIME_TIMESTAMP: "1797306563012102",
    }),
  ].join("\n");

  expect(parseScopeOomJournal(continueRootOomJson, { sinceMs: 1797306562000 })).toEqual({
    entryCount: 3,
    totalOomEvents: 1,
    recentOomEvents: 1,
    unitFailedOomKill: false,
    memoryPeakBytes: 67354624,
    hasTimestamps: true,
    oomDetected: true,
  });

  // Prior-turn OOM before sinceMs is ignored.
  expect(parseScopeOomJournal(continueRootOomJson, { sinceMs: 1797306570000 })).toEqual({
    entryCount: 3,
    totalOomEvents: 1,
    recentOomEvents: 0,
    unitFailedOomKill: false,
    memoryPeakBytes: 67354624,
    hasTimestamps: true,
    oomDetected: false,
  });

  // OOMPolicy=stop emits UNIT_RESULT=oom-kill.
  const stopOomJson = [
    JSON.stringify({
      MESSAGE: "kite-agent-10-20.scope: A process of this unit has been killed by the OOM killer.",
      MESSAGE_ID: "fe6faa94e7774663a0da52717891d8ef",
      __REALTIME_TIMESTAMP: "1797306564000000",
    }),
    JSON.stringify({
      MESSAGE: "kite-agent-10-20.scope: Failed with result 'oom-kill'.",
      MESSAGE_ID: "d9b373ed55a64feb8242e02dbe79a49c",
      UNIT_RESULT: "oom-kill",
      __REALTIME_TIMESTAMP: "1797306564000500",
    }),
    JSON.stringify({
      MESSAGE: "kite-agent-10-20.scope: Consumed 106ms CPU time, 64.2M memory peak.",
      MESSAGE_ID: "ae8f7b866b0347b9af31fe1c80b127c0",
      MEMORY_PEAK: "67342336",
      __REALTIME_TIMESTAMP: "1797306564001000",
    }),
  ].join("\n");
  const stopParsed = parseScopeOomJournal(stopOomJson, { sinceMs: 1797306563000 });
  expect(stopParsed.oomDetected).toBe(true);
  expect(stopParsed.unitFailedOomKill).toBe(true);
  expect(stopParsed.memoryPeakBytes).toBe(67342336);

  // Older systemd (<256) / plain-text fallback without MEMORY_PEAK structured field.
  const plainText = [
    "Dec 15 04:30:29 wen-mini systemd[835]: kite-agent-1-2.scope: A process of this unit has been killed by the OOM killer.",
    "Dec 15 04:30:29 wen-mini systemd[835]: kite-agent-1-2.scope: Consumed 12min 32s CPU time, 9.6G memory peak.",
  ].join("\n");
  const plainParsed = parseScopeOomJournal(plainText);
  expect(plainParsed.oomDetected).toBe(true);
  expect(plainParsed.memoryPeakBytes).toBe(Math.round(9.6 * 1024 * 1024 * 1024));
  // Plain-text baselineScopeOomKills guard prevents stale prior-turn false positive.
  expect(parseScopeOomJournal(plainText, { baselineScopeOomKills: 1 }).oomDetected).toBe(false);

  // journalctl banner/separator lines do not count as unit entries.
  expect(
    parseScopeOomJournal("-- Boot 33ea5ef4efd64bf9ace5d9024a7357bf --\n-- No entries --\n"),
  ).toEqual({
    entryCount: 0,
    totalOomEvents: 0,
    recentOomEvents: 0,
    unitFailedOomKill: false,
    memoryPeakBytes: null,
    hasTimestamps: false,
    oomDetected: false,
  });
});

test("diagnoseScopeOom confirms per-scope OOM, blocks sibling/stale/reboot false positives, and falls back when journalctl is unavailable", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-diagnose-oom-"));
  try {
    const sliceDir = join(root, SLICE);
    mkdirSync(sliceDir, { recursive: true });
    const limit = 10 * 1024 * MIB;
    writeFileSync(join(sliceDir, "memory.max"), String(limit));
    writeFileSync(join(sliceDir, "memory.events"), "oom_kill 5\n");

    const unit = "kite-agent-401-5050.scope";
    const oomJournal = Buffer.from(
      [
        JSON.stringify({
          MESSAGE: `Started ${unit} - Kite managed agent.`,
          MESSAGE_ID: "39f53479d3a045ac8e11786248231fbf",
          __REALTIME_TIMESTAMP: "1797306560000000",
        }),
        JSON.stringify({
          MESSAGE: `${unit}: A process of this unit has been killed by the OOM killer.`,
          MESSAGE_ID: "fe6faa94e7774663a0da52717891d8ef",
          __REALTIME_TIMESTAMP: "1797306563000000",
        }),
        JSON.stringify({
          MESSAGE: `${unit}: Consumed 32ms CPU time, 9.6G memory peak.`,
          MESSAGE_ID: "ae8f7b866b0347b9af31fe1c80b127c0",
          MEMORY_PEAK: "10307921510",
          __REALTIME_TIMESTAMP: "1797306563000100",
        }),
      ].join("\n"),
    );

    // 1. Confirmed OOM via scope_journal + slice delta.
    const journalCalls: string[][] = [];
    const confirmed = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 4,
        scope_oom_kills: 0,
        memory_limit_bytes: limit,
        started_at_ms: 1797306561000,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async (args) => {
          journalCalls.push(args);
          return { code: 0, stdout: oomJournal };
        },
      },
    );
    expect(journalCalls).toHaveLength(1);
    expect(journalCalls[0]).toEqual([
      "journalctl",
      "--user",
      "-q",
      "-u",
      unit,
      "-n",
      "30",
      "--no-pager",
      "-o",
      "json",
    ]);
    expect(confirmed).toEqual({
      oom_detected: true,
      source: "scope_journal",
      budget_unit: unit,
      oom_events: 1,
      unit_failed_oom_kill: false,
      memory_peak_bytes: 10307921510,
      memory_limit_bytes: limit,
      slice_oom_delta: 1,
    });

    // 2. Pre-upgrade session without baseline still confirms OOM & reads slice memory.max.
    const preUpgrade = await diagnoseScopeOom(
      { budget_unit: unit },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => ({ code: 0, stdout: oomJournal }),
      },
    );
    expect(preUpgrade.oom_detected).toBe(true);
    expect(preUpgrade.source).toBe("scope_journal");
    expect(preUpgrade.memory_limit_bytes).toBe(limit);
    expect(preUpgrade.memory_peak_bytes).toBe(10307921510);

    // 3. Sibling scope OOM false-positive guard: slice delta > 0, but THIS scope journal has only Started.
    const siblingOnly = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 2,
        scope_oom_kills: 0,
        memory_limit_bytes: limit,
        started_at_ms: 1797306561000,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => ({
          code: 0,
          stdout: Buffer.from(
            JSON.stringify({
              MESSAGE: `Started ${unit} - Kite managed agent.`,
              MESSAGE_ID: "39f53479d3a045ac8e11786248231fbf",
              __REALTIME_TIMESTAMP: "1797306560000000",
            }),
          ),
        }),
      },
    );
    expect(siblingOnly.oom_detected).toBe(false);
    expect(siblingOnly.source).toBe("none");
    expect(siblingOnly.slice_oom_delta).toBe(3);

    // 4. Prior-turn OOM false-positive guard: slice delta === 0 and OOM happened before turn start.
    const staleTurn = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 5,
        scope_oom_kills: 1,
        memory_limit_bytes: limit,
        started_at_ms: 1797306563010,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => ({ code: 0, stdout: oomJournal }),
      },
    );
    expect(staleTurn.oom_detected).toBe(false);
    expect(staleTurn.source).toBe("none");
    expect(staleTurn.slice_oom_delta).toBe(0);

    // 5. Host reboot mid-turn (current slice oom_kill reset below baseline).
    writeFileSync(join(sliceDir, "memory.events"), "oom_kill 0\n");
    const rebooted = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 5,
        scope_oom_kills: 0,
        memory_limit_bytes: limit,
        started_at_ms: 1797306561000,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => ({ code: 1, stdout: Buffer.alloc(0) }),
      },
    );
    expect(rebooted.oom_detected).toBe(false);
    expect(rebooted.source).toBe("none");
    expect(rebooted.slice_oom_delta).toBeNull();

    // 6. journalctl unavailable/empty falls back to slice_counter when slice delta > 0.
    writeFileSync(join(sliceDir, "memory.events"), "oom_kill 7\n");
    const fallback = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 5,
        scope_oom_kills: 0,
        memory_limit_bytes: limit,
        started_at_ms: 1797306561000,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => {
          throw new Error("ENOENT");
        },
      },
    );
    expect(fallback).toEqual({
      oom_detected: true,
      source: "slice_counter",
      budget_unit: unit,
      oom_events: 2,
      unit_failed_oom_kill: false,
      memory_peak_bytes: null,
      memory_limit_bytes: limit,
      slice_oom_delta: 2,
    });

    // 6b. journalctl banner-only output ("-- No entries --") still falls back to slice_counter.
    const bannerFallback = await diagnoseScopeOom(
      {
        budget_unit: unit,
        slice_oom_kills: 5,
        scope_oom_kills: 0,
        memory_limit_bytes: limit,
        started_at_ms: 1797306561000,
      },
      {
        sliceDir,
        platform: "linux",
        execJournal: async () => ({ code: 0, stdout: Buffer.from("-- No entries --\n") }),
      },
    );
    expect(bannerFallback).toEqual({
      oom_detected: true,
      source: "slice_counter",
      budget_unit: unit,
      oom_events: 2,
      unit_failed_oom_kill: false,
      memory_peak_bytes: null,
      memory_limit_bytes: limit,
      slice_oom_delta: 2,
    });

    // 6c. Cgroup-namespaced user manager mounted at "/" resolves kite.slice/kite-agents.slice.
    const nsRoot = join(root, "ns-cgroup");
    const nsSliceDir = join(nsRoot, "kite.slice", SLICE);
    mkdirSync(nsSliceDir, { recursive: true });
    writeFileSync(join(nsSliceDir, "memory.max"), String(limit));
    writeFileSync(join(nsSliceDir, "memory.events"), "oom_kill 3\n");
    const nsProcCg = join(root, "ns-self-cgroup");
    writeFileSync(nsProcCg, "0::/app.slice/kite-node.service\n");
    const nsDiag = await diagnoseScopeOom(
      { budget_unit: unit, slice_oom_kills: 2, scope_oom_kills: 0 },
      {
        cgroupRoot: nsRoot,
        procSelfCgroup: nsProcCg,
        platform: "linux",
        execJournal: async () => ({ code: 0, stdout: Buffer.from("-- No entries --\n") }),
      },
    );
    expect(nsDiag.oom_detected).toBe(true);
    expect(nsDiag.source).toBe("slice_counter");
    expect(nsDiag.slice_oom_delta).toBe(1);
    expect(nsDiag.memory_limit_bytes).toBe(limit);

    // 7. Invalid unit name and non-Linux never invoke journalctl.
    let called = 0;
    const neverRun = async () => {
      called += 1;
      return { code: 0, stdout: oomJournal };
    };
    expect(
      (
        await diagnoseScopeOom(
          { budget_unit: "--user" },
          { sliceDir, platform: "linux", execJournal: neverRun },
        )
      ).oom_detected,
    ).toBe(false);
    expect(
      (
        await diagnoseScopeOom(
          { budget_unit: unit },
          { sliceDir, platform: "darwin", execJournal: neverRun },
        )
      ).oom_detected,
    ).toBe(false);
    expect(called).toBe(0);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("sliceMatchesConfig validates exact cgroupfs memory limits and fails closed on mismatch", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-slice-match-"));
  try {
    const sliceDir = join(root, SLICE);
    mkdirSync(sliceDir, { recursive: true });
    const maximum = 8 * 1024 * MIB;
    const highLimit = Math.floor(maximum * 0.85);
    writeFileSync(join(sliceDir, "memory.max"), `${maximum}\n`);
    writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
    writeFileSync(join(sliceDir, "memory.swap.max"), "0\n");
    writeFileSync(join(sliceDir, "memory.current"), "4096\n");

    expect(sliceMatchesConfig(sliceDir, maximum, highLimit)).toBe(true);

    // Mismatched max, high, swap, or "max" must fail closed (return false -> run systemctl).
    writeFileSync(join(sliceDir, "memory.max"), "max\n");
    expect(sliceMatchesConfig(sliceDir, maximum, highLimit)).toBe(false);
    writeFileSync(join(sliceDir, "memory.max"), `${maximum + 4096}\n`);
    expect(sliceMatchesConfig(sliceDir, maximum, highLimit)).toBe(false);
    writeFileSync(join(sliceDir, "memory.max"), `${maximum}\n`);

    writeFileSync(join(sliceDir, "memory.high"), `${highLimit - 4096}\n`);
    expect(sliceMatchesConfig(sliceDir, maximum, highLimit)).toBe(false);
    writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);

    writeFileSync(join(sliceDir, "memory.swap.max"), "max\n");
    expect(sliceMatchesConfig(sliceDir, maximum, highLimit)).toBe(false);
    writeFileSync(join(sliceDir, "memory.swap.max"), "0\n");

    // Missing slice or traversal fails closed.
    expect(sliceMatchesConfig(join(root, "missing"), maximum, highLimit)).toBe(false);
    expect(sliceMatchesConfig(`${sliceDir}/../${SLICE}`, maximum, highLimit)).toBe(false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("liveLegacyTargeted and processTree inspect targeted PIDs and descendants without full scan", async () => {
  const self = proc(process.pid);
  const child = Bun.spawn([process.execPath, "-e", "setInterval(() => {}, 1000)"], {
    stdout: "ignore",
    stderr: "ignore",
  });
  try {
    const childFact = proc(child.pid);
    const tree = processTree([process.pid]);
    const pids = new Set(tree.map((p) => p.pid));
    expect(pids.has(process.pid)).toBe(true);
    expect(pids.has(child.pid)).toBe(true);

    const retained = liveLegacyTargeted({
      version: 1,
      legacy: {
        liveSelf: { pid: self.pid, started: self.started, reserved: 1234 },
        wrongStarted: { pid: self.pid, started: "0", reserved: 1234 },
        deadPid: { pid: 999_999_999, started: "1", reserved: 1234 },
      },
      units: {},
    });
    expect(Object.keys(retained)).toEqual(["liveSelf"]);
    expect(retained.liveSelf?.pid).toBe(self.pid);
    expect(retained.liveSelf?.reserved).toBe(1234);

    // Dead child is dropped on targeted check.
    child.kill("SIGKILL");
    await child.exited;
    const afterExit = liveLegacyTargeted({
      version: 1,
      legacy: {
        exitedChild: { pid: childFact.pid, started: childFact.started, reserved: 100 },
      },
      units: {},
    });
    expect(afterExit).toEqual({});
  } finally {
    if (child.exitCode === null) {
      child.kill("SIGKILL");
      await child.exited;
    }
  }
});

test("resolveUserManagerCgroup rejects root derivation and falls back to systemctl", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-manager-cg-"));
  try {
    const cgRoot = join(root, "cgroup");
    const manager = "/user.slice/user-1000.slice/user@1000.service";
    mkdirSync(join(cgRoot, manager), { recursive: true });

    // Valid derived manager path avoids systemctl.
    const validProcCg = join(root, "valid-self-cgroup");
    writeFileSync(validProcCg, `0::${manager}/app.slice/kite-node.service\n`);
    let systemctlCalls = 0;
    expect(
      await resolveUserManagerCgroup({
        cgroupRoot: cgRoot,
        procSelfCgroup: validProcCg,
        runSystemctl: async () => {
          systemctlCalls += 1;
          return manager;
        },
      }),
    ).toBe(manager);
    expect(systemctlCalls).toBe(0);

    // Namespaced root-relative `/app.slice/...` derives "/" and MUST fall back to systemctl.
    const rootProcCg = join(root, "root-self-cgroup");
    writeFileSync(rootProcCg, "0::/app.slice/kite-node.service\n");
    expect(
      await resolveUserManagerCgroup({
        cgroupRoot: cgRoot,
        procSelfCgroup: rootProcCg,
        runSystemctl: async () => {
          systemctlCalls += 1;
          return manager;
        },
      }),
    ).toBe(manager);
    expect(systemctlCalls).toBe(1);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("attachCoreTerminal reserves pre-migration legacy memory, enforces effective slice limit, and fails closed", async () => {
  const savedHome = process.env.HOME;
  const root = mkdtempSync(join(tmpdir(), "kite-attach-core-"));
  process.env.HOME = root;
  try {
    const cgRoot = join(root, "cgroup");
    const manager = "/user.slice/user-1000.slice/user@1000.service";
    const sliceDir = join(cgRoot, manager, "kite.slice", SLICE);
    const unit = "kite-agent-1000-55555.scope";
    mkdirSync(join(sliceDir, unit), { recursive: true });

    const limit = 2 * 1024 * MIB;
    const high = Math.floor(limit * 0.85);
    const tuiReserved = 128 * MIB;
    const expectedMax = limit - tuiReserved;
    const expectedHigh = Math.max(MIN_CGROUP, Math.min(expectedMax, high - tuiReserved));
    writeFileSync(join(sliceDir, "memory.max"), `${limit}\n`);
    writeFileSync(join(sliceDir, "memory.high"), `${high}\n`);
    writeFileSync(join(sliceDir, "memory.swap.max"), "0\n");
    writeFileSync(join(sliceDir, "memory.current"), `${16 * MIB}\n`);

    const ledgerPath = join(resourceRoot(), "budget.json");
    writeFileSync(
      ledgerPath,
      JSON.stringify({
        version: 1,
        limit_bytes: limit,
        high_bytes: high,
        legacy: {},
        units: {
          [unit]: {
            pane: "codex:11111111-2222-3333-4444-555555555555",
            pid: 1000,
            started: "55555",
            created_ms: 10,
          },
        },
      }),
    );

    const uid = 1000;
    const ownerFact = {
      pid: 1000,
      ppid: 1,
      uid,
      name: "codex",
      started: "55555",
      ticks: 10,
      rss: 32 * MIB,
      cgroup: `${manager}/kite.slice/${SLICE}/${unit}`,
      reserved: 32 * MIB,
    };
    const tuiFact = {
      pid: 2000,
      ppid: 500,
      uid,
      name: "codex",
      started: "66666",
      ticks: 5,
      rss: tuiReserved,
      cgroup: `${manager}/app.slice/herdr-core.service`,
      reserved: tuiReserved,
    };

    const events: string[] = [];
    let appliedMax = 0;
    let appliedHigh = 0;
    await attachCoreTerminal(unit, "hc:t9", 1000, "55555", 2000, {
      platform: "linux",
      uid,
      cgroupRoot: cgRoot,
      readProc: (pid) => (pid === 1000 ? ownerFact : tuiFact),
      readTree: () => [tuiFact],
      resolveManager: async () => manager,
      resolveSliceDir: async () => sliceDir,
      prepareLimit: async (_path, max) => {
        events.push(`prepare:${max}`);
      },
      applySliceProperties: async (max, highLimit) => {
        events.push(`set:${max}:${highLimit}`);
        appliedMax = max;
        appliedHigh = highLimit;
        writeFileSync(join(sliceDir, "memory.max"), `${max}\n`);
        writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
      },
      attach: async (u, items, core) => {
        events.push(`attach:${u}:${items.map((i) => i.pid).join(",")}:${core}`);
      },
    });

    expect(appliedMax).toBe(expectedMax);
    expect(appliedHigh).toBe(expectedHigh);
    // Budget tightening MUST happen strictly BEFORE scope adoption.
    expect(events).toEqual([
      `prepare:${expectedMax}`,
      `set:${expectedMax}:${expectedHigh}`,
      `attach:${unit}:2000:true`,
    ]);
    const saved = JSON.parse(readFileSync(ledgerPath, "utf8"));
    expect(saved.legacy["2000:66666"]).toEqual({
      pid: 2000,
      started: "66666",
      reserved: tuiReserved,
    });
    expect(saved.units[unit].pane).toBe("hc:t9");

    // Over-budget TUI migration MUST fail closed without modifying slice limits or attaching.
    let attachCalled = false;
    let setCalled = false;
    const hugeTui = { ...tuiFact, pid: 2001, started: "77777", reserved: limit - MIN_CGROUP + MIB };
    await expect(
      attachCoreTerminal(unit, "hc:t10", 1000, "55555", 2001, {
        platform: "linux",
        uid,
        cgroupRoot: cgRoot,
        readProc: (pid) => (pid === 1000 ? ownerFact : pid === 2000 ? tuiFact : hugeTui),
        readTree: () => [hugeTui],
        resolveManager: async () => manager,
        resolveSliceDir: async () => sliceDir,
        prepareLimit: async () => {},
        applySliceProperties: async () => {
          setCalled = true;
        },
        attach: async () => {
          attachCalled = true;
        },
      }),
    ).rejects.toThrow("agent memory budget is below existing allocations");
    expect(setCalled).toBe(false);
    expect(attachCalled).toBe(false);
    expect(JSON.parse(readFileSync(ledgerPath, "utf8")).units[unit].pane).toBe("hc:t9");

    // Out-of-hierarchy TUI MUST fail closed without attaching.
    const foreignTui = {
      ...tuiFact,
      pid: 2002,
      started: "88888",
      cgroup: "/system.slice/other.service",
    };
    await expect(
      attachCoreTerminal(unit, "hc:t11", 1000, "55555", 2002, {
        platform: "linux",
        uid,
        cgroupRoot: cgRoot,
        readProc: (pid) => (pid === 1000 ? ownerFact : pid === 2000 ? tuiFact : foreignTui),
        readTree: () => [foreignTui],
        resolveManager: async () => manager,
        resolveSliceDir: async () => sliceDir,
        prepareLimit: async () => {},
        applySliceProperties: async () => {},
        attach: async () => {
          attachCalled = true;
        },
      }),
    ).rejects.toThrow("process is outside the managed user hierarchy");
    expect(attachCalled).toBe(false);

    // Failed kernel memory.max verification MUST fail closed without attaching.
    const nextTui = { ...tuiFact, pid: 2003, started: "99999", reserved: 32 * MIB };
    await expect(
      attachCoreTerminal(unit, "hc:t12", 1000, "55555", 2003, {
        platform: "linux",
        uid,
        cgroupRoot: cgRoot,
        readProc: (pid) => (pid === 1000 ? ownerFact : pid === 2000 ? tuiFact : nextTui),
        readTree: () => [nextTui],
        resolveManager: async () => manager,
        resolveSliceDir: async () => sliceDir,
        prepareLimit: async () => {},
        applySliceProperties: async () => {
          // Deliberately leave memory.max unchanged so kernel enforcement check rejects.
        },
        attach: async () => {
          attachCalled = true;
        },
      }),
    ).rejects.toThrow("kernel memory limit was not applied");
    expect(attachCalled).toBe(false);

    // B-5 regression: budget lowered concurrently (8 GiB -> 1 GiB) between admission and
    // attachCoreTerminal MUST use the lowered ledger budget and NEVER raise memory.max.
    const loweredLimit = 1024 * MIB;
    const loweredHigh = Math.floor(loweredLimit * 0.85);
    writeFileSync(
      ledgerPath,
      JSON.stringify({
        version: 1,
        limit_bytes: loweredLimit,
        high_bytes: loweredHigh,
        legacy: {},
        units: {
          [unit]: { pane: "hc:t9", pid: 1000, started: "55555", created_ms: 10 },
        },
      }),
    );
    writeFileSync(join(sliceDir, "memory.max"), `${loweredLimit}\n`);
    writeFileSync(join(sliceDir, "memory.high"), `${loweredHigh}\n`);
    const rebuiltTui = { ...tuiFact, pid: 2004, started: "11111", reserved: 64 * MIB };
    let loweredAppliedMax = 0;
    await attachCoreTerminal(unit, "hc:t13", 1000, "55555", 2004, {
      platform: "linux",
      uid,
      cgroupRoot: cgRoot,
      readProc: (pid) => (pid === 1000 ? ownerFact : rebuiltTui),
      readTree: () => [rebuiltTui],
      resolveManager: async () => manager,
      resolveSliceDir: async () => sliceDir,
      prepareLimit: async () => {},
      applySliceProperties: async (max, highLimit) => {
        loweredAppliedMax = max;
        writeFileSync(join(sliceDir, "memory.max"), `${max}\n`);
        writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
      },
      attach: async () => {},
    });
    expect(loweredAppliedMax).toBe(loweredLimit - rebuiltTui.reserved);
    expect(Number(readFileSync(join(sliceDir, "memory.max"), "utf8").trim())).toBe(
      loweredLimit - rebuiltTui.reserved,
    );
    expect(JSON.parse(readFileSync(ledgerPath, "utf8")).limit_bytes).toBe(loweredLimit);

    // Warm-slice SetUnitProperties fast-path skips systemctl fallback when memory.max/high match.
    const fastTui = { ...tuiFact, pid: 2005, started: "22222", reserved: 32 * MIB };
    writeFileSync(join(sliceDir, "memory.max"), `${loweredLimit}\n`);
    writeFileSync(join(sliceDir, "memory.high"), `${loweredHigh}\n`);
    let fastCalls = 0;
    let fallbackCalls = 0;
    await attachCoreTerminal(unit, "hc:t14", 1000, "55555", 2005, {
      platform: "linux",
      uid,
      cgroupRoot: cgRoot,
      readProc: (pid) => (pid === 1000 ? ownerFact : fastTui),
      readTree: () => [fastTui],
      resolveManager: async () => manager,
      prepareLimit: async () => {},
      setSlicePropertiesFast: async (max, highLimit) => {
        fastCalls += 1;
        writeFileSync(join(sliceDir, "memory.max"), `${max}\n`);
        writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
      },
      applySlicePropertiesFallback: async () => {
        fallbackCalls += 1;
      },
      attach: async () => {},
    });
    expect(fastCalls).toBe(1);
    expect(fallbackCalls).toBe(0);

    // When SetUnitProperties throws, applySliceBudget falls back cleanly to systemctl path.
    const fbTui = { ...tuiFact, pid: 2006, started: "33333", reserved: 48 * MIB };
    writeFileSync(join(sliceDir, "memory.max"), `${loweredLimit}\n`);
    writeFileSync(join(sliceDir, "memory.high"), `${loweredHigh}\n`);
    await attachCoreTerminal(unit, "hc:t15", 1000, "55555", 2006, {
      platform: "linux",
      uid,
      cgroupRoot: cgRoot,
      readProc: (pid) => (pid === 1000 ? ownerFact : fbTui),
      readTree: () => [fbTui],
      resolveManager: async () => manager,
      prepareLimit: async () => {},
      setSlicePropertiesFast: async () => {
        fastCalls += 1;
        throw new Error("D-Bus transient error");
      },
      applySlicePropertiesFallback: async (max, highLimit) => {
        fallbackCalls += 1;
        writeFileSync(join(sliceDir, "memory.max"), `${max}\n`);
        writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
      },
      attach: async () => {},
    });
    expect(fastCalls).toBe(2);
    expect(fallbackCalls).toBe(1);
    expect(Number(readFileSync(join(sliceDir, "memory.max"), "utf8").trim())).toBe(
      loweredLimit - fbTui.reserved,
    );
  } finally {
    if (savedHome === undefined) delete process.env.HOME;
    else process.env.HOME = savedHome;
    rmSync(root, { recursive: true, force: true });
  }
});

test("nativeExecHarnessCommand and budgetCommand prefer native kite-node exec-harness on Linux when advertised", () => {
  const launch = ["codex", "app-server", "--listen", "unix:///tmp/a.sock"];
  const pane = "codex:11111111-2222-3333-4444-555555555555";
  const bin = "/opt/kite/bin/kite-node";

  expect(resolveKiteNodeBinary({ KITE_NODE_BIN: bin })).toBe(bin);
  expect(resolveKiteNodeBinary({ KITE_NODE_BIN: "relative/kite-node" })).toContain(
    ".local/bin/kite-node",
  );

  // Enabled on Linux + binary exists -> native kite-node exec-harness.
  expect(
    nativeExecHarnessCommand(pane, launch, {
      platform: "linux",
      env: { KITE_NODE_EXEC_HARNESS: "1", KITE_NODE_BIN: bin },
      exists: (p) => p === bin,
    }),
  ).toEqual([bin, "exec-harness", "--pane", pane, "--", ...launch]);
  expect(
    nativeExecHarnessCommand(pane, launch, {
      delegateScope: true,
      platform: "linux",
      env: { KITE_NODE_EXEC_HARNESS: "1", KITE_NODE_BIN: bin },
      exists: (p) => p === bin,
    }),
  ).toEqual([bin, "exec-harness", "--pane", pane, "--delegate", "--", ...launch]);

  // Disabled, non-Linux, or missing binary -> undefined (falls back to Bun resources exec-harness).
  expect(
    nativeExecHarnessCommand(pane, launch, {
      platform: "darwin",
      env: { KITE_NODE_EXEC_HARNESS: "1", KITE_NODE_BIN: bin },
      exists: () => true,
    }),
  ).toBeUndefined();
  expect(
    nativeExecHarnessCommand(pane, launch, {
      platform: "linux",
      env: { KITE_NODE_EXEC_HARNESS: "0", KITE_NODE_BIN: bin },
      exists: () => true,
    }),
  ).toBeUndefined();
  expect(
    nativeExecHarnessCommand(pane, launch, {
      platform: "linux",
      env: { KITE_NODE_EXEC_HARNESS: "1", KITE_NODE_BIN: bin },
      exists: () => false,
    }),
  ).toBeUndefined();

  // budgetCommand honors KITE_NODE_EXEC_HARNESS when set in process.env and falls back cleanly.
  const prevFlag = process.env.KITE_NODE_EXEC_HARNESS;
  const prevBin = process.env.KITE_NODE_BIN;
  const tmpDir = mkdtempSync(join(tmpdir(), "kite-native-exec-"));
  const fakeNode = join(tmpDir, "kite-node");
  writeFileSync(fakeNode, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  try {
    delete process.env.KITE_NODE_EXEC_HARNESS;
    expect(budgetCommand(pane, launch, { delegateScope: true }).slice(2)).toEqual([
      "resources",
      "exec-harness",
      "--pane",
      pane,
      "--delegate",
      "--",
      ...launch,
    ]);
    if (process.platform === "linux") {
      process.env.KITE_NODE_EXEC_HARNESS = "1";
      process.env.KITE_NODE_BIN = fakeNode;
      expect(budgetCommand(pane, launch, { delegateScope: true })).toEqual([
        fakeNode,
        "exec-harness",
        "--pane",
        pane,
        "--delegate",
        "--",
        ...launch,
      ]);
    }
  } finally {
    if (prevFlag === undefined) delete process.env.KITE_NODE_EXEC_HARNESS;
    else process.env.KITE_NODE_EXEC_HARNESS = prevFlag;
    if (prevBin === undefined) delete process.env.KITE_NODE_BIN;
    else process.env.KITE_NODE_BIN = prevBin;
    rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("B-8: launch-admission configure preserves concurrent locked budget reductions (parity with Rust exec-harness)", async () => {
  const gib8 = 8 * 1024 * MIB;
  const high8 = Math.floor(gib8 * 0.85);
  const gib4 = 4 * 1024 * MIB;
  const high4 = Math.floor(gib4 * 0.85);

  // 1. authoritativeBudget unit parity with Rust exec_harness::authoritative_budget
  expect(authoritativeBudget({ limit_bytes: gib4, high_bytes: high4 }, gib8, high8)).toEqual({
    limit: gib4,
    high: high4,
  });
  expect(authoritativeBudget({}, gib8, high8)).toEqual({ limit: gib8, high: high8 });
  expect(
    authoritativeBudget({ limit_bytes: MIN_CGROUP - 1, high_bytes: high4 }, gib8, high8),
  ).toEqual({
    limit: gib8,
    high: high8,
  });
  expect(authoritativeBudget({ limit_bytes: gib4, high_bytes: 0 }, gib8, high8)).toEqual({
    limit: gib8,
    high: high8,
  });

  // 2. End-to-end configure() with preferLockedBudget (admit() / exec-agent / Bun exec-harness)
  const root = mkdtempSync(join(tmpdir(), "kite-b8-configure-"));
  const savedHome = process.env.HOME;
  process.env.HOME = root;
  try {
    const manager = "/user.slice/user-1000.slice/user@1000.service";
    const cgroupRoot = join(root, "cgroup");
    const sliceDir = join(cgroupRoot, manager, "kite.slice", SLICE);
    mkdirSync(sliceDir, { recursive: true });
    writeFileSync(join(sliceDir, "memory.current"), "4096\n");
    writeFileSync(join(sliceDir, "memory.swap.max"), "0\n");

    const appliedLimits: Array<{ maximum: number; highLimit: number }> = [];
    const applyFakeSlice = async (maximum: number, highLimit: number) => {
      appliedLimits.push({ maximum, highLimit });
      writeFileSync(join(sliceDir, "memory.max"), `${maximum}\n`);
      writeFileSync(join(sliceDir, "memory.high"), `${highLimit}\n`);
      writeFileSync(join(sliceDir, "memory.swap.max"), "0\n");
    };
    const fakeOwner = {
      pane: "hc:t9",
      pid: 4242,
      start_ticks: "999001",
      registry_managed: false,
      bootstrap_pid: 4242,
      delegate_scope: true,
    };
    const fakeProc = {
      pid: 4242,
      ppid: 1,
      uid: 1000,
      started: "999001",
      name: "codex",
      ticks: 10,
      rss: 32 * MIB,
      reserved: 0,
      cgroup: `${manager}/app.slice/hc.service`,
    };
    const commonOpts = {
      cgroupRoot,
      uid: 1000,
      readProc: () => ({ started: "999001" }),
      resolveManager: async () => manager,
      prepareLimit: async () => {},
      setSlicePropertiesFast: applyFakeSlice,
      attach: async () => {},
    };

    // First launch on an empty ledger adopts the admitted 8 GiB budget.
    const first = (await configure(gib8, high8, "", false, [fakeOwner, [fakeProc]], {
      ...commonOpts,
      preferLockedBudget: true,
    })) as { effective_limit_bytes: number };
    expect(first.effective_limit_bytes).toBe(gib8);
    expect(Number(readFileSync(join(sliceDir, "memory.max"), "utf8").trim())).toBe(gib8);

    // Explicit user budget reduction (`resources configure`, preferLockedBudget=false) shrinks 8 GiB -> 4 GiB.
    const shrunk = (await configure(gib4, high4, "", false, undefined, commonOpts)) as {
      effective_limit_bytes: number;
    };
    expect(shrunk.effective_limit_bytes).toBe(gib4);
    expect(Number(readFileSync(join(sliceDir, "memory.max"), "utf8").trim())).toBe(gib4);
    expect(JSON.parse(readFileSync(join(resourceRoot(), "budget.json"), "utf8")).limit_bytes).toBe(
      gib4,
    );

    // Concurrent launch admission carrying stale pre-lock 8 GiB snapshot MUST NOT revert 4 GiB -> 8 GiB.
    appliedLimits.length = 0;
    const admitted = (await configure(gib8, high8, "", false, [fakeOwner, [fakeProc]], {
      ...commonOpts,
      preferLockedBudget: true,
    })) as { effective_limit_bytes: number };
    expect(admitted.effective_limit_bytes).toBe(gib4);
    expect(appliedLimits).toEqual([]);
    expect(Number(readFileSync(join(sliceDir, "memory.max"), "utf8").trim())).toBe(gib4);
    expect(JSON.parse(readFileSync(join(resourceRoot(), "budget.json"), "utf8")).limit_bytes).toBe(
      gib4,
    );
  } finally {
    if (savedHome === undefined) delete process.env.HOME;
    else process.env.HOME = savedHome;
    rmSync(root, { recursive: true, force: true });
  }
});
