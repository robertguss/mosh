//! Managed local daemon lifecycle and saved credential helpers (`0600`).
use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::Value;

use crate::MoshError;

const KEY_VARS: [&str; 5] = [
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "OPENAI_API_KEY",
    "OPENROUTER_API_KEY",
    "DEEPSEEK_API_KEY",
];

/// Child `mo serve` process scoped to a command invocation; stopped and cleaned up on drop.
#[derive(Debug)]
pub struct EphemeralDaemon {
    child: Child,
    url: String,
    temp_dir: PathBuf,
}

impl EphemeralDaemon {
    /// Launches `mo serve` for `data_dir` on `127.0.0.1:0` and waits until `--ready-file` is populated.
    pub fn start(data_dir: &Path) -> Result<Self, MoshError> {
        let main_mo = resolve_mosh_main_mo()?;
        let mosh_home = main_mo
            .parent()
            .and_then(Path::parent)
            .ok_or_else(|| MoshError::CheckFailed("cannot determine Mosh repo root".into()))?;
        let canon_data = fs::canonicalize(data_dir).unwrap_or_else(|_| data_dir.to_path_buf());

        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let temp_dir = env::temp_dir().join(format!("mosh-daemon-{}-{stamp}", std::process::id()));
        fs::create_dir_all(&temp_dir)?;
        let ready_path = temp_dir.join("ready.json");
        let log_path = temp_dir.join("serve.log");

        let log_stdout = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&log_path)?;
        let log_stderr = log_stdout.try_clone()?;

        let mut cmd = Command::new(mo_binary());
        cmd.current_dir(mosh_home)
            .args(["serve", main_mo.to_string_lossy().as_ref()])
            .args(["--port", "0", "--bind", "127.0.0.1"])
            .arg("--data")
            .arg(&canon_data)
            .arg("--ready-file")
            .arg(&ready_path)
            .stdout(Stdio::from(log_stdout))
            .stderr(Stdio::from(log_stderr));

        for (k, v) in load_saved_env() {
            if env::var_os(&k).is_none() {
                cmd.env(k, v);
            }
        }
        cmd.env("MOSH_INTERNAL_TOKEN", generate_internal_token());
        if let Ok(exe) = env::current_exe() {
            cmd.env("MOSH_BIN", exe);
        }

        let mut child = cmd.spawn().map_err(|e| {
            let _ = fs::remove_dir_all(&temp_dir);
            MoshError::CheckFailed(format!("failed to start `mo serve`: {e}"))
        })?;

        for _ in 0..100 {
            if let Ok(raw) = fs::read_to_string(&ready_path)
                && !raw.trim().is_empty()
            {
                let url = parse_ready_url(&raw)?;
                return Ok(Self {
                    child,
                    url,
                    temp_dir,
                });
            }
            if let Ok(Some(status)) = child.try_wait() {
                let tail = fs::read_to_string(&log_path).unwrap_or_default();
                let _ = fs::remove_dir_all(&temp_dir);
                return Err(MoshError::CheckFailed(format!(
                    "`mo serve` exited early ({status}): {tail}"
                )));
            }
            thread::sleep(Duration::from_millis(100));
        }

        let tail = fs::read_to_string(&log_path).unwrap_or_default();
        let _ = child.kill();
        let _ = child.wait();
        let _ = fs::remove_dir_all(&temp_dir);
        Err(MoshError::CheckFailed(format!(
            "timed out waiting for `mo serve` readiness: {tail}"
        )))
    }

    /// Returns loopback HTTP base URL (`http://127.0.0.1:<port>`).
    #[must_use]
    pub fn url(&self) -> &str {
        &self.url
    }
}

impl Drop for EphemeralDaemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.temp_dir);
    }
}

/// Locates Mosh's `src/main.mo` entrypoint via `$MOSH_HOME`, compile-time repo path, or `.`.
pub fn resolve_mosh_main_mo() -> Result<PathBuf, MoshError> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(home) = env::var("MOSH_HOME")
        && !home.trim().is_empty()
    {
        candidates.push(Path::new(home.trim()).join("src/main.mo"));
    }
    if let Some(root) = Path::new(env!("CARGO_MANIFEST_DIR")).parent() {
        candidates.push(root.join("src/main.mo"));
    }
    candidates.push(PathBuf::from("src/main.mo"));

    for c in candidates {
        if c.is_file() {
            return Ok(fs::canonicalize(&c).unwrap_or(c));
        }
    }
    Err(MoshError::CheckFailed(
        "could not locate Mosh `src/main.mo` (set MOSH_HOME to the mosh repository)".into(),
    ))
}

