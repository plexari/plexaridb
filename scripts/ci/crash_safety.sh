#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Crash Safety Test Suite
#
# Runs every Cypher feature pattern in an isolated psql subprocess.
# If any query crashes PostgreSQL (segfault, abort, connection lost),
# the test FAILS with the exact query that caused the crash.
#
# Usage:
#   ./scripts/ci/crash_safety.sh          # the Cypher patterns (the default is --fast)
#   ./scripts/ci/crash_safety.sh full     # any argument but --fast: the
#                                         # Cypher patterns and the SQL-level calls
#
# Exit codes:
#   0 = all queries survived (no crashes)
#   1 = at least one query crashed PostgreSQL
#
# It catches a query that crashes the server before a release ships it.
# ============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONTAINER="$PDB_CONTAINER"
DB="plexaridb"
FAST_MODE="${1:---fast}"
PASS=0; FAIL=0; CRASH=0; TOTAL=0

sql_safe() {
    # Run a query in a subprocess — if PG crashes, this catches it
    local desc="$1"
    local query="$2"
    TOTAL=$((TOTAL+1))

    result=$(timeout 30 docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "$query" 2>&1)
    rc=$?

    if [ $rc -eq 0 ]; then
        PASS=$((PASS+1))
        return 0
    fi

    # Check if it's a crash (connection lost) vs normal error
    if echo "$result" | grep -cE "server closed the connection|connection to server was lost|recovery mode|terminated abnormally" >/dev/null; then
        CRASH=$((CRASH+1))
        echo "CRASH: $desc"
        echo "  Query: $query"
        echo "  Output: ${result:0:200}"
        # Wait for PG to recover
        sleep 5
        # Check if PG is back
        for i in $(seq 1 10); do
            if docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "SELECT 1" > /dev/null 2>&1; then
                break
            fi
            if [ $i -eq 10 ]; then
                echo "FATAL: PostgreSQL did not recover after crash!"
                docker restart "$CONTAINER" > /dev/null 2>&1
                sleep 5
            fi
            sleep 2
        done
        return 1
    else
        # Normal error (syntax, runtime) — not a crash
        PASS=$((PASS+1))
        return 0
    fi
}

cy_safe() {
    sql_safe "$1" "SELECT pdb_cypher(\$cyp\$$2\$cyp\$)"
}

echo "=== PlexariDB Crash Safety Test Suite ==="
echo ""

# ============================================================================
# Setup: create test data
# ============================================================================
echo "--- Setup ---"
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "
SELECT pdb_cypher('MATCH (n:CrashSafe) DETACH DELETE n');
SELECT pdb_cypher('CREATE (:CrashSafe:Person {name: \"Alice\", age: 30})');
SELECT pdb_cypher('CREATE (:CrashSafe:Person {name: \"Bob\", age: 25})');
SELECT pdb_cypher('CREATE (:CrashSafe:Person {name: \"Carol\", age: 35})');
SELECT pdb_cypher('CREATE (:CrashSafe:Company {name: \"Acme\"})');
SELECT pdb_cypher('MATCH (a:CrashSafe {name: \"Alice\"}), (b:CrashSafe {name: \"Bob\"}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (b:CrashSafe {name: \"Bob\"}), (c:CrashSafe {name: \"Carol\"}) CREATE (b)-[:KNOWS]->(c)');
SELECT pdb_cypher('MATCH (a:CrashSafe {name: \"Alice\"}), (c:CrashSafe {name: \"Carol\"}) CREATE (a)-[:LIKES]->(c)');
SELECT pdb_cypher('MATCH (a:CrashSafe {name: \"Alice\"}), (co:CrashSafe {name: \"Acme\"}) CREATE (a)-[:WORKS_AT]->(co)');
" > /dev/null 2>&1

echo "--- Testing ---"

# ============================================================================
# Section 1: Basic MATCH patterns
# ============================================================================
cy_safe "Basic MATCH" "MATCH (n) RETURN count(n)"
cy_safe "MATCH with label" "MATCH (n:CrashSafe) RETURN n.name"
cy_safe "MATCH with properties" "MATCH (n:CrashSafe {name: 'Alice'}) RETURN n"
cy_safe "MATCH relationship" "MATCH (a)-[r]->(b) RETURN type(r) LIMIT 5"
cy_safe "MATCH typed relationship" "MATCH (a)-[:KNOWS]->(b) RETURN a.name, b.name"
cy_safe "MATCH multi-hop" "MATCH (a:CrashSafe {name: 'Alice'})-[:KNOWS*1..3]->(b) RETURN b.name"
cy_safe "MATCH bidirectional" "MATCH (a:CrashSafe {name: 'Alice'})-[:KNOWS]-(b) RETURN b.name"
cy_safe "MATCH OPTIONAL" "OPTIONAL MATCH (n:NonExistent) RETURN n"

