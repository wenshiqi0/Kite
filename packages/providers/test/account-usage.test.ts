import { afterEach, beforeEach, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  parseClaudeAuthStatus,
  readAccountLabels,
  sanitizeAccountLabel,
} from "../src/account-usage";

let root = "";
beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "kite-usage-test-"));
});
afterEach(() => {
  rmSync(root, { recursive: true, force: true });
});

test("parseClaudeAuthStatus strips emails/orgIds and maps auth methods honestly", () => {
  const signedOut = parseClaudeAuthStatus({
    loggedIn: false,
    authMethod: "none",
    apiProvider: "firstParty",
  });
  expect(signedOut).toEqual({ account: { account: null } });

  const sub = parseClaudeAuthStatus({
    loggedIn: true,
    authMethod: "claude.ai",
    subscriptionType: "max",
    email: "secret-user@example.com",
    orgId: "org_secret_123",
    orgName: "Private Org",
  });
  expect(sub).toEqual({
    account: { account: { type: "claude", planType: "max" } },
    limits: { rateLimits: {}, unavailable: "noData" },
  });
  const subText = JSON.stringify(sub);
  expect(subText).not.toContain("secret-user");
  expect(subText).not.toContain("org_secret_123");
  expect(subText).not.toContain("Private Org");

  const apiKey = parseClaudeAuthStatus({
    loggedIn: true,
    authMethod: "api_key",
    apiProvider: "bedrock",
    email: "nope@example.com",
  });
  expect(apiKey).toEqual({
    account: { account: { type: "claude_api", planType: "bedrock" } },
  });
  expect(JSON.stringify(apiKey)).not.toContain("nope@example.com");
});

test("account-labels.json enforces 0600 non-symlink and rejects emails/control chars", () => {
  const file = join(root, "account-labels.json");
  expect(readAccountLabels(file)).toEqual({});

  writeFileSync(
    file,
    JSON.stringify({
      version: 1,
      labels: {
        codex: "  Personal Pro  ",
        claude: "user@example.com",
        antigravity: "Lab\nBreak",
      },
    }),
    { mode: 0o600 },
  );
  expect(readAccountLabels(file)).toEqual({ codex: "Personal Pro" });
  expect(sanitizeAccountLabel("a".repeat(49))).toBeUndefined();
  expect(sanitizeAccountLabel("a".repeat(48))).toBe("a".repeat(48));

  // World-readable file fails closed
  chmodSync(file, 0o644);
  expect(readAccountLabels(file)).toEqual({});

  // Symlink fails closed
  chmodSync(file, 0o600);
  const link = join(root, "link.json");
  symlinkSync(file, link);
  expect(readAccountLabels(link)).toEqual({});
});
