//! Wire types: host stdin ops, stdout events, and the page WebSocket messages.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Platform {
    Android,
    Ios,
}

impl Platform {
    /// Best guess for a device that was never attached: ids look like `android:<avd>` / `ios:<udid>`.
    pub fn from_id(id: &str) -> Platform {
        if id.starts_with("ios:") {
            Platform::Ios
        } else {
            Platform::Android
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Host -> bridge (stdin)
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct Attach {
    pub id: String,
    pub platform: Platform,
    #[serde(default)]
    pub name: String,
    pub serial: Option<String>,
    pub grpc_port: Option<u16>,
    pub grpc_token: Option<String>,
    pub udid: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Op {
    Attach(Attach),
    Detach { id: String },
    ShotDir { path: String },
}

/// What a device needs to be reached; everything a backend consumes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Android {
        port: u16,
        token: Option<String>,
        serial: Option<String>,
    },
    Ios {
        udid: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    pub name: String,
    pub target: Target,
}

impl Spec {
    pub fn platform(&self) -> Platform {
        match self.target {
            Target::Android { .. } => Platform::Android,
            Target::Ios { .. } => Platform::Ios,
        }
    }
}

impl Attach {
    pub fn into_spec(self) -> Result<(String, Spec), String> {
        let name = if self.name.trim().is_empty() {
            self.id.clone()
        } else {
            self.name
        };
        let target = match self.platform {
            Platform::Android => Target::Android {
                port: self
                    .grpc_port
                    .filter(|p| *p != 0)
                    .ok_or_else(|| format!("{}: 缺少 grpc_port", self.id))?,
                token: self.grpc_token.filter(|t| !t.is_empty()),
                serial: self.serial.filter(|s| !s.is_empty()),
            },
            Platform::Ios => Target::Ios {
                udid: self
                    .udid
                    .filter(|u| !u.is_empty())
                    .ok_or_else(|| format!("{}: 缺少 udid", self.id))?,
            },
        };
        Ok((self.id, Spec { name, target }))
    }
}

// ---------------------------------------------------------------------------------------------
// Bridge -> host (stdout)
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum StreamState {
    Idle,
    Connecting,
    Live,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Info,
    Warn,
    Error,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "ev", rename_all = "lowercase")]
pub enum Event {
    Ready {
        port: u16,
        version: &'static str,
    },
    Screen {
        id: String,
        state: StreamState,
        w: u32,
        h: u32,
        viewers: usize,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    Screenshot {
        id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        path: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// The page asked to shut the device down; the host stops it (adb emu kill / simctl shutdown).
    Shutdown {
        id: String,
    },
    Log {
        level: LogLevel,
        msg: String,
    },
}

impl Event {
    pub fn log(level: LogLevel, msg: impl Into<String>) -> Event {
        Event::Log {
            level,
            msg: msg.into(),
        }
    }

    pub fn to_line(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| {
            String::from("{\"ev\":\"log\",\"level\":\"error\",\"msg\":\"serialize\"}")
        })
    }
}

// ---------------------------------------------------------------------------------------------
// Page <-> bridge (WebSocket)
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TouchPhase {
    Down,
    Move,
    Up,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum KeyPhase {
    Down,
    Up,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Button {
    Back,
    Home,
    Recents,
    Power,
    VolumeUp,
    VolumeDown,
    Rotate,
    Screenshot,
    Lock,
    /// Handled by the host, not the device's input channel.
    Shutdown,
}

fn default_dpr() -> f64 {
    1.0
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum PageMsg {
    Touch {
        a: TouchPhase,
        x: f64,
        y: f64,
    },
    Scroll {
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
    },
    Key {
        a: KeyPhase,
        key: String,
        #[serde(default)]
        code: String,
        #[serde(default)]
        text: String,
        #[serde(default)]
        mods: Vec<String>,
    },
    Text {
        text: String,
    },
    Button {
        name: Button,
    },
    View {
        w: f64,
        h: f64,
        #[serde(default = "default_dpr")]
        dpr: f64,
    },
    Ping {
        n: u64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum PageState {
    Connecting,
    Live,
    Error,
    Off,
}

/// Current device facts shown by the page; broadcast through a watch channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Meta {
    pub platform: Platform,
    pub name: String,
    pub w: u32,
    pub h: u32,
    pub state: PageState,
    pub error: Option<String>,
}

#[derive(Serialize)]
struct MetaOut<'a> {
    t: &'static str,
    platform: Platform,
    name: &'a str,
    w: u32,
    h: u32,
    state: PageState,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<&'a str>,
}

impl Meta {
    pub fn off(id: &str) -> Meta {
        Meta {
            platform: Platform::from_id(id),
            name: String::new(),
            w: 0,
            h: 0,
            state: PageState::Off,
            error: None,
        }
    }

    pub fn to_json(&self) -> String {
        let out = MetaOut {
            t: "meta",
            platform: self.platform,
            name: &self.name,
            w: self.w,
            h: self.h,
            state: self.state,
            error: self.error.as_deref(),
        };
        serde_json::to_string(&out).unwrap_or_default()
    }
}

#[derive(Serialize)]
struct PongOut {
    t: &'static str,
    n: u64,
}

pub fn pong_json(n: u64) -> String {
    serde_json::to_string(&PongOut { t: "pong", n }).unwrap_or_default()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum NoticeKind {
    Ok,
    Error,
}

#[derive(Serialize)]
struct NoticeOut<'a> {
    t: &'static str,
    kind: NoticeKind,
    text: &'a str,
}

/// Transient message for the page's toast (screenshot saved, rotate unsupported, ...).
pub fn notice_json(kind: NoticeKind, text: &str) -> String {
    serde_json::to_string(&NoticeOut {
        t: "notice",
        kind,
        text,
    })
    .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_touch_and_view() {
        let m: PageMsg =
            serde_json::from_str(r#"{"t":"touch","a":"down","x":0.42,"y":0.77}"#).unwrap();
        assert_eq!(
            m,
            PageMsg::Touch {
                a: TouchPhase::Down,
                x: 0.42,
                y: 0.77
            }
        );
        let m: PageMsg = serde_json::from_str(r#"{"t":"view","w":420,"h":900}"#).unwrap();
        assert_eq!(
            m,
            PageMsg::View {
                w: 420.0,
                h: 900.0,
                dpr: 1.0
            }
        );
    }

    #[test]
    fn parses_keys_with_optional_fields() {
        let m: PageMsg = serde_json::from_str(
            r#"{"t":"key","a":"down","key":"Enter","code":"Enter","text":"","mods":["shift"]}"#,
        )
        .unwrap();
        assert_eq!(
            m,
            PageMsg::Key {
                a: KeyPhase::Down,
                key: "Enter".into(),
                code: "Enter".into(),
                text: String::new(),
                mods: vec!["shift".into()],
            }
        );
        let m: PageMsg = serde_json::from_str(r#"{"t":"key","a":"up","key":"a"}"#).unwrap();
        assert!(matches!(
            m,
            PageMsg::Key {
                a: KeyPhase::Up,
                ..
            }
        ));
    }

    #[test]
    fn parses_buttons_and_rejects_unknown() {
        let m: PageMsg = serde_json::from_str(r#"{"t":"button","name":"volume_up"}"#).unwrap();
        assert_eq!(
            m,
            PageMsg::Button {
                name: Button::VolumeUp
            }
        );
        let m: PageMsg = serde_json::from_str(r#"{"t":"button","name":"shutdown"}"#).unwrap();
        assert_eq!(
            m,
            PageMsg::Button {
                name: Button::Shutdown
            }
        );
        assert_eq!(
            Event::Shutdown { id: "a".into() }.to_line(),
            r#"{"ev":"shutdown","id":"a"}"#
        );
        assert!(serde_json::from_str::<PageMsg>(r#"{"t":"button","name":"nope"}"#).is_err());
        assert!(serde_json::from_str::<PageMsg>(r#"{"t":"zzz"}"#).is_err());
        assert!(serde_json::from_str::<PageMsg>("not json").is_err());
    }

    #[test]
    fn parses_ops_and_builds_specs() {
        let op: Op = serde_json::from_str(
            r#"{"op":"attach","id":"android:Pixel_8","platform":"android","name":"Pixel 8","serial":"emulator-5554","grpc_port":8554,"grpc_token":"abc"}"#,
        )
        .unwrap();
        let Op::Attach(a) = op else {
            panic!("not attach")
        };
        let (id, spec) = a.into_spec().unwrap();
        assert_eq!(id, "android:Pixel_8");
        assert_eq!(spec.platform(), Platform::Android);
        assert_eq!(
            spec.target,
            Target::Android {
                port: 8554,
                token: Some("abc".into()),
                serial: Some("emulator-5554".into())
            }
        );

        let op: Op = serde_json::from_str(
            r#"{"op":"attach","id":"ios:U","platform":"ios","name":"iPhone","udid":"U"}"#,
        )
        .unwrap();
        let Op::Attach(a) = op else {
            panic!("not attach")
        };
        assert_eq!(
            a.into_spec().unwrap().1.target,
            Target::Ios { udid: "U".into() }
        );

        let op: Op = serde_json::from_str(
            r#"{"op":"attach","id":"android:x","platform":"android","name":"x"}"#,
        )
        .unwrap();
        let Op::Attach(a) = op else {
            panic!("not attach")
        };
        assert!(a.into_spec().is_err());

        assert!(matches!(
            serde_json::from_str::<Op>(r#"{"op":"detach","id":"a"}"#).unwrap(),
            Op::Detach { .. }
        ));
        assert!(matches!(
            serde_json::from_str::<Op>(r#"{"op":"shot_dir","path":"/tmp"}"#).unwrap(),
            Op::ShotDir { .. }
        ));
    }

    #[test]
    fn serializes_events_and_meta() {
        let line = Event::Ready {
            port: 5,
            version: "0.1.0",
        }
        .to_line();
        assert_eq!(line, r#"{"ev":"ready","port":5,"version":"0.1.0"}"#);
        let line = Event::Screen {
            id: "a".into(),
            state: StreamState::Live,
            w: 1080,
            h: 2400,
            viewers: 1,
            error: None,
        }
        .to_line();
        assert_eq!(
            line,
            r#"{"ev":"screen","id":"a","state":"live","w":1080,"h":2400,"viewers":1}"#
        );
        let line = Event::Screenshot {
            id: "a".into(),
            path: None,
            error: Some("x".into()),
        }
        .to_line();
        assert_eq!(line, r#"{"ev":"screenshot","id":"a","error":"x"}"#);
        let meta = Meta {
            platform: Platform::Ios,
            name: "iPhone".into(),
            w: 1,
            h: 2,
            state: PageState::Live,
            error: None,
        };
        assert_eq!(
            meta.to_json(),
            r#"{"t":"meta","platform":"ios","name":"iPhone","w":1,"h":2,"state":"live"}"#
        );
        assert_eq!(pong_json(7), r#"{"t":"pong","n":7}"#);
        assert_eq!(Meta::off("ios:abc").platform, Platform::Ios);
        assert_eq!(Meta::off("android:abc").state, PageState::Off);
    }
}