# ============================================================================
# Section 2: Write operations
# ============================================================================
cy_safe "CREATE node" "CREATE (:CrashSafe:Temp {x: 1}) RETURN 'ok'"
cy_safe "CREATE relationship" "MATCH (a:CrashSafe {name: 'Alice'}), (t:Temp) CREATE (a)-[:TEST]->(t) RETURN 'ok'"
cy_safe "SET property" "MATCH (t:Temp) SET t.y = 2 RETURN t.y"
cy_safe "REMOVE property" "MATCH (t:Temp) REMOVE t.y RETURN t"
cy_safe "DELETE node" "MATCH (t:Temp) DETACH DELETE t RETURN count(t)"
cy_safe "MERGE node" "MERGE (n:CrashSafe:Merged {id: 999}) RETURN n"
cy_safe "MERGE cleanup" "MATCH (n:Merged) DETACH DELETE n RETURN count(n)"

# ============================================================================
# Section 3: Aggregation and projection
# ============================================================================
cy_safe "COUNT" "MATCH (n:CrashSafe) RETURN count(n)"
cy_safe "SUM" "MATCH (n:CrashSafe:Person) RETURN sum(n.age)"
cy_safe "AVG" "MATCH (n:CrashSafe:Person) RETURN avg(n.age)"
cy_safe "COLLECT" "MATCH (n:CrashSafe:Person) RETURN collect(n.name)"
cy_safe "DISTINCT" "MATCH (n:CrashSafe) RETURN DISTINCT labels(n)"
cy_safe "ORDER BY" "MATCH (n:CrashSafe:Person) RETURN n.name ORDER BY n.name"
cy_safe "LIMIT" "MATCH (n:CrashSafe) RETURN n.name LIMIT 2"
cy_safe "SKIP" "MATCH (n:CrashSafe:Person) RETURN n.name ORDER BY n.name SKIP 1"
cy_safe "WITH pipeline" "MATCH (n:CrashSafe:Person) WITH n.name AS name, n.age AS age WHERE age > 28 RETURN name"
cy_safe "GROUP BY" "MATCH (n:CrashSafe) RETURN labels(n), count(n)"

# ============================================================================
# Section 4: Expressions and functions
# ============================================================================
cy_safe "CASE expression" "RETURN CASE WHEN 1 > 0 THEN 'yes' ELSE 'no' END"
cy_safe "List comprehension" "RETURN [x IN [1,2,3] | x * 2]"
cy_safe "Pattern comprehension" "MATCH (a:CrashSafe {name: 'Alice'}) RETURN [(a)-[:KNOWS]->(b) | b.name]"
cy_safe "UNWIND" "UNWIND [1,2,3] AS x RETURN x"
cy_safe "String functions" "RETURN toLower('HELLO'), toUpper('hello'), trim(' hi ')"
cy_safe "Math functions" "RETURN abs(-5), ceil(1.2), floor(1.8), round(1.5)"
cy_safe "List functions" "RETURN size([1,2,3]), head([1,2]), tail([1,2,3]), last([1,2,3])"
cy_safe "Type functions" "MATCH (n:CrashSafe:Person) RETURN id(n), labels(n) LIMIT 1"
cy_safe "Coalesce" "RETURN coalesce(null, 'default')"
cy_safe "Range" "RETURN range(1, 5)"
cy_safe "any() quantifier" "RETURN any(x IN [1,2,3] WHERE x > 2)"
cy_safe "all() quantifier" "RETURN all(x IN [2,4,6] WHERE x % 2 = 0)"
cy_safe "none() quantifier" "RETURN none(x IN [1,3,5] WHERE x % 2 = 0)"
cy_safe "single() quantifier" "RETURN single(x IN [1,2,3] WHERE x = 2)"

# ============================================================================
# Section 5: Subqueries and CALL
# ============================================================================
cy_safe "Uncorrelated CALL" "CALL { RETURN 42 AS x } RETURN x"
cy_safe "CALL with MATCH" "CALL { MATCH (n:CrashSafe) RETURN count(n) AS cnt } RETURN cnt"
cy_safe "Correlated CALL" "MATCH (a:CrashSafe {name: 'Alice'}) CALL { WITH a RETURN a.name AS n } RETURN n"
cy_safe "Correlated CALL+MATCH" "MATCH (a:CrashSafe {name: 'Alice'}) CALL { WITH a MATCH (a)-[:KNOWS]->(b) RETURN b.name AS bn } RETURN bn"
cy_safe "EXISTS subquery" "MATCH (n:CrashSafe:Person) WHERE EXISTS { MATCH (n)-[:KNOWS]->() } RETURN n.name"
cy_safe "COUNT subquery" "MATCH (n:CrashSafe:Person) RETURN n.name, COUNT { (n)-[:KNOWS]->() } AS cnt"
cy_safe "FOREACH" "FOREACH (x IN [1,2,3] | CREATE (:CrashSafe:ForEachTemp {val: x}))"
cy_safe "FOREACH cleanup" "MATCH (n:ForEachTemp) DETACH DELETE n RETURN count(n)"

