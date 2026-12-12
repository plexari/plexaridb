#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run LDBC SNB benchmark head-to-head (PlexariDB vs Neo4j) with reproducible
# methodology that avoids the rough edges of the underlying benchmark
# framework.  Outputs a markdown comparison table + JSON files for archival.
#
# Usage:
#   ./bench/run_ldbc.sh sf1            # synthetic SF1 (1K Persons), 3 hot runs each
#   ./bench/run_ldbc.sh sf10           # synthetic SF10 (10K Persons), 3 hot runs each
#   ./bench/run_ldbc.sh sf1 5          # 5 runs instead of default 3
#   ./bench/run_ldbc.sh sf1 3 plexaridb  # only run PlexariDB (skip Neo4j)
#
# Why this script exists — the conditions it sets up:
#   1. PLEXARIDB_KEEP_DATA=1 for the PG runners, or `cleanup()` wipes data
#   2. PREPAREd statements are session-scoped, so synthetic scales load
#      fresh every iteration
#   3. Real LDBC scales (real_*) run with --skip-load against data loaded
#      beforehand; the orchestrator re-runs the post-load setup
#      (projections, PREPAREs) on its new connection
#   4. Synthetic scales use the bench's own generator, so PG and Neo4j get
#      the same generated data
set -euo pipefail

SCALE="${1:-sf1}"
RUNS="${2:-3}"
ONLY="${3:-both}"   # both | plexaridb | neo4j | plexaridb-bolt | all
                    # "both" = native SQL PG + Neo4j (the headline pair).
                    # "all"  = adds plexaridb-bolt for the same-protocol
                    #          same-language comparison (Bolt + Cypher
                    #          on both PG and Neo4j).

case "$SCALE" in
    sf1|sf01|sf10|sf100)
        WORKLOAD="ldbc_${SCALE}"
        IS_REAL=0
        ;;
    real_sf10|real_sf1|real_sf30|real_sf100)
        # Real LDBC scales use externally-loaded data — see
        # bench/load_ldbc.sh (PG) and bench/load_ldbc_neo4j.sh (Neo4j).
        # The bench harness uses --skip-load and trusts the operator to
        # have loaded both engines with the same dataset before running.
        WORKLOAD="ldbc_${SCALE}"
        IS_REAL=1
        ;;
    *)
        echo "ERROR: unknown scale '$SCALE' (expected sf01|sf1|sf10|sf100|real_sf10|real_sf100)" >&2
        exit 1
        ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# When the bench kit's containers are up, they are the engines being
# measured: pin their host ports unless the operator already did.  The
# runners' fallback (detect_docker_port) takes the FIRST running
# container whose name contains "plexaridb" in `docker ps` order, which
# is the most recently created one -- a dev container recreated on the
# same box during a run silently becomes the engine under test, and the
# passes measure a database with no Persons ("projection matched zero
# nodes").
kit_port() {  # container internal_port -> host port, or empty
    docker port "$1" "$2" 2>/dev/null | sed -n '1p' | sed 's/.*://'
}
if [ -z "${PLEXARIDB_PORT:-}" ] && p=$(kit_port plexaridb-bench 5432) && [ -n "$p" ]; then
    export PLEXARIDB_HOST="${PLEXARIDB_HOST:-localhost}" PLEXARIDB_PORT="$p"
fi
if [ -z "${PLEXARIDB_BOLT_PORT:-}" ] && p=$(kit_port plexaridb-bench-bolt 7687) && [ -n "$p" ]; then
    export PLEXARIDB_BOLT_HOST="${PLEXARIDB_BOLT_HOST:-localhost}" PLEXARIDB_BOLT_PORT="$p"
fi
if [ -z "${NEO4J_URI:-}${NEO4J_BOLT_PORT:-}" ] && p=$(kit_port plexaridb-bench-neo4j 7687) && [ -n "$p" ]; then
    export NEO4J_BOLT_PORT="$p"
