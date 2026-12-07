import { createHash, randomBytes } from "node:crypto";

export interface SeedDoc {
  id?: string;
  project: string;
  title: string;
  text: string;
  published?: boolean;
  updatedAt?: string;
}

export interface StoredDoc {
  id: string;
  collectionId: string;
  title: string;
  text: string;
  url: string;
  updatedAt: string;
  publishedAt: string | null;
}

export interface StoredCollection {
  id: string;
  name: string;
  description: string;
}

export interface AuditEvent {
  method: string;
  timestamp: string;
  payload: Record<string, unknown>;
  resultDocId?: string;
  resultCount?: number;
}

export interface MockOutlineHandle {
  url: string;
  apiKey: string;
  auditLog: AuditEvent[];
  getDocs(): StoredDoc[];
  getCollections(): StoredCollection[];
  getProjectName(collectionId: string): string;
  reset(seedDocs?: SeedDoc[]): void;
  stop(): void;
}

export function extractKnowledgeIdMarker(text: string): string | null {
  const needle = "knowledge-id:";
  const idx = text.indexOf(needle);
  if (idx === -1) return null;
  const rest = text.slice(idx + needle.length).trimStart();
  const match = /^[A-Za-z0-9_-]+/.exec(rest);
  return match ? match[0] : null;
}

