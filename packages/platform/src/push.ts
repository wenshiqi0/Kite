import { createSign } from "node:crypto";
import {
  array,
  check,
  integer,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  string,
} from "@kite/protocol";
import { atomic, bounded, readJson, sleep } from "@kite/runtime";

const TOKEN_URL = "https://oauth2.googleapis.com/token",
  SCOPE = "https://www.googleapis.com/auth/firebase.messaging",
  EVENT_KINDS = new Set(["completed", "attention", "question", "failed"]),
  MAX_ENDPOINT_LENGTH = 2048;

export type PushChannel = "fcm" | "ntfy" | "unifiedpush";
export type PushPrivacyMode = "generic" | "labels";

export class ProviderResponseError extends Error {
  constructor(
    readonly data: Json,
    readonly status?: number,
  ) {
    super("push provider rejected request");
  }
}
async function post(url: string, body: string, headers: Record<string, string>): Promise<Json> {
  const response = await fetch(url, {
    method: "POST",
    body,
    headers,
    signal: AbortSignal.timeout(8000),
    redirect: "error",
  });
  check(response.body, "provider response missing");
  const raw = (await bounded(response.body, 65536)).toString();
  let data: Json;
  try {
    data = JSON.parse(raw) as Json;
  } catch {
    throw new Error("invalid push provider response");
  }
  if (!response.ok) throw new ProviderResponseError(data, response.status);
  return data;
}
async function postWebhook(
  url: string,
  body: string,
  headers: Record<string, string>,
): Promise<Json> {
  const response = await fetch(url, {
    method: "POST",
    body,
    headers,
    signal: AbortSignal.timeout(8000),
    redirect: "error",
  });
  const raw = response.body ? (await bounded(response.body, 65536)).toString() : "";
  let data: Json = null;
  if (raw.trim()) {
    try {
      data = JSON.parse(raw) as Json;
    } catch {
      data = null;
    }
  }
  if (!response.ok) throw new ProviderResponseError(data, response.status);
  return data ?? { ok: true };
}
export type PushTransport = (
  url: string,
  body: string,
  headers: Record<string, string>,
) => Promise<Json>;
export interface DeliverOptions {
  maxAttempts?: number;
  retryDelayMs?: number;
}
export function isLoopbackOrTailscaleHost(rawHost: string): boolean {
  const host = rawHost.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host) return false;
  if (host === "localhost" || host === "::1") return true;
  if (/^\d+\.\d+\.\d+\.\d+$/.test(host)) {
    const parts = host.split(".").map(Number);
    if (parts.length !== 4 || parts.some((p) => !Number.isInteger(p) || p < 0 || p > 255))
      return false;
    const [a, b] = parts;
    if (a === 127) return true;
    if (a === 100 && b !== undefined && b >= 64 && b <= 127) return true;
    return false;
  }
  if (host.startsWith("fd7a:115c:a1e0:")) return true;
  if (
    host.endsWith(".ts.net") &&
    host.length > ".ts.net".length &&
    !host.startsWith(".") &&
    !host.includes("..") &&
    /^[a-z0-9.-]+$/.test(host)
  )
    return true;
  return false;
}
function hasControlOrSpace(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code <= 32 || code === 127) return true;
  }
  return false;
}
function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 32 || code === 127) return true;
  }
  return false;
}
function hasHeaderBreak(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code === 0 || code === 10 || code === 13) return true;
  }
  return false;
}
export function validatePushEndpoint(endpoint: string, channel: "ntfy" | "unifiedpush"): URL {
  check(
    typeof endpoint === "string" &&
      endpoint.length > 0 &&
      endpoint.length <= MAX_ENDPOINT_LENGTH &&
      !hasControlOrSpace(endpoint),
    "invalid push endpoint",
  );
  let url: URL;
  try {
    url = new URL(endpoint);
  } catch {
    throw new Error("invalid push endpoint");
  }
  check(
    !url.username && !url.password && !url.hash && Boolean(url.hostname),
    "invalid push endpoint",
  );
  const https = url.protocol === "https:",
    allowedHttp = url.protocol === "http:" && isLoopbackOrTailscaleHost(url.hostname);
  check(https || allowedHttp, "push endpoint must use https or loopback/tailscale http");
  if (channel === "ntfy") {
    const segments = url.pathname.split("/").filter(Boolean);
    check(segments.length >= 1, "ntfy endpoint requires a topic path");
  }
  return url;
}
function sanitizeLabel(value: unknown, maxChars: number): string | undefined {
  if (typeof value !== "string") return undefined;
  let normalized = "";
  for (const ch of value) {
    const code = ch.charCodeAt(0);
    normalized += code < 32 || code === 127 ? " " : ch;
  }
  const cleaned = [...normalized.trim()].slice(0, maxChars).join("").trim();
  return cleaned || undefined;
}
function asciiHeaderLabel(value: string): string | undefined {
  let cleaned = "";
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code >= 0x20 && code <= 0x7e) cleaned += value[i];
  }
  cleaned = cleaned.trim();
  return /[A-Za-z0-9]/.test(cleaned) ? cleaned : undefined;
}
function resolvePrivacyMode(value: unknown): PushPrivacyMode {
  return value === "labels" ? "labels" : "generic";
}
function validateEventFields(
  subscription: ObjectValue,
  event: ObjectValue,
): {
  id: string;
  kind: string;
  hostId: string;
  sessionId: string;
  createdMs: number;
} {
  const id = string(event.id),
    kind = string(event.kind),
    hostId = string(subscription.host_id),
    sessionId = string(event.session_id),
    createdMs = integer(event.created_ms);
  check(/^[a-f0-9]{64}$/.test(id) && EVENT_KINDS.has(kind), "invalid event");
  check(/^[a-zA-Z0-9_-]{1,128}$/.test(hostId), "invalid host identity");
  check(
    sessionId.length > 0 && sessionId.length <= 128 && !hasControlChar(sessionId),
    "invalid session identity",
  );
  check(createdMs >= 0, "invalid event timestamp");
  return { id, kind, hostId, sessionId, createdMs };
}
export async function accessToken(
  account: ObjectValue,
  cache: string,
  transport: PushTransport = post,
): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  try {
    const saved = object(readJson(cache, 65536, true));
    if (saved.email === account.client_email && Number(saved.expires) > now + 60)
      return string(saved.token);
  } catch {
    /* renew token */
  }
  const encode = (v: unknown) => Buffer.from(JSON.stringify(v)).toString("base64url"),
    unsigned = `${encode({ alg: "RS256", typ: "JWT" })}.${encode({ iss: account.client_email, scope: SCOPE, aud: TOKEN_URL, iat: now, exp: now + 3600 })}`,
    signature = createSign("RSA-SHA256")
      .update(unsigned)
      .sign(string(account.private_key))
      .toString("base64url"),
    result = object(
      await transport(
        TOKEN_URL,
        new URLSearchParams({
          grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
          assertion: `${unsigned}.${signature}`,
        }).toString(),
        { "Content-Type": "application/x-www-form-urlencoded" },
      ),
    ),
    token = string(result.access_token);
  check(token.length > 0 && token.length <= 8192, "invalid access token");
  atomic(cache, {
    email: account.client_email,
    token,
    expires: now + Math.min(3600, integer(result.expires_in)),
  });
  return token;
}
export function payload(subscription: ObjectValue, event: ObjectValue): Json {
  const { id, kind, hostId, sessionId, createdMs } = validateEventFields(subscription, event),
    privacy = resolvePrivacyMode(subscription.privacy_mode),
    data: Record<string, string> = {
      kite_notice_id: `${hostId}/${id}`,
      kite_kind: kind,
      kite_session_id: sessionId,
      kite_created_ms: String(createdMs),
    };
  if (privacy === "labels") {
    const hostLabel = sanitizeLabel(subscription.host_label, 64),
      sessionTitle = sanitizeLabel(event.title, 120);
    if (hostLabel) data.kite_host_label = hostLabel;
    if (sessionTitle) data.kite_session_title = sessionTitle;
  }
  return {
    message: {
      token: subscription.token,
      data,
      android: {
        priority: "HIGH",
        ttl: "3600s",
        restricted_package_name: "io.github.wenshiqi0.kite",
      },
    },
  };
}
export function webhookPayload(subscription: ObjectValue, event: ObjectValue): ObjectValue {
  const { id, kind, hostId, sessionId, createdMs } = validateEventFields(subscription, event),
    privacy = resolvePrivacyMode(subscription.privacy_mode),
    body: ObjectValue = {
      version: 1,
      kite_notice_id: `${hostId}/${id}`,
      kind,
      host_id: hostId,
      session_id: sessionId,
      created_ms: createdMs,
    };
  if (privacy === "labels") {
    const hostLabel = sanitizeLabel(subscription.host_label, 64),
      sessionTitle = sanitizeLabel(event.title, 120);
    if (hostLabel) body.host_label = hostLabel;
    if (sessionTitle) body.session_title = sessionTitle;
  }
  return body;
}
function webhookHeaders(
  channel: "ntfy" | "unifiedpush",
  subscription: ObjectValue,
  event: ObjectValue,
  bearerToken?: string,
): Record<string, string> {
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "User-Agent": "kite-host-push/1",
  };
  if (bearerToken) headers.Authorization = `Bearer ${bearerToken}`;
  if (channel === "ntfy") {
    const kind = optionalString(event.kind),
      privacy = resolvePrivacyMode(subscription.privacy_mode),
      hostLabel = privacy === "labels" ? sanitizeLabel(subscription.host_label, 64) : undefined,
      asciiLabel = hostLabel ? asciiHeaderLabel(hostLabel) : undefined;
    headers["X-Title"] = asciiLabel ? `Kite - ${asciiLabel}` : "Kite";
    headers["X-Priority"] =
      kind === "attention" || kind === "question" || kind === "failed" ? "high" : "default";
    headers["X-Tags"] =
      kind === "attention"
        ? "bell"
        : kind === "question"
          ? "question"
          : kind === "failed"
            ? "warning"
            : "white_check_mark";
  }
  return headers;
}
function readHostBearerToken(configFile: string): string | undefined {
  if (!configFile) return undefined;
  const saved = object(readJson(configFile, 65536, true)),
    token = saved.bearer_token;
  if (token === undefined || token === null || token === "") return undefined;
  const value = string(token);
  check(value.length <= 4096 && !hasHeaderBreak(value), "invalid push bearer token");
  return value;
}
function resolveChannel(subscription: ObjectValue): PushChannel {
  const raw = subscription.channel;
  if (raw === undefined || raw === null || raw === "fcm") return "fcm";
  if (raw === "ntfy" || raw === "unifiedpush") return raw;
  throw new Error("unsupported push channel");
}
async function deliverWebhook(
  channel: "ntfy" | "unifiedpush",
  configFile: string,
  subscription: ObjectValue,
  events: Json[],
  transport: PushTransport,
  options: DeliverOptions = {},
): Promise<Json> {
  const endpoint = validatePushEndpoint(string(subscription.endpoint), channel).toString(),
    bearerToken = readHostBearerToken(configFile),
    maxAttempts = Math.min(3, Math.max(1, options.maxAttempts ?? 2)),
    retryDelayMs = Math.min(1000, Math.max(0, options.retryDelayMs ?? 250)),
    results: ObjectValue[] = [];
  for (const value of events) {
    const event = object(value),
      body = JSON.stringify(webhookPayload(subscription, event)),
      headers = webhookHeaders(channel, subscription, event, bearerToken);
    let status = "retry";
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        await transport(endpoint, body, headers);
        status = "sent";
        break;
      } catch (error) {
        if (error instanceof ProviderResponseError) {
          if (error.status === 404 || error.status === 410) {
            status = "unregistered";
            break;
          }
          if (
            error.status !== undefined &&
            error.status >= 400 &&
            error.status < 500 &&
            error.status !== 429
          ) {
            status = "retry";
            break;
          }
        }
        status = "retry";
        if (attempt < maxAttempts && retryDelayMs > 0) await sleep(retryDelayMs * attempt);
      }
    }
    results.push({ id: event.id, status });
    if (status !== "sent") break;
  }
  return { results };
}
export async function deliver(
  accountFile: string,
  cache: string,
  job: ObjectValue,
  transport?: PushTransport,
  options?: DeliverOptions,
): Promise<Json> {
  const subscription = object(job.subscription),
    events = array(job.events),
    channel = resolveChannel(subscription);
  check(events.length <= 16, "push batch too large");
  if (channel === "ntfy" || channel === "unifiedpush") {
    return deliverWebhook(
      channel,
      accountFile,
      subscription,
      events,
      transport ?? postWebhook,
      options,
    );
  }
  const fcmTransport = transport ?? post,
    account = object(readJson(accountFile, 65536, true)),
    project = string(account.project_id);
  check(
    /^[a-z][a-z0-9-]{4,62}$/.test(project) && subscription.project_id === project,
    "Firebase project mismatch",
  );
  const token = await accessToken(account, cache, fcmTransport),
    results: ObjectValue[] = [];
  for (const value of events) {
    const event = object(value);
    let status = "sent";
    try {
      await fcmTransport(
        `https://fcm.googleapis.com/v1/projects/${project}/messages:send`,
        JSON.stringify(payload(subscription, event)),
        { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      );
    } catch (error) {
      let removed = false;
      try {
        if (error instanceof ProviderResponseError)
          removed = array(object(object(error.data).error).details ?? [])
            .map(object)
            .some((r) => r.errorCode === "UNREGISTERED");
      } catch {
        /* return no provider details */
      }
      status = removed ? "unregistered" : "retry";
    }
    results.push({ id: event.id, status });
    if (status !== "sent") break;
  }
  return { results };
}
