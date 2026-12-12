#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# pdb_sql() inside Cypher (an IN-subquery the executor pushes down)
# against the two-step pattern: a set-returning pdb_cypher call filtered
# by an SQL semi-join.
#
# The target this measures: a hybrid query (graph + relational) runs as
# one plan and beats the two-step pattern by at least 3x.
#
# Setup: 100K Persons, 1M KNOWS edges, plus a relational `purchases`
# table where 10% of users have recent=TRUE.  The Cypher query
# returns each Person's friend count, filtered by recent=TRUE.
#
# Pattern A (set-returning pdb_cypher + SQL semi-join):
#   SELECT * FROM pdb_cypher('MATCH (n)-[:KNOWS]->(f) RETURN id(n), count(f)') cy
#   WHERE ((cy)->>'id')::bigint IN (SELECT user_id FROM purchases WHERE recent);
#
# Pattern B (pdb_sql pushed into the Cypher statement):
#   pdb_cypher(
#     'MATCH (n)-[:KNOWS]->(f)
#      WHERE id(n) IN pdb_sql("SELECT user_id FROM purchases WHERE recent")
#      RETURN id(n), count(f)')
#
# A returns all 100K rows from Cypher then filters; B pushes the
# subquery into ScanNodes so Cypher only emits rows for the 10K
# recent users.
#
# Usage:
#   ./bench/micro/bench_cypher_id_in_sql.sh [iterations]
# Default: 10 iters, median.

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="plexaridb"
ITERS="${1:-10}"

PSQL=(docker exec "$CONTAINER" psql -U postgres "$DB" -t -A -X)

echo "=== Phase C.1 — id-in-sql cross-engine pushdown ==="
echo "Iters     : $ITERS"
echo

# Verify the dataset is present: Person nodes and KNOWS edges, which
# this bench does not create.  The purchases table is created below, so
# that part is self-contained.
NODE_COUNT=$("${PSQL[@]}" -c "SELECT count(*) FROM pdb_nodes WHERE node_type='Person';")
EDGE_COUNT=$("${PSQL[@]}" -c "SELECT count(*) FROM pdb_edges WHERE edge_type='KNOWS';")
echo "  pdb_nodes (Person) = $NODE_COUNT"
echo "  pdb_edges (KNOWS)  = $EDGE_COUNT"

if [ "$NODE_COUNT" -lt 10000 ] || [ "$EDGE_COUNT" -lt 100000 ]; then
    echo
    # bench_graph_bulk_load.sh does not produce this dataset: it loads
    # BulkUser nodes and BULK_KNOWS relationships into its own graph.
    # Print the load this bench needs instead.
    cat <<'SETUP'
  Setup required: at least 10K nodes labelled Person (node_type 'Person'
  and node_labels containing 'Person') and 100K KNOWS relationships in
  the default graph of database plexaridb.  This loads 100K Persons and
  1M KNOWS relationships, appending to the default graph:

    SELECT pdb_graph_bulk_load(
      nodes_query := $q$SELECT 4000000 + i AS node_id,
                               ARRAY['Person']::text[] AS node_labels,
                               'Person' AS node_type
                        FROM generate_series(1, 100000) AS i$q$,
      edges_query := $q$SELECT 4000001 + (i::bigint * 31 % 100000) AS from_node,
                               4000001 + ((i::bigint * 7919 + 13) % 100000) AS to_node,
                               'KNOWS' AS edge_type
                        FROM generate_series(1, 1000000) AS i$q$,
      mode := 'append');
SETUP
    exit 1
fi

# Make sure purchases exists with ~10% recent.
"${PSQL[@]}" -c "
DROP TABLE IF EXISTS bench_iisql_purchases;
CREATE TABLE bench_iisql_purchases AS
SELECT node_id AS user_id, (node_id % 10 = 0) AS recent
FROM pdb_nodes WHERE node_type='Person';
CREATE INDEX ON bench_iisql_purchases(recent) WHERE recent;
ANALYZE bench_iisql_purchases;
" > /dev/null
RECENT_COUNT=$("${PSQL[@]}" -c "SELECT count(*) FROM bench_iisql_purchases WHERE recent;")
echo "  recent users        = $RECENT_COUNT"
echo

