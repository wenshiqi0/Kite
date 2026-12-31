import { readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import {
  array,
  type Catalog,
  type Json,
  json,
  type ObjectValue,
  object,
  parse,
  UUID,
} from "@kite/protocol";
import { home, run } from "@kite/runtime";
import { swarmSnapshotJson } from "./antigravity-swarm";
import { api } from "./codex";
import { harnessAgents, providers } from "./harness";
import { type HistoryCursor, historyReceipt } from "./history";
import { notificationFacts, type WorkspaceObservation } from "./lifecycle";

export interface WorkspaceInterest {
  resources?: boolean;
  history?: string;
  history_receipts?: { cursor: HistoryCursor | undefined };
  terminal?: {
    token: number;
    pane: string;
    agent: string;
    session?: Json;
  };
  swarm?: { token: number; session: string; expanded: boolean };
}

export interface WorkspaceUpdate {
  workspace: { topic: string; value: Json };
}

function notificationsSequence(): string {
  const path = process.env.KITE_NOTIFICATION_JOURNAL;
  if (!path) return "0";
  try {
    if (statSync(path).size > 4 * 1024 * 1024) return "0";
    const sequence = object(parse(readFileSync(path, "utf8"))).sequence;
    return typeof sequence === "number" && Number.isSafeInteger(sequence) ? String(sequence) : "0";
  } catch {
    return "0";
  }
}

async function resources(full: boolean): Promise<ObjectValue | null> {
  const command = [process.env.KITE_NODE_BIN || join(home(), ".local/bin/kite-node"), "resources"];
  if (!full) command.push("--summary");
  try {
    const sampled = await run(command, { timeout: 2500, limit: 256 * 1024 });
    return object(parse(sampled.stdout.toString()));
  } catch {
    return null;
  }
}

function admission(profile: ObjectValue | null): Json {
  if (profile === null) return null;
  const {
    available,
    problem,
    memory_pressure,
    reason,
    can_start_agents,
    budget_supported,
    limit_enforced,
    agent_memory_limit_bytes,
  } = profile;
  return json({
    available,
    problem,
    memory_pressure,
    reason,
    can_start_agents,
    budget_supported,
    limit_enforced,
    agent_memory_limit_bytes,
  });
}

function sameSession(left: Json | undefined, right: Json | undefined): boolean {
  if (!left || !right) return !left && !right;
  if (typeof left !== "object" || typeof right !== "object") return false;
  const a = object(left);
  const b = object(right);
  return ["source", "agent", "kind", "value"].every((key) => a[key] === b[key]);
}

export async function terminalSnapshot(
  terminalPath: string,
  target: NonNullable<WorkspaceInterest["terminal"]>,
): Promise<{ token: number; text: string } | undefined> {
  const pane = target.pane.replace(/^hc:/, "");
  if (terminalPath === "none" || !/^[A-Za-z0-9_-]{1,128}$/.test(pane)) return;
  const inventory = await api(terminalPath, "agent.list", {});
  const agent = array(inventory.agents)
    .map(object)
    .find(
      (candidate) =>
        candidate.pane_id === target.pane &&
        candidate.terminal_id === target.agent &&
        sameSession(candidate.agent_session, target.session),
    );
  if (!agent) return;
  const result = await api(terminalPath, "agent.read", { target: `hc:${pane}` });
  const text = object(result.read).text;
  return typeof text === "string" ? { token: target.token, text } : undefined;
}

export function workspaceSampler(terminalPath: string) {
  const previous = new Map<string, string>();
  let previousFacts: Map<string, string> | undefined;
  let previousTerminalAgents: ObjectValue[] = [];
  let knownProviders: Awaited<ReturnType<typeof providers>> | undefined;
  let providerScanAt = 0;

  return async (catalog: Catalog, interest: WorkspaceInterest): Promise<WorkspaceUpdate[]> => {
    const updates: WorkspaceUpdate[] = [];
    const changed = (topic: string, value: Json, stamp = JSON.stringify(value)) => {
      if (previous.get(topic) === stamp) return;
      previous.set(topic, stamp);
      updates.push({ workspace: { topic, value } });
    };
    const inventory = (async () => {
      // Isolate Herdr terminal failures so harness inventory, facts, and
      // persisted history notices never stall or drop on a terminal error.
      const terminalPromise =
        terminalPath === "none"
          ? Promise.resolve<ObjectValue[]>([])
          : api(terminalPath, "agent.list", {})
              .then((result) => {
                const list = array(result.agents).map(object);
                previousTerminalAgents = list;
                return list;
              })
              .catch(() => previousTerminalAgents);
      const [terminal, harness] = await Promise.all([
        terminalPromise,
        harnessAgents(catalog.sessions).catch(() => [] as ObjectValue[]),
      ]);
      const agents = { terminal, harness };
      if (!knownProviders || Date.now() - providerScanAt >= 120_000) {
        knownProviders = await providers({ checkAntigravityAuth: false });
        providerScanAt = Date.now();
      }
      changed(
        "inventory",
        json({ terminal: agents.terminal, agents: agents.harness, providers: knownProviders }),
      );
      const observation: WorkspaceObservation = {
        records: catalog.sessions,
        agents: [...agents.terminal, ...agents.harness],
        history: {},
        historyTarget: interest.history,
      };
      const facts = await notificationFacts(terminalPath, true, observation);
      const projected = facts.facts.map(
        ({ session_id, thread, controls, controls_known, interaction, git_workspace }) =>
          json({
            session_id,
            thread,
            controls,
            controls_known,
            interaction,
            git_workspace,
          }) as ObjectValue,
      );
      const currentFacts = new Map(
        projected.map((fact) => [String(fact.session_id), JSON.stringify(fact)]),
      );
      const changedFacts = projected.filter(
        (fact) =>
          previousFacts?.get(String(fact.session_id)) !== currentFacts.get(String(fact.session_id)),
      );
      const removedFacts = [...(previousFacts?.keys() ?? [])].filter((id) => !currentFacts.has(id));
      if (!previousFacts || changedFacts.length || removedFacts.length) {
        updates.push({
          workspace: { topic: "facts", value: { changed: changedFacts, removed: removedFacts } },
        });
      }
      previousFacts = currentFacts;
      const { history, historySource } = observation;
      const target = interest.history;
      const version = target ? history[target] : undefined;
      if (target && version && historySource && interest.history_receipts) {
        const stamp = JSON.stringify([target, version, historySource.reference]);
        if (previous.get("history") !== stamp) {
          const cursor = interest.history_receipts.cursor;
          const receipt = cursor
            ? await historyReceipt(
                historySource.file,
                historySource.reference.agent,
                version,
                cursor,
              )
            : undefined;
          changed(
            "history",
            json({ [target]: { stamp: version, reference: historySource.reference, receipt } }),
            stamp,
          );
        }
      } else {
        changed("history", history);
      }
    })();
    const telemetry = resources(interest.resources === true).then((profile) => {
      if (interest.resources) {
        changed("resources", profile);
        previous.set("admission", JSON.stringify(admission(profile)));
      } else {
        previous.delete("resources");
        changed("admission", profile, JSON.stringify(admission(profile)));
      }
    });
    const swarm = interest.swarm;
    if (swarm) {
      const ref = catalog.sessions.find((record) => record.id === swarm.session)?.reference;
      let snapshot: Json = { status: "empty" };
      if (
        ref?.source === "kite:harness" &&
        ref.agent === "antigravity" &&
        ref.kind === "id" &&
        UUID.test(ref.value)
      ) {
        try {
          snapshot = swarmSnapshotJson(ref.value, swarm.expanded ? {} : { tail: 1 });
        } catch {
          snapshot = { status: "unavailable" };
        }
      }
      changed("swarm", { token: swarm.token, snapshot });
    } else {
      previous.delete("swarm");
    }
    changed("notifications", notificationsSequence());
    // A transient terminal read failure preserves the last inventory. The
    // other topics can still advance and the next host observation retries.
    await Promise.allSettled([inventory, telemetry]);
    return updates;
  };
}
