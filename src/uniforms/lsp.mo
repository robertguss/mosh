## Lazy Stdio LSP Bridge (`Content-Length` JSON-RPC 2.0):
## Encodes and parses LSP JSON-RPC messages and queries language servers lazily via
## `mosh _lsp-query` without bloating system prompts or holding idle processes.
module Uniforms.Lsp
expose LspError(..),
to_text,
encode_frame,
decode_frames,
build_initialize_request,
build_position_request,
query_stdio_once,
query_lsp_bridge
use Command
use Json
use Types{UniformSpec}

enum LspError
  LspCommandErr(Text)
  LspProtocolErr(Text)
end

fn to_text(err: LspError) : Text
  case err
    LspCommandErr(r): "lsp command failure: #{r}"
    LspProtocolErr(r): "lsp protocol error: #{r}"
  end
end

fn encode_frame(payload: Json) : Text
  body = payload.to_text
  "Content-Length: #{body.byte_count}\r\n\r\n#{body}"
end

## Decodes zero or more `Content-Length` framed JSON-RPC payloads from raw stdio output.
fn decode_frames(raw: Text) : List(Json)
  var rest = raw
  var out = []
  while true
    sep_opt = rest.split("\r\n\r\n").first
    case sep_opt
      None: break
      Some(hdr):
        if hdr == rest
          break
        end
        after_hdr = rest.drop_prefix("#{hdr}\r\n\r\n") or ""
        var clen = -1
        for line in hdr.split("\r\n")
          low = line.ascii_lowercase
          if low.starts_with?("content-length:")
            val_txt = (low.drop_prefix("content-length:") or "").trim
            clen = val_txt.to_int or -1
          end
        end
        if clen <= 0
          break
        end
        if after_hdr.char_count < clen
          break
        end
        body_txt = Text.from_chars(after_hdr.chars.take(clen))
        case Json.parse(body_txt)
          Ok(j): out = out.append(j)
          Error(_): Unit
        end
        rest = Text.from_chars(after_hdr.chars.drop(clen))
        if rest.empty?
          break
        end
    end
  end
  out
end

fn build_initialize_request(id: Int, root_uri: Text) : Json
  Json.Object({
    "jsonrpc": Json.String("2.0"),
    "id": Json.int(id),
    "method": Json.String("initialize"),
    "params": Json.Object({
      "processId": Json.Null,
      "rootUri": Json.String(root_uri),
      "capabilities": Json.Object({})
    })
  })
end

fn build_position_request(id: Int, method_name: Text, file_uri: Text, line0: Int, char0: Int) : Json
  Json.Object({
    "jsonrpc": Json.String("2.0"),
    "id": Json.int(id),
    "method": Json.String(method_name),
    "params": Json.Object({
      "textDocument": Json.Object({"uri": Json.String(file_uri)}),
      "position": Json.Object({"line": Json.int(line0), "character": Json.int(char0)})
    })
  })
end

## Queries a single-shot or wrapped LSP bridge command returning parsed JSON-RPC response frames.
fn query_stdio_once(cmd: Command, program: Text, args: List(Text), req_payload: Json) : Result(
  List(Json),
  LspError
)
  framed = encode_frame(req_payload)
  case Command.run(cmd, program, args.append(framed), 10.seconds)
    Error(ce): Error(LspCommandErr(ce.to_text))
    Ok(out):
      if not Command.ok?(out) and out.stdout.trim.empty?
        return Error(LspCommandErr(out.stderr))
      end
      frames = decode_frames(out.stdout)
      if frames.empty?
        case Json.parse(out.stdout)
          Ok(j): Ok([j])
          Error(_): Error(LspProtocolErr("no valid JSON-RPC frames decoded from #{program}"))
        end
      else
        Ok(frames)
      end
  end
end

fn format_lsp_location(loc: Json) : Option(Text)
  uri = loc.text_at("uri") or (loc.text_at("targetUri") or "")
  rng = case loc.get("range")
    Some(r): Some(r)
    None: loc.get("targetSelectionRange")
  end
  case rng
    Some(r):
      line0 = r.int_at("start.line") or 0
      char0 = r.int_at("start.character") or 0
      clean_uri = uri.drop_prefix("file://") or uri
      if clean_uri.empty?
        None
      else
        Some("#{clean_uri}:#{line0 + 1}:#{char0 + 1}")
      end
    None: None
  end
