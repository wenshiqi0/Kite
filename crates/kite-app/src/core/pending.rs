//! Reconcile optimistic rows and provider echoes at the serialized publication boundary.
use super::*;

fn inherit_skill_labels(current: &mut ItemRef, previous: &Item) {
    if !previous.skill_labels.is_empty() && current.skill_labels != previous.skill_labels {
        Arc::make_mut(current).inherit_skill_labels(previous);
    }
}

impl LiveSession {
    /// Called under the publication lock: the conversation cannot change between
    /// the echo check and adding an optimistic row. All producers use the same path.
    pub(super) fn stage_pending(&mut self, mut pending: PendingItem) {
        if self.pending.iter().any(|p| p.item.id == pending.item.id) {
            return;
        }
        if self.pending.len() >= 32 {
            let index = self
                .pending
                .iter()
                .position(|p| p.receipt.is_some())
                .unwrap_or(0);
            self.pending.remove(index);
        }
        // A live form can be answered before its tool call arrives on disk.
        pending.previous.extend(
            pending
                .item
                .question_replies()
                .filter_map(|reply| kite_agent::async_input::question_key(&reply.id))
                .map(|(call, _)| call),
        );
        self.pending.push(pending);
        self.publish_conversation(self.base_conversation.as_ref().clone(), true);
    }

    pub(super) fn apply_streamed(&mut self, next: Vec<kite_agent::interaction::StreamedMessage>) {
        if self.streamed == next {
            return;
        }
        if next.is_empty() {
            self.streamed_through = None;
        }
        self.streamed = next;
        self.rebuild_conversation(self.available);
    }

    /// Keep a bounded acknowledgement receipt so an already prepared history
    /// page cannot resurrect a local row or briefly erase its canonical echo.
    pub(super) fn publish_conversation(&mut self, mut proposed: Vec<ItemRef>, available: bool) {
        // A full backfill can replace cached rows after the pending receipts
        // have expired. Keep picker labels only on the same unchanged prompt.
        let labeled: std::collections::HashMap<_, _> = self
            .base_conversation
            .iter()
            .filter(|m| !m.skill_labels.is_empty())
            .map(|m| (m.id.as_str(), m))
            .collect();
        proposed.retain_mut(|m| {
            if m.id.starts_with("local-") {
                return false;
            }
            if m.role == Role::User
                && let Some(old) = labeled.get(m.id.as_str())
                && old.blocks == m.blocks
            {
                inherit_skill_labels(m, old);
            }
            true
        });
        if !self.pending.is_empty() {
            let mut acknowledged: BTreeSet<_> = self
                .pending
                .iter()
                .filter_map(|p| p.receipt.as_ref().map(|m| m.id.clone()))
                .collect();
            for index in 0..self.pending.len() {
                let (earlier, remaining) = self.pending.split_at_mut(index);
                let p = &mut remaining[0];
                if let Some(receipt) = &p.receipt {
                    if let Some(current) = proposed.iter_mut().find(|m| m.id == receipt.id) {
                        inherit_skill_labels(current, receipt);
                        p.receipt = Some(current.clone());
                    }
                } else {
                    // Replace the local predecessor with its canonical ID while
                    // both are known. It stays excluded even after the bounded
                    // receipt cache evicts that send.
                    for previous in earlier {
                        if let Some(echo) = &previous.receipt
                            && p.previous.remove(&previous.item.id)
                        {
                            p.previous.insert(echo.id.clone());
                        }
                    }
                    let Some(echo) = proposed.iter_mut().find(|m| {
                        m.role == Role::User
                            && !p.previous.contains(&m.id)
                            && !acknowledged.contains(&m.id)
                            && m.same_content(&p.item)
                    }) else {
                        continue;
                    };
                    acknowledged.insert(echo.id.clone());
                    inherit_skill_labels(echo, &p.item);
                    p.receipt = Some(echo.clone());
                }
                p.previous
                    .retain(|id| self.streamed.iter().any(|s| s.id == *id));
            }
        }
        kite_agent::resolve_skill_labels(&mut proposed, Arc::make_mut);
        self.base_conversation = Arc::new(proposed);
        self.rebuild_conversation(available);
    }

