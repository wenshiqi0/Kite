use super::*;

impl AppCore {
    pub async fn set_chat_setting(
        self: &Arc<Self>,
        id: String,
        setting: String,
        value: String,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let connection = core.connection()?;
            let agent = core
                .snapshot()
                .agents
                .into_iter()
                .find(|agent| agent.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            let key = AgentKey::new(&connection.host.id, &agent);
            let client = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .cloned()
                .ok_or_else(|| AppError::State("chat backend unavailable".into()))?;
            let conversation = core.agent_conversation(&connection.host.id, &agent);
            let mut initial = core.resolve_chat_selection(&conversation, &client, None);
            initial.settings.clear();
            let selected = {
                let store = lock(&core.store);
                let store = store
                    .as_ref()
                    .ok_or_else(|| AppError::State("store unavailable".into()))?;
                let mut settings: BTreeMap<AgentKey, Selection> =
                    store.read_document("chat-settings")?.unwrap_or_default();
                let selected = settings.entry(key).or_insert(initial);
                if setting == composer::SPEED_SETTING {
                    client.select_speed(selected, value)?;
                } else {
                    composer::settings::validate(
                        &client.settings,
                        &BTreeMap::from([(setting.clone(), value.clone())]),
                    )?;
                    selected.settings.insert(setting, value);
                }
                let selected = selected.clone();
                store.write_document("chat-settings", &settings)?;
                selected
            };
            if core.generation.load(Ordering::SeqCst) == connection.generation {
                let selected = core.resolve_chat_selection(&conversation, &client, Some(selected));
                core.update_live(&conversation, |live| {
                    live.composer.settings = client.displayed_settings(&selected);
                    live.composer.selection = selected;
                });
            }
            Ok(())
        })
        .await
    }
}
