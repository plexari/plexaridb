#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Smoke Test Generator

Parses plexaridb--0.1.0.sql, auto-generates a smoke test for every exported
SQL function, runs them via Docker, and reports results.

Crash-resilient: each function runs in its own psql session so a C-level
segfault in one function doesn't lose results from the others.

Usage:
    python3 test/smoke_test.py              # Run smoke test
    python3 test/smoke_test.py --generate   # Output SQL only (no execution)
    python3 test/smoke_test.py --sql-file path/to/ext.sql  # Custom SQL file
"""

import re
import sys
import os
import subprocess
import argparse
import time
from dataclasses import dataclass, field
from typing import List, Optional

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PROJECT_DIR = os.path.dirname(SCRIPT_DIR)

# ---------------------------------------------------------------------------
# Data structures
# ---------------------------------------------------------------------------

@dataclass
class Param:
    name: str
    type: str
    default: Optional[str] = None

@dataclass
class FuncDef:
    name: str
    in_params: List[Param] = field(default_factory=list)
    out_params: List[Param] = field(default_factory=list)
    ret_type: str = "scalar"   # void | scalar | table | setof | setof_record | record

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Functions that modify graph data -- tested LAST
GENERATORS = {
    "pdb_generate_random_graph",
    "pdb_generate_complete_graph",
    "pdb_generate_path_graph",
    "pdb_generate_star_graph",
    "pdb_generate_cycle_graph",
}

# SETOF RECORD functions with no OUT params need an AS clause
SETOF_RECORD_COLS = {
    "pdb_pagerank_stream":
        "AS t(node_id INTEGER, pagerank_score FLOAT8)",
}

# Full argument overrides for functions that need special handling
ARG_OVERRIDES = {
    "pdb_create_node": "9999, 'smoke_test'",
    "pdb_create_edge": "1, 6, 'smoke_test'",
    # the chain 12->13->14 for functions that need an acyclic, bipartite or
    # Eulerian graph
    "pdb_topological_sort": "ARRAY[12,13,14]",
    "pdb_bipartite_sets": "ARRAY[12,13,14]",
    "pdb_eulerian_path": "ARRAY[12,13,14]",
    # a small node set, since clique search is exponential on a dense graph
    "pdb_find_cliques": "ARRAY[12,13,14]",
    "pdb_maximum_clique_size": "ARRAY[12,13,14]",
}

# Functions where a specific error is expected (no way to avoid via args)
# Maps function name to a substring of the expected error message.
# These count as PASS (the function loaded, ran, and raised a clean domain error).
EXPECTED_ERRORS = {
    "pdb_bipartite_matching": "not bipartite",
    "pdb_bipartite_matching_size": "not bipartite",
}

# Timeout per function (seconds) -- protects against infinite loops
PER_FUNC_TIMEOUT = 30

# ---------------------------------------------------------------------------
# SQL file locator
# ---------------------------------------------------------------------------

def find_sql_file():
    candidates = [
        os.path.join(PROJECT_DIR, "plexaridb--0.1.0.sql"),
    ]
    for c in candidates:
        if os.path.isfile(c):
            return c
    raise FileNotFoundError(
        "Cannot find plexaridb--0.1.0.sql. Use --sql-file to specify path."
    )

# ---------------------------------------------------------------------------
# Parser helpers
# ---------------------------------------------------------------------------

def find_matching_paren(text, start):
    """Return index of the closing ')' that matches the '(' at *start*."""
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return i
    return None


def split_params(text):
    """Split a comma-separated param list, respecting nested parens."""
    result = []
    depth = 0
    current = []
    for ch in text:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            result.append("".join(current))
            current = []
        else:
            current.append(ch)
    if current:
        result.append("".join(current))
    return result


def parse_single_param(text):
    """Parse 'name TYPE [DEFAULT val]' into a Param."""
    text = text.strip()
    if not text:
        return None

    default = None
    m = re.search(r"\bDEFAULT\b\s+(.+)$", text, re.IGNORECASE)
    if m:
        default = m.group(1).strip()
        text = text[: m.start()].strip()

    parts = text.split(None, 1)
    if len(parts) == 2:
        return Param(parts[0], parts[1].strip(), default)
    elif len(parts) == 1:
        return Param(parts[0], "UNKNOWN", default)
    return None


def classify_return(text):
    t = text.upper().strip()
    if t == "VOID":
        return "void"
    if t.startswith("TABLE"):
        return "table"
    if t.startswith("SETOF RECORD"):
        return "setof_record"
    if t.startswith("SETOF"):
        return "setof"
    if t == "RECORD":
        return "record"
    return "scalar"

# ---------------------------------------------------------------------------
# Main parser
# ---------------------------------------------------------------------------

def parse_functions(sql_text):
    """Extract every CREATE FUNCTION from the extension SQL."""
    results = []
    pattern = re.compile(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(\w+)\s*\(",
        re.IGNORECASE,
    )

    for m in pattern.finditer(sql_text):
        name = m.group(1)
        paren_start = m.end() - 1  # the opening '('

        paren_end = find_matching_paren(sql_text, paren_start)
        if paren_end is None:
            continue

        params_text = sql_text[paren_start + 1 : paren_end]

        # RETURNS clause lives between closing ')' and 'AS '
        after = sql_text[paren_end + 1 : paren_end + 1500]
        rm = re.search(r"RETURNS\s+(.+?)(?=\nAS\s)", after, re.DOTALL | re.IGNORECASE)
        if not rm:
            continue
        returns_text = rm.group(1).strip()

        # Separate IN / OUT params
        in_params: List[Param] = []
        out_params: List[Param] = []
        for p_text in split_params(params_text):
            p_text = p_text.strip()
            if not p_text:
                continue
            if p_text.upper().startswith("OUT "):
                parsed = parse_single_param(p_text[4:])
                if parsed:
                    out_params.append(parsed)
            else:
                parsed = parse_single_param(p_text)
                if parsed:
                    in_params.append(parsed)

        ret_type = classify_return(returns_text)
        results.append(FuncDef(name, in_params, out_params, ret_type))

    return results

# ---------------------------------------------------------------------------
# Argument generation
# ---------------------------------------------------------------------------

def generate_arg(name, type_str):
    """Produce a SQL literal suitable for a required parameter."""
    n = name.lower()
    t = type_str.upper().strip()

    # ---- Array types ----
    if "INTEGER[]" in t:
        if any(k in n for k in ("community_id", "labels_", "clustering_")):
            return "ARRAY[1,1,1,1,1,2,2,2,2,2]"
        if n == "set_a":
            return "ARRAY[1,2,3,4,5]"
        if n == "set_b":
            return "ARRAY[6,7,8,9,10]"
        if n in ("seeds", "seed_nodes", "source_nodes"):
            return "ARRAY[1,2]"
        if n == "terminal_ids":
            return "ARRAY[1,6,10]"
        return "ARRAY[1,2,3,4,5,6,7,8,9,10]"

    if "REAL[]" in t:
        return "ARRAY[0.1,0.2,0.3,0.4,0.5]::REAL[]"

    if "JSONB" in t:
        return "'{}'::jsonb"

    # ---- Text ----
    if "TEXT" in t:
        if "direction" in n:
            return "'both'"
        if "algorithm" in n:
            return "'pagerank'"
        if "label" in n:
            return "'smoke_test'"
        if n == "heuristic":
            return "'euclidean'"
        if n == "strategy":
            return "'greedy'"
        if n == "cascade_model":
            return "'ic'"
        if n == "attack_type":
            return "'degree'"
        return "'test'"

    # ---- Boolean ----
    if "BOOLEAN" in t:
        return "true"

    # ---- Integer / Bigint ----
    if "INTEGER" in t or "BIGINT" in t:
        # Source / start node IDs
        if n in (
            "node_id", "node1_id", "start_node", "source_id", "center_id",
            "start_id", "source_node", "node_a_id", "u", "from_node",
        ):
            return "1"
        # Target / sink node IDs
        if n in (
            "node2_id", "target_id", "target_node", "sink_id",
            "node_b_id", "v", "to_node",
        ):
            return "6"
        # Named params
        if n == "k":
            return "2"
        if n == "n":
            return "5"
        if n == "top_k":
            return "5"
        if n in ("max_depth", "radius"):
            return "2"
        if n in ("max_iterations", "iterations"):
            return "5"
        if n == "walk_length":
            return "5"
        if n == "num_walks":
            return "2"
        if n in ("num_simulations", "simulations"):
            return "3"
        if n in ("sample_size", "num_samples"):
            return "5"
        if n == "seed":
            return "42"
        if "steps" in n:
            return "5"
        if n == "num_buckets":
            return "3"
        if n == "max_removals":
            return "3"
        if n == "num_roles":
            return "2"
        if n in ("motif_size", "min_size", "min_community_size"):
            return "3"
        if n in ("num_scales", "num_thresholds"):
            return "3"
        if n == "window_size":
            return "3"
        if n == "max_cliques":
            return "100"
        if n == "max_nodes":
            return "14"
        if n in ("walks_per_node", "embedding_dimension"):
            return "3"
        if n == "num_epochs":
            return "2"
        # Generic integer
        return "5"

    # ---- Float types ----
    if any(k in t for k in ("DOUBLE", "FLOAT", "REAL")):
        if "damping" in n:
            return "0.85"
        if n in ("tolerance", "theta"):
            return "0.01"
        if n in ("gamma", "resolution"):
            return "1.0"
        if n == "alpha":
            return "0.1"
        if n == "beta":
            return "1.0"
        if n in ("probability", "p"):
            return "0.5"
        if n == "infection_rate":
            return "0.3"
        if n == "recovery_rate":
            return "0.1"
        if n == "restart_prob":
            return "0.15"
        if any(k in n for k in ("threshold", "min_sim", "min_score", "min_rank",
                                  "expansion")):
            return "0.0"
        if any(k in n for k in ("keep", "target_ratio", "reduction")):
            return "0.5"
        if n in ("scale",):
            return "1.0"
        if n in ("delta", "decay"):
            return "0.5"
        if n == "learning_rate":
            return "0.01"
        if n == "q":
            return "1.0"
        if n == "radius":
            return "10.0"
        return "0.5"

    return "NULL"

# ---------------------------------------------------------------------------
# SQL generation
# ---------------------------------------------------------------------------

def make_perform(func):
    """Build the PERFORM statement for a single function."""
    name = func.name

    # Argument string
    if name in ARG_OVERRIDES:
        arg_str = ARG_OVERRIDES[name]
    else:
        args = []
        for p in func.in_params:
            if p.default is not None:
                continue  # let PostgreSQL use the default
            args.append(generate_arg(p.name, p.type))
        arg_str = ", ".join(args)

    # PERFORM pattern depends on return type
    if func.ret_type in ("table", "setof"):
        return f"PERFORM count(*) FROM {name}({arg_str});"
    elif func.ret_type == "setof_record":
        if func.out_params:
            return f"PERFORM count(*) FROM {name}({arg_str});"
        elif name in SETOF_RECORD_COLS:
            as_clause = SETOF_RECORD_COLS[name]
            return f"PERFORM count(*) FROM {name}({arg_str}) {as_clause};"
        else:
            return f"PERFORM count(*) FROM {name}({arg_str});"
    elif func.ret_type == "record":
        return f"PERFORM {name}({arg_str});"
    else:
        # scalar or void
        return f"PERFORM {name}({arg_str});"


def generate_single_test_sql(func):
    """Generate SQL for testing one function (to be run in its own session)."""
    perform = make_perform(func)
    name = func.name
    return (
        f"DO $smoke$ BEGIN\n"
        f"    {perform}\n"
        f"    INSERT INTO smoke_results(func_name, status)\n"
        f"        VALUES ('{name}', 'PASS');\n"
        f"EXCEPTION WHEN OTHERS THEN\n"
        f"    INSERT INTO smoke_results(func_name, status, error_msg)\n"
        f"        VALUES ('{name}', 'FAIL', left(SQLERRM, 500));\n"
        f"END $smoke$;\n"
    )


def generate_do_block(func, number, total):
    """Generate a DO block for --generate mode (single-file output)."""
    perform = make_perform(func)
    name = func.name
    return (
        f"\\echo '  [{number}/{total}] {name}'\n"
        f"DO $smoke$ BEGIN\n"
        f"    {perform}\n"
        f"    INSERT INTO smoke_results(func_name, status)\n"
        f"        VALUES ('{name}', 'PASS');\n"
        f"EXCEPTION WHEN OTHERS THEN\n"
        f"    INSERT INTO smoke_results(func_name, status, error_msg)\n"
        f"        VALUES ('{name}', 'FAIL', left(SQLERRM, 500));\n"
        f"END $smoke$;\n"
    )


SETUP_SQL = """\
-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Community A: nodes 1-5 (dense)
SELECT pdb_create_node(1, 'person', '{"name":"Alice","age":30}'::jsonb);
SELECT pdb_create_node(2, 'person', '{"name":"Bob","age":25}'::jsonb);
SELECT pdb_create_node(3, 'person', '{"name":"Carol","age":35}'::jsonb);
SELECT pdb_create_node(4, 'person', '{"name":"Dave","age":28}'::jsonb);
SELECT pdb_create_node(5, 'person', '{"name":"Eve","age":32}'::jsonb);

