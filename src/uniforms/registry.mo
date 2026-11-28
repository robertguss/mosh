## Polyglot Uniform Registry: composes matching language Uniforms (`Mo+Arvo`, `Rust`,
## `TypeScript`, `Python`) and gracefully probes external LSP binaries without failing when absent.
module Uniforms.Registry
expose probe_program?,
detect_uniforms,
detect_uniforms_ro,
uniform_for_path,
compose_verify_commands
use Command
use Types{UniformSpec}
use Uniforms.Mo
use Uniforms.Python
use Uniforms.Rust
use Uniforms.Typescript

fn probe_program?(cmd: Command, program: Text) : Bool
  case Command.run(cmd, program, ["--version"], 2.seconds)
    Ok(out): Command.ok?(out)
    Error(_): false
  end
end

fn detect_uniforms_with_flags(
  rf: ReadFiles,
  mo_lsp?: Bool,
  rust_lsp?: Bool,
  ts_lsp?: Bool,
  py_lsp?: Bool
) : List(UniformSpec)
  var out = []
  case Mo.detect_mo_uniform_ro(rf, mo_lsp?)
    Some(u): out = out.append(u)
    None: Unit
  end
  case Rust.detect_rust_uniform_ro(rf, rust_lsp?)
    Some(u): out = out.append(u)
    None: Unit
  end
  case Typescript.detect_ts_uniform_ro(rf, ts_lsp?)
    Some(u): out = out.append(u)
    None: Unit
  end
  case Python.detect_py_uniform_ro(rf, py_lsp?)
    Some(u): out = out.append(u)
    None: Unit
  end
  out
end

fn detect_uniforms_ro(rf: ReadFiles, assume_lsp?: Bool) : List(UniformSpec)
  detect_uniforms_with_flags(rf, assume_lsp?, assume_lsp?, assume_lsp?, assume_lsp?)
end

fn detect_uniforms(files: Files, cmd: Command) : List(UniformSpec)
  detect_uniforms_with_flags(
    files.read_only,
    probe_program?(cmd, "mo"),
    probe_program?(cmd, "rust-analyzer"),
    probe_program?(cmd, "typescript-language-server"),
    probe_program?(cmd, "pyright-langserver")
  )
end

fn uniform_for_path(uniforms: List(UniformSpec), rel_path: Text) : Option(UniformSpec)
  low = rel_path.ascii_lowercase
  for u in uniforms
    for ext in u.extensions
      if low.ends_with?(ext)
        return Some(u)
      end
    end
  end
  None
end

fn compose_verify_commands(uniforms: List(UniformSpec), rel_path: Text) : List(List(Text))
  var cmds = []
  case uniform_for_path(uniforms, rel_path)
    Some(u):
      if not u.format_cmd.empty?
        cmds = cmds.append(u.format_cmd)
      end
      if not u.check_cmd.empty?
        cmds = cmds.append(u.check_cmd)
      end
      if not u.test_cmd.empty?
        cmds = cmds.append(u.test_cmd)
      end
    None: Unit
  end
  cmds
end
