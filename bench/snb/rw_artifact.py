# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Fold the read-write runs (readwrite.py, one JSON each) into one
artifact and print its tables.

    .venv/bin/python rw_artifact.py --out ../comparisons/snb_read_write_sf100.json \
        r0=runs/r0.json r10=runs/r10.json r50=runs/r50.json

The artifact keeps every run's summary, writer tallies, final-state
check and disclosure, and drops the raw samples' row counts to a
count per run.  The tables are the harness's own figures (the p50 and
p95 the harness computed), never retyped -- the ratios to fresh too,
generated here from those figures so no prose has to compute one.

What was checked is its own table: a per-sample mismatch count means
something only for samples the row path (the SQL path, every fast
path off) answered, and a run whose
samples were never checked shows "unchecked", not 0.
"""
import argparse
import json
import os
import statistics
import time

ORDER = ["fresh", "node_epoch_stale", "under_cap", "over_cap", "dropped", "unloaded"]


GROWTH_BUCKET = 20000   # delta entries per bucket of the growth table


def growth(samples):
    """Per query, the SQL path's median latency by bucket of the delta's
    size at the sample: the per-statement cost that grows with the delta
    is the figure this table shows."""
    out = {}
    for s in samples:
        if s.get("path") != "sql" or not s.get("latency_ms"):
            continue
        b = int(s.get("delta_pending") or 0) // GROWTH_BUCKET * GROWTH_BUCKET
        out.setdefault(s["query"], {}).setdefault(str(b), []).append(s["latency_ms"])
    # The summary's median (readwrite.summarize), so the two tables agree
    # on the same samples.
    return {q: {b: dict(p50_ms=round(statistics.median(v), 1), n=len(v))
                for b, v in bs.items()}
            for q, bs in out.items()}


def _final_disagreed(final):
    if not final or "queries" not in final:
        return None
    return sum(1 for v in final["queries"].values() if v.get("same") is False)


def _checks(r):
    """(sample mismatches, final mismatches, total) for a run, null where
    nothing was checked.  A run from before the harness kept them apart
    carries one total that counted unchecked samples as clean; it is split
    here by the same rule."""
    truth = r.get("truth_checked") or 0
    final = _final_disagreed(r.get("final_state"))
    if "sample_mismatches" in r:
        sample = r["sample_mismatches"]
    elif truth:
        sample = (r.get("mismatches") or 0) - (final or 0)
    else:
        sample = None
    parts = [m for m in (sample, final) if m is not None]
    return sample, final, (sum(parts) if parts else None)


def _summary_checked(summary, truth_checked):
    """A summary from before per-bucket check counts: every bucket of a run
    that checked no sample is unchecked (null), not clean (0)."""
    out = {}
    for q, paths in summary.items():
        for path, regs in paths.items():
            for reg, e in regs.items():
                e = dict(e)
                if "checked" not in e:
                    if not truth_checked:
                        e["checked"] = 0
                        e["mismatches"] = None
                    else:
                        e["checked"] = None
                out.setdefault(q, {}).setdefault(path, {})[reg] = e
    return out


def fold(runs):
    """The artifact's date is its newest run's, not the fold's: a re-fold of
    old runs is not a new measurement, and scripts/ci/verify-instruments.sh
    compares this date with the last commit to the files that decide
    which fast paths serve under pending writes."""
    art = dict(date=None, workload="based on LDBC SNB Interactive (unofficial)",
               runs={})
    dates = []
    for label, path in runs:
        with open(path) as f:
            r = json.load(f)
        if r.get("date"):
            dates.append(r["date"])
        sample_m, final_m, total_m = _checks(r)
        art["runs"][label] = dict(
            rate=r["rate"], writers=r["writers"], offset=r["offset"],
            duration_s=r["duration_s"], path=r["path"], disclosure=r["disclosure"],
            params=r["params"], writer_tallies=r["writer_tallies"],
            health_end=r["health_end"], mismatches=total_m,
            sample_mismatches=sample_m, final_mismatches=final_m,
            truth_checked=r.get("truth_checked"), truth_feasibility=r.get("truth_feasibility"),
            read_timeout_s=r.get("read_timeout_s"), argv=r.get("argv"),
            final_state=r.get("final_state"), samples_n=len(r["samples"]),
            server_crashes=r.get("server_crashes"),
            growth=growth(r["samples"]),
            summary=_summary_checked(r["summary"], r.get("truth_checked")))
    art["date"] = max(dates) if dates else time.strftime("%Y-%m-%d")
    return art


def table(art):
    lines = []
    runs = art["runs"]
    queries = sorted({q for r in runs.values() for q in r["summary"]},
                     key=lambda q: (q[:2], int("".join(c for c in q.split("_")[0] if c.isdigit()) or 0)))
    for path in ("sql", "bolt"):
        lines.append("")
        lines.append("### %s path, p50 ms (n) per run and regime" % path.upper())
        cols = []
        for label, r in runs.items():
            regs = sorted({reg for q in r["summary"].values() for reg in q.get(path, {})},
                          key=lambda x: ORDER.index(x) if x in ORDER else 99)
            for reg in regs:
                cols.append((label, reg))
        lines.append("| query | " + " | ".join("%s %s" % c for c in cols) + " |")
        lines.append("|---|" + "---|" * len(cols))
        for q in queries:
            cells = []
            for label, reg in cols:
                e = runs[label]["summary"].get(q, {}).get(path, {}).get(reg)
                if not e:
                    cells.append("")
                elif e["p50_ms"] is None:
                    cells.append("timeout x%d" % e["errors"])
                else:
                    cells.append("%s (%d%s)" % (e["p50_ms"], e["n"], (", %d timeout" % e["errors"]) if e["errors"] else ""))
            lines.append("| %s | %s |" % (q, " | ".join(cells)))
    lines.append("")
    lines.append("### SQL path, p50 ms (n) by the delta's size at the sample (thousands of entries)")
    buckets = sorted({int(b) for r in runs.values() for g in r.get("growth", {}).values() for b in g})
    cols = [(label, b) for label in runs for b in buckets
            if any(str(b) in g for g in runs[label].get("growth", {}).values())]
    lines.append("| query | " + " | ".join("%s %dk" % (l, b // 1000) for l, b in cols) + " |")
    lines.append("|---|" + "---|" * len(cols))
    for q in queries:
        cells = []
        for label, b in cols:
            e = runs[label].get("growth", {}).get(q, {}).get(str(b))
            cells.append("%s (%d)" % (e["p50_ms"], e["n"]) if e else "")
        lines.append("| %s | %s |" % (q, " | ".join(cells)))
    lines.extend(_ratio_tables(runs, queries))
    lines.append("")
    lines.append("### what was checked")
    lines.append("| run | samples | read cap s | samples checked against the row path | "
                 "their mismatches | final-state comparisons | final-state disagreed |")
    lines.append("|---|---|---|---|---|---|---|")
    for label, r in runs.items():
        f = r.get("final_state") or {}
        nfinal = len(f.get("queries", {})) if "queries" in f else None
        lines.append("| %s | %d | %s | %s | %s | %s | %s |" % (
            label, r["samples_n"],
            r["read_timeout_s"] if r.get("read_timeout_s") is not None else "not recorded",
            r.get("truth_checked") or 0,
            "unchecked" if r.get("sample_mismatches") is None else r["sample_mismatches"],
            "not run" if nfinal is None else nfinal,
            "-" if r.get("final_mismatches") is None else r["final_mismatches"]))
    lines.append("")
    lines.append("### final-state check (writers stopped: the tiers on the delta, then the rebuilt base)")
    lines.append("| run | rebuild s | agreed | timed out on the delta | disagreed |")
    lines.append("|---|---|---|---|---|")
    for label, r in runs.items():
        f = r.get("final_state")
        if not f or "queries" not in f:
            lines.append("| %s | - | - | - | %s |" % (label, (f or {}).get("error", "not run")))
            continue
        qs = f["queries"].values()
        lines.append("| %s | %s%s | %d | %d | %d |" % (
            label, f["rebuild_s"],
            (" (waited for the janitor's)" if f.get("build_waited_s") else ""),
            sum(1 for v in qs if v["same"] is True),
            sum(1 for v in qs if v["same"] is None), sum(1 for v in qs if v["same"] is False)))
    lines.append("")
    lines.append("### writers")
    lines.append("| run | rate asked | achieved | events | nodes | edges | errors |")
    lines.append("|---|---|---|---|---|---|---|")
    for label, r in runs.items():
        ts = [t for t in r["writer_tallies"] if t]
        if not ts:
            lines.append("| %s | %s | - | - | - | - | - |" % (label, r["rate"]))
            continue
        lines.append("| %s | %s | %.1f | %d | %d | %d | %d %s |" % (
            label, r["rate"], sum(t["rate_achieved"] for t in ts), sum(t["events"] for t in ts),
            sum(t["nodes"] for t in ts), sum(t["edges"] for t in ts), sum(t["errors"] for t in ts),
            json.dumps({k: sum(t["errors_by_state"].get(k, 0) for t in ts)
                        for t in ts for k in t["errors_by_state"]})))
    return "\n".join(lines)


def _ratio_tables(runs, queries):
    """Each run's p50 against the fresh p50 of the run with no writers, per
    path: the run's under_cap p50 (over_cap, then dropped, when it has no
    under_cap samples) over the no-writer run's fresh p50.  The last row
    is each run's widest ratio."""
    base = next((label for label, r in runs.items() if not r.get("rate")), None)
    if base is None:
        return []
    lines = []
    others = [label for label in runs if label != base]
    for path in ("sql", "bolt"):
        lines.append("")
        lines.append("### %s path, p50 against %s's fresh p50" % (path.upper(), base))
        lines.append("| query | %s fresh | " % base
                     + " | ".join("%s p50 (n) | x fresh" % l for l in others) + " |")
        lines.append("|---|---|" + "---|---|" * len(others))
        worst = {l: None for l in others}
        for q in queries:
            f = runs[base]["summary"].get(q, {}).get(path, {}).get("fresh", {}).get("p50_ms")
            cells = ["%s" % f if f else "-"]
            for l in others:
                s = runs[l]["summary"].get(q, {}).get(path, {})
                e = s.get("under_cap") or s.get("over_cap") or s.get("dropped") or {}
                p = e.get("p50_ms")
                if p is None:
                    cells.extend(["timeout x%d" % e["errors"] if e.get("errors") else "-", ""])
                elif not f:
                    cells.extend(["%s (%d)" % (p, e["n"]), ""])
                else:
                    x = p / f
                    worst[l] = x if worst[l] is None else max(worst[l], x)
                    cells.extend(["%s (%d)" % (p, e["n"]), "%.1fx" % x])
            lines.append("| %s | %s |" % (q, " | ".join(cells)))
        lines.append("| widest | | " + " | ".join(
            " | %s" % ("%.1fx" % worst[l] if worst[l] is not None else "-") for l in others) + " |")
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("runs", nargs="+", help="label=path")
    args = ap.parse_args()
    runs = [tuple(x.split("=", 1)) for x in args.runs]
    art = fold(runs)
    art["tables_md"] = table(art)
    with open(args.out, "w") as f:
        json.dump(art, f, indent=1, default=str)
    print(art["tables_md"])
    print("artifact:", args.out)


if __name__ == "__main__":
    main()
