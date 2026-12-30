import { existsSync, realpathSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { check, isManagedProvider, UUID } from "@kite/protocol";
import { home } from "@kite/runtime";
import { harnessDirectory } from "./harness";
import { historyFiles } from "./history";
import { nativeHistoryFile } from "./native-history";

export interface HistorySourceQuery {
  provider: string;
  kind: "id" | "path";
  value: string;
  cwd?: string | null | undefined;
  includeArchived?: boolean;
  allowNativeFallback?: boolean;
}

export interface ResolvedHistorySource {
  file: string;
  native: boolean;
}

const VALID_HISTORY_ID = /^[A-Za-z0-9_-]{1,1024}$/;

function pickPreferredFile(candidates: string[]): string | undefined {
  if (candidates.length <= 1) return candidates[0];
  return [...candidates].sort((a, b) => {
    try {
      const sa = statSync(a);
      const sb = statSync(b);
      if (sb.mtimeMs !== sa.mtimeMs) return sb.mtimeMs - sa.mtimeMs;
      if (sb.size !== sa.size) return sb.size - sa.size;
    } catch {
      /* fall through to deterministic path order */
    }
    return a < b ? -1 : a > b ? 1 : 0;
  })[0];
}

function claudeProjectSlugs(cwd: string): string[] {
  const candidates = new Set<string>();
  const add = (dir: string) => {
    const trimmed = dir.replace(/\/+$/, "") || "/";
    candidates.add(trimmed.replace(/[^A-Za-z0-9-]/g, "-"));
    candidates.add(trimmed.replace(/\//g, "-"));
  };
  add(cwd);
  try {
    add(realpathSync(cwd));
  } catch {
    /* ignore missing cwd */
  }
  return [...candidates];
}

function canonicalizeWithin(target: string): string {
  const normalized = resolve(target);
  let probe = normalized;
  while (!existsSync(probe)) {
    const parent = dirname(probe);
    if (parent === probe) return normalized;
    probe = parent;
  }
  const realBase = realpathSync(probe);
  const rest = relative(probe, normalized);
  return rest ? join(realBase, rest) : realBase;
}

function resolveContainedJsonl(file: string, allowedRoots: string[]): string | null {
  check(
    isAbsolute(file) && file.length <= 1024 && !/[\0\r\n]/.test(file) && file.endsWith(".jsonl"),
    "invalid history source",
  );
  const canonicalTarget = canonicalizeWithin(file);
  const contained = allowedRoots.some((root) => {
    const canonicalRoot = canonicalizeWithin(root);
    return canonicalTarget.startsWith(`${canonicalRoot}/`);
  });
  check(contained, "invalid history source");
  if (!existsSync(canonicalTarget)) return null;
  const realFile = realpathSync(canonicalTarget);
  const realContained = allowedRoots.some(
    (root) => existsSync(root) && realFile.startsWith(`${realpathSync(root)}/`),
  );
  check(realContained && realFile.endsWith(".jsonl"), "invalid history source");
  return realFile;
}

/**
 * Single authoritative host-side resolver for every registered provider's
 * history log (`codex`, `claude`, and managed harnesses `dsh`/`ply`/`antigravity`/`pi`).
 * Returns `null` when a valid session reference has no persisted log yet (pending).
 */
export async function resolveHistorySource(
  query: HistorySourceQuery,
): Promise<ResolvedHistorySource | null> {
  const { provider, kind, value, cwd, includeArchived = true, allowNativeFallback = true } = query;

  if (isManagedProvider(provider)) {
    check(kind === "id", "managed harness history requires thread id");
    const dir = harnessDirectory(value);
    const file = join(dir, "history.jsonl");
    if (!existsSync(file)) return null;
    const realFile = realpathSync(file);
    check(realFile.startsWith(`${realpathSync(dir)}/`), "invalid history source");
    return { file: realFile, native: false };
  }

  if (provider === "codex") {
    const codexHome = process.env.CODEX_HOME || join(home(), ".codex");
    const activeRoot = join(codexHome, "sessions");
    const archivedRoot = join(codexHome, "archived_sessions");
    const roots = includeArchived ? [activeRoot, archivedRoot] : [activeRoot];

    if (kind === "path") {
      const file = resolveContainedJsonl(value, roots);
      return file ? { file, native: false } : null;
    }

    check(VALID_HISTORY_ID.test(value), "invalid history reference");
    // Prefer active sessions over archived duplicates instead of failing closed.
    const activeMatches = existsSync(activeRoot) ? historyFiles(activeRoot, value) : [];
    const archivedMatches =
      includeArchived && activeMatches.length === 0 && existsSync(archivedRoot)
        ? historyFiles(archivedRoot, value)
        : [];
    const match = pickPreferredFile(activeMatches.length ? activeMatches : archivedMatches);
    if (match) {
      const file = resolveContainedJsonl(match, roots);
      return file ? { file, native: false } : null;
    }
    if (allowNativeFallback && UUID.test(value)) {
      const native = await nativeHistoryFile(value);
      return native ? { file: native, native: true } : null;
    }
    return null;
  }

  if (provider === "claude") {
    const claudeHome = process.env.CLAUDE_CONFIG_DIR || join(home(), ".claude");
    const projectsRoot = join(claudeHome, "projects");

    if (kind === "path") {
      const file = resolveContainedJsonl(value, [projectsRoot]);
      return file ? { file, native: false } : null;
    }

    check(VALID_HISTORY_ID.test(value), "invalid history reference");
    if (!existsSync(projectsRoot)) return null;
    const slugs = cwd ? claudeProjectSlugs(cwd) : [];
    for (const slug of slugs) {
      const direct = join(projectsRoot, slug, `${value}.jsonl`);
      if (existsSync(direct)) {
        const file = resolveContainedJsonl(direct, [projectsRoot]);
        if (file) return { file, native: false };
      }
    }
    const matches = Array.from(
      new Bun.Glob(`**/${value}.jsonl`).scanSync({
        cwd: projectsRoot,
        absolute: true,
        onlyFiles: true,
      }),
    );
    const cwdMatches = slugs.length
      ? matches.filter((entry) => slugs.includes(basename(dirname(entry))))
      : [];
    const match = pickPreferredFile(cwdMatches.length ? cwdMatches : matches);
    if (!match) return null;
    const file = resolveContainedJsonl(match, [projectsRoot]);
    return file ? { file, native: false } : null;
  }

  check(false, "invalid history provider");
}
