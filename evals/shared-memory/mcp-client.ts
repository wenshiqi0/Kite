export interface McpToolCallResult {
  isError: boolean;
  text: string;
  structured: Record<string, unknown> | null;
}

export class StdioMcpClient {
  private proc: Bun.Subprocess<"pipe", "pipe", "pipe">;
  private nextId = 1;
  private pending = new Map<
    number,
    { resolve: (value: Record<string, unknown>) => void; reject: (err: Error) => void }
  >();
  private closed = false;

  constructor(command: string[], env?: Record<string, string>) {
    this.proc = Bun.spawn(command, {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, ...(env ?? {}) },
    });
    void this.readLoop();
  }

  private async readLoop(): Promise<void> {
    const reader = this.proc.stdout.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        for (;;) {
          const nl = buffer.indexOf("\n");
          if (nl === -1) break;
          const line = buffer.slice(0, nl).trim();
          buffer = buffer.slice(nl + 1);
          if (!line) continue;
          let msg: Record<string, unknown>;
          try {
            msg = JSON.parse(line) as Record<string, unknown>;
          } catch {
            continue;
          }
          const id = typeof msg.id === "number" ? msg.id : null;
          if (id === null) continue;
          const entry = this.pending.get(id);
          if (!entry) continue;
          this.pending.delete(id);
          if (msg.error && typeof msg.error === "object") {
            const errObj = msg.error as Record<string, unknown>;
            entry.reject(new Error(String(errObj.message ?? JSON.stringify(errObj))));
          } else {
            entry.resolve((msg.result as Record<string, unknown>) ?? {});
          }
        }
      }
    } finally {
      this.closed = true;
      for (const [, p] of this.pending) {
        p.reject(new Error("MCP stdio process closed unexpectedly"));
      }
      this.pending.clear();
    }
  }

  async request(
    method: string,
    params?: Record<string, unknown>,
  ): Promise<Record<string, unknown>> {
    if (this.closed) throw new Error("MCP client is closed");
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, ...(params ? { params } : {}) });
    const promise = new Promise<Record<string, unknown>>((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
    });
    this.proc.stdin.write(`${payload}\n`);
    await this.proc.stdin.flush();
    return promise;
  }

  async initialize(): Promise<Record<string, unknown>> {
    const res = await this.request("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "kite-memory-eval", version: "1.0.0" },
    });
    this.proc.stdin.write(
      `${JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" })}\n`,
    );
    await this.proc.stdin.flush();
    return res;
  }

  async callTool(name: string, args: Record<string, unknown>): Promise<McpToolCallResult> {
    const res = await this.request("tools/call", { name, arguments: args });
    const isError = Boolean(res.isError);
    const content = Array.isArray(res.content) ? res.content : [];
    const first =
      content[0] && typeof content[0] === "object" ? (content[0] as Record<string, unknown>) : {};
    const text = typeof first.text === "string" ? first.text : "";
    let structured: Record<string, unknown> | null =
      res.structuredContent && typeof res.structuredContent === "object"
        ? (res.structuredContent as Record<string, unknown>)
        : null;
    if (!structured && !isError && text.startsWith("{")) {
      try {
        structured = JSON.parse(text) as Record<string, unknown>;
      } catch {
        structured = null;
      }
    }
    return { isError, text, structured };
  }

  async close(): Promise<void> {
    if (!this.closed) {
      this.closed = true;
      try {
        this.proc.stdin.end();
      } catch {
        // ignore
      }
      this.proc.kill();
      await this.proc.exited;
    }
  }
}
