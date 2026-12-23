import { expect, test } from "bun:test";
import type { Catalog, SessionRecord } from "@kite/protocol";
import { catalogUpdate } from "../src/catalog-watch";

const row = (id: string, title: string) => ({ id, title }) as SessionRecord;
const snapshot = (revision: number, ...sessions: SessionRecord[]): Catalog => ({
  version: 1,
  revision,
  sessions,
  now_ms: 1000,
});

test("catalog subscription is quiet until change and sends only edits and necessary ordering", () => {
  const a = row("a", "first"),
    b = row("b", "second"),
    c = row("c", "third");
  const first = snapshot(4, a, b);
  const initial = catalogUpdate(first, "");
  expect(initial?.changed).toEqual([a, b]);
  const known = initial?.stamp ?? "";
  expect(catalogUpdate(first, known)?.changed).toEqual([]);
  expect(catalogUpdate({ ...first, now_ms: 1300 }, known, first)).toBeUndefined();
  const renamed = snapshot(5, a, row("b", "updated"));
  const change = catalogUpdate(renamed, known, first);
  expect(change?.changed).toEqual([row("b", "updated")]);
  expect(change).not.toHaveProperty("order", expect.any(Array));
  const next = catalogUpdate(snapshot(7, c, a), change?.stamp ?? "", renamed);
  expect(next?.changed).toEqual([c]);
  expect(next).toMatchObject({ order: ["c", "a"] });
  const again = catalogUpdate(renamed, known);
  expect(again?.changed).toEqual(renamed.sessions);
});
