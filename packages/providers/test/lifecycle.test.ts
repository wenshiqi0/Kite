import { afterEach, beforeEach, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { array, json, object, type SessionRecord, string } from "@kite/protocol";
import { privateDir, same, startTicks, tryLock } from "@kite/runtime";
import { writeDelegatedInteraction } from "../src/acp-state";
import {
  acceptSessionTitle,
  archiveSession,
  catalogRead,
  catalogRoot,
  catalogWrite,
  markSessionDeleted,
  noteSession,
  registryKey,
  saveCatalogUnlocked,
  sessionDeleted,
  stateDir,
} from "../src/catalog";
import { paneKey, registryPath, sessionOpen } from "../src/codex";
import { sessionDelete } from "../src/deletion";
import { harnessDirectory } from "../src/harness";
import {
  archiveReleasedCodex,
  cascadeArchivedLocalChildren,
  codexLifecycleFact,
  type HarnessLifecycle,
  type LifecycleFact,
  lifecycleAdapters,
  lifecycleReap,
  managedLifecycleFact,
  notificationFacts,
  reapOrphanedCodexOwners,
  sessionArchiveRelease,
  type WorkspaceObservation,
} from "../src/lifecycle";

let root = "",
  previousHome: string | undefined,
  previousState: string | undefined;
beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "kite-lifecycle-test-"));
  previousHome = process.env.HOME;
  previousState = process.env.KITE_HARNESS_STATE_DIR;
  process.env.HOME = root;
  process.env.KITE_HARNESS_STATE_DIR = join(root, "harnesses");
});
afterEach(() => {
  if (previousHome === undefined) delete process.env.HOME;
  else process.env.HOME = previousHome;
  if (previousState === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
  else process.env.KITE_HARNESS_STATE_DIR = previousState;
  rmSync(root, { recursive: true, force: true });
});
function record(): SessionRecord {
  const thread = crypto.randomUUID();
  return {
    id: "a".repeat(32),
    provider: "dsh",
    title: "Owned archive",
    pane_id: `kite-harness-${thread}`,
    archived: true,
    reference: { source: "kite:harness", agent: "dsh", kind: "id", value: thread },
  };
}
function owned(r: SessionRecord): LifecycleFact {
  return {
    session_id: r.id,
    pane: r.pane_id || "",
    owner: { pane: r.pane_id || "", pid: process.pid, start_ticks: startTicks(process.pid) || "0" },
    reference: r.reference,
    archived: true,
    idle: true,
    persisted: true,
    activity: "owned-activity",
    last_activity_ms: 1,
    foreground_pid: null,
  };
}
function adapter(fact: LifecycleFact, release: () => void = () => {}): HarnessLifecycle {
  return {
    snapshot: async () => fact,
    ownerLock: () => join(root, "owner.lock"),
    sharesOwner: (r, _owner, other) => same(r.reference, other.reference),
    release: async (r) => {
      release();
      return { reclaimed: true, session_id: r.id };
    },
  };
}
test("preview receipts and delayed model titles cannot rename a session twice", async () => {
  const draft = { ...record(), archived: false, title: "", automatic_title: true };
  const ref = draft.reference;
  if (!ref) throw new Error("missing fixture reference");
  await catalogWrite({ revision: 0, sessions: [draft] });
  await noteSession(draft.id, { preview: "first message", title: "first", activity: true });
  await noteSession(draft.id, { preview: "follow up", title: "second", activity: true });
  const pending = (await catalogRead()).sessions[0];
  expect(pending).toMatchObject({ title: "first", preview: "follow up", automatic_title: true });
  for (const title of [" ", "\n\t", "\u0000"]) {
    expect(await acceptSessionTitle(draft.id, ref, title)).toBe(false);
  }
  expect(await acceptSessionTitle(draft.id, { ...ref, value: crypto.randomUUID() }, "stale")).toBe(
    false,
  );
  expect(await acceptSessionTitle(draft.id, ref, "  聊天工具摘要  ")).toBe(true);
  const named = await catalogRead();
  expect(named.sessions[0]).toMatchObject({
    title: "聊天工具摘要",
    preview: "follow up",
    automatic_title: false,
    updated_ms: pending?.updated_ms,
  });
  expect(await acceptSessionTitle(draft.id, ref, "replacement")).toBe(false);
  expect((await catalogRead()).revision).toBe(named.revision);
  await noteSession(draft.id, { preview: "next question", title: "another" });
  expect((await catalogRead()).sessions[0]?.title).toBe("聊天工具摘要");
});

test("title suggestions respect explicit names, archives, deletions and early arrival", async () => {
  const recordWithRef = record();
  const ref = recordWithRef.reference;
  if (!ref) throw new Error("missing fixture reference");
  const named = { ...recordWithRef, archived: false, automatic_title: false };
  const archived = { ...recordWithRef, id: "b".repeat(32), automatic_title: true };
  const pending = { ...named, id: "c".repeat(32), title: "", automatic_title: true };
  await catalogWrite({ revision: 0, sessions: [named, archived, pending] });
  for (const id of [named.id, archived.id, "d".repeat(32)]) {
    expect(await acceptSessionTitle(id, ref, "unexpected")).toBe(false);
  }
  expect(await acceptSessionTitle(pending.id, ref, "first title")).toBe(true);
  const receipt = await noteSession(pending.id, { preview: "original prompt", title: "late" });
  expect(receipt?.record).toMatchObject({ title: "first title", preview: "original prompt" });
});

test("noteSession preserves updated_ms on history preview refresh while genuine new turns advance it monotonically", async () => {
  const olderAt = 1_790_000_000_000;
  const newerAt = 1_790_000_500_000;
  const oldSession = {
    ...record(),
    id: "1".repeat(32),
    archived: false,
    title: "Older session",
    automatic_title: false,
    preview: "original user prompt",
    created_ms: olderAt,
    updated_ms: olderAt,
  };
  const newSession = {
    ...record(),
    id: "2".repeat(32),
    archived: false,
    title: "Newer session",
    automatic_title: false,
    preview: "recent activity",
    created_ms: newerAt,
    updated_ms: newerAt,
  };
  await catalogWrite({ revision: 0, sessions: [oldSession, newSession] });

  // 1. Opening/refreshing history updates preview without inflating updated_ms to viewing time.
  const previewOnly = await noteSession(oldSession.id, {
    preview: "assistant reply observed while viewing history",
    activity: false,
  });
  expect(previewOnly?.record.preview).toBe("assistant reply observed while viewing history");
  expect(previewOnly?.record.updated_ms).toBe(olderAt);

  // Omitting activity defaults safely to preview-only (no timestamp inflation).
  const defaultSafe = await noteSession(oldSession.id, {
    preview: "another history refresh preview",
  });
  expect(defaultSafe?.record.preview).toBe("another history refresh preview");
  expect(defaultSafe?.record.updated_ms).toBe(olderAt);

  // Ordering by updated_ms must keep newer session ahead of the viewed older session.
  const afterView = (await catalogRead()).sessions;
  const viewedOld = afterView.find((s) => s.id === oldSession.id);
  const untouchedNew = afterView.find((s) => s.id === newSession.id);
  expect(Number(viewedOld?.updated_ms)).toBe(olderAt);
  expect(Number(untouchedNew?.updated_ms)).toBe(newerAt);

  // 2. Genuine new turn advances updated_ms even when preview text repeats the previous prompt.
  const repeatTurnAt = newerAt + 60_000;
  const repeatedSamePreview = await noteSession(
    oldSession.id,
    { preview: "another history refresh preview", activity: true },
    { activityMs: repeatTurnAt },
  );
  expect(repeatedSamePreview?.record.updated_ms).toBe(repeatTurnAt);

  // 3. Monotonic guard under sessions.lock: an older late activity write neither rewinds
  //    updated_ms nor replaces the newer preview with stale text (N-1 regression).
  const newerPreviewAt = repeatTurnAt + 10_000;
  const newerPreview = await noteSession(
    oldSession.id,
    { preview: "newer activity preview", activity: true },
    { activityMs: newerPreviewAt },
  );
  expect(newerPreview?.record.updated_ms).toBe(newerPreviewAt);
  expect(newerPreview?.record.preview).toBe("newer activity preview");

  const staleActivity = await noteSession(
    oldSession.id,
    { preview: "stale out-of-order preview", activity: true },
    { activityMs: olderAt },
  );
  expect(staleActivity?.record.updated_ms).toBe(newerPreviewAt);
  expect(staleActivity?.record.preview).toBe("newer activity preview");
  expect(staleActivity?.revision).toBe(newerPreview?.revision);
});

test("only archived requests can release a durable idle managed owner", async () => {
  const r = record(),
    fact = owned(r);
  await catalogWrite({ version: 1, revision: 0, sessions: [r] });
  let released = 0;
  const a = adapter(fact, () => released++);
  expect(
    await lifecycleReap(object(json({ ...fact, reason: "archived" })), "unused", { dsh: a }),
  ).toEqual({ reclaimed: true, session_id: r.id });
  expect(released).toBe(1);
  await expect(
    lifecycleReap(object(json({ ...fact, reason: "idle_timeout" })), "unused", { dsh: a }),
  ).rejects.toThrow("invalid lifecycle");
  expect(released).toBe(1);
});
test("working, unsaved, changed or shared owners are retained", async () => {
  const r = record(),
    fact = owned(r);
  await catalogWrite({ version: 1, revision: 0, sessions: [r] });
  for (const variant of [
    { ...fact, idle: false },
    { ...fact, persisted: false },
    { ...fact, activity: "changed" },
  ]) {
    const a = adapter(variant, () => {
      throw new Error("unsafe release");
    });
    expect(
      object(
        await lifecycleReap(object(json({ ...fact, reason: "archived" })), "unused", { dsh: a }),
      ).reclaimed,
    ).toBe(false);
  }
  const catalog = await catalogRead();
  await catalogWrite({
    ...catalog,
    sessions: [r, { ...r, id: "b".repeat(32), archived: false }],
  });
  expect(
    await lifecycleReap(object(json({ ...fact, reason: "archived" })), "unused", {
      dsh: adapter(fact, () => {
        throw new Error("shared owner released");
      }),
    }),
  ).toEqual({ reclaimed: false, reason: "shared_owner" });
});
test("catalog changes during the release decision are revalidated under its final lease", async () => {
  const r = record(),
    fact = owned(r);
  await catalogWrite({ version: 1, revision: 0, sessions: [r] });
  const a = adapter(fact, () => {
    throw new Error("unarchived owner released");
  });
  a.snapshot = async () => {
    const catalog = await catalogRead();
    await catalogWrite({ ...catalog, sessions: [{ ...r, archived: false }] });
    return fact;
  };
  expect(
    await lifecycleReap(object(json({ ...fact, reason: "archived" })), "unused", { dsh: a }),
  ).toEqual({ reclaimed: false, reason: "record_changed" });
});
test("Codex archives sync only for released sessions and restore the original thread", async () => {
  const path = process.env.PATH;
  const codexHome = process.env.CODEX_HOME;
  process.env.PATH = `${root}:${path || ""}`;
  process.env.CODEX_HOME = join(root, "codex-home");
  try {
    const active = privateDir(join(process.env.CODEX_HOME, "sessions"));
    const archived = privateDir(join(process.env.CODEX_HOME, "archived_sessions"));
    const makeRecord = (name: string, pane_id: string) => {
      const thread = crypto.randomUUID();
      const file = `rollout-2026-11-04T12-00-00-${thread}.jsonl`;
      writeFileSync(join(active, file), name);
      return {
        file,
        record: {
          id: name.repeat(32),
          provider: "codex",
          title: name,
          pane_id,
          archived: true,
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
        } satisfies SessionRecord,
      };
    };
    const finished = makeRecord("a", "hc:t1");
    const running = makeRecord("b", "hc:t2");
    const owned = makeRecord("c", "hc:t3");
    const shared = makeRecord("d", "hc:t4");
    const alias = { ...shared.record, id: "e".repeat(32), archived: false };
    writeFileSync(registryPath("hc:t3"), "{}");
    writeFileSync(
      join(root, "codex"),
      `#!/bin/sh
set -eu
case "$1" in
  archive) from=sessions; to=archived_sessions ;;
  unarchive) from=archived_sessions; to=sessions ;;
  *) exit 2 ;;
esac
mv "$CODEX_HOME/$from/"*"-$2.jsonl" "$CODEX_HOME/$to/"
`,
      { mode: 0o700 },
    );
    const herdr = join(root, "herdr-core");
    const writeAgent = (record: SessionRecord) => {
      const agent = {
        address: record.pane_id?.slice(3),
        agent: "codex",
        agent_session: record.reference,
      };
      writeFileSync(
        herdr,
        `#!${process.execPath}
const req=JSON.parse(await Bun.stdin.text());
console.log(JSON.stringify({jsonrpc:"2.0",id:req.id,result:{terminals:[${JSON.stringify(agent)}]}}));`,
        { mode: 0o700 },
      );
    };
    writeAgent(running.record);
    await catalogWrite({
      version: 1,
      revision: 0,
      sessions: [finished.record, running.record, owned.record, shared.record, alias],
    });

    expect(await archiveReleasedCodex(herdr)).toEqual({ archived: 1, failed: 0 });
    expect(await archiveReleasedCodex(herdr)).toEqual({ archived: 0, failed: 0 });
    expect(existsSync(join(archived, finished.file))).toBe(true);
    for (const { file } of [running, owned, shared])
      expect(existsSync(join(active, file))).toBe(true);

    const catalog = await catalogRead();
    await catalogWrite({
      ...catalog,
      sessions: catalog.sessions.map((r) =>
        r.id === finished.record.id ? { ...r, archived: false } : r,
      ),
    });
    expect(existsSync(join(active, finished.file))).toBe(true);

    const restored = await catalogRead();
    await catalogWrite({
      ...restored,
      sessions: restored.sessions.map((r) =>
        r.id === finished.record.id ? { ...r, archived: true } : r,
      ),
    });
    expect(await archiveReleasedCodex(herdr)).toEqual({ archived: 1, failed: 0 });
    writeAgent(finished.record);
    expect(await sessionOpen(finished.record.id, herdr)).toMatchObject({
      agent: { pane_id: "hc:t1", agent_session: finished.record.reference },
    });
    expect(existsSync(join(active, finished.file))).toBe(true);
    expect((await catalogRead()).sessions.find((r) => r.id === finished.record.id)).toMatchObject({
      archived: false,
      reference: finished.record.reference,
    });
  } finally {
    if (path === undefined) delete process.env.PATH;
    else process.env.PATH = path;
    if (codexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = codexHome;
  }
});
test("managed snapshots require the matching process identity and saved native context", async () => {
  const r = record(),
    thread = r.reference?.value || "",
    path = privateDir(harnessDirectory(thread));
  writeFileSync(
    join(path, "session.json"),
    JSON.stringify({
      id: r.id,
      thread,
      provider: "dsh",
      route: "fixture",
      cwd: root,
      title: r.title,
      command: ["fixture"],
      model: "fixture",
    }),
  );
  const state = {
    protocol: 2,
    status: "done",
    revision: 1,
    pid: process.pid,
    start_ticks: startTicks(process.pid),
    turn_id: "owned-turn",
  };
  writeFileSync(join(path, "state.json"), JSON.stringify(state));
  writeFileSync(join(path, "history.jsonl"), "owned history\n");
  expect((await managedLifecycleFact(r)).persisted).toBe(false);
  writeFileSync(
    join(path, "native.json"),
    JSON.stringify({ context: "x".repeat(1024 * 1024 + 16) }),
  );
  writeFileSync(join(path, "queued.json"), "[]");
  const snap = await managedLifecycleFact(r);
  expect(snap.idle && snap.persisted).toBe(true);
  writeFileSync(join(path, "queued.json"), '["pending"]');
  expect((await managedLifecycleFact(r)).idle).toBe(false);
  writeFileSync(join(path, "state.json"), JSON.stringify({ ...state, start_ticks: "invalid" }));
  await expect(managedLifecycleFact(r)).rejects.toThrow("identity changed");
});

test("sessionArchiveRelease interrupts active work, releases the owner and keeps the archived record", async () => {
  const r = { ...record(), archived: false };
  await catalogWrite({ version: 1, revision: 0, sessions: [r] });
  let running = true;
  let active = true;
  let interrupted = "";
  let released = 0;
  let terminated = 0;
  const catalog = await sessionArchiveRelease(r.id, "unused", {
    present: async () => running,
    inspect: async () =>
      active ? { state: "working", activeTurnId: "turn-1" } : { state: "idle" },
    interrupt: async (_row, turnId) => {
      interrupted = turnId;
      active = false;
    },
    lifecycle: {
      dsh: adapter(owned(r), () => {
        released++;
        running = false;
      }),
    },
    terminators: {
      dsh: {
        ownerLock: () => join(root, "owner.lock"),
        sharesOwner: (a, b) => same(a.reference, b.reference),
        terminate: async () => {
          terminated++;
          return undefined;
        },
      },
    },
    cancelTimeoutMs: 500,
  });
  expect(interrupted).toBe("turn-1");
  expect(released).toBe(1);
  expect(terminated).toBe(0);
  expect(catalog.sessions).toHaveLength(1);
  expect(catalog.sessions[0]?.archived).toBe(true);
});

test("sessionArchiveRelease force-terminates stuck owners without deleting records or killing shared owners", async () => {
  const r = { ...record(), archived: false };
  await catalogWrite({ version: 1, revision: 0, sessions: [r] });
  let terminated = 0;
  const result = await sessionArchiveRelease(r.id, "unused", {
    present: async () => true,
    inspect: async () => ({ state: "waiting_approval", activeTurnId: "stuck-turn" }),
    interrupt: async () => {},
    lifecycle: {
      dsh: adapter({ ...owned(r), idle: false }),
    },
    terminators: {
      dsh: {
        ownerLock: () => join(root, "owner.lock"),
        sharesOwner: (a, b) => same(a.reference, b.reference),
        terminate: async () => {
          terminated++;
          return undefined;
        },
      },
    },
    cancelTimeoutMs: 120,
  });
  expect(terminated).toBe(1);
  expect(result.sessions).toHaveLength(1);
  expect(result.sessions[0]?.archived).toBe(true);

  const shared = { ...r, id: "b".repeat(32), archived: false };
  await catalogWrite({ ...result, sessions: [{ ...r, archived: false }, shared] });
  const kept = await sessionArchiveRelease(r.id, "unused", {
    present: async () => true,
    inspect: async () => ({ state: "idle" }),
    lifecycle: {
      dsh: adapter(owned(r), () => {
        throw new Error("shared owner released");
      }),
    },
    terminators: {
      dsh: {
        ownerLock: () => join(root, "owner.lock"),
        sharesOwner: (a, b) => same(a.reference, b.reference),
        terminate: async () => {
          throw new Error("shared owner terminated");
        },
      },
    },
  });
  expect(kept.sessions.find((row) => row.id === r.id)?.archived).toBe(true);
  expect(kept.sessions.find((row) => row.id === shared.id)?.archived).toBe(false);
});

test("cascadeArchivedLocalChildren stops local archived or deleted parents' descendants leaves-first", async () => {
  const parent: SessionRecord = {
    id: "1".repeat(32),
    provider: "codex",
    title: "Archived local parent",
    archived: true,
    reference: null,
  };
  const child: SessionRecord = {
    id: "2".repeat(32),
    provider: "codex",
    title: "Local child",
    archived: false,
    reference: null,
    delegation: {
      parent: { machine: "test-host :10", sessionId: parent.id, provider: "codex" },
      policy: "strict",
    },
  };
  const grandchild: SessionRecord = {
    id: "3".repeat(32),
    provider: "antigravity",
    title: "Local grandchild",
    archived: false,
    reference: null,
    delegation: {
      parent: { machine: "test-host", sessionId: child.id, provider: "codex" },
      policy: "strict",
    },
  };
  const deletedParentId = "4".repeat(32);
  markSessionDeleted({
    id: deletedParentId,
    provider: "codex",
    title: "Deleted parent",
    archived: false,
    reference: null,
  });
  const orphanOfDeleted: SessionRecord = {
    id: "5".repeat(32),
    provider: "codex",
    title: "Child of deleted parent",
    archived: false,
    reference: null,
    delegation: {
      parent: { machine: "test-host", sessionId: deletedParentId },
      policy: "strict",
    },
  };
  const remoteChild: SessionRecord = {
    id: "6".repeat(32),
    provider: "codex",
    title: "Child of remote host parent",
    archived: false,
    reference: null,
    delegation: {
      parent: { machine: "other-host", sessionId: parent.id, provider: "codex" },
      policy: "strict",
    },
  };
  const activeParent: SessionRecord = {
    id: "7".repeat(32),
    provider: "codex",
    title: "Active parent",
    archived: false,
    reference: null,
  };
  const activeChild: SessionRecord = {
    id: "8".repeat(32),
    provider: "codex",
    title: "Active parent child",
    archived: false,
    reference: null,
    delegation: {
      parent: { machine: "test-host", sessionId: activeParent.id, provider: "codex" },
      policy: "strict",
    },
  };
  saveCatalogUnlocked({
    version: 1,
    revision: 0,
    now_ms: Date.now(),
    sessions: [parent, child, grandchild, orphanOfDeleted, remoteChild, activeParent, activeChild],
  });

  const released: string[] = [];
  const summary = await cascadeArchivedLocalChildren("unused", "test-host", async (id) => {
    released.push(id);
  });
  expect(summary).toEqual({ cascaded: 3, failed: 0 });
  expect(released.indexOf(grandchild.id)).toBeLessThan(released.indexOf(child.id));
  expect(released).toContain(orphanOfDeleted.id);
  expect(released).not.toContain(remoteChild.id);
  expect(released).not.toContain(activeChild.id);
});

function retiredSession() {
  const pane = "legacy:p1";
  const saved = {
    id: "f".repeat(32),
    title: "Migrating",
    provider: "codex" as const,
    archived: true,
    reference: { source: "herdr:codex", agent: "codex", kind: "id", value: crypto.randomUUID() },
    pane_id: pane,
    terminal_id: "obsolete",
    workspace_id: "legacy",
    agent_name: "old",
    runtime: { backend: "herdr_tui", handle: pane },
  };
  const file = join(stateDir(), `${registryKey(pane)}.json`);
  const owner = {
    protocol: 1,
    pane,
    pid: 999_999_999,
    start_ticks: "1",
    socket: join(root, "gone.sock"),
  };
  writeFileSync(file, JSON.stringify(owner));
  writeFileSync(
    join(catalogRoot(), "sessions.json"),
    JSON.stringify({ version: 1, revision: 5, sessions: [saved] }),
  );
  return { saved, owner, file };
}

test("maintenance detaches only a proven dead retired registration and preserves the archive", async () => {
  const { saved, owner, file } = retiredSession();
  const lock = tryLock(join(stateDir(), `${registryKey(owner.pane)}.lock`));
  expect(lock).toBeDefined();
  try {
    expect((await reapOrphanedCodexOwners("none")).pruned_registries).toBe(0);
    expect(existsSync(file)).toBe(true);
  } finally {
    lock?.();
  }
  expect((await reapOrphanedCodexOwners("none")).pruned_registries).toBe(1);
  expect(existsSync(file)).toBe(false);
  const current = await catalogRead();
  expect(current.sessions).toMatchObject([
    {
      id: saved.id,
      archived: true,
      title: saved.title,
      pane_id: "",
      terminal_id: "",
      workspace_id: "",
      agent_name: "",
      reference: { ...saved.reference, source: "kite:codex" },
    },
  ]);
  expect(current.sessions[0]?.runtime).toBeUndefined();
  await catalogWrite(current);
  expect((await reapOrphanedCodexOwners("none")).pruned_registries).toBe(0);
  expect((await catalogRead()).sessions).toEqual(current.sessions);
});

test("explicit deletion handles a stale retired owner before the next maintenance cycle", async () => {
  const { saved, file } = retiredSession();
  expect((await sessionDelete(saved.id, "none")).sessions).toEqual([]);
  expect(existsSync(file)).toBe(false);
  expect(sessionDeleted(saved)).toBe(true);
  expect((await sessionDelete(saved.id, "none")).sessions).toEqual([]);
});

test("retired registration cleanup rechecks a replaced owner after waiting for its lock", async () => {
  const { saved, owner, file } = retiredSession();
  const release = tryLock(join(stateDir(), `${registryKey(owner.pane)}.lock`));
  if (!release) throw new Error("fixture failed to acquire owner lock");
  const pending = sessionDelete(saved.id, "none");
  try {
    await Bun.sleep(40);
    writeFileSync(
      file,
      JSON.stringify({ ...owner, pid: process.pid, start_ticks: startTicks(process.pid) }),
    );
  } finally {
    release();
  }
  await expect(pending).rejects.toThrow("release the original backend owner");
  expect((await catalogRead()).sessions[0]?.pane_id).toBe(owner.pane);
  expect(existsSync(file)).toBe(true);
});

test("a closed Unix socket permits cleanup but a broken registration symlink stays fenced", async () => {
  const { saved, owner, file } = retiredSession();
  const socket = join(root, "old.sock");
  const server = createServer();
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(socket, resolve);
  });
  try {
    chmodSync(socket, 0o600);
    renameSync(socket, owner.socket);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
  expect(lstatSync(owner.socket).isSocket()).toBe(true);
  expect((await reapOrphanedCodexOwners("none")).pruned_registries).toBe(1);
  expect(existsSync(file)).toBe(false);
  expect(lstatSync(owner.socket).isSocket()).toBe(true);
  symlinkSync(join(root, "missing-registration"), file);
  await expect(sessionDelete(saved.id, "none")).rejects.toThrow("registration");
  expect(lstatSync(file).isSymbolicLink()).toBe(true);
  expect((await catalogRead()).sessions[0]?.pane_id).toBe(owner.pane);
});

test("live, listening and unverifiable retired owners fence both opening and deletion", async () => {
  const { saved, owner, file } = retiredSession();
  const socket = join(root, "live.sock");
  const server = createServer((client) => client.end());
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(socket, resolve);
  });
  try {
    chmodSync(socket, 0o600);
    const other = join(root, "other.sock");
    writeFileSync(other, "not a socket");
    for (const registration of [
      { ...owner, pid: process.pid, start_ticks: startTicks(process.pid) },
      { ...owner, socket },
      { ...owner, socket: other },
      { ...owner, pane: "w1:p99" },
      { ...owner, start_ticks: "" },
      { ...owner, protocol: 99 },
      {},
    ]) {
      const json = JSON.stringify(registration);
      writeFileSync(file, json);
      expect((await reapOrphanedCodexOwners("none")).pruned_registries).toBe(0);
      await expect(sessionOpen(saved.id, "none")).rejects.toThrow(/owner|registration/);
      await expect(sessionDelete(saved.id, "none")).rejects.toThrow(/owner|registration/);
      expect(readFileSync(file, "utf8")).toBe(json);
      expect((await catalogRead()).sessions[0]?.pane_id).toBe(owner.pane);
      expect(sessionDeleted(saved)).toBe(false);
    }
    expect(readFileSync(other, "utf8")).toBe("not a socket");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

test("reapOrphanedCodexOwners prunes dead v1 registries and broken socket symlinks while preserving malformed files", async () => {
  const dir = stateDir();
  const runtimeDir = privateDir(join(root, "runtime-kite"));
  const deadPane = "hc:t99";
  const deadSock = join(runtimeDir, `codex-${paneKey(deadPane)}.sock`);
  symlinkSync(join(root, "missing-target.sock"), deadSock);
  writeFileSync(
    registryPath(deadPane),
    JSON.stringify({
      protocol: 1,
      pane: deadPane,
      socket: deadSock,
      pid: 999_999_999,
      start_ticks: "1",
    }),
  );
  const danglingSock = join(runtimeDir, `codex-${"a".repeat(20)}.sock`);
  symlinkSync(join(root, "gone.sock"), danglingSock);
  const unknownFile = join(dir, "keep-unknown.json");
  writeFileSync(unknownFile, "{}");

  const summary = await reapOrphanedCodexOwners("unused", runtimeDir);
  expect(summary.failed).toBe(0);
  expect(summary.pruned_registries).toBe(2);
  expect(existsSync(registryPath(deadPane))).toBe(false);
  expect(() => lstatSync(deadSock)).toThrow();
  expect(() => lstatSync(danglingSock)).toThrow();
  expect(existsSync(unknownFile)).toBe(true);
});

test("codexLifecycleFact handles pane_not_found, empty archived subtasks, and owned subagents", async () => {
  const codexHome = process.env.CODEX_HOME;
  process.env.CODEX_HOME = join(root, "codex-home");
  const sessionsDir = privateDir(join(process.env.CODEX_HOME, "sessions"));
  const pane = "hc:t5S";
  const socket = join(privateDir(join(root, "sock")), `codex-${paneKey(pane)}.sock`);
  const parentThread = crypto.randomUUID();
  const subagentThread = crypto.randomUUID();
  writeFileSync(join(sessionsDir, `rollout-2026-12-02-${parentThread}.jsonl`), '{"ok":true}\n');
  writeFileSync(join(sessionsDir, `rollout-2026-12-02-${subagentThread}.jsonl`), '{"ok":true}\n');

  let loadedThreads: string[] = [];
  let threadStatuses: Record<string, string> = {};
  const fakeArgs = [
    process.execPath,
    "-e",
    `
const socket = ${JSON.stringify(socket)};
process.umask(0o077);
const server = Bun.serve({
  unix: socket,
  fetch(req, srv) {
    if (srv.upgrade(req)) return;
    return new Response("ok");
  },
  websocket: {
    message(ws, raw) {
      const msg = JSON.parse(String(raw));
      if (!msg.id) return;
      const state = JSON.parse(require("node:fs").readFileSync(${JSON.stringify(join(root, "rpc-state.json"))}, "utf8"));
      if (msg.method === "initialize") return ws.send(JSON.stringify({ id: msg.id, result: {} }));
      if (msg.method === "thread/loaded/list") return ws.send(JSON.stringify({ id: msg.id, result: { data: state.loaded } }));
      if (msg.method === "thread/read") {
        const tid = msg.params.threadId;
        const sub = (state.subagents || []).find((s) => s.id === tid);
        return ws.send(JSON.stringify({ id: msg.id, result: { thread: { id: tid, ...(sub ? { parentThreadId: sub.parentThreadId, source: sub.source } : {}), status: { type: state.statuses[tid] || "idle" } } } }));
      }
      if (msg.method === "thread/list") {
        return ws.send(JSON.stringify({ id: msg.id, result: { data: state.subagents, nextCursor: null } }));
      }
      ws.send(JSON.stringify({ id: msg.id, result: {} }));
    },
  },
});
require("node:fs").chmodSync(socket, 0o600);
setInterval(() => {}, 1000);
`,
    "app-server",
    `unix://${socket}`,
  ];
  const statePath = join(root, "rpc-state.json");
  const writeRpcState = () =>
    writeFileSync(
      statePath,
      JSON.stringify({
        loaded: loadedThreads,
        statuses: threadStatuses,
        subagents: [
          {
            id: subagentThread,
            parentThreadId: parentThread,
            status: { type: "idle" },
            source: { subAgent: { thread_spawn: { parent_thread_id: parentThread } } },
          },
        ],
      }),
    );
  writeRpcState();

  const child = Bun.spawn(fakeArgs, { stdout: "ignore", stderr: "ignore" });
  const herdr = join(root, "herdr-missing-pane");
  writeFileSync(
    herdr,
    `#!/bin/sh
read -r req
case "$req" in
  *pane.process_info*) printf '%s\\n' '{"id":"kite-backend","error":{"code":"pane_not_found","message":"pane not found"}}' ;;
  *) printf '%s\\n' '{"id":"kite-backend","result":{"agents":[]}}' ;;
esac
`,
    { mode: 0o700 },
  );
  try {
    for (let i = 0; i < 40 && !existsSync(socket); i++) await Bun.sleep(50);
    expect(existsSync(socket)).toBe(true);
    const ticks = startTicks(child.pid);
    expect(ticks).toBeTruthy();
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        socket,
        pid: child.pid,
        start_ticks: ticks,
        last_open_ms: 1000,
      }),
    );

    // Case 1: Empty/failed archived subtask (reference=null, loaded=[]) with missing Herdr pane
    const emptySubtask: SessionRecord = {
      id: "9".repeat(32),
      provider: "codex",
      title: "Failed subtask",
      pane_id: pane,
      archived: true,
      reference: null,
    };
    const emptyFact = await codexLifecycleFact(emptySubtask, herdr, []);
    expect(emptyFact.idle).toBe(true);
    expect(emptyFact.persisted).toBe(true);

    // Core still lists the shell after the foreground program has exited.
    // A shell is idle only with confirmed process information.
    const hc = join(root, "herdr-core");
    const corePane = "hc:t9";
    writeFileSync(
      registryPath(corePane),
      JSON.stringify({
        protocol: 1,
        pane: corePane,
        socket,
        pid: child.pid,
        start_ticks: ticks,
        last_open_ms: 1000,
      }),
    );
    const coreRecord = { ...emptySubtask, pane_id: corePane };
    const shellRows = [{ pane_id: corePane, agent: null, launch_pending: false }];
    for (const known of [true, false]) {
      const info = {
        state: "live",
        pid: 23,
        ...(known ? { foreground: { name: "sh", pid: 23 } } : {}),
      };
      writeFileSync(hc, `#!/bin/sh\necho '${JSON.stringify(info)}'\n`, { mode: 0o700 });
      const snap = await codexLifecycleFact(coreRecord, hc, shellRows);
      expect(snap.idle).toBe(known);
      expect(snap.foreground_pid).toBeNull();
    }

    // Case 2: Archived parent with owned native subagent loaded & idle
    loadedThreads = [parentThread, subagentThread];
    threadStatuses = { [parentThread]: "idle", [subagentThread]: "idle" };
    writeRpcState();
    const withSubagent: SessionRecord = {
      id: "a".repeat(32),
      provider: "codex",
      title: "Parent with subagent",
      pane_id: pane,
      archived: true,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: parentThread },
    };
    const subFact = await codexLifecycleFact(withSubagent, herdr, []);
    expect(subFact.idle).toBe(true);
    expect(subFact.persisted).toBe(true);

    // Case 3: Active subagent keeps owner retained (idle=false)
    threadStatuses = { [parentThread]: "idle", [subagentThread]: "active" };
    writeRpcState();
    const activeSubFact = await codexLifecycleFact(withSubagent, herdr, []);
    expect(activeSubFact.idle).toBe(false);
  } finally {
    child.kill();
    await child.exited;
    if (codexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = codexHome;
  }
});

