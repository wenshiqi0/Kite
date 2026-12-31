//! Reconcile optimistic rows and provider echoes at the serialized publication boundary.
use super::*;

fn inherit_skill_labels(current: &mut ItemRef, previous: &Item) {
    if !previous.skill_labels.is_empty() && current.skill_labels != previous.skill_labels {
        Arc::make_mut(current).inherit_skill_labels(previous);
    }
}

/// Upgrade a persisted checkpoint in place with live streamed text, preserving any
/// projected media/attachment blocks (B-C6). Uses the single authoritative
/// `persisted_dominates_live` rule on `(stream_final, stream_revision)` (B-5/B-8).
fn upgrade_live_checkpoint(existing: &mut ItemRef, s: &kite_agent::interaction::StreamedMessage) {
    if existing.role != Role::Assistant || existing.intermediate != s.intermediate {
        return;
    }
    if let [Block::Text(old)] = existing.blocks.as_slice() {
        if kite_agent::interaction::persisted_dominates_live(existing, s) {
            return;
        }
        if s.text != *old {
            let mut updated = existing.as_ref().clone();
            updated.blocks = vec![Block::Text(s.text.clone())];
            *existing = Arc::new(updated);
        }
        return;
    }
    let versioned = existing.stream_revision.is_some()
        || s.stream_revision.is_some()
        || existing.stream_final.is_some();
    if versioned {
        if kite_agent::interaction::persisted_dominates_live(existing, s) {
            return;
        }
        let mut updated = existing.as_ref().clone();
        // Exact SHA-256 verified raw checkpoint boundary (zero `rfind`/`strip_prefix` guessing, B-8).
        if let (Some(raw_bytes), Some(raw_sha256)) = (
            existing.stream_raw_bytes,
            existing.stream_raw_sha256.as_deref(),
        ) && raw_bytes <= s.text.len()
            && s.text.is_char_boundary(raw_bytes)
            && kite_agent::fingerprint(&s.text[..raw_bytes]) == raw_sha256
        {
            let tail = &s.text[raw_bytes..];
            if !tail.is_empty() {
                if let Some(Block::Text(last)) = updated.blocks.last_mut() {
                    last.push_str(tail);
                } else {
                    updated.blocks.push(Block::Text(tail.to_owned()));
                }
                *existing = Arc::new(updated);
            }
            return;
        }
        // Prefix rewritten, shortened, or raw boundary unavailable: show the newer live text
        // cleanly instead of guessing boundaries or dropping bytes (B-8).
        updated.blocks = vec![Block::Text(s.text.clone())];
        *existing = Arc::new(updated);
        return;
    }
    if !s.active {
        return;
    }
    let existing_text = existing.text();
    if s.text.len() <= existing_text.len() {
        return;
    }
    let mut updated = existing.as_ref().clone();
    if !existing_text.is_empty()
        && let Some(delta) = s.text.strip_prefix(existing_text.as_str())
    {
        if !delta.is_empty() {
            if let Some(Block::Text(last)) = updated.blocks.last_mut() {
                last.push_str(delta);
            } else {
                updated.blocks.push(Block::Text(delta.to_owned()));
            }
            *existing = Arc::new(updated);
        }
        return;
    }
    // Projected media links may have replaced an inline markdown token inside `existing`.
    // Anchor on the trailing text block when it appears as a non-empty prefix of the live tail.
    if let Some(Block::Text(last_text)) = updated.blocks.last_mut()
        && !last_text.is_empty()
        && let Some(pos) = s.text.rfind(last_text.as_str())
    {
        let end = pos + last_text.len();
        if end < s.text.len() {
            last_text.push_str(&s.text[end..]);
            *existing = Arc::new(updated);
        }
    } else if updated
        .blocks
        .iter()
        .any(|b| matches!(b, Block::Attachment(_)))
    {
        let mut decoded = composer::envelope::decode(&s.text);
        let attachments: Vec<Block> = updated
            .blocks
            .iter()
            .filter(|b| matches!(b, Block::Attachment(_)))
            .cloned()
            .collect();
        for att in attachments {
            if !decoded.contains(&att) {
                decoded.push(att);
            }
        }
        if !decoded.is_empty() && decoded != updated.blocks {
            updated.blocks = decoded;
            *existing = Arc::new(updated);
        }
    }
}

