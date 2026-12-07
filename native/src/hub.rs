//! Device registry and the per-device supervisor.
//!
//! Every device id gets one supervisor task. It owns the upstream stream (started when the first page
//! joins, stopped ~10 s after the last one leaves), restarts it with backoff when it fails or when a
//! page needs a sharper picture, and turns page messages into backend input.

use crate::backend::{BackendEvent, Ctx, Input, Run};
use crate::cli::Config;
use crate::geometry::{needs_restart, View, DEFAULT_LONG_PX};
use crate::protocol::{
    notice_json, Button, Event, LogLevel, Meta, NoticeKind, PageMsg, PageState, Spec, StreamState,
    Target,
};
use crate::{android, ios, shot};
use bytes::Bytes;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::sync::{broadcast, mpsc, watch};
use tokio::time::Instant;

/// How long the upstream stream outlives its last page.
const IDLE_STOP: Duration = Duration::from_secs(10);
/// How long a new page may take to report its view before the stream starts with a default size.
const FIRST_VIEW_WAIT: Duration = Duration::from_millis(400);
/// Debounce for view changes that need a sharper (or much smaller) stream.
const RESTART_DEBOUNCE: Duration = Duration::from_millis(500);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// What pages observe of one device.
pub struct Shared {
    meta: watch::Sender<Meta>,
    frames: Arc<watch::Sender<Option<Bytes>>>,
    notices: broadcast::Sender<String>,
}

enum Cmd {
    Join(u64),
    Leave(u64),
    Page(u64, PageMsg),
    Attach(Spec),
    Detach,
    Shutdown,
}

struct Entry {
    cmd: mpsc::UnboundedSender<Cmd>,
    shared: Arc<Shared>,
    viewers: usize,
    attached: bool,
}

pub struct Hub {
    cfg: Config,
    events: mpsc::UnboundedSender<Event>,
    devices: Mutex<HashMap<String, Entry>>,
    shot_dir: Mutex<PathBuf>,
    next_viewer: AtomicU64,
}

impl Hub {
    pub fn new(cfg: Config, events: mpsc::UnboundedSender<Event>) -> Arc<Hub> {
        Arc::new(Hub {
            cfg,
            events,
            devices: Mutex::new(HashMap::new()),
            shot_dir: Mutex::new(shot::default_dir()),
            next_viewer: AtomicU64::new(1),
        })
    }

    pub fn token(&self) -> &str {
        &self.cfg.token
    }

    pub fn emit(&self, ev: Event) {
        let _ = self.events.send(ev);
    }

    pub fn set_shot_dir(&self, dir: PathBuf) {
        *lock(&self.shot_dir) = dir;
    }

