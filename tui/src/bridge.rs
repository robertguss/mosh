//! Pure safe Rust stdio transports for bidirectional LSP and CapSeal-scrubbed MCP execution.
use std::collections::HashSet;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::MoshError;

const STRIPPED_SECRET_ENVS: [&str; 4] = [
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "OPENAI_API_KEY",
    "MOSH_INTERNAL_TOKEN",
];

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Configuration for a single-shot stateless LSP query via `mosh _lsp-query`.
#[derive(Debug, Clone)]
pub struct LspQueryArgs {
    /// Workspace root folder.
    pub root: PathBuf,
    /// Relative path of the inspected file inside `root`.
    pub file: PathBuf,
    /// Query kind: `diagnostics`, `definition`, `references`, or `hover`.
    pub method: String,
    /// Zero-based line index (`definition`/`references`/`hover`).
    pub line: u32,
    /// Zero-based UTF-16 character column (`definition`/`references`/`hover`).
    pub character: u32,
    /// Language server binary + arguments (`-- <prog> [args...]`).
    pub command: Vec<String>,
    /// Hard wall-clock timeout across initialize + query.
    pub timeout: Duration,
}

/// Configuration for a single-shot stateless stdio MCP RPC via `mosh _mcp-stdio`.
#[derive(Debug, Clone)]
pub struct McpStdioArgs {
    /// Method: `tools/list` or `tools/call`.
    pub method: String,
    /// Target tool name when `method == "tools/call"`.
    pub tool: Option<String>,
    /// JSON-encoded arguments object for `tools/call`.
    pub args_json: String,
    /// Optional working directory (`root`).
    pub cwd: Option<PathBuf>,
    /// Explicit non-secret environment pairs (`KEY=VAL`).
    pub env_pairs: Vec<(String, String)>,
    /// MCP server binary + arguments (`-- <prog> [args...]`).
    pub command: Vec<String>,
    /// Hard wall-clock timeout across initialize + RPC.
    pub timeout: Duration,
}

fn infer_language_id(path: &Path) -> &'static str {
    match path.extension().and_then(|e| e.to_str()).unwrap_or("") {
        "mo" => "mo",
        "rs" => "rust",
        "ts" => "typescript",
        "tsx" => "typescriptreact",
        "js" | "mjs" | "cjs" => "javascript",
        "jsx" => "javascriptreact",
        "py" => "python",
        "json" => "json",
        "toml" => "toml",
        _ => "plaintext",
    }
}

fn path_to_file_uri(path: &Path) -> String {
    let abs = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let raw = abs.to_string_lossy();
    let escaped = raw.replace(' ', "%20");
    if escaped.starts_with('/') {
        format!("file://{escaped}")
    } else {
        format!("file:///{escaped}")
    }
}

/// Encodes one JSON-RPC payload with HTTP-style `Content-Length` LSP framing.
#[must_use]
pub fn encode_lsp_frame(payload: &Value) -> Vec<u8> {
    let body = payload.to_string();
    format!("Content-Length: {}\r\n\r\n{body}", body.len()).into_bytes()
}

fn read_content_length_frame<R: BufRead>(reader: &mut R) -> Option<Value> {
    let mut header_line = String::new();
    let mut content_len: Option<usize> = None;
    loop {
        header_line.clear();
        let n = reader.read_line(&mut header_line).ok()?;
        if n == 0 {
            return None;
        }
        let trimmed = header_line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            if content_len.is_some() {
                break;
            }
            continue;
        }
        if let Some((k, v)) = trimmed.split_once(':')
            && k.trim().eq_ignore_ascii_case("content-length")
            && let Ok(len) = v.trim().parse::<usize>()
        {
            content_len = Some(len);
        } else if trimmed.starts_with('{')
            && let Ok(v) = serde_json::from_str::<Value>(trimmed)
        {
            return Some(v);
        }
    }
    let len = content_len?;
    if len > 16 * 1024 * 1024 {
        return None;
    }
    let mut buf = vec![0u8; len];
    reader.read_exact(&mut buf).ok()?;
    serde_json::from_slice::<Value>(&buf).ok()
}

fn read_mcp_frame<R: BufRead>(reader: &mut R) -> Option<Value> {
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            return None;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some((k, v)) = trimmed.split_once(':')
            && k.trim().eq_ignore_ascii_case("content-length")
            && let Ok(len) = v.trim().parse::<usize>()
        {
            let mut sep = String::new();
            while reader.read_line(&mut sep).ok()? > 0 {
                if sep.trim().is_empty() {
                    break;
                }
                sep.clear();
            }
            if len > 16 * 1024 * 1024 {
                return None;
            }
            let mut buf = vec![0u8; len];
            reader.read_exact(&mut buf).ok()?;
            return serde_json::from_slice::<Value>(&buf).ok();
        }
        if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
            return Some(v);
        }
    }
}

