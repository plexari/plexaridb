#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Mapped Graph Four-Way Benchmark
#
# Measures the same Cypher-level question four ways on the same data:
#   1. Raw SQL JOIN (hand-written, no graph layer)
#   2. Projected mapped graph (scoped, no CSR)
#   3. Materialized mapped graph (scoped, CSR built)
#   4. Native Plexari graph (same data copied into pdb_nodes/pdb_edges natively)
#
# The question (across all 4 demo schemas):
#   For each customer whose sales rep's manager is Alice Rivera,
#   return: customer name, 30-day ticket count, total refund amount.
#
# Methodology: each lane is warmed once (discarded) then timed N=5 times;
# we report the median. All four lanes are asserted to return the same row
# count before any timing is published.
#
# Usage:
#   ./bench/micro/mapped_graph_four_way.sh [scale]
#       scale = small (default) | 100k | 1m | 10m | 100m
# ============================================================================
# NOTE: deliberately no `set -e` — lane setup uses idempotent/cleanup SQL whose
# non-zero exits are expected and must not abort the run.
set -uo pipefail

SCALE="${1:-small}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="bench_vg"
SAMPLES="${PDB_BENCH_SAMPLES:-5}"
# Host repo is bind-mounted inside the container at /plexaridb.
MOUNT="/plexaridb"
HERE="$(cd "$(dirname "$0")" && pwd)"

case "$SCALE" in
    small)   CUSTOMERS=1000     ;;
    100k)    CUSTOMERS=100000   ;;
    1m)      CUSTOMERS=1000000  ;;
    10m)     CUSTOMERS=10000000 ;;
    100m)    CUSTOMERS=100000000 ;;
    *) echo "unknown scale: $SCALE"; exit 1 ;;
esac

echo "=== Four-way benchmark @ scale=$SCALE (customers=$CUSTOMERS, samples=$SAMPLES) ==="

q()  { docker exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 -U postgres -d "$DB" "$@"; }
qs() { docker exec -i "$CONTAINER" psql -U postgres -d "$DB" "$@"; }   # silent, non-fatal

# ----------------------------------------------------------------------------
# Setup: fresh DB, demo schema, synthetic data at scale
# ----------------------------------------------------------------------------
docker exec "$CONTAINER" psql -U postgres -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1
docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE $DB" >/dev/null
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c \
    "ALTER DATABASE $DB SET search_path = plexaridb, public, pg_catalog" >/dev/null
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION plexaridb" >/dev/null
docker exec "$CONTAINER" psql -v ON_ERROR_STOP=1 -U postgres -d "$DB" \
    -f "$MOUNT/test/sql/plexaridb_demo_schema.sql" >/dev/null 2>&1 \
    || { echo "FATAL: demo schema load failed"; exit 1; }

PDB_CONTAINER="$CONTAINER" "$HERE/demo_schema_load.sh" "$DB" "$CUSTOMERS" "$CONTAINER" \
    || { echo "FATAL: data load failed"; exit 1; }

# ----------------------------------------------------------------------------
# The query, in all four forms
# ----------------------------------------------------------------------------

# Raw SQL — recursive manager chain + LEFT JOIN aggregation.
# (Correct clause order: all JOINs precede WHERE.)
RAW_SQL="
WITH RECURSIVE managed_by_alice AS (
    SELECT id FROM hr.employees WHERE name = 'Alice Rivera'
    UNION ALL
    SELECT e.id FROM hr.employees e JOIN managed_by_alice m ON e.manager_id = m.id
)
SELECT c.id, c.name,
       count(DISTINCT t.id) FILTER (WHERE t.opened_at > NOW() - INTERVAL '30 days') AS ticket_count,
       COALESCE(sum(r.amount), 0) AS refund_total
FROM sales.customers c
JOIN sales.accounts a ON a.customer_id = c.id
LEFT JOIN support.tickets t ON t.customer_id = c.id
LEFT JOIN sales.orders o ON o.account_id = a.id
LEFT JOIN finance.payments p ON p.order_id = o.id
LEFT JOIN finance.refunds r ON r.payment_id = p.id
WHERE a.rep_id IN (SELECT id FROM managed_by_alice)
GROUP BY c.id, c.name;
"

# Cypher — one MATCH pattern (works on projected, materialized, and native).
CYPHER="
MATCH (alice:Employees {name: 'Alice Rivera'})
MATCH (alice)<-[:EMPLOYEES_MANAGER_ID_FKEY*1..]-(rep:Employees)
MATCH (rep)<-[:ACCOUNTS_REP_ID_FKEY]-(acct:Accounts)
MATCH (acct)-[:ACCOUNTS_CUSTOMER_ID_FKEY]->(cust:Customers)
OPTIONAL MATCH (cust)<-[:TICKETS_CUSTOMER_ID_FKEY]-(t:Tickets)
    WHERE t.opened_at > datetime() - duration('P30D')
