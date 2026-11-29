## Project Permission Policy Engine (`.mosh/policy.json`, `Security.Policy`):
## Loads workspace allow/ask/deny rules with glob & command-prefix matching while strictly
## enforcing non-bypassable hard invariants (`Confinement.dangerous_command?`, path confinement,
## and sensitive credential path protection) ahead of any policy rule or `--yes` flag.
module Security.Policy
expose PolicyEffect(..),
PolicyRule(..),
PolicyConfig(..),
PolicyVerdict(..),
policy_file_path,
glob_match?,
parse_policy_json,
default_policy,
load_workspace_policy,
load_workspace_policy_ro,
evaluate_tool_policy,
policy_rules_json
use Json
use Security.Confinement
use Types{ToolCall}

policy_file_path = ".mosh/policy.json"

enum PolicyEffect
  PolicyAllow
  PolicyAsk
  PolicyDeny
end

struct PolicyRule
  tool: Text
  path_glob: Option(Text)
  command_prefix: Option(Text)
  effect: PolicyEffect
  reason: Text
end

struct PolicyConfig
  rules: List(PolicyRule)
end

enum PolicyVerdict
  VerdictHardBlocked(reason: Text)
  VerdictDenied(reason: Text)
  VerdictAllowed(reason: Text)
  VerdictAsk(scope: Text, risk_level: Text, reason: Text)
  VerdictDefault
end

fn default_policy() : PolicyConfig
  PolicyConfig(rules: [])
end

fn normalize_glob_segments(raw: Text) : List(Text)
  clean = raw.trim.replace("\\", "/")
  var out = []
  for seg in clean.split("/")
    if not seg.empty? and seg != "."
      out = out.append(seg)
    end
  end
  out
end

fn char_glob_rec(pat: List(Char), p_idx: Int, text: List(Char), t_idx: Int) : Bool
  if p_idx >= pat.size
    return t_idx >= text.size
  end
  pc = pat.get(p_idx) or '\u{0000}'
  if pc == '*'
    if char_glob_rec(pat, p_idx + 1, text, t_idx)
      return true
    end
    if t_idx < text.size
      return char_glob_rec(pat, p_idx, text, t_idx + 1)
    end
    return false
  end
  if t_idx >= text.size
    return false
  end
  tc = text.get(t_idx) or '\u{0000}'
  if pc == '?' or pc == tc
    char_glob_rec(pat, p_idx + 1, text, t_idx + 1)
  else
    false
  end
end

fn seg_glob_rec(pat: List(Text), p_idx: Int, path: List(Text), t_idx: Int) : Bool
  if p_idx >= pat.size
    return t_idx >= path.size
  end
  ps = pat.get(p_idx) or ""
  if ps == "**"
    if seg_glob_rec(pat, p_idx + 1, path, t_idx)
      return true
    end
    if t_idx < path.size
      return seg_glob_rec(pat, p_idx, path, t_idx + 1)
    end
    return false
  end
  if t_idx >= path.size
    return false
  end
  ts = path.get(t_idx) or ""
  if char_glob_rec(ps.chars, 0, ts.chars, 0)
    seg_glob_rec(pat, p_idx + 1, path, t_idx + 1)
  else
    false
  end
end

## Segment-aware workspace path glob matcher supporting `*`, `?`, and `**`.
fn glob_match?(pattern: Text, path: Text) : Bool
  examples
    glob_match?("docs/**", "docs/readme.md")
    glob_match?("docs/**", "docs/sub/guide.md")
    glob_match?("src/**/*.mo", "src/main.mo")
    glob_match?("src/**/*.mo", "src/runner/loop.mo")
    glob_match?("src/*.mo", "src/main.mo")
    not glob_match?("src/*.mo", "src/runner/loop.mo")
    glob_match?("test-wave?.mo", "test-wave8.mo")
    not glob_match?("test-wave?.mo", "test-wave10.mo")
  end

  pat_norm = pattern.trim.replace("\\", "/")
  if pat_norm == "**"
    return true
  end
  pat_segs = normalize_glob_segments(pat_norm)
  path_segs = normalize_glob_segments(path)
  if pat_segs.empty?
    return path_segs.empty?
  end
  seg_glob_rec(pat_segs, 0, path_segs, 0)
