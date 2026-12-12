#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# bench_node_write_throughput.sh — node rows written through the graph
# access method.
#
# WHY THIS EXISTS
#
# pdb_nodes is served by pdb_graph_am: a row written through it is staged in
# the writing transaction, published at commit into the delta (a slot of
# plexaridb.delta_capacity entries; past it the store is stale until the
# janitor rebuilds), and read back
# through the view until the next build.  The loaders that write rows one
# by one -- INSERT ... SELECT, single-row commits, Cypher's UNWIND ...
# CREATE -- pay the row's staging and the commit's publish.  This prices
# them: the statement and the commit separately, since the commit's work
# is the store's own (the label counts' write, the epoch's bump, the
# publish), and across the delta slot's capacity, so the rebuild a large
# transaction forces can be in the number rather than around it.
#
# WHAT IT MEASURES
#
#   1. INSERT ... SELECT of N nodes in one transaction, statement and
#      commit timed apart, for N = SMALL (below the delta's capacity) and
#      N = LARGE.  LARGE defaults to one and a half times the server's
#      plexaridb.delta_capacity, read with SHOW, so the large transaction
#      overflows the delta and the rebuild it forces is in the number.
#   2. single-row INSERT commits (500), timed server-side in a procedure
#   3. Cypher UNWIND range(1, N) AS i CREATE (:L {i: i}), statement and
#      commit apart
#
# USAGE
#   bench/micro/bench_node_write_throughput.sh [SMALL] [LARGE] [CYPHER_N]
set -euo pipefail

SMALL="${1:-50000}"
CYN="${3:-20000}"
DB="${PDB_DB:-contrib_regression}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
LABEL="V82N"
BASE=982000000

psql() { docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -tA "$@"; }

# Each node row stages one delta entry, so a transaction of more rows than
# the capacity overflows the delta.
CAPACITY=$(psql -c "SHOW plexaridb.delta_capacity;")
LARGE="${2:-$(( CAPACITY + CAPACITY / 2 ))}"

cleanup() {
    psql -c "SET client_min_messages=warning;
             DELETE FROM plexaridb.pdb_nodes WHERE node_type='${LABEL}';" >/dev/null
}
build() {
    psql -c "SET client_min_messages=warning; SELECT plexaridb.pdb_graph_store_build();" >/dev/null
}
info() {
    psql -c "SELECT regexp_replace(plexaridb.pdb_graph_store_info(),
                    '.*(delta_pending=[0-9]+).*', '\1');"
}

# A transaction whose statement and commit are timed apart: psql's \timing
# prints one line per statement.
timed_txn() {
    local stmt="$1"
    docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -q 2>&1 <<EOF | grep -E '^Time:' | awk '{print $2}' | tr '\n' ' '
\timing on
SET search_path=plexaridb,public,pg_catalog;
SET client_min_messages=warning;
BEGIN;
${stmt}
COMMIT;
EOF
}

echo "node write throughput — PlexariDB $(git -C "$(dirname "${BASH_SOURCE[0]}")/../.." rev-parse --short HEAD), DB ${DB}"
echo "delta capacity ${CAPACITY}; N = ${SMALL} and ${LARGE}"
echo

cleanup; build
echo "1. INSERT ... SELECT, one transaction (ms: timing-on, search_path, min_messages, BEGIN, statement, COMMIT)"
for n in "$SMALL" "$LARGE"; do
    cleanup; build
    before=$(info)
    t=$(timed_txn "INSERT INTO pdb_nodes (node_id,node_type,node_labels,properties)
        SELECT ${BASE}+g,'${LABEL}',ARRAY['${LABEL}'],jsonb_build_object('i', g)
        FROM generate_series(1,${n}) g;")
    after=$(info)
    cnt=$(psql -c "SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type='${LABEL}';")
    echo "   N=${n}: ${t} rows_after=${cnt} ${before} -> ${after}"
done

echo
echo "2. single-row INSERT commits, 500, server-side"
cleanup; build
psql -c "
CREATE OR REPLACE PROCEDURE plexaridb.pdb_bench_node_commits(n int, base bigint, lbl text)
LANGUAGE plpgsql AS \$\$
DECLARE t0 timestamptz; i int;
BEGIN
    t0 := clock_timestamp();
    FOR i IN 1..n LOOP
        INSERT INTO plexaridb.pdb_nodes (node_id,node_type,node_labels,properties)
        VALUES (base+i, lbl, ARRAY[lbl], '{}'::jsonb);
        COMMIT;
    END LOOP;
    RAISE NOTICE 'ELAPSED_MS %', round(extract(epoch FROM clock_timestamp()-t0)*1000);
END \$\$;" >/dev/null
ms=$(psql -c "CALL plexaridb.pdb_bench_node_commits(500, ${BASE}, '${LABEL}');" 2>&1 | grep -oE "ELAPSED_MS [0-9]+" | awk '{print $2}')
echo "   500 commits: ${ms} ms ($(( ms * 1000 / 500 )) us/commit)"
psql -c "DROP PROCEDURE plexaridb.pdb_bench_node_commits(int,bigint,text);" >/dev/null

echo
echo "3. Cypher UNWIND ... CREATE, one transaction (ms as in 1)"
cleanup; build
t=$(timed_txn "SELECT count(*) FROM pdb_cypher(\$c\$UNWIND range(1, ${CYN}) AS i CREATE (:${LABEL} {i: i})\$c\$);")
cnt=$(psql -c "SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type='${LABEL}';")
echo "   N=${CYN}: ${t} rows_after=${cnt}"

cleanup; build
echo
echo "done."
