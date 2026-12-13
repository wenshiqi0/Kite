import {
  array,
  boolean,
  boundedString,
  check,
  delegationPolicy,
  type ObjectValue,
  object,
  optionalString,
  string,
} from "@kite/protocol";

type Field = {
  id: string;
  question: string;
  options: string[];
  allowOther: boolean;
  multiSelect: boolean;
  secret: boolean;
};

export type ParentQuestion = {
  kind: "question";
  id: string;
  turnId: string;
  questionId: string;
  question: string;
  questions: Field[];
};

function text(value: unknown, max: number) {
  const result = string(value);
  check(result.trim() && Buffer.byteLength(result) <= max, "invalid question or answer length");
  return result;
}

// A fresh form identity prevents late replies from matching a recycled
// provider request id. Only the gateway maps the form back to the native id.
export function parentQuestion(
  turnId: string,
  id: string,
  fields: unknown,
  asyncTool?: "ask_question" | "request_user_input_async",
): ParentQuestion {
  const rows = array(fields);
  check(rows.length && rows.length <= 12 && id && id.length <= 256, "invalid question form");
  const questions = rows.map((entry, i) => {
    const row = object(entry);
    const choices = array(row.options ?? []);
    check(choices.length <= 32, "too many question options");
    return {
      id: asyncTool ? JSON.stringify([asyncTool, id, i]) : text(row.id, 1024),
      question: text(row.question ?? row.title, 16384),
      options: choices.map((v) => text(typeof v === "string" ? v : object(v).label, 2048)),
      allowOther: !!asyncTool || row.isOther === true || !choices.length,
      multiSelect: row.isMultiSelect === true || row.is_multi_select === true,
      secret: row.isSecret === true,
    };
  });
  check(new Set(questions.map((q) => q.id)).size === questions.length, "duplicate question id");
  check(Buffer.byteLength(JSON.stringify(questions)) <= 48 * 1024, "question form too large");
  return {
    kind: "question",
    id,
    turnId,
    questionId: crypto.randomUUID(),
    question: questions
      .map((q) => q.question)
      .join("\n")
      .slice(0, 1024),
    questions,
  };
}

// Async questions can outlive their turn. The saved public turn projection
// carries only still-open forms, never the parent's answers or command grants.
export type FollowUps = { policy: ReturnType<typeof delegationPolicy>; forms: ParentQuestion[] };

export function readFollowUps(value: unknown): FollowUps {
  const data = object(value);
  const rows = array(data.forms);
  check(
    rows.length <= 8 && Buffer.byteLength(JSON.stringify(rows)) <= 64 * 1024,
    "invalid follow-ups",
  );
  const forms = rows.map((raw): ParentQuestion => {
    const form = object(raw);
    const fields = array(form.questions);
    check(fields.length > 0 && fields.length <= 12, "invalid saved questions");
    return {
      kind: "question",
      id: text(form.id, 1024),
      turnId: boundedString(form.turnId, 128),
      questionId: boundedString(form.questionId, 64),
      question: optionalString(form.question),
      questions: fields.map((value) => {
        const q = object(value);
        return {
          id: string(q.id),
          question: text(q.question, 16384),
          options: array(q.options).map(string),
          allowOther: boolean(q.allowOther),
          multiSelect: boolean(q.multiSelect),
          secret: boolean(q.secret),
        };
      }),
    };
  });
  return { policy: delegationPolicy(data.policy), forms };
}

export function answerQuestion(form: ParentQuestion, input: unknown) {
  const answers = array(input);
  check(answers.length === form.questions.length, "answer every question in order");
  const replies = form.questions.map((field, i) => {
    const raw = text(answers[i], 16384);
    const answer = field.secret ? raw : raw.trim();
    if (!field.allowOther) {
      const choices = field.multiSelect ? answer.split("\n").map((s) => s.trim()) : [answer];
      check(
        choices.every((v) => field.options.includes(v)),
        "answer must be an offered option",
      );
    }
    return { questionItemId: field.id, question: field.question, answer };
  });
  // The native request and async follow-up formats match kite-agent/interaction.rs.
  const rpc: ObjectValue = Object.fromEntries(
    replies.map((r) => [r.questionItemId, { answers: [r.answer] }]),
  );
  const message = `<send_user_message_question_reply>\n${JSON.stringify(replies)}\n</send_user_message_question_reply>`;
  return { rpc, message };
}
