//! Minimal pure-Rust HTTP/1.1 client for talking to local `mo serve` endpoints.
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::MoshError;
use crate::sse::{SseDecoder, SseFrame};

/// Session summary JSON view returned by `/api/sessions`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionSummary {
    /// Unique session identifier.
    pub id: String,
    /// Human-readable session title.
    pub title: String,
    /// Total USD cost formatted as exact decimal string.
    #[serde(default)]
    pub total_cost_usd: String,
    /// Turn counter.
    #[serde(default)]
    pub turn_count: i64,
}

/// Turn event item returned by `/api/sessions/:id/events`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TurnEventDto {
    /// Session identifier.
    pub session_id: String,
    /// Event sequence number.
    pub seq: i64,
    /// Event kind (`edit`, `tool_call`, `tool_result`, `verify_pass`, `error`, ...).
    pub kind: String,
    /// Short summary text.
    pub summary: String,
    /// Untrusted taint status flag.
    #[serde(default, rename = "tainted?")]
    pub tainted: bool,
}

/// Inbox item DTO returned by `POST /api/sessions/:id/inbox`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InboxItemDto {
    /// Item identifier.
    pub id: String,
    /// Priority sequence number.
    pub seq: i64,
    /// Message text body.
    pub body: String,
}

/// Speculative world projection DTO returned by `/api/worlds`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorldDto {
    /// Speculative world identifier.
    pub world_id: String,
    /// Isolated projection directory path.
    pub workspace_path: String,
    /// Lifecycle status (`open`, `landed`, `dropped`).
    pub status: String,
}

#[derive(Debug, Deserialize)]
struct OrientReply {
    peek: String,
}

#[derive(Debug, Deserialize)]
struct WorldsReply {
    worlds: Vec<WorldDto>,
}

#[derive(Debug, Deserialize)]
struct EventsReply {
    events: Vec<TurnEventDto>,
}

/// Pure-std HTTP/1.1 client targeting `host:port` over local loopback TCP.
#[derive(Debug, Clone)]
pub struct DaemonClient {
    host_port: String,
}

impl DaemonClient {
    /// Parses an `http://host:port` base URL into a loopback/TCP client.
    pub fn new(base_url: &str) -> Result<Self, MoshError> {
        let stripped = base_url
            .trim()
            .strip_prefix("http://")
            .ok_or_else(|| MoshError::Http(format!("unsupported URL scheme in '{base_url}'")))?;
        let authority = stripped.split('/').next().unwrap_or("");
        if authority.is_empty() {
            return Err(MoshError::Http(format!(
                "missing host:port in '{base_url}'"
            )));
        }
        let host_port = if authority.contains(':') {
            authority.to_string()
        } else {
            format!("{authority}:80")
        };
        Ok(Self { host_port })
    }

    fn connect(&self) -> Result<TcpStream, MoshError> {
        let stream = TcpStream::connect(&self.host_port)
            .map_err(|e| MoshError::Http(format!("connect {}: {e}", self.host_port)))?;
        let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
        Ok(stream)
    }

    fn request(
        &self,
        method: &str,
        path: &str,
        json_body: Option<&str>,
    ) -> Result<String, MoshError> {
        let mut stream = self.connect()?;
        let body_bytes = json_body.map(str::as_bytes).unwrap_or(&[]);
        let req_head = if json_body.is_some() {
            format!(
                "{method} {path} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                self.host_port,
                body_bytes.len()
            )
        } else {
            format!(
                "{method} {path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n",
                self.host_port
            )
        };
        stream.write_all(req_head.as_bytes())?;
        if !body_bytes.is_empty() {
            stream.write_all(body_bytes)?;
        }
        stream.flush()?;

        let mut raw = String::new();
        stream.read_to_string(&mut raw)?;
        let (head, body) = raw.split_once("\r\n\r\n").ok_or_else(|| {
            MoshError::Http("malformed HTTP response (missing header separator)".into())
        })?;
        let status_line = head.lines().next().unwrap_or("");
        let status: u16 = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| MoshError::Http(format!("invalid status line: {status_line}")))?;