test("Claude accepts the first valid title in a batch across ai-title and custom-title", async () => {
  const previous = process.env.CLAUDE_CONFIG_DIR;
  process.env.CLAUDE_CONFIG_DIR = join(root, "claude-titles");
  try {
    const dir = privateDir(join(process.env.CLAUDE_CONFIG_DIR, "projects", "demo"));
    const ai = (aiTitle: unknown) => ({ type: "ai-title", aiTitle });
    const custom = (customTitle: unknown) => ({ type: "custom-title", customTitle });
    const long = "x".repeat(49);
    const large = { type: "user", message: { content: "x".repeat(1024 * 1024) } };
    const oversized = { type: "user", message: { content: "x".repeat(3 * 1024 * 1024) } };
    const batches: Array<{ rows: unknown[]; expected: string }> = [
      { rows: [ai("First"), ai("Second")], expected: "First" },
      { rows: [ai("First"), ai(long)], expected: "First" },
      { rows: [ai("First"), custom("Second")], expected: "First" },
      { rows: [custom("First"), ai("Second"), custom(long)], expected: "First" },
      {
        rows: [
          custom(" "),
          ai(42),
          ai("two\nlines"),
          custom(long),
          ai(" First "),
          custom("Second"),
        ],
        expected: "two lines",
      },
      { rows: [ai(long), custom("bad\u2028title"), custom("First")], expected: "x".repeat(48) },
      { rows: [custom(" "), ai("\t\u2028"), custom("bad\u2028title")], expected: "bad title" },
      { rows: [ai("First"), large, custom("Second")], expected: "First" },
      { rows: [ai("First"), large], expected: "First" },
      { rows: [ai("  "), oversized, custom("First"), large, ai("Second")], expected: "First" },
    ];
    const records = batches.map((batch, index): SessionRecord => {
      const path = join(dir, `${index}.jsonl`);
      writeFileSync(path, `${batch.rows.map((row) => JSON.stringify(row)).join("\n")}\n`);
      return {
        id: (index + 1).toString(16).padStart(32, "0"),
        provider: "claude",
        title: "provisional",
        automatic_title: true,
        reference: { source: "kite:claude", agent: "claude", kind: "path", value: path },
      };
    });
    await catalogWrite({ revision: 0, sessions: records });
    for (const record of records) {
      await notificationFacts("none", true, {
        records: [record],
        agents: [],
        history: {},
        historyTarget: record.id,
      });
    }
    const saved = await catalogRead();
    expect(saved.sessions).toHaveLength(batches.length);
    for (const [index, record] of saved.sessions.entries())
      expect(record).toMatchObject({ title: batches[index]?.expected, automatic_title: false });
  } finally {
    if (previous === undefined) delete process.env.CLAUDE_CONFIG_DIR;
    else process.env.CLAUDE_CONFIG_DIR = previous;
  }
});

