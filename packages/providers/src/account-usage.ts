import { existsSync } from "node:fs";
import { join } from "node:path";
import { type Json, json, type ObjectValue, object, optionalString, parse } from "@kite/protocol";
import { home, readJson, run } from "@kite/runtime";
import { RpcProcess } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { configuration } from "./harness";
import { readAntigravityUsage } from "./native/antigravity";

const ACCOUNT_LABEL_PROVIDERS = ["codex", "claude", "antigravity"] as const;
type UsageProvider = (typeof ACCOUNT_LABEL_PROVIDERS)[number];

export function sanitizeAccountLabel(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  if (!trimmed || trimmed.includes("@")) return undefined;
  const chars = [...trimmed];
  if (chars.length > 48) return undefined;
  for (const ch of chars) {
    const code = ch.charCodeAt(0);
    if (code < 32 || code === 127) return undefined;
  }
  return trimmed;
}

export function readAccountLabels(
  filePath = join(home(), ".config/kite/account-labels.json"),
): Partial<Record<UsageProvider, string>> {
  if (!existsSync(filePath)) return {};
  try {
    const saved = object(readJson(filePath, 16384, true));
    if (saved.version !== undefined && saved.version !== 1) return {};
    const rawLabels = optionalObject(saved.labels);
    const result: Partial<Record<UsageProvider, string>> = {};
    for (const provider of ACCOUNT_LABEL_PROVIDERS) {
      const label = sanitizeAccountLabel(rawLabels[provider]);
      if (label) result[provider] = label;
    }
    return result;
  } catch {
    // Missing, malformed, or non-0600 label files fail closed without disrupting usage probes.
    return {};
  }
}

function sanitizePlan(value: unknown): string | undefined {
  const cleaned = sanitizeAccountLabel(value);
  return cleaned;
}

export function parseClaudeAuthStatus(raw: unknown): ObjectValue {
  const row = object(raw);
  const loggedIn = row.loggedIn === true;
  const authMethod = optionalString(row.authMethod).trim().toLowerCase();
  const apiProvider = sanitizePlan(row.apiProvider);
  const subscriptionType = sanitizePlan(row.subscriptionType);
  if (!loggedIn || authMethod === "none" || !authMethod) {
    return { account: { account: null } };
  }
  if (authMethod === "claude.ai" || authMethod === "oauth") {
    return {
      account: {
        account: {
          type: "claude",
          ...(subscriptionType ? { planType: subscriptionType } : {}),
        },
      },
      limits: {
        rateLimits: {},
        unavailable: "noData",
      },
    };
  }
  const planType = apiProvider || sanitizePlan(row.authMethod);
  return {
    account: {
      account: {
        type: "claude_api",
        ...(planType ? { planType } : {}),
      },
    },
  };
}

async function claudeUsage(bin: string): Promise<ObjectValue> {
  const { stdout } = await run([bin, "auth", "status", "--json"], {
    timeout: 4_000,
    allowFailure: true,
  });
  const text = stdout.toString("utf8").trim();
  if (!text) return { account: { account: null } };
  return parseClaudeAuthStatus(parse(text));
}

async function codexUsage(bin: string): Promise<ObjectValue> {
  const rpc = new RpcProcess(
    [bin, "-c", "check_for_update_on_startup=false", "app-server", "--listen", "stdio://"],
    home(),
  );
  try {
    await rpc.call(
      "initialize",
      { clientInfo: { name: "kite-quota", version: "1" }, capabilities: { experimentalApi: true } },
      4_000,
    );
    rpc.write({ method: "initialized" });
    const response = object(await rpc.call("account/read", { refreshToken: false }, 4_000));
    const account = optionalObject(response.account);
    const type = optionalString(account.type);
    const planType = optionalString(account.planType);
    const limits =
      type === "chatgpt" ? await rpc.call("account/rateLimits/read", {}, 10_000) : undefined;
    return {
      account: { account: type ? { type, ...(planType ? { planType } : {}) } : null },
      limits,
    };
  } finally {
    rpc.close();
  }
}

export async function readHostAccountUsage(): Promise<Json[]> {
  const labels = readAccountLabels();
  const collect = async (
    provider: UsageProvider,
    read: () => Promise<ObjectValue>,
  ): Promise<Json> => {
    const label = labels[provider];
    try {
      return json({
        provider,
        ...(label ? { account_label: label } : {}),
        ...(await read()),
      });
    } catch {
      return label ? { provider, account_label: label } : { provider };
    }
  };
  const requests: Promise<Json>[] = [];
  const codex = Bun.which("codex");
  if (codex) requests.push(collect("codex", () => codexUsage(codex)));
  if (process.env.KITE_ENABLE_ANTIGRAVITY === "1") {
    requests.push(
      collect("antigravity", async () => ({
        account: { account: { type: "antigravity" } },
        limits: await readAntigravityUsage(configuration("antigravity").command, home()),
      })),
    );
  }
  const claude = Bun.which("claude");
  if (claude) requests.push(collect("claude", () => claudeUsage(claude)));
  return Promise.all(requests);
}