impl LiveSession {
    /// Called under the publication lock: the conversation cannot change between
    /// the echo check and adding an optimistic row. All producers use the same path.
    pub(super) fn stage_pending(&mut self, mut pending: PendingItem) {
        if self.pending.iter().any(|p| p.item.id == pending.item.id) {
            return;
        }
        if pending.staged_min_offset.is_none() {
            pending.staged_min_offset = self.transcript.earliest_start();
        }
        if self.pending.len() >= 32 {
            if let Some(index) = self.pending.iter().position(|p| p.receipt.is_some()) {
                self.pending.remove(index);
            } else if self.pending.len() >= 128 {
                self.pending.remove(0);
            }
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
                            && !self.consumed_echo_ids.contains(&m.id)
                            && !p.staged_min_offset.is_some_and(|min| {
                                self.transcript
                                    .record_offset(&m.id)
                                    .is_some_and(|offset| offset < min)
                            })
                            && m.same_content(&p.item)
                    }) else {
                        continue;
                    };
                    self.consumed_echo_ids.insert(echo.id.clone());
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
        let can_append_stream = available
            || !messages.is_empty()
            || !self.pending.is_empty()
            || self.history_status.waiting;
        let has_interior_gap = self.transcript.has_interior_gap();
        let mut max_persisted_turn: Option<u64> = None;
        let streamed_ids: std::collections::HashSet<&str> =
            self.streamed.iter().map(|s| s.id.as_str()).collect();
        let last_user_pos = messages
            .iter()
            .rposition(|m| m.role == Role::User && m.question_replies().next().is_none());
        let tail_start = last_user_pos
            .map(|i| i + 1)
            .unwrap_or_else(|| messages.len().saturating_sub(16));

        // Match streamed items individually (exact ID first, then tail content-fingerprint fallback).
        let mut matched_pos: Vec<Option<usize>> = vec![None; self.streamed.len()];
        let mut claimed_msg_indices: std::collections::HashSet<usize> =
            std::collections::HashSet::new();
        for (index, s) in self.streamed.iter().enumerate() {
            let exact = messages.iter().rposition(|m| m.id == s.id);
            let found = exact.or_else(|| {
                // Tail content-fingerprint fallback for Codex rollouts missing payload.id.
                let trimmed = s.text.trim();
                if trimmed.is_empty() {
                    return None;
                }
                let s_fp = fingerprint(trimmed);
                messages
                    .iter()
                    .enumerate()
                    .skip(tail_start)
                    .rev()
                    .find(|(msg_idx, m)| {
                        !claimed_msg_indices.contains(msg_idx)
                            && !self.consumed_stream_echo_ids.contains(&m.id)
                            && !streamed_ids.contains(m.id.as_str())
                            && m.role == Role::Assistant
                            && m.intermediate == s.intermediate
                            && fingerprint(m.text().trim()) == s_fp
                    })
                    .map(|(msg_idx, _)| msg_idx)
            });
            if let Some(msg_idx) = found {
                matched_pos[index] = Some(msg_idx);
                claimed_msg_indices.insert(msg_idx);
                max_persisted_turn =
                    Some(max_persisted_turn.map_or(s.turn, |turn| turn.max(s.turn)));
                upgrade_live_checkpoint(&mut messages[msg_idx], s);
            }
        }

        // Advance `confirmed` and `streamed_through`.
        // CRITICAL (B-C1): while an interior gap exists (`Request::After(_)`), NEVER advance
        // `confirmed` or `streamed_through` past an unpersisted earlier streamed message.
        let mut confirmed = 0;
        if has_interior_gap {
            let mut prefix_all_matched = true;
            for (index, s) in self.streamed.iter().enumerate() {
                if self.streamed_through.as_ref() == Some(&s.id) && prefix_all_matched {
                    confirmed = index + 1;
                }
                if matched_pos[index].is_some() {
                    if prefix_all_matched {
                        confirmed = index + 1;
                    }
                } else {
                    prefix_all_matched = false;
                }
            }
            let last = self.streamed[..confirmed].last().map(|s| &s.id);
            if confirmed > 0 && self.streamed_through.as_ref() != last {
                self.streamed_through = last.cloned();
            }
        } else {
            for (index, s) in self.streamed.iter().enumerate() {
                if self.streamed_through.as_ref() == Some(&s.id) {
                    confirmed = index + 1;
                }
                if matched_pos[index].is_some() {
                    confirmed = index + 1;
                }
            }
            let last = self.streamed[..confirmed].last().map(|s| &s.id);
            if self.streamed_through.as_ref() != last {
                self.streamed_through = last.cloned();
            }
        }