-- Community B: nodes 6-10 (dense)
SELECT pdb_create_node(6, 'company', '{"name":"TechCo"}'::jsonb);
SELECT pdb_create_node(7, 'company', '{"name":"DataInc"}'::jsonb);
SELECT pdb_create_node(8, 'company', '{"name":"AILab"}'::jsonb);
SELECT pdb_create_node(9, 'company', '{"name":"NetOrg"}'::jsonb);
SELECT pdb_create_node(10, 'company', '{"name":"CloudSys"}'::jsonb);

-- Isolated node
SELECT pdb_create_node(11, 'system', '{"name":"Isolated"}'::jsonb);

-- Chain nodes (DAG testing)
SELECT pdb_create_node(12, 'process', '{"name":"Step1"}'::jsonb);
SELECT pdb_create_node(13, 'process', '{"name":"Step2"}'::jsonb);
SELECT pdb_create_node(14, 'process', '{"name":"Step3"}'::jsonb);

-- Edges: Community A (dense)
SELECT pdb_create_edge(1, 2, 'knows', '{"weight":1.0}'::jsonb);
SELECT pdb_create_edge(1, 3, 'knows', '{"weight":0.8}'::jsonb);
SELECT pdb_create_edge(1, 4, 'knows', '{"weight":0.6}'::jsonb);
SELECT pdb_create_edge(1, 5, 'knows', '{"weight":0.5}'::jsonb);
SELECT pdb_create_edge(2, 3, 'knows', '{"weight":0.9}'::jsonb);
SELECT pdb_create_edge(2, 4, 'knows', '{"weight":0.7}'::jsonb);
SELECT pdb_create_edge(3, 4, 'knows', '{"weight":0.5}'::jsonb);
SELECT pdb_create_edge(3, 5, 'knows', '{"weight":0.4}'::jsonb);
SELECT pdb_create_edge(4, 5, 'knows', '{"weight":0.3}'::jsonb);

