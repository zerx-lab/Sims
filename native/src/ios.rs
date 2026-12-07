//! iOS backend: frames from `axe stream-video --format bgra`, input through one `axe serve` per device.
//!
//! AXe's own JPEG output manages about 7 fps whatever the scale, while its BGRA output keeps up with
//! 30 fps, so frames arrive as raw pixels and are encoded here, latest-wins, on the blocking pool.
//!
//! Pointer input uses AXe's *selected* input mode: `touch --down` returns a contact token that later
//! `touch --down --contact-token T` (move) and `touch --up --contact-token T` calls reuse, so a drag is
//! forwarded live (about 3 ms per move). If that mode is unavailable the worker falls back to
//! `tap` / `swipe` computed when the pointer is released. AXe coordinates are points in the current
//! orientation.

use crate::backend::{coalesce, AbortOnDrop, BackendEvent, Ctx, Input, Run};
use crate::frame::{encode_jpeg, Latest, Pixels};
use crate::geometry::{scale_for, unit, Scroller, Step};
use crate::protocol::{Button, KeyPhase, LogLevel, NoticeKind, TouchPhase};
use serde::Deserialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{mpsc, watch};

const FPS: &str = "30";
const JPEG_QUALITY: u8 = 80;
/// Frame widths are kept a multiple of this many pixels. AXe pads BGRA rows (64-byte alignment
/// observed), so such a width carries no padding under any row alignment up to 256 bytes.
const WIDTH_STEP: u32 = 64;
/// How often the input worker re-reads the screen to notice rotations made outside the page.
const DISPLAYS_POLL: Duration = Duration::from_secs(2);
/// How long an ended stream waits for a changed screen before it reports a failure.
const RESTART_WAIT: Duration = Duration::from_secs(3);
const SCROLL_REST: Duration = Duration::from_millis(120);
const READY_TIMEOUT: Duration = Duration::from_secs(20);
const DISPLAYS_WAIT: Duration = Duration::from_secs(10);
/// A pointer that moves less than this many points between down and up is a tap (fallback mode).
const TAP_SLOP_POINTS: f64 = 10.0;

pub const MISSING_AXE: &str = "未安装 AXe";

/// The active screen as `axe displays` reports it; sizes are points of the current orientation.
#[derive(Debug, Clone, PartialEq)]
pub struct Displays {
    pub w: f64,
    pub h: f64,
    pub scale: f64,
    pub id: i64,
    pub uuid: String,
}

impl Displays {
    fn from_result(result: &Value) -> Option<Displays> {
        let s = result.get("activeScreen")?;
        let d = Displays {
            w: s.get("width")?.as_f64()?,
            h: s.get("height")?.as_f64()?,
            scale: s.get("scale").and_then(Value::as_f64).unwrap_or(1.0),
            id: s.get("id")?.as_i64()?,
            uuid: s.get("uuid")?.as_str()?.to_string(),
        };
        (d.w > 0.0 && d.h > 0.0).then_some(d)
    }

    /// Pixel size of the current orientation.
    fn pixels(&self) -> (u32, u32) {
        let s = self.scale.max(1.0);
        ((self.w * s).round() as u32, (self.h * s).round() as u32)
    }
}

/// Exact size of the BGRA frames AXe streams for one `--scale` argument.
#[derive(Debug, Clone, PartialEq)]
struct Layout {
    scale: String,
    w: u32,
    h: u32,
}

impl Layout {
    fn bytes(&self) -> usize {
        self.w as usize * self.h as usize * 4
    }
}

/// The BGRA stream has no framing, so the frame size must be known exactly. AXe sizes each edge as
/// `floor(pixels * scale)` and pads rows; this picks a scale whose width is a multiple of
/// [`WIDTH_STEP`] (no padding) with both products well clear of an integer, so floating-point
/// rounding inside AXe cannot change either edge. Prefers the largest width within `long_px`.
fn layout(d: &Displays, long_px: u32) -> Option<Layout> {
    let (pw, ph) = d.pixels();
    if pw < WIDTH_STEP || ph == 0 {
        return None;
    }
    let fit = (f64::from(pw) * scale_for(long_px, pw.max(ph))) as u32 / WIDTH_STEP;
    let max = pw / WIDTH_STEP;
    // Within the target first (largest to smallest), then larger ones if none of those works.
    let steps = (1..=fit.min(max)).rev().chain(fit.saturating_add(1)..=max);
    steps.map(|k| k * WIDTH_STEP).find_map(|w| {
        let scale = if w == pw {
            "1".to_string()
        } else {
            format!("{:.9}", (f64::from(w) + 0.5) / f64::from(pw))
        };
        // Check against the value AXe will parse, not the one that was printed.
        let s: f64 = scale.parse().ok()?;
        if !(0.1..=1.0).contains(&s) {
            return None;
        }
        let (ew, eh) = (f64::from(pw) * s, f64::from(ph) * s);
        let clear = |v: f64| (0.02..=0.98).contains(&v.fract()) || s == 1.0;
        (ew.floor() as u32 == w && clear(ew) && clear(eh)).then(|| Layout {
            scale,
            w,
            h: eh.floor() as u32,
        })
    })
}

