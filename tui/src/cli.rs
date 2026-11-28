//! CLI argument & subcommand parser definitions.
use clap::{Parser, Subcommand};

/// Mosh — Minimal Deterministic-First AI Coding Harness CLI & TUI.
#[derive(Debug, Clone, Parser)]
#[command(
    name = "mosh",
    version,
    about = "Zero-ceremony AI coding agent harness (auto-starts daemon & TUI by default)"
)]
pub struct CliArgs {
    /// Base URL of a running Mosh daemon (`mo serve`). Omit to auto-manage one for `.`.
    #[arg(long)]
    pub server: Option<String>,

    /// Execute one prompt directly in the terminal and exit cleanly.
    #[arg(short = 'p', long)]
    pub prompt: Option<String>,

    /// Session identifier when launching chat or `-p` one-shot.
    #[arg(short = 's', long, default_value = "default")]
    pub session: String,

    /// Model identifier when creating a new session.
    #[arg(short = 'm', long, default_value = "claude-sonnet-4-5")]
    pub model: String,

    /// Provider identifier (`anthropic`, `gemini`, `openai-compat`) for new sessions.
    #[arg(long, default_value = "anthropic")]
    pub provider: String,

    /// Optional subcommand (omit `mosh` to launch interactive chat, or pass `-p "..."`).
    #[command(subcommand)]
    pub command: Option<Command>,
}

/// Supported CLI subcommands matching Mosh daemon workflows.
#[derive(Debug, Clone, Subcommand, PartialEq, Eq)]
pub enum Command {
    /// Save an API key securely into `~/.config/mosh/env` (mode `0600`).
    #[command(alias = "auth")]
    Login {
        /// Provider key to save (`anthropic`, `gemini`, `openai`).
        #[arg(long, default_value = "anthropic")]
        provider: String,
        /// Optional API key passed on CLI (otherwise prompted cleanly from stdin).
        #[arg(long)]
        key: Option<String>,
    },
    /// Send a prompt (synchronous wait by default; use `--steer` or `--no-wait` to queue async).
    Run {
        /// Target session identifier.
        #[arg(long, default_value = "default")]
        session_id: String,
        /// Prioritize as an async mid-turn Steer interrupt without waiting for completion.
        #[arg(long)]
        steer: bool,
        /// Enqueue async and return immediately without waiting for reply.
        #[arg(long)]
        no_wait: bool,
        /// Prompt message text.
        prompt: String,
    },
    /// Attach the interactive chat TUI to an existing session.
    Attach {
        /// Target session identifier.
        #[arg(long, default_value = "default")]
        session_id: String,
    },
    /// Launch standalone `mo serve` daemon (`http://127.0.0.1:<port>` + `/app` web UI).
    Serve {
        /// TCP port to listen on.
        #[arg(long, default_value_t = 7700)]
        port: u16,
        /// Root workspace/data folder.
        #[arg(long, default_value = ".")]
        data_dir: String,
    },
    /// Fetch and print the compact Recon PEEK orientation map.
    Orient {
        /// Re-index workspace files (`POST /api/index`) before printing PEEK map.
        #[arg(long)]
        refresh: bool,
    },
    /// Run deterministic Recon-in-MoDB indexing across workspace sources.
    Index {
        /// Maximum indexable files to scan in one pass.
        #[arg(long, default_value_t = 500)]
        max_files: u32,
    },
    /// List active speculative worlds and claims.
    Worlds,
    /// Check local runtime toolchain & API credential readiness.
    Doctor,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_zero_ceremony_and_explicit_subcommands() {
        let bare = CliArgs::parse_from(["mosh"]);
        assert!(bare.command.is_none());
        assert!(bare.server.is_none());
        assert!(bare.prompt.is_none());
        assert_eq!(bare.session, "default");

        let one_shot = CliArgs::parse_from(["mosh", "-s", "feat", "-p", "explain loop.mo"]);
        assert!(one_shot.command.is_none());
        assert_eq!(one_shot.session, "feat");
        assert_eq!(one_shot.prompt.as_deref(), Some("explain loop.mo"));

        let login = CliArgs::parse_from(["mosh", "login", "--provider", "anthropic"]);
        assert_eq!(
            login.command,
            Some(Command::Login {
                provider: "anthropic".to_string(),
                key: None,
            })
        );

        let parsed = CliArgs::parse_from([
            "mosh",
            "--server",
            "http://127.0.0.1:8899",
            "run",
            "--session-id",
            "s1",
            "--steer",
            "fix bug",
        ]);
        assert_eq!(parsed.server.as_deref(), Some("http://127.0.0.1:8899"));
        assert_eq!(
            parsed.command,
            Some(Command::Run {
                session_id: "s1".to_string(),
                steer: true,
                no_wait: false,
                prompt: "fix bug".to_string(),
            })
        );

        let doctor = CliArgs::parse_from(["mosh", "doctor"]);
        assert_eq!(doctor.command, Some(Command::Doctor));

        let idx = CliArgs::parse_from(["mosh", "index", "--max-files", "250"]);
        assert_eq!(idx.command, Some(Command::Index { max_files: 250 }));

        let ori = CliArgs::parse_from(["mosh", "orient", "--refresh"]);
        assert_eq!(ori.command, Some(Command::Orient { refresh: true }));
    }
}