test("notificationFacts covers codex, antigravity, ply, dsh, and claude with accurate terminal/approval/question facts", async () => {
  const prevCodexHome = process.env.CODEX_HOME;
  const prevClaudeDir = process.env.CLAUDE_CONFIG_DIR;
  process.env.CODEX_HOME = join(root, "codex-home");
  process.env.CLAUDE_CONFIG_DIR = join(root, "claude-home");

  const servers: ReturnType<typeof createServer>[] = [];
  const listenSocket = (sockPath: string) =>
    new Promise<void>((resolve, reject) => {
      const server = createServer();
      server.once("error", reject);
      server.listen(sockPath, () => {
        servers.push(server);
        resolve();
      });
    });

  try {
    // 1) Managed harness providers: antigravity (failed turn!), ply (ask_question!), dsh (blocked approval!)
    const agyThread = crypto.randomUUID();
    const plyThread = crypto.randomUUID();
    const dshThread = crypto.randomUUID();

    const setupManaged = async (
      provider: "antigravity" | "ply" | "dsh",
      id: string,
      thread: string,
      status: string,
      turnId: string,
      historyLines: unknown[],
    ): Promise<SessionRecord> => {
      const dir = privateDir(harnessDirectory(thread));
      writeFileSync(
        join(dir, "session.json"),
        JSON.stringify({
          id,
          thread,
          provider,
          route: "fixture",
          cwd: root,
          title: `${provider} session`,
          command: ["fixture"],
          model: "fixture",
        }),
      );
      writeFileSync(
        join(dir, "state.json"),
        JSON.stringify({
          protocol: 2,
          status,
          revision: 3,
          pid: process.pid,
          start_ticks: startTicks(process.pid),
          turn_id: turnId,
        }),
      );
      writeFileSync(
        join(dir, "history.jsonl"),
        `${historyLines.map((line) => JSON.stringify(line)).join("\n")}\n`,
      );
      await listenSocket(join(dir, "owner.sock"));
      return {
        id,
        provider,
        title: `${provider} session`,
        pane_id: `kite-harness-${thread}`,
        terminal_id: `kite-harness-${thread}`,
        archived: false,
        reference: { source: "kite:harness", agent: provider, kind: "id", value: thread },
      };
    };

    // antigravity failed turn: owner.ts writes failed:true with no error field; questionRecords must not mask it as completed!
    const agyRecord = await setupManaged(
      "antigravity",
      "1".repeat(32),
      agyThread,
      "failed",
      "turn-agy-fail",
      [
        {
          id: "turn-agy-fail:task_complete",
          type: "event_msg",
          payload: { type: "task_complete", turn_id: "turn-agy-fail", failed: true },
        },
      ],
    );

    // ply session with unanswered Run ask_question + completed turn
    const plyRecord = await setupManaged(
      "ply",
      "2".repeat(32),
      plyThread,
      "done",
      "turn-ply-done",
      [
        {
          id: "turn-ply-done:q1",
          type: "response_item",
          payload: {
            type: "function_call",
            call_id: "turn-ply-done:q1",
            name: "Run ask_question",
            arguments: JSON.stringify({
              questions: [{ question: "Ship to staging?", options: ["Yes", "No"] }],
            }),
          },
        },
        {
          id: "turn-ply-done:task_complete",
          type: "event_msg",
          payload: { type: "task_complete", turn_id: "turn-ply-done", failed: false },
        },
      ],
    );

    // dsh session blocked on approval
    const dshRecord = await setupManaged(
      "dsh",
      "3".repeat(32),
      dshThread,
      "blocked",
      "turn-dsh-1",
      [],
    );
    writeDelegatedInteraction(dshRecord, {
      kind: "approval",
      id: "dsh-req-1",
      turnId: "turn-dsh-1",
      command: "cargo test",
      cwd: root,
    });

    // 2) Codex session with async question + rollout under CODEX_HOME/sessions
    const codexThreadId = crypto.randomUUID();
    const codexSessionsDir = privateDir(join(process.env.CODEX_HOME, "sessions"));
    writeFileSync(
      join(codexSessionsDir, `rollout-2026-12-08-${codexThreadId}.jsonl`),
      `${[
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "function_call",
            call_id: "codex-q1",
            name: "request_user_input_async",
            arguments: JSON.stringify({ questions: [{ title: "Pick branch?" }] }),
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "function_call_output",
            call_id: "codex-q1",
            output: JSON.stringify({ accepted: true }),
          },
        }),
      ].join("\n")}\n`,
    );
    const codexRecord: SessionRecord = {
      id: "4".repeat(32),
      provider: "codex",
      title: "Codex session",
      pane_id: "hc:t1",
      terminal_id: "term-codex",
      archived: false,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: codexThreadId },
    };

    // 3) Claude session with unanswered AskUserQuestion in Claude JSONL
    const claudeThreadId = crypto.randomUUID();
    const claudeProjectDir = privateDir(join(process.env.CLAUDE_CONFIG_DIR, "projects", "demo"));
    const claudeFile = join(claudeProjectDir, `${claudeThreadId}.jsonl`);
    writeFileSync(
      claudeFile,
      `{"type":"ai-title","aiTitle":"选择部署环境"}\n${JSON.stringify({
        type: "assistant",
        message: {
          content: [
            {
              type: "tool_use",
              id: "toolu_ask_1",
              name: "AskUserQuestion",
              input: {
                questions: [
                  {
                    question: "Which target environment?",
                    options: [{ label: "STG" }, { label: "PRD" }],
                  },
                ],
              },
            },
          ],
        },
      })}\n`,
    );
    const claudeRecord: SessionRecord = {
      id: "5".repeat(32),
      provider: "claude",
      title: "Claude session",
      automatic_title: true,
      pane_id: "hc:t2",
      terminal_id: "term-claude",
      archived: false,
      reference: { source: "kite:claude", agent: "claude", kind: "path", value: claudeFile },
    };

    // Draft session with empty terminal_id must not falsely match an agent
    const emptyDraft: SessionRecord = {
      id: "6".repeat(32),
      provider: "claude",
      title: "Unbound draft",
      terminal_id: "",
      archived: false,
      reference: null,
    };

    await catalogWrite({
      version: 1,
      revision: 0,
      sessions: [agyRecord, plyRecord, dshRecord, codexRecord, claudeRecord, emptyDraft],
    });

    const herdr = join(root, "herdr-core");
    const herdrAgents = [
      {
        agent: "codex",
        terminal_id: "term-codex",
        pane_id: "hc:t1",
        agent_status: "working",
        state_change_seq: 7,
        agent_session: codexRecord.reference,
      },
      {
        agent: "claude",
        terminal_id: "term-claude",
        pane_id: "hc:t2",
        agent_status: "blocked",
        state_change_seq: 9,
        agent_session: claudeRecord.reference,
      },
      {
        agent: "codex",
        terminal_id: "",
        pane_id: "hc:t3",
        agent_status: "working",
        state_change_seq: 1,
        agent_session: null,
      },
    ];
    const terminals = herdrAgents.map((agent, i) => ({ ...agent, address: `t${i + 1}` }));
    writeFileSync(
      herdr,
      `#!${process.execPath}
const req=JSON.parse(await Bun.stdin.text());
console.log(JSON.stringify({jsonrpc:"2.0",id:req.id,result:{terminals:${JSON.stringify(terminals)}}}));`,
      { mode: 0o700 },
    );
    const out = object(await notificationFacts(herdr));
    const facts = array(out.facts).map(object);
    const byId = new Map(facts.map((f) => [string(f.session_id), f]));

    // antigravity: authoritative failed:true preserved in controls
    const agyFact = byId.get(agyRecord.id);
    expect(agyFact).toBeDefined();
    expect(agyFact?.lifecycle).toBe(true);
    expect(string(agyFact?.controls)).toContain('"turn_id":"turn-agy-fail"');
    expect(string(agyFact?.controls)).toContain('"failed":true');

    // ply: Run ask_question retained AND completed terminal preserved
    const plyFact = byId.get(plyRecord.id);
    expect(plyFact).toBeDefined();
    expect(string(plyFact?.controls)).toContain("Run ask_question");
    expect(string(plyFact?.controls)).toContain('"failed":false');

    // dsh: blocked with approval interaction
    const dshFact = byId.get(dshRecord.id);
    expect(dshFact).toBeDefined();
    expect(dshFact?.status).toBe("blocked");
    expect(object(dshFact?.interaction)).toMatchObject({
      kind: "approval",
      id: "dsh-req-1",
      command: "cargo test",
    });

    // codex: async question preserved in controls
    const codexFact = byId.get(codexRecord.id);
    expect(codexFact).toBeDefined();
    expect(codexFact?.lifecycle).toBe(true);
    expect(string(codexFact?.controls)).toContain("request_user_input_async");

    // claude: unanswered AskUserQuestion surfaced as question + interaction
    const claudeFact = byId.get(claudeRecord.id);
    expect(claudeFact).toBeDefined();
    expect(claudeFact?.lifecycle).toBe(false);
    expect(claudeFact?.status).toBe("question");
    expect(object(claudeFact?.interaction)).toMatchObject({
      kind: "question",
      id: "toolu_ask_1",
      question: "Which target environment?",
    });
    expect(string(claudeFact?.controls)).toContain("ask_question");
    expect((await catalogRead()).sessions.find((row) => row.id === claudeRecord.id)).toMatchObject({
      title: "选择部署环境",
      automatic_title: false,
    });

    // Draft with empty terminal_id was NOT falsely matched
    expect(byId.has(emptyDraft.id)).toBe(false);

    // Once Claude receives tool_result for AskUserQuestion, pending question clears cleanly
    writeFileSync(
      claudeFile,
      `${JSON.stringify({
        type: "assistant",
        message: {
          content: [
            {
              type: "tool_use",
              id: "toolu_ask_1",
              name: "AskUserQuestion",
              input: { questions: [{ question: "Which target environment?" }] },
            },
          ],
        },
      })}\n${JSON.stringify({
        type: "user",
        message: {
          content: [{ type: "tool_result", tool_use_id: "toolu_ask_1", content: "STG" }],
        },
      })}\n`,
    );
    const afterReply = array(object(await notificationFacts(herdr)).facts)
      .map(object)
      .find((f) => f.session_id === claudeRecord.id);
    expect(afterReply?.interaction).toBeUndefined();
    expect(afterReply?.controls).toBe("");
    expect(afterReply?.status).toBe("blocked");

    // Delegated worker questions and terminal events stay on the parent path.
    // A pending approval also belongs to the direct parent.
    const parent = { machine: "other", sessionId: "parent" };
    const children = [agyRecord, plyRecord, dshRecord].map((r) => ({
      ...r,
      delegation: { parent, policy: "human_in_the_loop" as const },
    }));
    // The gateway assigns lineage. Ordinary client catalog writes cannot.
    saveCatalogUnlocked({ ...(await catalogRead()), sessions: children });
    const journal = array(object(await notificationFacts(herdr)).facts).map(object);
    expect(journal).toEqual([]);
    const sessions = array(object(await notificationFacts(herdr, true)).facts).map(object);
    expect(sessions.length).toBe(3);
    expect(object(sessions.find((f) => f.session_id === dshRecord.id)?.interaction).kind).toBe(
      "approval",
    );
    expect(sessions.find((f) => f.session_id === plyRecord.id)?.controls).toContain(
      "Run ask_question",
    );
  } finally {
    for (const s of servers) s.close();
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
    if (prevClaudeDir === undefined) delete process.env.CLAUDE_CONFIG_DIR;
    else process.env.CLAUDE_CONFIG_DIR = prevClaudeDir;
  }
});

