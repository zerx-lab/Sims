//! Android backend: the emulator's gRPC `EmulatorController` service.
//!
//! Frames come from `streamScreenshot` (RGB888, scaled by the emulator), are encoded to JPEG on the
//! blocking pool and published latest-wins. Input uses unary `sendTouch`/`sendKey`; touch
//! coordinates are native panel pixels, so points on a rotated skin are mapped back first.

use crate::backend::{coalesce, AbortOnDrop, BackendEvent, Ctx, Input, Run};
use crate::frame::encode_rgb_jpeg;
use crate::geometry::{displayed_to_native, oriented, to_pixel, unit, Rotation, Scroller, Step};
use crate::protocol::{Button, KeyPhase, LogLevel, TouchPhase};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, Notify};
use tonic::metadata::{Ascii, MetadataValue};
use tonic::service::interceptor::InterceptedService;
use tonic::service::Interceptor;
use tonic::transport::{Channel, Endpoint};
use tonic::{Request, Status};

#[allow(
    clippy::all,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::large_futures,
    clippy::string_slice,
    clippy::get_unwrap,
    clippy::todo,
    clippy::unimplemented,
    clippy::dbg_macro,
    clippy::exit,
    clippy::mem_forget,
    clippy::large_stack_arrays,
    clippy::enum_variant_names,
    dead_code,
    missing_docs
)]
pub mod pb {
    tonic::include_proto!("android.emulation.control");
}

use pb::emulator_controller_client::EmulatorControllerClient;

const JPEG_QUALITY: u8 = 80;
/// Raw RGB frames of a big tablet or a PNG screenshot can exceed tonic's 4 MiB default.
const MAX_MESSAGE: usize = 256 * 1024 * 1024;
/// How long a scroll gesture rests after the last wheel event before the finger lifts.
const SCROLL_REST: Duration = Duration::from_millis(120);
/// Touch tracking ids; scrolling gets its own so it cannot collide with a pointer drag.
const POINTER_ID: i32 = 0;
const SCROLL_ID: i32 = 1;

#[derive(Clone)]
pub struct Auth(Option<MetadataValue<Ascii>>);

impl Interceptor for Auth {
    fn call(&mut self, mut req: Request<()>) -> Result<Request<()>, Status> {
        if let Some(v) = &self.0 {
            req.metadata_mut().insert("authorization", v.clone());
        }
        Ok(req)
    }
}

pub type Client = EmulatorControllerClient<InterceptedService<Channel, Auth>>;

/// Lazily connected client for `127.0.0.1:<port>`; `Bearer <token>` is attached when given.
pub fn client(port: u16, token: Option<&str>) -> Result<Client, String> {
    let endpoint = Endpoint::from_shared(format!("http://127.0.0.1:{port}"))
        .map_err(|e| format!("gRPC 地址无效: {e}"))?
        .connect_timeout(Duration::from_secs(3))
        .tcp_nodelay(true);
    let auth = match token {
        Some(t) => Some(
            MetadataValue::try_from(format!("Bearer {t}"))
                .map_err(|_| "gRPC 令牌含有非法字符".to_string())?,
        ),
        None => None,
    };
    let channel = endpoint.connect_lazy();
    Ok(
        EmulatorControllerClient::with_interceptor(channel, Auth(auth))
            .max_decoding_message_size(MAX_MESSAGE)
            .max_encoding_message_size(MAX_MESSAGE),
    )
}

/// One-line Chinese description of a failed call.
pub fn describe(status: &Status) -> String {
    match status.code() {
        tonic::Code::Unavailable => "无法连接模拟器 gRPC 服务(模拟器未运行或端口已变)".to_string(),
        tonic::Code::Unauthenticated | tonic::Code::PermissionDenied => {
            "模拟器 gRPC 令牌无效(请用 -grpc-use-token 启动并重新连接)".to_string()
        }
        _ => {
            let msg = status.message();
            if msg.is_empty() {
                format!("模拟器 gRPC 错误: {:?}", status.code())
            } else {
                format!("模拟器 gRPC 错误: {msg}")
            }
        }
    }
}

