## Python Adaptive Language Uniform.
module Uniforms.Python
expose detect_py_uniform, detect_py_uniform_ro
use Types{UniformSpec}

fn detect_py_uniform_ro(rf: ReadFiles, lsp_ready?: Bool) : Option(UniformSpec)
  has_py = rf.exists?("pyproject.toml") or rf.exists?("requirements.txt") or rf.exists?("setup.py")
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

fn detect_py_uniform(files: Files, lsp_ready?: Bool) : Option(UniformSpec)
  detect_py_uniform_ro(files.read_only, lsp_ready?)
end