test("managedLifecycleFact enforces Pi restorable persistence semantics matching Antigravity", async () => {
  expect(lifecycleAdapters("unused").pi).toBeDefined();
  const thread = crypto.randomUUID();
  const dir = privateDir(harnessDirectory(thread));
  const record: SessionRecord = {
    id: "d".repeat(32),
    provider: "pi",
    title: "Pi session",
    cwd: root,
    pane_id: `kite-harness-${thread}`,
    reference: { source: "kite:harness", agent: "pi", kind: "id", value: thread },
  };
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: record.id,
      thread,
      provider: "pi",
      route: "",
      cwd: root,
      title: record.title,
      command: ["/usr/bin/pi", "--mode", "rpc"],
      model: "",
    }),
  );
  const ticks = startTicks(process.pid);
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "idle",
      revision: 1,
      pid: process.pid,
      start_ticks: ticks,
    }),
  );
  // Empty idle Pi session without history.jsonl is safe to release.
  expect((await managedLifecycleFact(record)).persisted).toBe(true);

  // Once history.jsonl exists, Pi requires native.json restorable === true.
  writeFileSync(
    join(dir, "history.jsonl"),
    '{"id":"1","type":"event_msg","payload":{"type":"task_started"}}\n',
  );
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "done",
      revision: 2,
      pid: process.pid,
      start_ticks: ticks,
    }),
  );
  writeFileSync(
    join(dir, "native.json"),
    JSON.stringify({
      sessionId: "pi-1",
      hasHistory: false,
      restorable: false,
      toolPermission: "turbo",
    }),
  );
  expect((await managedLifecycleFact(record)).persisted).toBe(false);

  writeFileSync(
    join(dir, "native.json"),
    JSON.stringify({
      sessionId: "pi-1",
      sessionFile: join(dir, "pi-sessions", "pi-1.jsonl"),
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    }),
  );
  expect((await managedLifecycleFact(record)).persisted).toBe(true);
});

