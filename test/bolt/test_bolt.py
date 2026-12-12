#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Bolt Protocol Server - Integration Test

Drives the Bolt server with the official neo4j Python driver: connecting,
queries and their results, transactions, errors and concurrent sessions.
"""

import sys
import time
import threading
from neo4j import GraphDatabase

import os  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
BOLT_URI = f"bolt://localhost:{pdb_env.bolt_port()}"
# Placeholder credentials: a server with no authentication configured
# accepts any.
AUTH = ("neo4j", "password")


def new_driver():
    """A new driver whose pool holds one connection."""
    return GraphDatabase.driver(BOLT_URI, auth=AUTH, max_connection_pool_size=1)


def setup_test_data():
    """Create test data if not already present."""
    driver = new_driver()
    with driver.session() as session:
        result = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
        cnt = result.single()["cnt"]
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


def test_connection():
    """Test basic connection and authentication."""
    print("Test: Connection... ", end="", flush=True)
    driver = new_driver()
    driver.verify_connectivity()
    driver.close()
    print("PASS")


def test_match_nodes():
    """Test MATCH query returning node properties."""
    print("Test: MATCH nodes... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) RETURN n.name AS name ORDER BY name"
        )
        names = [record["name"] for record in result]
        assert names == ["Alice", "Bob", "Charlie"], f"Expected 3 people, got {names}"
    driver.close()
    print("PASS")


def test_match_with_where():
    """Test MATCH with WHERE clause."""
    print("Test: MATCH WHERE... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) WHERE n.age > 28 RETURN n.name AS name ORDER BY name"
        )
        names = [record["name"] for record in result]
        assert names == ["Alice", "Charlie"], f"Expected [Alice, Charlie], got {names}"
    driver.close()
    print("PASS")


def test_match_relationships():
    """Test MATCH query with relationships."""
    print("Test: Relationships... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (a:Person)-[:KNOWS]->(b:Person) "
            "WHERE a.name = 'Alice' "
            "RETURN b.name AS friend ORDER BY friend"
        )
        friends = [record["friend"] for record in result]
        assert friends == ["Bob", "Charlie"], f"Expected [Bob, Charlie], got {friends}"
    driver.close()
    print("PASS")


def test_aggregation():
    """Test aggregation functions."""
    print("Test: Aggregation... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) RETURN count(n) AS cnt, avg(n.age) AS avg_age"
        )
        record = result.single()
        assert record["cnt"] == 3, f"Expected count=3, got {record['cnt']}"
        avg = record["avg_age"]
        assert abs(avg - 30.0) < 0.01, f"Expected avg_age=30.0, got {avg}"
    driver.close()
    print("PASS")


def test_return_full_node():
    """Test returning a full node (Bolt Node type)."""
    print("Test: Return node... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "MATCH (n:Person) WHERE n.name = 'Alice' RETURN n"
        )
        record = result.single()
        keys = list(record.keys())
        assert keys[0] == "n", f"Expected column name 'n', got '{keys[0]}'"
        val = record["n"]
        assert val.get("name") == "Alice", f"Expected Alice node, got {val}"
        print(f"(type={type(val).__name__}) ", end="", flush=True)
    driver.close()
    print("PASS")


def test_column_naming():
    """Test that Cypher column names are properly preserved."""
    print("Test: Column naming... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        # Variable name
        result = session.run("UNWIND [1, 2, 3] AS x RETURN x")
        record = result.peek()
        keys = list(record.keys())
        assert keys == ["x"], f"Expected ['x'], got {keys}"
        result.consume()

        # Explicit alias
        result = session.run("UNWIND [1, 2, 3] AS x RETURN x AS val")
        record = result.peek()
        keys = list(record.keys())
        assert keys == ["val"], f"Expected ['val'], got {keys}"
        result.consume()

        # Property access
        result = session.run("MATCH (n:Person) RETURN n.name ORDER BY n.name LIMIT 1")
        record = result.peek()
        keys = list(record.keys())
        assert keys == ["n.name"], f"Expected ['n.name'], got {keys}"
        result.consume()

    driver.close()
    print("PASS")


def test_transaction():
    """Test explicit transaction support."""
    print("Test: Transaction... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        tx = session.begin_transaction()
        result = tx.run("MATCH (n:Person) RETURN count(n) AS cnt")
        record = result.single()
        assert record["cnt"] == 3
        tx.commit()
    driver.close()
    print("PASS")


def test_multiple_queries():
    """Test running multiple queries in sequence."""
    print("Test: Multiple queries... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
        r1 = result.single()["cnt"]

        result = session.run("MATCH (n:Person) WHERE n.age > 30 RETURN count(n) AS cnt")
        r2 = result.single()["cnt"]

        result = session.run("MATCH (n:Person) WHERE n.age < 30 RETURN count(n) AS cnt")
        r3 = result.single()["cnt"]

        assert r1 == 3, f"Expected 3, got {r1}"
        assert r2 == 1, f"Expected 1, got {r2}"
        assert r3 == 1, f"Expected 1, got {r3}"
    driver.close()
    print("PASS")


def test_error_recovery():
    """Test that connection survives errors and can run queries after."""
    print("Test: Error recovery... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        # First: trigger a syntax error
        try:
            session.run("INVALID CYPHER SYNTAX").consume()
            assert False, "Should have raised an error"
        except Exception as e:
            err_type = type(e).__name__
            assert "Error" in err_type, f"Expected an error, got {err_type}"

        # Second: run a valid query on the SAME session
        result = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
        cnt = result.single()["cnt"]
        assert cnt == 3, f"Expected 3 after recovery, got {cnt}"

    driver.close()
    print("PASS")


def test_large_result():
    """Test handling larger result sets."""
    print("Test: Large result... ", end="", flush=True)
    driver = new_driver()
    with driver.session() as session:
        result = session.run(
            "UNWIND [1,2,3,4,5,6,7,8,9,10] AS x RETURN x AS val"
        )
        values = [record["val"] for record in result]
        assert len(values) == 10, f"Expected 10 rows, got {len(values)}"
        assert values == list(range(1, 11)), f"Expected 1-10, got {values}"
    driver.close()
    print("PASS")


def test_concurrent_connections():
    """Test multiple concurrent Bolt connections."""
    print("Test: Concurrent (10 conn)... ", end="", flush=True)
    results = []
    errors = []

    def worker(worker_id):
        try:
            driver = new_driver()
            with driver.session() as session:
                result = session.run("MATCH (n:Person) RETURN count(n) AS cnt")
                cnt = result.single()["cnt"]
                results.append((worker_id, cnt))
            driver.close()
        except Exception as e:
            errors.append((worker_id, str(e)))

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(10)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=15)

    assert len(errors) == 0, f"Errors: {errors}"
    assert len(results) == 10, f"Only {len(results)}/10 completed"
    for wid, cnt in results:
        assert cnt == 3, f"Worker {wid} got count={cnt}"

    print("PASS")


def test_rapid_reconnect():
    """Test rapid connect/disconnect cycles."""
    print("Test: Rapid reconnect (50x)... ", end="", flush=True)
    for i in range(50):
        driver = new_driver()
        with driver.session() as session:
            result = session.run("UNWIND [1] AS x RETURN x AS v")
            assert result.single()["v"] == 1
        driver.close()
    print("PASS")


def main():
    print("=" * 60)
    print("PlexariDB Bolt Protocol Server - Integration Tests")
    print("=" * 60)
    print()

    tests = [
        test_connection,
        test_match_nodes,
        test_match_with_where,
        test_match_relationships,
        test_aggregation,
        test_return_full_node,
        test_column_naming,
        test_transaction,
        test_multiple_queries,
        test_large_result,
        test_error_recovery,
        test_concurrent_connections,
        test_rapid_reconnect,
    ]

    passed = 0
    failed = 0

    for test in tests:
        try:
            test()
            passed += 1
        except Exception as e:
            print(f"FAIL: {e}")
            failed += 1

    print()
    print(f"Results: {passed} passed, {failed} failed out of {len(tests)} tests")

    if failed > 0:
        sys.exit(1)


if __name__ == "__main__":
    main()