end

fn non_empty_opt(raw: Option(Text)) : Option(Text)
  case raw
    Some(s):
      t = s.trim
      if t.empty?: None else: Some(t)
    None: None
  end
end

fn parse_policy_json(raw: Text) : PolicyConfig
  doc = case Json.parse(raw)
    Ok(d): d
    Error(_): return default_policy()
  end
  var rules = []
  for item in (doc.list_at("rules") or [])
    tool = (item.text_at("tool") or "*").trim.ascii_lowercase
    eff_raw = (item.text_at("effect") or "ask").trim.ascii_lowercase
    eff = if eff_raw == "allow"
      PolicyAllow
    else if eff_raw == "deny"
      PolicyDeny
    else
      PolicyAsk
    end
    pg_raw = case item.text_at("path_glob")
      Some(s): Some(s)
      None: item.text_at("path")
    end
    cp_raw = case item.text_at("command_prefix")
      Some(s): Some(s)
      None: item.text_at("command")
    end
    pg = non_empty_opt(pg_raw)
    cp = non_empty_opt(cp_raw)
    rsn = (item.text_at("reason") or "policy rule #{eff_raw} (#{tool})").trim
    if not tool.empty?
      rules = rules.append(
        PolicyRule(tool: tool, path_glob: pg, command_prefix: cp, effect: eff, reason: rsn)
      )
    end
  end
  PolicyConfig(rules: rules)
end

fn load_workspace_policy(files: Files) : PolicyConfig
  if not files.exists?(policy_file_path)
    return default_policy()
  end
  case files.read_text(policy_file_path)
    Ok(txt): parse_policy_json(txt)
    Error(_): default_policy()
  end
end

fn load_workspace_policy_ro(rf: ReadFiles) : PolicyConfig
  if not rf.exists?(policy_file_path)
    return default_policy()
  end
  case rf.read_text(policy_file_path)
    Ok(txt): parse_policy_json(txt)
    Error(_): default_policy()
  end
end

fn effect_to_text(eff: PolicyEffect) : Text
  case eff
    PolicyAllow: "allow"
    PolicyAsk: "ask"
    PolicyDeny: "deny"
  end
end

fn policy_rules_json(cfg: PolicyConfig) : Json
  var arr = []
  for r in cfg.rules
    var obj = {
      "tool": Json.String(r.tool),
      "effect": Json.String(effect_to_text(r.effect)),
      "reason": Json.String(r.reason)
    }
    case r.path_glob
      Some(pg): obj = obj.set("path_glob", Json.String(pg))
      None: Unit
    end
    case r.command_prefix
      Some(cp): obj = obj.set("command_prefix", Json.String(cp))
      None: Unit
    end
    arr = arr.append(Json.Object(obj))
  end
  Json.Array(arr)
end

fn extract_str_list(obj: Json, key: Text) : List(Text)
  var out = []
  for it in (obj.list_at(key) or [])
    case it
      Json.String(s): out = out.append(s)
      Json.Null | Json.Boolean(_) | Json.Number(_) | Json.Array(_) | Json.Object(_): Unit
    end
  end
  out
end

fn shell_chaining_present?(raw_cmd: Text) : Bool
  raw_cmd.contains?(";") or
    raw_cmd.contains?("&&") or
    raw_cmd.contains?("||") or
    raw_cmd.contains?("|") or
    raw_cmd.contains?("`") or
    raw_cmd.contains?("$(") or
    raw_cmd.contains?("\n")
end