export function sha256Hex(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

function asRecord(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function hasCjk(text: string): boolean {
  return /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af]/.test(text);
}

/**
 * Simulates Outline's stock PostgreSQL `tsvector` search:
 * - Only searches published documents (`publishedAt !== null`).
 * - Tokenizes on whitespace/punctuation (English/simple parser), so contiguous
 *   CJK substrings inside longer Chinese phrases do not match unless they appear
 *   as an exact whitespace-delimited token.
 */
function matchesWeakCjkSearch(doc: StoredDoc, query: string, weakCjk: boolean): boolean {
  const q = query.trim().toLowerCase();
  if (!q) return false;
  const hay = `${doc.title} ${doc.text}`.toLowerCase();
  if (!weakCjk) return hay.includes(q);
  if (hasCjk(q)) {
    const hayTokens = new Set(
      hay
        .split(/[\s`*,.:;!?()[\]{}<>"'/\\|·—–-]+/)
        .map((t) => t.trim())
        .filter(Boolean),
    );
    const qTerms = q.split(/\s+/).filter(Boolean);
    return qTerms.length > 0 && qTerms.every((term) => hayTokens.has(term));
  }
  const qWords = q
    .split(/[\s`*,.;!?()[\]{}<>"'/\\|]+/)
    .map((w) => w.trim())
    .filter(Boolean);
  return qWords.length > 0 && qWords.every((w) => hay.includes(w));
}

export function startMockOutlineServer(options?: {
  weakCjk?: boolean;
  seedDocs?: SeedDoc[];
}): MockOutlineHandle {
  const weakCjk = options?.weakCjk ?? true;
  const apiKey = `ol_api_eval_${randomBytes(8).toString("hex")}`;
  let nextColSeq = 1;
  let nextDocSeq = 1;
  let collections: StoredCollection[] = [];
  let docs: StoredDoc[] = [];
  const auditLog: AuditEvent[] = [];

  const ensureCollection = (name: string): StoredCollection => {
    const clean = name.trim() || "global";
    const existing = collections.find((c) => c.name.toLowerCase() === clean.toLowerCase());
    if (existing) return existing;
    const created: StoredCollection = {
      id: `col-${nextColSeq++}`,
      name: clean,
      description: `Shared knowledge collection for project \`${clean}\``,
    };
    collections.push(created);
    return created;
  };

  const seed = (items: SeedDoc[] = []): void => {
    collections = [];
    docs = [];
    auditLog.length = 0;
    nextColSeq = 1;
    nextDocSeq = 1;
    for (const item of items) {
      const col = ensureCollection(item.project);
      const docId = item.id?.trim() || `doc-${nextDocSeq++}`;
      const ts = item.updatedAt?.trim() || new Date().toISOString();
      const published = item.published ?? true;
      docs.push({
        id: docId,
        collectionId: col.id,
        title: item.title,
        text: item.text,
        url: `/doc/${docId}`,
        updatedAt: ts,
        publishedAt: published ? ts : null,
      });
    }
  };

  seed(options?.seedDocs ?? []);

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/_health") {
        return new Response("OK", { status: 200 });
      }
      if (!url.pathname.startsWith("/api/")) {
        return Response.json({ ok: false, error: "not_found" }, { status: 404 });
      }
      const auth = req.headers.get("authorization") ?? "";
      if (auth !== `Bearer ${apiKey}`) {
        return Response.json({ ok: false, error: "unauthorized" }, { status: 401 });
      }
      const method = url.pathname.slice("/api/".length);
      let payload: Record<string, unknown> = {};
      try {
        payload = asRecord(await req.json());
      } catch {
        payload = {};
      }
      const now = new Date().toISOString();

      switch (method) {
        case "collections.list": {
          const offset = Number(payload.offset ?? 0);
          const limit = Number(payload.limit ?? 100);
          const slice = collections.slice(offset, offset + limit);
          const nextPath =
            offset + slice.length < collections.length ? "/api/collections.list" : "";
          auditLog.push({ method, timestamp: now, payload, resultCount: slice.length });
          return Response.json({ ok: true, data: slice, pagination: { offset, limit, nextPath } });
        }
        case "collections.create": {
          const col = ensureCollection(asString(payload.name) || "global");
          auditLog.push({ method, timestamp: now, payload });
          return Response.json({ ok: true, data: col });
        }
        case "documents.list": {
          const cid = asString(payload.collectionId);
          const offset = Number(payload.offset ?? 0);
          const limit = Number(payload.limit ?? 100);
          const filtered = docs.filter((d) => !cid || d.collectionId === cid);
          const slice = filtered.slice(offset, offset + limit);
          const nextPath = offset + slice.length < filtered.length ? "/api/documents.list" : "";
          auditLog.push({ method, timestamp: now, payload, resultCount: slice.length });
          return Response.json({ ok: true, data: slice, pagination: { offset, limit, nextPath } });
        }
        case "documents.drafts": {
          const offset = Number(payload.offset ?? 0);
          const limit = Number(payload.limit ?? 100);
          const drafts = docs.filter((d) => d.publishedAt === null);
          const slice = drafts.slice(offset, offset + limit);
          const nextPath = offset + slice.length < drafts.length ? "/api/documents.drafts" : "";
          auditLog.push({ method, timestamp: now, payload, resultCount: slice.length });
          return Response.json({ ok: true, data: slice, pagination: { offset, limit, nextPath } });
        }
        case "documents.info": {
          const id = asString(payload.id);
          const found = docs.find((d) => d.id === id);
          auditLog.push({
            method,
            timestamp: now,
            payload,
            ...(found ? { resultDocId: found.id } : {}),
          });
          if (!found) {
            return Response.json({ ok: false, error: `document ${id} not found` }, { status: 404 });
          }
          return Response.json({ ok: true, data: found });
        }
        case "documents.search": {
          const query = asString(payload.query);
          const cid = asString(payload.collectionId);
          const limit = Math.min(25, Math.max(1, Number(payload.limit ?? 10)));
          const hits = docs
            .filter((d) => d.publishedAt !== null)
            .filter((d) => !cid || d.collectionId === cid)
            .filter((d) => matchesWeakCjkSearch(d, query, weakCjk))
            .slice(0, limit)
            .map((d) => ({
              document: d,
              context: d.text.slice(0, 160).replace(/\s+/g, " "),
            }));
          auditLog.push({ method, timestamp: now, payload, resultCount: hits.length });
          return Response.json({ ok: true, data: hits });
        }
        case "documents.create": {
          const cid = asString(payload.collectionId) || ensureCollection("global").id;
          const publish = payload.publish !== false;
          const docId = `doc-${nextDocSeq++}`;
          const created: StoredDoc = {
            id: docId,
            collectionId: cid,
            title: asString(payload.title),
            text: asString(payload.text),
            url: `/doc/${docId}`,
            updatedAt: now,
            publishedAt: publish ? now : null,
          };
          docs.push(created);
          auditLog.push({ method, timestamp: now, payload, resultDocId: docId });
          return Response.json({ ok: true, data: created });
        }
        case "documents.update": {
          const id = asString(payload.id);
          const target = docs.find((d) => d.id === id);
          if (!target) {
            auditLog.push({ method, timestamp: now, payload });
            return Response.json({ ok: false, error: `document ${id} not found` }, { status: 404 });
          }
          if (typeof payload.title === "string") target.title = payload.title;
          if (typeof payload.text === "string") target.text = payload.text;
          if (typeof payload.collectionId === "string" && payload.collectionId) {
            target.collectionId = payload.collectionId;
          }
          if (typeof payload.publish === "boolean") {
            target.publishedAt = payload.publish ? now : null;
          }
          target.updatedAt = now;
          auditLog.push({ method, timestamp: now, payload, resultDocId: target.id });
          return Response.json({ ok: true, data: target });
        }
        case "documents.delete": {
          const id = asString(payload.id);
          const before = docs.length;
          docs = docs.filter((d) => d.id !== id);
          auditLog.push({ method, timestamp: now, payload, resultDocId: id });
          return Response.json({
            ok: before !== docs.length,
            data: { deleted: before !== docs.length },
          });
        }
        default:
          return Response.json({ ok: false, error: `unknown method ${method}` }, { status: 400 });
      }
    },
  });

  return {
    url: `http://127.0.0.1:${server.port}`,
    apiKey,
    auditLog,
    getDocs: () => docs.map((d) => ({ ...d })),
    getCollections: () => collections.map((c) => ({ ...c })),
    getProjectName: (collectionId: string) =>
      collections.find((c) => c.id === collectionId)?.name ?? "global",
    reset: (seedDocs?: SeedDoc[]) => seed(seedDocs ?? []),
    stop: () => server.stop(true),
  };
}