    pub(super) fn rebuild_conversation(&mut self, available: bool) {
        let mut messages = self.base_conversation.as_ref().clone();
        if self.pending.is_empty() && self.streamed.is_empty() {
            self.commit_conversation(messages, available, false);
            return;
        }
        let can_append_stream = available || !messages.is_empty() || !self.pending.is_empty();
        let mut max_persisted_turn: Option<u64> = None;
        // RuntimeState delivers public messages in source order. Only a suffix
        // after the last confirmed ID can extend the transcript. Older rows
        // outside the latest window must be restored by ordered backfill.
        let mut confirmed = 0;
        for (index, s) in self.streamed.iter().enumerate() {
            if self.streamed_through.as_ref() == Some(&s.id) {
                confirmed = index + 1;
            }
            if let Some(existing) = messages.iter_mut().rev().find(|m| m.id == s.id) {
                confirmed = index + 1;
                max_persisted_turn =
                    Some(max_persisted_turn.map_or(s.turn, |turn| turn.max(s.turn)));
                if existing.role == Role::Assistant
                    && existing.intermediate == s.intermediate
                    && let [Block::Text(old)] = existing.blocks.as_slice()
                    && s.text.len() > old.len()
                    && s.text.starts_with(old.as_str())
                {
                    let mut updated = existing.as_ref().clone();
                    updated.blocks = vec![Block::Text(s.text.clone())];
                    *existing = Arc::new(updated);
                }
            }
        }
        let last = self.streamed[..confirmed].last().map(|s| &s.id);
        if self.streamed_through.as_ref() != last {
            self.streamed_through = last.cloned();
        }
        let unpersisted_streamed = if can_append_stream {
            &self.streamed[confirmed..]
        } else {
            &[]
        };
        let superseded: std::collections::HashSet<&str> =
            if self.pending.is_empty() || unpersisted_streamed.is_empty() {
                std::collections::HashSet::new()
            } else {
                self.pending
                    .iter()
                    .filter(|p| {
                        !p.previous.is_empty()
                            && p.receipt
                                .as_ref()
                                .is_some_and(|r| messages.iter().rev().any(|m| m.id == r.id))
                    })
                    .flat_map(|p| p.previous.iter().map(String::as_str))
                    .collect()
            };
        let persisted = messages.len();
        for s in unpersisted_streamed {
            if max_persisted_turn.is_some_and(|turn| s.turn < turn) {
                continue;
            }
            if !s.active && superseded.contains(s.id.as_str()) {
                continue;
            }
            let mut item = Item::new(
                s.id.clone(),
                Role::Assistant,
                composer::envelope::decode(&s.text),
            );
            item.intermediate = s.intermediate;
            if !item.blocks.is_empty() {
                messages.push(Arc::new(item));
            }
        }
        if self.pending.is_empty() {
            self.commit_conversation(messages, available, false);
            return;
        }
        // A later row can move from the live stream to disk before the
        // user's echo arrives. Resolve send-time predecessors in both parts
        // of the conversation, keeping consecutive local sends in order.
        let positions: std::collections::HashMap<_, _> = messages
            .iter()
            .enumerate()
            .map(|(index, m)| (m.id.as_str(), index))
            .collect();
        let mut insertions: Vec<(usize, ItemRef)> = Vec::new();
        let mut after = 0;
        for p in &self.pending {
            let row = p.receipt.as_deref().unwrap_or(&p.item);
            if let Some(&index) = positions.get(row.id.as_str()) {
                // A later send can be the first one echoed in this window.
                for (slot, _) in insertions.iter_mut().rev() {
                    if *slot <= index {
                        break;
                    }
                    *slot = index;
                }
                after = index + 1;
                continue;
            }
            // Keep the consumed identity reserved, including across a reset.
            // Only unpaged reads need the stale-read receipt as a display row.
            if p.receipt.is_some() && self.transcript.windowed() {
                continue;
            }
            let mut slot = persisted;
            if p.receipt.is_none()
                && let Some(index) = messages.iter().rposition(|m| p.previous.contains(&m.id))
            {
                slot = index + 1;
                // Ordinary prompts can follow an in-flight tool group. A
                // question already has its own specific call as an anchor.
                if row.question_replies().next().is_none() {
                    while slot < persisted && messages[slot].role == Role::Tool {
                        slot += 1;
                    }
                }
            } else if p.receipt.is_none()
                && let Some(old) = self.conversation.iter().rposition(|m| m.id == row.id)
            {
                // A reset may drop every send-time predecessor while keeping
                // newer progress. Preserve the first surviving successor.
                if let Some(&next) = self.conversation[old + 1..]
                    .iter()
                    .find_map(|m| positions.get(m.id.as_str()))
                {
                    slot = slot.min(next);
                }
            }
            after = after.max(slot);
            insertions.push((
                after,
                p.receipt
                    .clone()
                    .unwrap_or_else(|| Arc::new(p.item.clone())),
            ));
        }
        for (index, row) in insertions.into_iter().rev() {
            messages.insert(index, row);
        }
        self.commit_conversation(messages, available || !self.pending.is_empty(), true);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Secrets;
    impl SecretStorage for Secrets {
        fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(None)
        }
        fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
            Ok(())
        }
    }
    #[derive(Default)]
    struct Recording(Mutex<Vec<Vec<String>>>);
    impl Observer for Recording {
        fn changed(&self, s: Snapshot) {
            lock(&self.0).push(s.conversation.iter().map(|m| m.id.clone()).collect());
        }
    }
    fn key() -> ConversationKey {
        ConversationKey::new("host", "terminal")
    }
    fn core() -> (Arc<AppCore>, Arc<Recording>) {
        let observer = Arc::new(Recording::default());
        let core = AppCore::new(Arc::new(Secrets), observer.clone());
        core.select(Some(key()), |s| {
            s.selected_host = Some("host".into());
            s.agents = vec![serde_json::from_value(serde_json::json!({
                "terminal_id":"terminal","agent_status":"working","workspace_id":"workspace","tab_id":"tab","pane_id":"hc:t1","revision":1
            })).unwrap()];
        });
        (core, observer)
    }
    fn row(id: &str) -> ItemRef {
        Arc::new(Item::new(
            id.into(),
            Role::User,
            vec![Block::Text("owned repeated prompt".into())],
        ))
    }
    fn stage(core: &AppCore, id: &str, previous: &[&str]) {
        core.update_live(&key(), |live| {
            live.stage_pending(PendingItem {
                item: row(id).as_ref().clone(),
                previous: previous.iter().map(|id| (*id).into()).collect(),
                receipt: None,
            });
        });
    }
    fn publish(core: &AppCore, rows: Vec<ItemRef>) {
        let selected = core.selected().unwrap();
        core.update_live(&selected, |live| live.publish_conversation(rows, true));
    }
    fn ids(core: &AppCore) -> Vec<String> {
        core.snapshot()
            .conversation
            .iter()
            .map(|m| m.id.clone())
            .collect()
    }
    #[test]
    fn prompt_transport_is_locked_until_launch_and_chat_setup_complete() {
        let (core, _) = core();
        let mut snapshot = core.snapshot();
        let mut agent = snapshot.agents[0].clone();
        agent.agent = Some("codex".into());
        agent.launch_pending = true;
        snapshot.composer.ready = true;
        assert!(require_prompt_ready(&snapshot, &agent).is_err());
        agent.launch_pending = false;
        snapshot.composer.ready = false;
        assert!(require_prompt_ready(&snapshot, &agent).is_err());
        snapshot.composer.ready = true;
        assert!(require_prompt_ready(&snapshot, &agent).is_ok());
    }
    #[test]
    fn echo_before_send_callback_never_publishes_a_second_bubble() {
        let (core, observed) = core();
        publish(&core, vec![row("server")]);
        stage(&core, "local-prompt", &[]);
        assert_eq!(ids(&core), ["server"]);
        assert!(lock(&observed.0).iter().all(|rows| rows.len() <= 1));
    }

    #[test]
    fn a_provider_echo_keeps_the_picker_label_across_publications() {
        let (core, _) = core();
        let skills = [composer::skills::Skill {
            name: "report".into(),
            display_name: Some("项目进展报告".into()),
            description: String::new(),
            short_description: None,
            path: "/skills/report/SKILL.md".into(),
        }];
        let blocks = composer::prompt_blocks("检查测试。", &[], &skills);
        let echo = Arc::new(Item::new("provider".into(), Role::User, blocks.clone()));
        publish(&core, vec![echo.clone()]);
        core.update_live(&key(), |live| {
            live.stage_pending(PendingItem {
                item: Item::new("local-picker".into(), Role::User, blocks)
                    .with_selected_skills(&skills),
                previous: BTreeSet::new(),
                receipt: None,
            });
        });
        publish(&core, vec![echo]);
        let snapshot = core.snapshot();
        assert_eq!(ids(&core), ["provider"]);
        let item = &snapshot.conversation[0];
        assert_eq!(item.text(), "$report\n\n检查测试。");
        assert_eq!(
            item.presentation().blocks,
            [
                Block::SkillSelection {
                    names: vec!["项目进展报告".into()]
                },
                Block::Text("检查测试。".into()),
            ]
        );
    }
    #[test]
    fn a_full_history_refresh_retains_cached_picker_labels_without_a_pending_receipt() {
        let (core, _) = core();
        let skills = [composer::skills::Skill {
            name: "swarm".into(),
            display_name: Some("Swarm".into()),
            description: String::new(),
            short_description: None,
            path: "/swarm".into(),
        }];
        let raw = Item::new(
            "turn:user".into(),
            Role::User,
            composer::prompt_blocks("检查耗时。", &[], &skills),
        );
        publish(
            &core,
            vec![Arc::new(raw.clone().with_selected_skills(&skills))],
        );
        let mut repeated = raw.clone();
        repeated.id = "typed".into();
        publish(&core, vec![Arc::new(raw.clone()), Arc::new(repeated)]);
        let snapshot = core.snapshot();
        assert_eq!(
            snapshot.conversation[0].presentation().blocks,
            [
                Block::SkillSelection {
                    names: vec!["Swarm".into()]
                },
                Block::Text("检查耗时。".into()),
            ]
        );
        assert_eq!(snapshot.conversation[1].presentation().text(), raw.text());
        let mut edited = raw;
        edited.blocks = vec![Block::Text("$swarm\n\n别的内容".into())];
        publish(&core, vec![Arc::new(edited)]);
        assert!(core.snapshot().conversation[0].skill_labels.is_empty());
    }
    #[test]
    fn local_first_is_replaced_once_and_a_prepared_page_cannot_resurrect_it() {
        let (core, observed) = core();
        stage(&core, "local-prompt", &[]);
        let prepared_page = core.snapshot().conversation.as_ref().clone();
        let before = core.snapshot().conversation_revision;
        publish(&core, vec![row("server")]);
        let acknowledged_revision = core.snapshot().conversation_revision;
        let delta = core.conversation_since("host/terminal", before);
        assert_eq!(delta.edits.len(), 1);
        assert_eq!(delta.edits[0].remove, 1);
        assert_eq!(delta.edits[0].items[0].id, "server");
        publish(&core, prepared_page);
        assert_eq!(ids(&core), ["server"]);
        assert_eq!(core.snapshot().conversation_revision, acknowledged_revision);
        assert!(lock(&observed.0).iter().skip(1).all(|rows| rows.len() == 1));
    }
    #[test]
    fn two_deliberate_identical_sends_each_keep_their_own_echo() {
        let (core, _) = core();
        publish(&core, vec![row("old")]);
        stage(&core, "local-first", &["old"]);
        stage(&core, "local-second", &["old", "local-first"]);
        publish(&core, vec![row("old"), row("echo-first")]);
        assert_eq!(ids(&core), ["old", "echo-first", "local-second"]);
        publish(
            &core,
            vec![row("old"), row("echo-first"), row("echo-second")],
        );
        assert_eq!(ids(&core), ["old", "echo-first", "echo-second"]);
    }
    #[test]
    fn expiring_a_receipt_does_not_let_a_later_send_reuse_it() {
        let (core, _) = core();
        stage(&core, "local-first", &[]);
        stage(&core, "local-second", &["local-first"]);
        publish(&core, vec![row("echo-first")]);
        for i in 0..31 {
            stage(&core, &format!("local-extra-{i}"), &["echo-first"]);
        }
        assert_eq!(core.read_live(&key(), |live| live.pending.len()), Some(32));
        assert_eq!(ids(&core)[..2], ["echo-first", "local-second"]);
        publish(&core, vec![row("echo-first"), row("echo-second")]);
        assert_eq!(ids(&core)[..2], ["echo-first", "echo-second"]);
        assert_eq!(ids(&core).len(), 33);
    }

    #[test]
    fn a_later_echo_bounds_a_missing_local_send_when_the_predecessor_is_out_of_view() {
        let (core, _) = core();
        publish(&core, vec![row("old")]);
        stage(&core, "local-first", &["old"]);
        let mut later = row("echo-second").as_ref().clone();
        later.blocks = vec![Block::Text("Check other models".into())];
        let mut local = later.clone();
        local.id = "local-second".into();
        core.update_live(&key(), |live| {
            live.stage_pending(PendingItem {
                item: local,
                previous: live.conversation.iter().map(|m| m.id.clone()).collect(),
                receipt: None,
            });
        });
        publish(&core, vec![Arc::new(later)]);
        assert_eq!(ids(&core), ["local-first", "echo-second"]);
    }

    #[test]
    fn another_host_or_assistant_text_cannot_acknowledge_the_prompt() {
        let (core, _) = core();
        stage(&core, "local-prompt", &[]);
        core.select(
            Some(ConversationKey::new("another-host", "terminal")),
            |s| {
                s.selected_host = Some("another-host".into());
            },
        );
        publish(&core, vec![row("other-host-echo")]);
        assert_eq!(ids(&core), ["other-host-echo"]);
        core.select(Some(key()), |s| s.selected_host = Some("host".into()));
        let mut assistant = row("assistant").as_ref().clone();
        assistant.role = Role::Assistant;
        publish(&core, vec![Arc::new(assistant)]);
        assert_eq!(ids(&core), ["assistant", "local-prompt"]);
        assert_eq!(
            core.read_live(&key(), |live| live.pending[0].receipt.is_none()),
            Some(true)
        );
    }
    #[test]
    fn simultaneous_echo_and_send_callbacks_publish_only_one_row() {
        for _ in 0..100 {
            let (core, observed) = core();
            let barrier = std::sync::Barrier::new(2);
            std::thread::scope(|scope| {
                scope.spawn(|| {
                    barrier.wait();
                    stage(&core, "local-prompt", &[]);
                });
                scope.spawn(|| {
                    barrier.wait();
                    publish(&core, vec![row("server")]);
                });
            });
            assert_eq!(ids(&core), ["server"]);
            assert!(lock(&observed.0).iter().all(|rows| rows.len() <= 1));
        }
    }
    #[test]
    fn acknowledged_question_answers_retain_their_paired_metadata() {
        let (core, _) = core();
        let mut answer = row("local-answer").as_ref().clone();
        answer.blocks = vec![Block::QuestionReply(kite_agent::QuestionReply {
            id: "q".into(),
            question: "Which choice?".into(),
            answer: "First".into(),
        })];
        core.update_live(&key(), |live| {
            live.stage_pending(PendingItem {
                item: answer.clone(),
                previous: BTreeSet::new(),
                receipt: None,
            })
        });
        let mut echo = answer.clone();
        echo.id = "answer-echo".into();
        publish(&core, vec![Arc::new(echo)]);
        publish(&core, vec![Arc::new(answer)]);
        let snapshot = core.snapshot();
        assert_eq!(snapshot.conversation.len(), 1);
        assert_eq!(snapshot.conversation[0].id, "answer-echo");
        assert_eq!(
            snapshot.conversation[0]
                .question_replies()
                .next()
                .unwrap()
                .answer,
            "First"
        );
    }
    #[test]
    fn streamed_assistant_messages_keep_causal_order_and_merge_with_persisted_history() {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        stage(&core, "local-prompt", &[]);
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "msg-commentary".into(),
                text: "Checking desktop settings.".into(),
                intermediate: true,
                turn: 1,
                active: true,
            }]);
        });
        assert_eq!(ids(&core), ["local-prompt", "msg-commentary"]);
        assert!(core.read_live(&key(), |live| live.base_conversation.is_empty()) == Some(true));

        stage(&core, "local-followup", &["local-prompt", "msg-commentary"]);
        assert_eq!(
            ids(&core),
            ["local-prompt", "msg-commentary", "local-followup"]
        );

        let mut persisted_commentary = Item::new(
            "msg-commentary".into(),
            Role::Assistant,
            vec![Block::Text("Checking desktop settings.".into())],
        );
        persisted_commentary.intermediate = true;
        let persisted_tool = Item::new(
            "call-1".into(),
            Role::Tool,
            vec![Block::Tool(kite_agent::Tool {
                name: "exec".into(),
                arguments: "{}".into(),
                output: "ok".into(),
                complete: true,
                failed: false,
                computer: false,
                ..Default::default()
            })],
        );
        let persisted_final = Item::new(
            "msg-final".into(),
            Role::Assistant,
            vec![Block::Text("X11 is already configured.".into())],
        );
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "msg-commentary".into(),
                    text: "Checking desktop settings.".into(),
                    intermediate: true,
                    turn: 1,
                    active: false,
                },
                StreamedMessage {
                    id: "msg-final".into(),
                    text: "X11 is already configured.".into(),
                    intermediate: false,
                    turn: 1,
                    active: true,
                },
            ]);
        });
        // Follow-up was sent after msg-commentary and before msg-final.
        assert_eq!(
            ids(&core),
            [
                "local-prompt",
                "msg-commentary",
                "local-followup",
                "msg-final",
            ]
        );

        // Once disk delivers commentary + tool while final is still streaming, tool stays ordered.
        publish(
            &core,
            vec![
                row("user-1"),
                Arc::new(persisted_commentary.clone()),
                Arc::new(persisted_tool.clone()),
            ],
        );
        assert_eq!(
            ids(&core),
            [
                "user-1",
                "msg-commentary",
                "call-1",
                "local-followup",
                "msg-final",
            ]
        );

        // Writing msg-final to disk must not move the earlier follow-up past it.
        publish(
            &core,
            vec![
                row("user-1"),
                Arc::new(persisted_commentary),
                Arc::new(persisted_tool),
                Arc::new(persisted_final),
            ],
        );
        assert_eq!(
            ids(&core),
            [
                "user-1",
                "msg-commentary",
                "call-1",
                "local-followup",
                "msg-final",
            ]
        );
    }

    #[test]
    fn duplicate_sends_and_handoff_preserve_causal_order_and_zero_flicker() {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        publish(&core, vec![row("old")]);
        stage(&core, "local-1", &["old"]);
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-1".into(),
                text: "First reply".into(),
                intermediate: false,
                turn: 1,
                active: false,
            }]);
        });
        stage(&core, "local-2", &["old", "local-1", "m-1"]);
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "m-1".into(),
                    text: "First reply".into(),
                    intermediate: false,
                    turn: 1,
                    active: false,
                },
                StreamedMessage {
                    id: "m-2".into(),
                    text: "Second reply".into(),
                    intermediate: false,
                    turn: 2,
                    active: true,
                },
            ]);
        });
        assert_eq!(ids(&core), ["old", "local-1", "m-1", "local-2", "m-2"]);

        let m1 = Arc::new(Item::new(
            "m-1".into(),
            Role::Assistant,
            vec![Block::Text("First reply".into())],
        ));
        let m2 = Arc::new(Item::new(
            "m-2".into(),
            Role::Assistant,
            vec![Block::Text("Second reply".into())],
        ));
        publish(&core, vec![row("old"), row("echo-1"), m1.clone()]);
        assert_eq!(ids(&core), ["old", "echo-1", "m-1", "local-2", "m-2"]);

        // Once m-2 matches persisted history with identical text and echo-2 lands,
        // the subsequent redundant handoff produces zero revision churn.
        publish(
            &core,
            vec![
                row("old"),
                row("echo-1"),
                m1.clone(),
                row("echo-2"),
                m2.clone(),
            ],
        );
        assert_eq!(ids(&core), ["old", "echo-1", "m-1", "echo-2", "m-2"]);
        let rev = core.snapshot().conversation_revision;
        core.update_live(&key(), |live| live.apply_streamed(vec![]));
        assert_eq!(core.snapshot().conversation_revision, rev);
    }

    #[test]
    fn capped_stream_and_unpersisted_aborted_turn_merge_without_teleporting() {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        publish(&core, vec![row("u-1")]);
        // Checkpoint prefix on disk is upgraded in place by longer live stream.
        let checkpoint = Arc::new(Item::new(
            "m-long".into(),
            Role::Assistant,
            vec![Block::Text("prefix ".into())],
        ));
        publish(&core, vec![row("u-1"), checkpoint]);
        let before = core.snapshot().conversation_revision;
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-long".into(),
                text: "prefix and live tail".into(),
                intermediate: false,
                turn: 1,
                active: true,
            }]);
        });
        assert_eq!(
            core.snapshot().conversation[1].text(),
            "prefix and live tail"
        );
        let delta = core.conversation_since("host/terminal", before);
        assert_eq!(delta.edits.len(), 1);
        assert_eq!(delta.edits[0].at, 1);
        assert_eq!(delta.edits[0].remove, 1);

        // Full persisted body (longer than a capped stream) wins seamlessly.
        let full = Arc::new(Item::new(
            "m-long".into(),
            Role::Assistant,
            vec![Block::Text("prefix and live tail plus full ending".into())],
        ));
        publish(&core, vec![row("u-1"), full]);
        assert_eq!(
            core.snapshot().conversation[1].text(),
            "prefix and live tail plus full ending"
        );

        // An inactive unpersisted message from an earlier turn must never teleport after Turn 2.
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-aborted".into(),
                text: "cancelled partial".into(),
                intermediate: false,
                turn: 1,
                active: false,
            }]);
        });
        stage(&core, "local-u2", &["u-1", "m-long", "m-aborted"]);
        publish(
            &core,
            vec![
                row("u-1"),
                Arc::new(Item::new(
                    "m-long".into(),
                    Role::Assistant,
                    vec![Block::Text("prefix and live tail plus full ending".into())],
                )),
                row("u-2"),
            ],
        );
        assert_eq!(ids(&core), ["u-1", "m-long", "u-2"]);
        // Also verify turn-level guard when Turn 2's assistant reply is already persisted.
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "m-old-unpersisted".into(),
                    text: "old".into(),
                    intermediate: false,
                    turn: 1,
                    active: false,
                },
                StreamedMessage {
                    id: "m-turn2".into(),
                    text: "turn 2 reply".into(),
                    intermediate: false,
                    turn: 2,
                    active: false,
                },
            ]);
        });
        publish(
            &core,
            vec![
                row("u-1"),
                row("u-2"),
                Arc::new(Item::new(
                    "m-turn2".into(),
                    Role::Assistant,
                    vec![Block::Text("turn 2 reply".into())],
                )),
            ],
        );
        assert_eq!(ids(&core), ["u-1", "u-2", "m-turn2"]);
    }
}
