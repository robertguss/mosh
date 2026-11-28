## Mosh Dynamic Information-Flow Security (`Modb.Taint`):
## Prevents the Lethal Trifecta (Private Data + Untrusted Content + External Exfiltration)
## by enforcing monotonic per-session taint and blocking untrusted-to-exfil transitions.
module Store.Taint
expose sensitivity_policy,
taint_policy,
ensure_session,
fork_session,
record_untrusted,
record_sensitive,
check_action,
session_tainted?
use Modb.Ledger{Db}
use Modb.Policy
use Modb.Taint

fn sensitivity_policy() : Policy.SensitivityPolicy
  Policy.policy().with_default_clearance(Policy.Confidential).with_default_bucket_sensitivity(
    Policy.Public
  ).with_bucket_sensitivity("mosh_secrets", Policy.Secret).with_bucket_sensitivity(
    "mosh_workspace",
    Policy.Internal
  ).with_scope_sensitivity("secret_vault", Policy.Secret).with_scope_sensitivity(
    "workspace",
    Policy.Internal
  ).with_scope_sensitivity("external_web", Policy.Public)
end

fn taint_policy() : Taint.TaintPolicy
  Taint.taint_policy().with_bucket_trust("mosh_external", Taint.Untrusted).with_scope_trust(
    "external_web",
    Taint.Untrusted
  ).with_max_sensitivity_when_tainted(Policy.Public).with_exfil_sink("mosh_external_outbox")
    .with_external_action("shell_network").with_external_action("secret_read").with_external_action(
      "http_egress"
    ).with_external_action("web_fetch").with_block_write_down(true)
end

fn ensure_session(db: Db, session_id: Text, now: Time) : Result(
  (Db, Taint.TaintSession),
  Taint.TaintError
)
  Taint.ensure_session(db, session_id, "mosh:agent", None, now)
end

fn fork_session(db: Db, parent_session_id: Text, child_session_id: Text, now: Time) : Result(
  (Db, Taint.TaintSession),
  Taint.TaintError
)
  Taint.fork_session(db, parent_session_id, child_session_id, "mosh:subagent", None, now)
end

fn record_untrusted(db: Db, session_id: Text, source: Text, now: Time) : Result(
  (Db, Taint.TaintSession),
  Taint.TaintError
)
  Taint.record_untrusted_read(db, session_id, source, now)
end

fn record_sensitive(db: Db, session_id: Text, level: Policy.Sensitivity, source: Text, now: Time) : Result(
  (Db, Taint.TaintSession),
  Taint.TaintError
)
  Taint.record_sensitive_read(db, session_id, level, source, now)
end

fn check_action(db: Db, session_id: Text, action_name: Text, now: Time) : Result(
  (Db, Taint.TaintSession),
  Taint.TaintError
)
  Taint.authorize_action(db, sensitivity_policy(), taint_policy(), session_id, action_name, now)
end

fn session_tainted?(sess: Taint.TaintSession) : Bool
  sess.untrusted_tainted
end
