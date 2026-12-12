#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# bench_edge_write_throughput.sh — the edge write throughput baseline.
#
# WHY THIS EXISTS
#
# In store mode the graph store is authoritative, so its writes are durable:
# a write's WAL records ride its transaction's commit flush, and a build
# publishes the store file with a synchronous flush before the rename.  An
# asynchronous publish is safe only for a rebuildable cache.  Durability is
# the kind of requirement that costs write throughput.
#
# "Writes will probably be fine at scale" is not a measurement. This produces
# the number that claim has to be checked against, so the cost of a change
# to the write path is a delta against a known baseline rather than an
# argument.
#
# WHAT IT MEASURES
#
#   1. single-row INSERT commits  -- worst case for per-commit fsync, since
#                                    every commit pays it
#   2. batched INSERT (1000/txn)  -- the realistic loader shape
#   3. the reference rule (an edge's endpoints must name nodes) on and off,
#      single-row and batched, with the endpoints in the base and in the
#      delta, and the batched update
#
# Store mode (plexaridb.csr_wal_enabled = on) throughout: the node table is
# on the graph access method and a write through it refuses in cache mode,
# so there is no cache-mode arm.
#
# USAGE
#   bench/micro/bench_edge_write_throughput.sh [ROWS]
set -euo pipefail

ROWS="${1:-20000}"
DB="${PDB_DB:-contrib_regression}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
LABEL="V81N"
ETYPE="V81K"
BASE=981000000

psql() { docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tA "$@"; }

setup() {
    psql -c "
    SET search_path=plexaridb,public,pg_catalog;
    SET client_min_messages=warning;
    DELETE FROM pdb_edges WHERE edge_type='${ETYPE}';
    DELETE FROM pdb_nodes WHERE node_type='${LABEL}';
    INSERT INTO pdb_nodes (node_id,node_type,node_labels,properties)
    SELECT ${BASE}+g,'${LABEL}',ARRAY['${LABEL}'],'{}'::jsonb
    FROM generate_series(1,${ROWS}) g;
    SELECT pdb_graph_store_build();" >/dev/null
    psql -c "
    CREATE OR REPLACE PROCEDURE plexaridb.pdb_bench_commits(
        n int, base bigint, nodes int, etype text)
    LANGUAGE plpgsql AS \$\$
    DECLARE t0 timestamptz; i int;
    BEGIN
        t0 := clock_timestamp();
        FOR i IN 1..n LOOP
            INSERT INTO plexaridb.pdb_edges (edge_id,from_node,to_node,edge_type)
            VALUES (base+i, base+i, base+((i%nodes)+1), etype);
            COMMIT;
        END LOOP;
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" >/dev/null
}

# Between reps the edges go and the store is rebuilt: a build folds the
# delta, so every rep starts with an empty slot.  Without the build the
# reps' inserts and deletes fill the delta (plexaridb.delta_capacity
# entries) and every
# later commit pays the full slot -- many times the cost of a commit
# against an empty slot -- which is the overflow's price, not the write
# path's.
clear_edges() {
    psql -c "SET client_min_messages=warning;
             DELETE FROM plexaridb.pdb_edges WHERE edge_type='${ETYPE}';
             SELECT plexaridb.pdb_graph_store_build();" >/dev/null
}

# One COMMIT per row, timed server-side.
#
# Timing the whole psql invocation from the shell measures client
# round-trips, which vary from run to run by more than the commit costs.
# A DO block runs in ONE transaction, so "500 single-row commits" there
# is one commit and measures no per-commit cost at all.  A PROCEDURE may
# commit inside its loop; that is the only server-side shape that
# genuinely pays the per-commit price 500 times.
bench_single() {
    local n="$1"
    # The procedure is created in setup() -- CALL must be the ONLY statement
    # in its psql invocation, because a multi-statement batch runs in one
    # implicit transaction and intra-procedure COMMIT then raises "invalid
    # transaction termination".
    psql -c "CALL plexaridb.pdb_bench_commits(${n}, ${BASE}, ${ROWS}, '${ETYPE}');" 2>&1 \
        | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}

