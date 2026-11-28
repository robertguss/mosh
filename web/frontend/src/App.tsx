import React, { useEffect, useState } from "react";

interface SessionMeta {
  id: string;
  title: string;
  total_cost_usd?: string;
  turn_count?: number;
}

interface WorldRec {
  world_id: string;
  workspace_path: string;
  status: string;
}

interface InertiaPayload {
  component?: string;
  props?: {
    viewer?: string;
    sessions?: SessionMeta[];
    peek?: string;
    worlds?: WorldRec[];
    memories?: Array<{ id: string; title: string; kind: string; drifted?: boolean }>;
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
  const [tab, setTab] = useState<"sessions" | "recon" | "worlds">(
    initial.component?.startsWith("Recon")
      ? "recon"
      : initial.component?.startsWith("Worlds")
        ? "worlds"
        : "sessions",
  );
  const [sessions] = useState<SessionMeta[]>(initial.props?.sessions ?? []);
  const [peek, setPeek] = useState<string>(initial.props?.peek ?? "[PEEK ORIENTATION MAP]");
  const [worlds, setWorlds] = useState<WorldRec[]>(initial.props?.worlds ?? []);
  const [steerBody, setSteerBody] = useState("");
  const [statusMsg, setStatusMsg] = useState("");

  useEffect(() => {
    void fetch("/api/orient")
      .then((r) => (r.ok ? r.json() : null))
      .then((d: { peek?: string } | null) => {
        if (d?.peek) setPeek(d.peek);
      })
      .catch(() => {});
    void fetch("/api/worlds")
      .then((r) => (r.ok ? r.json() : null))
      .then((d: { worlds?: WorldRec[] } | null) => {
        if (d?.worlds) setWorlds(d.worlds);
      })
      .catch(() => {});
  }, []);

  async function submitSteer(e: React.FormEvent): Promise<void> {
    e.preventDefault();
    const target = sessions[0]?.id ?? "default";
    if (!steerBody.trim()) return;
    const res = await fetch(`/api/sessions/${encodeURIComponent(target)}/inbox`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ kind: "steer", sender: "web-companion", body: steerBody }),
    });
    setStatusMsg(res.ok ? `Steer queued -> ${target}` : `Error HTTP ${res.status}`);
    if (res.ok) setSteerBody("");
  }

  return (
    <div className="shell">
      <header className="nav">
        <div>
          <strong>MOSH</strong>{" "}
          <span className="badge ok">{initial.props?.viewer ?? "owner@local"}</span>
        </div>
        <nav className="tabs">
          <button className={`tab ${tab === "sessions" ? "active" : ""}`} onClick={() => setTab("sessions")}>
            Sessions
          </button>
          <button className={`tab ${tab === "recon" ? "active" : ""}`} onClick={() => setTab("recon")}>
            Recon PEEK
          </button>
          <button className={`tab ${tab === "worlds" ? "active" : ""}`} onClick={() => setTab("worlds")}>
            Worlds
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
                  <strong>{s.title}</strong> ({s.id}) — turns={s.turn_count ?? 0}, ${s.total_cost_usd ?? "0"}
                </div>
              ))
            )}
          </section>
          <section className="card">
            <h3>Live Steer Interrupt</h3>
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
            </form>
            {statusMsg && <p className="mono">{statusMsg}</p>}
          </section>
        </div>
      )}

      {tab === "recon" && (
        <section className="card">
          <h3>Recon-in-MoDB PEEK Map</h3>
          <div className="mono">{peek}</div>
        </section>
      )}

      {tab === "worlds" && (
        <section className="card">
          <h3>Speculative Worlds & Claims ({worlds.length})</h3>
          {worlds.length === 0 ? (
            <p className="mono">No open speculative worlds.</p>
          ) : (
            worlds.map((w) => (
              <div key={w.world_id} className="mono">
                {w.world_id} [{w.status}] -&gt; {w.workspace_path}
              </div>
            ))
          )}
        </section>
      )}
    </div>
  );
}
