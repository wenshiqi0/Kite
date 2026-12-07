#!/usr/bin/env bun
/**
 * Faithful v1 Outline MCP baseline shim replicating `origin/main:crates/kite-setup/src/outline.rs:1479-1917`
 * for controlled v1 vs v2 A/B evaluation against the same Mock Outline HTTP server.
 */
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { createInterface } from "node:readline";

interface Config {
  url: string;
  apiKey: string;
}

function asRecord(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

function asString(v: unknown): string {
  return typeof v === "string" ? v : "";
}

function sha256Hex(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

function extractKid(text: string): string | null {
  const idx = text.indexOf("knowledge-id:");
  if (idx === -1) return null;
  const match = /^[A-Za-z0-9_-]+/.exec(text.slice(idx + "knowledge-id:".length).trimStart());
  return match ? match[0] : null;
}

function formatV1Markdown(
  id: string,
  status: string,
  project: string,
  author: string,
  tags: string[],
  sources: string[],
  body: string,
): string {
  const header = [
    `> **Knowledge Metadata** · \`knowledge-id: ${id}\``,
    `> - **Status**: \`${status}\` · **Project**: \`${project}\` · **Author**: \`${author}\``,
  ];
  if (tags.length > 0) {
    header.push(`> - **Tags**: ${tags.map((t) => `\`${t}\``).join(", ")}`);
  }
  // Faithful to v1 bug: updated was hardcoded to "" on submit, so no Updated line.
  if (sources.length > 0) {
    header.push("> - **Sources**:");
    for (const s of sources) header.push(`>   - ${s}`);
  }
  return `${header.join("\n")}\n\n---\n\n${body.trim()}\n`;
}

function loadConfig(): Config {
  const args = process.argv.slice(2);
  let cfgPath = "";
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--config" && args[i + 1]) {
      cfgPath = args[i + 1] ?? "";
      i++;
    }
  }
  if (cfgPath) {
    const parsed = JSON.parse(readFileSync(cfgPath, "utf8")) as Config;
    return { url: parsed.url.replace(/\/+$/, ""), apiKey: parsed.apiKey.trim() };
  }
  const url = (process.env.OUTLINE_URL ?? "").trim().replace(/\/+$/, "");
  const apiKey = (process.env.OUTLINE_API_KEY ?? "").trim();
  if (!url || !apiKey) throw new Error("v1-mcp requires --config or OUTLINE_URL/OUTLINE_API_KEY");
  return { url, apiKey };
}

async function rpc(
  cfg: Config,
  method: string,
  payload: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const res = await fetch(`${cfg.url}/api/${method}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${cfg.apiKey}`,
      "content-type": "application/json",
    },
    body: JSON.stringify(payload),
  });
  const data = asRecord(await res.json());
  if (!res.ok || data.ok === false) {
    throw new Error(`Outline API ${method} failed: ${JSON.stringify(data)}`);
  }
  return data;
}

async function paginate(
  cfg: Config,
  method: string,
  extra?: Record<string, unknown>,
): Promise<Record<string, unknown>[]> {
  const items: Record<string, unknown>[] = [];
  let offset = 0;
  for (;;) {
    const resp = await rpc(cfg, method, { ...(extra ?? {}), offset, limit: 100 });
    const batch = Array.isArray(resp.data) ? resp.data.map(asRecord) : [];
    items.push(...batch);
    const nextPath = asString(asRecord(resp.pagination).nextPath);
    if (batch.length === 0 || !nextPath) break;
    offset += batch.length;
  }
  return items;
}

async function ensureCollection(cfg: Config, project: string): Promise<string> {
  const cols = await paginate(cfg, "collections.list");
  for (const col of cols) {
    if (asString(col.name).trim().toLowerCase() === project.trim().toLowerCase()) {
      return asString(col.id);
    }
  }
  const created = await rpc(cfg, "collections.create", {
    name: project,
    description: `Shared knowledge collection for project \`${project}\``,
    permission: "read_write",
  });
  return asString(asRecord(created.data).id);
}

async function findDoc(cfg: Config, id: string): Promise<Record<string, unknown>> {
  try {
    const resp = await rpc(cfg, "documents.info", { id });
    if (resp.data) return asRecord(resp.data);
  } catch {
    // fallback to search
  }
  const hits = await rpc(cfg, "documents.search", { query: id, limit: 25 });
  const arr = Array.isArray(hits.data) ? hits.data : [];
  for (const row of arr) {
    const r = asRecord(row);
    const doc = r.document ? asRecord(r.document) : r;
    if (extractKid(asString(doc.text)) === id) return doc;
  }
  throw new Error(`knowledge entry \`${id}\` not found`);
}