# All rows in one transaction, also timed server-side.
bench_batch() {
    local n="$1"
    psql -c "
    SET search_path=plexaridb,public,pg_catalog;
    DO \$\$
    DECLARE t0 timestamptz := clock_timestamp();
    BEGIN
        INSERT INTO pdb_edges (edge_id,from_node,to_node,edge_type)
        SELECT ${BASE}+g, ${BASE}+g, ${BASE}+((g%${ROWS})+1), '${ETYPE}'
        FROM generate_series(1,${n}) g;
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" 2>&1 | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}

set_wal() {
    # on: the default; RESET rather than SET so the system file is left as
    # the container's configuration has it
    docker exec "$CONTAINER" psql -U postgres -c \
        "ALTER SYSTEM RESET plexaridb.csr_wal_enabled;" >/dev/null 2>&1
    docker exec "$CONTAINER" psql -U postgres -c "SELECT pg_reload_conf();" >/dev/null 2>&1
    sleep 1
}

echo "edge write throughput — ${ROWS} nodes, PlexariDB $(git -C "$(dirname "${BASH_SOURCE[0]}")/../.." rev-parse --short HEAD)"
echo

setup
SINGLE_N=500
BATCH_N="$ROWS"

median() { printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END {print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}'; }

REPS=5
# Store mode only: the node table is on the graph access method, and a
# write through it refuses in cache mode -- a csr_wal=off arm cannot run,
# and an ALTER SYSTEM that sets it off leaves every later node write
# refusing until it is reset.
set_wal on
for wal in on; do
    ss=(); bb=()
    for r in $(seq 1 $REPS); do
        clear_edges; ss+=("$(bench_single "$SINGLE_N")")
        clear_edges; bb+=("$(bench_batch "$BATCH_N")")
    done
    s=$(median "${ss[@]}"); b=$(median "${bb[@]}")
    printf "csr_wal=%-3s  single-row: %5s ms /%d rows  (%s)   batched: %5s ms /%d rows  (%s)\n" \
        "$wal" "$s" "$SINGLE_N" "${ss[*]}" "$b" "$BATCH_N" "${bb[*]}"
done


# ---------------------------------------------------------------------------
# The reference rule: an edge's endpoints must name nodes, checked per row
# by the pdb_edges_endpoints trigger in place of a foreign key into the
# store-backed node table.  Priced here as the rule on
# against off, single-row and batched, with the endpoints in the base and
# in the delta (nodes written after the build, so the probe resolves them
# through the view rather than the base's index), plus the update half:
# a batched UPDATE that moves every edge's to_node.
# ---------------------------------------------------------------------------
set_ref() {
    psql -c "ALTER TABLE plexaridb.pdb_edges_topology $1 TRIGGER pdb_edges_endpoints;" >/dev/null
}
# the delta endpoints: ROWS more nodes, written after the build
psql -c "
SET search_path=plexaridb,public,pg_catalog;
SET client_min_messages=warning;
INSERT INTO pdb_nodes (node_id,node_type,node_labels,properties)
SELECT ${BASE}+${ROWS}+g,'${LABEL}',ARRAY['${LABEL}'],'{}'::jsonb
FROM generate_series(1,${ROWS}) g;" >/dev/null
bench_single_at() {
    # like bench_single, with the endpoints offset by $2 into the id space
    psql -c "CALL plexaridb.pdb_bench_commits(${1}, $((BASE + $2)), ${ROWS}, '${ETYPE}');" 2>&1 \
        | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}
bench_batch_at() {
    local n="$1" off="$2"
    psql -c "
    SET search_path=plexaridb,public,pg_catalog;
    DO \$\$
    DECLARE t0 timestamptz := clock_timestamp();
    BEGIN
        INSERT INTO pdb_edges (edge_id,from_node,to_node,edge_type)
        SELECT ${BASE}+g, ${BASE}+${off}+g, ${BASE}+${off}+((g%${ROWS})+1), '${ETYPE}'
        FROM generate_series(1,${n}) g;
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" 2>&1 | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}
bench_update_at() {
    # every edge's to_node moved to the next node, in one transaction
    local off="$1"
    psql -c "
    SET search_path=plexaridb,public,pg_catalog;
    DO \$\$
    DECLARE t0 timestamptz := clock_timestamp();
    BEGIN
        UPDATE pdb_edges SET to_node = ${BASE}+${off}+(((edge_id-${BASE})+1)%${ROWS})+1
         WHERE edge_type = '${ETYPE}';
        RAISE NOTICE 'ELAPSED_MS %',
            round(extract(epoch FROM clock_timestamp()-t0)*1000);
    END \$\$;" 2>&1 | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}'
}
echo
echo "reference rule (pdb_edges_endpoints), csr_wal=on, ${REPS} reps, medians"
for ref in ENABLE DISABLE; do
    set_ref "$ref"
    for where in base delta; do
        off=0; [ "$where" = delta ] && off="$ROWS"
        ss=(); bb=(); uu=()
        for r in $(seq 1 $REPS); do
            clear_edges; ss+=("$(bench_single_at "$SINGLE_N" "$off")")
            clear_edges; bb+=("$(bench_batch_at "$BATCH_N" "$off")")
            uu+=("$(bench_update_at "$off")")
        done
        printf "rule=%-7s endpoints=%-5s single-row: %5s ms /%d  batched insert: %5s ms /%d  batched update: %5s ms /%d\n" \
            "$ref" "$where" "$(median "${ss[@]}")" "$SINGLE_N" \
            "$(median "${bb[@]}")" "$BATCH_N" "$(median "${uu[@]}")" "$BATCH_N"
    done
done
set_ref ENABLE

clear_edges
docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc \
  "SET client_min_messages=warning;
   DROP PROCEDURE IF EXISTS plexaridb.pdb_bench_commits(int,bigint,int,text);
   DELETE FROM plexaridb.pdb_nodes WHERE node_type='${LABEL}';
   SELECT plexaridb.pdb_graph_store_build();" >/dev/null 2>&1
echo
echo "baseline recorded; a change to fsync at commit is measured against this."