-- Edges: Community B (dense)
SELECT pdb_create_edge(6, 7, 'partner', '{"weight":1.0}'::jsonb);
SELECT pdb_create_edge(6, 8, 'partner', '{"weight":0.9}'::jsonb);
SELECT pdb_create_edge(6, 10, 'partner', '{"weight":0.3}'::jsonb);
SELECT pdb_create_edge(7, 8, 'partner', '{"weight":0.8}'::jsonb);
SELECT pdb_create_edge(7, 9, 'partner', '{"weight":0.7}'::jsonb);
SELECT pdb_create_edge(8, 9, 'partner', '{"weight":0.6}'::jsonb);
SELECT pdb_create_edge(8, 10, 'partner', '{"weight":0.5}'::jsonb);
SELECT pdb_create_edge(9, 10, 'partner', '{"weight":0.4}'::jsonb);

-- Bridge between communities
SELECT pdb_create_edge(5, 6, 'bridge', '{"weight":0.2}'::jsonb);

-- Bidirectional edge
SELECT pdb_create_edge(2, 1, 'knows', '{"weight":1.0}'::jsonb);

-- Self-loop
SELECT pdb_create_edge(1, 1, 'self', '{"weight":0.1}'::jsonb);

-- Chain (DAG)
SELECT pdb_create_edge(12, 13, 'follows', '{"weight":1.0}'::jsonb);
SELECT pdb_create_edge(13, 14, 'follows', '{"weight":1.0}'::jsonb);
"""


SUMMARY_SQL = r"""
\echo ''
\echo '==========================================='
\echo '       PLEXARIDB SMOKE TEST RESULTS'
\echo '==========================================='
\echo ''

