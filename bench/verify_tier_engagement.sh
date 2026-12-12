#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# verify_tier_engagement.sh — assert the graph store's fast paths
# ENGAGE, not merely that answers are right.
#
# WHY THIS EXISTS
#
# An optimization can fail to engage while every correctness test
# passes.  The label elision (label checks answered from the store's
# node type ids) is the example: the planner delivers labels in array
# form, so an emitter that matches only the scalar field never elides,
# the answers are identical either way, and only an emitted-SQL capture
# shows it.  Toy-scale fixtures (regress, TAP)
# route around the aggregate tree pushdown entirely, so the ONLY
# environment where engagement is assertable is a loaded bench dataset.
# Run this after any bench image bounce; it is the durable form of the
# rule "an optimization invisible to correctness tests ships with an
# engagement proof."
#
# Usage: PDB_CONTAINER=plexaridb-bench ./bench/verify_tier_engagement.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

CONTAINER="${PDB_CONTAINER:-plexaridb-bench}"
DB="${PDB_DATABASE:-plexaridb}"
PSQL="docker exec -i $CONTAINER psql -U postgres -d $DB -At"

read -r TOPO ELIS <<< "$($PSQL <<'SQL' | tail -1
SET search_path = plexaridb, public, pg_catalog;
SET plexaridb.expand_csr_topology = on;
SET statement_timeout = '300s';
SELECT pdb_gai_stats_reset();
-- an ic6-shaped aggregate: point source, chain, labeled target --
-- the smallest shape that exercises the tree pushdown's elision on
-- real data (Person 2608 exists in every LDBC SF load)
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:Person {id: 2608})-[:KNOWS]-(friend:Person)<-[:HAS_MEMBER]-(forum:Forum)-[:CONTAINER_OF]->(post:Post) RETURN forum.id AS f, count(DISTINCT post) AS n ORDER BY n DESC, f LIMIT 5$Q$);
SELECT pdb_csr_topo_hits() || ' ' || pdb_csr_label_elisions();
SQL
)"

echo "tier engagement: csr_topo=$TOPO label_elisions=$ELIS"
if [ "${TOPO:-0}" -lt 1 ] 2>/dev/null; then
    echo "FAIL: the CSR tier did not serve the aggregate shape"; exit 1
fi
if [ "${ELIS:-0}" -lt 1 ] 2>/dev/null; then
    echo "FAIL: label elision did not engage (a label predicate in its array form)"; exit 1
fi
echo "PASS: tier served and elision engaged"