/// State shared by the stream and input tasks of one run.
#[derive(Default)]
struct Shared {
    native_w: AtomicU32,
    native_h: AtomicU32,
    rotation: AtomicU32,
}

impl Shared {
    fn native(&self) -> (u32, u32) {
        (
            self.native_w.load(Ordering::Relaxed),
            self.native_h.load(Ordering::Relaxed),
        )
    }

    fn rotation(&self) -> Rotation {
        Rotation::from_proto(self.rotation.load(Ordering::Relaxed) as i32)
    }
}

struct RawFrame {
    rgb: Vec<u8>,
    w: u32,
    h: u32,
}

/// Latest-wins hand-over between the gRPC reader and the JPEG encoder.
#[derive(Default)]
struct Slot {
    frame: Mutex<Option<RawFrame>>,
    ready: Notify,
}

impl Slot {
    fn put(&self, f: RawFrame) {
        if let Ok(mut g) = self.frame.lock() {
            *g = Some(f);
        }
        self.ready.notify_one();
    }

    async fn take(&self) -> RawFrame {
        loop {
            let taken = self.frame.lock().ok().and_then(|mut g| g.take());
            if let Some(f) = taken {
                return f;
            }
            self.ready.notified().await;
        }
    }
}

/// How to reach the guest through adb (used for the paste key the emulator's own key map lacks).
#[derive(Debug, Clone)]
pub struct Adb {
    pub path: PathBuf,
    pub serial: String,
}

/// Starts streaming and input for one emulator. `long_px` bounds both edges of the requested frames.
pub fn start(
    port: u16,
    token: Option<String>,
    adb: Option<Adb>,
    long_px: u32,
    ctx: Ctx,
) -> Result<Run, String> {
    let client = client(port, token.as_deref())?;
    let shared = Arc::new(Shared::default());
    let (tx, rx) = mpsc::unbounded_channel();
    let stream = tokio::spawn(stream_task(
        client.clone(),
        long_px,
        Arc::clone(&shared),
        ctx.clone(),
    ));
    let input = tokio::spawn(input_task(client, shared, rx, adb, ctx));
    Ok(Run::new(
        tx,
        vec![stream.abort_handle(), input.abort_handle()],
    ))
}

#[allow(deprecated)]
fn native_size(status: &pb::EmulatorStatus) -> Option<(u32, u32)> {
    let find = |key: &str| -> Option<u32> {
        if let Some(v) = status.platform_config.get(key) {
            return v.trim().parse().ok();
        }
        let entries = &status.hardware_config.as_ref()?.entry;
        entries
            .iter()
            .find(|e| e.key == key)?
            .value
            .trim()
            .parse()
            .ok()
    };
    let (w, h) = (find("hw.lcd.width")?, find("hw.lcd.height")?);
    (w > 0 && h > 0).then_some((w, h))
}

async fn stream_task(mut client: Client, long_px: u32, shared: Arc<Shared>, ctx: Ctx) {
    if let Err(msg) = stream_frames(&mut client, long_px, &shared, &ctx).await {
        ctx.fail(msg);
    }
}

async fn stream_frames(
    client: &mut Client,
    long_px: u32,
    shared: &Arc<Shared>,
    ctx: &Ctx,
) -> Result<(), String> {
    let status = client
        .get_status(())
        .await
        .map_err(|s| describe(&s))?
        .into_inner();
    let (nw, nh) = native_size(&status).ok_or_else(|| "无法读取模拟器屏幕尺寸".to_string())?;
    shared.native_w.store(nw, Ordering::Relaxed);
    shared.native_h.store(nh, Ordering::Relaxed);

    let format = pb::ImageFormat {
        format: pb::image_format::ImgFormat::Rgb888 as i32,
        width: long_px,
        height: long_px,
        ..Default::default()
    };
    let mut stream = client
        .stream_screenshot(format)
        .await
        .map_err(|s| describe(&s))?
        .into_inner();

    let slot = Arc::new(Slot::default());
    let _encoder = AbortOnDrop(tokio::spawn(encode_loop(
        Arc::clone(&slot),
        Arc::clone(shared),
        ctx.clone(),
    )));
    loop {
        match stream.message().await {
            Ok(Some(img)) => {
                let Some(fmt) = img.format.as_ref() else {
                    continue;
                };
                let (w, h) = (fmt.width, fmt.height);
                let expected = (w as usize).saturating_mul(h as usize).saturating_mul(3);
                if w == 0 || h == 0 || img.image.len() != expected {
                    // Inactive display (screen off) or an unexpected layout: nothing to show.
                    continue;
                }
                let rot = fmt.rotation.as_ref().map_or(0, |r| r.rotation) as u32;
                shared.rotation.store(rot, Ordering::Relaxed);
                slot.put(RawFrame {
                    rgb: img.image,
                    w,
                    h,
                });
            }
            Ok(None) => return Err("模拟器画面流已结束".to_string()),
            Err(s) => return Err(describe(&s)),
        }
    }
}