    /// `--axe`, else `axe` on PATH or in the usual Homebrew locations.
    fn axe_path(&self) -> Option<PathBuf> {
        if let Some(p) = &self.cfg.axe {
            return p.exists().then(|| p.clone());
        }
        let path = std::env::var_os("PATH").unwrap_or_default();
        let extra = ["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from);
        std::env::split_paths(&path)
            .chain(extra)
            .map(|dir| dir.join("axe"))
            .find(|p| p.is_file())
    }

    fn spawn_entry(self: &Arc<Self>, id: &str) -> Entry {
        let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
        let shared = Arc::new(Shared {
            meta: watch::channel(Meta::off(id)).0,
            frames: Arc::new(watch::channel(None).0),
            notices: broadcast::channel(16).0,
        });
        let sup = Supervisor::new(
            id.to_string(),
            Arc::clone(self),
            Arc::clone(&shared),
            cmd_rx,
        );
        tokio::spawn(sup.run());
        Entry {
            cmd: cmd_tx,
            shared,
            viewers: 0,
            attached: false,
        }
    }

    pub fn attach(self: &Arc<Self>, id: String, spec: Spec) {
        let mut map = lock(&self.devices);
        let entry = match map.get_mut(&id) {
            Some(e) => e,
            None => {
                let e = self.spawn_entry(&id);
                map.entry(id).or_insert(e)
            }
        };
        entry.attached = true;
        let _ = entry.cmd.send(Cmd::Attach(spec));
    }

    pub fn detach(&self, id: &str) {
        let mut map = lock(&self.devices);
        let remove = match map.get_mut(id) {
            Some(e) => {
                e.attached = false;
                let _ = e.cmd.send(Cmd::Detach);
                e.viewers == 0
            }
            None => false,
        };
        if remove {
            if let Some(e) = map.remove(id) {
                let _ = e.cmd.send(Cmd::Shutdown);
            }
        }
    }

    /// Joins the device's page group; the device does not need to be attached yet.
    pub fn subscribe(self: &Arc<Self>, id: &str) -> Subscription {
        let viewer = self.next_viewer.fetch_add(1, Ordering::Relaxed);
        let mut map = lock(&self.devices);
        let entry = match map.get_mut(id) {
            Some(e) => e,
            None => {
                let e = self.spawn_entry(id);
                map.entry(id.to_string()).or_insert(e)
            }
        };
        entry.viewers += 1;
        let _ = entry.cmd.send(Cmd::Join(viewer));
        Subscription {
            hub: Arc::clone(self),
            id: id.to_string(),
            viewer,
            cmd: entry.cmd.clone(),
            pub_meta: entry.shared.meta.subscribe(),
            pub_frames: entry.shared.frames.subscribe(),
            pub_notices: entry.shared.notices.subscribe(),
        }
    }

    fn unsubscribe(&self, id: &str, viewer: u64) {
        let mut map = lock(&self.devices);
        let remove = match map.get_mut(id) {
            Some(e) => {
                e.viewers = e.viewers.saturating_sub(1);
                let _ = e.cmd.send(Cmd::Leave(viewer));
                e.viewers == 0 && !e.attached
            }
            None => false,
        };
        if remove {
            if let Some(e) = map.remove(id) {
                let _ = e.cmd.send(Cmd::Shutdown);
            }
        }
    }

    /// Stops every supervisor (and with it every stream and child process).
    pub fn shutdown(&self) {
        let mut map = lock(&self.devices);
        for (_, e) in map.drain() {
            let _ = e.cmd.send(Cmd::Shutdown);
        }
    }
}

/// What a page should be sent next.
pub enum Update {
    Text(String),
    Frame(Bytes),
}

/// One page's view of a device. Dropping it leaves the device.
pub struct Subscription {
    hub: Arc<Hub>,
    id: String,
    viewer: u64,
    cmd: mpsc::UnboundedSender<Cmd>,
    pub_meta: watch::Receiver<Meta>,
    pub_frames: watch::Receiver<Option<Bytes>>,
    pub_notices: broadcast::Receiver<String>,
}

impl Subscription {
    pub fn meta(&mut self) -> &mut watch::Receiver<Meta> {
        &mut self.pub_meta
    }

    pub fn frames(&mut self) -> &mut watch::Receiver<Option<Bytes>> {
        &mut self.pub_frames
    }

    /// Waits for the next thing to show on the page (meta or notice text, or a frame).
    /// Returns `None` once the device entry is gone.
    pub async fn next_update(&mut self) -> Option<Update> {
        loop {
            tokio::select! {
                changed = self.pub_meta.changed() => {
                    changed.ok()?;
                    return Some(Update::Text(self.pub_meta.borrow_and_update().to_json()));
                }
                changed = self.pub_frames.changed() => {
                    changed.ok()?;
                    let frame = self.pub_frames.borrow_and_update().clone();
                    if let Some(frame) = frame {
                        return Some(Update::Frame(frame));
                    }
                }
                notice = self.pub_notices.recv() => match notice {
                    Ok(json) => return Some(Update::Text(json)),
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(broadcast::error::RecvError::Closed) => return None,
                },
            }
        }
    }

