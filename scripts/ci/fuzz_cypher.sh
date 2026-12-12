#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Cypher Fuzz Testing Engine
#
# SQLSmith-style random query generator for Cypher. Generates syntactically
# plausible queries from grammar rules and executes them against PlexariDB.
#
# Philosophy: errors are FINE (wrong types, missing properties, syntax issues).
# Only CRASHES (segfaults, server disconnects) are failures.
#
# Usage:
#   ./scripts/ci/fuzz_cypher.sh              # 500 random queries
#   ./scripts/ci/fuzz_cypher.sh --fast       # 50 random queries
#   ./scripts/ci/fuzz_cypher.sh --count 200  # custom count
#
# Exit codes:
#   0 = no crashes
#   1 = at least one crash detected
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONTAINER="$PDB_CONTAINER"
DB="plexaridb"
NUM_QUERIES=100
QUERY_TIMEOUT=5

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --fast) NUM_QUERIES=50; shift ;;
        --count) NUM_QUERIES="$2"; shift 2 ;;
        *) shift ;;
    esac
done

OK=0; ERROR=0; CRASH=0; TOTAL=0
CRASH_LOG=""

# ---------------------------------------------------------------------------
# Helpers: random selection from arrays
# ---------------------------------------------------------------------------
rand_int() {
    # rand_int min max — inclusive
    local min=$1 max=$2
    echo $(( RANDOM % (max - min + 1) + min ))
}

rand_pick() {
    # rand_pick "a" "b" "c" — pick one
    local arr=("$@")
    echo "${arr[RANDOM % ${#arr[@]}]}"
}

rand_bool() {
    (( RANDOM % 2 ))
}

# ---------------------------------------------------------------------------
# Grammar building blocks
# ---------------------------------------------------------------------------
LABELS=("FuzzNode" "FuzzEdge" "FuzzAux" "Person" "Company")
PROPS=("name" "val" "score" "active" "tag" "idx" "weight")
REL_TYPES=("FUZZ_REL" "FUZZ_LINK" "KNOWS" "HAS" "OWNS" "REFS")
VARS=("n" "m" "a" "b" "c" "x" "y" "z" "r" "p" "q")
FUNCS_AGG=("count" "sum" "collect" "min" "max" "avg")
FUNCS_SCALAR=("size" "head" "tail" "toLower" "toUpper" "abs" "coalesce" "id" "type" "labels" "length" "range" "keys")
COMPARISONS=(">" "<" "=" "<>" ">=" "<=")
BOOL_OPS=("AND" "OR")

rand_var() { rand_pick "${VARS[@]}"; }
rand_label() { rand_pick "${LABELS[@]}"; }
rand_rel_type() { rand_pick "${REL_TYPES[@]}"; }
rand_prop() { rand_pick "${PROPS[@]}"; }

rand_literal() {
    case $(rand_int 0 7) in
        0) echo "$(rand_int -100 999)" ;;
        1) echo "'fuzz_$(rand_int 0 99)'" ;;
        2) echo "true" ;;
        3) echo "false" ;;
        4) echo "null" ;;
        5) echo "[$(rand_int 1 5), $(rand_int 1 9), $(rand_int 10 20)]" ;;
        6) echo "{a: $(rand_int 1 10), b: 'x'}" ;;
        7) echo "$(rand_int 1 50).$(rand_int 0 9)" ;;
    esac
}

rand_expr() {
    local v="${1:-n}"
    case $(rand_int 0 9) in
        0) rand_literal ;;
        1) echo "${v}.$(rand_prop)" ;;
        2) echo "${v}.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal)" ;;
        3) echo "$(rand_pick "${FUNCS_SCALAR[@]}")(${v})" ;;
        4) echo "$(rand_pick "${FUNCS_SCALAR[@]}")($(rand_literal))" ;;
        5) echo "CASE WHEN ${v}.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal) THEN $(rand_literal) ELSE $(rand_literal) END" ;;
        6) echo "[x IN [1,2,3] | x * $(rand_int 1 5)]" ;;
        7) echo "any(x IN [$(rand_int 1 5), $(rand_int 1 9)] WHERE x > $(rand_int 0 5))" ;;
        8) echo "all(x IN [2,4,6] WHERE x $(rand_pick "${COMPARISONS[@]}") $(rand_int 0 10))" ;;
        9) echo "coalesce(${v}.$(rand_prop), $(rand_literal))" ;;
    esac
}