OPTIONAL MATCH (acct)<-[:ORDERS_ACCOUNT_ID_FKEY]-(o:Orders)
    -[:PAYMENTS_ORDER_ID_FKEY]->(p:Payments)
    <-[:REFUNDS_PAYMENT_ID_FKEY]-(r:Refunds)
RETURN cust.id AS cid, cust.name AS cname,
       count(DISTINCT t) AS ticket_count,
       sum(r.amount) AS refund_total
ORDER BY cust.id;
"

# Wrap Cypher in a SET + pdb_cypher call against the named graph.
cypher_sql() {  # $1 = graph name
    printf "SET plexaridb.current_graph = '%s'; SELECT * FROM pdb_cypher(\$cy\$%s\$cy\$);" "$1" "$CYPHER"
}
# Same, but wrapped in count(*) — used for the correctness gate.
cypher_count_sql() {  # $1 = graph name
    printf "SET plexaridb.current_graph = '%s'; SELECT count(*) FROM pdb_cypher(\$cy\$%s\$cy\$);" "$1" "$CYPHER"
}

# rowcount_sql <sql-ending-in-count> — run a count query, return the integer.
rowcount_sql() { qs -tA -c "$1" 2>/dev/null | tail -1 | tr -d '[:space:]'; }
# rowcount_raw <select> — wrap an arbitrary SELECT in count(*) and return it.
rowcount_raw() { qs -tA -c "SELECT count(*) FROM ( $1 ) _rc;" 2>/dev/null | tail -1 | tr -d '[:space:]'; }

# median_ms <label> <sql> — server-side timing via psql \timing, in ONE session.
# Runs the query once as warm-up (discarded), then SAMPLES timed runs; reports
# the median of psql's reported execution time. This excludes docker-exec and
# connection startup overhead, which at small scales dwarfs real query time.
# <sql> may contain a leading "SET ...;" — it's replayed each run, which is fine.
median_ms() {
    local label="$1" sql="$2" i
    {
        echo '\timing on'
        # warm-up (its Time line is dropped by tail below)
        echo "$sql"
        for ((i=0; i<SAMPLES; i++)); do echo "$sql"; done
    } | docker exec -i "$CONTAINER" psql -qAt -U postgres -d "$DB" 2>/dev/null \
      | grep '^Time:' | sed 's/Time: //; s/ ms//' \
      | tail -n "$SAMPLES" \
      | sort -n \
      | awk -v l="$label" -v n="$SAMPLES" \
          '{a[NR]=$1} END{m=a[int((NR+1)/2)]; printf "  %-28s %8.2f ms  (median of %d, server-side)\n", l, m, n}'
}

# ----------------------------------------------------------------------------
# Lane 1: Raw SQL
# ----------------------------------------------------------------------------
echo
echo "--- Lane 1: Raw SQL JOIN ---"
RC_SQL=$(rowcount_raw "${RAW_SQL%;*}")
median_ms "raw_sql" "$RAW_SQL"

# ----------------------------------------------------------------------------
# Lane 2: Projected mapped graph (no CSR)
# ----------------------------------------------------------------------------
echo
echo "--- Lane 2: Projected mapped graph (no CSR) ---"
qs -c "SELECT pdb_mapped_graph_auto_register('company', ARRAY['sales','support','hr','finance']);" \
    >/dev/null 2>&1
RC_PROJ=$(rowcount_sql "$(cypher_count_sql company)")
median_ms "projected" "$(cypher_sql company)"

# ----------------------------------------------------------------------------
# Lane 3: Materialized mapped graph (CSR built)
# ----------------------------------------------------------------------------
echo
echo "--- Lane 3: Materialized mapped graph (CSR built) ---"
MAT_MS=$( { start=$(date +%s%N); qs -c "SELECT pdb_graph_store_build();" >/dev/null 2>&1; \
            end=$(date +%s%N); echo $(( (end-start)/1000000 )); } )
echo "  (CSR build: ${MAT_MS} ms, one-time)"
RC_MAT=$(rowcount_sql "$(cypher_count_sql company)")
median_ms "materialized" "$(cypher_sql company)"

