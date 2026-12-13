import { afterAll, expect, test } from "bun:test";
import { generateKeyPairSync, verify } from "node:crypto";
import { chmodSync, mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type Json, object, parse, string } from "@kite/protocol";
import {
  accessToken,
  deliver,
  ProviderResponseError,
  type PushTransport,
  payload,
  validatePushEndpoint,
  webhookPayload,
} from "../src/push";

const root = mkdtempSync(join(tmpdir(), "kite-push-test-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));
test("signs RS256 service assertions in memory and reuses a private token cache", async () => {
  const pair = generateKeyPairSync("rsa", { modulusLength: 2048 }),
    account = {
      client_email: "owned@example.test",
      private_key: pair.privateKey.export({ type: "pkcs8", format: "pem" }).toString(),
    },
    cache = join(root, "cache.json");
  let requests = 0;
  const transport: PushTransport = async (url, body) => {
    requests++;
    expect(url).toBe("https://oauth2.googleapis.com/token");
    const assertion = new URLSearchParams(body).get("assertion") || "",
      [header, claims, signature] = assertion.split(".");
    expect(object(parse(Buffer.from(string(header), "base64url").toString())).alg).toBe("RS256");
    expect(object(parse(Buffer.from(string(claims), "base64url").toString())).iss).toBe(
      account.client_email,
    );
    expect(
      verify(
        "RSA-SHA256",
        Buffer.from(`${header}.${claims}`),
        pair.publicKey,
        Buffer.from(string(signature), "base64url"),
      ),
    ).toBe(true);
    return { access_token: "owned-token", expires_in: 3600 };
  };
  expect(await accessToken(account, cache, transport)).toBe("owned-token");
  expect(await accessToken(account, cache, transport)).toBe("owned-token");
  expect(requests).toBe(1);
  expect(statSync(cache).mode & 0o777).toBe(0o600);
});
test("push stops on an invalidated device without returning provider secrets", async () => {
  const file = join(root, "account.json"),
    cache = join(root, "delivery-cache.json"),
    account = { project_id: "owned-project", client_email: "owned@example.test" };
  writeFileSync(file, JSON.stringify(account), { mode: 0o600 });
  writeFileSync(
    cache,
    JSON.stringify({
      email: account.client_email,
      expires: Math.floor(Date.now() / 1000) + 3600,
      token: "owned-token",
    }),
    { mode: 0o600 },
  );
  let requests = 0;
  const transport: PushTransport = async (url, _body, headers) => {
    requests++;
    expect(url).toBe("https://fcm.googleapis.com/v1/projects/owned-project/messages:send");
    expect(headers.Authorization).toBe("Bearer owned-token");
    throw new ProviderResponseError({
      error: { details: [{ errorCode: "UNREGISTERED", token: "provider-secret" }] },
    });
  };
  const event = {
    id: "a".repeat(64),
    kind: "completed",
    session_id: "owned-session",
    created_ms: 123,
  };
  const value: Json = await deliver(
    file,
    cache,
    {
      subscription: { host_id: "owned", token: "owned-device", project_id: "owned-project" },
      events: [event, { ...event, id: "b".repeat(64) }],
    },
    transport,
  );
  expect(value).toEqual({ results: [{ id: event.id, status: "unregistered" }] });
  expect(requests).toBe(1);
  expect(JSON.stringify(value)).not.toContain("provider-secret");
});

test("self-hosted push endpoints allow only https or loopback/Tailscale http", () => {
  for (const valid of [
    "https://ntfy.example.com/kite-topic",
    "http://127.0.0.1:8080/kite-topic",
    "http://localhost:8080/kite-topic",
    "http://[::1]:8080/kite-topic",
    "http://100.64.0.1:8080/kite-topic",
    "http://100.127.255.254/kite-topic",
    "http://[fd7a:115c:a1e0::1]:8080/kite-topic",
    "http://ntfy.taild36e05.ts.net/kite-topic",
  ]) {
    expect(validatePushEndpoint(valid, "ntfy").toString()).toBe(new URL(valid).toString());
    expect(validatePushEndpoint(valid, "unifiedpush").toString()).toBe(new URL(valid).toString());
  }
  expect(validatePushEndpoint("https://up.example.com/", "unifiedpush").hostname).toBe(
    "up.example.com",
  );
  expect(() => validatePushEndpoint("https://ntfy.example.com/", "ntfy")).toThrow("topic");

  for (const invalid of [
    "http://example.com/topic",
    "http://192.168.1.20/topic",
    "http://10.0.0.5/topic",
    "http://169.254.169.254/latest",
    "http://100.63.255.255/topic",
    "http://100.128.0.1/topic",
    "http://.ts.net/topic",
    "ftp://ntfy.example.com/topic",
    "https://user:pass@ntfy.example.com/topic",
    "https://ntfy.example.com/topic#frag",
    "https://ntfy.example.com/topic with space",
  ]) {
    expect(() => validatePushEndpoint(invalid, "ntfy")).toThrow();
    expect(() => validatePushEndpoint(invalid, "unifiedpush")).toThrow();
  }
});

test("push payloads default to lockscreen-safe generic mode and opt-in labels omit secrets/bodies", () => {
  const event = {
    id: "c".repeat(64),
    kind: "attention",
    session_id: "sess-1",
    created_ms: 456,
    title: "Refactor auth",
    prompt: "secret user prompt",
    command: "rm -rf /tmp/x",
    body: "terminal output",
  };
  const genericFcm = payload({ host_id: "h1", token: "tok-12345678" }, event);
  expect(genericFcm).toEqual({
    message: {
      token: "tok-12345678",
      data: {
        kite_notice_id: `h1/${"c".repeat(64)}`,
        kite_kind: "attention",
        kite_session_id: "sess-1",
        kite_created_ms: "456",
      },
      android: {
        priority: "HIGH",
        ttl: "3600s",
        restricted_package_name: "io.github.wenshiqi0.kite",
      },
    },
  });

  const genericWebhook = webhookPayload({ host_id: "h1", host_label: "Workbox" }, event);
  expect(genericWebhook).toEqual({
    version: 1,
    kite_notice_id: `h1/${"c".repeat(64)}`,
    kind: "attention",
    host_id: "h1",
    session_id: "sess-1",
    created_ms: 456,
  });
  expect(JSON.stringify(genericWebhook)).not.toContain("Refactor auth");
  expect(JSON.stringify(genericWebhook)).not.toContain("Workbox");
  expect(JSON.stringify(genericWebhook)).not.toContain("secret user prompt");
  expect(JSON.stringify(genericWebhook)).not.toContain("rm -rf");

  const labeledWebhook = webhookPayload(
    { host_id: "h1", host_label: "Workbox", privacy_mode: "labels" },
    event,
  );
  expect(labeledWebhook).toEqual({
    version: 1,
    kite_notice_id: `h1/${"c".repeat(64)}`,
    kind: "attention",
    host_id: "h1",
    session_id: "sess-1",
    created_ms: 456,
    host_label: "Workbox",
    session_title: "Refactor auth",
  });
  expect(JSON.stringify(labeledWebhook)).not.toContain("secret user prompt");
  expect(JSON.stringify(labeledWebhook)).not.toContain("terminal output");
});

test("self-hosted ntfy and unifiedpush deliver with bounded retries, optional bearer token, and 410 removal", async () => {
  const pushCfg = join(root, "push.json");
  writeFileSync(pushCfg, JSON.stringify({ version: 1, bearer_token: "super-secret-bearer" }), {
    mode: 0o600,
  });
  const event = {
    id: "d".repeat(64),
    kind: "question",
    session_id: "sess-2",
    created_ms: 789,
    title: "中文标题",
  };

  // ntfy with 1 transient 503 followed by 200 success + ASCII-safe header + bearer auth
  let attempts = 0;
  let capturedHeaders: Record<string, string> = {};
  let capturedBody = "";
  const flakyTransport: PushTransport = async (_url, body, headers) => {
    attempts++;
    capturedHeaders = headers;
    capturedBody = body;
    if (attempts === 1) throw new ProviderResponseError({ error: "temporary" }, 503);
    return { ok: true };
  };
  const ntfyRes = await deliver(
    pushCfg,
    "",
    {
      subscription: {
        channel: "ntfy",
        host_id: "h2",
        endpoint: "http://100.68.139.34:8080/kite-alerts",
        privacy_mode: "labels",
        host_label: "主机一",
      },
      events: [event],
    },
    flakyTransport,
    { maxAttempts: 2, retryDelayMs: 0 },
  );
  expect(ntfyRes).toEqual({ results: [{ id: event.id, status: "sent" }] });
  expect(attempts).toBe(2);
  expect(capturedHeaders.Authorization).toBe("Bearer super-secret-bearer");
  expect(capturedHeaders["X-Title"]).toBe("Kite");
  expect(capturedHeaders["X-Priority"]).toBe("high");
  expect(capturedHeaders["X-Tags"]).toBe("question");
  expect(JSON.parse(capturedBody)).toMatchObject({
    version: 1,
    kind: "question",
    host_label: "主机一",
    session_title: "中文标题",
  });
  expect(JSON.stringify(ntfyRes)).not.toContain("super-secret-bearer");

  // unifiedpush 410 Gone immediately marks unregistered without retrying
  let goneAttempts = 0;
  const goneRes = await deliver(
    "",
    "",
    {
      subscription: {
        channel: "unifiedpush",
        host_id: "h2",
        endpoint: "https://up.example.com/push/abc123",
      },
      events: [event, { ...event, id: "e".repeat(64) }],
    },
    async () => {
      goneAttempts++;
      throw new ProviderResponseError({ detail: "leaked-internal-token" }, 410);
    },
    { maxAttempts: 3, retryDelayMs: 0 },
  );
  expect(goneRes).toEqual({ results: [{ id: event.id, status: "unregistered" }] });
  expect(goneAttempts).toBe(1);
  expect(JSON.stringify(goneRes)).not.toContain("leaked-internal-token");

  // Reject world-readable push.json credentials
  chmodSync(pushCfg, 0o644);
  await expect(
    deliver(
      pushCfg,
      "",
      {
        subscription: {
          channel: "unifiedpush",
          host_id: "h2",
          endpoint: "https://up.example.com/push/abc123",
        },
        events: [event],
      },
      async () => ({ ok: true }),
    ),
  ).rejects.toThrow();
});