rand_where_clause() {
    local v="${1:-n}"
    local prop
    prop=$(rand_prop)
    case $(rand_int 0 5) in
        0) echo "WHERE ${v}.${prop} $(rand_pick "${COMPARISONS[@]}") $(rand_literal)" ;;
        1) echo "WHERE ${v}.${prop} IS NOT NULL" ;;
        2) echo "WHERE ${v}.${prop} IS NULL" ;;
        3) echo "WHERE ${v}.${prop} $(rand_pick "${COMPARISONS[@]}") $(rand_literal) $(rand_pick "${BOOL_OPS[@]}") ${v}.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal)" ;;
        4) echo "WHERE NOT ${v}.${prop} $(rand_pick "${COMPARISONS[@]}") $(rand_literal)" ;;
        5) echo "WHERE EXISTS { MATCH (${v})-[:$(rand_rel_type)]->() }" ;;
    esac
}

# ---------------------------------------------------------------------------
# Pattern generators
# ---------------------------------------------------------------------------
rand_node_pattern() {
    local v="${1:-n}"
    case $(rand_int 0 6) in
        0) echo "(${v})" ;;
        1) echo "(${v}:$(rand_label))" ;;
        2) echo "(${v}:$(rand_label) {$(rand_prop): $(rand_literal)})" ;;
        3) echo "(${v}:$(rand_label) WHERE ${v}.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal))" ;;
        4) echo "(${v}:$(rand_label)|$(rand_label))" ;;
        5) echo "(${v}:!$(rand_label))" ;;
        6) echo "(${v}:FuzzNode)" ;;  # high probability of hitting real data
    esac
}

rand_rel_pattern() {
    case $(rand_int 0 6) in
        0) echo "-[r]->" ;;
        1) echo "-[r:$(rand_rel_type)]->" ;;
        2) echo "-[r:$(rand_rel_type)]-" ;;   # undirected
        3) echo "<-[r:$(rand_rel_type)]-" ;;   # reverse
        4) echo "-[*1..$(rand_int 2 5)]->" ;;
        5) echo "-[*WALK $(rand_int 1 3)..$(rand_int 4 6)]->" ;;
        6) echo "-[*TRAIL 1..$(rand_int 2 4)]->" ;;
    esac
}

rand_match_pattern() {
    local v1 v2
    v1=$(rand_pick "a" "n" "x" "m")
    v2=$(rand_pick "b" "m" "y" "c")
    # Ensure different vars
    [[ "$v1" == "$v2" ]] && v2="z"

    case $(rand_int 0 3) in
        0) echo "$(rand_node_pattern "$v1")" ;;
        1) echo "$(rand_node_pattern "$v1")$(rand_rel_pattern)$(rand_node_pattern "$v2")" ;;
        2) echo "p = $(rand_node_pattern "$v1")$(rand_rel_pattern)$(rand_node_pattern "$v2")" ;;
        3) echo "$(rand_node_pattern "$v1")$(rand_rel_pattern)()" ;;
    esac
}

rand_return_items() {
    local v="${1:-n}"
    local items=()
    local count
    count=$(rand_int 1 3)
    for (( i=0; i<count; i++ )); do
        case $(rand_int 0 6) in
            0) items+=("${v}") ;;
            1) items+=("${v}.$(rand_prop)") ;;
            2) items+=("$(rand_pick "${FUNCS_AGG[@]}")(${v})") ;;
            3) items+=("$(rand_pick "${FUNCS_AGG[@]}")(${v}.$(rand_prop))") ;;
            4) items+=("$(rand_expr "$v")") ;;
            5) items+=("id(${v})") ;;
            6) items+=("labels(${v})") ;;
        esac
    done
    local IFS=','
    echo "${items[*]}"
}

rand_order_limit() {
    local v="${1:-n}"
    local clause=""
    if (( RANDOM % 3 == 0 )); then
        clause="ORDER BY ${v}.$(rand_prop)"
    fi
    if (( RANDOM % 2 == 0 )); then
        clause="${clause} LIMIT $(rand_int 1 20)"
    fi
    if (( RANDOM % 4 == 0 )); then
        clause="${clause} SKIP $(rand_int 0 5)"
    fi
    echo "$clause"
}

