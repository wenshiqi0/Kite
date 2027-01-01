import { afterAll, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { gunzipSync } from "node:zlib";
import { command } from "../src/command";
import { packageHost } from "../src/package";

const root = mkdtempSync(join(tmpdir(), "kite-package-test-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));
test("produces identical archives with only distribution files and a standalone Bun installer", async () => {
  const binary = join(root, "kite-node"),
    desktop = join(root, "kite-desktop"),
    a = join(root, "a.tar.gz"),
    b = join(root, "b.tar.gz"),
    prefix = "kite-host-0.2.0-alpha.56-linux-x86_64";
  writeFileSync(binary, "controlled binary");
  writeFileSync(desktop, "controlled native desktop");
  for (const output of [a, b])
    await packageHost({ binary, output, version: "0.2.0-alpha.56", commit: "a".repeat(40) });
  expect(readFileSync(a)).toEqual(readFileSync(b));
  const names = (await command(["tar", "-tzf", a])).stdout
    .trim()
    .split("\n")
    .map((name) => name.slice(prefix.length + 1));
  expect(names.sort()).toEqual(
    [
      "kite-node",
      "kite-desktop",
      "host-manifest.json",
      "install.js",
      "strings.json",
      "kite-antigravity-dbus.service",
      "LICENSE",
      "skills/kite/SKILL.md",
      ...["ready", "degraded", "offline", "busy"].map((state) => `icons/kite-${state}.png`),
    ].sort(),
  );
  const manifest = JSON.parse(
    (await command(["tar", "-xzOf", a, `${prefix}/host-manifest.json`])).stdout,
  );
  expect(manifest.sourceCommit).toBe("a".repeat(40));
  expect(manifest.runtime).toBe("bun");
  expect(manifest.installer).toBe("install.js");
  expect(manifest.nodeApi).toBe(1);
  expect(manifest.backendProtocol).toBe(10);
  const repoRoot = join(import.meta.dir, "../../..");
  const rustProtocol = readFileSync(
    join(repoRoot, "crates/kite-agent/src/composer.rs"),
    "utf8",
  ).match(/pub const BACKEND_PROTOCOL: u64 = (\d+);/)?.[1];
  expect(Number(rustProtocol)).toBe(manifest.backendProtocol);
  const releaseProtocol = readFileSync(
    join(repoRoot, "android/scripts/release-alpha.py"),
    "utf8",
  ).match(/"backendProtocol":\s*(\d+)/)?.[1];
  expect(Number(releaseProtocol)).toBe(manifest.backendProtocol);
  expect(
    (await command(["tar", "-xzOf", a, `${prefix}/kite-antigravity-dbus.service`])).stdout,
  ).toBe(readFileSync("desktop/linux/kite-antigravity-dbus.service", "utf8"));
  const headers = gunzipSync(readFileSync(a));
  for (let offset = 0; headers[offset]; ) {
    const number = (start: number, length: number) =>
      Number.parseInt(
        headers
          .subarray(offset + start, offset + start + length)
          .toString()
          .replaceAll("\0", "")
          .trim(),
        8,
      );
    expect(number(108, 8)).toBe(0);
    expect(number(116, 8)).toBe(0);
    expect(number(136, 12)).toBe(0);
    offset += 512 + Math.ceil(number(124, 12) / 512) * 512;
  }
  expect((await command(["tar", "-xzOf", a, `${prefix}/install.js`])).stdout).not.toContain(
    "python3",
  );
});

test.skipIf(process.platform !== "linux")(
  "the published installer runs outside the repository with only Bun and owned commands",
  async () => {
    const owned = join(root, "standalone"),
      bin = join(owned, "bin"),
      home = join(owned, "home"),
      source = join(owned, "source"),
      output = join(owned, "host.tar.gz"),
      version = "0.2.0-alpha.57";
    for (const path of [owned, bin, home, source]) mkdirSync(path, { recursive: true });
    const executable = (path: string, body: string) => {
      writeFileSync(path, `#!${process.execPath}\n${body}\n`);
      chmodSync(path, 0o755);
    };
    executable(
      join(source, "kite-node"),
      `console.log(JSON.stringify({version:${JSON.stringify(version)}}));`,
    );
    writeFileSync(join(source, "kite-desktop"), "owned native panel fixture");
    executable(join(bin, "systemctl"), "process.exit(0);");
    executable(join(bin, "herdr-core"), "console.log('hc 0.1.23');");
    await packageHost({
      binary: join(source, "kite-node"),
      output,
      version,
      commit: "b".repeat(40),
    });
    await command(["tar", "-xzf", output, "-C", owned]);
    const packageRoot = join(owned, `kite-host-${version}-linux-x86_64`);
    const result = await command([process.execPath, join(packageRoot, "install.js")], {
      cwd: owned,
      env: { HOME: home, PATH: `${bin}:${dirname(process.execPath)}:/usr/bin:/bin` },
      timeout: 15000,
    });
    expect(JSON.parse(result.stdout).version).toBe(version);
    const configuration = JSON.parse(readFileSync(join(home, ".config/kite/node.json"), "utf8"));
    expect(configuration.backend).toBe(join(home, ".local/lib/kite/host.js"));
    expect(configuration.python).toBeUndefined();
    expect(configuration.bun).toBeDefined();
    expect(existsSync(join(home, ".local/bin/kite-node"))).toBe(true);
  },
);