/// Returns path to user-saved Mosh API credentials (`~/.config/mosh/env`).
#[must_use]
pub fn credentials_path() -> Option<PathBuf> {
    if let Ok(xdg) = env::var("XDG_CONFIG_HOME")
        && !xdg.trim().is_empty()
    {
        return Some(Path::new(xdg.trim()).join("mosh/env"));
    }
    env::var("HOME")
        .ok()
        .filter(|h| !h.trim().is_empty())
        .map(|h| Path::new(h.trim()).join(".config/mosh/env"))
}

/// Loads `KEY=VALUE` credential pairs from `~/.config/mosh/env` (returns empty if absent).
#[must_use]
pub fn load_saved_env() -> Vec<(String, String)> {
    match credentials_path() {
        Some(p) => load_saved_env_from_path(&p),
        None => Vec::new(),
    }
}

/// Parses `KEY=VALUE` lines from a specific credential file path.
#[must_use]
pub fn load_saved_env_from_path(path: &Path) -> Vec<(String, String)> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            let key = k.trim();
            let val = v.trim();
            if !key.is_empty() && !val.is_empty() {
                out.push((key.to_string(), val.to_string()));
            }
        }
    }
    out
}

/// Saves or updates an API key in `~/.config/mosh/env` with owner-only `0600` permissions.
pub fn save_credential(env_name: &str, value: &str) -> Result<PathBuf, MoshError> {
    let path = credentials_path().ok_or_else(|| {
        MoshError::CheckFailed("cannot locate HOME or XDG_CONFIG_HOME to store credentials".into())
    })?;
    save_credential_to_path(&path, env_name, value)?;
    Ok(path)
}

/// Saves or updates `env_name=value` at an explicit path (`0700` dir, `0600` file).
pub fn save_credential_to_path(path: &Path, env_name: &str, value: &str) -> Result<(), MoshError> {
    let clean_key = env_name.trim();
    let clean_val = value.trim();
    if clean_key.is_empty() || clean_val.is_empty() || clean_val.contains('\n') {
        return Err(MoshError::CheckFailed(
            "API key value cannot be empty or multiline".into(),
        ));
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
        #[cfg(unix)]
        fs::set_permissions(parent, fs::Permissions::from_mode(0o700))?;
    }

    let mut pairs = load_saved_env_from_path(path);
    let mut replaced = false;
    for (k, v) in &mut pairs {
        if k == clean_key {
            clean_val.clone_into(v);
            replaced = true;
        }
    }
    if !replaced {
        pairs.push((clean_key.to_string(), clean_val.to_string()));
    }

    let mut content = String::from("# Mosh provider credentials (mode 0600)\n");
    for (k, v) in pairs {
        content.push_str(&format!("{k}={v}\n"));
    }

    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)?;
    #[cfg(unix)]
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    file.write_all(content.as_bytes())?;
    file.flush()?;
    Ok(())
}

/// Returns `true` if any supported provider API key is present in process env or `~/.config/mosh/env`.
#[must_use]
pub fn has_any_api_key() -> bool {
    let saved = load_saved_env();
    KEY_VARS.iter().any(|key| {
        env::var(key).map(|v| !v.trim().is_empty()).unwrap_or(false)
            || saved.iter().any(|(k, v)| k == key && !v.trim().is_empty())
    })
}

/// Returns the names (never secret values) of configured provider API keys.
#[must_use]
pub fn configured_provider_env_names() -> Vec<&'static str> {
    let saved = load_saved_env();
    KEY_VARS
        .iter()
        .copied()
        .filter(|key| {
            env::var(key).map(|v| !v.trim().is_empty()).unwrap_or(false)
                || saved.iter().any(|(k, v)| k == key && !v.trim().is_empty())
        })
        .collect()
}

/// Returns `true` if `provider` is a keyless local loopback preset (`ollama`, `local`, `vllm`, `lmstudio`).
#[must_use]
pub fn is_local_provider(provider: &str) -> bool {
    matches!(
        provider.trim().to_ascii_lowercase().as_str(),
        "ollama" | "local" | "vllm" | "lmstudio"
    )
}

/// Maps a provider short name to its secret environment variable (or `LOCAL_NO_AUTH` for local loopback).
#[must_use]
pub fn provider_env_var(provider: &str) -> &'static str {
    match provider.trim().to_ascii_lowercase().as_str() {
        "gemini" | "google" => "GEMINI_API_KEY",
        "openai" | "openai-compat" => "OPENAI_API_KEY",
        "openrouter" => "OPENROUTER_API_KEY",
        "deepseek" => "DEEPSEEK_API_KEY",
        "ollama" | "local" | "vllm" | "lmstudio" => "LOCAL_NO_AUTH",
        _ => "ANTHROPIC_API_KEY",
    }
}

