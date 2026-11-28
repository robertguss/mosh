//! Incremental WHATWG Server-Sent Events (SSE) parser supporting `Last-Event-ID` tracking.

/// Single parsed Server-Sent Event frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseFrame {
    /// Optional event cursor ID.
    pub id: Option<String>,
    /// Optional event type name (defaults to `"message"` when omitted).
    pub event: Option<String>,
    /// Joined UTF-8 payload lines.
    pub data: String,
}

/// Stateful incremental SSE decoder accepting arbitrary TCP read chunks.
#[derive(Debug, Default)]
pub struct SseDecoder {
    buf: String,
    cur_id: Option<String>,
    cur_event: Option<String>,
    cur_data: Vec<String>,
    /// Latest non-empty event ID observed across frames for `Last-Event-ID` reconnects.
    pub last_event_id: Option<String>,
}

impl SseDecoder {
    /// Creates an empty incremental SSE decoder.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds raw UTF-8 chunk bytes and returns any complete SSE frames decoded so far.
    pub fn push_chunk(&mut self, chunk: &str) -> Vec<SseFrame> {
        self.buf.push_str(chunk);
        let mut out = Vec::new();
        while let Some(pos) = self.buf.find('\n') {
            let mut line: String = self.buf.drain(..=pos).collect();
            if line.ends_with('\n') {
                line.pop();
            }
            if line.ends_with('\r') {
                line.pop();
            }
            if line.is_empty() {
                if !self.cur_data.is_empty() || self.cur_event.is_some() || self.cur_id.is_some() {
                    if let Some(ref id_val) = self.cur_id {
                        self.last_event_id = Some(id_val.clone());
                    }
                    out.push(SseFrame {
                        id: self.cur_id.take(),
                        event: self.cur_event.take(),
                        data: self.cur_data.join("\n"),
                    });
                    self.cur_data.clear();
                }
                continue;
            }
            if line.starts_with(':') {
                continue;
            }
            let (field, raw_val) = match line.split_once(':') {
                Some((k, v)) => (k, v.strip_prefix(' ').unwrap_or(v)),
                None => (line.as_str(), ""),
            };
            match field {
                "id" => self.cur_id = Some(raw_val.to_string()),
                "event" => self.cur_event = Some(raw_val.to_string()),
                "data" => self.cur_data.push(raw_val.to_string()),
                _ => {}
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_split_sse_chunks_and_tracks_last_event_id() {
        let mut dec = SseDecoder::new();
        let f1 = dec.push_chunk(": keepalive\n\nid: 42\nevent: mosh.turn\n");
        assert!(f1.is_empty());
        let f2 = dec.push_chunk("data: {\"seq\":42}\r\n\r\ndata: line1\ndata: line2\n\n");
        assert_eq!(f2.len(), 2);
        assert_eq!(f2[0].id.as_deref(), Some("42"));
        assert_eq!(f2[0].event.as_deref(), Some("mosh.turn"));
        assert_eq!(f2[0].data, "{\"seq\":42}");
        assert_eq!(f2[1].data, "line1\nline2");
        assert_eq!(dec.last_event_id.as_deref(), Some("42"));
    }
}
