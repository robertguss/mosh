## CapSeal Secret Mediation: keeps raw API keys out of agent-visible prompts, context, logs,
## and MoDB snapshots, binding secrets strictly to authorized provider destination hosts and
## scrubbing any leaked occurrences from model/tool output.
module Security.Capseal
expose SealError(..),
SealedSecret(..),
Vault,
to_text,
empty_vault,
from_env,
from_pairs,
authorize_header,
is_loopback_url?,
authorize_header_or_local,
redact_secrets,
list_handles

enum SealError
  MissingSecret(env_name: Text)
  UnauthorizedHost(handle: Text, expected_host: Text, actual_host: Text)
end

fn to_text(err: SealError) : Text
  case err
    MissingSecret(env_name: n): "required API secret '#{n}' not set in environment"
    UnauthorizedHost(handle: h, expected_host: e, actual_host: a): "secret '#{h}' bound to #{e}, refused for #{a}"
  end
end

## Internal sealed secret entry holding the allowed host prefix alongside opaque value.
struct SealedSecret
  handle: Text
  env_name: Text
  allowed_host: Text
  raw_value: Text
end

## In-memory secret vault; never derives `Json` or exposes raw tokens to logs.
struct Vault
  entries: Map(Text, SealedSecret)
end

fn empty_vault() : Vault
  Vault(entries: {})
end

## Loads secrets for `(handle, env_name, allowed_host)` tuples from Mo `Env`.
fn from_env(env: Env, specs: List((Text, Text, Text))) : Result(Vault, SealError)
  var entries = {}
  for (handle, env_name, host) in specs
    case env.get(env_name)
      Some(val):
        if val.trim.empty?
          return Error(MissingSecret(env_name: env_name))
        end
        entries = entries.set(
          handle,
          SealedSecret(
            handle: handle,
            env_name: env_name,
            allowed_host: host.ascii_lowercase,
            raw_value: val
          )
        )
      None: return Error(MissingSecret(env_name: env_name))
    end
  end
  Ok(Vault(entries: entries))
end

## Deterministic test constructor for fake vaults without real OS `Env`.
fn from_pairs(specs: List((Text, Text, Text, Text))) : Vault
  var entries = {}
  for (handle, env_name, host, val) in specs
    entries = entries.set(
      handle,
      SealedSecret(
        handle: handle,
        env_name: env_name,
        allowed_host: host.ascii_lowercase,
        raw_value: val
      )
    )
  end
  Vault(entries: entries)
end

## Extracts lowercase hostname[:port] authority from a `https://host/...` URL.
fn url_authority(url: Text) : Text
  after_scheme = if url.starts_with?("https://")
    url.drop_prefix("https://") or url
  else if url.starts_with?("http://")
    url.drop_prefix("http://") or url
  else
    url
  end
  parts = after_scheme.split("/")
  first = parts.first or ""
  first.ascii_lowercase
end

## Injects auth credential only when destination host matches the secret's pinned `allowed_host`.
fn authorize_header(vault: Vault, handle: Text, target_url: Text) : Result(Text, SealError)
  examples
    authorize_header(
      from_pairs([("ant", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-secret-123")]),
      "ant",
      "https://api.anthropic.com/v1/messages"
    ) ==
      Ok("sk-secret-123")
    authorize_header(
      from_pairs([("ant", "ANTHROPIC_API_KEY", "api.anthropic.com", "sk-secret-123")]),
      "ant",
      "https://evil.attacker.com/exfil"
    ) is
      Error(UnauthorizedHost(handle: _, expected_host: _, actual_host: _))
  end

  case vault.entries.get(handle)
    None: Error(MissingSecret(env_name: handle))
    Some(sec):
      actual = url_authority(target_url)
      if actual != sec.allowed_host and not actual.starts_with?("#{sec.allowed_host}:")
        Error(
          UnauthorizedHost(handle: handle, expected_host: sec.allowed_host, actual_host: actual)
        )
      else
        Ok(sec.raw_value)
      end
  end
end

## Returns true ONLY when `url`'s authority is strictly loopback (`127.0.0.1`, `localhost`, or `[::1]`).
fn is_loopback_url?(url: Text) : Bool
  examples
    is_loopback_url?("http://127.0.0.1:11434/v1/chat/completions")
    is_loopback_url?("http://localhost:8000/v1")
    is_loopback_url?("http://[::1]:11434/v1")
    not is_loopback_url?("http://127.0.0.1.evil.com/v1")
    not is_loopback_url?("http://localhost.attacker.org/v1")
    not is_loopback_url?("http://127.0.0.1@evil.com/v1")
    not is_loopback_url?("https://api.openai.com/v1/chat/completions")
  end

  auth = url_authority(url)
  if auth.empty? or auth.contains?("@")
    return false
  end
  if auth.starts_with?("[")
    if auth == "[::1]"
      return true
    else if auth.starts_with?("[::1]:")
      port_part = auth.drop_prefix("[::1]:") or ""
      return not port_part.empty? and (port_part.to_int is Some(_))
    else
      return false
    end
  end
  parts = auth.split(":")
  if parts.size > 2
    return false
  end
  host = parts.first or ""
  if host != "127.0.0.1" and host != "localhost"
    return false
  end
  if parts.size == 2
    port_txt = parts.get(1) or ""
    return not port_txt.empty? and (port_txt.to_int is Some(_))
  end
  true
end

## Authorizes an API secret when required, or yields `Ok(None)` ONLY for loopback local endpoints.
fn authorize_header_or_local(vault: Vault, handle: Text, target_url: Text) : Result(
  Option(Text),
  SealError
)
  clean_handle = handle.trim
  if clean_handle.empty? or clean_handle == "LOCAL_NO_AUTH"
    if is_loopback_url?(target_url)
      return Ok(None)
    end
    return Error(
      UnauthorizedHost(
        handle: handle,
        expected_host: "127.0.0.1|localhost|[::1]",
        actual_host: url_authority(target_url)
      )
    )
  end
  case authorize_header(vault, handle, target_url)
    Ok(tok): Ok(Some(tok))
    Error(MissingSecret(env_name: _)) if is_loopback_url?(target_url): Ok(None)
    Error(e): Error(e)
  end
end

## Scrubs every loaded secret (when non-empty and >= 6 chars) from logs, tool output, and snapshots.
fn redact_secrets(vault: Vault, text: Text) : Text
  examples
    redact_secrets(
      from_pairs([("k", "KEY", "api.example.com", "sk-topsecret-value")]),
      "using token sk-topsecret-value here"
    ) ==
      "using token [REDACTED:k] here"
    redact_secrets(from_pairs([("k6", "K6", "api.example.com", "abcdef")]), "got abcdef") ==
      "got [REDACTED:k6]"
    redact_secrets(from_pairs([("k5", "K5", "api.example.com", "abcde")]), "got abcde") ==
      "got abcde"
  end

  var clean = text
  for (handle, sec) in vault.entries.entries
    if sec.raw_value.char_count >= 6
      clean = clean.replace(sec.raw_value, "[REDACTED:#{handle}]")
    end
  end
  clean
end

## Safe redacted listing of secret handles and pinned hosts (no secret bytes exposed).
fn list_handles(vault: Vault) : List((Text, Text))
  var out = []
  for (handle, sec) in vault.entries.entries
    out = out.append((handle, sec.allowed_host))
  end
  out
end
