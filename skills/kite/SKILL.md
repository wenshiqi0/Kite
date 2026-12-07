---
name: kite
description: Operate a Kite-managed Linux desktop, dispatch Kite subtasks/child sessions, or inspect its host and saved sessions. Use for Kite subtasks (`kite acp`), desktop, screenshot, input, or host tasks.
---

For subtasks and cross-provider delegation, read `kite docs collaboration` once; for desktop work, read `kite docs desktop` once; for other Kite tasks start with `kite docs`. These commands work without a running node. Use only the topics needed for the task.

Use CLI commands or standard MCP tools available in your harness. Keep document revisions only while their bodies remain in context; pass `--known TOPIC=REV` to avoid rereading unchanged bodies. After compaction, fetch a missing body again.

Desktop actions affect the configured host. Inspect its status and screenshot before input. A returned PNG path needs an image viewer; it is not visual evidence by itself.

When the `knowledge` MCP server is available, check `list_index` or `search` before writing shared memory, `read` before editing, and use structured `submit` / `deprecate` only for durable verified conclusions (never code-derivable facts or raw debugging logs).
