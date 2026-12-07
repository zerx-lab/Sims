//! Types shared by the Android and iOS backends and the device supervisor.

use crate::protocol::{Button, KeyPhase, LogLevel, NoticeKind, TouchPhase};
use bytes::Bytes;
use std::sync::Arc;
use tokio::sync::{mpsc, watch};
use tokio::task::{AbortHandle, JoinHandle};

/// Something a page asked the device to do, already normalised by the supervisor.
#[derive(Debug, Clone, PartialEq)]
pub enum Input {
    Touch {
        phase: TouchPhase,
        x: f64,
        y: f64,
    },
    /// `dx`/`dy` are fractions of the displayed frame (positive = scroll down/right).
    Scroll {
        x: f64,
        y: f64,
        dx: f64,
        dy: f64,
    },
    Key {
        phase: KeyPhase,
        key: String,
        code: String,
        text: String,
        mods: Vec<String>,
    },
    Text(String),
    Button(Button),
}

/// What a running backend reports back to its supervisor.
#[derive(Debug)]
pub enum BackendEvent {
    /// A frame arrived; `w`/`h` are the device pixels of the current orientation.
    Live {
        w: u32,
        h: u32,
    },
    /// The stream is gone; the supervisor decides whether to retry.
    Failed(String),
    Notice(NoticeKind, String),
    Log(LogLevel, String),
}

/// Everything a backend needs to talk to the outside.
#[derive(Clone)]
pub struct Ctx {
    pub gen: u64,
    pub frames: Arc<watch::Sender<Option<Bytes>>>,
    pub events: mpsc::UnboundedSender<(u64, BackendEvent)>,
}

impl Ctx {
    pub fn emit(&self, ev: BackendEvent) {
        // The supervisor only disappears on shutdown; nothing to report then.
        let _ = self.events.send((self.gen, ev));
    }

    pub fn fail(&self, msg: impl Into<String>) {
        self.emit(BackendEvent::Failed(msg.into()));
    }

    pub fn notice(&self, kind: NoticeKind, msg: impl Into<String>) {
        self.emit(BackendEvent::Notice(kind, msg.into()));
    }

    pub fn log(&self, level: LogLevel, msg: impl Into<String>) {
        self.emit(BackendEvent::Log(level, msg.into()));
    }

    pub fn frame(&self, jpeg: Bytes) {
        self.frames.send_replace(Some(jpeg));
    }
}

/// A running backend: input goes in through `input`; dropping it stops every task and child process.
pub struct Run {
    pub input: mpsc::UnboundedSender<Input>,
    tasks: Vec<AbortHandle>,
}

impl Run {
    pub fn new(input: mpsc::UnboundedSender<Input>, tasks: Vec<AbortHandle>) -> Run {
        Run { input, tasks }
    }
}

impl Drop for Run {
    fn drop(&mut self) {
        for t in &self.tasks {
            t.abort();
        }
    }
}

/// Aborts the task when dropped (tokio's `JoinHandle` detaches instead).
pub struct AbortOnDrop(pub JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Merges queued input before it is sent: only the newest of consecutive touch moves matters and
/// consecutive scrolls add up.
pub fn coalesce(batch: Vec<Input>) -> Vec<Input> {
    let mut out: Vec<Input> = Vec::with_capacity(batch.len());
    for item in batch {
        match (out.last_mut(), item) {
            (
                Some(Input::Touch {
                    phase: TouchPhase::Move,
                    x,
                    y,
                }),
                Input::Touch {
                    phase: TouchPhase::Move,
                    x: nx,
                    y: ny,
                },
            ) => {
                *x = nx;
                *y = ny;
            }
            (
                Some(Input::Scroll { x, y, dx, dy }),
                Input::Scroll {
                    x: nx,
                    y: ny,
                    dx: ndx,
                    dy: ndy,
                },
            ) => {
                *x = nx;
                *y = ny;
                *dx += ndx;
                *dy += ndy;
            }
            (_, item) => out.push(item),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mv(x: f64) -> Input {
        Input::Touch {
            phase: TouchPhase::Move,
            x,
            y: 0.5,
        }
    }

    #[test]
    fn keeps_last_move_only() {
        let down = Input::Touch {
            phase: TouchPhase::Down,
            x: 0.1,
            y: 0.5,
        };
        let up = Input::Touch {
            phase: TouchPhase::Up,
            x: 0.4,
            y: 0.5,
        };
        let out = coalesce(vec![
            down.clone(),
            mv(0.2),
            mv(0.3),
            mv(0.4),
            up.clone(),
            mv(0.9),
        ]);
        assert_eq!(out, vec![down, mv(0.4), up, mv(0.9)]);
    }

    #[test]
    fn sums_scrolls() {
        let s = |dy: f64| Input::Scroll {
            x: 0.5,
            y: 0.5,
            dx: 0.0,
            dy,
        };
        let out = coalesce(vec![s(0.1), s(0.2), Input::Text("a".into()), s(0.3)]);
        assert_eq!(out.len(), 3);
        assert!(matches!(out.first(), Some(Input::Scroll { dy, .. }) if (*dy - 0.3).abs() < 1e-9));
    }
}