/// Returns the default model ID paired with a given `--provider` name.
#[must_use]
pub fn default_model_for_provider(provider: &str) -> &'static str {
    match provider.trim().to_ascii_lowercase().as_str() {
        "gemini" | "google" => "gemini-3.8-flash",
        "openai" | "openai-compat" => "gpt-4.1",
        "openrouter" => "anthropic/claude-sonnet-4",
        "deepseek" => "deepseek-chat",
        "ollama" | "local" => "qwen2.5-coder:7b",
        "vllm" => "Qwen/Qwen2.5-Coder-7B-Instruct",
        "lmstudio" => "local-model",
        _ => "claude-sonnet-4-5",
    }
}

/// Resolves the `mo` compiler/runtime executable path from an optional `$MO` override.
#[must_use]
pub fn resolve_mo_binary_from(override_val: Option<&str>) -> PathBuf {
    override_val
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("mo"))
}

/// Returns the configured `mo` executable path (`$MO` if set and non-empty, else `"mo"`).
#[must_use]
pub fn mo_binary() -> PathBuf {
    resolve_mo_binary_from(env::var("MO").ok().as_deref())
}

/// Generates a per-process token authenticating loopback `/internal/sse` publishes.
#[must_use]
pub fn generate_internal_token() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("mosh_{:08x}_{:024x}", std::process::id(), nanos)
}

/// Parses `--ready-file` JSON produced by `mo serve`.
pub fn parse_ready_url(raw: &str) -> Result<String, MoshError> {
    let v: Value = serde_json::from_str(raw)?;
    if let Some(url) = v.get("url").and_then(Value::as_str)
        && !url.trim().is_empty()
    {
        return Ok(url.trim().trim_end_matches('/').to_string());
    }
    if let Some(port) = v.get("port").and_then(Value::as_u64) {
        let host = v
            .get("bind")
            .or_else(|| v.get("host"))
            .and_then(Value::as_str)
            .unwrap_or("127.0.0.1");
        return Ok(format!("http://{host}:{port}"));
    }
    Err(MoshError::CheckFailed(format!(
        "unexpected ready.json format: {raw}"
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_and_reloads_credentials_securely() {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = env::temp_dir().join(format!("mosh-cred-test-{stamp}"));
        let path = dir.join("env");

        save_credential_to_path(&path, "ANTHROPIC_API_KEY", "sk-test-1").unwrap();
        save_credential_to_path(&path, "GEMINI_API_KEY", "gm-test-2").unwrap();
        save_credential_to_path(&path, "ANTHROPIC_API_KEY", "sk-test-3").unwrap();

        let loaded = load_saved_env_from_path(&path);
        assert_eq!(
            loaded,
            vec![
                ("ANTHROPIC_API_KEY".into(), "sk-test-3".into()),
                ("GEMINI_API_KEY".into(), "gm-test-2".into()),
            ]
        );
        #[cfg(unix)]
        {
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn resolves_mosh_main_mo_and_parses_ready_json() {
        let main = resolve_mosh_main_mo().unwrap();
        assert!(main.ends_with("src/main.mo"));
        assert_eq!(
            parse_ready_url("{\"url\":\"http://127.0.0.1:7711/\"}").unwrap(),
            "http://127.0.0.1:7711"
        );
        assert_eq!(
            parse_ready_url("{\"bind\":\"127.0.0.1\",\"port\":7722}").unwrap(),
            "http://127.0.0.1:7722"
        );
    }

    #[test]
    fn resolves_mo_binary_from_env_override_or_default() {
        assert_eq!(
            resolve_mo_binary_from(Some("/opt/homebrew/opt/mo/bin/mo")),
            PathBuf::from("/opt/homebrew/opt/mo/bin/mo")
        );
        assert_eq!(resolve_mo_binary_from(Some("   ")), PathBuf::from("mo"));
        assert_eq!(resolve_mo_binary_from(None), PathBuf::from("mo"));
    }

    #[test]
    fn maps_multi_provider_and_local_presets_accurately() {
        assert!(is_local_provider("ollama"));
        assert!(is_local_provider("LOCAL"));
        assert!(is_local_provider("vllm"));
        assert!(is_local_provider("lmstudio"));
        assert!(!is_local_provider("openrouter"));
        assert!(!is_local_provider("deepseek"));

        assert_eq!(provider_env_var("openrouter"), "OPENROUTER_API_KEY");
        assert_eq!(provider_env_var("deepseek"), "DEEPSEEK_API_KEY");
        assert_eq!(provider_env_var("ollama"), "LOCAL_NO_AUTH");
        assert_eq!(provider_env_var("gemini"), "GEMINI_API_KEY");
        assert_eq!(
            default_model_for_provider("openrouter"),
            "anthropic/claude-sonnet-4"
        );
        assert_eq!(default_model_for_provider("deepseek"), "deepseek-chat");
        assert_eq!(default_model_for_provider("ollama"), "qwen2.5-coder:7b");
    }
}
