import {
  check,
  type Json,
  object,
  parse,
  RPC_LIMIT,
  type RpcMessage,
  rpcMessage,
} from "@kite/protocol";
import { lines } from "./index";
export class RpcError extends Error {
  constructor(public code: number) {
    super("native request rejected");
  }
}
export class TurnCancelled extends Error {}
export class RpcTimeoutError extends Error {
  constructor() {
    super("native request timed out; delivery may have occurred");
  }
}
export interface ClientRpcOptions {
  notification?: ((value: RpcMessage) => void) | undefined;
  request?: ((value: RpcMessage) => void) | undefined;
  onClose?: (() => void) | undefined;
  onWrite?: ((line: string) => void) | undefined;
}
interface RpcTransport {
  incoming: AsyncIterable<string | Uint8Array>;
  write(data: string): void;
  close(): void;
  alive?(): boolean;
}
export class RpcClient {
  private counter = 0;
  private pending = new Map<
    string | number,
    {
      resolve: (value: Json) => void;
      reject: (error: Error) => void;
      timer: ReturnType<typeof setTimeout> | undefined;
      cancellation?: Error;
    }
  >();
  private closed = false;
  constructor(
    private transport: RpcTransport,
    private notification: (value: RpcMessage) => void = () => {},
    private request: (value: RpcMessage) => void = () => {},
    private onClose: () => void = () => {},
  ) {
    void this.read().then(
      () => this.close(),
      () => this.close(),
    );
  }
  alive(): boolean {
    return !this.closed && (this.transport.alive?.() ?? true);
  }
  write(value: RpcMessage): void {
    check(!this.closed, "native runtime is closed");
    const data = `${JSON.stringify({ jsonrpc: "2.0", ...value })}\n`;
    check(Buffer.byteLength(data) <= RPC_LIMIT, "native request exceeds limit");
    this.transport.write(data);
  }
  call(
    method: string,
    params: Json,
    timeout: number | null = 40_000,
    onId?: (id: number) => void,
    cancelOnTimeout?: () => void,
  ): Promise<Json> {
    if (!this.alive()) return Promise.reject(new Error("native runtime is closed"));
    const id = ++this.counter;
    return new Promise((resolve, reject) => {
      const timer =
        timeout === null
          ? undefined
          : setTimeout(() => this.expire(id, new RpcTimeoutError(), cancelOnTimeout), timeout);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.write({ id, method, params });
        onId?.(id);
      } catch (error) {
        clearTimeout(this.pending.get(id)?.timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }
  cancel(id: number, sendCancel: () => void): void {
    this.expire(id, new TurnCancelled(), sendCancel);
  }
  private expire(id: number, error: Error, sendCancel?: () => void): void {
    const pending = this.pending.get(id);
    if (!pending || pending.cancellation) return;
    clearTimeout(pending.timer);
    if (!sendCancel) {
      this.pending.delete(id);
      pending.reject(error);
      return;
    }
    // The pending request owns the provider until its cancellation reply or disconnect.
    pending.cancellation = error;
    pending.timer = setTimeout(() => this.close(), 5000);
    try {
      sendCancel();
    } catch {
      this.close();
    }
  }
  private async read(): Promise<void> {
    for await (const line of this.transport.incoming) {
      const value = object(parse(typeof line === "string" ? line : Buffer.from(line).toString()));
      if (value.id !== undefined && !value.method) {
        check(typeof value.id === "string" || typeof value.id === "number", "invalid RPC ID");
        const p = this.pending.get(value.id);
        if (!p) continue;
        this.pending.delete(value.id);
        clearTimeout(p.timer);
        if (p.cancellation) p.reject(p.cancellation);
        else if (value.error) p.reject(new RpcError(Number(object(value.error).code)));
        else p.resolve(value.result ?? {});
      } else if (typeof value.method === "string") {
        const message = rpcMessage(value);
        if (value.id !== undefined) this.request(message);
        else this.notification(message);
      }
    }
  }
  close(): void {
    if (this.closed) return;
    this.closed = true;
    for (const p of this.pending.values()) {
      clearTimeout(p.timer);
      p.reject(p.cancellation ?? new Error("native runtime disconnected"));
    }
    this.pending.clear();
    this.transport.close();
    this.onClose();
  }
}

export class RpcProcess extends RpcClient {
  readonly child: Bun.Subprocess<"pipe", "pipe", "ignore">;
  constructor(
    command: string[],
    cwd: string,
    notification?: (value: RpcMessage) => void,
    request?: (value: RpcMessage) => void,
    env: NodeJS.ProcessEnv = process.env,
  ) {
    const child = Bun.spawn(command, {
      cwd,
      env: { ...env },
      stdin: "pipe",
      stdout: "pipe",
      stderr: "ignore",
      detached: true,
    });
    const alive = () => child.exitCode === null && child.signalCode === null;
    super(
      {
        incoming: lines(child.stdout, RPC_LIMIT),
        alive,
        write(data) {
          child.stdin.write(data);
          void child.stdin.flush();
        },
        close() {
          child.stdin.end();
          if (alive()) {
            try {
              process.kill(-child.pid, "SIGTERM");
            } catch {
              child.kill();
            }
          }
        },
      },
      notification,
      request,
    );
    this.child = child;
    void child.exited.then(() => this.close());
  }
}