test("managedLifecycleFact enforces explicit native_created/native_delivered markers for Antigravity reclaim and fails closed on lost native.json", async () => {
  const thread = crypto.randomUUID();
  const dir = privateDir(harnessDirectory(thread));
  const agyRecord: SessionRecord = {
    id: "e".repeat(32),
    provider: "antigravity",
    title: "Never-booted Antigravity session",
    cwd: root,
    pane_id: `kite-harness-${thread}`,
    archived: true,
    reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
  };
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: agyRecord.id,
      thread,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: agyRecord.title,
      command: ["/usr/bin/agy", "acp"],
      model: "",
    }),
  );
  const ticks = startTicks(process.pid);
  writeFileSync(
    join(dir, "history.jsonl"),
    '{"id":"t1:task_started","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}\n{"id":"t1:task_aborted","type":"event_msg","payload":{"type":"task_aborted","turn_id":"t1","failed":false}}\n',
  );

  const writeState = (extra: Record<string, unknown>) =>
    writeFileSync(
      join(dir, "state.json"),
      JSON.stringify({
        protocol: 2,
        revision: 2,
        pid: process.pid,
        start_ticks: ticks,
        turn_id: "t1",
        ...extra,
      }),
    );

  // 1. Never-booted Antigravity (native_created: false, native_delivered: false, no native.json) is reclaimable.
  for (const variant of [
    { status: "cancelled", last_turn_status: "interrupted" },
    { status: "failed", last_turn_status: "failed" },
    { status: "idle", last_turn_status: "interrupted" },
    { status: "idle", last_turn_status: "failed" },
  ]) {
    writeState({ ...variant, native_created: false, native_delivered: false });
    const fact = await managedLifecycleFact(agyRecord);
    expect(fact.idle).toBe(true);
    expect(fact.persisted).toBe(true);
  }

  // 2. Older/recovered state.json missing explicit native_created/native_delivered markers fails closed.
  writeState({ status: "cancelled", last_turn_status: "interrupted" });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);

  // 2b. Round 5 P1-1: v0.2.52 state.json (no native flags) + completed Turn 1 in history.jsonl + missing native.json MUST fail closed!
  const originalHistory = readFileSync(join(dir, "history.jsonl"), "utf8");
  writeFileSync(
    join(dir, "history.jsonl"),
    `${[
      '{"id":"t0:task_started","type":"event_msg","payload":{"type":"task_started","turn_id":"t0"}}',
      '{"id":"t0:task_complete","type":"event_msg","payload":{"type":"task_complete","turn_id":"t0","failed":false}}',
      '{"id":"t1:task_started","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}',
      '{"id":"t1:task_aborted","type":"event_msg","payload":{"type":"task_aborted","turn_id":"t1","failed":false}}',
    ].join("\n")}\n`,
  );
  writeState({ status: "cancelled" });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);
  writeState({ status: "cancelled", native_created: false, native_delivered: false });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);
  // Genuine legacy_migration_pending session (protocol-1 history, not yet delivered) remains reclaimable.
  writeState({
    status: "idle",
    native_created: false,
    native_delivered: false,
    legacy_migration_pending: true,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(true);
  writeFileSync(join(dir, "history.jsonl"), originalHistory);

  // 3. P1-2: Lost native.json after Turn 1 delivered (native_created: true, native_delivered: true) fails closed even if Turn 2 was cancelled.
  writeState({
    status: "cancelled",
    last_turn_status: "interrupted",
    native_created: true,
    native_delivered: true,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);

  // Also fails closed when native_created: true & native_delivered: false but native.json was deleted.
  writeState({
    status: "cancelled",
    last_turn_status: "interrupted",
    native_created: true,
    native_delivered: false,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);

  // 4. Non-empty queued.json still blocks reclaim.
  writeState({
    status: "cancelled",
    last_turn_status: "interrupted",
    native_created: false,
    native_delivered: false,
  });
  writeFileSync(join(dir, "queued.json"), '["pending"]');
  const withQueue = await managedLifecycleFact(agyRecord);
  expect(withQueue.idle).toBe(false);
  expect(withQueue.persisted).toBe(false);
  writeFileSync(join(dir, "queued.json"), "[]");

  // 5. Completed turns without native.json remain non-persisted (fail closed).
  writeState({
    status: "done",
    last_turn_status: "completed",
    native_created: false,
    native_delivered: false,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);
  writeState({
    status: "idle",
    last_turn_status: "completed",
    native_created: false,
    native_delivered: false,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);

  // 6. Fast-start cancelled Turn 1 before delivery + background boot writes empty native.json (hasHistory: false, restorable: false):
  // still reclaimable while native_delivered === false, but NOT once native_delivered === true!
  writeFileSync(
    join(dir, "native.json"),
    JSON.stringify({
      sessionId: crypto.randomUUID(),
      hasHistory: false,
      restorable: false,
      toolPermission: "turbo",
    }),
  );
  writeState({
    status: "cancelled",
    last_turn_status: "interrupted",
    native_created: true,
    native_delivered: false,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(true);

  writeState({
    status: "cancelled",
    last_turn_status: "interrupted",
    native_created: true,
    native_delivered: true,
  });
  expect((await managedLifecycleFact(agyRecord)).persisted).toBe(false);

  // 7. Pi/DSH remain strictly untouched (no Antigravity exception when native.json is absent with history).
  const piThread = crypto.randomUUID();
  const piDir = privateDir(harnessDirectory(piThread));
  const piRecord: SessionRecord = {
    id: "f".repeat(32),
    provider: "pi",
    title: "Pi never-booted",
    cwd: root,
    pane_id: `kite-harness-${piThread}`,
    archived: true,
    reference: { source: "kite:harness", agent: "pi", kind: "id", value: piThread },
  };
  writeFileSync(
    join(piDir, "session.json"),
    JSON.stringify({
      id: piRecord.id,
      thread: piThread,
      provider: "pi",
      route: "",
      cwd: root,
      title: piRecord.title,
      command: ["/usr/bin/pi", "--mode", "rpc"],
      model: "",
    }),
  );
  writeFileSync(
    join(piDir, "history.jsonl"),
    '{"id":"1","type":"event_msg","payload":{"type":"task_started"}}\n',
  );
  writeFileSync(
    join(piDir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "cancelled",
      last_turn_status: "interrupted",
      revision: 2,
      pid: process.pid,
      start_ticks: ticks,
      native_created: false,
      native_delivered: false,
    }),
  );
  expect((await managedLifecycleFact(piRecord)).persisted).toBe(false);
});

test("codexLifecycleFact handles direct, wrapped, path-named Codex, idle shell, and unrelated foreground", async () => {
  const thread = "88888888-9999-4aaa-8bbb-cccccccccccc";
  const pane = "hc:t6";
  const socket = join(root, "codex-direct-lc.sock");
  let remoteStatus = "active";
  const server = Bun.serve({
    unix: socket,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (!msg.id) return;
        if (msg.method === "initialize") {
          ws.send(JSON.stringify({ id: msg.id, result: { userAgent: "fake-codex" } }));
        } else if (msg.method === "thread/loaded/list") {
          ws.send(JSON.stringify({ id: msg.id, result: { data: [thread] } }));
        } else if (msg.method === "thread/read") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { thread: { id: thread, status: { type: remoteStatus } } },
            }),
          );
        } else if (msg.method === "thread/list") {
          ws.send(JSON.stringify({ id: msg.id, result: { data: [], nextCursor: null } }));
        } else {
          ws.send(JSON.stringify({ id: msg.id, result: {} }));
        }
      },
    },
  });
  chmodSync(socket, 0o600);
  const ownerProc = Bun.spawn(
    [process.execPath, "-e", "setInterval(() => {}, 1000)", "app-server", `unix://${socket}`],
    { stdout: "ignore", stderr: "ignore" },
  );
  const tuiProc = Bun.spawn(
    [
      process.execPath,
      "-e",
      "setInterval(() => {}, 1000)",
      "--remote",
      `unix://${socket}`,
      "resume",
      thread,
    ],
    { stdout: "ignore", stderr: "ignore" },
  );
  const lcDir = join(root, "direct-lc-bin");
  mkdirSync(lcDir, { recursive: true });
  const fakeHc = join(lcDir, "herdr-core");
  const modeFile = join(root, "direct-lc-mode.json");
  const writeMode = (mode: {
    fgName: string;
    fgArgv: string[];
    agentStatus?: string;
    includeAgentLabel?: boolean;
  }) => writeFileSync(modeFile, JSON.stringify(mode));
  writeFileSync(
    fakeHc,
    `#!${process.execPath}
import { readFileSync } from "node:fs";
const args = process.argv.slice(2);
if (args[0] === "--version") { console.log("hc 0.1.23"); process.exit(0); }
const mode = JSON.parse(readFileSync(${JSON.stringify(modeFile)}, "utf8"));
const terminal = {
  address: "t6",
  name: "direct-codex",
  state: "live",
  turn: 2,
  pid: ${tuiProc.pid},
  ...(mode.agentStatus ? { agent_status: mode.agentStatus } : {}),
  labels: mode.includeAgentLabel === false ? {} : { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
  foreground: { pid: ${tuiProc.pid}, pgid: ${tuiProc.pid}, name: mode.fgName, argv: mode.fgArgv }
};
if (args[0] === "ls") {
  console.log(JSON.stringify({ hidden_finished: 0, terminals: [terminal] }));
  process.exit(0);
}
if (args[0] === "get") {
  console.log(JSON.stringify(terminal));
  process.exit(0);
}
if (args[0] === "connect") {
  const req = JSON.parse(await Bun.stdin.text());
  if (req.method === "terminal.list") {
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: { terminals: [terminal] } }));
    process.exit(0);
  }
  if (req.method === "terminal.get") {
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: terminal }));
    process.exit(0);
  }
}
process.exit(0);
`,
    { mode: 0o700 },
  );
  try {
    const ticks = startTicks(ownerProc.pid);
    expect(ticks).toBeTruthy();
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ticks,
        socket,
        last_open_ms: Date.now(),
      }),
    );
    const rec: SessionRecord = {
      id: "6".repeat(32),
      provider: "codex",
      title: "Direct Core Codex Lifecycle",
      archived: false,
      pane_id: pane,
      terminal_id: pane,
      workspace_id: "hc",
      agent_name: "direct-codex",
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
    };

    // 1. Direct, wrapped (node), and full-path Codex frontends: active -> idle=false, idle -> idle=true.
    for (const variant of [
      {
        fgName: "codex",
        fgArgv: ["codex", "--remote", `unix://${socket}`, "resume", thread],
      },
      {
        fgName: "node",
        fgArgv: [
          "node",
          "/usr/local/lib/node_modules/@openai/codex/bin/codex.js",
          "--remote",
          `unix://${socket}`,
          "resume",
          thread,
        ],
      },
      {
        fgName: "/opt/homebrew/bin/codex",
        fgArgv: ["/opt/homebrew/bin/codex", "--remote", `unix://${socket}`, "resume", thread],
      },
    ]) {
      writeMode({ ...variant, agentStatus: "working" });
      remoteStatus = "active";
      const activeFact = await codexLifecycleFact(rec, fakeHc);
      expect(activeFact.idle).toBe(false);
      expect(activeFact.owner.pid).toBe(ownerProc.pid);

      remoteStatus = "idle";
      const idleFact = await codexLifecycleFact(rec, fakeHc);
      expect(idleFact.idle).toBe(true);
      expect(idleFact.owner.pid).toBe(ownerProc.pid);
    }

    // 2. Real idle shell (/bin/sh, no running agent) -> idle=true.
    remoteStatus = "idle";
    writeMode({ fgName: "sh", fgArgv: ["/bin/sh"], includeAgentLabel: false });
    expect((await codexLifecycleFact(rec, fakeHc)).idle).toBe(true);

    // 3. Unrelated foreground process (vim) -> idle=false (must never be reaped).
    writeMode({ fgName: "vim", fgArgv: ["vim", "notes.txt"], includeAgentLabel: false });
    expect((await codexLifecycleFact(rec, fakeHc)).idle).toBe(false);

    // 4. B-7 regression: non-Codex Node script or unknown wrapper flag value masquerading as `codex` -> idle=false.
    for (const fgArgv of [
      ["node", "inspect.js", "--remote", `unix://${socket}`],
      ["node", "--diagnostic-dir", "codex", "inspect.js", "--remote", `unix://${socket}`],
      ["node", "--unknown-flag", "codex", "inspect.js", "--remote", `unix://${socket}`],
    ]) {
      writeMode({
        fgName: "node",
        fgArgv,
        agentStatus: "idle",
        includeAgentLabel: true,
      });
      expect((await codexLifecycleFact(rec, fakeHc)).idle).toBe(false);
    }
  } finally {
    server.stop(true);
    ownerProc.kill("SIGTERM");
    tuiProc.kill("SIGTERM");
    await Promise.all([ownerProc.exited, tuiProc.exited]);
  }
});