    pub fn send(&self, msg: PageMsg) {
        let _ = self.cmd.send(Cmd::Page(self.viewer, msg));
    }
}

impl Drop for Subscription {
    fn drop(&mut self) {
        self.hub.unsubscribe(&self.id, self.viewer);
    }
}

// ---------------------------------------------------------------------------------------------
// Supervisor
// ---------------------------------------------------------------------------------------------

struct Running {
    run: Run,
    gen: u64,
    long_px: u32,
}

type Screen = (StreamState, u32, u32, usize, Option<String>);

struct Supervisor {
    id: String,
    hub: Arc<Hub>,
    shared: Arc<Shared>,
    rx: mpsc::UnboundedReceiver<Cmd>,
    events_tx: mpsc::UnboundedSender<(u64, BackendEvent)>,
    events_rx: mpsc::UnboundedReceiver<(u64, BackendEvent)>,
    spec: Option<Spec>,
    viewers: HashMap<u64, Option<View>>,
    running: Option<Running>,
    gen: u64,
    state: StreamState,
    error: Option<String>,
    size: (u32, u32),
    attempt: u32,
    idle_at: Option<Instant>,
    retry_at: Option<Instant>,
    restart_at: Option<Instant>,
    first_view_at: Option<Instant>,
    last_screen: Option<Screen>,
}

fn backoff(attempt: u32) -> Duration {
    Duration::from_secs(u64::from(attempt.saturating_add(1).min(5)))
}

impl Supervisor {
    fn new(
        id: String,
        hub: Arc<Hub>,
        shared: Arc<Shared>,
        rx: mpsc::UnboundedReceiver<Cmd>,
    ) -> Supervisor {
        let (events_tx, events_rx) = mpsc::unbounded_channel();
        Supervisor {
            id,
            hub,
            shared,
            rx,
            events_tx,
            events_rx,
            spec: None,
            viewers: HashMap::new(),
            running: None,
            gen: 0,
            state: StreamState::Idle,
            error: None,
            size: (0, 0),
            attempt: 0,
            idle_at: None,
            retry_at: None,
            restart_at: None,
            first_view_at: None,
            last_screen: None,
        }
    }