SELECT
    count(*)                                      AS total,
    count(*) FILTER (WHERE status = 'PASS')       AS passed,
    count(*) FILTER (WHERE status = 'FAIL')       AS failed,
    count(*) FILTER (WHERE status = 'CRASH')      AS crashed,
    round(100.0 * count(*) FILTER (WHERE status = 'PASS')
          / GREATEST(count(*), 1), 1)             AS pass_pct
FROM smoke_results;

\echo ''
\echo 'Failures and crashes:'
\echo ''

SELECT func_name, status, left(error_msg, 80) AS error
FROM smoke_results
WHERE status != 'PASS'
ORDER BY func_name;

\echo ''

-- Machine-readable marker
SELECT 'SMOKE_FAILURES=' || count(*) FILTER (WHERE status != 'PASS')
FROM smoke_results;

-- Cleanup smoke test artifacts
DELETE FROM pdb_nodes WHERE node_id = 9999;
"""


def generate_full_sql(functions):
    """Assemble single-file SQL for --generate mode."""
    total = len(functions)
    parts = []

    parts.append(f"-- PlexariDB Smoke Test (auto-generated)")
    parts.append(f"-- Testing {total} exported functions")
    parts.append(f"-- Generated by test/smoke_test.py\n")
    parts.append(r"\pset pager off")
    parts.append("")

    parts.append("CREATE TABLE IF NOT EXISTS smoke_results(")
    parts.append("    id SERIAL, func_name TEXT, status TEXT, error_msg TEXT);")
    parts.append("TRUNCATE smoke_results;")
    parts.append("")

    parts.append(r"\o /dev/null")
    parts.append(SETUP_SQL)
    parts.append(r"\o")
    parts.append("")

    parts.append(rf"\echo 'Running smoke tests for {total} functions...'")
    parts.append(r"\echo ''")
    parts.append("")

    regular = [f for f in functions if f.name not in GENERATORS]
    generators = [f for f in functions if f.name in GENERATORS]

    num = 0
    for func in regular:
        num += 1
        parts.append(generate_do_block(func, num, total))

    if generators:
        parts.append(r"\echo ''")
        parts.append(r"\echo 'Testing graph generators (modify graph data)...'")
        for func in generators:
            num += 1
            parts.append(generate_do_block(func, num, total))

    parts.append(SUMMARY_SQL)
    return "\n".join(parts)

# ---------------------------------------------------------------------------
# Crash-resilient runner
# ---------------------------------------------------------------------------

# The dev container, as every runner names it.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
CONTAINER = pdb_env.container()

PSQL_CMD = [
    "docker", "exec", "-i", CONTAINER,
    "gosu", "postgres", "psql", "-d", "plexaridb", "-X", "-q", "-t", "-A",
]

PSQL_INTERACTIVE = [
    "docker", "exec", "-i", CONTAINER,
    "gosu", "postgres", "psql", "-d", "plexaridb", "-X",
]


def run_sql(sql, timeout=60):
    """Run SQL via psql and return (stdout, stderr, returncode)."""
    proc = subprocess.run(
        PSQL_CMD,
        input=sql, capture_output=True, text=True, timeout=timeout,
    )
    return proc.stdout.strip(), proc.stderr, proc.returncode


def run_sql_display(sql, timeout=60):
    """Run SQL via psql with formatted output (for summary display)."""
    proc = subprocess.run(
        PSQL_INTERACTIVE,
        input=sql, capture_output=True, text=True, timeout=timeout,
    )
    return proc.stdout, proc.stderr, proc.returncode


def wait_for_postgres(max_wait=30):
    """Wait for PostgreSQL to be ready after a potential crash recovery."""
    for i in range(max_wait):
        try:
            out, _, rc = run_sql("SELECT 1;", timeout=5)
            if rc == 0 and "1" in out:
                return True
        except (subprocess.TimeoutExpired, Exception):
            pass
        time.sleep(1)
    return False


def recover_postgres():
    """Try hard to bring PostgreSQL back: wait, then docker restart if needed."""
    # First try: wait for auto-recovery (PostgreSQL restarts itself)
    if wait_for_postgres(max_wait=15):
        return True

    # Second try: restart the Docker container
    print(" restarting container...", end="", flush=True)
    subprocess.run(
        ["docker", "restart", CONTAINER],
        capture_output=True, timeout=30,
    )
    time.sleep(5)

    # Wait for PostgreSQL to come up after container restart
    if wait_for_postgres(max_wait=30):
        # The extension survives the restart; make sure it is there (it is
        # never dropped outside a TAP cluster).
        try:
            run_sql(
                "CREATE EXTENSION IF NOT EXISTS plexaridb;",
                timeout=15,
            )
        except Exception:
            pass
        return True

    return False


def run_crash_resilient(functions):
    """Test each function in its own psql session. Survives segfaults."""

    total = len(functions)

    # Create persistent results table and set up test graph
    print("Setting up results table and test graph...", flush=True)
    setup_sql = (
        "CREATE TABLE IF NOT EXISTS smoke_results(\n"
        "    id SERIAL, func_name TEXT, status TEXT, error_msg TEXT);\n"
        "TRUNCATE smoke_results;\n"
        + SETUP_SQL
    )
    _, stderr, rc = run_sql(setup_sql, timeout=30)
    if rc != 0:
        print(f"Setup failed: {stderr}", file=sys.stderr)
        return -1

    print(f"Running smoke tests for {total} functions...\n", flush=True)

    regular = [f for f in functions if f.name not in GENERATORS]
    generators = [f for f in functions if f.name in GENERATORS]
    ordered = regular + generators

    passed = 0
    failed = 0
    crashed = 0

    for i, func in enumerate(ordered, 1):
        name = func.name
        is_generator = name in GENERATORS
        label = f"  [{i}/{total}] {name}"

        test_sql = generate_single_test_sql(func)

        try:
            out, stderr_out, rc = run_sql(test_sql, timeout=PER_FUNC_TIMEOUT)

            if rc == 0:
                # Check if the result was recorded
                check_out, _, _ = run_sql(
                    f"SELECT status FROM smoke_results "
                    f"WHERE func_name = '{name}' ORDER BY id DESC LIMIT 1;",
                    timeout=5,
                )
                status = check_out.strip()
                if status == "PASS":
                    passed += 1
                    print(f"{label} ... PASS", flush=True)
                elif status == "FAIL":
                    # Get error message
                    err_out, _, _ = run_sql(
                        f"SELECT left(error_msg, 80) FROM smoke_results "
                        f"WHERE func_name = '{name}' ORDER BY id DESC LIMIT 1;",
                        timeout=5,
                    )
                    err_msg = err_out.strip()
                    # Check if this is an expected error
                    if name in EXPECTED_ERRORS and EXPECTED_ERRORS[name] in err_msg:
                        passed += 1
                        # Update status in results table
                        run_sql(
                            f"UPDATE smoke_results SET status = 'PASS' "
                            f"WHERE func_name = '{name}' AND id = ("
                            f"SELECT max(id) FROM smoke_results WHERE func_name = '{name}');",
                            timeout=5,
                        )
                        print(f"{label} ... PASS (expected: {err_msg})", flush=True)
                    else:
                        failed += 1
                        print(f"{label} ... FAIL: {err_msg}", flush=True)
                else:
                    # No result recorded but psql succeeded -- unexpected
                    failed += 1
                    print(f"{label} ... FAIL (no result recorded)", flush=True)
                    run_sql(
                        f"INSERT INTO smoke_results(func_name, status, error_msg) "
                        f"VALUES ('{name}', 'FAIL', 'No result recorded');",
                        timeout=5,
                    )
            else:
                # psql returned non-zero -- likely server crash
                crashed += 1
                print(f"{label} ... CRASH (server connection lost)", flush=True)

                # Record the crash and recover
                print("    Waiting for PostgreSQL to recover...", end="", flush=True)
                if recover_postgres():
                    print(" OK")
                    # make sure the results table exists before recording the crash
                    run_sql(
                        "CREATE TABLE IF NOT EXISTS smoke_results(\n"
                        "    id SERIAL, func_name TEXT, status TEXT, error_msg TEXT);",
                        timeout=5,
                    )
                    run_sql(
                        f"INSERT INTO smoke_results(func_name, status, error_msg) "
                        f"VALUES ('{name}', 'CRASH', 'Server crashed (segfault)');",
                        timeout=5,
                    )
                    # Restore test data if lost
                    if not is_generator:
                        check, _, _ = run_sql(
                            "SELECT count(*) FROM pdb_nodes;", timeout=5
                        )
                        if check.strip() == "0" or not check.strip():
                            print("    Restoring test graph...")
                            run_sql(SETUP_SQL, timeout=30)
                else:
                    print(" FAILED - PostgreSQL did not recover!")
                    print("    Remaining tests will be skipped.", file=sys.stderr)
                    break

        except subprocess.TimeoutExpired:
            failed += 1
            print(f"{label} ... TIMEOUT ({PER_FUNC_TIMEOUT}s)", flush=True)
            # Kill any stuck psql/backend processes
            subprocess.run(
                ["docker", "exec", CONTAINER, "bash", "-c",
                 "kill $(pgrep -f '[p]ostgres.*plexaridb' | head -1) 2>/dev/null || true"],
                capture_output=True, timeout=5,
            )
            time.sleep(2)
            # Ensure postgres is still up after killing stuck backend
            if not wait_for_postgres(max_wait=10):
                recover_postgres()
                run_sql(
                    "CREATE TABLE IF NOT EXISTS smoke_results(\n"
                    "    id SERIAL, func_name TEXT, status TEXT, error_msg TEXT);",
                    timeout=5,
                )
            run_sql(
                f"INSERT INTO smoke_results(func_name, status, error_msg) "
                f"VALUES ('{name}', 'FAIL', 'Timeout after {PER_FUNC_TIMEOUT}s');",
                timeout=5,
            )
        except Exception as e:
            failed += 1
            print(f"{label} ... ERROR: {e}", flush=True)

    # Print summary from the persistent table
    print()
    summary_sql = SUMMARY_SQL
    out, stderr_out, rc = run_sql_display(summary_sql, timeout=30)
    if out:
        # Filter noise
        for line in out.splitlines():
            s = line.strip()
            if s in ("DO", "DELETE 0", "DELETE 1", ""):
                continue
            print(line)

    # Clean up the persistent table
    run_sql("DROP TABLE IF EXISTS smoke_results;", timeout=5)

    total_issues = failed + crashed
    return total_issues


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(
        description="PlexariDB Smoke Test - exercises every exported function"
    )
    parser.add_argument(
        "--generate", action="store_true",
        help="Output generated SQL to stdout (don't execute)",
    )
    parser.add_argument(
        "--sql-file", default=None,
        help="Path to plexaridb--0.1.0.sql (auto-detected if omitted)",
    )
    args = parser.parse_args()

    # Parse extension SQL
    sql_file = args.sql_file or find_sql_file()
    with open(sql_file) as f:
        sql_text = f.read()

    functions = parse_functions(sql_text)
    print(f"Parsed {len(functions)} functions from {os.path.basename(sql_file)}",
          file=sys.stderr)

    if args.generate:
        test_sql = generate_full_sql(functions)
        print(test_sql)
        sys.exit(0)

    # Run crash-resilient test
    issues = run_crash_resilient(functions)

    if issues == 0:
        print("\nAll functions passed!", file=sys.stderr)
        sys.exit(0)
    elif issues > 0:
        print(f"\n{issues} function(s) had issues.", file=sys.stderr)
        sys.exit(1)
    else:
        print("\nCould not determine test results.", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
