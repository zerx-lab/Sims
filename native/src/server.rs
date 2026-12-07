//! HTTP page and WebSocket endpoint, everything under `/<token>/`.

use crate::hub::{Hub, Subscription, Update};
use crate::page;
use crate::protocol::{pong_json, PageMsg};
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use std::sync::Arc;
use tokio::net::TcpListener;

/// Largest message a page may send (a pasted text is the only big one).
const MAX_PAGE_MESSAGE: usize = 1 << 20;

pub fn router(hub: Arc<Hub>) -> Router {
    Router::new()
        .route("/{token}/screen/{id}", get(screen_page))
        .route("/{token}/ws/{id}", get(screen_socket))
        .fallback(not_found)
        .with_state(hub)
}

pub async fn serve(listener: TcpListener, hub: Arc<Hub>) -> std::io::Result<()> {
    axum::serve(listener, router(hub)).await
}

/// Constant-time token comparison.
pub fn token_matches(given: &str, expected: &str) -> bool {
    let (a, b) = (given.as_bytes(), expected.as_bytes());
    let mut diff = a.len() ^ b.len();
    for (i, byte) in b.iter().enumerate() {
        diff |= usize::from(a.get(i).copied().unwrap_or(0) ^ byte);
    }
    diff == 0
}

/// A browser always sends `Origin` on WebSocket handshakes; it must be this very server.
pub fn origin_allowed(origin: Option<&str>, host: Option<&str>) -> bool {
    match (origin, host) {
        (None, _) => true,
        (Some(o), Some(h)) => o
            .strip_prefix("http://")
            .is_some_and(|authority| authority.eq_ignore_ascii_case(h)),
        (Some(_), None) => false,
    }
}

async fn not_found() -> Response {
    (StatusCode::NOT_FOUND, "Not Found").into_response()
}

async fn screen_page(
    State(hub): State<Arc<Hub>>,
    Path((token, _id)): Path<(String, String)>,
) -> Response {
    if !token_matches(&token, hub.token()) {
        return not_found().await;
    }
    let mut res = page::html().into_response();
    let h = res.headers_mut();
    h.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/html; charset=utf-8"),
    );
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    h.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    h.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    res
}

async fn screen_socket(
    State(hub): State<Arc<Hub>>,
    Path((token, id)): Path<(String, String)>,
    headers: HeaderMap,
    upgrade: WebSocketUpgrade,
) -> Response {
    if !token_matches(&token, hub.token()) {
        return not_found().await;
    }
    let text = |name| headers.get(name).and_then(|v| v.to_str().ok());
    if !origin_allowed(text(header::ORIGIN), text(header::HOST)) {
        return (StatusCode::FORBIDDEN, "Forbidden").into_response();
    }
    upgrade
        .max_message_size(MAX_PAGE_MESSAGE)
        .max_frame_size(MAX_PAGE_MESSAGE)
        .on_upgrade(move |socket| viewer(socket, hub, id))
}

/// One page connected to one device: forwards meta, frames and notices out, input messages in.
async fn viewer(mut socket: WebSocket, hub: Arc<Hub>, id: String) {
    let mut sub: Subscription = hub.subscribe(&id);
    let first_meta = sub.meta().borrow_and_update().to_json();
    if socket.send(Message::Text(first_meta.into())).await.is_err() {
        return;
    }
    let first_frame = sub.frames().borrow_and_update().clone();
    if let Some(frame) = first_frame {
        if socket.send(Message::Binary(frame)).await.is_err() {
            return;
        }
    }
    loop {
        let sent = tokio::select! {
            incoming = socket.recv() => match incoming {
                Some(Ok(Message::Text(text))) => {
                    match on_text(&sub, text.as_str()) {
                        Some(reply) => socket.send(Message::Text(reply.into())).await,
                        None => Ok(()),
                    }
                }
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                Some(Ok(_)) => Ok(()),
            },
            update = sub.next_update() => match update {
                Some(Update::Text(json)) => socket.send(Message::Text(json.into())).await,
                Some(Update::Frame(frame)) => socket.send(Message::Binary(frame)).await,
                None => break,
            },
        };
        if sent.is_err() {
            break;
        }
    }
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code: 1000,
            reason: "".into(),
        })))
        .await;
}

/// Handles one text message; returns an immediate reply (pong) when there is one.
fn on_text(sub: &Subscription, text: &str) -> Option<String> {
    match serde_json::from_str::<PageMsg>(text) {
        Ok(PageMsg::Ping { n }) => Some(pong_json(n)),
        Ok(msg) => {
            sub.send(msg);
            None
        }
        Err(_) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_compare_exactly() {
        assert!(token_matches("abc123", "abc123"));
        assert!(!token_matches("abc124", "abc123"));
        assert!(!token_matches("abc12", "abc123"));
        assert!(!token_matches("abc1234", "abc123"));
        assert!(!token_matches("", "abc123"));
    }

    #[test]
    fn origin_must_match_host() {
        assert!(origin_allowed(None, Some("127.0.0.1:5000")));
        assert!(origin_allowed(
            Some("http://127.0.0.1:5000"),
            Some("127.0.0.1:5000")
        ));
        assert!(origin_allowed(
            Some("http://LOCALHOST:5000"),
            Some("localhost:5000")
        ));
        assert!(!origin_allowed(
            Some("http://evil.example"),
            Some("127.0.0.1:5000")
        ));
        assert!(!origin_allowed(
            Some("https://127.0.0.1:5000"),
            Some("127.0.0.1:5000")
        ));
        assert!(!origin_allowed(
            Some("http://127.0.0.1:5001"),
            Some("127.0.0.1:5000")
        ));
        assert!(!origin_allowed(Some("http://127.0.0.1:5000"), None));
        assert!(!origin_allowed(Some("null"), Some("127.0.0.1:5000")));
    }
}
