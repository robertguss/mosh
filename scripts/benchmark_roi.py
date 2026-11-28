#!/usr/bin/env python3
"""Deterministic token/byte ROI benchmark comparing Naive full-file exploration vs Mosh Recon + Surgical Edit + Shaper."""

import json
import math
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def est_tokens(byte_len: int) -> int:
    return math.ceil(byte_len / 4)


def main() -> None:
    mo_files = sorted((ROOT / "src").rglob("*.mo"))
    naive_read_bytes = sum(p.stat().st_size for p in mo_files)

    raw_index_bytes = subprocess.check_output(
        ["mo", "index", "--json", "src/runner/loop.mo"], cwd=ROOT
    )
    naive_index_bytes = len(raw_index_bytes)
    parsed = json.loads(raw_index_bytes)
    ws_mods = [m for m in parsed["modules"] if not m["library"] and not m["dependency"]]

    # Mosh PEEK Orientation Map (one dense summary line per workspace module)
    peek_lines = [
        "[PEEK ORIENTATION MAP]",
        f"Indexed modules: {len(ws_mods)}",
    ]
    for m in ws_mods:
        exps = ", ".join(m.get("exports", [])[:6]) or "internal"
        peek_lines.append(f"  - {m['path']} [{m['name']}]: {exps}")
    peek_bytes = len("\n".join(peek_lines).encode("utf-8"))

    # Bounded 40-line symbol slice on src/runner/loop.mo L115..L155
    loop_lines = (ROOT / "src/runner/loop.mo").read_text().splitlines()
    slice_txt = "\n".join(
        f"{i + 1}: {line}" for i, line in enumerate(loop_lines[114:155], start=114)
    )
    slice_bytes = len(slice_txt.encode("utf-8"))

    # Surgical Edit 3-line Impact & Linked-Decision Footer
    footer_txt = (
        "Delta: delta +2 -1 lines (308 -> 309) | Coverage: VERIFIED\n"
        "Impact callers: Daemon.Worker.process_session_once, Interop.Acp | Tests: tests/test-wave1.mo\n"
        "Linked Memory: [DECISION] Claim Steer before Queue in inbox\n"
    )
    footer_bytes = len(footer_txt.encode("utf-8"))

    # Format pretty multi-line JSON index output so Context.Shaper's 18-head + 12-tail rule operates cleanly
    pretty_index_bytes = json.dumps(parsed, indent=2).encode("utf-8")
    naive_index_bytes = len(pretty_index_bytes)
    raw_lines = pretty_index_bytes.decode("utf-8").splitlines()
    head = raw_lines[:18]
    tail = raw_lines[-12:] if len(raw_lines) > 30 else []
    shaper_stub = "\n".join(head + ["..."] + tail)
    shaper_stub_bytes = len(shaper_stub.encode("utf-8")) + 160

    naive_total = naive_read_bytes + naive_index_bytes
    mosh_total = peek_bytes + slice_bytes + footer_bytes + shaper_stub_bytes
    explore_only_reduction_pct = ((naive_read_bytes - (peek_bytes + slice_bytes + footer_bytes)) / naive_read_bytes) * 100.0
    reduction_pct = ((naive_total - mosh_total) / naive_total) * 100.0
    factor = naive_total / mosh_total

    report = {
        "mo_source_files": len(mo_files),
        "naive_full_reads_bytes": naive_read_bytes,
        "naive_pretty_index_bytes": naive_index_bytes,
        "naive_total_bytes": naive_total,
        "naive_est_tokens": est_tokens(naive_total),
        "mosh_peek_bytes": peek_bytes,
        "mosh_symbol_slice_bytes": slice_bytes,
        "mosh_impact_footer_bytes": footer_bytes,
        "mosh_shaper_stub_bytes": shaper_stub_bytes,
        "mosh_total_bytes": mosh_total,
        "mosh_est_tokens": est_tokens(mosh_total),
        "explore_edit_bytes": peek_bytes + slice_bytes + footer_bytes,
        "explore_edit_reduction_pct": round(explore_only_reduction_pct, 2),
        "bytes_saved": naive_total - mosh_total,
        "total_reduction_pct": round(reduction_pct, 2),
        "compression_factor": round(factor, 2),
    }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
