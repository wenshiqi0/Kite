//! Attachment transport shared by all message authors; bytes stay out of snapshots.
use super::*;

impl AppCore {
    pub async fn chat_attachment(
        self: &Arc<Self>,
        context: String,
        id: String,
    ) -> Result<Vec<u8>, AppError> {
        self.read_chat_attachment(context, id, false).await
    }

    pub async fn chat_thumbnail(
        self: &Arc<Self>,
        context: String,
        id: String,
    ) -> Result<Vec<u8>, AppError> {
        self.read_chat_attachment(context, id, true).await
    }

    async fn read_chat_attachment(
        self: &Arc<Self>,
        context: String,
        id: String,
        thumbnail: bool,
    ) -> Result<Vec<u8>, AppError> {
        let core = self.clone();
        dispatch(async move {
            let snapshot = core.snapshot();
            if snapshot.conversation_context() != context {
                return Err(AppError::State("conversation changed".into()));
            }
            let file = snapshot
                .conversation
                .iter()
                .flat_map(|item| {
                    item.blocks
                        .iter()
                        .flat_map(|block| match block {
                            Block::Attachment(file) => [Some(file), None],
                            Block::Tool(tool) => {
                                [tool.arguments_file.as_ref(), tool.output_file.as_ref()]
                            }
                            _ => [None, None],
                        })
                        .flatten()
                })
                .chain(
                    snapshot
                        .composer
                        .uploads
                        .iter()
                        .filter(|u| !u.failed)
                        .map(|u| &u.attachment),
                )
                .find(|file| {
                    file.id == id
                        && (file.path == format!("kite-image:{id}")
                            || file.path.ends_with(&format!(
                                "/.local/share/kite/uploads/{}/{}",
                                file.id, file.name
                            )))
                })
                .ok_or_else(|| {
                    AppError::State(
                        "attachment no longer belongs to the selected conversation".into(),
                    )
                })?;
            let connection = core.connection()?;
            let bytes = if thumbnail {
                if !connection.supports_attachment_thumbnail {
                    return Err(AppError::State("host thumbnails unavailable".into()));
                }
                composer::download_thumbnail(&connection.ssh, file).await?
            } else if file.path == format!("kite-image:{id}") {
                composer::download_image(&connection.ssh, &id).await?
            } else {
                composer::download_attachment(&connection.ssh, file).await?
            };
            if core.snapshot().conversation_context() != context {
                return Err(AppError::State(
                    "conversation changed during attachment download".into(),
                ));
            }
            Ok(bytes)
        })
        .await
    }

    pub async fn chat_image(
        self: &Arc<Self>,
        context: String,
        id: String,
    ) -> Result<Vec<u8>, AppError> {
        let core = self.clone();
        dispatch(async move {
            let snapshot = core.snapshot();
            if snapshot.conversation_context() != context
                || id.len() != 64
                || !id
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                || !snapshot.conversation.iter().any(|item| {
                    item.attachments().any(|file| {
                        file.id == id
                            && file.path == format!("kite-image:{id}")
                            && file.mime.starts_with("image/")
                    })
                })
            {
                return Err(AppError::State(
                    "image no longer belongs to the selected conversation".into(),
                ));
            }
            let connection = core.connection()?;
            let bytes = composer::download_image(&connection.ssh, &id).await?;
            if core.snapshot().conversation_context() != context {
                return Err(AppError::State(
                    "conversation changed during image download".into(),
                ));
            }
            Ok(bytes)
        })
        .await
    }
}
