//! `miisiij-server [serve]`, `miisiij-server invite [--uses N] [--days D]`,
//! `miisiij-server stats`.

use anyhow::{bail, Context};
use miisiij_server::Config;

const USAGE: &str = "usage: miisiij-server [serve | invite [--uses N] [--days D] | stats]";

fn flag(args: &[String], name: &str, default: u32) -> anyhow::Result<u32> {
    match args.iter().position(|a| a == name) {
        Some(i) => args.get(i + 1).with_context(|| format!("{name} needs a value"))?.parse().with_context(|| format!("{name} must be a number")),
        None => Ok(default),
    }
}

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(String::as_str).unwrap_or("serve");
    match cmd {
        "serve" => serve(),
        "invite" => {
            for a in args[1..].iter().step_by(2) {
                if a != "--uses" && a != "--days" {
                    bail!("unknown option {a}\n{USAGE}");
                }
            }
            let uses = flag(&args, "--uses", 1)?;
            let days = flag(&args, "--days", 7)?;
            let config = Config::from_env()?;
            let code = miisiij_server::create_invite(&config.data_dir, uses, days)?;
            match &config.public_url {
                Some(u) => println!("{code}\n{u}/i/{code}"),
                None => println!("{code}"),
            }
            Ok(())
        }
        "stats" => {
            let config = Config::from_env()?;
            let g = miisiij_server::stats(&config.data_dir)?;
            println!("accounts        {}", g.accounts);
            println!("devices         {}", g.devices);
            println!("groups          {}", g.groups);
            println!("mailbox items   {}", g.mailbox_items);
            println!("blobs           {} ({} bytes)", g.blobs, g.blob_bytes);
            println!("key packages    {}", g.key_packages);
            println!("open invites    {}", g.open_invites);
            println!("open sign-ups   {} today (UTC)", g.open_signups_today);
            println!("diagnostics     {}", g.diagnostics);
            Ok(())
        }
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(())
        }
        other => bail!("unknown command {other}\n{USAGE}"),
    }
}

fn serve() -> anyhow::Result<()> {
    miisiij_server::init_logging();
    let config = Config::from_env()?;
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
    rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind(config.listen)
            .await
            .with_context(|| format!("binding {}", config.listen))?;
        miisiij_server::run(config, listener, shutdown_signal()).await
    })
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut s) => {
                s.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! {
        _ = ctrl_c => {}
        _ = term => {}
    }
    tracing::info!(target: "miisiij::server", "shutdown signal received");
}
