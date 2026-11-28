#![forbid(unsafe_code)]

use std::process::ExitCode;

use clap::Parser;
use mosh_tui::cli::CliArgs;

fn main() -> ExitCode {
    let args = CliArgs::parse();
    if let Err(err) = mosh_tui::execute_cli(args) {
        eprintln!("mosh error: {err}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
