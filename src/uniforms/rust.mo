## Rust Adaptive Language Uniform.
module Uniforms.Rust
expose detect_rust_uniform, detect_rust_uniform_ro
use Types{UniformSpec}

fn detect_rust_uniform_ro(rf: ReadFiles, lsp_ready?: Bool) : Option(UniformSpec)
  has_rust = rf.exists?("Cargo.toml") or rf.exists?("tui/Cargo.toml")
  if not has_rust
    return None
  end
  Some(
    UniformSpec(
      id: "rust",
      language: "rust",
      extensions: [".rs"],
      format_cmd: ["cargo", "fmt", "--all"],
      check_cmd: ["cargo", "clippy", "--all-targets", "--", "-D", "warnings"],
      test_cmd: ["cargo", "test"],
      lsp_program: "rust-analyzer",
      lsp_args: [],
      lsp_available?: lsp_ready?,
      arvo_detected?: false
    )
  )
end

fn detect_rust_uniform(files: Files, lsp_ready?: Bool) : Option(UniformSpec)
  detect_rust_uniform_ro(files.read_only, lsp_ready?)
end