fi
echo "Engines:  PlexariDB ${PLEXARIDB_HOST:-localhost}:${PLEXARIDB_PORT:-auto}" \
     " Bolt ${PLEXARIDB_BOLT_HOST:-localhost}:${PLEXARIDB_BOLT_PORT:-auto}" \
     " Neo4j ${NEO4J_URI:-${NEO4J_HOST:-localhost}:${NEO4J_BOLT_PORT:-auto}}"

TS=$(date +%Y%m%d_%H%M%S)
# LDBC_OUT_DIR: an existing artifact to add a vendor's runs to -- a
# series of runs whose later pass was stopped resumes with that pass alone
# (./bench/run_ldbc.sh <scale> 3 plexaridb-bolt, then neo4j), and the
# record reads every vendor from one directory.  Runs already there are
# kept; the vendor being run overwrites its own run files.
OUT_DIR="${LDBC_OUT_DIR:-$ROOT/bench/comparisons/results/${WORKLOAD}_${TS}}"
mkdir -p "$OUT_DIR"

echo "=== LDBC $SCALE head-to-head ==="
echo "Workload: $WORKLOAD"
echo "Runs:     $RUNS (hot warm-up, fresh load each iteration)"
echo "Output:   $OUT_DIR"
echo

FAILED_RUNS=0

run_vendor() {
    local vendor="$1"
    local extra_env=""
    # Both PG vendors share the same backing database, so data is kept
    # between iterations for both the SQL and Bolt runners.  Without
    # this, the bolt runner's _cleanup_test_data() wipes PG between
    # bolt iterations AND leaves it empty for the accuracy validator
    # that runs at the end of the harness.
    if [ "$vendor" = "plexaridb" ] || [ "$vendor" = "plexaridb-bolt" ]; then
        extra_env="PLEXARIDB_KEEP_DATA=1"
    fi
    # BOLT_SKIP_QUERIES: the queries the Bolt pass leaves out (full names,
    # comma-separated) -- those the engine does not yet answer on that
    # path; the record marks them not run.
    if [ "$vendor" = "plexaridb-bolt" ] && [ -n "${BOLT_SKIP_QUERIES:-}" ]; then
        extra_env="$extra_env BENCH_SKIP_QUERIES=$BOLT_SKIP_QUERIES"
    fi
    local skip_load_flag=""
    if [ "$IS_REAL" = "1" ]; then
        # Real LDBC datasets are too big to (re)load per iteration. The
        # operator pre-loads via bench/load_ldbc.sh (PG) and
        # bench/load_ldbc_neo4j.sh (Neo4j); the bench then runs
        # --skip-load and trusts the data is already there.
        skip_load_flag="--skip-load"
    fi
    for i in $(seq 1 "$RUNS"); do
        local out="$OUT_DIR/${vendor}_run${i}.json"
        echo "[$vendor run $i/$RUNS] $(date +%H:%M:%S)"
        # Synthetic scales: fresh load each iteration so PREPAREd statements
        # and projections are consistently available.
        # Real scales: --skip-load (data is pre-loaded), and the bench
        # orchestrator re-runs post_load_queries to set up projections /
        # PREPARE statements on the new connection.
        env $extra_env python3 "$ROOT/bench/comparisons/benchmark.py" \
            "$vendor" --workload "$WORKLOAD" --warm-up hot $skip_load_flag \
            --export "$out" > "$OUT_DIR/${vendor}_run${i}.log" 2>&1 || true
        if [ ! -s "$out" ]; then
            echo "  ERROR: no JSON exported for $vendor run $i -- the runner failed. Log tail:"
            { tr '\r' '\n' < "$OUT_DIR/${vendor}_run${i}.log" | grep -v '^\s*$' | tail -12 | sed 's/^/    | /'; } || true
            FAILED_RUNS=$((FAILED_RUNS + 1))
        fi
    done
}

