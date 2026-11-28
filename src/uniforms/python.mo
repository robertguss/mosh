## Python Adaptive Language Uniform.
module Uniforms.Python
expose detect_py_uniform
use Types{UniformSpec}

fn detect_py_uniform(files: Files, lsp_ready?: Bool) : Option(UniformSpec)
  has_py = files.exists?("pyproject.toml") or
    files.exists?("requirements.txt") or
    files.exists?("setup.py")
  if not has_py
    return None
  end
  Some(
    UniformSpec(
      id: "python",
      language: "python",
      extensions: [".py"],
      format_cmd: ["ruff", "format"],
      check_cmd: ["pyright"],
      test_cmd: ["pytest"],
      lsp_program: "pyright-langserver",
      lsp_args: ["--stdio"],
      lsp_available?: lsp_ready?,
      arvo_detected?: false
    )
  )
end
