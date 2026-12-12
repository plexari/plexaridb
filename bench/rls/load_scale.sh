#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Builds a generated graph for timing row security at scale, in a new
# database of its own: the data has tenants and labels to restrict by,
# which the LDBC data does not.
#
#   bash bench/rls/load_scale.sh <container> <database> <nodes> <edges per node>
#
# <nodes> must be a multiple of 100.  Node g (1..nodes) carries
#   label     P, Q or R, by (g / 100) % 3, so each label holds a third of
#             every tenant;
#   tenant_id "ta" when g % 100 = 0 (1% of the nodes), "tb" for 1..10 (10%),
#             "tc" for 11..60 (50%) and "td" for the rest (39%);
#   v = g and age = g % 80.
# Each edge leaves a node chosen at random; seven in ten land on a random
# node of the same tenant, the rest on any node.  Nine in ten are of type
# K, one in ten of type L.  The choices hash the edge id, so a given size
# always produces the same graph.
#
# The load takes the LDBC loader's path for a large graph
# (bench/load_ldbc.sh): the three graph tables load as heap tables with
# their triggers off, one store build reads them, and the migrations move
# them back onto the graph store; the count store is rebuilt last.  The
# database is the caller's to drop.
set -euo pipefail

CONTAINER="$1"; DB="$2"; N="$3"; PER="$4"
[ $((N % 100)) -eq 0 ] || { echo "load_scale.sh: <nodes> must be a multiple of 100" >&2; exit 1; }
E=$((N * PER))
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
ADMIN="docker exec -i $CONTAINER psql -U postgres -d postgres -v ON_ERROR_STOP=1 -q"
PSQL="docker exec -i -e PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog $CONTAINER psql -U postgres -d $DB -v ON_ERROR_STOP=1 -q"
log() { echo "$(date +%H:%M:%S) $*"; }

log "database $DB: $N nodes, $E edges"
echo "CREATE DATABASE $DB TEMPLATE template0 LOCALE 'C.UTF-8';" | $ADMIN
echo "CREATE EXTENSION pg_trgm; CREATE EXTENSION vector; CREATE EXTENSION plexaridb;" | $PSQL

# The heap switch and its primary keys, as bench/load_ldbc.sh makes them.
$PSQL << 'SQL'
ALTER TABLE pdb_edges_topology SET ACCESS METHOD heap;
ALTER TABLE pdb_edge_payload SET ACCESS METHOD heap;
ALTER TABLE pdb_nodes SET ACCESS METHOD heap;
DROP INDEX IF EXISTS pdb_edge_payload_pkey;
ALTER TABLE pdb_edge_payload ADD CONSTRAINT pdb_edge_payload_pkey PRIMARY KEY (edge_id);
DROP INDEX IF EXISTS pdb_nodes_pkey;
ALTER TABLE pdb_nodes ADD CONSTRAINT pdb_nodes_pkey PRIMARY KEY (node_id);
ALTER TABLE pdb_edges_topology DISABLE TRIGGER ALL;
ALTER TABLE pdb_edge_payload DISABLE TRIGGER ALL;
ALTER TABLE pdb_nodes DISABLE TRIGGER ALL;
SQL

log "nodes"
$PSQL << SQL
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, l, ARRAY[l],
       jsonb_build_object('v', g, 'age', g % 80, 'tenant_id',
           CASE WHEN g % 100 = 0 THEN 'ta' WHEN g % 100 <= 10 THEN 'tb'
                WHEN g % 100 <= 60 THEN 'tc' ELSE 'td' END)
  FROM generate_series(1, $N::bigint) g,
       LATERAL (SELECT (ARRAY['P', 'Q', 'R'])[(g / 100) % 3 + 1] AS l) x;
SQL

# A tenant's residues of g % 100 run from lo for cnt values; an edge kept
# inside the tenant lands on (a random multiple of 100) + (a random residue
# of the tenant), which is 0 only for multiple 0 and residue 0, taken as 100.
K=$(echo "SELECT pdb_edge_type_id('K');" | $PSQL -At)
L=$(echo "SELECT pdb_edge_type_id('L');" | $PSQL -At)
CHUNK=20000000
for ((lo = 1; lo <= E; lo += CHUNK)); do
    hi=$((lo + CHUNK - 1)); [ $hi -le $E ] || hi=$E
    log "edges $lo..$hi"
    $PSQL << SQL
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
SELECT e, f,
       CASE WHEN h3 % 10 < 7 THEN
                coalesce(nullif((h2 % ($N / 100)) * 100
                    + CASE WHEN f % 100 = 0 THEN 0
                           WHEN f % 100 <= 10 THEN 1 + (h3 / 10) % 10
                           WHEN f % 100 <= 60 THEN 11 + (h3 / 10) % 50
                           ELSE 61 + (h3 / 10) % 39 END, 0), 100)
            ELSE 1 + h2 % $N END,
       CASE WHEN e % 10 = 7 THEN $L ELSE $K END
  FROM (SELECT e, 1 + abs(hashint8extended(e, 1)) % $N AS f,
               abs(hashint8extended(e, 2)) AS h2, abs(hashint8extended(e, 3)) AS h3
          FROM generate_series($lo::bigint, $hi::bigint) e) s;
SQL
done

log "analyze"
$PSQL << 'SQL'
ALTER TABLE pdb_edges_topology ENABLE TRIGGER ALL;
ALTER TABLE pdb_edge_payload ENABLE TRIGGER ALL;
ALTER TABLE pdb_nodes ENABLE TRIGGER ALL;
ANALYZE pdb_nodes; ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;
SQL

log "store build"
echo "SELECT pdb_graph_store_build();" | $PSQL -At

# Back onto the graph store, as bench/load_ldbc.sh's swap_back does: a
# migration exits 2 for "swapped, bundle errors to review" while the other
# tables are still heap.
log "swap back"
for m in topology payload nodes; do
    skip=1; [ "$m" = nodes ] && skip=0
    MIGRATE_SKIP_BUILD=1 MIGRATE_SKIP_REAPPLY=$skip \
        bash "$REPO/scripts/migrate-$m-tam.sh" "$CONTAINER" "$DB" > /dev/null \
        || { rc=$?; [ "$rc" -eq 2 ] || { echo "load_scale.sh: migrate-$m-tam.sh exited $rc" >&2; exit 1; }; }
done
for m in topology payload; do
    $PSQL < "$REPO/sql/migrations/${m}_tam_post.sql" > /dev/null
done
echo "DROP TABLE pdb_edges_topology_heap; DROP TABLE pdb_edge_payload_heap; DROP TABLE pdb_nodes_heap;" | $PSQL
echo "SELECT * FROM pdb_count_store_rebuild();" | $PSQL > /dev/null
echo "SELECT count(*) AS nodes FROM pdb_nodes; SELECT count(*) AS edges FROM pdb_edges_topology;" | $PSQL -At
log "done"