test("notificationFacts observes history creation and idle appends for non-UUID codex and claude IDs", async () => {
  const prevCodexHome = process.env.CODEX_HOME;
  const prevClaudeDir = process.env.CLAUDE_CONFIG_DIR;
  process.env.CODEX_HOME = join(root, "non-uuid-codex");
  process.env.CLAUDE_CONFIG_DIR = join(root, "non-uuid-claude");

  try {
    const codexRecord: SessionRecord = {
      id: "7".repeat(32),
      provider: "codex",
      title: "Non-UUID Codex",
      archived: false,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: "owned-thread" },
    };
    const claudeRecord: SessionRecord = {
      id: "8".repeat(32),
      provider: "claude",
      title: "Non-UUID Claude",
      archived: false,
      reference: { source: "kite:claude", agent: "claude", kind: "id", value: "claude-1" },
    };
    const records = [codexRecord, claudeRecord];

    const observe = async (target: string) => {
      const observation: WorkspaceObservation = {
        records,
        agents: [],
        history: {},
        historyTarget: target,
      };
      await notificationFacts("none", true, observation);
      return observation;
    };

    // Pending before history files exist
    expect((await observe(codexRecord.id)).history[codexRecord.id]).toBeUndefined();
    expect((await observe(claudeRecord.id)).history[claudeRecord.id]).toBeUndefined();

    // First write for both non-UUID sessions is immediately observed
    const codexDir = privateDir(join(process.env.CODEX_HOME, "sessions", "2026", "12", "29"));
    const codexFile = join(codexDir, "rollout-2026-12-29-owned-thread.jsonl");
    writeFileSync(
      codexFile,
      '{"type":"event_msg","payload":{"type":"user_message","message":"hi"}}\n',
    );

    const claudeDir = privateDir(join(process.env.CLAUDE_CONFIG_DIR, "projects", "demo"));
    const claudeFile = join(claudeDir, "claude-1.jsonl");
    writeFileSync(claudeFile, '{"type":"user","message":{"role":"user","content":"hello"}}\n');

    const codexInitial = await observe(codexRecord.id);
    expect(codexInitial.history[codexRecord.id]).toBeTruthy();
    expect(codexInitial.historySource?.file.endsWith("rollout-2026-12-29-owned-thread.jsonl")).toBe(
      true,
    );

    const claudeInitial = await observe(claudeRecord.id);
    expect(claudeInitial.history[claudeRecord.id]).toBeTruthy();
    expect(claudeInitial.historySource?.file.endsWith("/claude-1.jsonl")).toBe(true);

    // Subsequent idle appends advance the observed history stamp
    writeFileSync(
      codexFile,
      `${readFileSync(codexFile, "utf8")}{"type":"event_msg","payload":{"type":"agent_message","message":"done"}}\n`,
    );
    writeFileSync(
      claudeFile,
      `${readFileSync(claudeFile, "utf8")}{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"world"}]}}\n`,
    );

    const codexAppended = await observe(codexRecord.id);
    expect(codexAppended.history[codexRecord.id]).toBeTruthy();
    expect(codexAppended.history[codexRecord.id]).not.toBe(codexInitial.history[codexRecord.id]);

    const claudeAppended = await observe(claudeRecord.id);
    expect(claudeAppended.history[claudeRecord.id]).toBeTruthy();
    expect(claudeAppended.history[claudeRecord.id]).not.toBe(
      claudeInitial.history[claudeRecord.id],
    );
  } finally {
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
    if (prevClaudeDir === undefined) delete process.env.CLAUDE_CONFIG_DIR;
    else process.env.CLAUDE_CONFIG_DIR = prevClaudeDir;
  }
});