    async fn run(mut self) {
        loop {
            let deadline = [
                self.idle_at,
                self.retry_at,
                self.restart_at,
                self.first_view_at,
            ]
            .into_iter()
            .flatten()
            .min();
            let timer = async {
                match deadline {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                cmd = self.rx.recv() => match cmd {
                    None | Some(Cmd::Shutdown) => break,
                    Some(cmd) => self.on_cmd(cmd),
                },
                Some((gen, ev)) = self.events_rx.recv() => self.on_backend(gen, ev),
                () = timer => self.on_timer(),
            }
        }
        self.stop_run();
    }

    // ---- state publishing ----

    fn publish(&mut self) {
        let meta = match &self.spec {
            None => Meta::off(&self.id),
            Some(spec) => Meta {
                platform: spec.platform(),
                name: spec.name.clone(),
                w: self.size.0,
                h: self.size.1,
                state: match self.state {
                    StreamState::Live => PageState::Live,
                    StreamState::Error => PageState::Error,
                    StreamState::Idle | StreamState::Connecting => PageState::Connecting,
                },
                error: self.error.clone(),
            },
        };
        self.shared.meta.send_if_modified(|m| {
            if *m == meta {
                false
            } else {
                *m = meta;
                true
            }
        });
        let screen = (
            self.state,
            self.size.0,
            self.size.1,
            self.viewers.len(),
            self.error.clone(),
        );
        if self.last_screen.as_ref() != Some(&screen)
            && (self.spec.is_some() || self.last_screen.is_some())
        {
            self.hub.emit(Event::Screen {
                id: self.id.clone(),
                state: screen.0,
                w: screen.1,
                h: screen.2,
                viewers: screen.3,
                error: screen.4.clone(),
            });
        }
        self.last_screen = Some(screen);
    }

    fn set_state(&mut self, state: StreamState, error: Option<String>) {
        self.state = state;
        self.error = error;
        self.publish();
    }

    // ---- stream lifecycle ----

    fn want_long(&self) -> u32 {
        self.viewers
            .values()
            .flatten()
            .map(View::long_edge_px)
            .max()
            .unwrap_or(DEFAULT_LONG_PX)
    }

    fn stop_run(&mut self) {
        self.running = None;
        self.gen += 1;
    }

    /// Starts the upstream stream. `quiet` keeps the current state (a sharper restart, not a reconnect).
    fn start_run(&mut self, quiet: bool) {
        self.first_view_at = None;
        self.retry_at = None;
        self.restart_at = None;
        self.stop_run();
        let Some(spec) = self.spec.clone() else {
            return;
        };
        let long_px = self.want_long();
        let ctx = Ctx {
            gen: self.gen,
            frames: Arc::clone(&self.shared.frames),
            events: self.events_tx.clone(),
        };
        let started = match &spec.target {
            Target::Android {
                port,
                token,
                serial,
            } => {
                let adb = self
                    .hub
                    .cfg
                    .adb
                    .clone()
                    .zip(serial.clone())
                    .map(|(path, serial)| android::Adb { path, serial });
                android::start(*port, token.clone(), adb, long_px, ctx)
            }
            Target::Ios { udid } => match self.hub.axe_path() {
                Some(axe) => Ok(ios::start(udid.clone(), axe, long_px, ctx)),
                None => Err(ios::MISSING_AXE.to_string()),
            },
        };
        match started {
            Ok(run) => {
                self.running = Some(Running {
                    run,
                    gen: self.gen,
                    long_px,
                });
                if !quiet {
                    self.set_state(StreamState::Connecting, None);
                }
            }
            Err(msg) => self.fail(msg),
        }
    }

    fn fail(&mut self, msg: String) {
        self.stop_run();
        let retriable = !msg.starts_with(ios::MISSING_AXE) && !self.viewers.is_empty();
        if retriable {
            self.retry_at = Some(Instant::now() + backoff(self.attempt));
            self.attempt = self.attempt.saturating_add(1);
        }
        self.set_state(StreamState::Error, Some(msg));
    }

    fn on_backend(&mut self, gen: u64, ev: BackendEvent) {
        if self.running.as_ref().map(|r| r.gen) != Some(gen) {
            return; // an event from a stream that was already replaced
        }
        match ev {
            BackendEvent::Live { w, h } => {
                self.size = (w, h);
                self.attempt = 0;
                self.set_state(StreamState::Live, None);
            }
            BackendEvent::Failed(msg) => self.fail(msg),
            BackendEvent::Notice(kind, text) => {
                let _ = self.shared.notices.send(notice_json(kind, &text));
            }
            BackendEvent::Log(level, msg) => self
                .hub
                .emit(Event::log(level, format!("{}: {msg}", self.id))),
        }
    }

    fn on_timer(&mut self) {
        let now = Instant::now();
        let due = |t: Option<Instant>| t.is_some_and(|t| t <= now);
        if due(self.idle_at) {
            self.idle_at = None;
            self.stop_run();
            self.retry_at = None;
            self.restart_at = None;
            self.first_view_at = None;
            self.shared.frames.send_replace(None);
            self.size = (0, 0);
            self.set_state(StreamState::Idle, None);
        }
        if due(self.retry_at) && !self.viewers.is_empty() {
            self.start_run(false);
        }
        if due(self.first_view_at) {
            self.start_run(false);
        }
        if due(self.restart_at) {
            self.restart_at = None;
            let wanted = self.want_long();
            if self
                .running
                .as_ref()
                .is_some_and(|r| needs_restart(r.long_px, wanted))
            {
                self.start_run(true);
            }
        }
    }

    // ---- commands ----

    fn on_cmd(&mut self, cmd: Cmd) {
        match cmd {
            Cmd::Join(viewer) => {
                self.viewers.insert(viewer, None);
                self.idle_at = None;
                if self.spec.is_some() && self.running.is_none() {
                    if self.state == StreamState::Error {
                        // A page asking again is the "retry" button: reconnect now.
                        self.attempt = 0;
                        self.start_run(false);
                    } else if self.first_view_at.is_none() {
                        self.first_view_at = Some(Instant::now() + FIRST_VIEW_WAIT);
                    }
                }
                self.publish();
            }
            Cmd::Leave(viewer) => {
                self.viewers.remove(&viewer);
                if self.viewers.is_empty() {
                    self.first_view_at = None;
                    self.retry_at = None;
                    self.idle_at = Some(Instant::now() + IDLE_STOP);
                }
                self.publish();
            }
            Cmd::Page(viewer, msg) => self.on_page(viewer, msg),
            Cmd::Attach(spec) => self.on_attach(spec),
            Cmd::Detach => {
                self.stop_run();
                self.spec = None;
                self.idle_at = None;
                self.retry_at = None;
                self.restart_at = None;
                self.first_view_at = None;
                self.size = (0, 0);
                self.shared.frames.send_replace(None);
                self.set_state(StreamState::Idle, None);
            }
            Cmd::Shutdown => {}
        }
    }

    fn on_attach(&mut self, spec: Spec) {
        let same_target = self.spec.as_ref().is_some_and(|s| s.target == spec.target);
        self.spec = Some(spec);
        if same_target && (self.running.is_some() || self.state == StreamState::Error) {
            // Only the display name (or nothing) changed; keep streaming.
            self.publish();
            return;
        }
        self.stop_run();
        self.attempt = 0;
        self.set_state(StreamState::Idle, None);
        if !self.viewers.is_empty() {
            self.start_run(false);
        }
    }

    fn on_page(&mut self, viewer: u64, msg: PageMsg) {
        match msg {
            PageMsg::View { w, h, dpr } => {
                let Some(view) = View::new(w, h, dpr) else {
                    return;
                };
                if let Some(slot) = self.viewers.get_mut(&viewer) {
                    *slot = Some(view);
                }
                if self.spec.is_some() && self.running.is_none() && self.first_view_at.is_some() {
                    self.start_run(false);
                } else if self
                    .running
                    .as_ref()
                    .is_some_and(|r| needs_restart(r.long_px, self.want_long()))
                {
                    self.restart_at = Some(Instant::now() + RESTART_DEBOUNCE);
                }
            }
            PageMsg::Ping { .. } => {}
            PageMsg::Button {
                name: Button::Screenshot,
            } => self.screenshot(),
            PageMsg::Button {
                name: Button::Shutdown,
            } => {
                self.hub.emit(Event::Shutdown {
                    id: self.id.clone(),
                });
                let _ = self
                    .shared
                    .notices
                    .send(notice_json(NoticeKind::Ok, "正在关机…"));
            }
            msg => {
                if let Some(input) = self.translate(viewer, msg) {
                    if let Some(run) = &self.running {
                        let _ = run.run.input.send(input);
                    }
                }
            }
        }
    }

    fn translate(&self, viewer: u64, msg: PageMsg) -> Option<Input> {
        match msg {
            PageMsg::Touch { a, x, y } => Some(Input::Touch { phase: a, x, y }),
            PageMsg::Scroll { x, y, dx, dy } => {
                let view = self.viewers.get(&viewer).copied().flatten()?;
                Some(Input::Scroll {
                    x,
                    y,
                    dx: (dx / view.w).clamp(-0.5, 0.5),
                    dy: (dy / view.h).clamp(-0.5, 0.5),
                })
            }
            PageMsg::Key {
                a,
                key,
                code,
                text,
                mods,
            } => Some(Input::Key {
                phase: a,
                key,
                code,
                text,
                mods,
            }),
            PageMsg::Text { text } => Some(Input::Text(text)),
            PageMsg::Button { name } => Some(Input::Button(name)),
            PageMsg::View { .. } | PageMsg::Ping { .. } => None,
        }
    }

    fn screenshot(&self) {
        let Some(spec) = self.spec.clone() else {
            return;
        };
        let hub = Arc::clone(&self.hub);
        let notices = self.shared.notices.clone();
        let id = self.id.clone();
        let dir = lock(&hub.shot_dir).clone();
        let path = shot::next_path(&dir, &spec.name);
        tokio::spawn(async move {
            let result = save_screenshot(&hub, &spec, &dir, &path).await;
            match result {
                Ok(()) => {
                    let shown = path
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_default();
                    hub.emit(Event::Screenshot {
                        id,
                        path: Some(path.to_string_lossy().into_owned()),
                        error: None,
                    });
                    let _ =
                        notices.send(notice_json(NoticeKind::Ok, &format!("截图已保存:{shown}")));
                }
                Err(msg) => {
                    hub.emit(Event::log(LogLevel::Warn, format!("{id}: 截图失败: {msg}")));
                    hub.emit(Event::Screenshot {
                        id,
                        path: None,
                        error: Some(msg.clone()),
                    });
                    let _ =
                        notices.send(notice_json(NoticeKind::Error, &format!("截图失败:{msg}")));
                }
            }
        });
    }
}

async fn save_screenshot(
    hub: &Hub,
    spec: &Spec,
    dir: &std::path::Path,
    path: &std::path::Path,
) -> Result<(), String> {
    tokio::fs::create_dir_all(dir)
        .await
        .map_err(|e| format!("无法创建截图目录 {}: {e}", dir.display()))?;
    match &spec.target {
        Target::Android {
            port,
            token,
            serial,
        } => {
            android::screenshot(
                *port,
                token.as_deref(),
                serial.as_deref(),
                hub.cfg.adb.as_deref(),
                path,
            )
            .await
        }
        Target::Ios { udid } => {
            let axe = hub.axe_path().ok_or_else(|| ios::MISSING_AXE.to_string())?;
            ios::screenshot(&axe, udid, path).await
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Target;

    fn hub() -> (Arc<Hub>, mpsc::UnboundedReceiver<Event>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let cfg = Config {
            port: 0,
            token: "t".into(),
            adb: None,
            axe: Some(PathBuf::from("/nonexistent/axe")),
        };
        (Hub::new(cfg, tx), rx)
    }

    async fn wait_for_state(sub: &mut Subscription, want: PageState) -> Meta {
        let fut = async {
            loop {
                let m = sub.meta().borrow_and_update().clone();
                if m.state == want {
                    return m;
                }
                if sub.meta().changed().await.is_err() {
                    return sub.meta().borrow().clone();
                }
            }
        };
        tokio::time::timeout(Duration::from_secs(15), fut)
            .await
            .unwrap()
    }

    #[test]
    fn backoff_grows_then_caps() {
        assert_eq!(backoff(0), Duration::from_secs(1));
        assert_eq!(backoff(2), Duration::from_secs(3));
        assert_eq!(backoff(50), Duration::from_secs(5));
    }

    #[tokio::test]
    async fn unknown_device_reads_as_off_and_follows_attach() {
        let (hub, mut events) = hub();
        let mut sub = hub.subscribe("android:x");
        assert_eq!(sub.meta().borrow().state, PageState::Off);
        hub.attach(
            "android:x".into(),
            Spec {
                name: "X".into(),
                target: Target::Android {
                    port: 1,
                    token: None,
                    serial: None,
                },
            },
        );
        // Nothing listens on port 1: the page sees the device, then a readable error.
        let m = wait_for_state(&mut sub, PageState::Error).await;
        assert_eq!(m.name, "X");
        assert!(m.error.unwrap_or_default().contains("无法连接"));
        // The host is told about the failure too.
        let mut saw_error = false;
        while let Ok(ev) = events.try_recv() {
            if matches!(
                ev,
                Event::Screen {
                    state: StreamState::Error,
                    ..
                }
            ) {
                saw_error = true;
            }
        }
        assert!(saw_error);
        hub.detach("android:x");
        let m = wait_for_state(&mut sub, PageState::Off).await;
        assert_eq!(m.state, PageState::Off);
        hub.shutdown();
    }

    #[tokio::test]
    async fn missing_axe_is_reported_without_retrying() {
        let (hub, _events) = hub();
        hub.attach(
            "ios:U".into(),
            Spec {
                name: "iPhone".into(),
                target: Target::Ios { udid: "U".into() },
            },
        );
        let mut sub = hub.subscribe("ios:U");
        let m = wait_for_state(&mut sub, PageState::Error).await;
        assert_eq!(m.error.as_deref(), Some(ios::MISSING_AXE));
        hub.shutdown();
    }

    #[tokio::test]
    async fn entries_are_dropped_when_unattached_and_unwatched() {
        let (hub, _events) = hub();
        let sub = hub.subscribe("android:ghost");
        assert_eq!(lock(&hub.devices).len(), 1);
        drop(sub);
        assert_eq!(lock(&hub.devices).len(), 0);
        hub.attach(
            "android:kept".into(),
            Spec {
                name: "K".into(),
                target: Target::Android {
                    port: 1,
                    token: None,
                    serial: None,
                },
            },
        );
        drop(hub.subscribe("android:kept"));
        assert_eq!(lock(&hub.devices).len(), 1);
        hub.detach("android:kept");
        assert_eq!(lock(&hub.devices).len(), 0);
        hub.shutdown();
    }
}