# ---------------------------------------------------------------------------
# Query structure generators (the actual fuzz templates)
# ---------------------------------------------------------------------------
gen_match_return() {
    local pattern v
    pattern=$(rand_match_pattern)
    # Extract first variable from pattern
    v=$(echo "$pattern" | grep -oP '(?<=\()\w+' | sed -n '1p')
    [[ -z "$v" ]] && v="n"
    echo "MATCH ${pattern} RETURN $(rand_return_items "$v") $(rand_order_limit "$v")"
}

gen_match_where_return() {
    local pattern v
    pattern=$(rand_match_pattern)
    v=$(echo "$pattern" | grep -oP '(?<=\()\w+' | sed -n '1p')
    [[ -z "$v" ]] && v="n"
    echo "MATCH ${pattern} $(rand_where_clause "$v") RETURN $(rand_return_items "$v") $(rand_order_limit "$v")"
}

gen_match_with_return() {
    local pattern v
    pattern=$(rand_match_pattern)
    v=$(echo "$pattern" | grep -oP '(?<=\()\w+' | sed -n '1p')
    [[ -z "$v" ]] && v="n"
    local prop
    prop=$(rand_prop)
    echo "MATCH ${pattern} WITH ${v}.${prop} AS val, ${v} AS node WHERE val $(rand_pick "${COMPARISONS[@]}") $(rand_literal) RETURN val, node $(rand_order_limit "node")"
}

gen_unwind_return() {
    local size
    size=$(rand_int 1 20)
    echo "UNWIND range(1, ${size}) AS x RETURN x, x * $(rand_int 1 10) AS y $(rand_order_limit "x")"
}

gen_unwind_match() {
    echo "UNWIND [$(rand_int 1 5), $(rand_int 1 9), $(rand_int 10 20)] AS val MATCH (n:FuzzNode) WHERE n.idx = val RETURN n.name, val"
}

gen_create_delete() {
    local prop
    prop=$(rand_prop)
    echo "CREATE (tmp:FuzzTmp {${prop}: $(rand_literal)}) WITH tmp DETACH DELETE tmp RETURN count(tmp)"
}

gen_merge() {
    echo "MERGE (n:FuzzNode {idx: $(rand_int 0 9)}) ON CREATE SET n.tag = 'merged' ON MATCH SET n.tag = 'existed' RETURN n.idx, n.tag"
}

gen_set_return() {
    local prop
    prop=$(rand_prop)
    echo "MATCH (n:FuzzNode) WITH n LIMIT 1 SET n._fuzz_tmp = $(rand_literal) RETURN n.${prop}"
}

gen_optional_match() {
    echo "OPTIONAL MATCH $(rand_node_pattern "n") RETURN $(rand_return_items "n") LIMIT $(rand_int 1 10)"
}

gen_exists_subquery() {
    echo "MATCH (n:FuzzNode) WHERE EXISTS { MATCH (n)-[:$(rand_rel_type)]->() } RETURN n.name LIMIT $(rand_int 1 10)"
}

gen_count_subquery() {
    echo "MATCH (n:FuzzNode) RETURN n.name, COUNT { (n)-[:$(rand_rel_type)]->() } AS cnt LIMIT $(rand_int 1 10)"
}

gen_call_subquery() {
    case $(rand_int 0 2) in
        0) echo "CALL { RETURN $(rand_literal) AS x } RETURN x" ;;
        1) echo "CALL { MATCH (n:FuzzNode) RETURN count(n) AS cnt } RETURN cnt" ;;
        2) echo "MATCH (a:FuzzNode) CALL { WITH a RETURN a.name AS nm } RETURN nm LIMIT $(rand_int 1 5)" ;;
    esac
}

gen_case_expr() {
    echo "MATCH (n:FuzzNode) RETURN CASE WHEN n.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal) THEN $(rand_literal) WHEN n.$(rand_prop) IS NULL THEN 'unknown' ELSE $(rand_literal) END AS result LIMIT $(rand_int 1 10)"
}

gen_list_comprehension() {
    case $(rand_int 0 2) in
        0) echo "RETURN [x IN range(1, $(rand_int 3 15)) | x * $(rand_int 1 5)]" ;;
        1) echo "RETURN [x IN range(1, $(rand_int 3 10)) WHERE x $(rand_pick "${COMPARISONS[@]}") $(rand_int 1 8) | x]" ;;
        2) echo "MATCH (n:FuzzNode) RETURN [(n)-[:FUZZ_REL]->(m) | m.name] LIMIT $(rand_int 1 5)" ;;
    esac
}

