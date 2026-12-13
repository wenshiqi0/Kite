import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import {
  array,
  check,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  string,
} from "@kite/protocol";
import { home, locked, privateDir, readJson, run, sha256 } from "@kite/runtime";
import { within } from "./acp-backend";
import { gitWorkspace } from "./acp-owner";
import { catalogRead, stateDir } from "./catalog";

const MAX_ROOTS = 32;
const MAX_REPOS = 64;
const SKIP_DIRS = new Set([
  ".git",
  "node_modules",
  "target",
  ".venv",
  "venv",
  "__pycache__",
  ".cache",
  "dist",
  "build",
]);

export interface WorktreeInfo {
  path: string;
  branch: string;
  head_sha: string;
  linked: boolean;
  dirty: boolean;
  active_session_ids: string[];
  write_locked_by: string | null;
}

export interface WorktreeRepoInfo {
  repo_root: string;
  repo_name: string;
  worktrees: WorktreeInfo[];
}

export interface GitWorkspaceSummary {
  repo_name: string;
  repo_root: string;
  branch: string;
  linked: boolean;
  write_locked: boolean;
}

export interface WorktreeOptions {
  roots?: string[];
  configPath?: string;
  acpUnitPath?: string;
}

function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

function parseAcpUnitWorkspaces(unitPath: string): string[] {
  if (!existsSync(unitPath)) return [];
  try {
    const text = readFileSync(unitPath, "utf8");
    const roots: string[] = [];
    for (const line of text.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed.startsWith("ExecStart=")) continue;
      const tokens = trimmed.slice("ExecStart=".length).split(/\s+/);
      for (let i = 0; i < tokens.length; i++) {
        if (tokens[i] === "--workspace" && tokens[i + 1]) {
          const val = (tokens[i + 1] ?? "").replace(/^['"]|['"]$/g, "");
          if (val && isAbsolute(val) && !val.split("/").includes("..")) roots.push(val);
          i++;
        }
      }
    }
    return roots;
  } catch {
    return [];
  }
}

export function allowedWorkspaceRoots(options: WorktreeOptions = {}): string[] {
  if (options.roots) {
    check(options.roots.length <= MAX_ROOTS, "workspace roots limit exceeded");
    return dedupeRealDirectories(options.roots);
  }
  const configPath = options.configPath ?? join(home(), ".config/kite/workspaces.json");
  if (existsSync(configPath)) {
    const saved = object(readJson(configPath, 65536, true));
    check(
      saved.version === undefined || saved.version === 1,
      "unsupported workspaces configuration version",
    );
    const rawRoots = array(saved.roots).map(string);
    check(rawRoots.length <= MAX_ROOTS, "workspace roots limit exceeded");
    for (const r of rawRoots) {
      check(
        isAbsolute(r) && !hasControlChar(r) && !r.split("/").includes(".."),
        "invalid workspace root path",
      );
    }
    return dedupeRealDirectories(rawRoots);
  }
  const unitPath = options.acpUnitPath ?? join(home(), ".config/systemd/user/kite-acp.service");
  return dedupeRealDirectories(parseAcpUnitWorkspaces(unitPath));
}

function dedupeRealDirectories(paths: string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const raw of paths) {
    try {
      if (!existsSync(raw) || !statSync(raw).isDirectory()) continue;
      const real = realpathSync(raw);
      if (!seen.has(real)) {
        seen.add(real);
        out.push(real);
      }
    } catch {
      /* skip inaccessible root */
    }
  }
  return out;
}

function assertExistingWithinRoots(targetPath: string, roots: string[]): string {
  check(roots.length > 0, "no workspace roots configured");
  check(
    isAbsolute(targetPath) && !hasControlChar(targetPath) && !targetPath.split("/").includes(".."),
    "invalid absolute workspace path",
  );
  let actual: string;
  try {
    actual = realpathSync(targetPath);
  } catch {
    throw new Error("workspace path unavailable");
  }
  check(
    roots.some((root) => within(root, actual)),
    "path is outside configured workspace roots",
  );
  return actual;
}

function pathEntryExists(targetPath: string): boolean {
  try {
    lstatSync(targetPath);
    return true;
  } catch {
    return false;
  }
}

function assertNewTargetWithinRoots(targetPath: string, roots: string[]): string {
  check(roots.length > 0, "no workspace roots configured");
  check(
    isAbsolute(targetPath) && !hasControlChar(targetPath) && !targetPath.split("/").includes(".."),
    "invalid worktree target path",
  );
  const normalized = resolve(targetPath);
  check(!pathEntryExists(normalized), "target worktree path already exists");
  let cursor = normalized;
  const trailing: string[] = [];
  while (!pathEntryExists(cursor)) {
    const parent = dirname(cursor);
    check(parent !== cursor, "target parent path unavailable");
    trailing.unshift(basename(cursor));
    cursor = parent;
  }
  let realParent: string;
  try {
    realParent = realpathSync(cursor);
  } catch {
    throw new Error("target parent path unavailable");
  }
  check(statSync(realParent).isDirectory(), "target parent must be a directory");
  const candidate = join(realParent, ...trailing);
  check(
    roots.some((root) => within(root, realParent) && within(root, candidate)),
    "target worktree path is outside configured workspace roots",
  );
  return candidate;
}