fn check_hard_invariants(call: ToolCall, args: Json) : Option(Text)
  if call.name == "shell"
    raw_cmd = (args.text_at("command") or "").trim
    if Confinement.dangerous_command?(raw_cmd)
      return Some("hard security invariant blocked dangerous shell command: #{raw_cmd}")
    end
  else if call.name == "orient" or call.name == "symbol" or call.name == "edit"
    case args.text_at("path")
      Some(raw_p) if not raw_p.trim.empty?:
        case Confinement.resolve_under_workspace(raw_p)
          Error(ce): return Some(Confinement.to_text(ce))
          Ok(_): Unit
        end
      Some(_) | None: Unit
    end
  else if call.name == "refactor"
    for p in extract_str_list(args, "paths")
      case Confinement.resolve_under_workspace(p)
        Error(ce): return Some(Confinement.to_text(ce))
        Ok(_): Unit
      end
    end
  else if call.name == "ext"
    case args.text_at("module_path")
      Some(raw_p) if not raw_p.trim.empty?:
        case Confinement.resolve_under_workspace(raw_p)
          Error(ce): return Some(Confinement.to_text(ce))
          Ok(_): Unit
        end
      Some(_) | None: Unit
    end
  end
  None
end

fn target_paths_for_call(call: ToolCall, args: Json) : List(Text)
  if call.name == "orient" or call.name == "symbol" or call.name == "edit"
    case args.text_at("path")
      Some(p) if not p.trim.empty?:
        case Confinement.normalize_relative_path(p)
          Ok(norm): [norm]
          Error(_): [p.trim]
        end
      Some(_) | None: []
    end
  else if call.name == "refactor"
    var out = []
    for p in extract_str_list(args, "paths")
      norm = case Confinement.normalize_relative_path(p)
        Ok(n): n
        Error(_): p.trim
      end
      out = out.append(norm)
    end
    out
  else if call.name == "ext"
    case args.text_at("module_path")
      Some(p) if not p.trim.empty?:
        case Confinement.normalize_relative_path(p)
          Ok(norm): [norm]
          Error(_): [p.trim]
        end
      Some(_) | None: []
    end
  else
    []
  end
end

fn command_text_for_call(call: ToolCall, args: Json) : Text
  if call.name == "shell"
    (args.text_at("command") or "").trim
  else if call.name == "verify"
    prog = (args.text_at("program") or "").trim
    cargs = extract_str_list(args, "args")
    if prog.empty?: "" else: "#{prog} #{cargs.join(" ")}".trim
  else
    ""
  end
end

fn rule_matches?(r: PolicyRule, call: ToolCall, args: Json) : Bool
  if r.tool != "*" and r.tool != call.name.ascii_lowercase
    return false
  end
  case r.path_glob
    Some(pat):
      paths = target_paths_for_call(call, args)
      if paths.empty?
        return false
      end
      if r.effect is PolicyAllow
        if not paths.all?(fn(p) glob_match?(pat, p) end)
          return false
        end
      else
        if not paths.any?(fn(p) glob_match?(pat, p) end)
          return false
        end
      end
    None: Unit
  end
  case r.command_prefix
    Some(pfx):
      cmd_txt = command_text_for_call(call, args)
      if cmd_txt.empty?
        return false
      end
      if pfx != "*"
        if cmd_txt != pfx and not cmd_txt.starts_with?("#{pfx} ")
          return false
        end
      end
      # Never auto-allow chained shell meta-syntax via a simple command_prefix Allow rule.
      if (r.effect is PolicyAllow) and call.name == "shell" and shell_chaining_present?(cmd_txt)
        return false
      end
    None: Unit
  end
  true
end

## Evaluates `.mosh/policy.json` against `call` in fail-closed precedence:
## Hard Invariants > Deny > Ask > Allow > Default.
fn evaluate_tool_policy(cfg: PolicyConfig, call: ToolCall) : PolicyVerdict
  args = case Json.parse(call.arguments_json)
    Ok(v): v
    Error(_): Json.Object({})
  end
  case check_hard_invariants(call, args)
    Some(hard_msg): return VerdictHardBlocked(reason: hard_msg)
    None: Unit
  end

  for r in cfg.rules
    if (r.effect is PolicyDeny) and rule_matches?(r, call, args)
      return VerdictDenied(reason: r.reason)
    end
  end
  for r in cfg.rules
    if (r.effect is PolicyAsk) and rule_matches?(r, call, args)
      return VerdictAsk(scope: "policy:#{call.name}", risk_level: "medium", reason: r.reason)
    end
  end
  for r in cfg.rules
    if (r.effect is PolicyAllow) and rule_matches?(r, call, args)
      return VerdictAllowed(reason: r.reason)
    end
  end
  VerdictDefault
end
