//! Live app-server interaction state. Requests are correlated to one thread and turn.
use crate::{Approval, Choice, composer::Error, fingerprint};
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Activity {
    #[default]
    Idle,
    Sending,
    Thinking,
    Tool,
    Responding,
    Waiting,
    Failed,
}
#[derive(Clone, Debug, Deserialize)]
pub struct OptionItem {
    pub label: String,
    pub description: String,
}
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Question {
    pub id: String,
    pub header: String,
    pub question: String,
    #[serde(default)]
    pub is_other: bool,
    #[serde(default)]
    pub is_secret: bool,
    #[serde(default, alias = "is_multi_select")]
    pub is_multi_select: bool,
    pub options: Option<Vec<OptionItem>>,
}
#[derive(Clone, Debug)]
pub struct QuestionPrompt {
    pub id: String,
    pub questions: Vec<Question>,
    pub blocking: bool,
}
impl QuestionPrompt {
    /// Called after transport validation succeeds; secrets never enter display history.
    pub fn reply_records(&self, answers: &[Answer]) -> Vec<crate::QuestionReply> {
        self.questions
            .iter()
            .filter_map(|q| {
                let answer = answers.iter().find(|a| a.question_id == q.id)?;
                Some(crate::QuestionReply {
                    id: q.id.clone(),
                    question: q.question.clone(),
                    answer: if q.is_secret {
                        "••••".into()
                    } else {
                        answer.value.trim().into()
                    },
                })
            })
            .collect()
    }
}
#[derive(Clone, Debug)]
pub struct Answer {
    pub question_id: String,
    pub value: String,
}
#[derive(Clone)]
struct PendingQuestion {
    raw_id: Option<Value>,
    turn: String,
    prompt: QuestionPrompt,
}
#[derive(Clone)]
struct PendingApproval {
    raw_id: Value,
    turn: String,
    approval: Approval,
    decisions: Vec<Value>,
}
#[derive(Clone, Default)]
pub struct RuntimeState {
    pub activity: Activity,
    pub error: Option<String>,
    failure_item_id: Option<String>,
    questions: Vec<PendingQuestion>,
    approval: Option<PendingApproval>,
    answered_async: Vec<String>,
    turn_revision: u64,
}
pub(crate) fn error_details(value: &Value) -> Option<String> {
    let message = value["message"].as_str()?.trim();
    if message.is_empty() {
        return None;
    }
    let code = value["codexErrorInfo"]
        .as_str()
        .or_else(|| value["codex_error_info"].as_str())
        .or_else(|| value["code"].as_str());
    let text = match code.filter(|code| !code.is_empty()) {
        Some(code) => format!("{code}: {message}"),
        None => message.to_owned(),
    };
    Some(text.chars().take(2048).collect())
}
impl RuntimeState {
    pub fn turn_revision(&self) -> u64 {
        self.turn_revision
    }
    pub fn failure_item_id(&self) -> Option<&str> {
        self.failure_item_id.as_deref()
    }
    pub fn restore_failed_turn(&mut self, revision: u64, turn: &Value) {
        if self.turn_revision == revision
            && self.phase() == Activity::Idle
            && turn["status"] == "failed"
        {
            self.failed(
                error_details(&turn["error"]).unwrap_or_else(|| "agent turn failed".into()),
            );
            self.failure_item_id = turn["id"].as_str().and_then(crate::turn_error_item_id);
        }
    }
    pub fn question(&self) -> Option<QuestionPrompt> {
        self.questions
            .iter()
            .find(|q| q.prompt.blocking)
            .or(self.questions.first())
            .map(|q| q.prompt.clone())
    }
    pub fn approval(&self) -> Option<Approval> {
        self.approval.as_ref().map(|a| a.approval.clone())
    }
    pub fn phase(&self) -> Activity {
        if self.questions.iter().any(|q| q.prompt.blocking) || self.approval.is_some() {
            Activity::Waiting
        } else {
            self.activity
        }
    }
    pub fn begin(&mut self) {
        self.turn_revision = self.turn_revision.wrapping_add(1);
        self.activity = Activity::Sending;
        self.error = None;
        self.failure_item_id = None;
    }
    pub fn accepted(&mut self) {
        if self.activity == Activity::Sending {
            self.activity = Activity::Thinking;
        }
    }
    pub fn failed(&mut self, details: String) {
        self.turn_revision = self.turn_revision.wrapping_add(1);
        self.activity = Activity::Failed;
        self.error = Some(details);
        self.failure_item_id = None;
    }
    pub fn disconnected(&mut self) {
        self.questions.clear();
        self.approval = None;
        self.failed("chat connection closed".into());
    }
    pub fn ingest(&mut self, value: &Value, thread: &str) {
        let Some(method) = value["method"].as_str() else {
            return;
        };
        let p = &value["params"];
        if method == "serverRequest/resolved" {
            if p.get("threadId").is_some() && p["threadId"] != thread {
                return;
            }
            self.questions
                .retain(|q| q.raw_id.as_ref() != Some(&p["requestId"]));
            if self
                .approval
                .as_ref()
                .is_some_and(|a| a.raw_id == p["requestId"])
            {
                self.approval = None;
            }
            return;
        }
        if p["threadId"] != thread {
            return;
        }
        if matches!(method, "item/started" | "item/completed")
            && let Some(pending) = crate::async_input::from_item(
                thread,
                p["turnId"].as_str().unwrap_or_default(),
                &p["item"],
            )
        {
            self.reconcile_async(&crate::async_input::History {
                pending: vec![pending],
                answered: vec![],
            });
            return;
        }
        match method {
            "item/tool/requestUserInput" if value.get("id").is_some() => {
                let Ok(questions) = serde_json::from_value::<Vec<Question>>(p["questions"].clone())
                else {
                    return;
                };
                if questions.is_empty()
                    || questions.len() > 12
                    || questions.iter().any(|q| q.id.is_empty())
                {
                    return;
                }
                let identity = json!({"thread":p["threadId"],"turn":p["turnId"],"item":p["itemId"],"questions":p["questions"]});
                let id = format!("question-{}", fingerprint(&identity.to_string()));
                let pending = PendingQuestion {
                    raw_id: Some(value["id"].clone()),
                    turn: p["turnId"].as_str().unwrap_or_default().into(),
                    prompt: QuestionPrompt {
                        id: id.clone(),
                        questions,
                        blocking: p["isBlocking"].as_bool().unwrap_or(true),
                    },
                };
                if let Some(previous) = self.questions.iter_mut().find(|q| q.prompt.id == id) {
                    *previous = pending;
                } else if self.questions.len() < 8 {
                    self.questions.push(pending);
                }
            }
            "item/commandExecution/requestApproval" | "item/fileChange/requestApproval"
                if value.get("id").is_some() =>
            {
                let offered = p["availableDecisions"].as_array();
                let decisions: Vec<_> = ["accept", "decline"]
                    .into_iter()
                    .filter(|d| offered.is_none_or(|a| a.contains(&json!(d))))
                    .map(|d| json!(d))
                    .collect();
                if decisions.is_empty() {
                    return;
                }
                let prompt = [
                    p["reason"].as_str(),
                    p["command"].as_str(),
                    p["cwd"].as_str(),
                    p["grantRoot"].as_str(),
                    p["toolName"].as_str(),
                ]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join("\n");
                // File-change requests lacking a concrete description stay in the terminal.
                if prompt.trim().is_empty() {
                    return;
                }
                self.approval = Some(PendingApproval {
                    raw_id: value["id"].clone(),
                    turn: p["turnId"].as_str().unwrap_or_default().into(),
                    approval: Approval {
                        id: format!("rpc-{}", fingerprint(&value.to_string())),
                        prompt,
                        explanation: p["reason"].as_str().map(str::to_owned),
                        command: p["command"].as_str().map(str::to_owned),
                        working_directory: p["cwd"].as_str().map(str::to_owned),
                        operation: p["toolName"]
                            .as_str()
                            .map(str::to_owned)
                            .or_else(|| p["command"].as_str().map(|_| "bash".into())),
                        details: p["toolInput"]
                            .as_object()
                            .into_iter()
                            .flatten()
                            .filter(|(key, _)| {
                                !matches!(key.as_str(), "command" | "cwd" | "justification")
                            })
                            .map(|(name, value)| crate::ApprovalDetail {
                                name: name.clone(),
                                value: value.as_str().map(str::to_owned).unwrap_or_else(|| {
                                    serde_json::to_string_pretty(value).unwrap_or_default()
                                }),
                            })
                            .collect(),
                        choices: decisions
                            .iter()
                            .map(|d| Choice {
                                label: if d == "accept" { "Yes" } else { "No" }.into(),
                                keys: vec![],
                            })
                            .collect(),
                    },
                    decisions,
                });
            }
            "turn/started" => {
                self.turn_revision = self.turn_revision.wrapping_add(1);
                self.activity = Activity::Thinking;
                self.error = None;
                self.failure_item_id = None;
            }
            "turn/completed" => {
                self.turn_revision = self.turn_revision.wrapping_add(1);
                let turn = p["turn"]["id"].as_str().unwrap_or_default();
                let terminal_failure =
                    p["turn"]["status"] == "failed" || p["turn"]["status"] == "interrupted";
                self.questions.retain(|q| {
                    q.raw_id.is_none()
                        || q.turn != turn
                        || (!q.prompt.blocking && !terminal_failure)
                });
                if self.approval.as_ref().is_some_and(|a| a.turn == turn) {
                    self.approval = None;
                }
                self.activity = if p["turn"]["status"] == "failed" {
                    Activity::Failed
                } else {
                    Activity::Idle
                };
                self.error = error_details(&p["turn"]["error"]);
                self.failure_item_id = if self.activity == Activity::Failed {
                    crate::turn_error_item_id(turn)
                } else {
                    None
                };
            }
            "item/started" => match p["item"]["type"].as_str() {
                Some("reasoning") => self.activity = Activity::Thinking,
                Some(
                    "commandExecution" | "fileChange" | "mcpToolCall" | "dynamicToolCall"
                    | "webSearch" | "imageView" | "imageGeneration",
                ) => self.activity = Activity::Tool,
                Some("agentMessage") => self.activity = Activity::Responding,
                _ => {}
            },
            "item/agentMessage/delta" => self.activity = Activity::Responding,
            "thread/status/changed" => {
                if p["status"]["type"] == "idle" || p["status"]["type"] == "notLoaded" {
                    if self.activity != Activity::Failed {
                        self.activity = Activity::Idle;
                    }
                } else if p["status"]["type"] == "active" && self.activity == Activity::Idle {
                    self.activity = Activity::Thinking;
                }
            }
            "error" if p["willRetry"] != true => {
                self.failed(
                    error_details(&p["error"]).unwrap_or_else(|| "agent turn failed".into()),
                );
                self.failure_item_id = p["turnId"].as_str().and_then(crate::turn_error_item_id);
            }
            _ if value.get("id").is_some() => self.activity = Activity::Waiting,
            _ => {}
        }
    }
    pub fn question_reply(&self, id: &str, answers: &[Answer]) -> Result<Value, Error> {
        let pending = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id)
            .ok_or(Error::Invalid("question expired"))?;
        let raw_id = pending
            .raw_id
            .as_ref()
            .ok_or(Error::Invalid("asynchronous question requires a follow-up"))?;
        let values = Self::answer_values(pending, answers)?;
        Ok(json!({"id":raw_id,"result":{"answers":values}}))
    }

    /// A new user message may leave a blocking form unanswered. This is the
    /// provider's empty response, never a made-up choice or an approval reply.
    pub fn unanswered_question_replies(&self) -> Vec<(String, Value)> {
        self.questions
            .iter()
            .filter(|q| q.prompt.blocking)
            .filter_map(|pending| {
                let raw_id = pending.raw_id.as_ref()?;
                Some((
                    pending.prompt.id.clone(),
                    json!({"id":raw_id,"result":{"answers":{}}}),
                ))
            })
            .collect()
    }

    pub fn async_reply(&self, id: &str, answers: &[Answer]) -> Result<Option<String>, Error> {
        let pending = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id)
            .ok_or(Error::Invalid("question expired"))?;
        if pending.raw_id.is_some() {
            return Ok(None);
        }
        let values = Self::answer_values(pending, answers)?;
        let replies: Vec<_> = pending
            .prompt
            .questions
            .iter()
            .map(|question| {
                json!({
                    "questionItemId":question.id, "question":question.question,
                    "answer":values[&question.id]["answers"][0],
                })
            })
            .collect();
        Ok(Some(format!(
            "<send_user_message_question_reply>\n{}\n</send_user_message_question_reply>",
            serde_json::to_string(&replies)?
        )))
    }

    pub fn reconcile_async(&mut self, history: &crate::async_input::History) {
        for id in &history.answered {
            if !self.answered_async.contains(id) {
                self.answered_async.push(id.clone());
            }
        }
        if self.answered_async.len() > 2048 {
            self.answered_async
                .drain(..self.answered_async.len() - 2048);
        }
        for q in self.questions.iter_mut().filter(|q| q.raw_id.is_none()) {
            q.prompt
                .questions
                .retain(|f| !self.answered_async.contains(&f.id));
        }
        self.questions.retain(|q| !q.prompt.questions.is_empty());
        for source in &history.pending {
            let mut prompt = source.prompt.clone();
            prompt
                .questions
                .retain(|f| !self.answered_async.contains(&f.id));
            if prompt.questions.is_empty() {
                continue;
            }
            let pending = PendingQuestion {
                raw_id: None,
                turn: source.turn.clone(),
                prompt,
            };
            if let Some(previous) = self
                .questions
                .iter_mut()
                .find(|q| q.prompt.id == pending.prompt.id)
            {
                *previous = pending;
            } else if self.questions.len() < 8 {
                self.questions.push(pending);
            }
        }
    }

    fn answer_values(
        pending: &PendingQuestion,
        answers: &[Answer],
    ) -> Result<serde_json::Map<String, Value>, Error> {
        if answers.len() != pending.prompt.questions.len() {
            return Err(Error::Invalid("answer every question"));
        }
        let mut values = serde_json::Map::new();
        for question in &pending.prompt.questions {
            let matching: Vec<_> = answers
                .iter()
                .filter(|a| a.question_id == question.id)
                .collect();
            if matching.len() != 1 {
                return Err(Error::Invalid("question answer mismatch"));
            }
            let answer = if question.is_secret {
                matching[0].value.as_str()
            } else {
                matching[0].value.trim()
            };
            if answer.is_empty() || answer.len() > 16384 {
                return Err(Error::Invalid("answer length"));
            }
            if !question.is_other
                && question.options.as_ref().is_some_and(|options| {
                    if options.is_empty() {
                        return false;
                    }
                    if question.is_multi_select {
                        let selected: Vec<_> = answer
                            .split('\n')
                            .map(str::trim)
                            .filter(|part| !part.is_empty())
                            .collect();
                        selected.is_empty()
                            || selected
                                .iter()
                                .any(|part| !options.iter().any(|o| o.label == *part))
                    } else {
                        !options.iter().any(|o| o.label == answer)
                    }
                })
            {
                return Err(Error::Invalid("answer must be an offered option"));
            }
            values.insert(question.id.clone(), json!({"answers":[answer]}));
        }
        Ok(values)
    }
    pub fn approval_reply(&self, id: &str, choice: u32) -> Result<Value, Error> {
        let pending = self
            .approval
            .as_ref()
            .filter(|a| a.approval.id == id)
            .ok_or(Error::Invalid("approval expired"))?;
        let decision = pending
            .decisions
            .get(choice as usize)
            .ok_or(Error::Invalid("approval choice"))?;
        Ok(json!({"id":pending.raw_id,"result":{"decision":decision}}))
    }
    pub fn answered(&mut self, id: &str) {
        if let Some(pending) = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id && q.raw_id.is_none())
        {
            for field in &pending.prompt.questions {
                if !self.answered_async.contains(&field.id) {
                    self.answered_async.push(field.id.clone());
                }
            }
        }
        self.questions.retain(|q| q.prompt.id != id);
        if self.approval.as_ref().is_some_and(|a| a.approval.id == id) {
            self.approval = None;
        }
        if !matches!(self.activity, Activity::Idle | Activity::Failed) {
            self.activity = Activity::Thinking;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn request() -> Value {
        json!({"id":7,"method":"item/tool/requestUserInput","params":{"threadId":"t","turnId":"turn","isBlocking":true,"questions":[{"id":"colour","header":"Colour","question":"Which colour?","isOther":true,"options":[{"label":"Blue","description":"Blue"},{"label":"Green","description":"Green"}]}]}})
    }
    #[test]
    fn continuing_without_answers_resolves_only_blocking_question_rpcs() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "t");
        let mut another = request();
        another["id"] = json!("another-request");
        another["params"]["itemId"] = json!("another-item");
        state.ingest(&another, "t");
        state.ingest(&json!({"id":9,"method":"item/commandExecution/requestApproval","params":{"threadId":"t","turnId":"turn","command":"owned-fixture"}}), "t");
        let replies = state.unanswered_question_replies();
        assert_eq!(replies.len(), 2);
        assert_eq!(replies[0].1, json!({"id":7,"result":{"answers":{}}}));
        assert_eq!(
            replies[1].1,
            json!({"id":"another-request","result":{"answers":{}}})
        );
        // Preparing a continuation cannot discard the form before transport succeeds.
        assert!(state.question().is_some());
        for (id, _) in replies {
            state.answered(&id);
        }
        assert!(state.question().is_none());
        assert!(state.approval().is_some());
        assert_eq!(state.phase(), Activity::Waiting);
        assert!(state.unanswered_question_replies().is_empty());
    }

    #[test]
    fn continuation_never_answers_nonblocking_expired_or_other_thread_questions() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "other-thread");
        assert!(state.unanswered_question_replies().is_empty());
        let mut nonblocking = request();
        nonblocking["params"]["isBlocking"] = json!(false);
        state.ingest(&nonblocking, "t");
        assert!(state.question().is_some());
        assert!(state.unanswered_question_replies().is_empty());
        state.ingest(
            &json!({"method":"serverRequest/resolved","params":{"threadId":"t","requestId":7}}),
            "t",
        );
        assert!(state.question().is_none());
        assert!(state.unanswered_question_replies().is_empty());
    }
    #[test]
    fn submitted_display_records_preserve_question_order_and_mask_secrets() {
        let prompt = QuestionPrompt {
            id: "p".into(),
            blocking: true,
            questions: vec![
                Question {
                    id: "a".into(),
                    header: "Short".into(),
                    question: "Full first question?".into(),
                    is_other: true,
                    is_secret: false,
                    is_multi_select: false,
                    options: None,
                },
                Question {
                    id: "b".into(),
                    header: "Secret".into(),
                    question: "Enter secret".into(),
                    is_other: true,
                    is_secret: true,
                    is_multi_select: false,
                    options: None,
                },
            ],
        };
        let records = prompt.reply_records(&[
            Answer {
                question_id: "b".into(),
                value: "sensitive".into(),
            },
            Answer {
                question_id: "a".into(),
                value: "  A long answer\nwith another line  ".into(),
            },
        ]);
        assert_eq!(records[0].question, "Full first question?");
        assert_eq!(records[0].answer, "A long answer\nwith another line");
        assert_eq!(records[1].answer, "••••");
    }
    #[test]
    fn unknown_server_requests_stop_the_processing_indicator_without_inventing_options() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        state.ingest(&json!({"id":99,"method":"mcpServer/elicitation/request","params":{"threadId":"t","message":"External interaction"}}),"t");
        assert_eq!(state.phase(), Activity::Waiting);
        assert!(state.question().is_none());
        assert!(state.approval().is_none());
    }
    #[test]
    fn model_questions_accept_choices_or_free_text_and_expire_on_resolution() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "t");
        let prompt = state.question().unwrap();
        assert_eq!(state.phase(), Activity::Waiting);
        let reply = state
            .question_reply(
                &prompt.id,
                &[Answer {
                    question_id: "colour".into(),
                    value: "Custom colour".into(),
                }],
            )
            .unwrap();
        assert_eq!(
            reply["result"]["answers"]["colour"]["answers"][0],
            "Custom colour"
        );
        assert_eq!(reply["id"], 7);
        state.ingest(
            &json!({"method":"serverRequest/resolved","params":{"requestId":7}}),
            "t",
        );
        assert!(state.question().is_none());
        assert!(
            state
                .question_reply(
                    &prompt.id,
                    &[Answer {
                        question_id: "colour".into(),
                        value: "Blue".into()
                    }]
                )
                .is_err()
        );
    }
    #[test]
    fn requests_and_answers_cannot_cross_threads_or_question_ids() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "other");
        assert!(state.question().is_none());
        state.ingest(&request(), "t");
        let id = state.question().unwrap().id;
        assert!(state.question_reply(&id, &[]).is_err());
        assert!(
            state
                .question_reply(
                    &id,
                    &[Answer {
                        question_id: "wrong".into(),
                        value: "Blue".into()
                    }]
                )
                .is_err()
        );
    }
    #[test]
    fn thinking_stops_on_completion_failure_and_waiting() {
        let mut state = RuntimeState::default();
        state.begin();
        assert_eq!(state.phase(), Activity::Sending);
        state.accepted();
        assert_eq!(state.phase(), Activity::Thinking);
        state.ingest(&request(), "t");
        assert_eq!(state.phase(), Activity::Waiting);
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn","status":"completed"}}}),"t");
        assert_eq!(state.phase(), Activity::Idle);
        assert!(state.question().is_none());
        state.failed("offline".into());
        assert_eq!(state.phase(), Activity::Failed);
    }
    #[test]
    fn restricted_approval_never_exposes_an_unoffered_accept() {
        let mut state = RuntimeState::default();
        state.ingest(&json!({"id":8,"method":"item/commandExecution/requestApproval","params":{"threadId":"t","turnId":"turn","command":"python3 task.py","availableDecisions":["decline","cancel"]}}),"t");
        let approval = state.approval().unwrap();
        assert_eq!(approval.choices.len(), 1);
        assert_eq!(approval.choices[0].label, "No");
        assert_eq!(
            state.approval_reply(&approval.id, 0).unwrap()["result"]["decision"],
            "decline"
        );
    }

    #[test]
    fn replayed_question_keeps_its_form_identity_and_nonblocking_questions_remain_answerable() {
        let mut value = request();
        value["params"]["isBlocking"] = json!(false);
        let mut state = RuntimeState::default();
        state.ingest(&value, "t");
        let id = state.question().unwrap().id;
        value["id"] = json!(99);
        state.ingest(&value, "t");
        assert_eq!(state.question().unwrap().id, id);
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn","status":"completed"}}}),"t");
        assert_eq!(state.phase(), Activity::Idle);
        let reply = state
            .question_reply(
                &id,
                &[Answer {
                    question_id: "colour".into(),
                    value: "Blue".into(),
                }],
            )
            .unwrap();
        assert_eq!(reply["id"], 99);
    }

    #[test]
    fn terminal_model_error_remains_visible_until_the_next_turn() {
        let mut state = RuntimeState::default();
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"failed","status":"failed","error":{"message":"Selected model is at capacity. Please try a different model.","codexErrorInfo":"serverOverloaded"}}}}), "t");
        state.ingest(&json!({"method":"thread/status/changed","params":{"threadId":"t","status":{"type":"idle"}}}), "t");
        assert_eq!(state.phase(), Activity::Failed);
        assert!(state.error.as_ref().unwrap().contains("serverOverloaded"));
        assert!(state.error.as_ref().unwrap().contains("at capacity"));
        let history = crate::parse_history("codex", br#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"failed","error":{"message":"Selected model is at capacity. Please try a different model.","codex_error_info":"server_overloaded"}}}"#);
        assert_eq!(state.failure_item_id(), Some(history[0].id.as_str()));
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"next"}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Thinking);
        assert!(state.error.is_none());
        assert!(state.failure_item_id().is_none());
    }

    #[test]
    fn reconnect_restores_the_last_terminal_failure() {
        let mut state = RuntimeState::default();
        let revision = state.turn_revision();
        state.restore_failed_turn(revision, &json!({"id":"saved","status":"failed","error":{"message":"provider unavailable","codexErrorInfo":"serverOverloaded"}}));
        assert_eq!(state.phase(), Activity::Failed);
        assert_eq!(state.failure_item_id(), Some("turn-error-saved"));
        assert_eq!(
            state.error.as_deref(),
            Some("serverOverloaded: provider unavailable")
        );
    }

    #[test]
    fn late_failure_lookup_cannot_replace_a_new_turn() {
        let mut state = RuntimeState::default();
        let revision = state.turn_revision();
        state.begin();
        state.accepted();
        state.restore_failed_turn(
            revision,
            &json!({"status":"failed","error":{"message":"old failure"}}),
        );
        assert_eq!(state.phase(), Activity::Thinking);
        assert!(state.error.is_none());
    }
}
