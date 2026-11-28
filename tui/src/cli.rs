//! CLI argument & subcommand parser definitions.
use clap::{Parser, Subcommand};

/// Mosh — Minimal Deterministic-First AI Coding Harness CLI & TUI.
#[derive(Debug, Clone, Parser)]
#[command(
    name = "mosh",
    version,
    about = "Pure safe Rust TUI & CLI client for Mosh"
)]
pub struct CliArgs {
    /// Base URL of the local Mosh daemon (`mo serve`).
    #[arg(long, default_value = "http://127.0.0.1:7700")]
    pub server: String,

    /// Subcommand to execute.
    #[command(subcommand)]
    pub command: Command,
}

/// Supported CLI subcommands matching Mosh daemon workflows.
#[derive(Debug, Clone, Subcommand, PartialEq, Eq)]
pub enum Command {
    /// Send one prompt or `/steer` message into a session inbox.
    Run {
        /// Target session identifier.
        #[arg(long, default_value = "default")]
        session_id: String,
        /// Prioritize as an immediate mid-turn Steer interrupt.
        #[arg(long)]
        steer: bool,
        /// Prompt message text.
        prompt: String,
    },
    /// Attach the interactive 5-panel TUI to a running session.
    Attach {
        /// Target session identifier.
        #[arg(long, default_value = "default")]
        session_id: String,
    },
    /// Launch `mo serve` daemon for this workspace.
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
    /// Check local runtime toolchain readiness (`mo`, LSPs, `.mosh/state.modb`).
    Doctor,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_run_and_attach_subcommands() {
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
        assert_eq!(parsed.server, "http://127.0.0.1:8899");
        assert_eq!(
            parsed.command,
            Command::Run {
                session_id: "s1".to_string(),
                steer: true,
                prompt: "fix bug".to_string(),
            }
        );

        let doctor = CliArgs::parse_from(["mosh", "doctor"]);
        assert_eq!(doctor.command, Command::Doctor);

        let idx = CliArgs::parse_from(["mosh", "index", "--max-files", "250"]);
        assert_eq!(idx.command, Command::Index { max_files: 250 });

        let ori = CliArgs::parse_from(["mosh", "orient", "--refresh"]);
        assert_eq!(ori.command, Command::Orient { refresh: true });
    }
}