async function resolveMainRepoRoot(dir: string): Promise<string | undefined> {
  const { code, stdout } = await run(
    [
      "git",
      "-C",
      dir,
      "rev-parse",
      "--path-format=absolute",
      "--show-toplevel",
      "--git-common-dir",
    ],
    { timeout: 3000, allowFailure: true },
  );
  if (code !== 0) return undefined;
  const [toplevel, commonDir] = stdout.toString("utf8").trimEnd().split("\n");
  if (!toplevel || !commonDir) return undefined;
  try {
    const realCommon = realpathSync(commonDir);
    if (basename(realCommon) === ".git") return realpathSync(dirname(realCommon));
    return realpathSync(toplevel);
  } catch {
    return undefined;
  }
}

export async function worktreeDirtyState(dir: string): Promise<"clean" | "dirty" | "unknown"> {
  const { code, stdout } = await run(
    [
      "git",
      "-C",
      dir,
      "-c",
      "core.fsmonitor=false",
      "status",
      "--porcelain",
      "--untracked-files=normal",
    ],
    { timeout: 3000, allowFailure: true },
  );
  if (code !== 0) return "unknown";
  return stdout.length > 0 ? "dirty" : "clean";
}

async function isWorktreeDirty(dir: string): Promise<boolean> {
  return (await worktreeDirtyState(dir)) !== "clean";
}

interface ParsedPorcelainEntry {
  path: string;
  head_sha: string;
  branch: string;
  bare: boolean;
  prunable: boolean;
}

function parsePorcelainWorktrees(raw: Buffer): ParsedPorcelainEntry[] {
  const tokens = raw.toString("utf8").split("\0");
  const entries: ParsedPorcelainEntry[] = [];
  let current: ParsedPorcelainEntry | undefined;
  for (const token of tokens) {
    if (!token) {
      if (current) {
        entries.push(current);
        current = undefined;
      }
      continue;
    }
    if (token.startsWith("worktree ")) {
      if (current) entries.push(current);
      current = {
        path: token.slice("worktree ".length),
        head_sha: "",
        branch: "HEAD",
        bare: false,
        prunable: false,
      };
    } else if (!current) {
    } else if (token.startsWith("HEAD ")) {
      current.head_sha = token.slice("HEAD ".length).trim();
    } else if (token.startsWith("branch ")) {
      const ref = token.slice("branch ".length).trim();
      current.branch = ref.startsWith("refs/heads/") ? ref.slice("refs/heads/".length) : ref;
    } else if (token === "detached") {
      current.branch = "HEAD";
    } else if (token === "bare") {
      current.bare = true;
    } else if (token.startsWith("prunable")) {
      current.prunable = true;
    }
  }
  if (current) entries.push(current);
  return entries;
}

function discoverGitDirs(roots: string[]): string[] {
  const found: string[] = [];
  const visit = (dir: string, depth: number) => {
    if (found.length >= MAX_REPOS || depth > 2) return;
    if (existsSync(join(dir, ".git"))) {
      found.push(dir);
      return;
    }
    if (depth === 2) return;
    let entries: string[];
    try {
      entries = readdirSync(dir);
    } catch {
      return;
    }
    for (const name of entries) {
      if (found.length >= MAX_REPOS) break;
      if (name.startsWith(".") || SKIP_DIRS.has(name)) continue;
      const full = join(dir, name);
      try {
        const st = lstatSync(full);
        if (st.isSymbolicLink() || !st.isDirectory()) continue;
        visit(full, depth + 1);
      } catch {
        /* ignore race */
      }
    }
  };
  for (const root of roots) visit(root, 0);
  return found;
}

function worktreeLockFile(repoRoot: string): string {
  return join(privateDir(join(stateDir(), "worktree-locks")), `${sha256(repoRoot)}.lock`);
}