const TOOLS = [
  {
    name: "search",
    description:
      "Find shared knowledge in Outline by keywords (Chinese supported). Returns matching documents, projects, statuses, and revisions.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string" },
        project: { type: ["string", "null"], default: null },
        limit: { type: "integer", default: 10 },
        include_deprecated: { type: "boolean", default: false },
      },
      required: ["query"],
    },
  },
  {
    name: "read",
    description:
      "Read a complete shared-knowledge document and its current SHA-256 revision from Outline by Outline document ID or knowledge-id.",
    inputSchema: {
      type: "object",
      properties: { id: { type: "string" } },
      required: ["id"],
    },
  },
  {
    name: "submit",
    description:
      "Create or update sourced shared knowledge in Outline. To update an existing entry, pass `id` and `expected_revision` from `read`.",
    inputSchema: {
      type: "object",
      properties: {
        entry: {
          type: "object",
          properties: {
            id: { type: ["string", "null"], default: null },
            expected_revision: { type: ["string", "null"], default: null },
            idempotency_key: { type: "string" },
            title: { type: "string" },
            body: { type: "string" },
            project: { type: "string", default: "global" },
            status: { type: "string", enum: ["draft", "verified", "deprecated"], default: "draft" },
            author: { type: "string" },
            tags: { type: "array", items: { type: "string" } },
            sources: { type: "array", items: { type: "string" } },
          },
          required: ["title", "body", "author", "sources", "idempotency_key"],
        },
      },
      required: ["entry"],
    },
  },
];

async function handleTool(
  cfg: Config,
  idemCache: Map<string, Record<string, unknown>>,
  name: string,
  args: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const cols = await paginate(cfg, "collections.list").catch(() => []);
  const colIdToName = new Map<string, string>();
  for (const c of cols) colIdToName.set(asString(c.id), asString(c.name));

  if (name === "search") {
    const query = asString(args.query);
    if (!query) throw new Error("`query` is required");
    const limit = Math.min(25, Math.max(1, Number(args.limit ?? 10)));
    const includeDeprecated = Boolean(args.include_deprecated);
    const projectFilter = asString(args.project).trim();
    const req: Record<string, unknown> = { query, limit };
    if (projectFilter) {
      const col = cols.find(
        (c) => asString(c.name).trim().toLowerCase() === projectFilter.toLowerCase(),
      );
      if (!col) return { results: [] };
      req.collectionId = asString(col.id);
    }
    const resp = await rpc(cfg, "documents.search", req);
    const arr = Array.isArray(resp.data) ? resp.data : [];
    const results: Record<string, unknown>[] = [];
    for (const row of arr) {
      const r = asRecord(row);
      const doc = r.document ? asRecord(r.document) : r;
      const title = asString(doc.title);
      if (!includeDeprecated && title.startsWith("[DEPRECATED]")) continue;
      const text = asString(doc.text);
      const docId = asString(doc.id);
      results.push({
        id: extractKid(text) ?? docId,
        outline_id: docId,
        title,
        project: colIdToName.get(asString(doc.collectionId)) ?? "global",
        revision: sha256Hex(text),
        snippet: asString(r.context),
        url: `${cfg.url}${asString(doc.url)}`,
      });
    }
    return { results };
  }

  if (name === "read") {
    const id = asString(args.id);
    if (!id) throw new Error("`id` is required");
    const doc = await findDoc(cfg, id);
    const text = asString(doc.text);
    const docId = asString(doc.id);
    return {
      id: extractKid(text) ?? docId,
      outline_id: docId,
      title: asString(doc.title),
      project: colIdToName.get(asString(doc.collectionId)) ?? "global",
      revision: sha256Hex(text),
      body: text,
      updated_at: doc.updatedAt ?? null,
      url: `${cfg.url}${asString(doc.url)}`,
    };
  }

  if (name === "submit") {
    const entry = asRecord(args.entry);
    const idemKey = asString(entry.idempotency_key);
    if (!idemKey) throw new Error("`idempotency_key` is required");
    const cached = idemCache.get(idemKey);
    if (cached) return cached;

    const title = asString(entry.title);
    const body = asString(entry.body);
    const author = asString(entry.author);
    if (!title || !body || !author) throw new Error("`title`, `body`, and `author` are required");
    const project = asString(entry.project).trim() || "global";
    const status = asString(entry.status).trim() || "draft";
    const tags = Array.isArray(entry.tags)
      ? entry.tags.filter((x): x is string => typeof x === "string")
      : [];
    const sources = Array.isArray(entry.sources)
      ? entry.sources.filter((x): x is string => typeof x === "string")
      : [];
    if (sources.length === 0) throw new Error("at least one `sources` item is required");

    const requestedId = asString(entry.id).trim();
    const expectedRev = asString(entry.expected_revision).trim();
    const displayTitle =
      status === "deprecated" && !title.startsWith("[DEPRECATED]")
        ? `[DEPRECATED] ${title}`
        : title;
    const publish = status !== "draft";
    const colId = await ensureCollection(cfg, project);

    let docData: Record<string, unknown>;
    if (requestedId) {
      let existing: Record<string, unknown> | null = null;
      try {
        existing = await findDoc(cfg, requestedId);
      } catch {
        existing = null;
      }
      if (existing) {
        const curText = asString(existing.text);
        const curRev = sha256Hex(curText);
        if (expectedRev && expectedRev !== curRev) {
          throw new Error(
            `revision conflict for \`${requestedId}\`: expected ${expectedRev}, current ${curRev}`,
          );
        }
        const kid = extractKid(curText) ?? requestedId;
        const formatted = formatV1Markdown(kid, status, project, author, tags, sources, body);
        const updated = await rpc(cfg, "documents.update", {
          id: asString(existing.id),
          collectionId: colId,
          title: displayTitle,
          text: formatted,
          publish,
        });
        docData = asRecord(updated.data);
      } else {
        const formatted = formatV1Markdown(
          requestedId,
          status,
          project,
          author,
          tags,
          sources,
          body,
        );
        const created = await rpc(cfg, "documents.create", {
          collectionId: colId,
          title: displayTitle,
          text: formatted,
          publish,
        });
        docData = asRecord(created.data);
      }
    } else {
      const generatedId = randomBytes(16).toString("hex");
      const formatted = formatV1Markdown(generatedId, status, project, author, tags, sources, body);
      const created = await rpc(cfg, "documents.create", {
        collectionId: colId,
        title: displayTitle,
        text: formatted,
        publish,
      });
      docData = asRecord(created.data);
    }

    const savedText = asString(docData.text);
    const savedDocId = asString(docData.id);
    const result: Record<string, unknown> = {
      entry: {
        id: extractKid(savedText) ?? savedDocId,
        outline_id: savedDocId,
        project,
        status,
        url: `${cfg.url}${asString(docData.url)}`,
      },
      revision: sha256Hex(savedText),
      git: { committed: true },
    };
    idemCache.set(idemKey, result);
    return result;
  }

  throw new Error(`unknown tool \`${name}\``);
}