gen_quantifier_expr() {
    case $(rand_int 0 3) in
        0) echo "RETURN any(x IN [$(rand_int 1 5), $(rand_int 1 9), $(rand_int 10 20)] WHERE x > $(rand_int 3 12))" ;;
        1) echo "RETURN all(x IN [2,4,6,8] WHERE x $(rand_pick "${COMPARISONS[@]}") $(rand_int 0 10))" ;;
        2) echo "RETURN none(x IN [$(rand_int 1 5), $(rand_int 6 10)] WHERE x $(rand_pick "${COMPARISONS[@]}") $(rand_int 3 8))" ;;
        3) echo "RETURN single(x IN [$(rand_int 1 3), $(rand_int 4 6), $(rand_int 7 9)] WHERE x = $(rand_int 1 9))" ;;
    esac
}

gen_shortest_path() {
    local quantifier
    quantifier=$(rand_pick "ANY SHORTEST" "ALL SHORTEST" "SHORTEST $(rand_int 1 3)")
    echo "MATCH ${quantifier} (a:FuzzNode)-[*1..$(rand_int 2 5)]->(b:FuzzNode) WHERE a <> b RETURN a.name, b.name LIMIT $(rand_int 1 5)"
}

gen_gql_let() {
    echo "LET $(rand_literal) AS x RETURN x"
}

gen_gql_for() {
    echo "FOR [$(rand_int 1 5), $(rand_int 6 10), $(rand_int 11 20)] AS x RETURN x"
}

gen_gql_filter() {
    echo "MATCH (n:FuzzNode) FILTER n.$(rand_prop) $(rand_pick "${COMPARISONS[@]}") $(rand_literal) RETURN n.name LIMIT $(rand_int 1 10)"
}

gen_vle_variants() {
    local semantics
    semantics=$(rand_pick "" "TRAIL" "WALK" "ACYCLIC" "dfs")
    local lo hi
    lo=$(rand_int 1 2)
    hi=$(rand_int 2 5)
    if [[ -n "$semantics" ]]; then
        echo "MATCH (a:FuzzNode)-[*${semantics} ${lo}..${hi}]->(b) RETURN a.name, b.name LIMIT $(rand_int 1 5)"
    else
        echo "MATCH (a:FuzzNode)-[*${lo}..${hi}]->(b) RETURN a.name, b.name LIMIT $(rand_int 1 5)"
    fi
}

gen_explain_profile() {
    local prefix
    prefix=$(rand_pick "EXPLAIN" "PROFILE")
    echo "${prefix} MATCH $(rand_node_pattern "n") RETURN $(rand_return_items "n") LIMIT $(rand_int 1 5)"
}

gen_edge_cases() {
    case $(rand_int 0 8) in
        0) echo "RETURN null" ;;
        1) echo "RETURN 1/0" ;;
        2) echo "RETURN 'a' + 5" ;;
        3) echo "RETURN [[1,[2]],[[3,4],5]]" ;;
        4) echo "UNWIND range(1, $(rand_int 100 1000)) AS x RETURN count(x)" ;;
        5) echo "RETURN [x IN [1] | [y IN [2] | [z IN [3] | x+y+z]]]" ;;
        6) echo "MATCH (n:NonExistent_$(rand_int 0 999)) RETURN n" ;;
        7) echo "MATCH (n:FuzzNode) RETURN n.no_such_prop_$(rand_int 0 99) LIMIT 1" ;;
        8) echo "RETURN {a: $(rand_literal), b: {c: $(rand_literal), d: [$(rand_int 1 5)]}}" ;;
    esac
}

gen_foreach() {
    echo "FOREACH (x IN [$(rand_int 1 5), $(rand_int 6 10)] | CREATE (:FuzzTmp {val: x}))"
}

gen_double_match() {
    echo "MATCH (a:FuzzNode) MATCH (a)-[r]->(b) RETURN a.name, type(r), b.name LIMIT $(rand_int 1 10)"
}

gen_multi_with() {
    echo "MATCH (n:FuzzNode) WITH n, n.$(rand_prop) AS p ORDER BY p LIMIT $(rand_int 3 10) WITH collect(n.name) AS names RETURN names, size(names)"
}