function sanitizeBranchSlug(branch: string): string {
  const slug = branch
    .replace(/[^A-Za-z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48);
  return slug || "wt";
}

export async function listWorktrees(
  options: WorktreeOptions & { repo?: string } = {},
): Promise<{ roots: string[]; repos: WorktreeRepoInfo[] }> {
  const roots = allowedWorkspaceRoots(options);
  if (!roots.length) return { roots: [], repos: [] };

  const repoRoots = new Set<string>();
  if (options.repo) {
    const requested = assertExistingWithinRoots(options.repo, roots);
    const main = await resolveMainRepoRoot(requested);
    check(main, "path is not inside a Git repository");
    check(
      roots.some((root) => within(root, main)),
      "repository root is outside configured workspace roots",
    );
    repoRoots.add(main);
  } else {
    for (const candidate of discoverGitDirs(roots)) {
      const main = await resolveMainRepoRoot(candidate);
      if (main && roots.some((root) => within(root, main))) repoRoots.add(main);
    }
  }

  const sessions = (await catalogRead()).sessions.filter((s) => !s.archived && Boolean(s.cwd));
  const resolvedSessions: { id: string; cwd: string; writeLock: boolean }[] = [];
  for (const s of sessions) {
    try {
      if (!s.cwd || !existsSync(s.cwd)) continue;
      resolvedSessions.push({
        id: s.id,
        cwd: realpathSync(s.cwd),
        writeLock: s.delegation?.writeLock === true,
      });
    } catch {
      /* ignore inaccessible session cwd */
    }
  }

  const repos: WorktreeRepoInfo[] = [];
  for (const repoRoot of [...repoRoots].sort()) {
    const { code, stdout } = await run(
      ["git", "-C", repoRoot, "worktree", "list", "--porcelain", "-z"],
      {
        timeout: 3000,
        allowFailure: true,
      },
    );
    if (code !== 0) continue;
    const entries = parsePorcelainWorktrees(stdout);
    const worktrees: WorktreeInfo[] = [];
    for (const entry of entries) {
      if (entry.bare || entry.prunable || !existsSync(entry.path)) continue;
      let actualPath: string;
      try {
        actualPath = realpathSync(entry.path);
      } catch {
        continue;
      }
      if (!roots.some((root) => within(root, actualPath))) continue;
      const dirty = await isWorktreeDirty(actualPath);
      const active = resolvedSessions.filter((s) => within(actualPath, s.cwd));
      const writeLocked = active.find((s) => s.writeLock)?.id ?? null;
      worktrees.push({
        path: actualPath,
        branch: entry.branch,
        head_sha: entry.head_sha,
        linked: actualPath !== repoRoot,
        dirty,
        active_session_ids: active.map((s) => s.id),
        write_locked_by: writeLocked,
      });
    }
    if (worktrees.length > 0) {
      repos.push({
        repo_root: repoRoot,
        repo_name: basename(repoRoot),
        worktrees,
      });
    }
  }
  return { roots, repos };
}

export async function createWorktree(
  request: ObjectValue,
  options: WorktreeOptions = {},
): Promise<{ worktree: WorktreeInfo }> {
  const roots = allowedWorkspaceRoots(options);
  const repoInput = string(request.repo_root);
  const branch = string(request.branch).trim();
  check(
    branch.length > 0 &&
      branch.length <= 128 &&
      !branch.startsWith("-") &&
      !hasControlChar(branch) &&
      !/\s/.test(branch),
    "invalid branch name",
  );
  const actualInput = assertExistingWithinRoots(repoInput, roots);
  const repoRoot = await resolveMainRepoRoot(actualInput);
  check(repoRoot, "repo_root is not a Git repository");
  check(
    roots.some((root) => within(root, repoRoot)),
    "repo_root is outside configured workspace roots",
  );

  const refCheck = await run(["git", "check-ref-format", "--branch", branch], {
    timeout: 3000,
    allowFailure: true,
  });
  check(refCheck.code === 0, "invalid git branch name");

  const baseRef = optionalString(request.base_ref).trim();
  if (baseRef) {
    check(
      baseRef.length <= 128 &&
        !baseRef.startsWith("-") &&
        !hasControlChar(baseRef) &&
        !/\s/.test(baseRef),
      "invalid base_ref",
    );
    const verifyBase = await run(
      ["git", "-C", repoRoot, "rev-parse", "--verify", `${baseRef}^{commit}`],
      { timeout: 3000, allowFailure: true },
    );
    check(verifyBase.code === 0, "base_ref does not resolve to a commit");
  }

  let targetPath: string;
  if (request.path !== undefined && request.path !== null && request.path !== "") {
    targetPath = assertNewTargetWithinRoots(string(request.path), roots);
  } else {
    const slug = sanitizeBranchSlug(branch);
    const parent = dirname(repoRoot);
    const siblingAllowed = roots.some((root) => within(root, parent));
    const candidate = siblingAllowed
      ? join(parent, `${basename(repoRoot)}-wt-${slug}`)
      : join(repoRoot, ".worktrees", slug);
    targetPath = assertNewTargetWithinRoots(candidate, roots);
  }

  const branchExists =
    (
      await run(
        ["git", "-C", repoRoot, "show-ref", "--verify", "--quiet", `refs/heads/${branch}`],
        {
          timeout: 3000,
          allowFailure: true,
        },
      )
    ).code === 0;
  const createBranch =
    typeof request.create_branch === "boolean" ? request.create_branch : !branchExists;
  check(!(createBranch && branchExists), "branch already exists; set create_branch=false");
  check(!(!createBranch && !branchExists), "branch does not exist; set create_branch=true");

  return locked(worktreeLockFile(repoRoot), async () => {
    const argv = createBranch
      ? [
          "git",
          "-C",
          repoRoot,
          "worktree",
          "add",
          "-b",
          branch,
          targetPath,
          ...(baseRef ? [baseRef] : []),
        ]
      : ["git", "-C", repoRoot, "worktree", "add", targetPath, branch];
    const added = await run(argv, { timeout: 15000, allowFailure: true });
    check(added.code === 0, "git worktree add failed");
    const actualPath = realpathSync(targetPath);
    const head = (
      await run(["git", "-C", actualPath, "rev-parse", "HEAD"], { timeout: 3000 })
    ).stdout
      .toString("utf8")
      .trim();
    return {
      worktree: {
        path: actualPath,
        branch,
        head_sha: head,
        linked: true,
        dirty: false,
        active_session_ids: [],
        write_locked_by: null,
      },
    };
  });
}

export async function removeWorktree(
  request: ObjectValue,
  options: WorktreeOptions = {},
): Promise<{ removed: true; path: string }> {
  const roots = allowedWorkspaceRoots(options);
  const actualPath = assertExistingWithinRoots(string(request.path), roots);
  const force = request.force === true;

  const info = await gitWorkspace(actualPath, true);
  check(info?.linked, "cannot remove main repository worktree or non-worktree path");

  const repoRoot = await resolveMainRepoRoot(actualPath);
  check(repoRoot && repoRoot !== actualPath, "cannot remove main repository worktree");
  check(
    roots.some((root) => within(root, repoRoot)),
    "main repository root is outside configured workspace roots",
  );

  const sessions = (await catalogRead()).sessions.filter((s) => !s.archived && Boolean(s.cwd));
  for (const s of sessions) {
    try {
      if (!s.cwd || !existsSync(s.cwd)) continue;
      if (within(actualPath, realpathSync(s.cwd))) {
        throw new Error("worktree is in use by an active Kite session");
      }
    } catch (error) {
      if (error instanceof Error && error.message.includes("active Kite session")) throw error;
    }
  }

  const dirtyState = await worktreeDirtyState(actualPath);
  check(
    dirtyState === "clean" || force,
    dirtyState === "unknown"
      ? "unable to verify worktree cleanliness; pass force to remove"
      : "worktree has uncommitted changes; pass force to remove",
  );

  return locked(worktreeLockFile(repoRoot), async () => {
    const argv = [
      "git",
      "-C",
      repoRoot,
      "worktree",
      "remove",
      ...(force ? ["--force"] : []),
      actualPath,
    ];
    const removed = await run(argv, { timeout: 15000, allowFailure: true });
    check(removed.code === 0, "git worktree remove failed");
    return { removed: true, path: actualPath };
  });
}

export async function sessionGitWorkspace(
  cwd: string | null | undefined,
  writeLocked: boolean,
): Promise<GitWorkspaceSummary | undefined> {
  if (!cwd || !isAbsolute(cwd) || !existsSync(cwd)) return undefined;
  let actualCwd: string;
  try {
    actualCwd = realpathSync(cwd);
  } catch {
    return undefined;
  }
  const info = await gitWorkspace(actualCwd, false);
  if (!info) return undefined;
  const repoRoot = (await resolveMainRepoRoot(actualCwd)) ?? info.path;
  return {
    repo_name: basename(repoRoot),
    repo_root: repoRoot,
    branch: info.branch,
    linked: info.linked,
    write_locked: writeLocked,
  };
}

export async function worktreesAction(args: string[], body?: ObjectValue): Promise<Json> {
  const sub = args[0];
  if (sub === "list") {
    let repo: string | undefined;
    if (args.length === 3 && args[1] === "--repo") repo = args[2];
    else check(args.length === 1, "worktrees list accepts only optional --repo PATH");
    return (await listWorktrees(repo ? { repo } : {})) as unknown as Json;
  }
  if (sub === "create") {
    check(args.length === 1 && body, "worktrees create expects JSON body");
    return (await createWorktree(body)) as unknown as Json;
  }
  if (sub === "remove") {
    check(args.length === 1 && body, "worktrees remove expects JSON body");
    return (await removeWorktree(body)) as unknown as Json;
  }
  throw new Error("unknown worktrees action");
}
