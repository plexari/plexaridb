#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""PlexariDB Python Driver — Integration Tests.

Run with:  python -m pytest tests/ -v
Or:        python tests/test_driver.py          (standalone runner)
"""

import sys
import threading
import time

# ---------------------------------------------------------------------------
# Standalone runner (no pytest dependency required)
# ---------------------------------------------------------------------------

BOLT_HOST = "localhost"
import os  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
BOLT_PORT = pdb_env.bolt_port()
BOLT_AUTH = ("neo4j", "password")

PASS = 0
FAIL = 0
_DATA_SEEDED = False


def _driver():
    """Create a fresh PlexariDBDriver."""
    from plexaridb import PlexariDBDriver

    return PlexariDBDriver(BOLT_HOST, BOLT_PORT, BOLT_AUTH, max_connection_pool_size=5)


def _ensure_test_data():
    """Create Person nodes + KNOWS edges if they don't exist."""
    global _DATA_SEEDED
    if _DATA_SEEDED:
        return
    driver = _driver()
    with driver.session() as session:
        # Check if data exists
        result = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
        rec = result.single()
        if rec and rec["cnt"] >= 3:
            _DATA_SEEDED = True
            driver.close()
            return
        # Create test data
        session.run(
            "MERGE (a:Person {name: 'Alice', age: 30}) "
            "MERGE (b:Person {name: 'Bob', age: 25}) "
            "MERGE (c:Person {name: 'Charlie', age: 35}) "
            "MERGE (a)-[:KNOWS]->(b) "
            "MERGE (b)-[:KNOWS]->(c) "
            "MERGE (a)-[:KNOWS]->(c)"
        )
    driver.close()
    _DATA_SEEDED = True


# ---- Connection tests ------------------------------------------------------


def test_connection():
    """Basic connect + verify_connectivity."""
    print("Test: Connection... ", end="", flush=True)
    driver = _driver()
    driver.verify_connectivity()
    driver.close()
    print("PASS")


def test_context_manager():
    """Driver and session as context managers."""
    print("Test: Context manager... ", end="", flush=True)
    from plexaridb import PlexariDBDriver

    with PlexariDBDriver(BOLT_HOST, BOLT_PORT, BOLT_AUTH) as driver:
        with driver.session() as session:
            result = session.run("RETURN 1 AS n")
            rec = result.single()
            assert rec["n"] == 1, f"Expected 1, got {rec['n']}"
    print("PASS")


# ---- Query tests -----------------------------------------------------------