# All generator functions
GENERATORS=(
    gen_match_return
    gen_match_where_return
    gen_match_with_return
    gen_unwind_return
    gen_unwind_match
    gen_create_delete
    gen_merge
    gen_set_return
    gen_optional_match
    gen_exists_subquery
    gen_count_subquery
    gen_call_subquery
    gen_case_expr
    gen_list_comprehension
    gen_quantifier_expr
    gen_shortest_path
    gen_gql_let
    gen_gql_for
    gen_gql_filter
    gen_vle_variants
    gen_explain_profile
    gen_edge_cases
    gen_foreach
    gen_double_match
    gen_multi_with
)

# ---------------------------------------------------------------------------
# Execute a single fuzz query
# ---------------------------------------------------------------------------
run_fuzz_query() {
    local query="$1"
    TOTAL=$((TOTAL + 1))

    # Escape single quotes for the dollar-quoting to work
    local escaped_query
    escaped_query="${query//\\/\\\\}"

    local result rc
    result=$(timeout "$QUERY_TIMEOUT" docker exec "$CONTAINER" \
        psql -U postgres -d "$DB" -t -A \
        -c "SELECT pdb_cypher(\$cyp\$${query}\$cyp\$)" 2>&1) || true
    rc=${PIPESTATUS[0]:-$?}

    # Check for crash signatures
    if echo "$result" | grep -cE "server closed the connection|connection to server was lost|recovery mode|terminated abnormally|could not connect|the database system is in recovery" >/dev/null; then
        CRASH=$((CRASH + 1))
        CRASH_LOG="${CRASH_LOG}CRASH #${CRASH}: ${query}\n  Output: ${result:0:300}\n\n"
        echo "CRASH: [#${TOTAL}] ${query:0:120}"
        # Wait for PG to recover
        for i in $(seq 1 15); do
            if docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "SELECT 1" > /dev/null 2>&1; then
                break
            fi
            if [[ $i -eq 15 ]]; then
                echo "FATAL: PostgreSQL did not recover. Restarting container..."
                docker restart "$CONTAINER" > /dev/null 2>&1
                sleep 8
            fi
            sleep 2
        done
        return 1
    elif [[ $rc -eq 0 ]] && ! echo "$result" | grep -ciE "^ERROR" >/dev/null; then
        OK=$((OK + 1))
        return 0
    else
        ERROR=$((ERROR + 1))
        return 0
    fi
}

