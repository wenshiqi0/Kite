/** Linux integration test. Pass a raw hc binary, never an installed session wrapper. */
import { strict as assert } from "node:assert";
import { chmodSync, copyFileSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { array, object, string } from "@kite/protocol";
import { run } from "@kite/runtime";
import { hcRequest } from "../../src/herdr-core";
import { rawTerminalRequest } from "../../src/terminal-backend";

const source = process.argv[2];
if (
  !source ||
  process.platform !== "linux" ||
  readFileSync(source).subarray(0, 4).toString() !== "\x7fELF"
)
  throw Error("pass the Linux herdr-core executable");
const root = mkdtempSync("/tmp/kite-hc-");
const binary = join(root, "herdr-core");
const env = {
  HOME: root,
  SHELL: "/bin/sh",
  PATH: "/usr/bin:/bin",
  XDG_CONFIG_HOME: root,
  XDG_STATE_HOME: root,
  XDG_RUNTIME_DIR: root,
  HC_SESSION: `qa-${crypto.randomUUID().slice(0, 10)}`,
};
for (const key of Object.keys(process.env)) delete process.env[key];
Object.assign(process.env, env);
copyFileSync(source, binary);
chmodSync(binary, 0o700);
const inventory = async () =>
  array(
    object((await rawTerminalRequest(binary, { method: "agent.list", id: 1 })).result).agents,
  ).map(object);
try {
  assert.equal((await inventory()).length, 0);
  for (const count of [70, 30]) {
    const ids = new Set<string>();
    for (let i = 0; i < count; i++) {
      const terminal = await hcRequest(binary, "terminal.run", {
        argv: ["/bin/sleep", "45"],
        wait: false,
        rm: true,
        no_parent: true,
        labels: { kite_agent: "codex", kite_session_id: `test-${i}` },
      });
      ids.add(string(terminal.address));
    }
    const live = await inventory();
    assert.equal(live.length, count);
    assert.equal(new Set(live.map((x) => object(x.agent_session).value)).size, count);
    for (const address of ids) {
      try {
        await hcRequest(binary, "terminal.kill", { terminal: address });
      } catch (e) {
        // --rm can remove the program before the kill reply is delivered.
        if (!(e instanceof Error && e.message === "not_found")) throw e;
      }
    }
    for (let i = 0; i < 40 && (await inventory()).length; i++) await Bun.sleep(50);
    assert.equal((await inventory()).length, 0);
    console.log("Created, identified and released", count);
  }
  const id = "9".repeat(32);
  const created = object(
    (
      await rawTerminalRequest(binary, {
        method: "workspace.create",
        params: { kite_record: id, cwd: root },
      })
    ).result,
  );
  const target = string(object(created.root_pane).pane_id);
  const send = async () =>
    rawTerminalRequest(binary, {
      method: "agent.prompt",
      params: { target, text: "echo verified-$((17+4))" },
    });
  await send();
  const read = async () =>
    string(
      object(
        object(
          (await rawTerminalRequest(binary, { method: "agent.read", params: { target } })).result,
        ).read,
      ).text,
    );
  for (let n = 0; n < 30 && !(await read()).includes("verified-21"); n++) await Bun.sleep(100);
  assert.match(await read(), /verified-21/);
  await run([binary, "server", "restart", "--json"]);
  assert.equal((await inventory())[0]?.pane_id, target);
  assert.match(await read(), /verified-21/);
  console.log("I/O and Core restart passed");
} finally {
  await run([binary, "server", "stop", "--json"]);
  rmSync(root, { recursive: true, force: true });
}
