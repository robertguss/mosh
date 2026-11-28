## Mo (+ Arvo) Adaptive Language Uniform.
module Uniforms.Mo
expose detect_mo_uniform
use Types{UniformSpec}

fn detect_mo_uniform(files: Files, lsp_ready?: Bool) : Option(UniformSpec)
  has_mo = files.exists?("mo.toml") or files.exists?("src/main.mo") or files.exists?("src/types.mo")
  if not has_mo
    return None
  end
  arvo? = case files.read_text("mo.toml")
    Ok(toml): toml.ascii_lowercase.contains?("arvo")
    Error(_): false
  end
  uid = if arvo?
    "mo+arvo"
  else
    "mo"
  end
  Some(
    UniformSpec(
      id: uid,
      language: "mo",
      extensions: [".mo"],
      format_cmd: ["mo", "format"],
      check_cmd: ["mo", "check"],
      test_cmd: ["mo", "test"],
      lsp_program: "mo",
      lsp_args: ["lsp"],
      lsp_available?: lsp_ready?,
      arvo_detected?: arvo?
    )
  )
end
