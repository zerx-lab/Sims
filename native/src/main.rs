//! `sims-bridge`: streams Android emulator and iOS simulator screens to a local web page.
//!
//! Protocol (see the Sims plugin): JSON lines on stdin/stdout, an HTTP page and a WebSocket under a
//! secret token on 127.0.0.1. The process exits when stdin closes.

mod android;
mod backend;
mod cli;
mod frame;
mod geometry;
mod hub;
mod ios;
mod page;
mod protocol;
mod server;
mod shot;

use cli::{Command, Config};
use hub::Hub;
use protocol::{Event, LogLevel, Op};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

#[tokio::main]
async fn main() -> ExitCode {
    match cli::parse(std::env::args().skip(1)) {
        Ok(Command::Version) => {
            println!("sims-bridge {}", cli::VERSION);
            ExitCode::SUCCESS
        }
        Ok(Command::Serve(cfg)) => Box::pin(serve(cfg)).await,
        Err(msg) => {
            eprintln!("{msg}");
            ExitCode::from(2)
        }
    }
}

/// Binds the preferred port, or any free one when it is taken.
async fn bind(preferred: u16) -> std::io::Result<TcpListener> {
    if preferred != 0 {
        if let Ok(listener) = TcpListener::bind(("127.0.0.1", preferred)).await {
            return Ok(listener);
        }
    }
    TcpListener::bind(("127.0.0.1", 0)).await
}

async fn write_events(mut rx: mpsc::UnboundedReceiver<Event>) {
    let mut out = tokio::io::stdout();
    while let Some(ev) = rx.recv().await {
        let mut line = ev.to_line();
        line.push('\n');
        if out.write_all(line.as_bytes()).await.is_err() || out.flush().await.is_err() {
            return; // the host is gone
        }
    }
}

fn apply(hub: &Arc<Hub>, line: &str) {
    match serde_json::from_str::<Op>(line) {
        Ok(Op::Attach(attach)) => match attach.into_spec() {
            Ok((id, spec)) => hub.attach(id, spec),
            Err(msg) => hub.emit(Event::log(LogLevel::Error, msg)),
        },
        Ok(Op::Detach { id }) => hub.detach(&id),
        Ok(Op::ShotDir { path }) => hub.set_shot_dir(PathBuf::from(path)),
        Err(e) => hub.emit(Event::log(LogLevel::Warn, format!("无法解析指令: {e}"))),
    }
}

/// Resolves when the process is asked to stop (Ctrl-C, or SIGTERM on Unix).
async fn termination() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        match signal(SignalKind::terminate()) {
            Ok(mut term) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = tokio::signal::ctrl_c() => {}
                }
            }
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

async fn serve(cfg: Config) -> ExitCode {
    let listener = match bind(cfg.port).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("无法监听 127.0.0.1: {e}");
            return ExitCode::FAILURE;
        }
    };
    let port = match listener.local_addr() {
        Ok(a) => a.port(),
        Err(e) => {
            eprintln!("无法读取监听端口: {e}");
            return ExitCode::FAILURE;
        }
    };

    let (events_tx, events_rx) = mpsc::unbounded_channel();
    let writer = tokio::spawn(write_events(events_rx));
    let hub = Hub::new(cfg, events_tx);
    hub.emit(Event::Ready {
        port,
        version: cli::VERSION,
    });

    let http = tokio::spawn(server::serve(listener, Arc::clone(&hub)));
    let stdin_hub = Arc::clone(&hub);
    let stdin = tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let line = line.trim();
            if !line.is_empty() {
                apply(&stdin_hub, line);
            }
        }
    });

    let code = tokio::select! {
        _ = stdin => ExitCode::SUCCESS,
        _ = termination() => ExitCode::SUCCESS,
        res = http => {
            eprintln!("HTTP 服务已退出: {res:?}");
            ExitCode::FAILURE
        }
    };
    hub.shutdown();
    drop(hub);
    // Let the writer drain queued events (the last screen updates) before the runtime goes away.
    let _ = tokio::time::timeout(std::time::Duration::from_millis(300), writer).await;
    code
}