end

fn format_lsp_diagnostics(rel_path: Text, res: Json) : Text
  case res.list_at("diagnostics")
    Some(diags):
      if diags.empty?
        return "LSP diagnostics (#{rel_path}): 0 issues"
      end
      var lines = []
      for d in diags.take(25)
        msg = d.text_at("message") or d.to_text
        sev = d.int_at("severity") or 1
        tag = if sev == 1: "error" else if sev == 2: "warning" else: "info"
        l0 = d.int_at("range.start.line") or 0
        c0 = d.int_at("range.start.character") or 0
        lines = lines.append("L#{l0 + 1}:#{c0 + 1} [#{tag}] #{msg}")
      end
      "LSP diagnostics (#{rel_path}):\n#{lines.join("\n")}"
    None: "LSP diagnostics (#{rel_path}): #{res.to_text}"
  end
end

fn format_lsp_hover(rel_path: Text, res: Json) : Text
  case res.get("contents")
    Some(c):
      val = case c
        Json.String(s): s
        Json.Object(_): c.text_at("value") or c.to_text
        Json.Array(items): items.map(fn(it) it.text_at("value") or it.to_text end).join("\n")
        Json.Null | Json.Boolean(_) | Json.Number(_): c.to_text
      end
      "LSP hover (#{rel_path}):\n#{val}"
    None:
      if res is Json.Null
        "LSP hover (#{rel_path}): no hover symbol at position"
      else
        "LSP hover (#{rel_path}): #{res.to_text}"
      end
  end
end

fn format_lsp_bridge_result(method: Text, rel_path: Text, res: Json) : Text
  if method == "diagnostics"
    format_lsp_diagnostics(rel_path, res)
  else if method == "hover"
    format_lsp_hover(rel_path, res)
  else
    case res
      Json.Null: "LSP #{method} (#{rel_path}): no locations found"
      Json.Array(arr):
        locs = arr.filter_map(format_lsp_location)
        if locs.empty?
          "LSP #{method} (#{rel_path}): 0 locations"
        else
          "LSP #{method} (#{rel_path}):\n#{locs.take(25).join("\n")}"
        end
      Json.Object(_):
        case format_lsp_location(res)
          Some(line): "LSP #{method} (#{rel_path}): #{line}"
          None: "LSP #{method} (#{rel_path}): #{res.to_text}"
        end
      Json.Boolean(_) | Json.Number(_) | Json.String(_): "LSP #{method} (#{rel_path}): #{res.to_text}"
    end
  end
end

## Invokes `<mosh_bin> _lsp-query` against `u.lsp_program` cleanly over stdio JSON-RPC 2.0.
fn query_lsp_bridge(
  cmd: Command,
  mosh_bin: Text,
  root_dir: Text,
  rel_path: Text,
  method: Text,
  line0: Int,
  char0: Int,
  u: UniformSpec
) : Result(Text, LspError)
  if not u.lsp_available? or u.lsp_program.trim.empty?
    return Error(LspProtocolErr("LSP server '#{u.lsp_program}' is not available for #{u.language}"))
  end
  bin = if mosh_bin.trim.empty?: "mosh" else: mosh_bin.trim
  var args = [
    "_lsp-query",
    "--root",
    root_dir,
    "--file",
    rel_path,
    "--method",
    method,
    "--line",
    line0.to_text,
    "--char",
    char0.to_text,
    "--",
    u.lsp_program
  ]
  for a in u.lsp_args
    args = args.append(a)
  end
  case Command.run(cmd, bin, args, 12.seconds)
    Error(ce): Error(LspCommandErr(ce.to_text))
    Ok(out):
      if not Command.ok?(out)
        err_txt = if out.stderr.trim.empty?: out.stdout else: out.stderr
        return Error(LspCommandErr(err_txt.trim))
      end
      case Json.parse(out.stdout)
        Error(je): Error(LspProtocolErr("invalid bridge JSON: #{je.to_text}"))
        Ok(doc):
          res = doc.get("result") or Json.Null
          Ok(format_lsp_bridge_result(method, rel_path, res))
      end
  end
end