        let decoded_body = if head
            .to_ascii_lowercase()
            .contains("transfer-encoding: chunked")
        {
            decode_chunked_body(body)?
        } else {
            body.to_string()
        };
        if !(200..300).contains(&status) {
            return Err(MoshError::ApiStatus {
                status,
                body: decoded_body,
            });
        }
        Ok(decoded_body)
    }

    /// Calls `GET /health`.
    pub fn health(&self) -> Result<bool, MoshError> {
        let body = self.request("GET", "/health", None)?;
        let v: Value = serde_json::from_str(&body)?;
        Ok(v.get("ok").and_then(Value::as_bool).unwrap_or(false))
    }

    /// Calls `GET /api/orient` and returns rendered `PEEK` orientation map text.
    pub fn orient(&self) -> Result<String, MoshError> {
        let body = self.request("GET", "/api/orient", None)?;
        let rep: OrientReply = serde_json::from_str(&body)?;
        Ok(rep.peek)
    }

    /// Calls `GET /api/worlds`.
    pub fn list_worlds(&self) -> Result<Vec<WorldDto>, MoshError> {
        let body = self.request("GET", "/api/worlds", None)?;
        let rep: WorldsReply = serde_json::from_str(&body)?;
        Ok(rep.worlds)
    }

    /// Calls `GET /api/sessions/:id/events`.
    pub fn list_events(&self, session_id: &str) -> Result<Vec<TurnEventDto>, MoshError> {
        let body = self.request("GET", &format!("/api/sessions/{session_id}/events"), None)?;
        let rep: EventsReply = serde_json::from_str(&body)?;
        Ok(rep.events)
    }

    /// Ensures session exists via `POST /api/sessions` (ignores 409 conflict).
    pub fn ensure_session(&self, id: &str, title: &str) -> Result<(), MoshError> {
        let payload = serde_json::json!({ "id": id, "title": title }).to_string();
        match self.request("POST", "/api/sessions", Some(&payload)) {
            Ok(_) | Err(MoshError::ApiStatus { status: 409, .. }) => Ok(()),
            Err(e) => Err(e),
        }
    }

    /// Enqueues a `steer` or `queue` message via `POST /api/sessions/:id/inbox`.
    pub fn post_inbox(
        &self,
        session_id: &str,
        kind: &str,
        sender: &str,
        body: &str,
    ) -> Result<InboxItemDto, MoshError> {
        let payload = serde_json::json!({
            "kind": kind,
            "sender": sender,
            "body": body,
        })
        .to_string();
        let raw = self.request(
            "POST",
            &format!("/api/sessions/{session_id}/inbox"),
            Some(&payload),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }

    /// Reads initial SSE catchup frames from `/api/sessions/:id/stream` with optional `Last-Event-ID`.
    pub fn poll_sse_frames(
        &self,
        session_id: &str,
        last_event_id: Option<&str>,
    ) -> Result<Vec<SseFrame>, MoshError> {
        let mut stream = self.connect()?;
        let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
        let id_hdr = match last_event_id {
            Some(id) if !id.is_empty() => format!("Last-Event-ID: {id}\r\n"),
            _ => String::new(),
        };
        let req = format!(
            "GET /api/sessions/{session_id}/stream HTTP/1.1\r\nHost: {}\r\nAccept: text/event-stream\r\n{id_hdr}Connection: close\r\n\r\n",
            self.host_port
        );
        stream.write_all(req.as_bytes())?;
        stream.flush()?;

        let mut reader = BufReader::new(stream);
        loop {
            let mut line = String::new();
            let n = reader.read_line(&mut line)?;
            if n == 0 || line == "\r\n" || line == "\n" {
                break;
            }
        }
        let mut dec = SseDecoder::new();
        let mut collected = Vec::new();
        let mut chunk = String::new();
        loop {
            chunk.clear();
            match reader.read_line(&mut chunk) {
                Ok(0) => break,
                Ok(_) => collected.extend(dec.push_chunk(&chunk)),
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    break;
                }
                Err(e) => return Err(MoshError::Io(e)),
            }
        }
        Ok(collected)
    }
}

fn decode_chunked_body(raw: &str) -> Result<String, MoshError> {
    let mut rest = raw;
    let mut out = String::new();
    while let Some((hex_len, after_len)) = rest.split_once("\r\n") {
        let len = usize::from_str_radix(hex_len.trim(), 16)
            .map_err(|_| MoshError::Http(format!("invalid chunk size '{hex_len}'")))?;
        if len == 0 {
            break;
        }
        if after_len.len() < len {
            return Err(MoshError::Http("truncated chunked response".into()));
        }
        out.push_str(&after_len[..len]);
        rest = after_len[len..]
            .strip_prefix("\r\n")
            .unwrap_or_else(|| &after_len[len..]);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    use super::*;

    #[test]
    fn client_talks_to_real_local_http_and_sse_mock_server() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let server = thread::spawn(move || {
            for stream_res in listener.incoming().take(3) {
                let mut stream = stream_res.unwrap();
                let mut buf = [0u8; 2048];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]);
                let first = req.lines().next().unwrap_or("");
                let (status, ctype, body) = if first.starts_with("GET /health") {
                    ("200 OK", "application/json", "{\"ok\":true}")
                } else if first.starts_with("GET /api/orient") {
                    (
                        "200 OK",
                        "application/json",
                        "{\"peek\":\"[PEEK ORIENTATION MAP]\\nIndexed files: 3\"}",
                    )
                } else {
                    (
                        "200 OK",
                        "text/event-stream",
                        "id: 7\nevent: mosh.turn\ndata: {\"seq\":7,\"kind\":\"edit\"}\n\n",
                    )
                };
                let resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream.write_all(resp.as_bytes()).unwrap();
            }
        });

        let client = DaemonClient::new(&format!("http://{addr}")).unwrap();
        assert!(client.health().unwrap());
        let peek = client.orient().unwrap();
        assert!(peek.contains("Indexed files: 3"));
        let frames = client.poll_sse_frames("demo", Some("5")).unwrap();
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].id.as_deref(), Some("7"));
        server.join().unwrap();
    }
}
