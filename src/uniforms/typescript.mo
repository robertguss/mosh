## TypeScript Adaptive Language Uniform.
module Uniforms.Typescript
expose detect_ts_uniform
use Types{UniformSpec}

fn detect_ts_uniform(files: Files, lsp_ready?: Bool) : Option(UniformSpec)
  has_ts = files.exists?("package.json") or
    files.exists?("tsconfig.json") or
    files.exists?("web/frontend/package.json")
  if not has_ts
    return None
  end
  Some(
    UniformSpec(
      id: "typescript",
      language: "typescript",
      extensions: [".ts", ".tsx", ".js", ".jsx"],
      format_cmd: ["npm", "run", "format"],
      check_cmd: ["npx", "tsc", "--noEmit"],
      test_cmd: ["npm", "test"],
      lsp_program: "typescript-language-server",
      lsp_args: ["--stdio"],
      lsp_available?: lsp_ready?,
      arvo_detected?: false
    )
  )
end
