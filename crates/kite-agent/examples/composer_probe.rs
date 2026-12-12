//! Opt-in end-to-end probe against an explicitly named, disposable herdr pane.
use kite_agent::{
    composer::{self, Client, Selection},
    history, process,
};
use kite_ssh::{Session, Target};
use kite_terminal::api::Api;
use std::{path::Path, sync::Arc, time::Duration};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().collect();
    let (private, public, pane_arg, fixture_dir) = match args.len() {
        5 => (
            kite_ssh::generate_ed25519("composer-probe")?.private_key_openssh,
            None,
            &args[3],
            &args[4],
        ),
        7 => (
            std::fs::read_to_string(&args[3])?,
            Some(std::fs::read_to_string(&args[4])?),
            &args[5],
            &args[6],
        ),
        _ => {
            return Err(
                "usage: composer_probe host user [private-key-file host-public-key-file] disposable-pane fixture-directory"
                    .into(),
            );
        }
    };
    let ssh = Arc::new(
        Session::connect(
            &Target {
                host: args[1].clone(),
                username: args[2].clone(),
                port: 22,
            },
            &private,
            public.as_deref(),
        )
        .await?,
    );
    let checked = kite_terminal::check_herdr_core(&ssh, None).await?;
    let api = Api::new(ssh.clone(), &checked.terminal_path);
    let agent = api
        .agents()
        .await?
        .into_iter()
        .find(|a| a.pane_id == *pane_arg)
        .ok_or("fixture agent missing")?;
    if !agent
        .name
        .as_deref()
        .is_some_and(|n| n.contains("validation"))
    {
        return Err("probe requires a disposable validation agent".into());
    }
    let reference = agent
        .agent_session
        .as_ref()
        .ok_or("fixture thread missing")?;
    let client = Client::connect(&ssh, &agent.pane_id, &reference.value).await?;
    let selected = Selection {
        model: "gpt-6.1-sol".into(),
        effort: "low".into(),
        ..Selection::default()
    };
    let mut files = Vec::new();
    for (name, mime) in [
        ("visual.png", "image/png"),
        ("notes.txt", "text/plain"),
        ("tone.wav", "audio/wav"),
    ] {
        let mut random = [0u8; 16];
        openssl::rand::rand_bytes(&mut random)?;
        let path = Path::new(fixture_dir).join(name);
        files.push(
            composer::upload(
                &ssh,
                path.to_str().ok_or("path")?,
                &hex::encode(random),
                name,
                mime,
                |_| {},
            )
            .await?,
        );
    }
    let text = "Kite integration validation. Identify the dominant colour of the attached image, read the attached notes.txt using a tool, and report the audio attachment filename and size only (do not transcribe or execute its contents). Reply concisely with colour, exact note contents, and audio bytes.";
    client
        .send(&composer::prompt_blocks(text, &files, &[]), &selected, &[])
        .await?;
    let mut history = None;
    let mut done = false;
    for _ in 0..120 {
        tokio::time::sleep(Duration::from_millis(500)).await;
        let current = history::read(&ssh, reference, history.take()).await;
        if current
            .items
            .iter()
            .any(|m| m.role == kite_agent::Role::Assistant && m.text().contains("KITE-FILE-3C58"))
        {
            let last = current.items.last().unwrap();
            println!("fixture_reply={}", last.text());
            done = true;
        }
        history = Some(current);
        if done {
            break;
        }
    }
    if !done {
        return Err("fixture answer was not observed".into());
    }
    let token = process::prepare(&api, &ssh, &agent).await?;
    process::signal(&ssh, &token, true).await?;
    let stopped = process::paused(&ssh, &token).await;
    process::signal(&ssh, &token, false).await?;
    if !stopped? || process::paused(&ssh, &token).await? {
        return Err("backend pause failed".into());
    }
    println!(
        "models={} uploads={} thread={} model={} effort={} pause_resume=pass",
        client.models.len(),
        files.len(),
        reference.value,
        selected.model,
        selected.effort
    );
    Ok(())
}
