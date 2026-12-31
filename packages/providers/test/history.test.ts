import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  appendFileSync,
  closeSync,
  mkdtempSync,
  openSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { object, parse, string } from "@kite/protocol";
import {
  cursorPosition,
  firstClaudeTitle,
  historyProjection,
  historyReceipt,
  historyStamp,
  questionRecords,
  sourceLine,
} from "../src/history";
import { readGeneratedImage, uploadedFile } from "../src/uploads";

let home = "",
  previous: string | undefined;
beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), "kite-history-test-"));
  previous = process.env.HOME;
  process.env.HOME = home;
});
afterEach(() => {
  if (previous === undefined) delete process.env.HOME;
  else process.env.HOME = previous;
  rmSync(home, { recursive: true, force: true });
});
const message = (text: string) =>
  `${JSON.stringify({
    type: "response_item",
    payload: { type: "message", role: "assistant", content: [{ type: "text", text }] },
  })}\n`;
function projection(body: Buffer): { control: string; rows: string[] } {
  const text = body.toString(),
    first = text.indexOf("\n"),
    second = text.indexOf("\n", first + 1),
    size = Number(text.slice(first + 1, second)),
    offset = second + 1;
  return {
    control: text.slice(offset, offset + size),
    rows: text
      .slice(offset + size)
      .trim()
      .split("\n"),
  };
}
describe("append-safe complete history projection", () => {
  test("Claude title discovery rechecks an untitled file on append or rewrite", () => {
    const file = join(home, "claude-titles.jsonl");
    const invalid = '{"type":"ai-title","aiTitle":"   "}\n';
    const valid = '{"type":"ai-title","aiTitle":"One"}\n';
    writeFileSync(file, invalid);
    expect(firstClaudeTitle(file)).toBeUndefined();
    expect(firstClaudeTitle(file)).toBeUndefined();
    appendFileSync(file, valid);
    expect(firstClaudeTitle(file)).toBe("One");
    writeFileSync(file, invalid);
    expect(firstClaudeTitle(file)).toBeUndefined();
    writeFileSync(file, valid);
    expect(firstClaudeTitle(file)).toBe("One");
  });

  for (const provider of ["codex", "claude"]) {
    test(`defers ${provider} tool details above the history transport limit before paging`, async () => {
      const file = join(home, `${provider}-long-tools.jsonl`);
      const claude = provider === "claude";
      const encode = (
        block: Record<string, unknown>,
        role = "assistant",
        toolUseResult?: Record<string, unknown>,
      ) =>
        `${JSON.stringify(
          claude
            ? { type: role, message: { role, content: [block] }, toolUseResult }
            : { type: "response_item", payload: block },
        )}\n`;
      writeFileSync(
        file,
        claude ? encode({ type: "text", text: "before tools" }) : message("before tools"),
      );
      const initial = projection(
        await historyProjection(file, undefined, undefined, provider, "latest", "", true),
      );
      const cursor = string(object(parse(string(initial.rows[0]))).end);
      const output = `result\n${"x".repeat(5 * 1024 * 1024)}`;
      const input = {
        command: `run\n${"y".repeat(5 * 1024 * 1024)}`,
        description: "Verify the build",
      };
      const args = JSON.stringify(input, null, claude ? 2 : undefined);
      appendFileSync(
        file,
        encode(
          claude
            ? { type: "tool_use", id: "call", name: "Bash", input }
            : { type: "function_call", call_id: "call", name: "exec", arguments: args },
        ) +
          encode(
            claude
              ? { type: "tool_result", tool_use_id: "call", content: output, is_error: true }
              : { type: "function_call_output", call_id: "call", output },
            "user",
            claude ? { stdout: output, stderr: "", interrupted: false, isImage: false } : undefined,
          ),
      );

      const latest = await historyProjection(
        file,
        undefined,
        undefined,
        provider,
        "latest",
        "",
        true,
      );
      const latestEnd = string(object(parse(string(projection(latest).rows[0]))).end);
      for (const page of [
        latest,
        await historyProjection(file, undefined, cursor, provider, "latest", "", true),
        await historyProjection(file, latestEnd, undefined, provider, "latest", "", true),
        await historyProjection(file, undefined, undefined, provider, cursor, "", true),
      ]) {
        expect(page.length).toBeLessThan(4096);
        const tools = projection(page)
          .rows.slice(-2)
          .map((line) => {
            const record = object(parse(line));
            if (!claude) return object(record.payload);
            const content = object(record.message).content;
            return object(Array.isArray(content) && content[0]);
          });
        if (claude) {
          expect(tools[1]?.type).toBe("tool_result");
          expect(tools[1]?.is_error).toBe(true);
          expect(page.includes("toolUseResult")).toBe(false);
        }
        const inputFile = object(tools[0]?._kite_arguments_file);
        const preview = claude
          ? object(tools[0]?.input)
          : object(parse(string(tools[0]?.arguments)));
        expect(preview.description).toBe("Verify the build");
        const outputFile = object(tools[1]?._kite_output_file);
        expect(
          uploadedFile(string(inputFile.id), string(inputFile.name)).equals(Buffer.from(args)),
        ).toBe(true);
        expect(
          uploadedFile(string(outputFile.id), string(outputFile.name)).equals(Buffer.from(output)),
        ).toBe(true);
      }
    });
  }

  test("large code calls preserve a purpose line separately from the literal program", async () => {
    const file = join(home, "script.jsonl");
    const input = `// @exec: {"yield_time_ms": 1000}\n// Purpose: 验证会话列表\n${'text("code");'.repeat(200)}`;
    writeFileSync(
      file,
      `${JSON.stringify({
        type: "response_item",
        payload: { type: "custom_tool_call", call_id: "script", name: "exec", input },
      })}\n`,
    );
    const page = projection(
      await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
    );
    const tool = object(object(parse(string(page.rows[1]))).payload);
    expect(parse(string(tool.arguments))).toEqual({
      comment: "Purpose: 验证会话列表",
      text: "// Purpose: 验证会话列表",
    });
    const detail = object(tool._kite_arguments_file);
    expect(uploadedFile(string(detail.id), string(detail.name)).toString()).toBe(input);
  });

  test("deferred external tool payloads preserve bounded semantic fields and strip large bodies", async () => {
    const file = join(home, "external.jsonl");
    const args = {
      toolSummary: "核对文档",
      text: "body-secret".repeat(200),
      title: "Release notes",
      action: "create",
    };
    const payload = {
      type: "function_call",
      call_id: "m",
      name: "mcp__notes__create",
      arguments: JSON.stringify(args),
    };
    writeFileSync(file, `${JSON.stringify({ type: "response_item", payload })}\n`);
    const page = await historyProjection(file, undefined, undefined, "codex", "latest", "", true);
    expect(page.includes("body-secret")).toBe(false);
    const tool = object(object(parse(string(projection(page).rows[1]))).payload);
    const previewStr = string(tool.arguments);
    expect(Buffer.byteLength(previewStr, "utf8")).toBeLessThanOrEqual(1024);
    expect(parse(previewStr)).toEqual({
      toolSummary: "核对文档",
      title: "Release notes",
      action: "create",
    });
    const detail = object(tool._kite_arguments_file);
    expect(uploadedFile(string(detail.id), string(detail.name)).toString()).toBe(payload.arguments);
  });

  test("deferred tool previews stay <= 1 KiB while keeping bounded semantic fields and full detail files", async () => {
    const input = {
      subject: "跟进",
      description: "内部报价".repeat(500),
      Description: "unused-capitalized",
      title: "Inspect dashboard",
    };
    for (const name of ["Agent", "Task", "mcp__cua_repl__js"]) {
      const file = join(home, `${name}.jsonl`);
      const block = { type: "tool_use", id: "t", name, input };
      const record = { type: "assistant", message: { content: [block] } };
      writeFileSync(file, `${JSON.stringify(record)}\n`);
      const page = await historyProjection(
        file,
        undefined,
        undefined,
        "claude",
        "latest",
        "",
        true,
      );
      const message = object(object(parse(string(projection(page).rows[1]))).message);
      const tool = object(Array.isArray(message.content) && message.content[0]);
      const previewObj = object(tool.input);
      expect(Buffer.byteLength(JSON.stringify(previewObj), "utf8")).toBeLessThanOrEqual(1024);
      expect(previewObj.title).toBe("Inspect dashboard");
      expect(typeof previewObj.description).toBe("string");
      expect(Array.from(string(previewObj.description)).length).toBeLessThanOrEqual(120);
      expect(previewObj.Description).toBeUndefined();
      const detail = object(tool._kite_arguments_file);
      expect(uploadedFile(string(detail.id), string(detail.name)).toString()).toBe(
        JSON.stringify(input, null, 2),
      );
    }
  });

  test("retains failed terminal records in display pages and only their outcome in controls", async () => {
    const file = join(home, "failed-turn.jsonl");
    const error = {
      message: "Selected model is at capacity. Please try a different model.",
      codex_error_info: "server_overloaded",
    };
    writeFileSync(file, message("progress"));
    const cursor = string(
      object(parse(string(projection(await historyProjection(file)).rows[0]))).end,
    );
    const failed = {
      type: "event_msg",
      payload: { type: "task_complete", turn_id: "failed-turn", last_agent_message: null, error },
    };
    appendFileSync(file, `${JSON.stringify(failed)}\n`);
    const page = projection(await historyProjection(file, undefined, cursor));
    expect(page.rows).toHaveLength(2);
    expect(object(parse(string(page.rows[1]))).payload).toEqual(failed.payload);
    expect(object(parse(page.control.trim())).payload).toEqual({
      type: "task_complete",
      turn_id: "failed-turn",
      failed: true,
    });
    expect(page.control).not.toContain(error.message);
    expect(page.control).not.toContain("last_agent_message");

    // Previously cached terminal records had already dropped the error field.
    const directory = join(home, ".local/state/kite/codex/history");
    const name = readdirSync(directory).find((name) => name.endsWith(".json"));
    if (!name) throw new Error("history cache missing");
    const cache = join(directory, name);
    const saved = object(parse(readFileSync(cache, "utf8")));
    saved.version = 3;
    saved.rows = [
      { type: "event_msg", payload: { type: "task_complete", turn_id: "failed-turn" } },
    ];
    writeFileSync(cache, JSON.stringify(saved));
    expect(object(parse((await questionRecords(file)).toString().trim())).payload).toEqual({
      type: "task_complete",
      turn_id: "failed-turn",
      failed: true,
    });

    appendFileSync(
      file,
      `${message("continued")}${JSON.stringify({ type: "event_msg", payload: { type: "task_complete", turn_id: "next-turn", error: null } })}\n`,
    );
    const recovered = projection(await historyProjection(file));
    expect(recovered.rows.slice(1).map((row) => object(parse(row)).type)).toEqual([
      "response_item",
      "event_msg",
      "response_item",
    ]);
    expect(object(parse(recovered.control.trim())).payload).toEqual({
      type: "task_complete",
      turn_id: "next-turn",
      failed: false,
    });
  });
  test("pages backwards and forwards without dropping or duplicating messages", async () => {
    const file = join(home, "rollout.jsonl");
    writeFileSync(
      file,
      Array.from({ length: 750 }, (_, i) => message(`${i}:${"x".repeat(4096)}`)).join(""),
    );
    let body = projection(await historyProjection(file)),
      page = object(parse(string(body.rows[0])));
    expect(page.has_older).toBe(true);
    const offsets = new Set<number>();
    let count = 0;
    while (true) {
      for (const line of body.rows.slice(1)) {
        const r = object(parse(line));
        const offset = Number(r._kite_offset);
        expect(offsets.has(offset)).toBe(false);
        offsets.add(offset);
        count++;
      }
      if (!page.has_older) break;
      body = projection(await historyProjection(file, string(page.start)));
      page = object(parse(string(body.rows[0])));
    }
    expect(count).toBe(750);
    const last = projection(await historyProjection(file)),
      cursor = string(object(parse(string(last.rows[0]))).end);
    appendFileSync(file, message("appended"));
    const next = projection(await historyProjection(file, undefined, cursor));
    expect(next.rows).toHaveLength(2);
    expect(string(next.rows[1])).toContain("appended");
    writeFileSync(file, message("truncated"));
    expect(historyProjection(file, undefined, cursor)).rejects.toThrow("source changed");
  });
  test("indexes old questions across the whole log and retries partial records", async () => {
    const file = join(home, "questions.jsonl"),
      call = {
        type: "response_item",
        payload: {
          type: "function_call",
          name: "request_user_input_async",
          call_id: "owned-question",
          arguments: '{"questions":[]}',
        },
      };
    writeFileSync(file, `${JSON.stringify(call)}\n${message("ordinary")}`);
    expect((await questionRecords(file)).toString()).toContain("owned-question");
    appendFileSync(
      file,
      '{"type":"response_item","payload":{"type":"function_call_output","call_id":"owned-question","output":"accepted"}}',
    );
    expect((await questionRecords(file)).toString()).not.toContain("accepted");
    appendFileSync(file, "\n");
    expect((await questionRecords(file)).toString()).toContain("accepted");
    const result = projection(await historyProjection(file));
    expect(result.control).toContain("owned-question");
    expect(result.control).not.toContain("ordinary");

    const askFile = join(home, "ask-question.jsonl");
    writeFileSync(
      askFile,
      `${JSON.stringify({
        type: "response_item",
        payload: {
          type: "function_call",
          name: "Run ask_question",
          call_id: "turn-1:call-ask",
          arguments: JSON.stringify({
            questions: [{ question: "Choose modes", options: ["A", "B"], is_multi_select: true }],
          }),
        },
      })}\n`,
    );
    expect((await questionRecords(askFile)).toString()).toContain("Run ask_question");
  });
  test("strips inline images using bounded chunks, including escaped quotes", () => {
    const file = join(home, "images.jsonl");
    writeFileSync(
      file,
      `${JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [
            {
              type: "input_image",
              image_url: `data:image/png;base64,${"a".repeat(5 * 1024 * 1024)}\\"tail`,
            },
            { type: "input_text", text: "kept" },
          ],
        },
      })}\n`,
    );
    const fd = openSync(file, "r");
    try {
      const line = sourceLine(fd, 0, 2048);
      expect(line.complete).toBe(true);
      expect(line.text).toContain('"image_url":""');
      expect(line.text).toContain("kept");
      expect(line.text?.length).toBeLessThan(2048);
    } finally {
      closeSync(fd);
    }
  });
  test("projects generated image bytes to immutable attachments", async () => {
    const file = join(home, "generated.jsonl"),
      image = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10, 0]);
    writeFileSync(
      file,
      `${JSON.stringify({ type: "response_item", payload: { type: "image_generation_call", id: "owned", result: image.toString("base64"), encrypted_content: "private-reasoning", status: "completed" } })}\n`,
    );
    const body = projection(await historyProjection(file));
    const row = object(parse(string(body.rows[1]))),
      payload = object(row.payload);
    expect(payload.result).toBeUndefined();
    expect(payload.encrypted_content).toBeUndefined();
    const images = payload._kite_images;
    expect(Array.isArray(images)).toBe(true);
    if (!Array.isArray(images)) throw new Error("image metadata missing");
    expect(readGeneratedImage(string(object(images[0]).id))).toEqual(image);
    expect(readFileSync(file, "utf8")).toContain("private-reasoning");
  });
  test("rejects malformed cursor and direction conflicts", async () => {
    expect(() => cursorPosition("../escape", { dev: 1, ino: 2, size: 10 })).toThrow();
    expect(() => cursorPosition("1:3:0:10", { dev: 1, ino: 2, size: 10 })).toThrow();
    expect(historyProjection(join(home, "unused"), "before", "after")).rejects.toThrow(
      "one history direction",
    );
  });
});

test("unchanged controls keep the same cache file, same-size rewrites and partial appends are observed", async () => {
  const file = join(home, "marks.jsonl");
  const terminal = (id: string) =>
    `${JSON.stringify({ type: "event_msg", payload: { type: "task_complete", turn_id: id } })}\n`;
  writeFileSync(file, terminal("old"));
  expect((await questionRecords(file)).toString()).toContain("old");
  const dir = join(home, ".local/state/kite/codex/history");
  const cache = join(dir, string(readdirSync(dir).find((n) => n.endsWith(".json"))));
  const stamp = () => statSync(cache, { bigint: true }).ino;
  const before = stamp();
  await questionRecords(file);
  expect(stamp()).toBe(before);
  writeFileSync(file, terminal("new"));
  utimesSync(file, 100, 100);
  expect((await questionRecords(file)).toString()).toContain("new");
  expect(stamp()).not.toBe(before);
  appendFileSync(file, terminal("end").trim());
  expect((await questionRecords(file)).toString()).not.toContain("end");
  const partial = stamp();
  await questionRecords(file);
  expect(stamp()).toBe(partial);
  appendFileSync(file, "\n");
  expect((await questionRecords(file)).toString()).toContain("end");
  writeFileSync(cache, "{corrupt");
  expect((await questionRecords(file)).toString()).toContain("end");
  writeFileSync(file, "");
  expect((await questionRecords(file)).length).toBe(0);
});

test("records crossing a block boundary retain UTF-8 text and work in both directions", async () => {
  const file = join(home, "edge.jsonl");
  const filler = (size: number) => message("x".repeat(size - Buffer.byteLength(message(""))));
  for (const length of [65535, 65536, 65537]) {
    writeFileSync(file, filler(length));
    const first = object(parse(string(projection(await historyProjection(file)).rows[0])));
    appendFileSync(file, message("三🌙".repeat(20000)) + message("tail"));
    const forward = projection(await historyProjection(file, undefined, string(first.end)));
    const latest = projection(await historyProjection(file));
    expect(forward.rows.slice(1)).toEqual(latest.rows.slice(2));
    expect(forward.rows[1]).toContain("三🌙".repeat(20000));
    expect(forward.rows[2]).toContain("tail");
  }
});

test("a chat reads one recent window, then only appended records, with separate older pages", async () => {
  const file = join(home, "window.jsonl");
  const read = async (known = "latest", before?: string) => {
    const body = projection(await historyProjection(file, before, undefined, "codex", known));
    return { page: object(parse(string(body.rows[0]))), rows: body.rows.slice(1) };
  };
  writeFileSync(file, Array.from({ length: 900 }, (_, i) => message(`row-${i}`)).join(""));
  const latest = await read();
  expect(latest.page.has_older).toBe(true);
  expect(latest.rows.length).toBe(64);
  expect(latest.rows.at(-1)).toContain("row-899");
  const older = await read("latest", string(latest.page.start));
  expect(older.rows.length).toBe(256);
  expect(older.rows.at(-1)).toContain("row-835");
  appendFileSync(file, `${JSON.stringify({ type: "event_msg", payload: {} })}\n`);
  const empty = await read(string(latest.page.end));
  expect(empty.rows.length).toBe(0);
  appendFileSync(file, message("new reply"));
  const appended = await read(string(empty.page.end));
  expect(appended.rows.length).toBe(1);
  expect(appended.rows[0]).toContain("new reply");
  expect(appended.page.start?.toString().split(":")[2]).toBe(
    latest.page.end?.toString().split(":")[2],
  );
  writeFileSync(file, `${JSON.stringify({ type: "session_meta" })}\n${message("rewritten")}`);
  const replacement = await read(string(appended.page.end));
  expect(replacement.rows[0]).toContain("rewritten");
  expect(replacement.page.has_older).toBe(false);
  appendFileSync(file, message(`long${"x".repeat(80_000)}`));
  const big = await read();
  expect(big.rows.length).toBe(1);
  expect(big.rows[0]?.length).toBeGreaterThan(80_000);
});

test("an answered form can be indexed before its display row reaches the client", async () => {
  const file = join(home, "question-window.jsonl");
  const row = (payload: Record<string, unknown>) =>
    `${JSON.stringify({ type: "response_item", payload })}\n`;
  const call = "budget";
  const question = "Budget?";
  const replies = [
    {
      questionItemId: JSON.stringify(["request_user_input_async", call, 0]),
      question,
      answer: "$1",
    },
  ];
  const answer = row({
    type: "message",
    role: "user",
    id: "answer",
    content: [
      {
        type: "input_text",
        text: `<send_user_message_question_reply>\n${JSON.stringify(replies)}\n</send_user_message_question_reply>`,
      },
    ],
  });
  writeFileSync(
    file,
    row({
      type: "function_call",
      call_id: call,
      name: "request_user_input_async",
      arguments: JSON.stringify({ questions: [{ title: question }] }),
    }) + row({ type: "function_call_output", call_id: call, output: '{"accepted":true}' }),
  );
  const follow = async (cursor: string) =>
    projection(await historyProjection(file, undefined, undefined, "codex", cursor));
  const cursor = string(object(parse(string((await follow("latest")).rows[0]))).end);
  appendFileSync(file, answer + message("progress").repeat(511));
  expect((await follow(cursor)).rows[1]).toContain('"id":"answer"');
  appendFileSync(file, message("one more"));
  const latest = await follow(cursor);
  expect(latest.control).toContain("$1");
  expect(latest.rows.join("")).not.toContain('"id":"answer"');
  const missing = projection(await historyProjection(file, undefined, cursor, "codex", "latest"));
  expect(missing.rows[1]).toContain('"id":"answer"');
});

test("an append receipt omits streamed text and rejects a changed cursor anchor", async () => {
  const file = join(home, "append.jsonl");
  const latest = "Streamed final text. ".repeat(128);
  const record = `${JSON.stringify({
    type: "response_item",
    payload: {
      type: "message",
      role: "assistant",
      id: "streamed",
      content: [{ type: "output_text", text: latest }],
    },
  })}\n`;
  writeFileSync(file, message("first message"));
  const initial = projection(
    await historyProjection(file, undefined, undefined, "codex", "latest", ""),
  );
  const page = object(parse(string(initial.rows[0])));
  const cursor = {
    end: string(page.end),
    anchor: string(page.anchor),
    controls_stamp: string(page.controls_stamp),
  };

  appendFileSync(file, record);
  const receipt = await historyReceipt(file, "codex", historyStamp(file), cursor);
  expect(receipt?.items.map((item) => item.id)).toEqual(["streamed"]);
  expect(receipt?.page.controls_unchanged).toBe(true);
  expect(JSON.stringify(receipt)).not.toContain(latest);

  writeFileSync(file, message("other message") + record);
  expect(await historyReceipt(file, "codex", historyStamp(file), cursor)).toBeUndefined();
  const rewritten = projection(
    await historyProjection(
      file,
      undefined,
      undefined,
      "codex",
      cursor.end,
      cursor.controls_stamp,
      true,
      cursor.anchor,
    ),
  );
  expect(object(parse(string(rewritten.rows[0]))).reset).toBe(true);
  expect(rewritten.rows.slice(1)).toHaveLength(2);
  expect(rewritten.rows[1]).toContain("other message");
  expect(rewritten.rows[2]).toContain("streamed");
});

test("owner checkpoint and final reply use their top-level ID in history receipts", async () => {
  const file = join(home, "owner.jsonl");
  const id = "owner-reply";
  const checkpoint = {
    type: "kite_stream",
    id,
    payload: {
      prefix: [],
      text: "streamed",
      _kite_stream_revision: 1,
      _kite_stream_final: false,
    },
  };
  const final = {
    type: "response_item",
    id,
    payload: {
      type: "message",
      role: "assistant",
      content: [{ type: "text", text: "streamed in full" }],
      _kite_stream_revision: 2,
      _kite_stream_final: true,
    },
  };
  writeFileSync(file, message("history"));
  for (const [row, expectedRevision, expectedFinal] of [
    [checkpoint, 1, false],
    [final, 2, true],
  ] as const) {
    const previous = projection(
      await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
    );
    const page = object(parse(string(previous.rows[0])));
    const cursor = {
      end: string(page.end),
      anchor: string(page.anchor),
      controls_stamp: string(page.controls_stamp),
    };
    appendFileSync(file, `${JSON.stringify(row)}\n`);
    const result = await historyReceipt(file, "antigravity", historyStamp(file), cursor);
    expect(result?.items).toMatchObject([
      {
        id,
        stream_revision: expectedRevision,
        stream_final: expectedFinal,
        ...(expectedFinal === false
          ? {
              stream_raw_bytes: Buffer.byteLength("streamed", "utf8"),
            }
          : {}),
      },
    ]);
    if (expectedFinal === false) {
      expect(result?.items[0]?.stream_raw_sha256).toMatch(/^[0-9a-f]{64}$/);
    }
  }
});

test("a rewritten prefix invalidates cached question controls even when the file grew", async () => {
  const file = join(home, "questions.jsonl");
  const question = (call_id: string) =>
    `${JSON.stringify({ type: "response_item", payload: { type: "function_call", name: "ask_question", call_id } })}\n`;
  writeFileSync(file, question("old"));
  expect((await questionRecords(file)).toString()).toContain("old");
  writeFileSync(file, question("new") + message("another"));
  const next = (await questionRecords(file)).toString();
  expect(next).toContain("new");
  expect(next).not.toContain("old");
});

test("receipt and ordinary follow reject a rewritten prefix behind an identical long message", async () => {
  const file = join(home, "shared-tail.jsonl");
  const row = (id: string, text = id) =>
    `${JSON.stringify({ type: "response_item", payload: { type: "message", role: "assistant", id, content: [{ type: "text", text }] } })}\n`;
  const tail = row("T", "x".repeat(5000));
  writeFileSync(file, row("A") + tail);
  const initial = projection(
    await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
  );
  const page = object(parse(string(initial.rows[0])));
  const cursor = {
    end: string(page.end),
    anchor: string(page.anchor),
    controls_stamp: string(page.controls_stamp),
  };
  writeFileSync(file, row("B") + tail + row("C"));
  expect(await historyReceipt(file, "codex", historyStamp(file), cursor)).toBeUndefined();
  const next = projection(
    await historyProjection(
      file,
      undefined,
      undefined,
      "codex",
      cursor.end,
      cursor.controls_stamp,
      true,
      cursor.anchor,
    ),
  );
  const header = object(parse(string(next.rows[0])));
  expect(header.reset).toBe(true);
  expect(string(header.start).split(":")[2]).toBe("0");
  expect(next.rows.slice(1).map((line) => object(object(parse(line)).payload).id)).toEqual([
    "B",
    "T",
    "C",
  ]);
});

test("a reset rebuilds controls behind a long unchanged metadata suffix", async () => {
  const file = join(home, "shared-context.jsonl");
  const input = (call_id: string) =>
    `${JSON.stringify({ type: "response_item", payload: { type: "function_call", name: "ask_question", call_id } })}\n`;
  const tail = `${JSON.stringify({ type: "turn_context", data: "x".repeat(5000) })}\n`;
  writeFileSync(file, input("old") + tail);
  const initial = projection(
    await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
  );
  const page = object(parse(string(initial.rows[0])));
  const cursor = {
    end: string(page.end),
    anchor: string(page.anchor),
    controls_stamp: string(page.controls_stamp),
  };
  writeFileSync(file, input("new") + tail + message("C"));
  const indexed = await questionRecords(file);
  expect(object(object(parse(indexed.toString().trim())).payload).call_id).toBe("new");
  expect(await historyReceipt(file, "codex", historyStamp(file), cursor)).toBeUndefined();
  const next = projection(
    await historyProjection(
      file,
      undefined,
      undefined,
      "codex",
      cursor.end,
      cursor.controls_stamp,
      true,
      cursor.anchor,
    ),
  );
  const header = object(parse(string(next.rows[0])));
  expect(header.reset).toBe(true);
  expect(header.controls_unchanged).toBe(false);
  expect(header.controls_stamp).not.toBe(cursor.controls_stamp);
  expect(object(object(parse(next.control.trim())).payload).call_id).toBe("new");
});