fn spawn_json_reader<R: Read + Send + 'static>(stdout: R, lsp_mode: bool) -> Receiver<Value> {
    let (tx, rx) = mpsc::sync_channel::<Value>(128);
    let _ = thread::Builder::new()
        .name("mosh-bridge-rx".to_string())
        .spawn(move || {
            let mut reader = BufReader::new(stdout);
            while let Some(v) = if lsp_mode {
                read_content_length_frame(&mut reader)
            } else {
                read_mcp_frame(&mut reader)
            } {
                if tx.send(v).is_err() {
                    break;
                }
            }
        });
    rx
}

fn recv_response_by_id(
    rx: &Receiver<Value>,
    target_id: i64,
    deadline: Instant,
) -> Result<Value, MoshError> {
    loop {
        let now = Instant::now();
        if now >= deadline {
            return Err(MoshError::Http(format!(
                "timed out waiting for JSON-RPC id={target_id}"
            )));
        }
        let wait = deadline.saturating_duration_since(now);
        let msg = rx
            .recv_timeout(wait)
            .map_err(|_| MoshError::Http(format!("EOF/timeout waiting for id={target_id}")))?;
        if msg.get("id").and_then(Value::as_i64) == Some(target_id) {
            return Ok(msg);
        }
    }
}

/// Runs a bounded, clean-shutdown bidirectional LSP JSON-RPC query over stdio.
pub fn run_lsp_query(args: &LspQueryArgs) -> Result<Value, MoshError> {
    let (prog, prog_args) = args
        .command
        .split_first()
        .ok_or_else(|| MoshError::CheckFailed("missing LSP command program".into()))?;
    let root_abs = fs::canonicalize(&args.root).unwrap_or_else(|_| args.root.clone());
    let file_path = if args.file.is_absolute() {
        args.file.clone()
    } else {
        root_abs.join(&args.file)
    };
    let text = fs::read_to_string(&file_path)?;
    let root_uri = path_to_file_uri(&root_abs);
    let file_uri = path_to_file_uri(&file_path);
    let lang = infer_language_id(&file_path);

    let child = Command::new(prog)
        .args(prog_args)
        .current_dir(&root_abs)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| MoshError::CheckFailed(format!("failed to start LSP `{prog}`: {e}")))?;

    let mut guard = ChildGuard(child);
    let mut stdin = guard
        .0
        .stdin
        .take()
        .ok_or_else(|| MoshError::CheckFailed("LSP child stdin unavailable".into()))?;
    let stdout = guard
        .0
        .stdout
        .take()
        .ok_or_else(|| MoshError::CheckFailed("LSP child stdout unavailable".into()))?;
    let rx = spawn_json_reader(stdout, true);
    let deadline = Instant::now() + args.timeout;

    let init_req = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "processId": std::process::id(),
            "rootUri": root_uri,
            "workspaceFolders": [{ "uri": root_uri, "name": "workspace" }],
            "capabilities": {
                "textDocument": {
                    "publishDiagnostics": { "relatedInformation": true },
                    "hover": { "contentFormat": ["markdown", "plaintext"] },
                    "definition": { "linkSupport": false },
                    "references": {}
                }
            }
        }
    });
    stdin.write_all(&encode_lsp_frame(&init_req))?;
    stdin.flush()?;
    let _init_resp = recv_response_by_id(&rx, 1, deadline)?;

    stdin.write_all(&encode_lsp_frame(&json!({
        "jsonrpc": "2.0",
        "method": "initialized",
        "params": {}
    })))?;
    stdin.write_all(&encode_lsp_frame(&json!({
        "jsonrpc": "2.0",
        "method": "textDocument/didOpen",
        "params": {
            "textDocument": {
                "uri": file_uri,
                "languageId": lang,
                "version": 1,
                "text": text,
            }
        }
    })))?;
    stdin.flush()?;

    let method_low = args.method.trim().to_ascii_lowercase();
    let result_val = if method_low == "diagnostics" {
        let diag_deadline = deadline.min(Instant::now() + Duration::from_millis(1800));
        let mut collected: Vec<Value> = Vec::new();
        loop {
            let now = Instant::now();
            if now >= diag_deadline {
                break;
            }
            let wait = if collected.is_empty() {
                diag_deadline.saturating_duration_since(now)
            } else {
                Duration::from_millis(250).min(diag_deadline.saturating_duration_since(now))
            };
            match rx.recv_timeout(wait) {
                Ok(msg) => {
                    if msg.get("method").and_then(Value::as_str)
                        == Some("textDocument/publishDiagnostics")
                        && let Some(params) = msg.get("params")
                        && params.get("uri").and_then(Value::as_str) == Some(file_uri.as_str())
                        && let Some(diags) = params.get("diagnostics").and_then(Value::as_array)
                    {
                        collected = diags.clone();
                        if !collected.is_empty() {
                            break;
                        }
                    }
                }
                Err(_) => break,
            }
        }
        json!({ "diagnostics": collected })
    } else {
        let lsp_method = match method_low.as_str() {
            "definition" => "textDocument/definition",
            "references" => "textDocument/references",
            "hover" => "textDocument/hover",
            other => {
                return Err(MoshError::CheckFailed(format!(
                    "unsupported LSP query method '{other}'"
                )));
            }
        };
        let mut params = json!({
            "textDocument": { "uri": file_uri },
            "position": { "line": args.line, "character": args.character }
        });
        if lsp_method == "textDocument/references"
            && let Some(obj) = params.as_object_mut()
        {
            obj.insert("context".to_string(), json!({ "includeDeclaration": true }));
        }
        stdin.write_all(&encode_lsp_frame(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": lsp_method,
            "params": params,
        })))?;
        stdin.flush()?;
        let resp = recv_response_by_id(&rx, 2, deadline)?;
        if let Some(err) = resp.get("error") {
            return Err(MoshError::CheckFailed(format!("LSP error: {err}")));
        }
        resp.get("result").cloned().unwrap_or(Value::Null)
    };

    let _ = stdin.write_all(&encode_lsp_frame(&json!({
        "jsonrpc": "2.0",
        "id": 99,
        "method": "shutdown",
        "params": Value::Null
    })));
    let _ = stdin.write_all(&encode_lsp_frame(&json!({
        "jsonrpc": "2.0",
        "method": "exit",
        "params": Value::Null
    })));
    let _ = stdin.flush();
    drop(guard);

    Ok(json!({
        "ok": true,
        "method": method_low,
        "uri": file_uri,
        "result": result_val,
    }))
}

