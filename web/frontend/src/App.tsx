import React, { useEffect, useState } from "react";

interface SessionMeta {
  id: string;
  title: string;
  total_cost_usd?: string;
  turn_count?: number;
}

interface TurnEventRec {
  session_id: string;
  seq: number;
  kind: string;
  summary: string;
  tainted?: boolean;
  "tainted?"?: boolean;
}

interface WorldRec {
  world_id: string;
  workspace_path: string;
  status: string;
}

interface PendingApprovalItem {
  id: string;
  tool_name: string;
  risk_level: string;
  risk_reason: string;
  args_json?: string;
  status: string;
}

interface SpeculationBranchItem {
  world_id: string;
  label: string;
  status: string;
  "verify_passed?"?: boolean;
  verify_passed?: boolean;
  diff_summary?: string;
  spent_usd?: string;
}

interface SpeculationItem {
  id: string;
  session_id: string;
  prompt: string;
  branches: SpeculationBranchItem[];
  winner_world_id?: string | null;
  status: string;
}

interface DelegationItem {
  id: string;
  parent_session_id: string;
  child_session_id: string;
  role: string;
  prompt: string;
  budget_usd?: string;
  world_id?: string | null;
  depth?: number;
  status: string;
  summary?: string;
  cost_usd?: string;
  "tainted?"?: boolean;
  tainted?: boolean;
}

interface ExtensionItem {
  id: string;
  module_path: string;
  sha256: string;
  capabilities: string[];
  exports: string[];
  risk_level: string;
  proposal_id?: string | null;
  "approved?"?: boolean;
  approved?: boolean;
  approved_by?: string;
  "active?"?: boolean;
  active?: boolean;
  updated_at?: string;
}

interface WorldDiffState {
  world_id: string;
  summary: string;
  diff: string;
}

interface MemoryHit {
  id: string;
  title: string;
  kind: string;
  content?: string;
  "drifted?"?: boolean;
  drifted?: boolean;
}

interface CrawlReport {
  files_scanned: number;
  files_updated: number;
  files_skipped_unchanged: number;
  symbols_indexed: number;
  edges_indexed: number;
  test_links_created?: number;
}

interface InertiaPayload {
  component?: string;
  props?: {
    viewer?: string;
    sessions?: SessionMeta[];
    peek?: string;
    worlds?: WorldRec[];
    memories?: MemoryHit[];
    delegations?: DelegationItem[];
    extensions?: ExtensionItem[];
  };
}

function readInitialInertia(): InertiaPayload {
  const el = document.getElementById("app");
  const raw = el?.getAttribute("data-page");
  if (!raw) return { component: "Sessions/Index", props: {} };
  try {
    return JSON.parse(raw) as InertiaPayload;
  } catch {
    return { component: "Sessions/Index", props: {} };
  }
}