async function main(): Promise<void> {
  const cfg = loadConfig();
  const idemCache = new Map<string, Record<string, unknown>>();
  const rl = createInterface({ input: process.stdin, crlfDelay: Number.POSITIVE_INFINITY });
  for await (const line of rl) {
    if (!line.trim()) continue;
    let msg: Record<string, unknown>;
    try {
      msg = asRecord(JSON.parse(line));
    } catch {
      continue;
    }
    if (msg.id === undefined || msg.id === null) continue;
    const id = msg.id;
    const method = asString(msg.method);
    let response: Record<string, unknown>;
    if (method === "ping") {
      response = { jsonrpc: "2.0", id, result: {} };
    } else if (method === "initialize") {
      response = {
        jsonrpc: "2.0",
        id,
        result: {
          protocolVersion: "2024-11-05",
          serverInfo: { name: "kite-outline-knowledge", version: "1.0.0" },
          capabilities: { tools: {} },
          instructions:
            "Centralized shared knowledge base backed by self-hosted Outline over Tailscale. Use `search` with keywords/project first, `read` before relying on or updating an entry, and `submit` with `author` (`agent@host`) and `sources` to persist verified conclusions.",
        },
      };
    } else if (method === "tools/list") {
      response = { jsonrpc: "2.0", id, result: { tools: TOOLS } };
    } else if (method === "tools/call") {
      const params = asRecord(msg.params);
      const name = asString(params.name);
      const args = asRecord(params.arguments);
      try {
        const val = await handleTool(cfg, idemCache, name, args);
        response = {
          jsonrpc: "2.0",
          id,
          result: {
            content: [{ type: "text", text: JSON.stringify(val, null, 2) }],
            structuredContent: val,
            isError: false,
          },
        };
      } catch (err) {
        response = {
          jsonrpc: "2.0",
          id,
          result: {
            content: [{ type: "text", text: err instanceof Error ? err.message : String(err) }],
            isError: true,
          },
        };
      }
    } else {
      response = {
        jsonrpc: "2.0",
        id,
        error: { code: -32601, message: `Method not found: ${method}` },
      };
    }
    process.stdout.write(`${JSON.stringify(response)}\n`);
  }
}

if (import.meta.main) {
  main().catch((err) => {
    process.stderr.write(`v1-mcp error: ${err instanceof Error ? err.message : String(err)}\n`);
    process.exit(1);
  });
}