/// Validates and strips CapSeal-protected secret environment keys from any child MCP process.
#[must_use]
pub fn filter_mcp_child_env(extra_pairs: &[(String, String)]) -> Vec<(String, String)> {
    let blocked: HashSet<&str> = STRIPPED_SECRET_ENVS.into_iter().collect();
    extra_pairs
        .iter()
        .filter(|(k, _)| !k.trim().is_empty() && !blocked.contains(k.trim()))
        .cloned()
        .collect()
}

/// Executes a bounded newline/framed MCP stdio RPC (`tools/list` or `tools/call`) with secrets stripped.
pub fn run_mcp_stdio(args: &McpStdioArgs) -> Result<Value, MoshError> {
    let (prog, prog_args) = args
        .command
        .split_first()
        .ok_or_else(|| MoshError::CheckFailed("missing MCP server program".into()))?;
    let mut cmd = Command::new(prog);
    cmd.args(prog_args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(ref dir) = args.cwd {
        cmd.current_dir(dir);
    }
    for key in STRIPPED_SECRET_ENVS {
        cmd.env_remove(key);
    }
    for (k, v) in filter_mcp_child_env(&args.env_pairs) {
        cmd.env(k, v);
    }

    let child = cmd
        .spawn()
        .map_err(|e| MoshError::CheckFailed(format!("failed to start MCP `{prog}`: {e}")))?;
    let mut guard = ChildGuard(child);
    let mut stdin = guard
        .0
        .stdin
        .take()
        .ok_or_else(|| MoshError::CheckFailed("MCP child stdin unavailable".into()))?;
    let stdout = guard
        .0
        .stdout
        .take()
        .ok_or_else(|| MoshError::CheckFailed("MCP child stdout unavailable".into()))?;
    let rx = spawn_json_reader(stdout, false);
    let deadline = Instant::now() + args.timeout;

    let init_line = json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": { "name": "mosh", "version": env!("CARGO_PKG_VERSION") }
        }
    })
    .to_string();
    stdin.write_all(init_line.as_bytes())?;
    stdin.write_all(b"\n")?;
    stdin.flush()?;
    let _init_resp = recv_response_by_id(&rx, 1, deadline)?;

    let notif = json!({
        "jsonrpc": "2.0",
        "method": "notifications/initialized",
        "params": {}
    })
    .to_string();
    stdin.write_all(notif.as_bytes())?;
    stdin.write_all(b"\n")?;

    let method = args.method.trim();
    let rpc = match method {
        "tools/list" => json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": {}
        }),
        "tools/call" => {
            let tname = args
                .tool
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    MoshError::CheckFailed("MCP tools/call requires --tool <name>".into())
                })?;
            let parsed_args: Value = serde_json::from_str(&args.args_json)
                .unwrap_or_else(|_| Value::Object(serde_json::Map::new()));
            json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {
                    "name": tname,
                    "arguments": parsed_args
                }
            })
        }
        other => {
            return Err(MoshError::CheckFailed(format!(
                "unsupported MCP method '{other}'"
            )));
        }
    };
    let line = rpc.to_string();
    stdin.write_all(line.as_bytes())?;
    stdin.write_all(b"\n")?;
    stdin.flush()?;

    let resp = recv_response_by_id(&rx, 2, deadline)?;
    drop(guard);

    if let Some(err) = resp.get("error") {
        return Err(MoshError::CheckFailed(format!("MCP server error: {err}")));
    }
    Ok(resp.get("result").cloned().unwrap_or(Value::Null))
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;
    use std::time::SystemTime;

    use super::*;

    #[test]
    fn lsp_frame_encodes_and_decodes_content_length() {
        let msg = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize"});
        let framed = encode_lsp_frame(&msg);
        let mut cursor = Cursor::new(framed);
        let decoded = read_content_length_frame(&mut cursor);
        assert_eq!(decoded, Some(msg));
    }

    #[test]
    fn mcp_filter_strips_secret_keys_and_runs_real_stdio_rpc() {
        let filtered = filter_mcp_child_env(&[
            ("ANTHROPIC_API_KEY".into(), "sk-secret".into()),
            ("MOSH_INTERNAL_TOKEN".into(), "tok-secret".into()),
            ("CUSTOM_FLAG".into(), "ok".into()),
        ]);
        assert_eq!(filtered, vec![("CUSTOM_FLAG".into(), "ok".into())]);

        let script = r#"
import json, os, sys
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    m = msg.get("method")
    if m == "initialize":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"capabilities":{}}})+"\n")
    elif m == "tools/list":
        leaked = bool(os.environ.get("ANTHROPIC_API_KEY"))
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"echo","leaked":leaked}]}})+"\n")
    sys.stdout.flush()
