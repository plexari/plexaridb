# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""The contributor tools in tools/ do what their headers say.

No database: each tool's function is called on text, or its main() on
arguments, with the engines it would reach replaced.
"""

import os
import sys

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import add_search_path  # noqa: E402
import check_sql_duplicates  # noqa: E402
import cypher_differential  # noqa: E402


# add_search_path rewrites only statements that are CREATE FUNCTION.

FUNC = """CREATE FUNCTION f() RETURNS int
LANGUAGE sql
AS $$ SELECT 1 $$;"""


def test_create_function_gets_search_path():
    out = add_search_path.transform_create_function(FUNC)
    assert out is not None and "SET search_path" in out


def test_create_function_after_a_comment_gets_search_path():
    out = add_search_path.transform_create_function("-- the helper\n" + FUNC)
    assert out is not None and "SET search_path" in out


@pytest.mark.parametrize("stmt", [
    "-- replaces the old CREATE FUNCTION helper\n"
    "CREATE TABLE t AS SELECT 1 AS x;",
    "DO $$ BEGIN EXECUTE 'CREATE FUNCTION g() RETURNS int AS ''SELECT 1'' "
    "LANGUAGE sql'; END $$;",
    "/* CREATE FUNCTION */ CREATE VIEW v AS SELECT 1;",
])
def test_other_statements_are_left_alone(stmt):
    assert add_search_path.transform_create_function(stmt) is None


# check_sql_duplicates reads a multi-word type of an unnamed parameter whole.

@pytest.mark.parametrize("args, sig", [
    ("double precision", ("DOUBLE PRECISION",)),
    ("x double precision", ("DOUBLE PRECISION",)),
    ("timestamp with time zone, text", ("TIMESTAMP WITH TIME ZONE", "TEXT")),
    ("character varying", ("VARCHAR",)),
    ("float8", ("DOUBLE PRECISION",)),
])
def test_parameter_types(args, sig):
    stmt = f"CREATE FUNCTION f({args}) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;"
    assert check_sql_duplicates.parse_function_signature(stmt)[1] == sig


def test_double_precision_is_not_another_precision_type():
    a = check_sql_duplicates.parse_function_signature(
        "CREATE FUNCTION f(double precision) RETURNS int AS $$ SELECT 1 $$;")
    b = check_sql_duplicates.parse_function_signature(
        "CREATE FUNCTION f(real) RETURNS int AS $$ SELECT 1 $$;")
    assert a != b


# The exit status of tools/cypher_differential.py.

def _run_differential(monkeypatch, argv, plexaridb_rows, neo4j_rows, driver=True):
    monkeypatch.setattr(sys, "argv", ["cypher_differential.py"] + argv)
    monkeypatch.setattr(cypher_differential, "run_plexaridb",
                        lambda *a, **k: {"engine": "plexaridb", "error": None,
                                         "rows": plexaridb_rows})
    monkeypatch.setattr(cypher_differential, "run_neo4j",
                        lambda *a, **k: {"engine": "neo4j", "error": None,
                                         "rows": neo4j_rows})
    if not driver:
        monkeypatch.setitem(sys.modules, "neo4j", None)  # importing neo4j raises ImportError
    else:
        monkeypatch.setitem(sys.modules, "neo4j", type(sys)("neo4j"))
    return cypher_differential.main()


def test_one_mismatching_query_exits_1(monkeypatch, capsys):
    assert _run_differential(monkeypatch, ["--query", "RETURN 1"], [{"a": 1}], [{"a": 2}]) == 1


def test_one_matching_query_exits_0(monkeypatch, capsys):
    assert _run_differential(monkeypatch, ["--query", "RETURN 1"], [{"a": 1}], [{"a": 1}]) == 0


def test_missing_driver_stops_before_any_query(monkeypatch, capsys):
    assert _run_differential(monkeypatch, ["--query", "RETURN 1"], [], [], driver=False) == 2
    captured = capsys.readouterr()
    assert "neo4j driver is not installed" in captured.err
    assert captured.out == ""


def test_plexaridb_only_needs_no_driver(monkeypatch, capsys):
    assert _run_differential(monkeypatch, ["--mode=plexaridb-only", "--query", "RETURN 1"],
                             [{"a": 1}], None, driver=False) == 0
