import { existsSync, realpathSync, rmSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";
import {
  array,
  json,
  type Model,
  type ObjectValue,
  object,
  optionalString,
  RUNTIME_DEFAULTS,
  type SessionSetting,
  string,
} from "@kite/protocol";
import { atomic, home, privateDir, readJson, sha256 } from "@kite/runtime";

export const ANTIGRAVITY_CATALOG_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
const SKIP_PERMISSIONS = "--dangerously-skip-permissions";
const CATALOG_CACHE_VERSION = 1;
const MAX_MODELS = 512;
const MAX_SKILLS = 512;

export interface AntigravitySkillEntry {
  name: string;
  description: string;
  path: string;
  enabled: true;
}

export interface AntigravityCatalogSnapshot {
  models: Model[];
  currentModel: string;
  currentEffort: string;
  mode?: SessionSetting | undefined;
  plan?: string | undefined;
  skills: AntigravitySkillEntry[];
}

export function antigravityToolPermissionSetting(turbo: boolean): SessionSetting {
  return {
    id: "tool_permission",
    name: "Tool permissions",
    currentValue: turbo ? "turbo" : "default",
    options: [
      { value: "turbo", name: "Turbo (auto-approve tools)" },
      { value: "default", name: "Use host settings" },
    ],
  };
}

export function antigravitySettingsFromCache(
  mode: SessionSetting | undefined,
  turbo: boolean,
): SessionSetting[] {
  return [...(mode ? [mode] : []), antigravityToolPermissionSetting(turbo)];
}

function catalogRootDir(env: NodeJS.ProcessEnv = process.env): string {
  const path = env.KITE_HARNESS_STATE_DIR || join(home(), ".local/state/kite/harnesses");
  return privateDir(path);
}

export function isHarnessStateDirManaged(
  stateDir: string | undefined,
  env: NodeJS.ProcessEnv = process.env,
): boolean {
  if (!stateDir) return false;
  const root = env.KITE_HARNESS_STATE_DIR || join(home(), ".local/state/kite/harnesses");
  return resolve(dirname(stateDir)) === resolve(root);
}

function fileFingerprint(path: string): ObjectValue | null {
  try {
    const info = statSync(path);
    let target = path;
    try {
      target = realpathSync(path);
    } catch {
      /* keep original path if realpath fails */
    }
    return {
      path,
      realpath: target,
      dev: info.dev,
      ino: info.ino,
      mode: info.mode,
      size: info.size,
      mtimeMs: info.mtimeMs,
      ctimeMs: info.ctimeMs,
    };
  } catch {
    return null;
  }
}

export function antigravityCatalogCachePath(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
): string {
  const baseCommand = command.filter((arg) => arg !== SKIP_PERMISSIONS);
  const pathFingerprints: [string, ObjectValue | null][] = [];
  const seen = new Set<string>();
  for (const arg of baseCommand) {
    if (!isAbsolute(arg) || seen.has(arg)) continue;
    seen.add(arg);
    if (existsSync(arg)) {
      pathFingerprints.push([arg, fileFingerprint(arg)]);
    }
  }
  const relevantEnv = Object.entries(env)
    .filter(([key]) => {
      if (key === "KITE_SESSION_ID" || key === "KITE_HARNESS_STATE_DIR") return false;
      return (
        key.startsWith("KITE_") ||
        key === "HOME" ||
        key === "GEMINI_API_KEY" ||
        key === "AGY_ADC_AUTH"
      );
    })
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const key = sha256(
    JSON.stringify({
      version: CATALOG_CACHE_VERSION,
      platform: process.platform,
      command: baseCommand,
      paths: pathFingerprints,
      defaults: RUNTIME_DEFAULTS.providers.antigravity ?? null,
      env: relevantEnv,
    }),
  );
  return join(catalogRootDir(env), `antigravity-catalog-${key}.json`);
}

function parseSessionSetting(raw: unknown): SessionSetting | undefined {
  if (raw === undefined || raw === null) return undefined;
  const row = object(raw);
  const id = string(row.id);
  const name = string(row.name);
  const currentValue = string(row.currentValue);
  const options = array(row.options).map((entry) => {
    const item = object(entry);
    return { value: string(item.value), name: string(item.name) };
  });
  if (options.length === 0 || options.length > 512) return undefined;
  if (!options.some((option) => option.value === currentValue)) return undefined;
  return { id, name, currentValue, options };
}

function parseModel(raw: unknown): Model {
  const row = object(raw);
  const supportedReasoningEfforts = array(row.supportedReasoningEfforts).map((entry) => {
    const item = object(entry);
    return {
      reasoningEffort: string(item.reasoningEffort),
      description: optionalString(item.description),
    };
  });
  const inputModalities = array(row.inputModalities).map(string);
  return {
    model: string(row.model),
    displayName: string(row.displayName),
    description: optionalString(row.description),
    hidden: row.hidden === true,
    isDefault: row.isDefault === true,
    inputModalities,
    supportedReasoningEfforts,
    defaultReasoningEffort: optionalString(row.defaultReasoningEffort),
  };
}

function parseSkills(raw: unknown): AntigravitySkillEntry[] {
  if (raw === undefined || raw === null) return [];
  const items: AntigravitySkillEntry[] = [];
  for (const entry of array(raw)) {
    if (items.length >= MAX_SKILLS) break;
    const row = object(entry);
    const name = optionalString(row.name).trim();
    const path = optionalString(row.path).trim();
    if (!name || !path) continue;
    items.push({
      name,
      description: optionalString(row.description).trim(),
      path,
      enabled: true,
    });
  }
  return items;
}

export function readAntigravityCatalogCache(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
  ttlMs: number = ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
): AntigravityCatalogSnapshot | null {
  try {
    const file = antigravityCatalogCachePath(command, env);
    if (!existsSync(file)) return null;
    const raw = object(readJson(file));
    if (raw.version !== CATALOG_CACHE_VERSION) return null;
    const age = Date.now() - Number(raw.at);
    if (!Number.isFinite(age) || age < 0 || age >= ttlMs) return null;
    const rawModels = array(raw.models);
    if (rawModels.length === 0 || rawModels.length > MAX_MODELS) return null;
    const models = rawModels.map(parseModel);
    const currentModel = string(raw.currentModel);
    const currentEffort = optionalString(raw.currentEffort);
    const active = models.find((m) => m.model === currentModel);
    if (!active) return null;
    const efforts = active.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    if (efforts.length > 0 && !efforts.includes(currentEffort)) return null;
    if (efforts.length === 0 && currentEffort !== "") return null;
    const mode = parseSessionSetting(raw.mode);
    const plan = optionalString(raw.plan).trim() || undefined;
    const skills = parseSkills(raw.skills);
    return {
      models,
      currentModel,
      currentEffort,
      ...(mode ? { mode } : {}),
      ...(plan ? { plan } : {}),
      skills,
    };
  } catch {
    return null;
  }
}

export function writeAntigravityCatalogCache(
  command: readonly string[],
  snapshot: AntigravityCatalogSnapshot,
  env: NodeJS.ProcessEnv = process.env,
): void {
  if (snapshot.models.length === 0 || !snapshot.currentModel) return;
  try {
    const file = antigravityCatalogCachePath(command, env);
    atomic(
      file,
      json({
        version: CATALOG_CACHE_VERSION,
        at: Date.now(),
        models: snapshot.models,
        currentModel: snapshot.currentModel,
        currentEffort: snapshot.currentEffort,
        ...(snapshot.mode ? { mode: snapshot.mode } : {}),
        ...(snapshot.plan ? { plan: snapshot.plan } : {}),
        skills: snapshot.skills,
      }),
    );
  } catch {
    /* catalog cache persistence is strictly best-effort */
  }
}

export function clearAntigravityCatalogCache(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
): void {
  try {
    rmSync(antigravityCatalogCachePath(command, env), { force: true });
  } catch {
    /* ignore missing or unwritable cache */
  }
}