// ---------------------------------------------------------------------------------------------
// Command lines for `axe serve` (pure)
// ---------------------------------------------------------------------------------------------

/// Single-quotes `s` the way `axe serve` parses its lines (shell style).
pub fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn point(v: f64) -> String {
    format!("{v:.1}")
}

fn selected(d: &Displays) -> String {
    format!(
        "--input-mode selected --screen-id {} --screen-uuid {}",
        d.id, d.uuid
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Contact {
    Down,
    Move,
    Up,
}

fn touch_line(d: &Displays, kind: Contact, x: f64, y: f64, token: Option<&str>) -> String {
    let flag = if kind == Contact::Up {
        "--up"
    } else {
        "--down"
    };
    let mut line = format!(
        "touch -x {} -y {} {flag} {}",
        point(x),
        point(y),
        selected(d)
    );
    if let (Contact::Move | Contact::Up, Some(t)) = (kind, token) {
        line.push_str(" --contact-token ");
        line.push_str(t);
    }
    line
}

fn type_line(text: &str) -> String {
    format!("type -- {}", quote(text))
}

fn key_line(hid: u8, mods: &[u8]) -> String {
    if mods.is_empty() {
        format!("key {hid}")
    } else {
        let list: Vec<String> = mods.iter().map(u8::to_string).collect();
        format!("key-combo --modifiers {} --key {hid}", list.join(","))
    }
}

/// HID usage (keyboard page) for a DOM `KeyboardEvent.code`.
pub fn hid_for_code(code: &str) -> Option<u8> {
    if let Some(letter) = code.strip_prefix("Key") {
        let mut chars = letter.chars();
        return match (chars.next(), chars.next()) {
            (Some(c @ 'A'..='Z'), None) => Some(4 + (c as u8 - b'A')),
            _ => None,
        };
    }
    if let Some(digit) = code.strip_prefix("Digit") {
        let mut chars = digit.chars();
        return match (chars.next(), chars.next()) {
            (Some('0'), None) => Some(39),
            (Some(c @ '1'..='9'), None) => Some(30 + (c as u8 - b'1')),
            _ => None,
        };
    }
    if let Some(n) = code.strip_prefix('F').and_then(|n| n.parse::<u8>().ok()) {
        return (1..=12).contains(&n).then_some(57 + n);
    }
    if let Some(n) = code.strip_prefix("Numpad") {
        let mut chars = n.chars();
        if let (Some(c @ '1'..='9'), None) = (chars.next(), chars.next()) {
            return Some(89 + (c as u8 - b'1'));
        }
        return match n {
            "0" => Some(98),
            "Decimal" => Some(99),
            "Enter" => Some(88),
            "Add" => Some(87),
            "Subtract" => Some(86),
            "Multiply" => Some(85),
            "Divide" => Some(84),
            _ => None,
        };
    }
    Some(match code {
        "Enter" => 40,
        "Escape" => 41,
        "Backspace" => 42,
        "Tab" => 43,
        "Space" => 44,
        "Minus" => 45,
        "Equal" => 46,
        "BracketLeft" => 47,
        "BracketRight" => 48,
        "Backslash" => 49,
        "Semicolon" => 51,
        "Quote" => 52,
        "Backquote" => 53,
        "Comma" => 54,
        "Period" => 55,
        "Slash" => 56,
        "CapsLock" => 57,
        "Insert" => 73,
        "Home" => 74,
        "PageUp" => 75,
        "Delete" => 76,
        "End" => 77,
        "PageDown" => 78,
        "ArrowRight" => 79,
        "ArrowLeft" => 80,
        "ArrowDown" => 81,
        "ArrowUp" => 82,
        "IntlBackslash" => 100,
        "ContextMenu" => 101,
        _ => return None,
    })
}

/// HID modifier usages for the DOM modifier names of a key event, in press order.
fn modifier_hids(mods: &[String]) -> Vec<u8> {
    let has = |names: &[&str]| mods.iter().any(|m| names.contains(&m.as_str()));
    [
        (has(&["ctrl", "control"]), 224u8),
        (has(&["shift"]), 225),
        (has(&["alt", "option"]), 226),
        (has(&["meta", "cmd", "command"]), 227),
    ]
    .into_iter()
    .filter_map(|(on, hid)| on.then_some(hid))
    .collect()
}

fn is_printable_char(s: &str) -> bool {
    let mut chars = s.chars();
    matches!((chars.next(), chars.next()), (Some(c), None) if (' '..='~').contains(&c))
}

/// Lines that perform one key press; empty when the key has no HID mapping.
fn key_press_lines(key: &str, code: &str, text: &str, mods: &[String]) -> Vec<String> {
    let mods_hid = modifier_hids(mods);
    let chord = mods_hid.iter().any(|m| matches!(*m, 224 | 226 | 227));
    let typed = if text.is_empty() { key } else { text };
    if !chord && is_printable_char(typed) {
        return vec![type_line(typed)];
    }
    match hid_for_code(code) {
        Some(hid) => vec![key_line(hid, &mods_hid)],
        None => Vec::new(),
    }
}

#[derive(Debug, PartialEq, Eq)]
enum TextPart {
    Chars(String),
    Return,
    Tab,
}

/// Typeable runs plus Return/Tab keys; `None` when any other character needs the pasteboard.
fn plan_text(text: &str) -> Option<Vec<TextPart>> {
    let mut parts = Vec::new();
    let mut run = String::new();
    for c in text.replace("\r\n", "\n").replace('\r', "\n").chars() {
        match c {
            '\n' | '\t' => {
                if !run.is_empty() {
                    parts.push(TextPart::Chars(std::mem::take(&mut run)));
                }
                parts.push(if c == '\n' {
                    TextPart::Return
                } else {
                    TextPart::Tab
                });
            }
            ' '..='~' => run.push(c),
            _ => return None,
        }
    }
    if !run.is_empty() {
        parts.push(TextPart::Chars(run));
    }
    Some(parts)
}

// ---------------------------------------------------------------------------------------------
// Replies
// ---------------------------------------------------------------------------------------------

#[derive(Deserialize)]
struct Reply {
    #[serde(rename = "didError", default)]
    did_error: bool,
    error: Option<ReplyError>,
    data: Option<Value>,
}

#[derive(Deserialize)]
struct ReplyError {
    message: String,
}

/// `Ok(result)` for a successful command, `Err(message)` for AXe's error text.
fn parse_reply(line: &str) -> Result<Value, String> {
    let reply: Reply =
        serde_json::from_str(line).map_err(|e| format!("AXe 返回了无法解析的内容: {e}"))?;
    if reply.did_error {
        return Err(reply
            .error
            .map(|e| e.message)
            .unwrap_or_else(|| "AXe 命令失败".to_string()));
    }
    Ok(reply
        .data
        .and_then(|d| d.get("result").cloned())
        .unwrap_or(Value::Null))
}

enum ExecError {
    /// The `axe serve` process is gone; the run must be restarted.
    Dead(String),
    /// AXe rejected this one command.
    Failed(String),
}

impl ExecError {
    fn message(&self) -> &str {
        match self {
            ExecError::Dead(m) | ExecError::Failed(m) => m,
        }
    }
}

struct Serve {
    _child: Child,
    stdin: ChildStdin,
    out: Lines<BufReader<ChildStdout>>,
}

impl Serve {
    async fn spawn(axe: &Path, udid: &str) -> Result<Serve, String> {
        let mut child = Command::new(axe)
            .args(["serve", "--udid", udid])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| spawn_error(&e))?;
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            return Err("无法连接 AXe 输入通道".to_string());
        };
        let mut serve = Serve {
            _child: child,
            stdin,
            out: BufReader::new(stdout).lines(),
        };
        match tokio::time::timeout(READY_TIMEOUT, serve.out.next_line()).await {
            Ok(Ok(Some(line))) => parse_reply(&line).map(|_| serve),
            Ok(Ok(None)) => Err("AXe 输入通道启动后立即退出(模拟器是否已启动?)".to_string()),
            Ok(Err(e)) => Err(format!("读取 AXe 输入通道失败: {e}")),
            Err(_) => Err("AXe 输入通道启动超时".to_string()),
        }
    }

    async fn exec(&mut self, line: &str) -> Result<Value, ExecError> {
        let dead = |e: std::io::Error| ExecError::Dead(format!("AXe 输入通道已断开: {e}"));
        self.stdin.write_all(line.as_bytes()).await.map_err(dead)?;
        self.stdin.write_all(b"\n").await.map_err(dead)?;
        self.stdin.flush().await.map_err(dead)?;
        // Typing is about 6 ms a character on AXe's side.
        let limit = Duration::from_secs(15) + Duration::from_millis(12 * line.len() as u64);
        match tokio::time::timeout(limit, self.out.next_line()).await {
            Ok(Ok(Some(reply))) => parse_reply(&reply).map_err(ExecError::Failed),
            Ok(Ok(None)) => Err(ExecError::Dead("AXe 输入通道已退出".to_string())),
            Ok(Err(e)) => Err(dead(e)),
            Err(_) => Err(ExecError::Dead("AXe 响应超时".to_string())),
        }
    }
}