def test_match_nodes():
    """MATCH query returning properties."""
    _ensure_test_data()
    print("Test: MATCH nodes... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("MATCH (n:Person) RETURN n.name AS name ORDER BY name")
        names = [r["name"] for r in result]
        assert "Alice" in names, f"Alice not found in {names}"
    driver.close()
    print("PASS")


def test_parameterized_query():
    """Cypher query with $param parameters."""
    _ensure_test_data()
    print("Test: Parameterized query... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) WHERE n.name = $name RETURN n.age AS age",
            {"name": "Alice"},
        )
        rec = result.single()
        assert rec is not None, "Expected a record for Alice"
        assert rec["age"] == 30, f"Expected age=30, got {rec['age']}"
    driver.close()
    print("PASS")


def test_unwind():
    """UNWIND produces multiple rows."""
    print("Test: UNWIND... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("UNWIND $items AS x RETURN x", {"items": [10, 20, 30]})
        values = [r["x"] for r in result]
        assert values == [10, 20, 30], f"Expected [10,20,30], got {values}"
    driver.close()
    print("PASS")


def test_aggregation():
    """Aggregation (count, avg)."""
    _ensure_test_data()
    print("Test: Aggregation... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) RETURN count(n) AS cnt, avg(n.age) AS avg_age"
        )
        rec = result.single()
        assert rec["cnt"] >= 3, f"Expected cnt>=3, got {rec['cnt']}"
    driver.close()
    print("PASS")


def test_result_keys():
    """Result.keys() returns column names."""
    print("Test: Result keys... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("RETURN 1 AS a, 2 AS b, 3 AS c")
        assert result.keys() == ["a", "b", "c"], f"Got {result.keys()}"
        result.consume()
    driver.close()
    print("PASS")


def test_record_access():
    """Record: key access, data(), keys(), index access."""
    print("Test: Record access... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("RETURN 'hello' AS greeting, 42 AS num")
        rec = result.single()
        # Key-based access
        assert rec["greeting"] == "hello", f"Expected 'hello', got {rec['greeting']}"
        assert rec["num"] == 42, f"Expected 42, got {rec['num']}"
        # keys() and data()
        k = set(rec.keys())
        assert k == {"greeting", "num"}, f"Expected greeting,num keys, got {k}"
        d = rec.data()
        assert d["greeting"] == "hello"
        assert d["num"] == 42
        # Index access (verify values present, order may vary)
        vals = {rec[i] for i in range(len(rec))}
        assert "hello" in vals, f"'hello' not in indexed values {vals}"
        assert 42 in vals, f"42 not in indexed values {vals}"
    driver.close()
    print("PASS")


def test_return_full_node():
    """Return a full node via Bolt."""
    _ensure_test_data()
    print("Test: Return full node... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("MATCH (n:Person) WHERE n.name = 'Alice' RETURN n")
        rec = result.single()
        val = rec["n"]
        # The Bolt server may return a dict or a neo4j Node
        if isinstance(val, dict):
            assert val.get("name") == "Alice", f"Expected Alice, got {val}"
        else:
            assert val.get("name") == "Alice" or val["name"] == "Alice"
    driver.close()
    print("PASS")


def test_relationships():
    """MATCH with relationship patterns."""
    _ensure_test_data()
    print("Test: Relationships... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (a:Person)-[:KNOWS]->(b:Person) "
            "WHERE a.name = 'Alice' "
            "RETURN b.name AS friend ORDER BY friend"
        )
        friends = [r["friend"] for r in result]
        assert "Bob" in friends, f"Bob not in {friends}"
    driver.close()
    print("PASS")


# ---- Transaction tests -----------------------------------------------------


def test_explicit_transaction():
    """Begin / run / commit explicit transaction."""
    _ensure_test_data()
    print("Test: Explicit transaction... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        tx = session.begin_transaction()
        result = tx.run("MATCH (n:Person) RETURN count(n) AS cnt")
        rec = result.single()
        assert rec["cnt"] >= 3
        tx.commit()
    driver.close()
    print("PASS")


def test_managed_read_transaction():
    """execute_read managed transaction."""
    _ensure_test_data()
    print("Test: Managed read tx... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:

        def _work(tx):
            result = tx.run("MATCH (n:Person) RETURN count(n) AS cnt")
            return result.single()["cnt"]

        cnt = session.execute_read(_work)
        assert cnt >= 3, f"Expected >=3, got {cnt}"
    driver.close()
    print("PASS")


def test_managed_write_transaction():
    """execute_write managed transaction (create + delete)."""
    print("Test: Managed write tx... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        # Create a temporary node
        def _create(tx):
            tx.run("CREATE (n:TempDriver {val: 999})")

        session.execute_write(_create)

        # Verify it exists
        def _check(tx):
            r = tx.run("MATCH (n:TempDriver {val: 999}) RETURN count(n) AS cnt")
            return r.single()["cnt"]

        assert session.execute_read(_check) >= 1

        # Clean up
        def _delete(tx):
            tx.run("MATCH (n:TempDriver {val: 999}) DELETE n")

        session.execute_write(_delete)
    driver.close()
    print("PASS")


# ---- Connection pool / concurrency ----------------------------------------


def test_concurrent_sessions():
    """Multiple threads using separate sessions from the pool."""
    print("Test: Concurrent sessions (10)... ", end="", flush=True)
    from plexaridb import PlexariDBDriver

    driver = PlexariDBDriver(
        BOLT_HOST, BOLT_PORT, BOLT_AUTH, max_connection_pool_size=10
    )
    results = []
    errors = []

    def _worker(wid):
        try:
            with driver.session() as session:
                r = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
                cnt = r.single()["cnt"]
                results.append((wid, cnt))
        except Exception as e:
            errors.append((wid, str(e)))

    threads = [threading.Thread(target=_worker, args=(i,)) for i in range(10)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=15)

    driver.close()
    assert len(errors) == 0, f"Errors: {errors}"
    assert len(results) == 10, f"Only {len(results)}/10 completed"
    print("PASS")


def test_multiple_sequential_queries():
    """Multiple queries in the same session."""
    _ensure_test_data()
    print("Test: Multiple sequential queries... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        r1 = session.run("MATCH (n:Person) RETURN count(n) AS cnt").single()["cnt"]
        r2 = session.run("RETURN 42 AS val").single()["val"]
        r3 = session.run(
            "MATCH (n:Person) WHERE n.age > 28 RETURN count(n) AS cnt"
        ).single()["cnt"]
        assert r1 >= 3
        assert r2 == 42
        assert r3 >= 1
    driver.close()
    print("PASS")


# ---- Error handling --------------------------------------------------------


def test_error_recovery():
    """Session survives a Cypher error and can run subsequent queries."""
    print("Test: Error recovery... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        try:
            session.run("INVALID CYPHER SYNTAX").consume()
            assert False, "Should have raised"
        except Exception:
            pass  # expected

        # Same session still works
        result = session.run("RETURN 1 AS v")
        assert result.single()["v"] == 1
    driver.close()
    print("PASS")


def test_invalid_parameter_type():
    """Gracefully handle bad parameter usage."""
    print("Test: Invalid param... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        # Missing parameter — should raise, not crash
        try:
            session.run("RETURN $missing AS v").consume()
            # Some servers may return null for missing params, that's OK too
        except Exception:
            pass  # expected error
    driver.close()
    print("PASS")


# ---- Large result sets -----------------------------------------------------


def test_large_result():
    """100-row result via UNWIND."""
    print("Test: Large result (100 rows)... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("UNWIND range(1, 100) AS x RETURN x AS val")
        values = [r["val"] for r in result]
        assert len(values) == 100, f"Expected 100, got {len(values)}"
        assert values[0] == 1
        assert values[-1] == 100
    driver.close()
    print("PASS")


# ---- CREATE / DELETE lifecycle ---------------------------------------------


def test_create_and_delete():
    """CREATE a node, verify, then DELETE it."""
    print("Test: Create/delete lifecycle... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("CREATE (n:DriverTest {tag: 'pytest_lifecycle'})")
        r = session.run(
            "MATCH (n:DriverTest {tag: 'pytest_lifecycle'}) RETURN count(n) AS cnt"
        )
        assert r.single()["cnt"] >= 1
        session.run("MATCH (n:DriverTest {tag: 'pytest_lifecycle'}) DELETE n")
        r = session.run(
            "MATCH (n:DriverTest {tag: 'pytest_lifecycle'}) RETURN count(n) AS cnt"
        )
        assert r.single()["cnt"] == 0
    driver.close()
    print("PASS")


# ---- Rapid reconnect -------------------------------------------------------


def test_rapid_reconnect():
    """20 quick connect/query/close cycles."""
    print("Test: Rapid reconnect (20x)... ", end="", flush=True)
    for _ in range(20):
        driver = _driver()
        with driver.session() as session:
            r = session.run("RETURN 1 AS v")
            assert r.single()["v"] == 1
        driver.close()
    print("PASS")


# ---- Bolt error recovery ---------------------------------------------------


def test_bolt_reset_after_query_error():
    """After a query error, RESET recovers and next query works."""
    print("Test: Bolt RESET after query error... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        try:
            session.run("RETURN 1/0 AS x").single()
        except Exception:
            pass  # expected division-by-zero error
        result = session.run("RETURN 99 AS val").single()
        assert result["val"] == 99, f"Expected 99, got {result['val']}"
    driver.close()
    print("PASS")


def test_bolt_txn_error_then_new_query():
    """After explicit txn error, new auto-commit query works."""
    print("Test: Bolt txn error then new query... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        try:
            tx = session.begin_transaction()
            tx.run("RETURN 1/0 AS x").single()
            tx.commit()
        except Exception:
            pass  # expected error
        result = session.run("RETURN 42 AS v").single()
        assert result["v"] == 42, f"Expected 42, got {result['v']}"
    driver.close()
    print("PASS")


def test_bolt_consecutive_error_recovery():
    """5 consecutive error/recovery cycles in same session."""
    print("Test: Bolt 5x error/recovery cycles... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        for i in range(5):
            try:
                session.run("RETURN invalid_func()").single()
            except Exception:
                pass  # expected error
            result = session.run(f"RETURN {i} AS n").single()
            assert result["n"] == i, f"Mismatch at iteration {i}: got {result['n']}"
    driver.close()
    print("PASS")


def test_bolt_pool_recovery_after_error():
    """Connection reuse from pool after error."""
    print("Test: Bolt pool recovery after error... ", end="", flush=True)
    from plexaridb import PlexariDBDriver

    driver = PlexariDBDriver(
        BOLT_HOST, BOLT_PORT, BOLT_AUTH, max_connection_pool_size=1
    )
    with driver.session() as s1:
        try:
            s1.run("RETURN bad_func()").single()
        except Exception:
            pass  # expected error
    # Same pool, pool_size=1 forces connection reuse
    with driver.session() as s2:
        result = s2.run("RETURN 77 AS pooled").single()
        assert result["pooled"] == 77, f"Expected 77, got {result['pooled']}"
    driver.close()
    print("PASS")


def test_bolt_begin_after_failed_txn():
    """BEGIN new txn after a failed txn — the janusgraph#3159 scenario."""
    print("Test: Bolt BEGIN after failed txn... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        try:
            tx = session.begin_transaction()
            tx.run("CREATE (:V217Test {x: 1})").consume()
            tx.run("RETURN 1/0").single()  # force error inside txn
            tx.commit()
        except Exception:
            pass  # expected error
        # THE KEY CHECK: a NEW transaction starts after the failed one.
        tx2 = session.begin_transaction()
        result = tx2.run("RETURN 1 AS ok").single()
        assert result["ok"] == 1, f"Expected 1, got {result['ok']}"
        tx2.commit()
    driver.close()
    # Cleanup
    d = _driver()
    with d.session() as s:
        s.run("MATCH (n:V217Test) DELETE n")
    d.close()
    print("PASS")


# ---- Bolt error codes ------------------------------------------------------


def test_bolt_invalid_cypher_returns_error():
    """Invalid Cypher returns an error, not a crash."""
    print("Test: Bolt invalid Cypher error... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        got_error = False
        try:
            session.run("INVALID QUERY SYNTAX HERE").consume()
        except Exception:
            got_error = True
        assert got_error, "Expected an error for invalid Cypher"
        # Session still usable after the error
        result = session.run("RETURN 1 AS v").single()
        assert result["v"] == 1, f"Expected 1, got {result['v']}"
    driver.close()
    print("PASS")


def test_bolt_create_without_return():
    """CREATE without RETURN completes without error."""
    print("Test: Bolt CREATE without RETURN... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run("CREATE (n:BoltCreateTest {tag: 'no_return'})")
        summary = result.consume()
        # Should not raise — CREATE without RETURN is valid Cypher
        # Verify the node was created
        r = session.run(
            "MATCH (n:BoltCreateTest {tag: 'no_return'}) RETURN count(n) AS cnt"
        )
        cnt = r.single()["cnt"]
        assert cnt >= 1, f"Expected >=1, got {cnt}"
        # Cleanup
        session.run("MATCH (n:BoltCreateTest {tag: 'no_return'}) DELETE n")
    driver.close()
    print("PASS")


def test_bolt_summary_counters():
    """SummaryCounters populated from SUCCESS stats (hyphenated keys)."""
    print("Test: Bolt summary counters... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        summary = session.run(
            "CREATE (a:BoltCounterTest {k: 1})-[:BCT_R]->(b:BoltCounterTest {k: 2})"
        ).consume()
        c = summary.counters
        assert c.nodes_created == 2, f"nodes_created: expected 2, got {c.nodes_created}"
        assert c.relationships_created == 1, (
            f"relationships_created: expected 1, got {c.relationships_created}"
        )
        assert c.contains_updates, "contains_updates should be True"

        summary = session.run(
            "MATCH (n:BoltCounterTest) DETACH DELETE n"
        ).consume()
        c = summary.counters
        assert c.nodes_deleted == 2, f"nodes_deleted: expected 2, got {c.nodes_deleted}"
        assert c.relationships_deleted == 1, (
            f"relationships_deleted: expected 1, got {c.relationships_deleted}"
        )

        summary = session.run("RETURN 1 AS x").consume()
        assert not summary.counters.contains_updates, (
            "read-only query must not report contains_updates"
        )
    driver.close()
    print("PASS")


def test_bolt_summary_counters_no_change():
    """A write that changes nothing streams no record and reports every
    counter zero, contains_updates false, as Neo4j does."""
    print("Test: Bolt summary counters, no change... ", end="", flush=True)
    names = ("nodes_created", "nodes_deleted", "relationships_created",
             "relationships_deleted", "properties_set", "labels_added",
             "labels_removed")
    driver = _driver()
    with driver.session() as session:
        session.run("MERGE (:BoltNoChange {k: 1})").consume()
        for q in ("MERGE (:BoltNoChange {k: 1})",
                  "MATCH (n:BoltNoChangeNobody) DETACH DELETE n",
                  "MATCH (n:BoltNoChangeNobody) SET n.p = 1"):
            result = session.run(q)
            records = list(result)
            assert records == [], f"{q}: expected no record, got {records}"
            c = result.consume().counters
            for name in names:
                assert getattr(c, name) == 0, (
                    f"{q}: {name} expected 0, got {getattr(c, name)}"
                )
            assert not c.contains_updates, (
                f"{q}: contains_updates should be False"
            )
        session.run("MATCH (n:BoltNoChange) DETACH DELETE n").consume()
    driver.close()
    print("PASS")


def test_bolt_create_with_return():
    """CREATE with RETURN returns the created data."""
    print("Test: Bolt CREATE with RETURN... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        result = session.run(
            "CREATE (n:BoltCreateTest {name: 'ReturnTest'}) RETURN n.name AS name"
        )
        rec = result.single()
        assert rec is not None, "Expected a record from CREATE...RETURN"
        assert rec["name"] == "ReturnTest", f"Expected 'ReturnTest', got {rec['name']}"
        # Cleanup
        session.run("MATCH (n:BoltCreateTest) DELETE n")
    driver.close()
    print("PASS")


# ---- Neo4j driver compatibility --------------------------------------------


def test_neo4j_driver_direct():
    """Connect with neo4j.GraphDatabase.driver directly."""
    print("Test: neo4j driver direct... ", end="", flush=True)
    try:
        from neo4j import GraphDatabase
    except ImportError:
        print("SKIP (neo4j package not installed)")
        return
    driver = GraphDatabase.driver(f"bolt://{BOLT_HOST}:{BOLT_PORT}", auth=BOLT_AUTH)
    driver.verify_connectivity()
    with driver.session() as session:
        result = session.run("RETURN 1 AS n")
        rec = result.single()
        assert rec["n"] == 1, f"Expected 1, got {rec['n']}"
    driver.close()
    print("PASS")


# ---------------------------------------------------------------------------
# Standalone runner
# ---------------------------------------------------------------------------

ALL_TESTS = [
    test_connection,
    test_context_manager,
    test_match_nodes,
    test_parameterized_query,
    test_unwind,
    test_aggregation,
    test_result_keys,
    test_record_access,
    test_return_full_node,
    test_relationships,
    test_explicit_transaction,
    test_managed_read_transaction,
    test_managed_write_transaction,
    test_concurrent_sessions,
    test_multiple_sequential_queries,
    test_error_recovery,
    test_invalid_parameter_type,
    test_large_result,
    test_create_and_delete,
    test_rapid_reconnect,
    # Bolt error recovery
    test_bolt_reset_after_query_error,
    test_bolt_txn_error_then_new_query,
    test_bolt_consecutive_error_recovery,
    test_bolt_pool_recovery_after_error,
    test_bolt_begin_after_failed_txn,
    # Bolt error codes
    test_bolt_invalid_cypher_returns_error,
    test_bolt_create_without_return,
    test_bolt_create_with_return,
    # Neo4j driver compatibility
    test_neo4j_driver_direct,
]


def main():
    global PASS, FAIL
    print("=" * 60)
    print("PlexariDB Python Driver — Integration Tests")
    print("=" * 60)
    print()

    # Ensure test data exists (Person nodes with Alice, Bob, Charlie)
    print("Setting up test data... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        cnt = session.run("MATCH (n:Person) RETURN count(n) AS cnt").single()["cnt"]
        if cnt < 3:
            session.run("CREATE (n:Person {name: 'Alice', age: 30})")
            session.run("CREATE (n:Person {name: 'Bob', age: 25})")
            session.run("CREATE (n:Person {name: 'Charlie', age: 35})")
            session.run(
                "MATCH (a:Person {name: 'Alice'}), (b:Person {name: 'Bob'}) "
                "CREATE (a)-[:KNOWS]->(b)"
            )
            session.run(
                "MATCH (a:Person {name: 'Alice'}), (c:Person {name: 'Charlie'}) "
                "CREATE (a)-[:KNOWS]->(c)"
            )
    driver.close()
    print("OK")
    print()

    for test_fn in ALL_TESTS:
        try:
            test_fn()
            PASS += 1
        except Exception as e:
            print(f"FAIL: {e}")
            FAIL += 1

    print()
    print(f"Results: {PASS} passed, {FAIL} failed out of {len(ALL_TESTS)} tests")
    if FAIL > 0:
        sys.exit(1)


if __name__ == "__main__":
    main()


def test_error_code_and_message_fidelity():
    """FAILURE metadata must reach the driver: real Neo4j error code and
    the engine's message, not the driver's UnknownError placeholder.
    The server must not negotiate Bolt 5.7 or later, whose FAILURE
    format it does not speak (a driver would drop the metadata), and the
    pipelined PULL behind a failed RUN must not answer with a second
    failure that overwrites the real one."""
    print("Test: Error code/message fidelity... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        try:
            session.run("RETURN totally_nonexistent_fn_xyz()").consume()
            raise AssertionError("expected a failure")
        except Exception as e:
            code = getattr(e, "code", "")
            message = getattr(e, "message", "") or str(e)
            assert code == "Neo.ClientError.Statement.SyntaxError", code
            assert "totally_nonexistent_fn_xyz" in message, message
    driver.close()
    print("PASS")

ALL_TESTS.append(test_error_code_and_message_fidelity)


def test_error_code_follows_the_engine_class():
    """A missing parameter and a Cypher type error reach the driver under
    Neo4j's own codes, not as syntax errors: the engine's error code (the
    PDB_ERROR detail) decides where it names a class Neo4j has."""
    print("Test: Error code follows the engine's class... ", end="", flush=True)
    driver = _driver()
    cases = [
        ("RETURN $not_given AS x", {}, "Neo.ClientError.Statement.ParameterMissing"),
        ("RETURN toInteger([1]) AS x", {}, "Neo.ClientError.Statement.TypeError"),
        ("RETURN 1 +", {}, "Neo.ClientError.Statement.SyntaxError"),
        # an INTEGER result past 64 bits, and an integer divided by zero
        ("RETURN $x + 1 AS y", {"x": 9223372036854775807}, "Neo.ClientError.Statement.ArithmeticError"),
        ("RETURN $x / 0 AS y", {"x": 1}, "Neo.ClientError.Statement.ArithmeticError"),
    ]
    with driver.session() as session:
        for query, params, want in cases:
            try:
                session.run(query, params).consume()
                raise AssertionError(f"expected a failure from {query!r}")
            except AssertionError:
                raise
            except Exception as e:
                code = getattr(e, "code", "")
                assert code == want, (query, code)
    driver.close()
    print("PASS")

ALL_TESTS.append(test_error_code_follows_the_engine_class)


def test_integer_arithmetic_past_2_53_is_exact():
    """An integer parameter past 2^53 comes back from arithmetic exact:
    the engine reads it from its number, not through a double, where it
    would name a neighbouring integer."""
    print("Test: Integer arithmetic past 2^53 is exact... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        rec = session.run("RETURN $x + 2 AS a, $x % 10 AS b, -$x AS c",
                          {"x": 9007199254740993}).single()
        assert (rec["a"], rec["b"], rec["c"]) == (9007199254740995, 3, -9007199254740993), rec
    driver.close()
    print("PASS")

ALL_TESTS.append(test_integer_arithmetic_past_2_53_is_exact)


def test_return_star_columns_by_name():
    """RETURN * lists its columns by name, as Neo4j does, with each value
    under its own column, as RETURN *, x does."""
    print("Test: RETURN * columns by name... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        r = session.run("WITH 1 AS zeta, 2 AS alpha, 3 AS mid RETURN *")
        assert r.keys() == ["alpha", "mid", "zeta"], r.keys()
        assert [rec.values() for rec in r] == [[2, 3, 1]]
        r = session.run("UNWIND [1, 1] AS zeta WITH zeta, 2 AS alpha RETURN DISTINCT *")
        assert r.keys() == ["alpha", "zeta"], r.keys()
        assert [rec.values() for rec in r] == [[2, 1]]
        r = session.run("UNWIND [2, 1] AS zeta WITH zeta, 2 AS alpha RETURN * ORDER BY zeta")
        assert r.keys() == ["alpha", "zeta"], r.keys()
        assert [rec.values() for rec in r] == [[2, 1], [2, 2]]
    driver.close()
    print("PASS")

ALL_TESTS.append(test_return_star_columns_by_name)


def test_auto_commit_run_timeout_is_enforced():
    """A client's tx_timeout on an auto-commit RUN cuts the run off, and the
    next run without one is not held to it.  An auto-commit run is its own
    transaction, sent as one statement, where a SET LOCAL timeout would
    have no transaction block to live in and be silently ignored."""
    print("Test: Auto-commit run timeout... ", end="", flush=True)
    try:
        from neo4j import GraphDatabase, Query
    except ImportError:
        print("SKIP (neo4j package not installed)")
        return
    driver = GraphDatabase.driver(f"bolt://{BOLT_HOST}:{BOLT_PORT}", auth=BOLT_AUTH)
    with driver.session() as session:
        # apoc.util.sleep takes milliseconds, as APOC's does
        start = time.monotonic()
        try:
            session.run(Query("CALL apoc.util.sleep(3000)", timeout=0.5)).consume()
            raise AssertionError("expected the run to be cut off at 0.5 s")
        except AssertionError:
            raise
        except Exception as e:
            message = getattr(e, "message", "") or str(e)
            assert "timeout" in message.lower() or "cancel" in message.lower(), message
        elapsed = time.monotonic() - start
        assert elapsed < 2.5, f"the run was not cut off: {elapsed:.2f} s"
        # the next run, with no timeout, completes: the 0.5 s did not stick
        session.run("CALL apoc.util.sleep(1000)").consume()
        rec = session.run("RETURN 1 AS n").single()
        assert rec["n"] == 1
    driver.close()
    print("PASS")

ALL_TESTS.append(test_auto_commit_run_timeout_is_enforced)

def test_record_fields_across_value_kinds():
    """Each record field is the value its key holds in the row's object,
    whatever the field order against the object's own key order (jsonb
    orders keys by length, then bytes), whatever the value's kind, and
    for a key with an escape in it."""
    _ensure_test_data()
    print("Test: Record fields across value kinds... ", end="", flush=True)
    try:
        from neo4j import GraphDatabase
    except ImportError:
        print("SKIP (neo4j package not installed)")
        return
    driver = GraphDatabase.driver(f"bolt://{BOLT_HOST}:{BOLT_PORT}", auth=BOLT_AUTH)
    with driver.session() as session:
        rec = session.run(
            "RETURN 'last' AS zzzzzz, 1 AS a, -7 AS negative_int, "
            "9007199254740993 AS big, 2.5 AS f, true AS yes, false AS no, "
            "null AS nothing, 'x\"y\\\\z' AS quoted, '' AS empty, "
            "'café' AS unicode, [1, 'two', [3]] AS lst, [] AS empty_list, "
            "{k: 1, nested: {m: [true, null]}} AS mp, {} AS empty_map, "
            "'q' AS `with\"quote`, 'b' AS bb"
        ).single()
        assert rec.keys() == ["zzzzzz", "a", "negative_int", "big", "f", "yes", "no",
                              "nothing", "quoted", "empty", "unicode", "lst",
                              "empty_list", "mp", "empty_map", 'with"quote', "bb"], rec.keys()
        expected = ["last", 1, -7, 9007199254740993, 2.5, True, False, None,
                    'x"y\\z', "", "café", [1, "two", [3]], [],
                    {"k": 1, "nested": {"m": [True, None]}}, {}, "q", "b"]
        got = [rec[i] for i in range(len(rec))]
        assert got == expected, f"got {got}"
        # many rows, the same fields in every one
        rows = list(session.run(
            "UNWIND range(1, 300) AS i "
            "RETURN i * 2 AS doubled, 'n' + toString(i) AS name, i AS i, [i] AS one"))
        assert len(rows) == 300, len(rows)
        for i, r in enumerate(rows, start=1):
            assert (r["doubled"], r["name"], r["i"], r["one"]) == (2 * i, f"n{i}", i, [i]), r
        # a node and a relationship beside scalars
        rec = session.run(
            "MATCH (a:Person {name: 'Alice'})-[k:KNOWS]->(b:Person {name: 'Bob'}) "
            "RETURN b.name AS friend, a AS person, k AS rel, a.age AS age").single()
        assert rec["friend"] == "Bob" and rec["age"] == 30, rec
        assert rec["person"]["name"] == "Alice", rec["person"]
        assert rec["rel"].type == "KNOWS", rec["rel"]
    driver.close()
    print("PASS")

ALL_TESTS.append(test_record_fields_across_value_kinds)


def test_map_parameters_beside_a_literal():
    """Map, list-of-map and nested map parameters reach a statement that
    also holds a literal, wherever they sort among the keys, and SET
    n += $props writes beside one.  The statement's literals are bound
    as parameters merged into the caller's, so a nested value that is
    not copied whole swallows the keys that follow it."""
    print("Test: Map parameters beside a literal... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:V295Bolt) DETACH DELETE n").consume()
        session.run("CREATE (:V295Bolt {k: 5, name: 'a'}), "
                    "(:V295Bolt {k: 6, name: 'b'})").consume()
        cases = [
            {"a": {"x": 1}, "s": 3, "z": 1},
            {"a": 1, "s": 3, "z": {"x": 1}},
            {"a": [{"x": 1}, {"y": 2}], "s": 3, "z": [{"w": [1, {"v": 2}]}]},
            {"a": {"x": {"y": {"w": 1}}}, "s": {"t": [1, {"u": 2}]}, "z": "end"},
            {"a": {}, "s": [], "z": {"e": {}}},
        ]
        for params in cases:
            for _ in range(2):  # the second run is a text-cache hit
                rec = session.run(
                    "MATCH (n:V295Bolt) WHERE n.k = 5 "
                    "RETURN n.name AS name, $a AS a, $s AS s, $z AS z",
                    params).single()
                assert rec is not None, params
                got = (rec["name"], rec["a"], rec["s"], rec["z"])
                assert got == ("a", params["a"], params["s"], params["z"]), (params, got)
        rec = session.run(
            "MATCH (n:V295Bolt {name: 'a'}) SET n += $props RETURN n.p AS p, n.q AS q",
            {"props": {"p": 1, "q": [1, 2]}, "zz": {"x": 1}}).single()
        assert (rec["p"], rec["q"]) == (1, [1, 2]), rec
        session.run("MATCH (n:V295Bolt) DETACH DELETE n").consume()
    driver.close()
    print("PASS")

ALL_TESTS.append(test_map_parameters_beside_a_literal)


def test_a_point_parameter_is_the_point_that_point_makes():
    """A driver's WGS-84 point with a longitude past 180 is taken around the
    globe and one past a pole is refused.  The longitudes are what a Neo4j 5.26
    server returned for the same parameters; it refuses the same latitudes."""
    from neo4j.exceptions import ClientError
    from neo4j.spatial import CartesianPoint, WGS84Point

    print("Test: A point parameter is the point that point() makes... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:PtParam) DETACH DELETE n").consume()
        for sent, want in [(200, -160), (-200, 160), (180, 180), (-180, -180), (181, -179), (540, 180), (720.5, 0.5)]:
            for tail in [(5.0,), (5.0, 10.0)]:
                p = WGS84Point((sent, *tail))
                rec = session.run(
                    "CREATE (n:PtParam {p: $p}) WITH n "
                    "RETURN n.p AS stored, $p AS p, [$p][0] AS listed, n.p = point($m) AS same, "
                    "       point.distance(n.p, point($m)) AS d",
                    {"p": p, "m": dict(zip(("longitude", "latitude", "height"), p))}).single()
                on_globe = WGS84Point((want, *tail))
                assert rec["stored"] == rec["p"] == rec["listed"] == on_globe, (sent, rec)
                assert rec["same"] is True and rec["d"] == 0, (sent, rec)
        for c in [(0, 90.1), (0, 95), (0, -91), (200, 95), (0, 95, 10)]:
            try:
                got = session.run("RETURN $p AS p", {"p": WGS84Point(c)}).single()
            except ClientError as e:
                assert "latitude of a point must be from -90 to 90" in str(e), (c, e)
            else:
                raise AssertionError((c, got))
            assert session.run("RETURN 7 AS x").single()["x"] == 7, c
        p = CartesianPoint((200, 95))
        assert session.run("RETURN $p AS p", {"p": p}).single()["p"] == p
        session.run("MATCH (n:PtParam) DETACH DELETE n").consume()
    driver.close()
    print("PASS")

ALL_TESTS.append(test_a_point_parameter_is_the_point_that_point_makes)


def test_a_parameter_arrives_as_it_was_sent():
    """Every kind of value a driver sends comes back equal and of its type:
    returned at once, and stored as a property.  A float keeps every digit and
    stays a float, text outside ASCII stays itself, and a date is a date."""
    import datetime as dt
    import pytz
    from neo4j.spatial import CartesianPoint, WGS84Point
    from neo4j.time import Date, DateTime, Duration, Time

    print("Test: A parameter arrives as it was sent... ", end="", flush=True)
    utc = dt.timezone.utc
    plus_one = dt.timezone(dt.timedelta(hours=1))
    values = [
        3.141592653589793, 1234567.89, 1.0, 100000000.0, 1e100, 1.5e-300, 0.1, -2.5,
        0.1234567891, 9007199254740993, -1, True, None,
        "plain", "José 世界 😀", 'a "quoted" \\ line\nbreak\ttab', "",
        [1.5, 2.0, "é"], {"a": 0.1234567891, "é \"q\"": ["世"]},
        dt.date(2026, 11, 1), dt.date(1, 1, 1), dt.date(1969, 12, 31),
        DateTime(2026, 11, 1, 10, 0, 0, tzinfo=utc),
        DateTime(2026, 11, 1, 10, 0, 0.123456789, tzinfo=plus_one),
        DateTime(1969, 12, 31, 23, 59, 59, tzinfo=utc),
        dt.datetime(2026, 11, 1, 10, 0, 0),
        Time(10, 0, 0), Time(10, 0, 0, tzinfo=pytz.FixedOffset(60)),
        Duration(days=1, hours=2), Duration(months=14, seconds=61, nanoseconds=5),
        WGS84Point((18.0, 59.3)), WGS84Point((18.0, 59.3, 12.5)),
        CartesianPoint((1.5, 2.5)), CartesianPoint((1.5, 2.5, 3.5)),
    ]
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:W447Value) DETACH DELETE n").consume()
        for v in values:
            want = DateTime.from_native(v) if isinstance(v, dt.datetime) else v
            want = Date.from_native(want) if type(want) is dt.date else want
            got = session.run("RETURN $v AS v", {"v": v}).single()["v"]
            assert got == want and type(got) is type(want), (v, got)
            if v is None or isinstance(v, dict):
                continue            # neither is a property in Neo4j
            got = session.run("CREATE (n:W447Value {v: $v}) RETURN n.v AS v",
                              {"v": v}).single()["v"]
            assert got == want and type(got) is type(want), (v, got)
            got = session.run("MATCH (n:W447Value) WHERE n.v = $v RETURN n.v AS v LIMIT 1",
                              {"v": v}).single()
            assert got is not None and got["v"] == want, (v, got)
            session.run("MATCH (n:W447Value) DETACH DELETE n").consume()
        # A parameter's name is text like any other: quotes in one do not
        # break the map around it.
        rec = session.run("RETURN $a AS a, $z AS z", {"a": 1.5, 'é "q"\\': 2, "z": 3}).single()
        assert (rec["a"], rec["z"]) == (1.5, 3), rec
        # What the engine reads from a value it was sent.
        rec = session.run("RETURN $d.year AS y, $d + duration('P1D') AS next",
                          {"d": dt.date(2026, 11, 1)}).single()
        assert (rec["y"], rec["next"]) == (2026, Date(2026, 11, 2)), rec
    driver.close()
    print("PASS")

ALL_TESTS.append(test_a_parameter_arrives_as_it_was_sent)


def test_a_value_the_database_cannot_hold_is_refused():
    """Refused with a client error naming it, not stored as something else, and
    the session serves the next statement."""
    import datetime as dt
    import math
    import pytz
    from neo4j.exceptions import ClientError

    print("Test: A value the database cannot hold is refused... ", end="", flush=True)
    cases = [
        (b"\x00\x01\xff", "bytes"),
        ([b"\x00"], "bytes"),
        ({"k": b"\x00"}, "bytes"),
        (math.nan, "NaN"),
        (math.inf, "infinite"),
        (pytz.timezone("Europe/Stockholm").localize(dt.datetime(2026, 11, 1, 10, 0)),
         "named time zone"),
    ]
    driver = _driver()
    with driver.session() as session:
        for v, word in cases:
            try:
                session.run("RETURN $v AS v", {"v": v}).consume()
                raise AssertionError(f"accepted {v!r}")
            except ClientError as e:
                assert word in str(e), (v, e)
            assert session.run("RETURN 7 AS x").single()["x"] == 7, v
    driver.close()
    print("PASS")

ALL_TESTS.append(test_a_value_the_database_cannot_hold_is_refused)


def test_nan_and_the_infinities_are_floats():
    """NaN and the infinities a query computes reach the driver as floats in
    their own columns, nested in lists and maps too, with the column names
    the query wrote.  (A NaN row once arrived as one `result` column holding
    the row's text.)"""
    import math

    print("Test: NaN and the infinities are floats... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        r = session.run("RETURN 0.0 / 0.0 AS n, 1.0 / 0 AS i, -1.0 / 0 AS m, sqrt(-1) AS s")
        rec = r.single()
        assert r.keys() == ["n", "i", "m", "s"], r.keys()
        assert math.isnan(rec["n"]) and math.isnan(rec["s"]), rec
        assert rec["i"] == math.inf and rec["m"] == -math.inf, rec
        rec = session.run("RETURN [0.0 / 0.0, 1.0 / 0] AS l, {a: -1.0 / 0} AS mp").single()
        assert math.isnan(rec["l"][0]) and rec["l"][1] == math.inf, rec
        assert rec["mp"] == {"a": -math.inf}, rec
        r = session.run("RETURN 1.0 / 0")
        assert r.keys() == ["1.0 / 0"] and r.single()[0] == math.inf, r.keys()
        assert session.run("RETURN 7 AS x").single()["x"] == 7
    driver.close()
    print("PASS")

ALL_TESTS.append(test_nan_and_the_infinities_are_floats)


def test_large_floats_stay_floats():
    """A float of any magnitude is a Float both ways: a float parameter of
    1e16 or more (which Rust writes with an exponent) reaches the engine as
    a float, and a large float result reaches the driver as one.  Before,
    the engine read 1e16 as an integer, and results from 1e15 to 2^63 came
    back as Integers."""
    print("Test: large floats stay floats... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        for v in (1e16, -1.5e17, 1e20, 1.7976931348623157e308, 2.0):
            rec = session.run("RETURN $x AS x, valueType($x) AS t", x=v).single()
            assert isinstance(rec["x"], float) and rec["x"] == v, (v, rec)
            assert rec["t"] == "FLOAT NOT NULL", (v, rec)
        rec = session.run("RETURN 1e15 AS a, 1e18 AS b, 1000000000000000 AS i").single()
        assert isinstance(rec["a"], float) and rec["a"] == 1e15, rec
        assert isinstance(rec["b"], float) and rec["b"] == 1e18, rec
        assert isinstance(rec["i"], int) and rec["i"] == 10 ** 15, rec
    driver.close()
    print("PASS")

ALL_TESTS.append(test_large_floats_stay_floats)


def test_temporal_results_are_a_drivers_own_types():
    """A date from a function, from a stored property and inside a node reach the
    driver as its own types, and a map that merely holds other keys stays a map."""
    from neo4j.spatial import WGS84Point
    from neo4j.time import Date, DateTime, Duration, Time

    print("Test: Temporal results are a driver's own types... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:W447Temporal) DETACH DELETE n").consume()
        rec = session.run(
            "RETURN date('2026-11-01') AS d, datetime('2026-11-01T10:00:00Z') AS dt, "
            "datetime('2026-11-01T10:00:00.5+01:00') AS off, "
            "localdatetime('2026-11-01T10:00:00') AS ldt, time('10:00:00Z') AS t, "
            "localtime('10:00:00') AS lt, duration('P1DT2H') AS dur, "
            "point({latitude: 59.3, longitude: 18.0}) AS p").single()
        assert isinstance(rec["d"], Date) and rec["d"].iso_format() == "2026-11-01", rec
        assert isinstance(rec["dt"], DateTime) and rec["dt"].utc_offset() is not None, rec
        assert rec["off"].hour == 10 and rec["off"].nanosecond == 500000000, rec
        assert rec["off"].utcoffset().total_seconds() == 3600, rec
        assert isinstance(rec["ldt"], DateTime) and rec["ldt"].tzinfo is None, rec
        assert isinstance(rec["t"], Time) and rec["t"].utcoffset() is not None, rec
        assert isinstance(rec["lt"], Time) and rec["lt"].tzinfo is None, rec
        assert isinstance(rec["dur"], Duration) and rec["dur"].days == 1, rec
        assert rec["dur"].seconds == 7200, rec
        assert isinstance(rec["p"], WGS84Point) and rec["p"].longitude == 18.0, rec
        rec = session.run(
            "CREATE (n:W447Temporal {d: date('2026-11-01'), when: datetime('2026-11-01T10:00:00Z')}) "
            "RETURN n, n.when AS w").single()
        assert isinstance(rec["n"]["d"], Date) and isinstance(rec["w"], DateTime), rec
        # A map that only resembles one stays a map, and so do a node's properties.
        rec = session.run("RETURN {year: 2026, month: 11} AS m").single()
        assert rec["m"] == {"year": 2026, "month": 11}, rec
        rec = session.run(
            "CREATE (n:W447Temporal {year: 2026, month: 11, day: 1}) RETURN n").single()
        assert dict(rec["n"]) == {"year": 2026, "month": 11, "day": 1}, rec
        session.run("MATCH (n:W447Temporal) DETACH DELETE n").consume()
    driver.close()
    print("PASS")

ALL_TESTS.append(test_temporal_results_are_a_drivers_own_types)


def test_graph_values_are_graph_values_wherever_they_are():
    """A node, a relationship and a path arrive as themselves inside a list and a
    map too, with no internal keys, and a path walks its relationships both ways."""
    from neo4j.graph import Node, Path, Relationship

    print("Test: Graph values wherever they are... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:W447Graph) DETACH DELETE n").consume()
        session.run("CREATE (a:W447Graph {n: 1})-[:W447R {w: 2}]->(b:W447Graph {n: 2})"
                    "<-[:W447R {w: 3}]-(c:W447Graph {n: 3})").consume()
        got = session.run("MATCH (n:W447Graph) RETURN collect(n) AS c").single()["c"]
        assert len(got) == 3 and all(isinstance(n, Node) for n in got), got
        assert all(set(n.labels) == {"W447Graph"} and list(dict(n)) == ["n"] for n in got), got
        got = session.run("MATCH (a:W447Graph {n: 1}) RETURN {k: a, l: [a]} AS m").single()["m"]
        assert isinstance(got["k"], Node) and isinstance(got["l"][0], Node), got
        got = session.run("MATCH ()-[r:W447R]->() RETURN collect(r) AS c").single()["c"]
        assert len(got) == 2 and all(isinstance(r, Relationship) for r in got), got
        p = session.run("MATCH p = (:W447Graph {n: 1})-[:W447R]->()<-[:W447R]-() RETURN p").single()["p"]
        assert isinstance(p, Path) and len(p) == 2, p
        assert [n["n"] for n in p.nodes] == [1, 2, 3], p
        assert [(r.start_node["n"], r.end_node["n"]) for r in p.relationships] == [(1, 2), (3, 2)], p
        got = session.run("MATCH p = (:W447Graph {n: 1})-[:W447R]->() RETURN nodes(p) AS n, "
                          "relationships(p) AS r, collect(p) AS c").single()
        assert isinstance(got["n"][0], Node) and isinstance(got["r"][0], Relationship), got
        assert isinstance(got["c"][0], Path), got
        p = session.run("MATCH p = (:W447Graph {n: 1}) RETURN p").single()["p"]
        assert isinstance(p, Path) and len(p) == 0 and p.start_node["n"] == 1, p
        session.run("MATCH (n:W447Graph) DETACH DELETE n").consume()
    driver.close()
    print("PASS")

ALL_TESTS.append(test_graph_values_are_graph_values_wherever_they_are)


def test_a_duplicate_key_is_a_constraint_error():
    """The schema line of Neo4j's own movies dataset loads, twice, and a duplicate
    key raises the driver's ConstraintError, which an application catches to tell
    a user the email is taken."""
    from neo4j.exceptions import ConstraintError

    print("Test: A duplicate key is a ConstraintError... ", end="", flush=True)
    driver = _driver()
    with driver.session() as session:
        session.run("MATCH (n:W449Movie) DETACH DELETE n").consume()
        for _ in range(2):
            session.run("CREATE CONSTRAINT w449_title IF NOT EXISTS "
                        "FOR (m:W449Movie) REQUIRE m.title IS UNIQUE").consume()
        session.run("MERGE (m:W449Movie {title: $t}) ON CREATE SET m.released = 1999",
                    {"t": "The Matrix"}).consume()
        session.run("MERGE (m:W449Movie {title: $t}) ON CREATE SET m.released = 2000",
                    {"t": "The Matrix"}).consume()
        rec = session.run("MATCH (m:W449Movie) RETURN count(m) AS c, min(m.released) AS r").single()
        assert (rec["c"], rec["r"]) == (1, 1999), rec
        try:
            session.run("CREATE (:W449Movie {title: $t})", {"t": "The Matrix"}).consume()
            raise AssertionError("a duplicate key was accepted")
        except ConstraintError as e:
            assert e.code == "Neo.ClientError.Schema.ConstraintValidationFailed", e
        assert session.run("RETURN 7 AS x").single()["x"] == 7
        session.run("DROP CONSTRAINT w449_title").consume()
        session.run("MATCH (n:W449Movie) DETACH DELETE n").consume()
    driver.close()
    print("PASS")

ALL_TESTS.append(test_a_duplicate_key_is_a_constraint_error)


def test_a_schema_script_runs_to_its_end():
    """A script of constraints and indexes, which an application runs at every start,
    goes to its end each time, and SHOW INDEXES answers a row per index as a tool reads."""
    print("Test: A schema script runs to its end... ", end="", flush=True)
    script = [
        "CREATE CONSTRAINT w451_email IF NOT EXISTS FOR (u:W451User) REQUIRE u.email IS UNIQUE",
        "CREATE INDEX w451_name IF NOT EXISTS FOR (u:W451User) ON (u.name)",
        "CREATE TEXT INDEX w451_bio IF NOT EXISTS FOR (u:W451User) ON (u.bio)",
        "CREATE INDEX IF NOT EXISTS FOR (p:W451Post) ON (p.slug)",
    ]
    driver = _driver()
    with driver.session() as session:
        try:
            for _ in range(2):
                for statement in script:
                    session.run(statement).consume()
            rows = {r["name"]: r for r in session.run("SHOW INDEXES")
                    if r["labelsOrTypes"] == ["W451User"]}
            assert set(rows) == {"w451_email", "w451_name", "w451_bio"}, rows
            assert rows["w451_name"]["type"] == "RANGE", rows
            assert rows["w451_bio"]["type"] == "TEXT", rows
            assert rows["w451_email"]["owningConstraint"] == "w451_email", rows
            assert rows["w451_name"]["state"] in ("POPULATING", "ONLINE"), rows
        finally:
            session.run("DROP CONSTRAINT w451_email IF EXISTS").consume()
            for r in list(session.run("SHOW INDEXES")):
                if r["labelsOrTypes"] in (["W451User"], ["W451Post"]):
                    session.run(f"DROP INDEX {r['name']} IF EXISTS").consume()
            session.run("MATCH (n) WHERE n:W451User OR n:W451Post DETACH DELETE n").consume()
    driver.close()
    print("PASS")


ALL_TESTS.append(test_a_schema_script_runs_to_its_end)


def _serving_sql(sql):
    """Run SQL in the database the Bolt server serves, in the dev container."""
    import subprocess

    out = subprocess.run(["docker", "exec", "-i", pdb_env.container(), "psql", "-U", "postgres",
                          "-d", "plexaridb", "-v", "ON_ERROR_STOP=1", "-qAt"],
                         input=sql, capture_output=True, text=True, timeout=120)
    assert out.returncode == 0, out.stderr
    return out.stdout


def test_a_copied_row_refuses_every_bolt_write():
    """A row a mapped graph copies from its source table is refused for
    every Cypher write through Bolt, as through SQL: SET, REMOVE, DELETE,
    DETACH DELETE and MERGE ... ON MATCH SET on a copied node, SET and
    DELETE on a copied relationship.  A node of the user's own in the
    default graph, which no copying source can hold, stays writable."""
    print("Test: Bolt writes to copied rows are refused... ", end="", flush=True)
    _serving_sql("""
        SET client_min_messages = warning;
        SELECT plexaridb.pdb_mapped_graph_drop('w681b')
         WHERE EXISTS (SELECT 1 FROM plexaridb.pdb_graphs WHERE graph_name = 'w681b');
        DROP SCHEMA IF EXISTS w681b CASCADE;
        CREATE SCHEMA w681b;
        CREATE TABLE w681b.p (id BIGINT PRIMARY KEY, v TEXT);
        CREATE TABLE w681b.c (id BIGINT PRIMARY KEY, p_id BIGINT REFERENCES w681b.p (id));
        INSERT INTO w681b.p VALUES (1, 'a');
        INSERT INTO w681b.c VALUES (10, 1);
        SELECT 1 FROM plexaridb.pdb_mapped_graph_auto_register('w681b', ARRAY['w681b']);
    """)
    writes = [
        "USE w681b MATCH (n:P {v: 'a'}) SET n.v = 'x'",
        "USE w681b MATCH (n:P {v: 'a'}) REMOVE n.v",
        "USE w681b MATCH (n:P {v: 'a'}) DELETE n",
        "USE w681b MATCH (n:P {v: 'a'}) DETACH DELETE n",
        "USE w681b MERGE (n:P {v: 'a'}) ON MATCH SET n.w = 1",
        "USE w681b MATCH ()-[r]->() SET r.w = 1",
        "USE w681b MATCH ()-[r]->() DELETE r",
    ]
    driver = _driver()
    try:
        labels = _serving_sql("SELECT DISTINCT label_expr FROM plexaridb.pdb_mapped_graph_mappings "
                              "WHERE graph_name = 'w681b' AND source_table = 'p'").strip()
        with driver.session() as session:
            for q in writes:
                q = q.replace(":P ", f":{labels} ")
                refused = None
                try:
                    session.run(q).consume()
                except Exception as e:  # the server's refusal reaches the driver
                    refused = str(e)
                assert refused is not None, f"accepted: {q}"
                assert "mapped graph" in refused and "w681b" in refused, (q, refused)
            # The copy is unchanged: one parent node still holds the source's value.
            n = session.run(f"USE w681b MATCH (n:{labels}) WHERE n.v = 'a' AND n.w IS NULL "
                            "RETURN count(n) AS n").single()["n"]
            assert n == 1, n
            # A node of the user's own in the default graph stays writable.
            session.run("CREATE (:W681BOwn {k: 1})").consume()
            assert session.run("MATCH (n:W681BOwn) SET n.k = 2 REMOVE n.k RETURN count(n) AS n"
                               ).single()["n"] == 1
            session.run("MATCH (n:W681BOwn) DETACH DELETE n").consume()
    finally:
        driver.close()
        _serving_sql("""
            SET client_min_messages = warning;
            SELECT plexaridb.pdb_mapped_graph_drop('w681b');
            DROP SCHEMA IF EXISTS w681b CASCADE;
        """)
    print("PASS")


ALL_TESTS.append(test_a_copied_row_refuses_every_bolt_write)


def test_a_connection_that_never_handshakes_gives_its_place_back():
    """A connection that ends before it logs in leaves its address's count.

    An address may hold a fixed number of connections that have not logged
    in.  More connections than that number, each sending bytes that are no
    Bolt handshake and closing, must leave the address able to connect."""
    import socket
    from neo4j import GraphDatabase
    for _ in range(200):
        s = socket.create_connection((BOLT_HOST, BOLT_PORT), timeout=5)
        try:
            s.sendall(b"not a bolt handshake")
            # The server closes on the bad preamble; wait for it, so one
            # connection is counted at a time.
            s.settimeout(5)
            try:
                while s.recv(64):
                    pass
            except OSError:
                pass
        finally:
            s.close()
    driver = GraphDatabase.driver(f"bolt://{BOLT_HOST}:{BOLT_PORT}", auth=BOLT_AUTH)
    try:
        with driver.session() as session:
            assert session.run("RETURN 1 AS n").single()["n"] == 1
    finally:
        driver.close()
    print("PASS")


ALL_TESTS.append(test_a_connection_that_never_handshakes_gives_its_place_back)


def test_a_map_with_a_malformed_offset_comes_back_as_a_map():
    """A map shaped like a time whose offset is not one is returned as a map.

    The server reads a returned map with the keys of a temporal value as
    that value when its fields are valid.  An offset holding a character of
    several bytes is not valid, in whatever place the character stands."""
    from neo4j import GraphDatabase
    driver = GraphDatabase.driver(f"bolt://{BOLT_HOST}:{BOLT_PORT}", auth=BOLT_AUTH)
    try:
        with driver.session() as session:
            for zone in ["+1\u00e91", "+\u00e91", "+1\u00e9:00", "+01:\u00e90:00", "\u00e9"]:
                p = {"hour": 1, "minute": 0, "second": 0, "timezone": zone}
                got = session.run("RETURN $p AS p", p=p).single()["p"]
                assert got == p, (zone, got)
            # The same connection still answers.
            assert session.run("RETURN 1 AS n").single()["n"] == 1
    finally:
        driver.close()
    print("PASS")


ALL_TESTS.append(test_a_map_with_a_malformed_offset_comes_back_as_a_map)