test("archiveSession runs Codex unarchive outside sessions.lock and preserves foreign provider rows", async () => {
  const prevPath = process.env.PATH;
  const prevCodexHome = process.env.CODEX_HOME;
  process.env.PATH = `${root}:${prevPath || ""}`;
  process.env.CODEX_HOME = join(root, "codex-home");
  try {
    const active = privateDir(join(process.env.CODEX_HOME, "sessions"));
    const archivedDir = privateDir(join(process.env.CODEX_HOME, "archived_sessions"));
    const thread = crypto.randomUUID();
    const rollout = `rollout-2026-12-31T00-00-00-${thread}.jsonl`;
    writeFileSync(join(archivedDir, rollout), "archived-content");

    const id = "f".repeat(32);
    const foreignId = "e".repeat(32);
    const sessionsFile = join(catalogRoot(), "sessions.json");
    writeFileSync(
      sessionsFile,
      JSON.stringify({
        version: 1,
        revision: 1,
        now_ms: 1000,
        sessions: [
          {
            id,
            provider: "codex",
            title: "Codex Archive Lock Test",
            archived: true,
            updated_ms: 12345,
            reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
          },
          {
            id: foreignId,
            provider: "future_provider",
            title: "Opaque",
            archived: false,
          },
        ],
      }),
    );

    const lockFile = join(catalogRoot(), "sessions.lock");
    const observedLockFile = join(root, "lock-held.txt");
    writeFileSync(
      join(root, "codex"),
      `#!/bin/sh
set -eu
python3 - "${lockFile}" "${observedLockFile}" <<'PY'
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    status = "LOCK_FREE"
    fcntl.flock(fd, fcntl.LOCK_UN)
except BlockingIOError:
    status = "LOCK_HELD"
finally:
    os.close(fd)
with open(sys.argv[2], "w") as out:
    out.write(status)
PY
mv "$CODEX_HOME/archived_sessions/"*"-$2.jsonl" "$CODEX_HOME/sessions/"
`,
      { mode: 0o700 },
    );

    const restored = await archiveSession(id, false);
    expect(restored).not.toBeNull();
    expect(restored?.revision).toBe(2);
    expect(restored?.record.archived).toBe(false);
    expect(restored?.record.updated_ms).toBe(12345);
    expect(existsSync(join(active, rollout))).toBe(true);
    expect(readFileSync(observedLockFile, "utf8").trim()).toBe("LOCK_FREE");

    // Re-archive preserves the opaque foreign provider row on disk.
    const rearchived = await archiveSession(id, true);
    expect(rearchived?.revision).toBe(3);
    expect(rearchived?.record.archived).toBe(true);
    const onDisk = JSON.parse(readFileSync(sessionsFile, "utf8"));
    expect(onDisk.sessions.some((row: { id: string }) => row.id === foreignId)).toBe(true);
  } finally {
    if (prevPath === undefined) delete process.env.PATH;
    else process.env.PATH = prevPath;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
  }
});

