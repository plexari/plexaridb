#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# bench_edge_write_at_scale.sh — edge-write throughput against a full-scale
# CSR store.
#
# WHY THIS EXISTS
#
# bench_edge_write_throughput.sh prices a commit's journal flush on a
# SMALL store.  Whether those numbers hold when the base holds hundreds of
# millions of edges is the "at scale" part of "writes will probably be
# fine at scale", and extrapolation is not a measurement. Two things
# could differ at scale and only one of them is obvious:
#
#   1. per-commit cost   — should be base-size-independent (the journal
#                          append and its flush do not touch the base),
#                          but "should" is the word this script exists to
#                          delete
#   2. compaction cost   — folding the delta into the base rewrites the
#                          store; if that is O(base), a busy store pays
#                          minutes per fold and the write path's real price
#                          is the fold, not the flush
#
# WHAT IT MEASURES (on a box with the real LDBC sf30 data loaded)
#
#   single-row commits and batched INSERT in store mode, then TWO timed
#   compactions: one folding a mixed add/delete delta, one folding a
#   pure-delete delta of BATCH_N entries.
#
# Everything runs in store mode (plexaridb.csr_wal_enabled on).  There is
# no cache-mode arm: pdb_edges writes go through the graph access method,
# which refuses every INSERT, UPDATE and DELETE with the setting off, and
# the setting cannot be changed per session (it is reload-scoped, so the
# only way to turn it off is ALTER SYSTEM, which persists past this
# script).  For the same reason there is no plexaridb.bulk_edge_insert
# reference: that setting applies only in cache mode.  The script checks
# the setting at the start and stops if it is off.
#
# Endpoints are EXISTING Person nodes, so no store rebuild is needed in
# setup and delta entries resolve against the real base. Total staged
# mutations stay under plexaridb.delta_capacity, so the delta never
# overflows and the janitor (which rebuilds on overflow) never
# interferes.
#
# USAGE
#   PDB_CONTAINER=plexaridb-bench PDB_DB=plexaridb \
#     bench/micro/bench_edge_write_at_scale.sh
set -euo pipefail

DB="${PDB_DB:-plexaridb}"
CONTAINER="${PDB_CONTAINER:-plexaridb-bench}"
ETYPE="V82BENCH"
EBASE=900000000000000     # above every namespaced LDBC id (below 8e14)
SINGLE_N=500
BATCH_N=7000
REPS=3

psql() { docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tA "$@"; }

info()  { psql -c "SELECT plexaridb.pdb_graph_store_info();"; }
edges() { psql -c "SELECT count(*) FROM plexaridb.pdb_edges;"; }


setup() {
    psql -c "
    SET client_min_messages=warning;
    DELETE FROM plexaridb.pdb_edges WHERE edge_type='${ETYPE}';" >/dev/null
    # Single-row: one COMMIT per row, timed server-side. See the small-store
    # harness for why this must be a PROCEDURE (a DO block is one commit).
    psql -c "
    CREATE OR REPLACE PROCEDURE plexaridb.pdb_bench_commits_scale(
        n int, ebase bigint, etype text)
    LANGUAGE plpgsql AS \$\$
    DECLARE nodes bigint[]; nc int; t0 timestamptz; i int;
    BEGIN
        SELECT array_agg(node_id) INTO nodes FROM (
            SELECT node_id FROM plexaridb.pdb_nodes
            WHERE node_type='Person' ORDER BY node_id LIMIT 1000) s;
        nc := array_length(nodes,1);
        t0 := clock_timestamp();
        FOR i IN 1..n LOOP
            INSERT INTO plexaridb.pdb_edges (edge_id,from_node,to_node,edge_type)
            VALUES (ebase+i, nodes[1+(i%nc)], nodes[1+((i*7+3)%nc)], etype);
            COMMIT;
        END LOOP;
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" >/dev/null
}

clear_edges() {
    psql -c "SET client_min_messages=warning;
             DELETE FROM plexaridb.pdb_edges WHERE edge_type='${ETYPE}';" >/dev/null
}

bench_single() {  # CALL must be the sole statement (intra-procedure COMMIT)
    psql -c "CALL plexaridb.pdb_bench_commits_scale($1, $2, '${ETYPE}');" 2>&1 \
        | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}

bench_batch() {   # $1 rows, $2 edge-id base, $3 extra SET ('' for none)
    psql -c "
    ${3}
    DO \$\$
    DECLARE nodes bigint[]; nc int; t0 timestamptz;
    BEGIN
        SELECT array_agg(node_id) INTO nodes FROM (
            SELECT node_id FROM plexaridb.pdb_nodes
            WHERE node_type='Person' ORDER BY node_id LIMIT 1000) s;
        nc := array_length(nodes,1);
        t0 := clock_timestamp();
        INSERT INTO plexaridb.pdb_edges (edge_id,from_node,to_node,edge_type)
        SELECT ${2}+g, nodes[1+(g%nc)], nodes[1+((g*7+3)%nc)], '${ETYPE}'
        FROM generate_series(1,${1}) g;
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" 2>&1 | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}

time_build() {    # client-side ms timing; fine at the seconds-to-minutes scale
    local t0 t1
    t0=$(date +%s%3N)
    psql -c "SELECT plexaridb.pdb_graph_store_build();" >/dev/null
    t1=$(date +%s%3N)
    echo $((t1 - t0))
}

median() { printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END {print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}'; }

echo "edge write throughput AT SCALE — container=${CONTAINER} db=${DB}"
echo "PlexariDB $(git -C "$(dirname "${BASH_SOURCE[0]}")/../.." rev-parse --short HEAD)"
echo "as-found: $(info)"
echo "as-found edges: $(edges)"
echo

wal=$(psql -c "SHOW plexaridb.csr_wal_enabled;")
if [ "$wal" != on ]; then
    {
        echo "plexaridb.csr_wal_enabled is '${wal}': graph writes are refused outside"
        echo "store mode.  Turn it back on (ALTER SYSTEM RESET plexaridb.csr_wal_enabled;"
        echo "SELECT pg_reload_conf();) and run again."
    } >&2
    exit 1
fi

setup
run=0
ss=(); bb=()
for r in $(seq 1 $REPS); do
    run=$((run+1)); base=$((EBASE + run*1000000))
    ss+=("$(bench_single "$SINGLE_N" "$base")")
    clear_edges
    run=$((run+1)); base=$((EBASE + run*1000000))
    bb+=("$(bench_batch "$BATCH_N" "$base" "")")
    # The final batch stays in place: it becomes compaction #1's net delta.
    if [ "$r" -lt "$REPS" ]; then clear_edges; fi
done
s=$(median "${ss[@]}"); b=$(median "${bb[@]}")
printf "single-row: %5s ms /%d  (%s)   batched: %5s ms /%d  (%s)\n" \
    "$s" "$SINGLE_N" "${ss[*]}" "$b" "$BATCH_N" "${bb[*]}"

echo
echo "pre-compaction: $(info)"
c1=$(time_build)
echo "compaction #1 (mixed add/delete delta, net +${BATCH_N} edges): ${c1} ms"
echo "post #1: $(info)"

clear_edges
c2=$(time_build)
echo "compaction #2 (${BATCH_N} pure-delete delta): ${c2} ms"
echo "post #2: $(info)"
echo "final edges: $(edges)"

psql -c "SET client_min_messages=warning;
         DROP PROCEDURE IF EXISTS plexaridb.pdb_bench_commits_scale(int,bigint,text);" >/dev/null
echo
echo "done."
