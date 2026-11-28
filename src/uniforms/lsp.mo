## Lazy Stdio LSP Bridge (`Content-Length` JSON-RPC 2.0):
## Encodes and parses LSP JSON-RPC messages and queries a language server lazily via `Command`
## without bloating system prompts or holding idle processes when AST/Recon suffices.
module Uniforms.Lsp
expose LspError(..),
to_text,
encode_frame,
decode_frames,
build_initialize_request,
build_position_request,
query_stdio_once
use Command
use Json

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