test("archiveSession(false) and archiveReleasedCodex serialize via sessionLock in both directions while keeping sessions.lock free", async () => {
  const prevPath = process.env.PATH;
  const prevCodexHome = process.env.CODEX_HOME;
  process.env.PATH = `${root}:${prevPath || ""}`;
  process.env.CODEX_HOME = join(root, "codex-home-race");
  try {
    const active = privateDir(join(process.env.CODEX_HOME, "sessions"));
    const archivedDir = privateDir(join(process.env.CODEX_HOME, "archived_sessions"));
    const thread = crypto.randomUUID();
    const rollout = `rollout-2026-12-31T01-00-00-${thread}.jsonl`;
    const id = "1".repeat(32);
    const otherId = "2".repeat(32);
    const herdr = join(root, "herdr-core-race");
    writeFileSync(
      herdr,
      `#!${process.execPath}
const req = JSON.parse(await Bun.stdin.text());
console.log(JSON.stringify({ jsonrpc: "2.0", id: req.id, result: { terminals: [] } }));
`,
      { mode: 0o700 },
    );

    const lockFile = join(catalogRoot(), "sessions.lock");
    const startedFile = join(root, "codex-started.txt");
    const observedLockFile = join(root, "codex-race-lock.txt");
    writeFileSync(
      join(root, "codex"),
      `#!/bin/sh
set -eu
python3 - "${lockFile}" "${observedLockFile}" "${startedFile}" "$1" <<'PY'
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    status = "LOCK_FREE"
    fcntl.flock(fd, fcntl.LOCK_UN)
except BlockingIOError:
    status = "LOCK_HELD"
finally:
    os.close(fd)
with open(sys.argv[2], "w") as out:
    out.write(status)
with open(sys.argv[3], "w") as out:
    out.write(sys.argv[4])
time.sleep(0.18)
PY
case "$1" in
  archive) mv "$CODEX_HOME/sessions/"*"-$2.jsonl" "$CODEX_HOME/archived_sessions/" ;;
  unarchive) mv "$CODEX_HOME/archived_sessions/"*"-$2.jsonl" "$CODEX_HOME/sessions/" ;;
  *) exit 2 ;;
esac
`,
      { mode: 0o700 },
    );

    const waitForCodexStart = async () => {
      const deadline = Date.now() + 3000;
      while (!existsSync(startedFile)) {
        if (Date.now() >= deadline) throw new Error("codex CLI did not start");
        await Bun.sleep(10);
      }
    };

    // Direction 1: archiveReleasedCodex starts archiving the released thread while
    // archiveSession(id, false) concurrently unarchives it AND another session mutates catalog.
    writeFileSync(join(active, rollout), "content-dir-1");
    await catalogWrite({
      version: 1,
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "Codex Race",
          archived: true,
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
        },
        {
          id: otherId,
          provider: "claude",
          title: "Other Session",
          archived: false,
        },
      ],
    });
    if (existsSync(startedFile)) rmSync(startedFile);
    if (existsSync(observedLockFile)) rmSync(observedLockFile);
    const reapPromise1 = archiveReleasedCodex(herdr);
    await waitForCodexStart();
    // While codex archive is running, sessions.lock must be free for other sessions!
    const otherRes = await archiveSession(otherId, true);
    expect(otherRes?.record.archived).toBe(true);
    expect(readFileSync(observedLockFile, "utf8").trim()).toBe("LOCK_FREE");
    // Unarchive the same session concurrently with the in-flight archiveReleasedCodex.
    const unarchivePromise1 = archiveSession(id, false);
    const [reapRes1, unarchiveRes1] = await Promise.all([reapPromise1, unarchivePromise1]);
    expect(reapRes1).toEqual({ archived: 1, failed: 0 });
    expect(unarchiveRes1?.record.archived).toBe(false);
    expect((await catalogRead()).sessions.find((r) => r.id === id)?.archived).toBe(false);
    expect(existsSync(join(active, rollout))).toBe(true);
    expect(existsSync(join(archivedDir, rollout))).toBe(false);

    // Direction 2: record is archived with native file in archived_sessions;
    // archiveSession(id, false) starts unarchiving first while archiveReleasedCodex runs concurrently.
    await archiveSession(id, true);
    expect(await archiveReleasedCodex(herdr)).toEqual({ archived: 1, failed: 0 });
    expect(existsSync(join(archivedDir, rollout))).toBe(true);
    if (existsSync(startedFile)) rmSync(startedFile);
    if (existsSync(observedLockFile)) rmSync(observedLockFile);

    const unarchivePromise2 = archiveSession(id, false);
    await waitForCodexStart();
    const reapPromise2 = archiveReleasedCodex(herdr);
    const [unarchiveRes2, reapRes2] = await Promise.all([unarchivePromise2, reapPromise2]);
    expect(unarchiveRes2?.record.archived).toBe(false);
    expect(reapRes2).toEqual({ archived: 0, failed: 0 });
    expect((await catalogRead()).sessions.find((r) => r.id === id)?.archived).toBe(false);
    expect(existsSync(join(active, rollout))).toBe(true);
    expect(existsSync(join(archivedDir, rollout))).toBe(false);
    expect(readFileSync(observedLockFile, "utf8").trim()).toBe("LOCK_FREE");
  } finally {
    if (prevPath === undefined) delete process.env.PATH;
    else process.env.PATH = prevPath;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
  }
});