if [ "$ONLY" = "both" ] || [ "$ONLY" = "all" ] || [ "$ONLY" = "plexaridb" ]; then
    run_vendor plexaridb
fi
if [ "$ONLY" = "all" ] || [ "$ONLY" = "plexaridb-bolt" ]; then
    run_vendor plexaridb-bolt
fi
if [ "$ONLY" = "both" ] || [ "$ONLY" = "all" ] || [ "$ONLY" = "neo4j" ]; then
    run_vendor neo4j
fi

# Accuracy validation — diff PG and Neo4j result sets, append to comparison.md
# (only when both vendors actually ran; skip-load-only modes don't need it
# since they wouldn't have a counterpart to diff against)
if [ "$ONLY" = "both" ] || [ "$ONLY" = "all" ]; then
    if [ "$IS_REAL" = "0" ]; then
        echo
        echo "=== Reloading PG with $WORKLOAD data for accuracy validation ==="
        # The bolt runner's loader truncates the PG tables before it loads
        # through Bolt, whatever PLEXARIDB_KEEP_DATA says, so after the bolt
        # phase the database holds that load rather than the SQL loader's.
        # One extra PG load (no benchmark, just load) ensures the
        # validator sees the same data Neo4j has.
        PLEXARIDB_KEEP_DATA=1 python3 "$ROOT/bench/comparisons/benchmark.py" \
            plexaridb --workload "$WORKLOAD" --warm-up hot \
            --export "$OUT_DIR/_post_load.json" 2>/dev/null > "$OUT_DIR/_post_load.log" || true
    fi
    # Real scales: data is already loaded externally — validator runs as-is.

    echo
    echo "=== Accuracy validation ==="
    python3 "$ROOT/bench/comparisons/validate_ldbc.py" "$SCALE" \
        > "$OUT_DIR/accuracy.md" 2>&1 || true
    cat "$OUT_DIR/accuracy.md"
fi

# Compute median table
python3 - <<PYEOF
import json, glob, os, sys, statistics

out_dir = "$OUT_DIR"
runs = sorted(glob.glob(os.path.join(out_dir, "*_run*.json")))
by_vendor = {}
samples = {}      # vendor -> query -> every sample of every iteration
param_info = {}   # parameter file and set count, when the runs used one
engines = {}      # vendor -> versions measured
for path in runs:
    vendor = os.path.basename(path).split("_run")[0]
    with open(path) as f:
        try:
            d = json.load(f)
        except Exception:
            continue
    if d.get("metadata", {}).get("engine"):
        engines[vendor] = d["metadata"]["engine"]
    for r in d.get("results", []):
        if "execution_time_ms" not in r:
            continue
        by_vendor.setdefault(vendor, {}).setdefault(r["query"], []).append(r["execution_time_ms"])
        samples.setdefault(vendor, {}).setdefault(r["query"], []).extend(
            r.get("execution_time_samples_ms", []))
        p = r.get("parameters") or {}
        if isinstance(p, dict) and p.get("parameter_file"):
            param_info = {"file": p["parameter_file"], "sets": p.get("sets")}

def med(vs):
    return statistics.median(vs) if vs else None
def pct(vs, q):
    if not vs: return None
    vs = sorted(vs); k = (len(vs) - 1) * q; f = int(k); c = min(f + 1, len(vs) - 1)
    return vs[f] + (vs[c] - vs[f]) * (k - f)

queries = sorted({q for v in by_vendor.values() for q in v})
md_path = os.path.join(out_dir, "comparison.md")

# Detect which vendors actually ran (have data files in this run dir).
# When all three are present the table has 3 columns; with just two it is
# the PG-vs-Neo4j table.
vendors_ran = sorted(by_vendor.keys())
has_bolt = "plexaridb-bolt" in vendors_ran