async fn encode_loop(slot: Arc<Slot>, shared: Arc<Shared>, ctx: Ctx) {
    let mut reported = (0u32, 0u32);
    loop {
        let raw = slot.take().await;
        let (w, h) = (raw.w, raw.h);
        let jpeg = tokio::task::spawn_blocking(move || {
            encode_rgb_jpeg(&raw.rgb, raw.w, raw.h, JPEG_QUALITY)
        })
        .await;
        match jpeg {
            Ok(Ok(bytes)) => {
                ctx.frame(bytes);
                let (nw, nh) = shared.native();
                let dims = oriented(nw, nh, shared.rotation());
                // The frame aspect is authoritative if native and displayed disagree (e.g. a folded skin).
                let dims = if (dims.0 > dims.1) == (w > h) {
                    dims
                } else {
                    (dims.1, dims.0)
                };
                if dims != reported {
                    reported = dims;
                    ctx.emit(BackendEvent::Live {
                        w: dims.0,
                        h: dims.1,
                    });
                }
            }
            Ok(Err(e)) => ctx.log(LogLevel::Warn, format!("JPEG 编码失败: {e}")),
            Err(e) => ctx.log(LogLevel::Warn, format!("JPEG 编码任务异常: {e}")),
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------------------------

async fn input_task(
    mut client: Client,
    shared: Arc<Shared>,
    mut rx: mpsc::UnboundedReceiver<Input>,
    adb: Option<Adb>,
    ctx: Ctx,
) {
    let mut scroller = Scroller::default();
    loop {
        let first = if scroller.is_active() {
            tokio::select! {
                msg = rx.recv() => msg,
                () = tokio::time::sleep(SCROLL_REST) => {
                    if let Some(step) = scroller.finish() {
                        send_step(&mut client, &shared, &ctx, step).await;
                    }
                    continue;
                }
            }
        } else {
            rx.recv().await
        };
        let Some(first) = first else { return };
        let mut batch = vec![first];
        while let Ok(more) = rx.try_recv() {
            batch.push(more);
        }
        for input in coalesce(batch) {
            handle(
                &mut client,
                &shared,
                &ctx,
                adb.as_ref(),
                &mut scroller,
                input,
            )
            .await;
        }
    }
}

async fn handle(
    client: &mut Client,
    shared: &Shared,
    ctx: &Ctx,
    adb: Option<&Adb>,
    scroller: &mut Scroller,
    input: Input,
) {
    if !matches!(input, Input::Scroll { .. }) {
        if let Some(step) = scroller.finish() {
            send_step(client, shared, ctx, step).await;
        }
    }
    let result = match input {
        Input::Touch { phase, x, y } => {
            let pressure = i32::from(!matches!(phase, TouchPhase::Up | TouchPhase::Cancel));
            send_touch(client, shared, POINTER_ID, pressure, x, y).await
        }
        Input::Scroll { x, y, dx, dy } => {
            let mut steps = Vec::new();
            scroller.wheel(x, y, dx, dy, &mut steps);
            for step in steps {
                send_step(client, shared, ctx, step).await;
            }
            Ok(())
        }
        Input::Key {
            phase, key, mods, ..
        } => {
            if phase == KeyPhase::Down {
                send_keys(client, key_sequence(&key, &mods)).await
            } else {
                Ok(())
            }
        }
        Input::Text(text) => send_text(client, adb, &text).await,
        Input::Button(button) => press_button(client, shared, ctx, button).await,
    };
    if let Err(status) = result {
        ctx.log(
            LogLevel::Warn,
            format!("Android 输入失败: {}", describe(&status)),
        );
    }
}

async fn send_step(client: &mut Client, shared: &Shared, ctx: &Ctx, step: Step) {
    let result = match step {
        Step::Down(x, y) | Step::Move(x, y) => send_touch(client, shared, SCROLL_ID, 1, x, y).await,
        Step::Up(x, y) => send_touch(client, shared, SCROLL_ID, 0, x, y).await,
    };
    if let Err(status) = result {
        ctx.log(
            LogLevel::Warn,
            format!("Android 滚动失败: {}", describe(&status)),
        );
    }
}

async fn send_touch(
    client: &mut Client,
    shared: &Shared,
    id: i32,
    pressure: i32,
    x: f64,
    y: f64,
) -> Result<(), Status> {
    let (Some(u), Some(v)) = (unit(x), unit(y)) else {
        return Ok(());
    };
    let (nw, nh) = shared.native();
    if nw == 0 || nh == 0 {
        return Ok(());
    }
    let (nx, ny) = displayed_to_native(shared.rotation(), u, v);
    let touch = pb::Touch {
        x: to_pixel(nx, nw),
        y: to_pixel(ny, nh),
        identifier: id,
        pressure,
        ..Default::default()
    };
    client
        .send_touch(pb::TouchEvent {
            touches: vec![touch],
            display: 0,
        })
        .await
        .map(|_| ())
}

async fn send_keys(client: &mut Client, events: Vec<pb::KeyboardEvent>) -> Result<(), Status> {
    for event in events {
        client.send_key(event).await?;
    }
    Ok(())
}

async fn send_text(client: &mut Client, adb: Option<&Adb>, text: &str) -> Result<(), Status> {
    match plan_text(text) {
        Some(parts) => {
            for part in parts {
                match part {
                    TextPart::Chars(s) => {
                        client
                            .send_key(pb::KeyboardEvent {
                                text: s,
                                ..Default::default()
                            })
                            .await?;
                    }
                    TextPart::Enter => send_keys(client, key_sequence("Enter", &[])).await?,
                }
            }
            Ok(())
        }
        None => {
            // The emulator cannot type these characters: put the text on the guest clipboard and paste.
            client
                .set_clipboard(pb::ClipData {
                    text: text.to_string(),
                })
                .await?;
            // KEYCODE_PASTE only reaches the guest through adb; the gRPC key map has no such key and
            // its Ctrl+V does not set the Ctrl state in most text fields.
            if let Some(adb) = adb {
                if adb_paste(adb).await.is_ok() {
                    return Ok(());
                }
            }
            send_keys(client, key_sequence("v", &["ctrl".to_string()])).await
        }
    }
}

async fn adb_paste(adb: &Adb) -> Result<(), String> {
    let run = tokio::process::Command::new(&adb.path)
        .args(["-s", &adb.serial, "shell", "input", "keyevent", "279"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .status();
    match tokio::time::timeout(Duration::from_secs(5), run).await {
        Ok(Ok(status)) if status.success() => Ok(()),
        Ok(Ok(status)) => Err(format!("adb 退出码 {status}")),
        Ok(Err(e)) => Err(e.to_string()),
        Err(_) => Err("adb 超时".to_string()),
    }
}

async fn press_button(
    client: &mut Client,
    shared: &Shared,
    ctx: &Ctx,
    button: Button,
) -> Result<(), Status> {
    let key = match button {
        Button::Back => "GoBack",
        Button::Home => "GoHome",
        Button::Recents => "AppSwitch",
        Button::Power | Button::Lock => "Power",
        Button::VolumeUp => "AudioVolumeUp",
        Button::VolumeDown => "AudioVolumeDown",
        Button::Rotate => {
            let z = if shared.rotation().is_landscape() {
                0.0
            } else {
                90.0
            };
            client
                .set_physical_model(pb::PhysicalModelValue {
                    target: pb::physical_model_value::PhysicalType::Rotation as i32,
                    value: Some(pb::ParameterValue {
                        data: vec![0.0, 0.0, z],
                    }),
                    interpolation: pb::physical_model_value::Interpolation::Step as i32,
                    ..Default::default()
                })
                .await?;
            return Ok(());
        }
        // Screenshots are taken by the supervisor and shutdowns by the host, not through the
        // input channel.
        Button::Screenshot | Button::Shutdown => {
            ctx.log(LogLevel::Warn, "截图或关机请求不应到达输入通道");
            return Ok(());
        }
    };
    client
        .send_key(pb::KeyboardEvent {
            event_type: pb::keyboard_event::KeyEventType::Keypress as i32,
            key: key.to_string(),
            ..Default::default()
        })
        .await
        .map(|_| ())
}

fn is_printable(key: &str) -> bool {
    let mut chars = key.chars();
    matches!((chars.next(), chars.next()), (Some(c), None) if !c.is_control())
}

/// Keys that carry no meaning without another key: held modifiers are applied through `mods`.
fn is_ignorable_key(key: &str) -> bool {
    matches!(
        key,
        "" | "Unidentified"
            | "Dead"
            | "Process"
            | "Compose"
            | "Shift"
            | "Control"
            | "Alt"
            | "Meta"
            | "AltGraph"
            | "CapsLock"
            | "OS"
    )
}

fn key_event(event_type: pb::keyboard_event::KeyEventType, key: &str) -> pb::KeyboardEvent {
    pb::KeyboardEvent {
        event_type: event_type as i32,
        key: key.to_string(),
        ..Default::default()
    }
}

/// Events for one key press: held modifiers go down first and up last (Cmd counts as Ctrl).
fn key_sequence(key: &str, mods: &[String]) -> Vec<pb::KeyboardEvent> {
    use pb::keyboard_event::KeyEventType::{Keydown, Keypress, Keyup};
    if is_ignorable_key(key) {
        return Vec::new();
    }
    let has = |names: &[&str]| mods.iter().any(|m| names.contains(&m.as_str()));
    let ctrl = has(&["ctrl", "control", "meta", "cmd", "command"]);
    let alt = has(&["alt", "option"]);
    // Shift is already part of a printable key's value ("A"); only other keys need it held.
    let shift = has(&["shift"]) && (!is_printable(key) || ctrl || alt);
    let held: Vec<&str> = [(ctrl, "Control"), (alt, "Alt"), (shift, "Shift")]
        .into_iter()
        .filter_map(|(on, name)| on.then_some(name))
        .collect();
    let mut out: Vec<pb::KeyboardEvent> = held.iter().map(|m| key_event(Keydown, m)).collect();
    out.push(key_event(Keypress, key));
    out.extend(held.iter().rev().map(|m| key_event(Keyup, m)));
    out
}

#[derive(Debug, PartialEq, Eq)]
enum TextPart {
    Chars(String),
    Enter,
}

/// Splits text into typeable runs and Enters; `None` when any character has no key (use the clipboard).
fn plan_text(text: &str) -> Option<Vec<TextPart>> {
    let mut parts = Vec::new();
    for (i, line) in text
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .split('\n')
        .enumerate()
    {
        if i > 0 {
            parts.push(TextPart::Enter);
        }
        if !line.chars().all(|c| (' '..='~').contains(&c)) {
            return None;
        }
        if !line.is_empty() {
            parts.push(TextPart::Chars(line.to_string()));
        }
    }
    Some(parts)
}

// ---------------------------------------------------------------------------------------------
// Screenshot
// ---------------------------------------------------------------------------------------------

/// Saves a full-resolution PNG. Falls back to `adb exec-out screencap -p` when gRPC fails.
pub async fn screenshot(
    port: u16,
    token: Option<&str>,
    serial: Option<&str>,
    adb: Option<&Path>,
    path: &Path,
) -> Result<(), String> {
    let grpc = async {
        let mut c = client(port, token)?;
        let img = c
            .get_screenshot(pb::ImageFormat {
                format: pb::image_format::ImgFormat::Png as i32,
                ..Default::default()
            })
            .await
            .map_err(|s| describe(&s))?
            .into_inner();
        if img.image.is_empty() {
            return Err("屏幕当前不可见,没有可保存的画面".to_string());
        }
        Ok(img.image)
    };
    let png = match grpc.await {
        Ok(png) => png,
        Err(grpc_err) => match (adb, serial) {
            (Some(adb), Some(serial)) => adb_screencap(adb, serial)
                .await
                .map_err(|e| format!("{grpc_err};adb: {e}"))?,
            _ => return Err(grpc_err),
        },
    };
    tokio::fs::write(path, png)
        .await
        .map_err(|e| format!("无法写入 {}: {e}", path.display()))
}

async fn adb_screencap(adb: &Path, serial: &str) -> Result<Vec<u8>, String> {
    let out = tokio::process::Command::new(adb)
        .args(["-s", serial, "exec-out", "screencap", "-p"])
        .kill_on_drop(true)
        .output()
        .await
        .map_err(|e| e.to_string())?;
    if out.status.success() && !out.stdout.is_empty() {
        Ok(out.stdout)
    } else {
        Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use pb::keyboard_event::KeyEventType::{Keydown, Keypress, Keyup};

    fn seq(key: &str, mods: &[&str]) -> Vec<(i32, String)> {
        let mods: Vec<String> = mods.iter().map(|m| m.to_string()).collect();
        key_sequence(key, &mods)
            .into_iter()
            .map(|e| (e.event_type, e.key))
            .collect()
    }

    #[test]
    fn plain_keys_are_single_presses() {
        assert_eq!(seq("a", &[]), vec![(Keypress as i32, "a".into())]);
        assert_eq!(seq("Enter", &[]), vec![(Keypress as i32, "Enter".into())]);
        // Shift is baked into the printable key; no extra modifier events.
        assert_eq!(seq("A", &["shift"]), vec![(Keypress as i32, "A".into())]);
    }

    #[test]
    fn modifiers_wrap_the_key() {
        assert_eq!(
            seq("c", &["meta"]),
            vec![
                (Keydown as i32, "Control".into()),
                (Keypress as i32, "c".into()),
                (Keyup as i32, "Control".into())
            ]
        );
        assert_eq!(
            seq("Tab", &["shift"]),
            vec![
                (Keydown as i32, "Shift".into()),
                (Keypress as i32, "Tab".into()),
                (Keyup as i32, "Shift".into())
            ]
        );
        assert_eq!(seq("a", &["ctrl", "alt"]).len(), 5);
    }

    #[test]
    fn bare_modifiers_are_dropped() {
        assert!(seq("Shift", &["shift"]).is_empty());
        assert!(seq("Meta", &["meta"]).is_empty());
        assert!(seq("Dead", &[]).is_empty());
    }

    #[test]
    fn text_plans() {
        assert_eq!(
            plan_text("hello"),
            Some(vec![TextPart::Chars("hello".into())])
        );
        assert_eq!(
            plan_text("a\nb"),
            Some(vec![
                TextPart::Chars("a".into()),
                TextPart::Enter,
                TextPart::Chars("b".into())
            ])
        );
        assert_eq!(plan_text("你好"), None);
        assert_eq!(plan_text("ok é"), None);
        assert_eq!(plan_text(""), Some(vec![]));
    }

    #[test]
    fn reads_native_size_from_status() {
        let mut s = pb::EmulatorStatus::default();
        assert_eq!(native_size(&s), None);
        s.platform_config
            .insert("hw.lcd.width".into(), "1080".into());
        s.platform_config
            .insert("hw.lcd.height".into(), "2400".into());
        assert_eq!(native_size(&s), Some((1080, 2400)));
    }

    #[test]
    fn describes_statuses() {
        assert!(describe(&Status::unavailable("x")).contains("无法连接"));
        assert!(describe(&Status::unauthenticated("x")).contains("令牌"));
        assert!(describe(&Status::internal("boom")).contains("boom"));
    }
}
