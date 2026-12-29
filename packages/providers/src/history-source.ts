import { existsSync, realpathSync } from "node:fs";
import { dirname, isAbsolute, join, relative, resolve } from "node:path";
import { check, isManagedProvider, UUID } from "@kite/protocol";
import { home } from "@kite/runtime";
import { harnessDirectory } from "./harness";
import { historyFiles } from "./history";
import { nativeHistoryFile } from "./native-history";

export interface HistorySourceQuery {
  provider: string;
  kind: "id" | "path";
  value: string;
  includeArchived?: boolean;
  allowNativeFallback?: boolean;
}

export interface ResolvedHistorySource {
  file: string;
  native: boolean;
}

const VALID_HISTORY_ID = /^[A-Za-z0-9_-]{1,1024}$/;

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
  const { provider, kind, value, includeArchived = true, allowNativeFallback = true } = query;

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
    const matches = roots.flatMap((root) => (existsSync(root) ? historyFiles(root, value) : []));
    check(matches.length <= 1, "ambiguous source");
    const match = matches[0];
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
    const matches = Array.from(
      new Bun.Glob(`**/${value}.jsonl`).scanSync({
        cwd: projectsRoot,
        absolute: true,
        onlyFiles: true,
      }),
    );
    check(matches.length <= 1, "ambiguous source");
    const match = matches[0];
    if (!match) return null;
    const file = resolveContainedJsonl(match, [projectsRoot]);
    return file ? { file, native: false } : null;
  }

  check(false, "invalid history provider");
}