with open(md_path, "w") as f:
    f.write(f"# LDBC SNB $SCALE — head-to-head\n\n")
    f.write(f"Methodology: $RUNS hot runs per query, median reported. Synthetic\n"
            f"loader (bench-internal), fresh data load each iteration so PREPAREd\n"
            f"statements and projections are populated.\n\n")
    if param_info:
        f.write(f"Parameter set: {param_info['file']!r}, {param_info['sets']} sets per seeded\n"
                f"query; each set warmed and sampled five times per iteration, the query\n"
                f"time is the median over every set's samples, and p50 / p95 below are\n"
                f"over the same samples across all iterations.\n\n")
    if engines:
        f.write("Engines: " + "; ".join(
            f"{v} " + ", ".join(f"{k} {val}" for k, val in info.items())
            for v, info in sorted(engines.items())) + "\n\n")

    if has_bolt:
        f.write("| Query | PG (native SQL) | PG (Bolt/Cypher) | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |\n")
        f.write("|---|---|---|---|---|---|\n")
    else:
        f.write("| Query | PlexariDB | Neo4j | Winner |\n")
        f.write("|---|---|---|---|\n")

    for q in queries:
        if q.startswith("data_loading"):
            continue
        pg = med(by_vendor.get("plexaridb", {}).get(q))
        bo = med(by_vendor.get("plexaridb-bolt", {}).get(q))
        ne = med(by_vendor.get("neo4j", {}).get(q))

        def fmt(v): return f"{v:.2f}ms" if v else "—"
        def ratio(a, b):
            if not a or not b: return "—"
            r = b / a
            return f"**PG {r:.1f}x**" if r >= 1.0 else f"Neo4j {1/r:.1f}x"

        if has_bolt:
            f.write(f"| {q} | {fmt(pg)} | {fmt(bo)} | {fmt(ne)} | {ratio(pg, ne)} | {ratio(bo, ne)} |\n")
        else:
            f.write(f"| {q} | {fmt(pg)} | {fmt(ne)} | {ratio(pg, ne)} |\n")

    # ingest row
    if any(samples.get(v) for v in vendors_ran):
        f.write("\n### Percentiles over every sample (ms)\n\n")
        cols = [v for v in ("plexaridb", "plexaridb-bolt", "neo4j") if v in vendors_ran]
        f.write("| Query | " + " | ".join(f"{v} p50 | {v} p95" for v in cols) + " |\n")
        f.write("|---|" + "---|---|" * len(cols) + "\n")
        for q in queries:
            if q.startswith("data_loading"):
                continue
            cells = []
            for v in cols:
                vs = samples.get(v, {}).get(q, [])
                cells.append(f"{pct(vs, .5):.2f}" if vs else "—")
                cells.append(f"{pct(vs, .95):.2f}" if vs else "—")
            f.write(f"| {q} | " + " | ".join(cells) + " |\n")
    pg_ing = med(by_vendor.get("plexaridb", {}).get("data_loading.ingest"))
    bo_ing = med(by_vendor.get("plexaridb-bolt", {}).get("data_loading.ingest"))
    ne_ing = med(by_vendor.get("neo4j", {}).get("data_loading.ingest"))
    if pg_ing or ne_ing or bo_ing:
        parts = []
        if pg_ing: parts.append(f"PG-SQL {pg_ing:.0f}ms")
        if bo_ing: parts.append(f"PG-Bolt {bo_ing:.0f}ms")
        if ne_ing: parts.append(f"Neo4j {ne_ing:.0f}ms")
        f.write(f"\n_Ingest:_ {', '.join(parts)}\n")

    # Append accuracy section (if validate_ldbc.py ran)
    acc_path = os.path.join(out_dir, "accuracy.md")
    if os.path.exists(acc_path):
        f.write("\n---\n\n")
        with open(acc_path) as af:
            f.write(af.read())

print()
print(open(md_path).read())
print(f"Saved: {md_path}")
PYEOF

if [ "$FAILED_RUNS" -gt 0 ]; then
    echo "ERROR: $FAILED_RUNS iteration(s) produced no results; see the log tails above." >&2
    exit 1
fi
