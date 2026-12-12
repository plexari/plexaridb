#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# One snapshot across the graph walk and the SQL it calls: a revoke that
# commits while a reader's transaction is open does not reach that reader.
# ============================================================================
#
# A viewer owns four documents in the graph; an ordinary SQL table,
# acl_visible, grants the viewer three of them.  The retrieval query walks
# the graph and filters by the ACL table in the same statement:
#
#   MATCH (a:Owner)-[:OWNS]->(d:Document)
#   WHERE id(a) = 1 AND d.topic = 'ml'
#     AND id(d) IN pdb_sql("SELECT document_id FROM acl_visible WHERE viewer_id = 1")
#
# A reader opens a REPEATABLE READ transaction and takes its snapshot; a
# second session then commits a revoke of one document.  The reader's
# query must still return all three: pdb_sql() reads the ACL table under
# the reader's snapshot, the same one the walk reads, not a fresh one.  A
# stack that walks one store and checks the ACL in another reads the two
# at different moments, and the revoke reaches one side and not the other.
# A new transaction then sees the revoke, so two documents come back.
#
# ASSERTIONS: this script exits non-zero if either result differs.
#
# Usage:   ./examples/single_snapshot_acl_demo.sh
# Requires the plexaridb-dev container running.
#
# Documentation:  docs/src/content/docs/concepts/snapshot-consistency.md
# ============================================================================

set -uo pipefail

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="${PDB_DB:-acl_snapshot_demo}"
FAILURES=0

psql_q() { docker exec -i "$CONTAINER" psql -X -U postgres -d "$1" -q -t -A -c "$2" 2>&1; }
q()      { psql_q "$DB" "$1"; }

expect() {  # expect <label> <actual> <wanted>
    if [ "$2" = "$3" ]; then
        printf '    ✓ %s\n' "$1"
    else
        printf '    ✗ %s\n        got:    %s\n        wanted: %s\n' "$1" "$2" "$3"
        FAILURES=$((FAILURES + 1))
    fi
}

WORK=$(mktemp -d)
cleanup() {
    exec 3>&- 2>/dev/null
    psql_q postgres "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT
psql_q postgres "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null
psql_q postgres "CREATE DATABASE $DB;" >/dev/null
q "CREATE EXTENSION plexaridb;" >/dev/null
q "ALTER DATABASE $DB SET search_path = plexaridb, public;" >/dev/null

echo "=== 1. One owner, four documents, an ACL granting three ==="
docker exec -i "$CONTAINER" psql -X -U postgres -d "$DB" -q -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE TABLE acl_visible (
    viewer_id   bigint NOT NULL,
    document_id bigint NOT NULL,
    PRIMARY KEY (viewer_id, document_id)
);
SELECT pdb_create_node(1,   'Owner',    '{"name": "alice"}');
SELECT pdb_create_node(101, 'Document', '{"title": "doc-A", "topic": "ml"}');
SELECT pdb_create_node(102, 'Document', '{"title": "doc-B", "topic": "ml"}');
SELECT pdb_create_node(103, 'Document', '{"title": "doc-C", "topic": "ml"}');
SELECT pdb_create_node(104, 'Document', '{"title": "doc-D", "topic": "ml"}');
SELECT pdb_create_edge(1, d, 'OWNS', '{}') FROM unnest(ARRAY[101, 102, 103, 104]) AS d;
INSERT INTO acl_visible VALUES (1, 101), (1, 102), (1, 103);
SQL

QUERY="SELECT string_agg(j->>'title', ',' ORDER BY j->>'title')
  FROM pdb_cypher(\$cyp\$
    MATCH (a:Owner)-[:OWNS]->(d:Document)
    WHERE id(a) = 1 AND d.topic = 'ml'
      AND id(d) IN pdb_sql(\"SELECT document_id FROM acl_visible WHERE viewer_id = 1\")
    RETURN d.title AS title
  \$cyp\$) AS j;"

echo ""
echo "=== 2. With no concurrent writer ==="
expect "the walk returns the three granted documents" "$(q "$QUERY")" "doc-A,doc-B,doc-C"

echo ""
echo "=== 3. A revoke commits while the reader's transaction is open ==="
# The reader is one psql session fed through a FIFO, so its transaction
# stays open while the writer, a second session, commits.
mkfifo "$WORK/reader"
docker exec -i "$CONTAINER" psql -X -U postgres -d "$DB" -q -t -A \
    < "$WORK/reader" > "$WORK/reader.out" 2>&1 &
READER=$!
exec 3>"$WORK/reader"
echo "BEGIN ISOLATION LEVEL REPEATABLE READ;" >&3
echo "SELECT 'snapshot taken';" >&3
for _ in $(seq 50); do grep -q 'snapshot taken' "$WORK/reader.out" && break; sleep 0.1; done
expect "the reader holds its snapshot before the writer starts" \
    "$(grep -c 'snapshot taken' "$WORK/reader.out")" "1"

q "DELETE FROM acl_visible WHERE viewer_id = 1 AND document_id = 103;" >/dev/null
echo "    writer committed: DELETE FROM acl_visible ... document_id = 103"

echo "$QUERY" >&3
echo "COMMIT;" >&3
exec 3>&-
wait "$READER"
expect "the open reader still sees all three: the revoke is after its snapshot" \
    "$(grep -v 'snapshot taken' "$WORK/reader.out" | grep -v '^$' | sed -n '1p')" "doc-A,doc-B,doc-C"
expect "a new transaction sees the revoke" "$(q "$QUERY")" "doc-A,doc-B"

echo ""
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS — the walk and the ACL it calls read one snapshot."
    exit 0
fi
echo "FAIL — $FAILURES assertion(s) did not hold."
exit 1