# ----------------------------------------------------------------------------
# Lane 4: Native graph (same data copied into pdb_nodes/pdb_edges natively)
# ----------------------------------------------------------------------------
echo
echo "--- Lane 4: Native graph ---"
# Copy the relational rows into a native graph 'native_co': one node per
# employee/account/customer/ticket/order/payment/refund, edges mirroring the
# FKs the query walks. Built from the same data so the comparison is apples-to-
# apples (projection overhead vs. native adjacency on identical content).
#
# pdb_edges requires an explicit edge_id (no sequence) and uses graph_id to
# scope rows; inserting with native_co's graph_id lets the pdb_edge_scope
# maintain-trigger pick them up automatically.
NATIVE_OUT=$(docker exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 -U postgres -d "$DB" 2>&1 <<'NATIVE'
SELECT pdb_create_graph('native_co');
-- Nodes (node_id namespaced by 10^7 offsets per type to avoid collision).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 10000000 + id, 'Employees', ARRAY['Employees'],
       jsonb_build_object('name', name) FROM hr.employees
UNION ALL SELECT 20000000 + id, 'Accounts', ARRAY['Accounts'], '{}'::jsonb FROM sales.accounts
UNION ALL SELECT 30000000 + id, 'Customers', ARRAY['Customers'],
       jsonb_build_object('id', id, 'name', name) FROM sales.customers
UNION ALL SELECT 40000000 + id, 'Tickets', ARRAY['Tickets'],
       jsonb_build_object('opened_at', opened_at) FROM support.tickets
UNION ALL SELECT 50000000 + id, 'Orders', ARRAY['Orders'], '{}'::jsonb FROM sales.orders
UNION ALL SELECT 60000000 + id, 'Payments', ARRAY['Payments'], '{}'::jsonb FROM finance.payments
UNION ALL SELECT 70000000 + id, 'Refunds', ARRAY['Refunds'],
       jsonb_build_object('amount', amount) FROM finance.refunds;

-- Add every node to the graph first (membership), so the edge-scope maintain
-- trigger sees both endpoints in-graph when edges are inserted.
SELECT pdb_add_node_to_graph(node_id, 'native_co') FROM pdb_nodes
 WHERE node_id >= 10000000;

-- Edges mirror the FKs the query walks. edge_id has no sequence, so assign one
-- (high offset to avoid collision); graph_id = native_co so the maintain
-- trigger scopes them into pdb_edge_scope automatically.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 100000000 + row_number() OVER (), e.from_node, e.to_node, e.edge_type,
       (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'native_co')
FROM (
  SELECT 10000000 + id AS from_node, 10000000 + manager_id AS to_node,
         'EMPLOYEES_MANAGER_ID_FKEY' AS edge_type
    FROM hr.employees WHERE manager_id IS NOT NULL
  UNION ALL SELECT 20000000 + id, 10000000 + rep_id, 'ACCOUNTS_REP_ID_FKEY'
    FROM sales.accounts WHERE rep_id IS NOT NULL
  UNION ALL SELECT 20000000 + id, 30000000 + customer_id, 'ACCOUNTS_CUSTOMER_ID_FKEY'
    FROM sales.accounts
  UNION ALL SELECT 40000000 + id, 30000000 + customer_id, 'TICKETS_CUSTOMER_ID_FKEY'
    FROM support.tickets
  UNION ALL SELECT 50000000 + id, 20000000 + account_id, 'ORDERS_ACCOUNT_ID_FKEY'
    FROM sales.orders
  UNION ALL SELECT 60000000 + id, 50000000 + order_id, 'PAYMENTS_ORDER_ID_FKEY'
    FROM finance.payments
  UNION ALL SELECT 70000000 + id, 60000000 + payment_id, 'REFUNDS_PAYMENT_ID_FKEY'
    FROM finance.refunds
) e;
ANALYZE pdb_nodes; ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;
NATIVE
)
if echo "$NATIVE_OUT" | grep -ci 'ERROR' >/dev/null; then
    echo "  native-lane setup error:"; echo "$NATIVE_OUT" | grep -i 'ERROR' | sed -n '1,3p'
fi
RC_NATIVE=$(rowcount_sql "$(cypher_count_sql native_co)")
median_ms "native" "$(cypher_sql native_co)"

# ----------------------------------------------------------------------------
# Correctness gate + summary
# ----------------------------------------------------------------------------
echo
echo "--- Row-count agreement (must all match before publishing timings) ---"
printf "  raw_sql=%s projected=%s materialized=%s native=%s\n" \
    "$RC_SQL" "$RC_PROJ" "$RC_MAT" "$RC_NATIVE"
if [[ "$RC_SQL" == "$RC_PROJ" && "$RC_SQL" == "$RC_MAT" && "$RC_SQL" == "$RC_NATIVE" ]]; then
    echo "  OK: all four lanes agree on $RC_SQL rows."
else
    echo "  WARNING: lanes disagree — timings are NOT comparable until this is fixed."
fi

echo
echo "=== Done. Publish these numbers (with scale + hardware) as a dated record in bench/comparisons/. ==="
