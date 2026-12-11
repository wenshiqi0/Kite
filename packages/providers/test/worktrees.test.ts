import { afterEach, beforeEach, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { privateDir, run } from "@kite/runtime";
import { catalogWrite, saveCatalogUnlocked } from "../src/catalog";
import {
  allowedWorkspaceRoots,
  createWorktree,
  listWorktrees,
  removeWorktree,
  sessionGitWorkspace,
  worktreeDirtyState,
} from "../src/worktrees";

let root = "";
let prevHome: string | undefined;

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "kite-worktree-test-"));
  prevHome = process.env.HOME;
  process.env.HOME = root;
});

afterEach(() => {
  if (prevHome === undefined) delete process.env.HOME;
  else process.env.HOME = prevHome;
  rmSync(root, { recursive: true, force: true });
});

async function initRepo(dir: string) {
  privateDir(dir);
  await run(["git", "init", "-b", "main", dir]);
  await run(["git", "-C", dir, "config", "user.email", "kite@example.test"]);
  await run(["git", "-C", dir, "config", "user.name", "Kite Test"]);
  writeFileSync(join(dir, "README.md"), "hello\n");
  await run(["git", "-C", dir, "add", "README.md"]);
  await run(["git", "-C", dir, "commit", "-m", "initial"]);
}

test("worktrees list/create/remove enforce workspace roots, active-session protection, and dirty guards", async () => {
  const workspaceRoot = privateDir(join(root, "ws"));
  const outsideRoot = privateDir(join(root, "outside"));
  const repoDir = join(workspaceRoot, "demo-repo");
  await initRepo(repoDir);

  const cfgDir = privateDir(join(root, ".config/kite"));
  const cfgPath = join(cfgDir, "workspaces.json");
  writeFileSync(cfgPath, JSON.stringify({ version: 1, roots: [workspaceRoot] }), { mode: 0o600 });

  expect(allowedWorkspaceRoots()).toEqual([realpathSync(workspaceRoot)]);

  const initial = await listWorktrees();
  expect(initial.repos).toHaveLength(1);
  expect(initial.repos[0]?.repo_name).toBe("demo-repo");
  expect(initial.repos[0]?.worktrees).toHaveLength(1);
  expect(initial.repos[0]?.worktrees[0]).toMatchObject({
    branch: "main",
    linked: false,
    dirty: false,
  });

  // Reject path escape outside configured workspace roots
  await expect(
    createWorktree({
      repo_root: repoDir,
      branch: "feat/escape",
      path: join(outsideRoot, "escape-wt"),
    }),
  ).rejects.toThrow("outside configured workspace roots");

  // Reject invalid git branch name / option injection
  await expect(
    createWorktree({
      repo_root: repoDir,
      branch: "--bad-branch",
    }),
  ).rejects.toThrow("invalid branch name");

  // Create linked worktree inside workspace root
  const created = await createWorktree({
    repo_root: repoDir,
    branch: "feat/alpha",
  });
  expect(created.worktree.branch).toBe("feat/alpha");
  expect(created.worktree.linked).toBe(true);
  expect(existsSync(created.worktree.path)).toBe(true);

  // Verify sessionGitWorkspace returns unified main repo_root for linked worktrees
  const meta = await sessionGitWorkspace(created.worktree.path, true);
  expect(meta).toEqual({
    repo_name: "demo-repo",
    repo_root: realpathSync(repoDir),
    branch: "feat/alpha",
    linked: true,
    write_locked: true,
  });

  // Bind an active unarchived session (with gateway-owned writeLock) to the linked worktree -> list shows it and remove refuses
  saveCatalogUnlocked({
    version: 1,
    revision: 0,
    sessions: [
      {
        id: "a".repeat(32),
        provider: "codex",
        title: "Worktree session",
        cwd: created.worktree.path,
        archived: false,
        reference: null,
        delegation: { policy: "strict", worktreeIsolated: true, writeLock: true },
      },
    ],
  });
  const listed = await listWorktrees();
  const linkedEntry = listed.repos[0]?.worktrees.find((w) => w.linked);
  expect(linkedEntry?.active_session_ids).toEqual(["a".repeat(32)]);
  expect(linkedEntry?.write_locked_by).toBe("a".repeat(32));
  await expect(removeWorktree({ path: created.worktree.path })).rejects.toThrow(
    "active Kite session",
  );

  // Cannot remove main worktree
  await expect(removeWorktree({ path: repoDir })).rejects.toThrow("main repository worktree");

  // Archive session, dirty the worktree -> refuse without force, allow with force:true
  await catalogWrite({
    version: 1,
    revision: 1,
    sessions: [
      {
        id: "a".repeat(32),
        provider: "codex",
        title: "Worktree session",
        cwd: created.worktree.path,
        archived: true,
        reference: null,
      },
    ],
  });
  writeFileSync(join(created.worktree.path, "dirty.txt"), "uncommitted\n");
  await expect(removeWorktree({ path: created.worktree.path })).rejects.toThrow(
    "uncommitted changes",
  );
  const removed = await removeWorktree({ path: created.worktree.path, force: true });
  expect(removed.removed).toBe(true);
  expect(existsSync(created.worktree.path)).toBe(false);

  // Loose permissions on workspaces.json fail closed
  chmodSync(cfgPath, 0o644);
  expect(() => allowedWorkspaceRoots()).toThrow();
});

test("worktrees reject dangling symlink targets and outside main-repo removal", async () => {
  const workspaceRoot = privateDir(join(root, "ws2"));
  const outsideRoot = privateDir(join(root, "outside2"));
  const repoDir = join(workspaceRoot, "inner-repo");
  const outsideRepo = join(outsideRoot, "outer-repo");
  await initRepo(repoDir);
  await initRepo(outsideRepo);

  const cfgDir = privateDir(join(root, ".config/kite"));
  const cfgPath = join(cfgDir, "workspaces.json");
  writeFileSync(cfgPath, JSON.stringify({ version: 1, roots: [workspaceRoot] }), { mode: 0o600 });

  // Dangling symlink at target path must be rejected
  const danglingTarget = join(workspaceRoot, "dangling-wt");
  symlinkSync(join(outsideRoot, "nonexistent-target"), danglingTarget);
  await expect(
    createWorktree({
      repo_root: repoDir,
      branch: "feat/dangling-target",
      path: danglingTarget,
    }),
  ).rejects.toThrow("already exists");

  // Dangling symlink at intermediate parent component must be rejected
  const danglingParent = join(workspaceRoot, "dangling-dir");
  symlinkSync(join(outsideRoot, "nonexistent-parent"), danglingParent);
  await expect(
    createWorktree({
      repo_root: repoDir,
      branch: "feat/dangling-parent",
      path: join(danglingParent, "child-wt"),
    }),
  ).rejects.toThrow("target parent path unavailable");

  // Linked worktree placed inside workspaceRoot whose main repo is OUTSIDE workspaceRoot must be refused on remove
  const linkedInside = join(workspaceRoot, "outer-linked-wt");
  await run(["git", "-C", outsideRepo, "worktree", "add", "-b", "feat/outer", linkedInside]);
  await expect(removeWorktree({ path: linkedInside })).rejects.toThrow(
    "main repository root is outside configured workspace roots",
  );
  expect(existsSync(linkedInside)).toBe(true);

  // Non-git directory fails closed as "unknown" (never falsely reported clean)
  expect(await worktreeDirtyState(outsideRoot)).toBe("unknown");
});