export function App(): React.ReactElement {
  const initial = readInitialInertia();
  const [tab, setTab] = useState<"sessions" | "recon" | "worlds" | "extensions">(
    initial.component?.startsWith("Recon")
      ? "recon"
      : initial.component?.startsWith("Worlds")
        ? "worlds"
        : initial.component?.startsWith("Extensions")
          ? "extensions"
          : "sessions",
  );
  const [sessions, setSessions] = useState<SessionMeta[]>(initial.props?.sessions ?? []);
  const [activeSessionId, setActiveSessionId] = useState<string>(
    initial.props?.sessions?.[0]?.id ?? "default",
  );
  const [events, setEvents] = useState<TurnEventRec[]>([]);
  const [sseLive, setSseLive] = useState(false);
  const [peek, setPeek] = useState<string>(initial.props?.peek ?? "[PEEK ORIENTATION MAP]");
  const [worlds, setWorlds] = useState<WorldRec[]>(initial.props?.worlds ?? []);
  const [memories, setMemories] = useState<MemoryHit[]>(initial.props?.memories ?? []);
  const [memoryQuery, setMemoryQuery] = useState("");
  const [indexing, setIndexing] = useState(false);
  const [crawlSummary, setCrawlSummary] = useState("");
  const [steerBody, setSteerBody] = useState("");
  const [statusMsg, setStatusMsg] = useState("");
  const [liveStream, setLiveStream] = useState("");
  const [liveTools, setLiveTools] = useState<
    Array<{ call_id: string; name: string; done: boolean; ok: boolean; summary: string }>
  >([]);
  const [approvals, setApprovals] = useState<PendingApprovalItem[]>([]);
  const [speculations, setSpeculations] = useState<SpeculationItem[]>([]);
  const [delegations, setDelegations] = useState<DelegationItem[]>(
    initial.props?.delegations ?? [],
  );
  const [extensions, setExtensions] = useState<ExtensionItem[]>(
    initial.props?.extensions ?? [],
  );
  const [selectedDiff, setSelectedDiff] = useState<WorldDiffState | null>(null);
  const [busyAction, setBusyAction] = useState(false);

  async function refreshOrient(): Promise<void> {
    try {
      const r = await fetch("/api/orient");
      if (!r.ok) return;
      const d = (await r.json()) as { peek?: string };
      if (d.peek) setPeek(d.peek);
    } catch {
      // Ignore transient daemon poll error
    }
  }

  async function refreshWorlds(): Promise<void> {
    try {
      const r = await fetch("/api/worlds");
      if (!r.ok) return;
      const d = (await r.json()) as { worlds?: WorldRec[] };
      if (d.worlds) setWorlds(d.worlds);
    } catch {
      // Ignore transient daemon poll error
    }
  }

  async function refreshExtensions(): Promise<void> {
    try {
      const r = await fetch("/api/extensions");
      if (!r.ok) return;
      const d = (await r.json()) as { extensions?: ExtensionItem[] };
      if (d.extensions) setExtensions(d.extensions);
    } catch {
      // Ignore transient daemon poll error
    }
  }

  async function refreshSessionsAndEvents(sid: string): Promise<void> {
    try {
      const rs = await fetch("/api/sessions");
      if (rs.ok) {
        const ds = (await rs.json()) as { sessions?: SessionMeta[] };
        if (ds.sessions) {
          setSessions(ds.sessions);
          if (ds.sessions.length > 0 && !ds.sessions.some((s) => s.id === sid)) {
            setActiveSessionId(ds.sessions[0].id);
          }
        }
      }
      const re = await fetch(`/api/sessions/${encodeURIComponent(sid)}/events`);
      if (re.ok) {
        const de = (await re.json()) as { events?: TurnEventRec[] };
        if (de.events) setEvents(de.events);
      }
      const ra = await fetch(`/api/sessions/${encodeURIComponent(sid)}/approvals`);
      if (ra.ok) {
        const da = (await ra.json()) as { approvals?: PendingApprovalItem[] };
        setApprovals((da.approvals ?? []).filter((a) => a.status === "pending"));
      }
      const rsp = await fetch(`/api/sessions/${encodeURIComponent(sid)}/speculations`);
      if (rsp.ok) {
        const dsp = (await rsp.json()) as { speculations?: SpeculationItem[] };
        if (dsp.speculations) setSpeculations(dsp.speculations);
      }
      const rdl = await fetch(`/api/sessions/${encodeURIComponent(sid)}/delegations`);
      if (rdl.ok) {
        const ddl = (await rdl.json()) as { delegations?: DelegationItem[] };
        if (ddl.delegations) setDelegations(ddl.delegations);
      } else {
        setDelegations([]);
      }
    } catch {
      // Ignore transient daemon poll error
    }
  }

  useEffect(() => {
    void refreshOrient();
    void refreshWorlds();
    void refreshExtensions();
    void refreshSessionsAndEvents(activeSessionId);
  }, [activeSessionId]);

  useEffect(() => {
    setLiveStream("");
    setLiveTools([]);
    if (typeof EventSource === "undefined") return;
    const es = new EventSource(
      `/api/sessions/${encodeURIComponent(activeSessionId)}/stream?live_only=1`,
    );
    es.onopen = () => setSseLive(true);
    es.onerror = () => setSseLive(false);

    const onTurn = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as TurnEventRec;
        setEvents((prev) =>
          prev.some((p) => p.seq === parsed.seq) ? prev : [...prev, parsed],
        );
      } catch {
        // Ignore non-JSON heartbeat
      }
    };
    const onTokenDelta = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as { delta?: string };
        if (parsed.delta) {
          setLiveStream((prev) => prev + parsed.delta);
        }
      } catch {
        // Ignore malformed delta
      }
    };
    const onToolStart = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as {
          call_id?: string;
          name?: string;
          args_preview?: string;
        };
        setLiveTools((prev) => [
          ...prev,
          {
            call_id: parsed.call_id ?? "",
            name: parsed.name ?? "tool",
            done: false,
            ok: true,
            summary: parsed.args_preview ?? "",
          },
        ]);
        setStatusMsg(`Running tool: ${parsed.name ?? "tool"}...`);
      } catch {
        // Ignore malformed payload
      }
    };
    const onToolDone = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as {
          call_id?: string;
          name?: string;
          ok?: boolean;
          summary?: string;
        };
        setLiveTools((prev) =>
          prev.map((item) =>
            (parsed.call_id && item.call_id === parsed.call_id) ||
            (!item.done && item.name === parsed.name)
              ? {
                  ...item,
                  done: true,
                  ok: parsed.ok ?? true,
                  summary: parsed.summary ?? item.summary,
                }
              : item,
          ),
        );
      } catch {
        // Ignore malformed payload
      }
    };
    const onGovLoaded = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as { files?: string[] };
        if (parsed.files?.length) {
          setStatusMsg(`Auto-loaded governance: ${parsed.files.join(", ")}`);
        }
      } catch {
        // Ignore malformed payload
      }
    };
    const onStepDone = () => {
      setLiveStream("");
      void refreshSessionsAndEvents(activeSessionId);
    };
    const onTurnDone = () => {
      setLiveStream("");
      setLiveTools([]);
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Live SSE: Turn completed");
    };
    const onIndexed = () => {
      void refreshOrient();
      setStatusMsg("Live SSE: Recon index refreshed");
    };
    const onWorld = () => {
      void refreshWorlds();
      setStatusMsg("Live SSE: Speculative worlds updated");
    };
    const onInbox = () => {
      setStatusMsg("Live SSE: Inbox message queued");
    };
    const onApprovalRequested = () => {
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Approval required — review pending prompt above");
    };
    const onApprovalDecided = () => {
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Approval decision recorded");
    };
    const onTurnCancelling = () => {
      setStatusMsg("Cancelling active turn...");
    };
    const onTurnCancelled = () => {
      setLiveStream("");
      setLiveTools([]);
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Turn cancelled");
    };
    const onSteerApplied = () => {
      setStatusMsg("Live SSE: Mid-turn steer injected");
    };
    const onFolioFolded = () => {
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Live SSE: Context folio folded");
    };
    const onSpeculateUpdated = () => {
      void refreshWorlds();
      void refreshSessionsAndEvents(activeSessionId);
      setStatusMsg("Live SSE: Speculation branch updated");
    };
    const onDelegationEvent = (ev: MessageEvent<string>) => {
      try {
        const parsed = JSON.parse(ev.data) as DelegationItem;
        if (parsed.id) {
          setDelegations((prev) =>
            prev.some((d) => d.id === parsed.id)
              ? prev.map((d) => (d.id === parsed.id ? parsed : d))
              : [...prev, parsed],
          );
          setStatusMsg(`Sub-agent ${parsed.role} (${parsed.id}): ${parsed.status}`);
        }
      } catch {
        // Ignore malformed payload
      }
    };
    const onExtensionUpdated = () => {
      void refreshExtensions();
      setStatusMsg("Live SSE: Extension registry updated");
    };

    es.addEventListener("mosh.turn", onTurn as EventListener);
    es.addEventListener("mosh.token.delta", onTokenDelta as EventListener);
    es.addEventListener("mosh.tool.start", onToolStart as EventListener);
    es.addEventListener("mosh.tool.done", onToolDone as EventListener);
    es.addEventListener("mosh.governance.loaded", onGovLoaded as EventListener);
    es.addEventListener("mosh.step.done", onStepDone);
    es.addEventListener("mosh.turn.done", onTurnDone);
    es.addEventListener("mosh.turn.cancelling", onTurnCancelling);
    es.addEventListener("mosh.turn.cancelled", onTurnCancelled);
    es.addEventListener("mosh.steer.applied", onSteerApplied);
    es.addEventListener("mosh.approval.requested", onApprovalRequested);
    es.addEventListener("mosh.approval.decided", onApprovalDecided);
    es.addEventListener("mosh.folio.folded", onFolioFolded);
    es.addEventListener("mosh.speculate.updated", onSpeculateUpdated);
    es.addEventListener("mosh.delegation.started", onDelegationEvent as EventListener);
    es.addEventListener("mosh.delegation.completed", onDelegationEvent as EventListener);
    es.addEventListener("mosh.extension.updated", onExtensionUpdated);
    es.addEventListener("mosh.recon.indexed", onIndexed);
    es.addEventListener("mosh.world.landed", onWorld);
    es.addEventListener("mosh.world.dropped", onWorld);
    es.addEventListener("mosh.inbox", onInbox);
    return () => {
      es.close();
      setSseLive(false);
    };
  }, [activeSessionId]);

  async function submitSteer(e: React.FormEvent): Promise<void> {
    e.preventDefault();
    if (!steerBody.trim()) return;
    const target = activeSessionId || "default";
    const res = await fetch(`/api/sessions/${encodeURIComponent(target)}/inbox`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ kind: "steer", sender: "web-companion", body: steerBody }),
    });
    setStatusMsg(res.ok ? `Steer queued -> ${target}` : `Error HTTP ${res.status}`);
    if (res.ok) setSteerBody("");
  }

  async function triggerIndex(): Promise<void> {
    setIndexing(true);
    setCrawlSummary("");
    try {
      const res = await fetch("/api/index", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ max_files: 500 }),
      });
      if (!res.ok) {
        setStatusMsg(`Index failed HTTP ${res.status}`);
        return;
      }
      const data = (await res.json()) as {
        report?: CrawlReport;
        uniforms_count?: number;
        peek?: string;
      };
      if (data.peek) setPeek(data.peek);
      if (data.report) {
        setCrawlSummary(
          `Scanned ${data.report.files_scanned} | Updated ${data.report.files_updated} | Skipped ${data.report.files_skipped_unchanged} | Symbols ${data.report.symbols_indexed} | Edges ${data.report.edges_indexed} | Uniforms ${data.uniforms_count ?? 0}`,
        );
      }
    } finally {
      setIndexing(false);
    }
  }

  async function searchMemories(e: React.FormEvent): Promise<void> {
    e.preventDefault();
    const res = await fetch(`/app/search?q=${encodeURIComponent(memoryQuery.trim())}`);
    if (!res.ok) {
      setStatusMsg(`Memory search failed HTTP ${res.status}`);
      return;
    }
    const data = (await res.json()) as { results?: MemoryHit[] };
    setMemories(data.results ?? []);
  }

  async function actOnWorld(worldId: string, action: "land" | "drop"): Promise<void> {
    const res = await fetch(`/api/worlds/${encodeURIComponent(worldId)}/${action}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ principal: "owner", reason: `web ${action}` }),
    });
    setStatusMsg(
      res.ok ? `World ${worldId} -> ${action}ed` : `World ${action} HTTP ${res.status}`,
    );
    await refreshWorlds();
  }

  async function actOnExtension(id: string, action: "approve" | "disable"): Promise<void> {
    setBusyAction(true);
    try {
      const payload =
        action === "approve"
          ? { reviewer: "owner", is_admin: true }
          : { reviewer: "owner" };
      const res = await fetch(`/api/extensions/${encodeURIComponent(id)}/${action}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      setStatusMsg(
        res.ok ? `Extension ${id} -> ${action}d` : `Extension ${action} HTTP ${res.status}`,
      );
      await refreshExtensions();
    } finally {
      setBusyAction(false);
    }
  }

  async function cancelTurn(): Promise<void> {
    const target = activeSessionId || "default";
    const res = await fetch(`/api/sessions/${encodeURIComponent(target)}/cancel`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: "{}",
    });
    setStatusMsg(res.ok ? `Cancelling active turn -> ${target}` : `Cancel HTTP ${res.status}`);
  }

  async function decideApproval(
    approvalId: string,
    decision: "allow_once" | "allow_session" | "deny",
  ): Promise<void> {
    setBusyAction(true);
    try {
      const target = activeSessionId || "default";
      const res = await fetch(
        `/api/sessions/${encodeURIComponent(target)}/approvals/${encodeURIComponent(approvalId)}`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ decision, approver: "owner" }),
        },
      );
      setStatusMsg(res.ok ? `Approval ${approvalId}: ${decision}` : `Approval HTTP ${res.status}`);
      await refreshSessionsAndEvents(target);
    } finally {
      setBusyAction(false);
    }
  }

  async function viewWorldDiff(worldId: string): Promise<void> {
    const res = await fetch(`/api/worlds/${encodeURIComponent(worldId)}/diff`);
    if (!res.ok) {
      setStatusMsg(`Diff failed HTTP ${res.status}`);
      return;
    }
    const data = (await res.json()) as WorldDiffState;
    setSelectedDiff(data);
  }

  async function landSpecWinner(worldId: string, specId: string): Promise<void> {
    setBusyAction(true);
    try {
      const res = await fetch(`/api/worlds/${encodeURIComponent(worldId)}/land`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ principal: "owner", spec_id: specId, reason: "web land winner" }),
      });
      setStatusMsg(res.ok ? `Landed winner ${worldId}` : `Land HTTP ${res.status}`);
      await refreshWorlds();
      await refreshSessionsAndEvents(activeSessionId);
    } finally {
      setBusyAction(false);
    }
  }

  return (
    <div className="shell">
      <header className="nav">
        <div>
          <strong>MOSH</strong>{" "}
          <span className="badge ok">{initial.props?.viewer ?? "owner@local"}</span>{" "}
          <span className={`badge ${sseLive ? "ok" : ""}`}>
            {sseLive ? "SSE LIVE" : "SSE SYNC"}
          </span>
        </div>
        <nav className="tabs">
          <button
            className={`tab ${tab === "sessions" ? "active" : ""}`}
            onClick={() => setTab("sessions")}
          >
            Sessions
          </button>
          <button
            className={`tab ${tab === "recon" ? "active" : ""}`}
            onClick={() => setTab("recon")}
          >
            Recon PEEK
          </button>
          <button
            className={`tab ${tab === "worlds" ? "active" : ""}`}
            onClick={() => setTab("worlds")}
          >
            Worlds
          </button>
          <button
            className={`tab ${tab === "extensions" ? "active" : ""}`}
            onClick={() => setTab("extensions")}
          >
            Extensions ({extensions.length})
          </button>
          <a className="tab" href="/app/backup">
            Verified Backup
          </a>
        </nav>
      </header>

      {tab === "sessions" && (
        <div className="grid">
          <section className="card">
            <h3>Active Sessions ({sessions.length})</h3>
            {sessions.length === 0 ? (
              <p className="mono">No sessions yet. Enqueue a steer below or launch via CLI.</p>
            ) : (
              sessions.map((s) => (
                <div key={s.id} style={{ marginBottom: 8 }}>
                  <button
                    className={`tab ${s.id === activeSessionId ? "active" : ""}`}
                    onClick={() => setActiveSessionId(s.id)}
                  >
                    {s.title} ({s.id}) — turns={s.turn_count ?? 0}, ${s.total_cost_usd ?? "0"}
                  </button>
                </div>
              ))
            )}
          </section>
          <section className="card">
            <h3>Live Steer &amp; Turn Control ({activeSessionId})</h3>
            <form onSubmit={(e) => void submitSteer(e)} style={{ display: "flex", gap: 8 }}>
              <input
                type="text"
                placeholder="/steer focus on unit test failures..."
                value={steerBody}
                onChange={(e) => setSteerBody(e.target.value)}
              />
              <button className="primary" type="submit">
                Steer
              </button>
              <button className="tab" type="button" onClick={() => void cancelTurn()}>
                Cancel Turn
              </button>
            </form>
            {statusMsg && <p className="mono">{statusMsg}</p>}
          </section>
          {approvals.length > 0 && (
            <section className="card" style={{ gridColumn: "1 / -1", borderColor: "#d97706" }}>
              <h3>Pending Approvals ({approvals.length})</h3>
              {approvals.map((ap) => (
                <div key={ap.id} style={{ marginBottom: 10 }}>
                  <div className="mono">
                    <strong>[{ap.tool_name}]</strong> ({ap.risk_level}) — {ap.risk_reason}
                  </div>
                  <div style={{ display: "flex", gap: 8, marginTop: 6 }}>
                    <button
                      className="primary"
                      disabled={busyAction}
                      onClick={() => void decideApproval(ap.id, "allow_once")}
                    >
                      Allow Once
                    </button>
                    <button
                      className="tab"
                      disabled={busyAction}
                      onClick={() => void decideApproval(ap.id, "allow_session")}
                    >
                      Allow Session
                    </button>
                    <button
                      className="tab"
                      disabled={busyAction}
                      onClick={() => void decideApproval(ap.id, "deny")}
                    >
                      Deny
                    </button>
                  </div>
                </div>
              ))}
            </section>
          )}
          {(liveStream || liveTools.length > 0) && (
            <section className="card" style={{ gridColumn: "1 / -1" }}>
              <h3>Live Streaming Output ({activeSessionId})</h3>
              {liveTools.map((t, idx) => (
                <div key={`${t.call_id}-${idx}`} className="mono">
                  {t.done ? (t.ok ? "✓" : "✗") : "⚙"} [{t.name}] {t.summary}
                </div>
              ))}
              {liveStream && (
                <pre className="mono" style={{ whiteSpace: "pre-wrap", marginTop: 8 }}>
                  {liveStream}▌
                </pre>
              )}
            </section>
          )}
          <section className="card" style={{ gridColumn: "1 / -1" }}>
            <h3>Child Delegations ({delegations.length})</h3>
            {delegations.length === 0 ? (
              <p className="mono">No scoped sub-agent delegations recorded for {activeSessionId}.</p>
            ) : (
              delegations.map((d) => {
                const tainted = d.tainted ?? d["tainted?"] ?? false;
                return (
                  <div
                    key={d.id}
                    className="mono"
                    style={{
                      marginBottom: 8,
                      paddingLeft: (Math.max(1, d.depth ?? 1) - 1) * 18,
                    }}
                  >
                    <strong>
                      [{d.role}] {d.id}
                    </strong>{" "}
                    [{d.status}] | cost=${d.cost_usd ?? "0"} / cap=${d.budget_usd ?? "0"}
                    {d.world_id ? ` | world=${d.world_id}` : ""}
                    {tainted ? " [TAINTED]" : ""} — {d.prompt}
                    {d.summary ? (
                      <div style={{ opacity: 0.8, marginTop: 2 }}>{d.summary}</div>
                    ) : null}
                  </div>
                );
              })
            )}
          </section>
          <section className="card" style={{ gridColumn: "1 / -1" }}>
            <h3>Live SSE Stream ({events.length} events)</h3>
            {events.length === 0 ? (
              <p className="mono">No turn events recorded yet for {activeSessionId}.</p>
            ) : (
              events.map((ev) => (
                <div key={ev.seq} className="mono">
                  #{ev.seq} [{ev.kind}] {ev.summary}
                  {(ev.tainted ?? ev["tainted?"]) ? " [TAINTED]" : ""}
                </div>
              ))
            )}
          </section>
        </div>
      )}

      {tab === "recon" && (
        <div className="grid">
          <section className="card" style={{ gridColumn: "1 / -1" }}>
            <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
              <h3>Recon-in-MoDB PEEK Map</h3>
              <button
                className="primary"
                disabled={indexing}
                onClick={() => void triggerIndex()}
              >
                {indexing ? "Indexing..." : "Re-index Workspace"}
              </button>
            </div>
            {crawlSummary && <p className="mono">{crawlSummary}</p>}
            <pre className="mono" style={{ whiteSpace: "pre-wrap" }}>{peek}</pre>
          </section>
          <section className="card" style={{ gridColumn: "1 / -1" }}>
            <h3>Verified Memory Search (MoDB FTS5)</h3>
            <form onSubmit={(e) => void searchMemories(e)} style={{ display: "flex", gap: 8 }}>
              <input
                type="text"
                placeholder="Search verified invariants & architecture decisions..."
                value={memoryQuery}
                onChange={(e) => setMemoryQuery(e.target.value)}
              />
              <button className="primary" type="submit">
                Search
              </button>
            </form>
            <div style={{ marginTop: 12 }}>
              {memories.length === 0 ? (
                <p className="mono">No matching verified memories.</p>
              ) : (
                memories.map((m) => (
                  <div key={m.id} className="mono" style={{ marginBottom: 6 }}>
                    <strong>{m.title}</strong> [{m.kind}]{" "}
                    {(m.drifted ?? m["drifted?"]) ? "(DRIFTED)" : "(VERIFIED)"}
                    {m.content ? ` — ${m.content}` : ""}
                  </div>
                ))
              )}
            </div>
          </section>
        </div>
      )}

      {tab === "worlds" && (
        <div className="grid">
          <section className="card">
            <h3>Speculative Worlds &amp; Claims ({worlds.length})</h3>
            {worlds.length === 0 ? (
              <p className="mono">No open speculative worlds.</p>
            ) : (
              worlds.map((w) => (
                <div
                  key={w.world_id}
                  className="mono"
                  style={{ display: "flex", gap: 8, alignItems: "center", marginBottom: 8 }}
                >
                  <span>
                    {w.world_id} [{w.status}] -&gt; {w.workspace_path}
                  </span>
                  <button className="tab" onClick={() => void viewWorldDiff(w.world_id)}>
                    View Diff
                  </button>
                  {w.status === "open" && (
                    <>
                      <button
                        className="primary"
                        onClick={() => void actOnWorld(w.world_id, "land")}
                      >
                        Land
                      </button>
                      <button
                        className="tab"
                        onClick={() => void actOnWorld(w.world_id, "drop")}
                      >
                        Drop
                      </button>
                    </>
                  )}
                </div>
              ))
            )}
            {statusMsg && <p className="mono">{statusMsg}</p>}
          </section>
          <section className="card">
            <h3>Parallel Speculations ({speculations.length})</h3>
            {speculations.length === 0 ? (
              <p className="mono">Run `mosh speculate "..."` or `/speculate` in TUI.</p>
            ) : (
              speculations.map((sp) => (
                <div key={sp.id} className="mono" style={{ marginBottom: 10 }}>
                  <div>
                    <strong>{sp.id}</strong> [{sp.status}] — {sp.prompt}
                  </div>
                  {sp.branches.map((br) => {
                    const verified = br.verify_passed ?? br["verify_passed?"] ?? false;
                    return (
                      <div
                        key={br.world_id}
                        style={{ display: "flex", gap: 8, alignItems: "center", marginTop: 4 }}
                      >
                        <span>
                          {br.label} ({br.world_id}) [{br.status} | {verified ? "PASS" : "FAIL"} |{" "}
                          {br.diff_summary ?? ""}]
                        </span>
                        <button className="tab" onClick={() => void viewWorldDiff(br.world_id)}>
                          Diff
                        </button>
                        {sp.status === "open" && br.status !== "dropped" && (
                          <button
                            className="primary"
                            disabled={busyAction}
                            onClick={() => void landSpecWinner(br.world_id, sp.id)}
                          >
                            Land Winner
                          </button>
                        )}
                      </div>
                    );
                  })}
                </div>
              ))
            )}
          </section>
          {selectedDiff && (
            <section className="card" style={{ gridColumn: "1 / -1" }}>
              <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                <h3>
                  World Diff: {selectedDiff.world_id} ({selectedDiff.summary})
                </h3>
                <button className="tab" onClick={() => setSelectedDiff(null)}>
                  Close
                </button>
              </div>
              <pre className="mono" style={{ whiteSpace: "pre-wrap" }}>
                {selectedDiff.diff || "(no diff changes)"}
              </pre>
            </section>
          )}
        </div>
      )}

      {tab === "extensions" && (
        <div className="grid">
          <section className="card" style={{ gridColumn: "1 / -1" }}>
            <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
              <h3>Verifiable Self-Growing Extensions ({extensions.length})</h3>
              <button className="tab" onClick={() => void refreshExtensions()}>
                Refresh
              </button>
            </div>
            {extensions.length === 0 ? (
              <p className="mono">
                No extensions proposed yet. Use the `ext` tool or `mosh ext propose &lt;id&gt;
                &lt;path&gt;`.
              </p>
            ) : (
              extensions.map((ext) => {
                const isApproved = ext.approved ?? ext["approved?"] ?? false;
                const isActive = ext.active ?? ext["active?"] ?? false;
                const statusLabel = isActive ? "ACTIVE" : isApproved ? "DISABLED" : "PENDING";
                const shortSha = (ext.sha256 ?? "").slice(0, 12);
                const caps = ext.capabilities?.length ? ext.capabilities.join(", ") : "pure";
                return (
                  <div
                    key={ext.id}
                    className="mono"
                    style={{
                      display: "flex",
                      justifyContent: "space-between",
                      alignItems: "center",
                      gap: 8,
                      padding: "6px 0",
                      borderBottom: "1px solid #222",
                    }}
                  >
                    <div>
                      <strong>{ext.id}</strong>{" "}
                      <span className={`badge ${isActive ? "ok" : ""}`}>{statusLabel}</span>{" "}
                      <span className="badge">risk:{ext.risk_level}</span> [{caps}]{" "}
                      <code>{ext.module_path}</code> (sha256={shortSha})
                    </div>
                    <div style={{ display: "flex", gap: 6 }}>
                      {!isActive && (
                        <button
                          className="primary"
                          disabled={busyAction}
                          onClick={() => void actOnExtension(ext.id, "approve")}
                        >
                          Approve
                        </button>
                      )}
                      {isActive && (
                        <button
                          className="tab"
                          disabled={busyAction}
                          onClick={() => void actOnExtension(ext.id, "disable")}
                        >
                          Disable
                        </button>
                      )}
                    </div>
                  </div>
                );
              })
            )}
            {statusMsg && <p className="mono">{statusMsg}</p>}
          </section>
        </div>
      )}
    </div>
  );
}