# ============================================================================
# Section 6: Variable-length paths
# ============================================================================
cy_safe "VLE default" "MATCH (a:CrashSafe {name: 'Alice'})-[*1..3]->(b) RETURN b.name"
cy_safe "VLE with type" "MATCH (a:CrashSafe {name: 'Alice'})-[:KNOWS*1..2]->(b) RETURN b.name"
cy_safe "VLE unbounded" "MATCH (a:CrashSafe {name: 'Alice'})-[*]->(b) RETURN b.name"
cy_safe "VLE path variable" "MATCH p = (a:CrashSafe {name: 'Alice'})-[:KNOWS*1..2]->(b) RETURN length(p)"
cy_safe "VLE DFS" "MATCH (a:CrashSafe {name: 'Alice'})-[*dfs 1..3]->(b) RETURN b.name"

# ============================================================================
# Section 7: GQL features
# ============================================================================
cy_safe "GQL LET" "LET 42 AS x RETURN x"
cy_safe "GQL FOR" "FOR [1,2,3] AS x RETURN x"
cy_safe "GQL FILTER" "MATCH (n:CrashSafe:Person) FILTER n.age > 28 RETURN n.name"
cy_safe "GQL TRAIL" "MATCH (a:CrashSafe {name: 'Alice'})-[*TRAIL 1..3]->(b) RETURN b.name"
cy_safe "GQL WALK" "MATCH (a:CrashSafe {name: 'Alice'})-[*WALK 1..3]->(b) RETURN b.name"
cy_safe "GQL ACYCLIC" "MATCH (a:CrashSafe {name: 'Alice'})-[*ACYCLIC 1..3]->(b) RETURN b.name"
cy_safe "GQL ANY SHORTEST" "MATCH ANY SHORTEST (a:CrashSafe {name: 'Alice'})-[*1..5]->(b) RETURN b.name"
cy_safe "GQL ALL SHORTEST" "MATCH ALL SHORTEST (a:CrashSafe {name: 'Alice'})-[*1..5]->(b) RETURN b.name"
cy_safe "GQL SHORTEST 2" "MATCH SHORTEST 2 (a:CrashSafe {name: 'Alice'})-[*1..5]->(b) RETURN b.name"
cy_safe "GQL label OR" "MATCH (n:CrashSafe:Person|Company) RETURN n.name"
cy_safe "GQL label NOT" "MATCH (n:!Company) WHERE n.name IN ['Alice','Bob','Acme'] RETURN n.name"
cy_safe "GQL inline WHERE" "MATCH (n:CrashSafe:Person WHERE n.age > 28) RETURN n.name"

# ============================================================================
# Section 8: EXPLAIN and PROFILE
# ============================================================================
cy_safe "EXPLAIN" "EXPLAIN MATCH (n:CrashSafe) RETURN n"
cy_safe "PROFILE" "PROFILE MATCH (n:CrashSafe:Person) RETURN n.name"

# ============================================================================
# Section 9: Edge cases and error recovery
# ============================================================================
cy_safe "Empty result" "MATCH (n:NonExistentLabel) RETURN n"
cy_safe "NULL handling" "RETURN null"
cy_safe "Division by zero" "RETURN 1/0"
cy_safe "Type mismatch" "RETURN 'hello' + 5"
cy_safe "Invalid property" "MATCH (n:CrashSafe) RETURN n.nonexistent LIMIT 1"
cy_safe "Nested lists" "RETURN [[1,2],[3,[4,5]]]"
cy_safe "Large UNWIND" "UNWIND range(1, 1000) AS x RETURN count(x)"
cy_safe "Deep nesting" "RETURN [x IN [1] | [y IN [2] | [z IN [3] | x+y+z]]]"

if [[ "$FAST_MODE" != "--fast" ]]; then
    # ============================================================================
    # Section 10: SQL-level function safety
    # ============================================================================
    sql_safe "pdb_schema_info" "SELECT pdb_schema_info()::text"
    sql_safe "pdb_schema_labels" "SELECT count(*) FROM pdb_schema_labels()"
    sql_safe "pdb_list_algorithms" "SELECT count(*) FROM pdb_list_algorithms()"
    sql_safe "pdb_hybrid_search" "SELECT count(*) FROM pdb_hybrid_search('test')"
fi

# ============================================================================
# Cleanup
# ============================================================================
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "SELECT pdb_cypher('MATCH (n:CrashSafe) DETACH DELETE n RETURN count(n)')" > /dev/null 2>&1

echo ""
echo "============================================"
echo "Crash Safety Results: $PASS passed, $CRASH CRASHES, $TOTAL total"
echo "============================================"

if [ $CRASH -gt 0 ]; then
    echo "FAIL: $CRASH queries crashed PostgreSQL!"
    exit 1
fi

echo "All queries survived — no crashes detected."
exit 0
