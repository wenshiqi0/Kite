import { afterEach, expect, test } from "bun:test";
import {
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import type { Command } from "../src/command";
import { configuration, digest, install, refreshGui, runningNodeMatches } from "../src/install";

const temporary: string[] = [];
afterEach(() => {
  for (const path of temporary.splice(0)) rmSync(path, { recursive: true, force: true });
});
function fixture() {
  const root = mkdtempSync(join(tmpdir(), "kite-install-test-"));
  temporary.push(root);
  const home = join(root, "user"),
    assets = join(root, "package"),
    link = join(home, ".local/bin/kite-node"),
    config = join(home, ".config/kite/node.json"),
    autostart = join(home, ".config/autostart/io.github.wenshiqi0.Kite.desktop");
  for (const path of [assets, dirname(link), dirname(config), dirname(autostart)])
    mkdirSync(path, { recursive: true });
  writeFileSync(join(assets, "kite-node"), "new binary");
  writeFileSync(join(assets, "kite-desktop"), "new native desktop");
  writeFileSync(link, "old binary");
  writeFileSync(
    config,
    JSON.stringify({
      socket: "/private/custom.sock",
      herdr: "none",
      services: [],
      environment: {},
    }),
  );
  writeFileSync(autostart, "[Desktop Entry]\nHidden=true\n");
  for (const name of [
    "strings.json",
    ...["ready", "degraded", "offline", "busy"].map((state) => `icons/kite-${state}.png`),
  ]) {
    mkdirSync(dirname(join(assets, name)), { recursive: true });
    copyFileSync(resolve("desktop/linux", name), join(assets, name));
  }
  mkdirSync(join(assets, "skills/kite"), { recursive: true });
  copyFileSync(resolve("skills/kite/SKILL.md"), join(assets, "skills/kite/SKILL.md"));
  return { root, home, assets, link, config, autostart };
}
test("direct upgrades and retries remove only the former installer-owned Herdr override", async () => {
  const f = fixture();
  const dropIn = join(f.home, ".config/systemd/user/herdr.service.d/50-kite-configuration.conf");
  const adjacent = join(dirname(dropIn), "60-personal.conf");
  const original = `[Service]\nExecStart=\nExecStart="${f.link}" service-exec Herdr --config "${f.config}"\n`;
  const core = join(f.home, ".local/bin/herdr-core");
  mkdirSync(dirname(dropIn), { recursive: true });
  writeFileSync(core, "");
  writeFileSync(dropIn, original);
  writeFileSync(adjacent, "personal");
  writeFileSync(
    f.config,
    JSON.stringify({
      socket: "/private/custom.sock",
      herdr: "/old/bin/herdr",
      environment: {},
      services: [{ name: "Herdr", unit: "herdr.service", external: true }],
    }),
  );
  const calls: string[][] = [];
  let interrupt = true;
  const run: Command = async (argv) => {
    calls.push(argv);
    if (interrupt && argv.includes("daemon-reload")) throw new Error("reload interrupted");
    const stdout = argv.includes("--version") ? "hc 0.1.23" : '{"version":"test-alpha.1"}';
    return { code: 0, stdout, stderr: "" };
  };
  const upgrade = () =>
    install(
      { home: f.home, packageRoot: f.assets, terminalPath: core },
      { run, which: () => process.execPath },
    );
  await expect(upgrade()).rejects.toThrow("reload interrupted");
  expect(existsSync(dropIn)).toBe(false);
  interrupt = false;
  await upgrade();
  expect(existsSync(dropIn)).toBe(false);
  expect(readFileSync(adjacent, "utf8")).toBe("personal");
  expect(
    readFileSync(join(f.home, ".config/systemd/user/kite-node.service"), "utf8"),
  ).not.toContain("herdr.service");
  expect(calls.filter((args) => args.includes("daemon-reload"))).toHaveLength(2);
  expect(calls.some((args) => args.includes("herdr.service"))).toBe(false);

  // Hosts already switched to Core may still have the original file.
  writeFileSync(dropIn, original);
  await upgrade();
  expect(existsSync(dropIn)).toBe(false);
  const edited = `${original}Environment=USER_SETTING=1\n`;
  writeFileSync(dropIn, edited);
  await upgrade();
  expect(readFileSync(dropIn, "utf8")).toBe(edited);
  rmSync(dropIn);
  writeFileSync(adjacent, original);
  symlinkSync(adjacent, dropIn);
  await upgrade();
  expect(lstatSync(dropIn).isSymbolicLink()).toBe(true);
  expect(readFileSync(adjacent, "utf8")).toBe(original);
});

test("an interrupted installation retries against the running binary and keeps user preferences", async () => {
  const f = fixture(),
    calls: string[][] = [];
  let interrupt = true,
    waits = 0,
    refreshes = 0;
  const run: Command = async (argv) => {
    calls.push(argv);
    if (interrupt && argv.includes("daemon-reload")) throw new Error("interrupted daemon-reload");
    return {
      code: 0,
      stderr: "",
      stdout: argv.includes("version")
        ? '{"version":"test-alpha.1"}'
        : argv.includes("api-version")
          ? '{"liveUpgrade":true}'
          : argv.includes("--property=ActiveState")
            ? "active"
            : "",
    };
  };
  const options = { packageRoot: f.assets, home: f.home, enable: true },
    dependencies = {
      run,
      which: () => process.execPath,
      runningNodeMatches: async () => false,
      waitForNode: async () => {
        waits++;
      },
      refreshGui: async () => {
        refreshes++;
      },
    };
  await expect(install(options, dependencies)).rejects.toThrow("interrupted");
  expect(readFileSync(f.link, "utf8")).toBe("new binary");
  interrupt = false;
  calls.length = 0;
  const result = await install(options, dependencies);
  expect(result.acpGateway).toEqual({ active: true, refresh: "operator-managed" });
  expect(calls.filter((argv) => argv.includes("kite-acp.service"))).toEqual([
    ["systemctl", "--user", "show", "kite-acp.service", "--property=ActiveState", "--value"],
  ]);
  expect(calls).toContainEqual([
    f.link,
    "--socket",
    "/private/custom.sock",
    "upgrade",
    "--binary",
    join(f.home, ".local/lib/kite-desktop/test-alpha.1/kite-node"),
  ]);
  expect(calls.some((argv) => argv.includes("restart") || argv.includes("stop"))).toBe(false);
  expect(calls).toContainEqual([f.link, "--socket", "/private/custom.sock", "ensure", "all"]);
  expect(waits).toBe(1);
  expect(refreshes).toBe(1);
  expect(JSON.parse(readFileSync(f.config, "utf8")).socket).toBe("/private/custom.sock");
  expect(readFileSync(f.autostart, "utf8")).toContain("Hidden=true");
});
test.skipIf(process.platform !== "linux")(
  "reads the running executable through proc rather than trusting an installed symlink",
  async () => {
    const run: Command = async () => ({ code: 0, stdout: String(process.pid), stderr: "" });
    expect(await runningNodeMatches(digest("/proc/self/exe"), run)).toBe(true);
    expect(await runningNodeMatches("0".repeat(64), run)).toBe(false);
  },
);
test("a GUI update only sends the upgrade action", async () => {
  const calls: string[][] = [],
    run: Command = async (argv) => {
      calls.push(argv);
      return { code: 0, stdout: "", stderr: "" };
    };
  await refreshGui({ DBUS_SESSION_BUS_ADDRESS: "unix:path=/owned/bus" }, run);
  expect(calls).toHaveLength(1);
  expect(calls[0]?.[0]).toBe("gdbus");
  expect(calls[0]).toContain("upgrade");
});
test("a pre-handover node is refused before changing installed files", async () => {
  const f = fixture(),
    original = readFileSync(f.config);
  const run: Command = async (argv) => ({
    code: 0,
    stdout: argv.includes("version")
      ? '{"version":"test-alpha.1"}'
      : argv[0] === "systemctl"
        ? "active"
        : '{"api":1}',
    stderr: "",
  });
  await expect(
    install(
      { packageRoot: f.assets, home: f.home, enable: true },
      { run, which: () => process.execPath },
    ),
  ).rejects.toThrow("--migrate-node");
  expect(readFileSync(f.link, "utf8")).toBe("old binary");
  expect(readFileSync(f.config)).toEqual(original);
  expect(existsSync(join(f.home, ".config/systemd"))).toBe(false);
});
test("a user-edited skill and mismatching package digest are preserved", async () => {
  const f = fixture(),
    skills = join(f.home, ".agents/skills"),
    existing = join(skills, "kite/SKILL.md");
  mkdirSync(dirname(existing), { recursive: true });
  writeFileSync(existing, "owned custom skill");
  const run: Command = async () => ({ code: 0, stdout: '{"version":"test-alpha.1"}', stderr: "" });
  await expect(
    install(
      { packageRoot: f.assets, home: f.home, skillDirs: [skills] },
      { run, which: () => process.execPath },
    ),
  ).rejects.toThrow("local changes");
  expect(readFileSync(existing, "utf8")).toBe("owned custom skill");
  expect(readFileSync(f.link, "utf8")).toBe("old binary");
  writeFileSync(
    join(f.assets, "host-manifest.json"),
    JSON.stringify({ binarySha256: "0".repeat(64) }),
  );
  await expect(
    install({ packageRoot: f.assets, home: f.home }, { run, which: () => process.execPath }),
  ).rejects.toThrow("checksum mismatch");
  expect(readFileSync(f.link, "utf8")).toBe("old binary");
});
test("first-time configuration adopts desktop environment and seeded Sunshine settings", () => {
  const root = mkdtempSync(join(tmpdir(), "kite-first-install-"));
  temporary.push(root);
  const home = join(root, "fresh-home");
  mkdirSync(join(home, ".local/bin"), { recursive: true });
  writeFileSync(join(home, ".local/bin/herdr-core"), "#!/bin/sh\n");
  mkdirSync(join(home, ".config/sunshine"), { recursive: true });
  writeFileSync(
    join(home, ".config/sunshine/sunshine.conf"),
    "capture = x11\nencoder = vaapi\nport = 47989\n",
  );
  const built = configuration(
    home,
    (name) =>
      name === "bun"
        ? process.execPath
        : name === "herdr-core"
          ? join(home, ".local/bin/herdr-core")
          : null,
    {
      DISPLAY: ":0",
      XAUTHORITY: join(home, ".Xauthority"),
      DBUS_SESSION_BUS_ADDRESS: "unix:path=/run/user/1000/bus",
      XDG_SESSION_TYPE: "x11",
      XDG_CURRENT_DESKTOP: "XFCE",
      XDG_RUNTIME_DIR: "/run/user/1000",
    },
  );
  expect(built.environment).toMatchObject({
    DISPLAY: ":0",
    XAUTHORITY: join(home, ".Xauthority"),
    DBUS_SESSION_BUS_ADDRESS: "unix:path=/run/user/1000/bus",
    XDG_SESSION_TYPE: "x11",
    XDG_CURRENT_DESKTOP: "XFCE",
  });
  expect(built.sunshine).toMatchObject({
    settings: { capture: "x11", encoder: "vaapi", port: "47989" },
  });
});

test("upgrades use Core on demand, preserve other services and respect explicit none", () => {
  const f = fixture();
  const input = {
    configuration_version: 1,
    node_id: "stable",
    socket: "/private/host",
    herdr: "/old/terminal",
    services: [
      { name: "Terminal", unit: "terminal.service", external: true },
      { name: "Worker", unit: "worker.service", external: true },
      { name: "Sunshine", unit: "sunshine.service", external: true },
    ],
    environment: {},
  };
  writeFileSync(f.config, JSON.stringify(input));
  const core = join(f.home, ".local/bin/herdr-core");
  const invalid = join(f.home, ".local/bin/unrelated");
  writeFileSync(core, "");
  writeFileSync(invalid, "");
  const which = (name: string) => (name === "bun" ? process.execPath : null);
  const next = configuration(f.home, (name) => (name === "herdr-core" ? core : which(name)));
  expect(next).toMatchObject({
    node_id: "stable",
    herdr: core,
    services: input.services.slice(1),
  });
  writeFileSync(f.config, JSON.stringify(next));
  expect(configuration(f.home, which, {})).toEqual(next);
  expect(configuration(f.home, which, {}, "none")).toMatchObject({
    node_id: "stable",
    herdr: "none",
    services: input.services.slice(1),
  });
  expect(() => configuration(f.home, which, {}, "unsupported", invalid)).toThrow(
    "invalid terminal backend",
  );
  writeFileSync(f.config, JSON.stringify({ ...next, herdr: "none" }));
  expect(configuration(f.home, which, {}).herdr).toBe("none");
  expect(() => configuration(f.home, which, {}, "hc", invalid)).toThrow("mismatch");
});