# ---------------------------------------------------------------------------
# Setup: create fuzz test data
# ---------------------------------------------------------------------------
setup_fuzz_data() {
    echo "--- Setup: creating fuzz test data ---"
    docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A <<'SETUP_SQL'
-- Clean any leftover fuzz data
SELECT pdb_cypher('MATCH (n:FuzzNode) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:FuzzTmp) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:FuzzAux) DETACH DELETE n');

-- Create 10 FuzzNode nodes with varied properties
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_0", idx: 0, val: 10, score: 3.14, active: true, tag: "alpha"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_1", idx: 1, val: 20, score: 2.71, active: false, tag: "beta"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_2", idx: 2, val: 30, score: 1.41, active: true, tag: "gamma"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_3", idx: 3, val: 40, score: 0.57, active: false, tag: "delta"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_4", idx: 4, val: 50, score: 9.81, active: true, tag: "alpha"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_5", idx: 5, val: 60, score: 6.28, active: false, tag: "beta"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_6", idx: 6, val: 70, score: 4.66, active: true, tag: "gamma"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_7", idx: 7, val: 80, score: 8.31, active: false, tag: "delta"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_8", idx: 8, val: 90, score: 5.55, active: true, tag: "alpha"})');
SELECT pdb_cypher('CREATE (:FuzzNode {name: "fz_9", idx: 9, val: 100, score: 7.77, active: false, tag: "beta"})');

-- Create 15 edges of various types
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 0}), (b:FuzzNode {idx: 1}) CREATE (a)-[:FUZZ_REL {weight: 1}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 1}), (b:FuzzNode {idx: 2}) CREATE (a)-[:FUZZ_REL {weight: 2}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 2}), (b:FuzzNode {idx: 3}) CREATE (a)-[:FUZZ_REL {weight: 3}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 3}), (b:FuzzNode {idx: 4}) CREATE (a)-[:FUZZ_LINK {weight: 4}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 4}), (b:FuzzNode {idx: 5}) CREATE (a)-[:FUZZ_LINK {weight: 5}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 5}), (b:FuzzNode {idx: 6}) CREATE (a)-[:FUZZ_LINK {weight: 6}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 6}), (b:FuzzNode {idx: 7}) CREATE (a)-[:KNOWS {weight: 7}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 7}), (b:FuzzNode {idx: 8}) CREATE (a)-[:KNOWS {weight: 8}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 8}), (b:FuzzNode {idx: 9}) CREATE (a)-[:KNOWS {weight: 9}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 9}), (b:FuzzNode {idx: 0}) CREATE (a)-[:HAS {weight: 10}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 0}), (b:FuzzNode {idx: 5}) CREATE (a)-[:OWNS {weight: 11}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 2}), (b:FuzzNode {idx: 7}) CREATE (a)-[:REFS {weight: 12}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 4}), (b:FuzzNode {idx: 9}) CREATE (a)-[:REFS {weight: 13}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 1}), (b:FuzzNode {idx: 6}) CREATE (a)-[:FUZZ_REL {weight: 14}]->(b)');
SELECT pdb_cypher('MATCH (a:FuzzNode {idx: 3}), (b:FuzzNode {idx: 8}) CREATE (a)-[:FUZZ_LINK {weight: 15}]->(b)');
SETUP_SQL

    echo "Setup complete: 10 nodes, 15 edges"
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
cleanup_fuzz_data() {
    echo ""
    echo "--- Cleanup ---"
    docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "
        SELECT pdb_cypher('MATCH (n:FuzzNode) DETACH DELETE n');
        SELECT pdb_cypher('MATCH (n:FuzzTmp) DETACH DELETE n');
        SELECT pdb_cypher('MATCH (n:FuzzAux) DETACH DELETE n');
    " > /dev/null 2>&1 || true
    echo "Cleanup complete"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
echo "============================================"
echo "  PlexariDB Cypher Fuzz Engine"
echo "  Queries: ${NUM_QUERIES} | Timeout: ${QUERY_TIMEOUT}s"
echo "============================================"
echo ""

# Verify PG is alive
if ! docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "SELECT 1" > /dev/null 2>&1; then
    echo "FAIL: Cannot connect to PostgreSQL in container ${CONTAINER}"
    exit 1
fi

setup_fuzz_data

echo ""
echo "--- Fuzzing (${NUM_QUERIES} queries) ---"

# Progress reporting interval
REPORT_INTERVAL=$(( NUM_QUERIES / 10 ))
[[ $REPORT_INTERVAL -lt 1 ]] && REPORT_INTERVAL=1

for (( i=1; i<=NUM_QUERIES; i++ )); do
    # Pick a random generator
    gen=$(rand_pick "${GENERATORS[@]}")
    query=$($gen)

    run_fuzz_query "$query" || true

    # Progress report
    if (( i % REPORT_INTERVAL == 0 )); then
        echo "  ... ${i}/${NUM_QUERIES} (OK:${OK} ERR:${ERROR} CRASH:${CRASH})"
    fi
done

# Clean up FuzzTmp nodes created during fuzzing
docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "
    SELECT pdb_cypher('MATCH (n:FuzzTmp) DETACH DELETE n');
" > /dev/null 2>&1 || true

# Remove any _fuzz_tmp properties we set
docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "
    SELECT pdb_cypher('MATCH (n:FuzzNode) REMOVE n._fuzz_tmp RETURN count(n)');
" > /dev/null 2>&1 || true

cleanup_fuzz_data

echo ""
echo "============================================"
echo "  Fuzz Results"
echo "  Total:  ${TOTAL}"
echo "  OK:     ${OK}"
echo "  ERROR:  ${ERROR}  (expected — not failures)"
echo "  CRASH:  ${CRASH}  (segfaults — FAILURES)"
echo "============================================"

if [[ $CRASH -gt 0 ]]; then
    echo ""
    echo "CRASH DETAILS:"
    echo -e "$CRASH_LOG"
    echo "FAIL: ${CRASH} queries crashed PostgreSQL!"
    exit 1
fi

echo ""
echo "All ${TOTAL} fuzz queries survived — no crashes detected."
exit 0