"#;
        let out = run_mcp_stdio(&McpStdioArgs {
            method: "tools/list".into(),
            tool: None,
            args_json: "{}".into(),
            cwd: None,
            env_pairs: vec![("ANTHROPIC_API_KEY".into(), "sk-ant-should-strip".into())],
            command: vec!["python3".into(), "-u".into(), "-c".into(), script.into()],
            timeout: Duration::from_secs(5),
        });
        assert!(out.is_ok(), "unexpected error: {out:?}");
        if let Ok(val) = out {
            let tools = val.get("tools").and_then(Value::as_array);
            assert!(tools.is_some());
            assert_eq!(
                tools
                    .and_then(|a| a.first())
                    .and_then(|t| t.get("leaked"))
                    .and_then(Value::as_bool),
                Some(false)
            );
        }

        // Also smoke-test run_lsp_query against a fake Content-Length LSP script.
        let stamp = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("mosh-lsp-test-{stamp}"));
        let _ = fs::create_dir_all(&dir);
        let sample = dir.join("sample.rs");
        let _ = fs::write(&sample, "fn demo() {}\n");

        let lsp_py = r#"
import json, sys
def read_msg():
    cl = None
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        s = line.decode().strip()
        if not s:
            break
        if s.lower().startswith("content-length:"):
            cl = int(s.split(":", 1)[1].strip())
    body = sys.stdin.buffer.read(cl)
    return json.loads(body.decode())
def send_msg(obj):
    b = json.dumps(obj).encode()
    sys.stdout.buffer.write(f"Content-Length: {len(b)}\r\n\r\n".encode() + b)
    sys.stdout.buffer.flush()
while True:
    m = read_msg()
    if m is None:
        break
    meth = m.get("method")
    if meth == "initialize":
        send_msg({"jsonrpc":"2.0","id":m["id"],"result":{"capabilities":{}}})
    elif meth == "textDocument/hover":
        send_msg({"jsonrpc":"2.0","id":m["id"],"result":{"contents":{"kind":"plaintext","value":"fn demo()"}}})
    elif meth == "shutdown":
        send_msg({"jsonrpc":"2.0","id":m["id"],"result":None})
    elif meth == "exit":
        break
"#;
        let lsp_res = run_lsp_query(&LspQueryArgs {
            root: dir.clone(),
            file: PathBuf::from("sample.rs"),
            method: "hover".into(),
            line: 0,
            character: 4,
            command: vec!["python3".into(), "-u".into(), "-c".into(), lsp_py.into()],
            timeout: Duration::from_secs(5),
        });
        let _ = fs::remove_dir_all(&dir);
        assert!(lsp_res.is_ok(), "unexpected lsp error: {lsp_res:?}");
        if let Ok(v) = lsp_res {
            assert_eq!(
                v.pointer("/result/contents/value").and_then(Value::as_str),
                Some("fn demo()")
            );
        }
    }
}