fn spawn_error(e: &std::io::Error) -> String {
    if e.kind() == std::io::ErrorKind::NotFound {
        MISSING_AXE.to_string()
    } else {
        format!("无法启动 AXe: {e}")
    }
}

// ---------------------------------------------------------------------------------------------
// Run
// ---------------------------------------------------------------------------------------------

/// Starts streaming and input for one simulator. `long_px` is the long edge the page can show.
pub fn start(udid: String, axe: PathBuf, long_px: u32, ctx: Ctx) -> Run {
    let (tx, rx) = mpsc::unbounded_channel();
    let (disp_tx, disp_rx) = watch::channel(None);
    let stream = tokio::spawn(stream_task(
        axe.clone(),
        udid.clone(),
        long_px,
        disp_rx,
        ctx.clone(),
    ));
    let input = tokio::spawn(input_task(axe, udid, rx, disp_tx, ctx));
    Run::new(tx, vec![stream.abort_handle(), input.abort_handle()])
}

/// Streams the screen the input worker reports, restarting whenever that screen changes.
async fn stream_task(
    axe: PathBuf,
    udid: String,
    long_px: u32,
    mut displays: watch::Receiver<Option<Displays>>,
    ctx: Ctx,
) {
    match tokio::time::timeout(DISPLAYS_WAIT, displays.wait_for(Option::is_some)).await {
        Ok(Ok(_)) => {}
        Ok(Err(_)) => return, // input worker is gone and has reported why
        Err(_) => {
            ctx.fail("无法读取模拟器屏幕信息".to_string());
            return;
        }
    }
    loop {
        let Some(d) = displays.borrow_and_update().clone() else {
            return;
        };
        let Some(layout) = layout(&d, long_px) else {
            ctx.fail(format!("无法为 {}×{} pt 的屏幕选择画面尺寸", d.w, d.h));
            return;
        };
        tokio::select! {
            msg = stream_frames(&axe, &udid, &d, &layout, &ctx) => {
                // AXe stops when the screen changes; a rotation then shows up as new displays.
                match tokio::time::timeout(RESTART_WAIT, displays.changed()).await {
                    Ok(Ok(())) => {}
                    Ok(Err(_)) => return,
                    Err(_) => {
                        ctx.fail(msg);
                        return;
                    }
                }
            }
            changed = displays.changed() => {
                if changed.is_err() {
                    return;
                }
            }
        }
    }
}

