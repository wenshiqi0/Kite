import { closeSync, existsSync, openSync, writeFileSync } from "node:fs";
import { createConnection, createServer } from "node:net";
import { isAbsolute, join } from "node:path";
import { check, type ObjectValue, optionalString, type RpcMessage, string } from "@kite/protocol";
import { privateDir, requireOwnedFile, sleep } from "@kite/runtime";
import {
  type AcpClient,
  type AcpClientAuthenticator,
  type AcpServerAuthenticator,
  bearerTokenClientAuthenticator,
  bearerTokenServerAuthenticator,
  connectAcp,
} from "@kite/runtime/acp";
import type { TokenPeer } from "./types";

export type { TokenPeer };

export function createTokenServerAuthenticator(token: string): AcpServerAuthenticator {
  return bearerTokenServerAuthenticator(token);
}

export function createTokenClientAuthenticator(token: string): AcpClientAuthenticator {
  return bearerTokenClientAuthenticator(token);
}

export function acpToken(file: string, create = false): string {
  check(isAbsolute(file), "ACP token path must be absolute");
  if (create && !existsSync(file)) {
    privateDir(join(file, ".."));
    const fd = openSync(file, "wx", 0o600);
    try {
      writeFileSync(
        fd,
        `${crypto.randomUUID().replaceAll("-", "")}${crypto.randomUUID().replaceAll("-", "")}\n`,
      );
    } finally {
      closeSync(fd);
    }
  }
  const value = requireOwnedFile(file, 256).toString().trim();
  check(/^[a-zA-Z0-9_-]{32,128}$/.test(value), "invalid ACP token file");
  return value;
}

export function parseTokenPeerConfig(row: ObjectValue): TokenPeer {
  const tokenFile = string(row.tokenFile),
    url = string(row.url),
    sshTarget = optionalString(row.sshTarget);
  check(isAbsolute(tokenFile), "ACP token file must be absolute");
  if (sshTarget) {
    check(
      /^(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/.test(sshTarget),
      "invalid SSH peer target",
    );
  }
  return { url, tokenFile, ...(sshTarget ? { sshTarget } : {}) };
}

async function unusedPort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  check(address && typeof address !== "string", "local forward port unavailable");
  await new Promise<void>((resolve, reject) =>
    server.close((error) => (error ? reject(error) : resolve())),
  );
  return address.port;
}

async function listening(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = createConnection({ host: "127.0.0.1", port });
    const timer = setTimeout(() => {
      socket.destroy();
      resolve(false);
    }, 250);
    socket.once("connect", () => {
      clearTimeout(timer);
      socket.destroy();
      resolve(true);
    });
    socket.once("error", () => {
      clearTimeout(timer);
      socket.destroy();
      resolve(false);
    });
  });
}

export async function connectTokenPeer(
  target: TokenPeer,
  receive: (message: RpcMessage) => void,
  signal?: AbortSignal,
): Promise<AcpClient> {
  let url = target.url,
    tunnel: Bun.Subprocess<"ignore", "ignore", "ignore"> | undefined;
  try {
    signal?.throwIfAborted();
    if (target.sshTarget) {
      const endpoint = new URL(url);
      check(
        endpoint.protocol === "ws:" &&
          ["127.0.0.1", "localhost", "[::1]"].includes(endpoint.hostname) &&
          endpoint.port,
        "SSH ACP peer must name the remote loopback port",
      );
      const localPort = await unusedPort();
      tunnel = Bun.spawn(
        [
          "ssh",
          "-o",
          "BatchMode=yes",
          "-o",
          "StrictHostKeyChecking=yes",
          "-o",
          "ExitOnForwardFailure=yes",
          "-o",
          "ConnectTimeout=8",
          "-N",
          "-L",
          `127.0.0.1:${localPort}:127.0.0.1:${endpoint.port}`,
          target.sshTarget,
        ],
        { stdin: "ignore", stdout: "ignore", stderr: "ignore", env: { ...process.env } },
      );
      const deadline = Date.now() + 10000;
      while (!(await listening(localPort))) {
        check(
          tunnel.exitCode === null && Date.now() < deadline,
          "SSH ACP forward unavailable; verify existing SSH trust and connectivity",
        );
        signal?.throwIfAborted();
        await sleep(50);
      }
      endpoint.hostname = "127.0.0.1";
      endpoint.port = String(localPort);
      url = endpoint.toString();
    }
    const client = await connectAcp(
        url,
        createTokenClientAuthenticator(acpToken(target.tokenFile)),
        receive,
        signal,
      ),
      forward = tunnel;
    void client.closed.finally(() => forward?.kill());
    return {
      ...client,
      close() {
        client.close();
        forward?.kill();
      },
    };
  } catch (error) {
    tunnel?.kill();
    throw error;
  }
}