# Same-session timing (cypher cache per-backend; per-iter `psql -c`
# would cold-parse every time).
time_run() {
    local query="$1"; shift
    local script
    local i
    script=$'\\timing on\n'
    # Warm up
    for ((i = 0; i < 3; i++)); do
        script+="$query"$'\n'
    done
    script+=$'SELECT \'__BEGIN_MEASURE__\';\n'
    for ((i = 0; i < ITERS; i++)); do
        script+="$query"$'\n'
    done
    out=$(printf '%s' "$script" | docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -X 2>&1)
    echo "$out" \
        | awk '/__BEGIN_MEASURE__/{flag=1; next} flag && /^Time:/{print $2}' \
        | sort -g \
        | awk -v n="$ITERS" '{ a[NR]=$1 } END { printf("%.0f", a[int(n/2)+1]) }'
}

# ----- Positive (IN) forms: source and dst -----
SRC_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (n:Person)-[:KNOWS]->(f) RETURN id(n) AS id, count(f) AS friends') AS cy WHERE ((cy)->>'id')::bigint IN (SELECT user_id FROM bench_iisql_purchases WHERE recent);"
SRC_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (n:Person)-[:KNOWS]->(f) WHERE id(n) IN pdb_sql(\"SELECT user_id FROM bench_iisql_purchases WHERE recent\") RETURN id(n) AS id, count(f) AS friends');"

DST_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid') AS cy WHERE ((cy)->>'bid')::bigint IN (SELECT user_id FROM bench_iisql_purchases WHERE recent);"
DST_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) WHERE id(b) IN pdb_sql(\"SELECT user_id FROM bench_iisql_purchases WHERE recent\") RETURN id(a) AS aid, id(b) AS bid');"

# ----- Negated (NOT IN) forms.  Use a selective NOT-IN set (filter
# excludes most rows) so the result set is small and the pushdown's
# win is visible.  With non-selective NOT IN (most rows pass) the
# JSONB-construction cost dominates and the relational filter cost
# is tiny in either path.  The selective set is the users below the
# 90th percentile of user ids, which leaves about a tenth of the users
# surviving whatever range the dataset's ids occupy.
NOTIN_CUTOFF=$("${PSQL[@]}" -c "SELECT percentile_disc(0.9) WITHIN GROUP (ORDER BY user_id) FROM bench_iisql_purchases;")
NOTIN_SQL="SELECT user_id FROM bench_iisql_purchases WHERE user_id < $NOTIN_CUTOFF"
DST_NOT_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid') AS cy WHERE ((cy)->>'bid')::bigint NOT IN ($NOTIN_SQL);"
DST_NOT_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) WHERE NOT (id(b) IN pdb_sql(\"$NOTIN_SQL\")) RETURN id(a) AS aid, id(b) AS bid');"

# ----- Property-form (FK-style join): n.<prop> IN pdb_sql(...) -----
# Synthesize an email property on every Person + a reference table.
"${PSQL[@]}" -c "
DROP TABLE IF EXISTS bench_emails;
CREATE TABLE bench_emails AS
SELECT 'u' || node_id || '@x.io' AS email, (node_id % 5 = 0) AS verified
FROM pdb_nodes WHERE node_type='Person';
ALTER TABLE bench_emails ADD PRIMARY KEY (email);
ANALYZE bench_emails;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{email}', to_jsonb('u' || node_id || '@x.io'))
WHERE node_type='Person' AND properties->>'email' IS NULL;
" > /dev/null

PROP_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (n:Person) RETURN id(n) AS id, n.email AS email') AS cy WHERE (cy->>'email') IN (SELECT email FROM bench_emails WHERE verified);"
PROP_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (n:Person) WHERE n.email IN pdb_sql(\"SELECT email FROM bench_emails WHERE verified\") RETURN id(n)');"

# ----- Property NOT IN (anti-join, FK-style).  Selective subset:
# emails of the unverified ~80% (4 of 5 modulo).  Two-step keeps
# rows where n.email is NOT in that big set; pushdown emits
# `properties->>'email' NOT IN (...)`. -----
PROP_NOT_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (n:Person) RETURN id(n) AS id, n.email AS email') AS cy WHERE (cy->>'email') NOT IN (SELECT email FROM bench_emails WHERE NOT verified);"
PROP_NOT_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (n:Person) WHERE NOT (n.email IN pdb_sql(\"SELECT email FROM bench_emails WHERE NOT verified\")) RETURN id(n)');"

# ----- $param-bound pdb_sql: same shape, SQL passed via params map.
# Tests the parameterized form -- the cached Cypher template is
# reusable across different SQL filters without string-concatenating
# into the Cypher text.  Two-step has no equivalent (would have to
# build a separate query); we time the pushed variant standalone
# and report it against PROP_PUSHED to show $param vs literal parity. -----
PARAM_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (n:Person) WHERE n.email IN pdb_sql(\$emls) RETURN id(n)', jsonb_build_object('emls', 'SELECT email FROM bench_emails WHERE verified'));"

# ----- 3-way same-side AND chaining.  Three independent relational
# filters (recent purchase, audited, premium) all gating dst.
# Two-step: emit all friends, manually intersect three sets in SQL.
# Pushed: emit only friends matching all three, in one operator tree.
"${PSQL[@]}" -c "
DROP TABLE IF EXISTS bench_audited;
CREATE TABLE bench_audited AS
SELECT node_id AS uid FROM pdb_nodes WHERE node_type='Person' AND node_id % 7 = 0;
ANALYZE bench_audited;
DROP TABLE IF EXISTS bench_premium;
CREATE TABLE bench_premium AS
SELECT node_id AS uid FROM pdb_nodes WHERE node_type='Person' AND node_id % 11 = 0;
ANALYZE bench_premium;
" > /dev/null

THREEW_TWO_STEP="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid') AS cy WHERE ((cy)->>'bid')::bigint IN (SELECT user_id FROM bench_iisql_purchases WHERE recent) AND ((cy)->>'bid')::bigint IN (SELECT uid FROM bench_audited) AND ((cy)->>'bid')::bigint IN (SELECT uid FROM bench_premium);"
THREEW_PUSHED="SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) WHERE id(b) IN pdb_sql(\"SELECT user_id FROM bench_iisql_purchases WHERE recent\") AND id(b) IN pdb_sql(\"SELECT uid FROM bench_audited\") AND id(b) IN pdb_sql(\"SELECT uid FROM bench_premium\") RETURN id(a) AS aid, id(b) AS bid');"

echo "[ 1/12] Src IN, two-step..."
SRC_A_MS=$(time_run "$SRC_TWO_STEP")
echo "  median: ${SRC_A_MS} ms"

echo "[ 2/12] Src IN, pushed..."
SRC_B_MS=$(time_run "$SRC_PUSHED")
echo "  median: ${SRC_B_MS} ms"

echo "[ 3/12] Dst IN, two-step..."
DST_A_MS=$(time_run "$DST_TWO_STEP")
echo "  median: ${DST_A_MS} ms"

echo "[ 4/12] Dst IN, pushed..."
DST_B_MS=$(time_run "$DST_PUSHED")
echo "  median: ${DST_B_MS} ms"

echo "[ 5/12] Dst NOT IN (selective), two-step..."
DST_NOT_A_MS=$(time_run "$DST_NOT_TWO_STEP")
echo "  median: ${DST_NOT_A_MS} ms"

echo "[ 6/12] Dst NOT IN (selective), pushed..."
DST_NOT_B_MS=$(time_run "$DST_NOT_PUSHED")
echo "  median: ${DST_NOT_B_MS} ms"

echo "[ 7/12] Property IN (n.email IN <sql>), two-step..."
PROP_A_MS=$(time_run "$PROP_TWO_STEP")
echo "  median: ${PROP_A_MS} ms"

echo "[ 8/12] Property IN, pushed..."
PROP_B_MS=$(time_run "$PROP_PUSHED")
echo "  median: ${PROP_B_MS} ms"

echo "[ 9/12] Property NOT IN (selective), two-step..."
PROP_NOT_A_MS=$(time_run "$PROP_NOT_TWO_STEP")
echo "  median: ${PROP_NOT_A_MS} ms"

echo "[10/12] Property NOT IN (selective), pushed..."
PROP_NOT_B_MS=$(time_run "$PROP_NOT_PUSHED")
echo "  median: ${PROP_NOT_B_MS} ms"

echo "[11/12] Property IN, \$param-bound (parity vs literal)..."
PARAM_B_MS=$(time_run "$PARAM_PUSHED")
echo "  median: ${PARAM_B_MS} ms"

echo "[12/12] Dst 3-way AND (recent ∩ audited ∩ premium), two-step vs pushed..."
THREEW_A_MS=$(time_run "$THREEW_TWO_STEP")
echo "  two-step median: ${THREEW_A_MS} ms"
THREEW_B_MS=$(time_run "$THREEW_PUSHED")
echo "  pushed   median: ${THREEW_B_MS} ms"

print_speedup() {
    local label="$1"; local a="$2"; local b="$3"
    if [ "${b:-0}" -gt 0 ] && [ "${a:-0}" -gt 0 ]; then
        local s
        s=$(awk "BEGIN { printf \"%.2f\", $a / $b }")
        local p
        p=$(awk "BEGIN { print ($a >= $b * 3) }")
        local note="  Did not pass 3x bar (real win if >1x)"
        if [ "$p" = "1" ]; then note="  PASS: ≥3x over two-step"; fi
        printf "  %-22s %5d ms vs %5d ms = %5sx%s\n" "$label" "$a" "$b" "$s" "$note"
    fi
}

echo
echo "=== RESULTS ==="
print_speedup "src id IN:"          "$SRC_A_MS"      "$SRC_B_MS"
print_speedup "dst id IN:"          "$DST_A_MS"      "$DST_B_MS"
print_speedup "dst id NOT IN (sel):" "$DST_NOT_A_MS"  "$DST_NOT_B_MS"
print_speedup "src n.prop IN:"      "$PROP_A_MS"     "$PROP_B_MS"
print_speedup "src n.prop NOT IN:"  "$PROP_NOT_A_MS" "$PROP_NOT_B_MS"
print_speedup "dst id 3-way AND:"   "$THREEW_A_MS"   "$THREEW_B_MS"
echo
# Param vs literal parity check (no two-step equivalent).
if [ "${PARAM_B_MS:-0}" -gt 0 ] && [ "${PROP_B_MS:-0}" -gt 0 ]; then
    p=$(awk "BEGIN { printf \"%.2fx\", $PARAM_B_MS / $PROP_B_MS }")
    printf "  %-22s %5d ms (literal: %5d ms, ratio: %s — should be near 1x)\n" \
        "\$param-bound parity:" "$PARAM_B_MS" "$PROP_B_MS" "$p"
fi

# Optional: write structured results when JSON_OUT is set.
if [ -n "${JSON_OUT:-}" ]; then
    mkdir -p "$(dirname "$JSON_OUT")"
    cat > "$JSON_OUT" <<JSON
{
  "phase": "C.1 + C.3",
  "dataset": {
    "persons": $NODE_COUNT,
    "knows_edges": $EDGE_COUNT,
    "recent_users": $RECENT_COUNT
  },
  "iters": $ITERS,
  "scenarios": {
    "src_id_IN":          {"two_step_ms": $SRC_A_MS,     "pushed_ms": $SRC_B_MS},
    "dst_id_IN":          {"two_step_ms": $DST_A_MS,     "pushed_ms": $DST_B_MS},
    "dst_id_NOT_IN":      {"two_step_ms": $DST_NOT_A_MS, "pushed_ms": $DST_NOT_B_MS},
    "src_prop_IN":        {"two_step_ms": $PROP_A_MS,    "pushed_ms": $PROP_B_MS},
    "src_prop_NOT_IN":    {"two_step_ms": $PROP_NOT_A_MS,"pushed_ms": $PROP_NOT_B_MS},
    "dst_id_3way_AND":    {"two_step_ms": $THREEW_A_MS,  "pushed_ms": $THREEW_B_MS},
    "param_vs_literal":   {"literal_ms": $PROP_B_MS,     "param_ms": $PARAM_B_MS}
  }
}
JSON
    echo "  results JSON: $JSON_OUT"
fi