/// Spare frame buffers; at most two are ever idle (one replaced unread, one back from the encoder).
type Spares = Arc<Mutex<Vec<Vec<u8>>>>;

fn recycle(spares: &Spares, buf: Vec<u8>) {
    if let Ok(mut g) = spares.lock() {
        if g.len() < 2 {
            g.push(buf);
        }
    }
}

/// Runs one AXe stream until it ends; returns why it ended.
async fn stream_frames(axe: &Path, udid: &str, d: &Displays, layout: &Layout, ctx: &Ctx) -> String {
    let spawned = Command::new(axe)
        .args([
            "stream-video",
            "--udid",
            udid,
            "--fps",
            FPS,
            "--format",
            "bgra",
            "--scale",
            &layout.scale,
            "--screen-id",
            &d.id.to_string(),
            "--screen-uuid",
            &d.uuid,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn();
    let mut child = match spawned {
        Ok(c) => c,
        Err(e) => return spawn_error(&e),
    };
    let (Some(mut stdout), Some(mut stderr)) = (child.stdout.take(), child.stderr.take()) else {
        return "无法读取 AXe 画面流".to_string();
    };
    let last_err = Arc::new(Mutex::new(String::new()));
    let sink = Arc::clone(&last_err);
    let _stderr_task = AbortOnDrop(tokio::spawn(async move {
        let mut buf = Vec::new();
        // Keep the tail only: AXe prints its diagnostics once and then goes quiet.
        let mut chunk = [0u8; 1024];
        while let Ok(n) = stderr.read(&mut chunk).await {
            if n == 0 {
                break;
            }
            buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
            if buf.len() > 4096 {
                buf.drain(..buf.len() - 2048);
            }
            if let Ok(mut g) = sink.lock() {
                *g = String::from_utf8_lossy(&buf).trim().to_string();
            }
        }
    }));

    let slot = Arc::new(Latest::<Vec<u8>>::default());
    let spares: Spares = Arc::default();
    let _encoder = AbortOnDrop(tokio::spawn(encode_loop(
        Arc::clone(&slot),
        Arc::clone(&spares),
        (layout.w, layout.h),
        d.pixels(),
        ctx.clone(),
    )));
    let size = layout.bytes();
    loop {
        let spare = spares.lock().ok().and_then(|mut g| g.pop());
        let mut buf = spare.unwrap_or_else(|| vec![0; size]);
        if stdout.read_exact(&mut buf).await.is_err() {
            break;
        }
        if let Some(stale) = slot.put(buf) {
            recycle(&spares, stale);
        }
    }
    let _ = child.start_kill();
    let tail = last_err.lock().map(|g| g.clone()).unwrap_or_default();
    let tail = tail.lines().last().unwrap_or_default().trim().to_string();
    if tail.is_empty() {
        "AXe 画面流已结束(模拟器是否已关闭?)".to_string()
    } else {
        format!("AXe 画面流已结束: {tail}")
    }
}

/// Encodes the newest BGRA frame of size `frame`; reports `device` pixels once frames flow.
async fn encode_loop(
    slot: Arc<Latest<Vec<u8>>>,
    spares: Spares,
    frame: (u32, u32),
    device: (u32, u32),
    ctx: Ctx,
) {
    let mut live = false;
    loop {
        let buf = slot.take().await;
        let done = tokio::task::spawn_blocking(move || {
            let jpeg = encode_jpeg(&buf, frame.0, frame.1, Pixels::Bgra, JPEG_QUALITY);
            (jpeg, buf)
        })
        .await;
        match done {
            Ok((jpeg, buf)) => {
                recycle(&spares, buf);
                match jpeg {
                    Ok(bytes) => {
                        ctx.frame(bytes);
                        if !live {
                            live = true;
                            ctx.emit(BackendEvent::Live {
                                w: device.0,
                                h: device.1,
                            });
                        }
                    }
                    Err(e) => ctx.log(LogLevel::Warn, format!("JPEG 编码失败: {e}")),
                }
            }
            Err(e) => ctx.log(LogLevel::Warn, format!("JPEG 编码任务异常: {e}")),
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Input worker
// ---------------------------------------------------------------------------------------------

/// Fallback-mode drag: when it started, where it started, where it is now.
type Drag = (Instant, (f64, f64), (f64, f64));

struct Worker {
    serve: Serve,
    axe: PathBuf,
    udid: String,
    ctx: Ctx,
    displays: Option<Displays>,
    disp_tx: watch::Sender<Option<Displays>>,
    /// `false` once the selected input mode proved unusable.
    selective: bool,
    token: Option<String>,
    /// Where and when the pointer went down, and where it is now (fallback mode only).
    drag: Option<Drag>,
    scroller: Scroller,
}

async fn input_task(
    axe: PathBuf,
    udid: String,
    mut rx: mpsc::UnboundedReceiver<Input>,
    disp_tx: watch::Sender<Option<Displays>>,
    ctx: Ctx,
) {
    let serve = match Serve::spawn(&axe, &udid).await {
        Ok(s) => s,
        Err(msg) => {
            ctx.fail(msg);
            return;
        }
    };
    let mut w = Worker {
        serve,
        axe,
        udid,
        ctx,
        displays: None,
        disp_tx,
        selective: true,
        token: None,
        drag: None,
        scroller: Scroller::default(),
    };
    if let Err(e) = w.refresh_displays(5).await {
        w.ctx.fail(e.message().to_string());
        return;
    }
    let mut poll = tokio::time::interval(DISPLAYS_POLL);
    poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    poll.reset();
    loop {
        let first = tokio::select! {
            msg = rx.recv() => msg,
            _ = poll.tick() => {
                // Rotations made in Simulator itself; the stream restarts on a changed screen.
                if let Err(ExecError::Dead(msg)) = w.refresh_displays(1).await {
                    w.ctx.fail(msg);
                    return;
                }
                continue;
            }
            () = tokio::time::sleep(SCROLL_REST), if w.scroller.is_active() => {
                if let Some(step) = w.scroller.finish() {
                    if let Err(e) = w.step(step).await {
                        w.report(e.message());
                    }
                }
                continue;
            }
        };
        let Some(first) = first else { return };
        let mut batch = vec![first];
        while let Ok(more) = rx.try_recv() {
            batch.push(more);
        }
        for input in coalesce(batch) {
            match w.handle(input).await {
                Ok(()) => {}
                Err(ExecError::Failed(msg)) => w.report(&msg),
                Err(ExecError::Dead(msg)) => {
                    w.ctx.fail(msg);
                    return;
                }
            }
        }
    }
}

impl Worker {
    fn report(&self, msg: &str) {
        self.ctx.log(LogLevel::Warn, format!("iOS 输入失败: {msg}"));
    }

    fn notice_error(&self, msg: &str) {
        self.ctx.notice(NoticeKind::Error, msg);
    }

    /// Reads the active screen; a freshly booted simulator reports an inconsistent layout for a moment.
    async fn refresh_displays(&mut self, attempts: u32) -> Result<(), ExecError> {
        let mut last = String::new();
        for attempt in 0..attempts {
            if attempt > 0 {
                tokio::time::sleep(Duration::from_millis(400)).await;
            }
            match self.serve.exec("displays").await {
                Ok(result) => match Displays::from_result(&result) {
                    Some(d) => {
                        if self.displays.as_ref() != Some(&d) {
                            self.disp_tx.send_replace(Some(d.clone()));
                            self.displays = Some(d);
                        }
                        return Ok(());
                    }
                    None => last = "无法解析模拟器屏幕信息".to_string(),
                },
                Err(ExecError::Failed(msg)) => last = msg,
                Err(dead) => return Err(dead),
            }
        }
        Err(ExecError::Failed(last))
    }

    async fn handle(&mut self, input: Input) -> Result<(), ExecError> {
        if !matches!(input, Input::Scroll { .. }) {
            if let Some(step) = self.scroller.finish() {
                self.step(step).await?;
            }
        }
        match input {
            Input::Touch { phase, x, y } => self.pointer(phase, x, y).await,
            Input::Scroll { x, y, dx, dy } => self.scroll(x, y, dx, dy).await,
            Input::Key {
                phase: KeyPhase::Down,
                key,
                code,
                text,
                mods,
            } => {
                for line in key_press_lines(&key, &code, &text, &mods) {
                    self.serve.exec(&line).await?;
                }
                Ok(())
            }
            Input::Key { .. } => Ok(()),
            Input::Text(text) => self.paste(&text).await,
            Input::Button(button) => self.button(button).await,
        }
    }

    /// Display points for a normalized page position.
    async fn point(&mut self, x: f64, y: f64) -> Result<Option<(Displays, f64, f64)>, ExecError> {
        let (Some(u), Some(v)) = (unit(x), unit(y)) else {
            return Ok(None);
        };
        if self.displays.is_none() {
            self.refresh_displays(2).await?;
        }
        Ok(self.displays.clone().map(|d| {
            let (px, py) = (u * d.w, v * d.h);
            (d, px, py)
        }))
    }

    async fn pointer(&mut self, phase: TouchPhase, x: f64, y: f64) -> Result<(), ExecError> {
        let Some((d, px, py)) = self.point(x, y).await? else {
            return Ok(());
        };
        if self.selective {
            self.selected_pointer(&d, phase, px, py).await
        } else {
            self.legacy_pointer(phase, px, py).await
        }
    }

    async fn selected_pointer(
        &mut self,
        d: &Displays,
        phase: TouchPhase,
        px: f64,
        py: f64,
    ) -> Result<(), ExecError> {
        match phase {
            TouchPhase::Down => {
                if self.token.take().is_some() {
                    // A contact that never lifted (lost pointer-up): drop it before starting a new one.
                    let _ = self
                        .serve
                        .exec(&touch_line(d, Contact::Up, px, py, None))
                        .await;
                }
                match self
                    .serve
                    .exec(&touch_line(d, Contact::Down, px, py, None))
                    .await
                {
                    Ok(result) => {
                        self.token = result
                            .get("token")
                            .and_then(Value::as_str)
                            .map(String::from);
                        if self.token.is_none() {
                            self.selective = false;
                            self.ctx
                                .log(LogLevel::Info, "AXe 未返回触点令牌,改用 tap/swipe 输入");
                            return self.legacy_pointer(TouchPhase::Down, px, py).await;
                        }
                        Ok(())
                    }
                    Err(ExecError::Failed(msg)) => {
                        self.selective = false;
                        self.ctx.log(
                            LogLevel::Info,
                            format!("AXe 选定输入模式不可用({msg}),改用 tap/swipe 输入"),
                        );
                        self.legacy_pointer(TouchPhase::Down, px, py).await
                    }
                    Err(dead) => Err(dead),
                }
            }
            TouchPhase::Move => {
                if let Some(t) = self.token.clone() {
                    self.serve
                        .exec(&touch_line(d, Contact::Move, px, py, Some(&t)))
                        .await?;
                }
                Ok(())
            }
            TouchPhase::Up | TouchPhase::Cancel => {
                if let Some(t) = self.token.take() {
                    self.serve
                        .exec(&touch_line(d, Contact::Up, px, py, Some(&t)))
                        .await?;
                }
                Ok(())
            }
        }
    }

    /// Fallback: remember the gesture and send one `tap` or `swipe` when the pointer is released.
    async fn legacy_pointer(
        &mut self,
        phase: TouchPhase,
        px: f64,
        py: f64,
    ) -> Result<(), ExecError> {
        match phase {
            TouchPhase::Down => {
                self.drag = Some((Instant::now(), (px, py), (px, py)));
                Ok(())
            }
            TouchPhase::Move => {
                if let Some((_, _, now)) = self.drag.as_mut() {
                    *now = (px, py);
                }
                Ok(())
            }
            TouchPhase::Up => {
                let Some((t0, from, _)) = self.drag.take() else {
                    return Ok(());
                };
                let moved = ((px - from.0).powi(2) + (py - from.1).powi(2)).sqrt();
                let held = t0.elapsed().as_secs_f64();
                let line = if moved < TAP_SLOP_POINTS {
                    if held > 0.5 {
                        format!(
                            "tap -x {} -y {} --hold {:.2}",
                            point(from.0),
                            point(from.1),
                            held.min(10.0)
                        )
                    } else {
                        format!("tap -x {} -y {}", point(from.0), point(from.1))
                    }
                } else {
                    format!(
                        "swipe --start-x {} --start-y {} --end-x {} --end-y {} --duration {:.2}",
                        point(from.0),
                        point(from.1),
                        point(px),
                        point(py),
                        held.clamp(0.1, 1.5)
                    )
                };
                self.serve.exec(&line).await.map(|_| ())
            }
            TouchPhase::Cancel => {
                self.drag = None;
                Ok(())
            }
        }
    }

    async fn scroll(&mut self, x: f64, y: f64, dx: f64, dy: f64) -> Result<(), ExecError> {
        if !self.scroller.is_active() && (self.token.is_some() || self.drag.is_some()) {
            return Ok(()); // a real drag is in progress
        }
        let (Some(u), Some(v)) = (unit(x), unit(y)) else {
            return Ok(());
        };
        if !self.selective {
            // No live contact: turn each wheel burst into one swipe.
            let Some((d, px, py)) = self.point(u, v).await? else {
                return Ok(());
            };
            let (ex, ey) = (
                (px - dx * d.w).clamp(1.0, d.w - 1.0),
                (py - dy * d.h).clamp(1.0, d.h - 1.0),
            );
            let line = format!(
                "swipe --start-x {} --start-y {} --end-x {} --end-y {} --duration 0.25",
                point(px),
                point(py),
                point(ex),
                point(ey)
            );
            return self.serve.exec(&line).await.map(|_| ());
        }
        let mut steps = Vec::new();
        self.scroller.wheel(u, v, dx, dy, &mut steps);
        for s in steps {
            self.step(s).await?;
        }
        Ok(())
    }

    async fn step(&mut self, step: Step) -> Result<(), ExecError> {
        let (phase, x, y) = match step {
            Step::Down(x, y) => (TouchPhase::Down, x, y),
            Step::Move(x, y) => (TouchPhase::Move, x, y),
            Step::Up(x, y) => (TouchPhase::Up, x, y),
        };
        self.pointer(phase, x, y).await
    }

    async fn button(&mut self, button: Button) -> Result<(), ExecError> {
        match button {
            Button::Home => self.serve.exec("button home").await.map(|_| ()),
            Button::Lock | Button::Power => self.serve.exec("button lock").await.map(|_| ()),
            Button::Rotate => match self.serve.exec("rotate left").await {
                Ok(_) => self.refresh_displays(3).await,
                Err(ExecError::Failed(_)) => {
                    self.notice_error("此模拟器不支持旋转(AXe 仅支持 iPhone Duo 和真机)");
                    Ok(())
                }
                Err(dead) => Err(dead),
            },
            // Not buttons on an iPhone, or handled elsewhere (screenshots, shutdown).
            Button::Back
            | Button::Recents
            | Button::VolumeUp
            | Button::VolumeDown
            | Button::Screenshot
            | Button::Shutdown => Ok(()),
        }
    }

    async fn paste(&mut self, text: &str) -> Result<(), ExecError> {
        match plan_text(text) {
            Some(parts) => {
                for part in parts {
                    let line = match part {
                        TextPart::Chars(s) => type_line(&s),
                        TextPart::Return => key_line(40, &[]),
                        TextPart::Tab => key_line(43, &[]),
                    };
                    self.serve.exec(&line).await?;
                }
                Ok(())
            }
            None => {
                if let Err(msg) = self.copy_to_pasteboard(text).await {
                    self.notice_error(&msg);
                    return Ok(());
                }
                // Cmd+V; iOS may ask the user to allow the paste.
                self.serve.exec(&key_line(25, &[227])).await.map(|_| ())
            }
        }
    }

    async fn copy_to_pasteboard(&self, text: &str) -> Result<(), String> {
        let mut child = Command::new(&self.axe)
            .args(["clipboard", "copy", "--stdin", "--udid", &self.udid])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| spawn_error(&e))?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(text.as_bytes())
                .await
                .map_err(|e| format!("无法写入剪贴板: {e}"))?;
        }
        let status = tokio::time::timeout(Duration::from_secs(10), child.wait())
            .await
            .map_err(|_| "复制到模拟器剪贴板超时".to_string())?
            .map_err(|e| e.to_string())?;
        if status.success() {
            Ok(())
        } else {
            Err("无法复制到模拟器剪贴板".to_string())
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Screenshot
// ---------------------------------------------------------------------------------------------

pub async fn screenshot(axe: &Path, udid: &str, path: &Path) -> Result<(), String> {
    let out = Command::new(axe)
        .args(["screenshot", "--udid", udid, "--output"])
        .arg(path)
        .stdin(Stdio::null())
        .kill_on_drop(true)
        .output()
        .await
        .map_err(|e| spawn_error(&e))?;
    if out.status.success() && path.exists() {
        return Ok(());
    }
    let err = String::from_utf8_lossy(&out.stderr);
    let msg = err
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .unwrap_or("截图失败");
    Err(msg.trim().trim_start_matches("Error: ").to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn disp() -> Displays {
        Displays {
            w: 402.0,
            h: 874.0,
            scale: 3.0,
            id: 1,
            uuid: "UU-ID".into(),
        }
    }

    #[test]
    fn quoting_survives_apostrophes_and_symbols() {
        assert_eq!(quote("a b"), "'a b'");
        assert_eq!(quote("it's"), "'it'\\''s'");
        assert_eq!(type_line("-x y"), "type -- '-x y'");
        assert_eq!(quote("a;b|c$d\"e\\f"), "'a;b|c$d\"e\\f'");
    }

    #[test]
    fn touch_lines_carry_the_contact_token() {
        let d = disp();
        assert_eq!(
            touch_line(&d, Contact::Down, 200.04, 400.0, None),
            "touch -x 200.0 -y 400.0 --down --input-mode selected --screen-id 1 --screen-uuid UU-ID"
        );
        assert!(touch_line(&d, Contact::Move, 1.0, 2.0, Some("T1")).ends_with("--contact-token T1"));
        let up = touch_line(&d, Contact::Up, 1.0, 2.0, Some("T1"));
        assert!(
            up.contains("--up") && !up.contains("--down") && up.ends_with("--contact-token T1")
        );
    }

    #[test]
    fn hid_codes() {
        assert_eq!(hid_for_code("KeyA"), Some(4));
        assert_eq!(hid_for_code("KeyZ"), Some(29));
        assert_eq!(hid_for_code("Digit1"), Some(30));
        assert_eq!(hid_for_code("Digit0"), Some(39));
        assert_eq!(hid_for_code("Enter"), Some(40));
        assert_eq!(hid_for_code("Backspace"), Some(42));
        assert_eq!(hid_for_code("F1"), Some(58));
        assert_eq!(hid_for_code("F12"), Some(69));
        assert_eq!(hid_for_code("F13"), None);
        assert_eq!(hid_for_code("ArrowUp"), Some(82));
        assert_eq!(hid_for_code("Numpad1"), Some(89));
        assert_eq!(hid_for_code("Numpad0"), Some(98));
        assert_eq!(hid_for_code("KeyAB"), None);
        assert_eq!(hid_for_code("Bogus"), None);
        assert_eq!(hid_for_code(""), None);
    }

    fn mods(m: &[&str]) -> Vec<String> {
        m.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn key_presses_prefer_typing_for_characters() {
        assert_eq!(
            key_press_lines("a", "KeyA", "a", &[]),
            vec!["type -- 'a'".to_string()]
        );
        assert_eq!(
            key_press_lines("A", "KeyA", "A", &mods(&["shift"])),
            vec!["type -- 'A'".to_string()]
        );
        assert_eq!(
            key_press_lines("Enter", "Enter", "", &[]),
            vec!["key 40".to_string()]
        );
        assert_eq!(
            key_press_lines("a", "KeyA", "a", &mods(&["meta"])),
            vec!["key-combo --modifiers 227 --key 4".to_string()]
        );
        assert_eq!(
            key_press_lines("Tab", "Tab", "", &mods(&["shift"])),
            vec!["key-combo --modifiers 225 --key 43".to_string()]
        );
        assert!(key_press_lines("Dead", "Quote", "", &[]).len() == 1);
        assert!(key_press_lines("Unknown", "Unknown", "", &[]).is_empty());
    }

    #[test]
    fn text_plans() {
        assert_eq!(plan_text("hi"), Some(vec![TextPart::Chars("hi".into())]));
        assert_eq!(
            plan_text("a\tb\nc"),
            Some(vec![
                TextPart::Chars("a".into()),
                TextPart::Tab,
                TextPart::Chars("b".into()),
                TextPart::Return,
                TextPart::Chars("c".into())
            ])
        );
        assert_eq!(plan_text("héllo"), None);
        assert_eq!(plan_text("日本"), None);
    }

    #[test]
    fn replies() {
        let ok = r#"{"command":"tap","data":{"result":{"outcome":"completed","token":"T"}},"didError":false}"#;
        assert_eq!(
            parse_reply(ok)
                .unwrap()
                .get("token")
                .and_then(Value::as_str),
            Some("T")
        );
        let err = r#"{"command":"rotate","data":{},"didError":true,"error":{"code":"rotationFailed","message":"nope"}}"#;
        assert_eq!(parse_reply(err), Err("nope".to_string()));
        assert!(parse_reply("garbage").is_err());
        assert_eq!(
            parse_reply(r#"{"didError":false,"data":{}}"#),
            Ok(Value::Null)
        );
    }

    #[test]
    fn displays_are_read_from_the_reply() {
        let reply = r#"{"data":{"result":{"activeScreen":{"height":874,"id":1,"orientation":"portrait","scale":3,"uuid":"U","width":402}}},"didError":false}"#;
        let result = parse_reply(reply).unwrap();
        let d = Displays::from_result(&result).unwrap();
        assert_eq!((d.w, d.h, d.scale, d.id), (402.0, 874.0, 3.0, 1));
        assert_eq!(d.pixels(), (1206, 2622));
        assert!(Displays::from_result(&Value::Null).is_none());
    }

    /// Sizes AXe 2.2 produced on an iPhone 17 (1206×2622 px) for these exact `--scale` values.
    #[test]
    fn layouts_match_what_axe_streams() {
        let d = disp();
        let l = layout(&d, 1253).unwrap();
        assert_eq!((l.scale.as_str(), l.w, l.h), ("0.478026534", 576, 1253));
        assert_eq!(l.bytes(), 2_886_912);
        let l = layout(&d, 900).unwrap();
        assert_eq!((l.w, l.h), (384, 835));
        let l = layout(&d, 5000).unwrap();
        assert_eq!((l.w, l.h), (1152, 2505));
    }

    #[test]
    fn layouts_stay_within_axe_limits() {
        let d = disp();
        // Below AXe's 0.1 minimum scale the smallest legal width wins.
        let l = layout(&d, 10).unwrap();
        assert_eq!(l.w, 128);
        for long in [100, 640, 1000, 1500, 2622, 4000] {
            let l = layout(&d, long).unwrap();
            let s: f64 = l.scale.parse().unwrap();
            assert!(
                (0.1..=1.0).contains(&s) && l.w.is_multiple_of(WIDTH_STEP),
                "{long}: {l:?}"
            );
        }
        let square = Displays {
            w: 64.0,
            h: 64.0,
            scale: 1.0,
            id: 1,
            uuid: "U".into(),
        };
        assert_eq!(layout(&square, 64).unwrap().scale, "1");
        let tiny = Displays {
            w: 20.0,
            h: 40.0,
            scale: 1.0,
            id: 1,
            uuid: "U".into(),
        };
        assert!(layout(&tiny, 100).is_none());
    }
}