        let unpersisted_indices: Vec<usize> = if can_append_stream {
            (confirmed..self.streamed.len())
                .filter(|&i| matched_pos[i].is_none())
                .collect()
        } else {
            Vec::new()
        };
        let superseded: std::collections::HashSet<&str> =
            if self.pending.is_empty() || unpersisted_indices.is_empty() {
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
        let mut gap_insertions: Vec<(usize, ItemRef)> = Vec::new();
        let mut tail_appends: Vec<ItemRef> = Vec::new();
        for i in unpersisted_indices {
            let s = &self.streamed[i];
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
            if item.blocks.is_empty() {
                continue;
            }
            // If an interior gap left a later streamed message persisted in `messages`,
            // keep this unpersisted earlier message directly before that successor.
            if has_interior_gap
                && let Some(next_pos) = matched_pos[i + 1..].iter().flatten().copied().min()
            {
                gap_insertions.push((next_pos, Arc::new(item)));
            } else {
                tail_appends.push(Arc::new(item));
            }
        }
        for (pos, item) in gap_insertions.into_iter().rev() {
            messages.insert(pos, item);
        }
        let persisted = persisted + (messages.len() - persisted);
        messages.extend(tail_appends);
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
            live.stage_pending(PendingItem::new(
                row(id).as_ref().clone(),
                previous.iter().map(|id| (*id).into()).collect(),
            ));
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
            live.stage_pending(PendingItem::new(
                Item::new("local-picker".into(), Role::User, blocks).with_selected_skills(&skills),
                BTreeSet::new(),
            ));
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
            live.stage_pending(PendingItem::new(
                local,
                live.conversation.iter().map(|m| m.id.clone()).collect(),
            ));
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
            live.stage_pending(PendingItem::new(answer.clone(), BTreeSet::new()))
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
                ..Default::default()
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
                    ..Default::default()
                },
                StreamedMessage {
                    id: "msg-final".into(),
                    text: "X11 is already configured.".into(),
                    intermediate: false,
                    turn: 1,
                    active: true,
                    ..Default::default()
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
                ..Default::default()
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
                    ..Default::default()
                },
                StreamedMessage {
                    id: "m-2".into(),
                    text: "Second reply".into(),
                    intermediate: false,
                    turn: 2,
                    active: true,
                    ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
                    ..Default::default()
                },
                StreamedMessage {
                    id: "m-turn2".into(),
                    text: "turn 2 reply".into(),
                    intermediate: false,
                    turn: 2,
                    active: false,
                    ..Default::default()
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

    #[test]
    fn interior_gap_keeps_unpersisted_live_message_visible_and_never_skips_it() {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        let make_page = |start: usize, end: usize, total: usize, items: Vec<Item>| {
            let cursor = |p: usize| format!("1:2:{p}:{total}");
            let positions = items
                .iter()
                .enumerate()
                .map(|(i, m)| (m.id.clone(), ((start + i) as u64, 0)))
                .collect();
            Arc::new(history::History {
                key: "source".into(),
                stamp: total.to_string(),
                available: true,
                items,
                positions,
                page: Some(history::Page {
                    start: cursor(start),
                    end: cursor(end),
                    has_older: start > 0,
                    has_newer: end < total,
                    ..Default::default()
                }),
                ..Default::default()
            })
        };
        let msg = |id: &str, text: &str| {
            Item::new(id.into(), Role::Assistant, vec![Block::Text(text.into())])
        };

        // Initial contiguous page [0..10)
        core.present_history(&key(), &make_page(0, 10, 10, vec![msg("m0", "old")]));
        // Live stream produces [M1, M2]
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "m1".into(),
                    text: "first live".into(),
                    intermediate: true,
                    turn: 1,
                    active: false,
                    ..Default::default()
                },
                StreamedMessage {
                    id: "m2".into(),
                    text: "second live".into(),
                    intermediate: false,
                    turn: 1,
                    active: true,
                    ..Default::default()
                },
            ]);
        });
        assert_eq!(ids(&core), ["m0", "m1", "m2"]);

        // Capped follow page returns [20..30) containing ONLY m2 (m1 fell into gap [10..20)).
        core.present_history(
            &key(),
            &make_page(20, 30, 30, vec![msg("m2", "second live")]),
        );
        // CRITICAL (B-C1): m1 MUST remain on screen directly before m2!
        assert_eq!(ids(&core), ["m0", "m1", "m2"]);
        assert!(core.snapshot().history_status.has_interior_gap);
        assert_eq!(
            core.read_live(&key(), |live| live.streamed_through.clone()),
            Some(None)
        );
    }

    #[test]
    fn backfilled_older_page_never_matches_newer_pending_echo_and_media_upgrades_in_place() {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        let make_page = |start: usize, end: usize, total: usize, items: Vec<Item>| {
            let cursor = |p: usize| format!("1:2:{p}:{total}");
            let positions = items
                .iter()
                .enumerate()
                .map(|(i, m)| (m.id.clone(), ((start + i) as u64, 0)))
                .collect();
            Arc::new(history::History {
                key: "source".into(),
                stamp: total.to_string(),
                available: true,
                items,
                positions,
                page: Some(history::Page {
                    start: cursor(start),
                    end: cursor(end),
                    has_older: start > 0,
                    has_newer: end < total,
                    ..Default::default()
                }),
                ..Default::default()
            })
        };

        // Session opens on tail window [50..100).
        core.present_history(
            &key(),
            &make_page(
                50,
                100,
                100,
                vec![Item::new(
                    "m50".into(),
                    Role::Assistant,
                    vec![Block::Text("recent".into())],
                )],
            ),
        );
        // User sends "owned repeated prompt" AFTER opening [50..100).
        stage(&core, "local-new", &["m50"]);
        assert_eq!(ids(&core), ["m50", "local-new"]);

        // Backfilling older page [0..50) brings an ancient user message with identical text.
        // B-C12: it must NOT consume `local-new`!
        let ancient = row("ancient-user").as_ref().clone();
        core.update_live(&key(), |live| {
            let request = live.transcript.next().unwrap();
            let generation = live.transcript.generation;
            assert_eq!(
                live.ingest_page(
                    &key().context(),
                    generation,
                    &request,
                    &make_page(0, 50, 100, vec![ancient])
                ),
                Some(true)
            );
        });
        assert_eq!(ids(&core), ["ancient-user", "m50", "local-new"]);

        // B-C6: live stream continues upgrading over a persisted checkpoint with projected media.
        let att = kite_agent::composer::Attachment {
            id: "img1".into(),
            name: "plot.png".into(),
            mime: "image/png".into(),
            size: 42,
            path: "/tmp/plot.png".into(),
        };
        let checkpoint = Arc::new(Item::new(
            "m-media".into(),
            Role::Assistant,
            vec![
                Block::Text("See chart ".into()),
                Block::Attachment(att.clone()),
                Block::Text("done ".into()),
            ],
        ));
        publish(&core, vec![checkpoint]);
        core.update_live(&key(), |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-media".into(),
                text: "See chart ![plot](plot.png)\ndone and more live text".into(),
                intermediate: false,
                turn: 2,
                active: true,
                ..Default::default()
            }]);
        });
        let upgraded = &core.snapshot().conversation[0];
        assert_eq!(upgraded.attachments().count(), 1);
        assert!(upgraded.text().contains("and more live text"));
    }

    #[test]
    fn source_pending_allows_live_stream_tail_fingerprint_dedups_and_unconfirmed_sends_survive_32()
    {
        use kite_agent::interaction::StreamedMessage;
        let (core, _) = core();
        // B-C13: brand-new session with source_pending (waiting=true), empty base, no pending.
        core.update_live(&key(), |live| {
            live.history_status.waiting = true;
            live.apply_streamed(vec![StreamedMessage {
                id: "first-live".into(),
                text: "streaming right away".into(),
                intermediate: false,
                turn: 1,
                active: true,
                ..Default::default()
            }]);
        });
        assert_eq!(ids(&core), ["first-live"]);

        // Plausible risk #1: persisted rollout missing payload.id (different hash ID, identical text)
        // deduplicates cleanly without double assistant bubbles.
        publish(
            &core,
            vec![Arc::new(Item::new(
                "hash-without-payload-id".into(),
                Role::Assistant,
                vec![Block::Text("streaming right away".into())],
            ))],
        );
        assert_eq!(ids(&core), ["hash-without-payload-id"]);

        // Plausible risk #4: >32 rapid unconfirmed sends do not evict index 0.
        for i in 0..40 {
            stage(&core, &format!("local-burst-{i}"), &[]);
        }
        assert_eq!(core.read_live(&key(), |live| live.pending.len()), Some(40));
        assert!(ids(&core).iter().any(|id| id == "local-burst-0"));
    }
}
