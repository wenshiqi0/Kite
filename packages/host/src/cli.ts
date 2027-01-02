import { type ParseArgsConfig, parseArgs } from "node:util";
import { gzipSync } from "node:zlib";
import { configure, execBudgeted, reapOrphans, sample } from "@kite/platform";
import { capturedDisplay } from "@kite/platform/captured-display";
import { CLIPBOARD_LIMIT, clipboard } from "@kite/platform/clipboard";
import { desktop } from "@kite/platform/desktop";
import { deliver } from "@kite/platform/push";
import {
  check,
  integer,
  type Json,
  json,
  object,
  parse,
  RPC_LIMIT,
  sessionHandoffOrigin,
  string,
} from "@kite/protocol";
import { readHostAccountUsage } from "@kite/providers/account-usage";
import { swarmMemberTranscriptJson, swarmSnapshotJson } from "@kite/providers/antigravity-swarm";
import {
  archiveSession,
  catalogRead,
  catalogStamp,
  catalogWrite,
  noteSession,
  renameSession,
} from "@kite/providers/catalog";
import { watchCatalog } from "@kite/providers/catalog-watch";
import {
  api,
  bind,
  ensure,
  installResourceHooks,
  proxy,
  readRegistry,
  sessionCreateOpen,
  sessionOpen,
  terminalRequest,
} from "@kite/providers/codex";
import { sessionDelete } from "@kite/providers/deletion";
import { sessionHandoffBrief } from "@kite/providers/handoff";
import { HARNESS_STARTUP_TIMEOUT_EXIT, harnessAgents, providers } from "@kite/providers/harness";
import { historyProjection, historyStamp } from "@kite/providers/history";
import { resolveHistorySource } from "@kite/providers/history-source";
import {
  archiveReleasedCodex,
  lifecycleFacts,
  lifecycleMaintain,
  lifecycleReap,
  notificationFacts,
  sessionArchiveRelease,
} from "@kite/providers/lifecycle";
import { serveOwner } from "@kite/providers/owner";
import { isHerdrCoreHandle, isIdleShellProcessInfo } from "@kite/providers/terminal-backend";
import { attachmentThumbnail } from "@kite/providers/thumbnail";
import { attachmentRead, readGeneratedImage, upload } from "@kite/providers/uploads";
import { worktreesAction } from "@kite/providers/worktrees";
import { input, lines } from "@kite/runtime";
import { RpcTimeoutError } from "@kite/runtime/rpc";
import { acpMain } from "./acp";
export async function main(argv: string[]): Promise<void> {
  process.umask(0o077);
  installResourceHooks();
  const action = argv[0];
  check(action, "host action required");
  if (action === "acp") {
    await acpMain(argv.slice(1));
    return;
  }
  const output = (v: Json) => {
    process.stdout.write(`${JSON.stringify(v)}\n`);
  };
  if (action === "account-usage") {
    check(argv.length === 1, "account-usage accepts no arguments");
    output(await readHostAccountUsage());
    return;
  }
  if (action === "worktrees") {
    const sub = argv[1];
    check(sub === "list" || sub === "create" || sub === "remove", "invalid worktrees action");
    const body = sub === "list" ? undefined : object(parse((await input(16384)).toString()));
    output(await worktreesAction(argv.slice(1), body));
    return;
  }
  if (action === "captured-display") {
    check(argv.length === 2, "captured-display requires a port");
    output(await capturedDisplay(Number(argv[1])));
    return;
  }
  if (action === "harness-owner") {
    try {
      await serveOwner(string(argv[1]));
    } catch (error) {
      if (!(error instanceof RpcTimeoutError)) throw error;
      process.stderr.write(`${error.message}\n`);
      process.exitCode = HARNESS_STARTUP_TIMEOUT_EXIT;
    }
    return;
  }
  if (action === "desktop") {
    output(await desktop(object(parse((await input(32768)).toString()))));
    return;
  }
  if (action === "clipboard") {
    const mode = string(argv[1]),
      port = Number(argv[2]);
    output(
      await clipboard(
        mode,
        port,
        mode === "write" ? await input(CLIPBOARD_LIMIT) : Buffer.alloc(0),
      ),
    );
    return;
  }
  if (action === "push") {
    try {
      output(
        await deliver(argv[1] ?? "", argv[2] ?? "", object(parse((await input(65536)).toString()))),
      );
    } catch {
      output({
        results: [],
        problem: "push transport unavailable; check host push configuration, endpoint and network",
      });
      process.exitCode = 1;
    }
    return;
  }
  const resource = action === "resources",
    args = resource ? argv.slice(2) : argv.slice(1),
    resourceAction = argv[1];
  const { values, positionals } = parseArgs({
    args,
    strict: true,
    allowPositionals: true,
    options: {
      pane: { type: "string" },
      "terminal-path": { type: "string" },
      thread: { type: "string" },
      file: { type: "string" },
      "history-window": { type: "string" },
      "history-anchor": { type: "string" },
      cwd: { type: "string" },
      "known-controls": { type: "string" },
      "lazy-tool-details": { type: "boolean" },
      before: { type: "string" },
      after: { type: "string" },
      id: { type: "string" },
      archived: { type: "string" },
      session: { type: "string" },
      "handoff-json": { type: "string" },
      name: { type: "string" },
      size: { type: "string" },
      sha256: { type: "string" },
      compressed: { type: "boolean" },
      delegate: { type: "boolean" },
      provider: { type: "string" },
    } satisfies ParseArgsConfig["options"],
  });
  const arg = (key: string) => {
    const v = (values as Record<string, string | boolean | undefined>)[key];
    check(typeof v === "string", `missing ${key}`);
    return v;
  };
  if (resource) {
    if (resourceAction === "sample") {
      output(await sample());
      return;
    }
    if (resourceAction === "orphans") {
      await reapOrphans();
      output({});
      return;
    }
    if (resourceAction === "configure") {
      const p = object(parse((await input(65536)).toString()));
      output(await configure(integer(p.limit_bytes), integer(p.high_bytes), arg("terminal-path")));
      return;
    }
    check(
      resourceAction === "exec-agent" || resourceAction === "exec-harness",
      "invalid resource action",
    );
    let shell: number | undefined;
    if (resourceAction === "exec-agent") {
      const pane = arg("pane");
      const inspect = async () =>
        object(
          (await api(arg("terminal-path"), "pane.process_info", { pane_id: pane })).process_info,
        );
      let p = await inspect();
      if (isHerdrCoreHandle(pane)) {
        // A newly allocated PTY can appear in Core before foreground discovery.
        for (let i = 0; p.foreground_known === false && i < 20; i++) {
          await Bun.sleep(100);
          p = await inspect();
        }
        check(
          p.foreground_known === true &&
            (await catalogRead()).sessions.some(
              (r) => r.id === p.kite_record && r.pane_id === pane && r.provider === "codex",
            ),
          "Core shell is not bound to this Codex session",
        );
      }
      check(isIdleShellProcessInfo(p), "agent pane is not an available shell");
      shell = integer(p.shell_pid);
    }
    await execBudgeted(
      arg("pane"),
      positionals,
      shell,
      values.delegate === true ? { delegateScope: true } : undefined,
    );
    return;
  }
  check(!positionals.length, "unexpected arguments");
  switch (action) {
    case "terminal-api":
      for await (const line of lines(Bun.stdin.stream(), RPC_LIMIT)) {
        output(await terminalRequest(arg("terminal-path"), object(parse(line))));
        break;
      }
      break;
    case "catalog-watch":
      await watchCatalog(arg("name"), values["terminal-path"]);
      break;
    case "catalog-read": {
      const current = await catalogRead();
      if (typeof values.name === "string" || values.compressed) {
        const stamp = catalogStamp(current);
        process.stdout.write(`kite-catalog-v1\n${stamp}\n${current.now_ms}\n`);
        if (stamp !== values.name) {
          process.stdout.write(gzipSync(Buffer.from(`${JSON.stringify(current)}\n`), { level: 1 }));
        }
        break;
      }
      output(json(current));
      break;
    }
    case "catalog-note": {
      const body = object(parse((await input(4096)).toString()));
      check(typeof body.preview === "string", "invalid session preview");
      check(typeof body.activity === "boolean", "invalid session activity flag");
      output(
        json(
          await noteSession(arg("id"), {
            preview: body.preview,
            title: body.title,
            activity: body.activity,
          }),
        ),
      );
      break;
    }
    case "catalog-rename": {
      const body = object(parse((await input(4096)).toString()));
      output(json(await renameSession(arg("id"), body.title)));
      break;
    }
    case "catalog-archive": {
      const flag = arg("archived");
      check(flag === "true" || flag === "false", "invalid archived flag");
      output(json(await archiveSession(arg("id"), flag === "true")));
      break;
    }
    case "catalog-write":
      output(json(await catalogWrite(parse((await input(1024 * 1024)).toString()))));
      break;
    case "harness-scan":
      output({
        providers: await providers({ checkAntigravityAuth: false }),
        agents: await harnessAgents((await catalogRead()).sessions),
      });
      break;
    case "antigravity-swarm": {
      const before =
        typeof values.before === "string" && values.before.length > 0
          ? Number(values.before)
          : undefined;
      const tail =
        typeof values.size === "string" && values.size.length > 0 ? Number(values.size) : undefined;
      check(
        before === undefined || (Number.isInteger(before) && before >= 0),
        "invalid swarm offset",
      );
      check(tail === undefined || (Number.isInteger(tail) && tail > 0), "invalid swarm tail size");
      output(
        swarmSnapshotJson(arg("thread"), {
          ...(typeof values.name === "string" && values.name ? { etag: values.name } : {}),
          ...(before !== undefined ? { before } : {}),
          ...(tail !== undefined ? { tail } : {}),
        }),
      );
      break;
    }
    case "antigravity-swarm-member":
      output(swarmMemberTranscriptJson(arg("thread"), arg("name")));
      break;
    case "history": {
      const provider = arg("provider");
      const hasThread = typeof values.thread === "string";
      const hasFile = typeof values.file === "string";
      check(hasThread !== hasFile, "choose --thread or --file");
      const resolved = await resolveHistorySource({
        provider,
        kind: hasThread ? "id" : "path",
        value: hasThread ? (values.thread as string) : (values.file as string),
        ...(typeof values.cwd === "string" && values.cwd.length > 0 ? { cwd: values.cwd } : {}),
        includeArchived: true,
        allowNativeFallback: true,
      });
      if (!resolved) {
        process.stdout.write("kite-history-pending-v1\n");
        break;
      }
      const stamp = historyStamp(resolved.file);
      process.stdout.write(`kite-history-v1\n${stamp}\n`);
      if (stamp !== values.name) {
        process.stdout.write(
          gzipSync(
            await historyProjection(
              resolved.file,
              typeof values.before === "string" ? values.before : undefined,
              typeof values.after === "string" ? values.after : undefined,
              provider === "claude" ? "claude" : "codex",
              values["history-window"],
              values["known-controls"],
              values["lazy-tool-details"],
              values["history-anchor"],
            ),
            { level: 1 },
          ),
        );
      }
      break;
    }
    case "proxy":
      await proxy(arg("pane"));
      break;
    case "ensure":
      output(json(await ensure(arg("pane"), arg("terminal-path"))));
      break;
    case "bind":
      output(await bind(arg("pane"), arg("terminal-path")));
      break;
    case "identity":
      output(json(readRegistry(arg("pane"))));
      break;
    case "upload":
      output(
        await upload(
          arg("id"),
          arg("name"),
          Number(arg("size")),
          arg("sha256"),
          Bun.stdin.stream(),
        ),
      );
      break;
    case "attachment-read":
      process.stdout.write(await attachmentRead(arg("id"), arg("name")));
      break;
    case "attachment-thumbnail":
      process.stdout.write(await attachmentThumbnail(arg("id"), arg("name")));
      break;
    case "image-read":
      process.stdout.write(readGeneratedImage(arg("id")));
      break;
    case "session-create-open": {
      const terminalPath =
        typeof values["terminal-path"] === "string" ? values["terminal-path"] : "none";
      output(await sessionCreateOpen(parse((await input(256 * 1024)).toString()), terminalPath));
      break;
    }
    case "session-open":
      output(
        await sessionOpen(
          arg("id"),
          arg("terminal-path"),
          true,
          typeof values["handoff-json"] === "string"
            ? sessionHandoffOrigin(parse(values["handoff-json"]))
            : undefined,
        ),
      );
      break;
    case "session-handoff-brief": {
      const id = typeof values.session === "string" ? values.session : arg("id");
      const terminalPath = values["terminal-path"] ?? "none";
      output(json(await sessionHandoffBrief(id, terminalPath)));
      break;
    }
    case "session-delete":
      output(json(await sessionDelete(arg("id"), arg("terminal-path"))));
      break;
    case "session-archive-release":
      output(json(await sessionArchiveRelease(arg("id"), arg("terminal-path"))));
      break;
    case "lifecycle-facts":
      output(await lifecycleFacts(arg("terminal-path")));
      break;
    case "lifecycle-maintain":
      output(
        await lifecycleMaintain(
          arg("terminal-path"),
          typeof values.name === "string" ? values.name : undefined,
        ),
      );
      break;
    case "lifecycle-archive":
      output(await archiveReleasedCodex(arg("terminal-path")));
      break;
    case "lifecycle-reap":
      output(
        await lifecycleReap(object(parse((await input(65536)).toString())), arg("terminal-path")),
      );
      break;
    case "notification-facts":
    case "session-facts": {
      const payload = await notificationFacts(arg("terminal-path"), action === "session-facts");
      if (values.compressed) {
        process.stdout.write(gzipSync(Buffer.from(`${JSON.stringify(payload)}\n`), { level: 1 }));
      } else {
        output(payload);
      }
      break;
    }
    default:
      throw new Error("unsupported host action");
  }
}
async function flushStream(stream: NodeJS.WriteStream): Promise<void> {
  if (stream.writableEnded || stream.destroyed) return;
  await new Promise<void>((resolve) => {
    const done = () => {
      stream.off("error", done);
      stream.off("close", done);
      resolve();
    };
    stream.once("error", done);
    stream.once("close", done);
    stream.end(done);
  });
}
if (import.meta.main) {
  const argv = process.argv.slice(2);
  try {
    await main(argv);
    if (argv[0] === "proxy") {
      await flushStream(process.stdout);
      process.exit(typeof process.exitCode === "number" ? process.exitCode : 0);
    }
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : "host adapter failed"}\n`);
    process.exitCode = 1;
    if (argv[0] === "proxy") {
      await Promise.all([flushStream(process.stdout), flushStream(process.stderr)]);
      process.exit(1);
    }
  }
}
