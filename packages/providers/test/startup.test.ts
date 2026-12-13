import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { connectNative } from "../src/native";

for (const provider of ["ply", "dsh"] as const) {
  test(`${provider} overlaps initialization but waits for the route before creating a session`, async () => {
    const cwd = mkdtempSync(join(tmpdir(), "kite-ready-"));
    const log = join(cwd, "startup");
    let unlock!: () => void;
    const pending = new Promise<void>((resolve) => {
      unlock = resolve;
    });
    const startup = connectNative(
      provider,
      {
        command: [
          process.execPath,
          resolve("packages/host/test/fixtures/native.ts"),
          provider,
          "--startup-trace",
          log,
        ],
        cwd,
        model: "fixture-model",
        route: "fixture",
        event: () => {},
        permission: () => {},
        persist: () => {},
      },
      () => pending,
    );
    try {
      for (let n = 0; n < 150 && !existsSync(log); n++) await Bun.sleep(10);
      expect(readFileSync(log, "utf8").trim()).toBe("initialize");
      unlock();
      const owner = await startup;
      expect(owner.alive()).toBe(true);
      const rows = readFileSync(log, "utf8").trim().split("\n");
      expect(rows).toHaveLength(2);
      expect(rows[1]).toStartWith("session/new ");
      if (provider === "ply") expect(rows[1]).toBe("session/new 0");
    } finally {
      unlock();
      (await startup.catch(() => null))?.close();
      rmSync(cwd, { recursive: true, force: true });
    }
  });
}
