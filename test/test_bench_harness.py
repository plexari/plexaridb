# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""The benchmark harness fails loud on a broken setup step.

Post-load setup must not run under a bare ``except Exception: pass`` on
either of benchmark.py's setup paths: a store build that fails behind it
leaves the harness reporting the run as set up.  These tests pin the one
tolerable failure class and the abort on everything else.  No database
needed.
"""

import os
import subprocess
import sys

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "bench", "comparisons"))

from benchmark import (  # noqa: E402
    _export_results,
    _post_load_error_is_tolerable,
    _run_post_load_query,
)


class _Runner:
    def __init__(self, exc=None):
        self.exc = exc
        self.calls = []

    def execute_query(self, query, params):
        self.calls.append((query, params))
        if self.exc is not None:
            raise self.exc
        return []


@pytest.mark.parametrize(
    "message",
    [
        'prepared statement "ic6_prepared" already exists',
        'relation "idx_pdb_edges_from_type_covering" already exists',
        'Prepared Statement "x" ALREADY EXISTS',
    ],
)
def test_already_exists_is_the_tolerable_class(message):
    assert _post_load_error_is_tolerable(RuntimeError(message))


@pytest.mark.parametrize(
    "message",
    [
        "graph_store_build: edge array capacity overflow",
        "graph store not loaded — run SELECT pdb_graph_store_build()",
        "canceling statement due to statement timeout",
        "function pdb_prewarm() does not exist",
        "connection already closed",
    ],
)
def test_everything_else_is_not_tolerable(message):
    assert not _post_load_error_is_tolerable(RuntimeError(message))


def test_tolerable_failure_is_skipped():
    runner = _Runner(RuntimeError('prepared statement "ic2_prepared" already exists'))
    _run_post_load_query(runner, "PREPARE ic2_prepared (BIGINT) AS SELECT 1", {})
    assert len(runner.calls) == 1


def test_other_failure_aborts_with_statement_and_error():
    runner = _Runner(RuntimeError("graph_store_build: edge array capacity overflow"))
    with pytest.raises(RuntimeError) as info:
        _run_post_load_query(runner, "SELECT   pdb_graph_store_build()", {})
    text = str(info.value)
    assert "SELECT pdb_graph_store_build()" in text
    assert "capacity overflow" in text
    assert isinstance(info.value.__cause__, RuntimeError)


def test_success_runs_once():
    runner = _Runner()
    _run_post_load_query(runner, "ANALYZE pdb_nodes", {})
    assert runner.calls == [("ANALYZE pdb_nodes", {})]


# ---------------------------------------------------------------------------
# Real-LDBC workload wiring: the seeds and the setup list the runs depend on.
# ---------------------------------------------------------------------------

from workloads.ldbc_snb import LDBCRealSf30, LDBCRealSf100  # noqa: E402


class _Ctx:
    vendor_name = "plexaridb"


def _workload(cls):
    w = cls.__new__(cls)
    w.benchmark_context = _Ctx()
    return w


@pytest.mark.parametrize("cls", [LDBCRealSf30, LDBCRealSf100])
def test_real_ldbc_ic6_uses_its_own_verified_seed(cls):
    """IC6 needs a seed whose friends authored tagged Posts; each scale
    verifies one and overrides _seed_ic6_person_id().  A real-LDBC IC6
    override that calls the shared seed instead measures an empty
    result."""
    w = _workload(cls)
    sql, _ = w.benchmark__interactive__ic6_tag_cooccurrence()
    assert str(cls.SEED_IC6_PERSON_ID) in sql
    assert cls.SEED_IC6_PERSON_ID != cls.SEED_PERSON_ID
    assert str(cls.SEED_PERSON_ID) + "," not in sql


def test_setup_prefers_the_runner_side_channel():
    """A runner may route setup statements differently from measured
    queries (the Bolt runner sends SQL setup over psycopg2)."""
    class R(_Runner):
        def __init__(self):
            super().__init__()
            self.setup_calls = []
        def execute_setup_query(self, query, params):
            self.setup_calls.append(query)
    r = R()
    _run_post_load_query(r, "SELECT 1", {})
    assert r.setup_calls == ["SELECT 1"] and r.calls == []


def test_bolt_pass_creates_the_projection_it_measures():
    class Ctx:
        vendor_name = "plexaridb-bolt"
    w = LDBCRealSf100.__new__(LDBCRealSf100)
    w.benchmark_context = Ctx()
    qs = [q for q, _ in w.post_load_queries()]
    assert any("pdb_projection_create('ldbc_persons_knows'" in q for q in qs)
    assert any(q.startswith("CALL pdb.prewarm()") for q in qs)


def test_bolt_pass_matches_the_native_session_gucs():
    """Bolt cannot SET; every session GUC the native setup sets must be
    applied at the database level, or the two paths measure different
    engines (serial vs 4-worker Leiden, for one)."""
    from runners.plexaridb_bolt import BENCH_DATABASE_GUCS
    gucs = dict(BENCH_DATABASE_GUCS)
    native = [q for q, _ in _workload(LDBCRealSf100).post_load_queries() if q.startswith("SET plexaridb.")]
    for stmt in native:
        name, val = stmt[len("SET "):].split(" = ")
        assert gucs.get(name) == val, f"{name} set natively to {val}, Bolt has {gucs.get(name)}"


def test_skip_load_applies_runner_gucs():
    """--skip-load bypasses initialize(); the runner's database-level GUCs
    must still be applied, or real-scale Bolt runs measure a different
    engine from the native ones."""
    from benchmark import _apply_runner_gucs
    class R:
        applied = 0
        def _apply_bench_gucs(self):
            self.applied += 1
    r = R(); _apply_runner_gucs(r); assert r.applied == 1
    _apply_runner_gucs(object())  # runners without GUCs are fine


def test_kit_sidecar_carries_the_bench_gucs():
    """The kit's sidecar connstr must carry every BENCH_DATABASE_GUCS knob
    as a libpq startup option (pooled backends never see a later ALTER)."""
    from runners.plexaridb_bolt import BENCH_DATABASE_GUCS
    compose = open(os.path.join(ROOT, "bench", "kit", "docker-compose.yml")).read()
    for name, val in BENCH_DATABASE_GUCS:
        assert f"-c {name}={val}" in compose, f"{name}={val} missing from the kit connstr"


def test_real_ldbc_builds_the_store_once():
    """Real data is loaded once and never mutated by the bench; the store
    build is guarded on a loaded, non-stale store, so the iterations of a
    run do not rebuild the store each time."""
    w = _workload(LDBCRealSf100)
    builds = [q for q, _ in w.post_load_queries() if "pdb_graph_store_build()" in q]
    assert len(builds) == 1
    assert "pdb_graph_store_health()" in builds[0]
    assert "NOT h.stale" in builds[0]


# ---------------------------------------------------------------------------
# The real-data workloads: the native path builds the store first and
# registers the columns its queries read.
# ---------------------------------------------------------------------------

def _post_load(cls, vendor):
    class Ctx:
        vendor_name = vendor
    w = cls.__new__(cls)
    w.benchmark_context = Ctx()
    return [q for q, _ in w.post_load_queries()]


@pytest.mark.parametrize("vendor", ["plexaridb", "plexaridb-bolt"])
def test_hot_properties_are_registered_before_the_store_build(vendor):
    """The store captures registered property columns at the build; a
    registration after it is invisible until the next one.  Both setup
    paths register the four the arms read, before the build statement."""
    from workloads.ldbc_snb import HOT_PROPERTY_REGISTRATIONS
    qs = _post_load(LDBCRealSf100, vendor)
    build = next(i for i, q in enumerate(qs) if "pdb_graph_store_build()" in q)
    for stmt in HOT_PROPERTY_REGISTRATIONS:
        assert stmt in qs, f"{stmt} missing on {vendor}"
        assert qs.index(stmt) < build, f"{stmt} registered after the build on {vendor}"
    assert "'creationDate', 'Post'" in " ".join(HOT_PROPERTY_REGISTRATIONS)
    assert "'creationDate', 'Comment'" in " ".join(HOT_PROPERTY_REGISTRATIONS)
    assert "'id', 'Person'" in " ".join(HOT_PROPERTY_REGISTRATIONS)
    assert "'id', 'Forum'" in " ".join(HOT_PROPERTY_REGISTRATIONS)  # two-hop degree key


def test_guarded_build_requires_the_registered_columns():
    """A loaded, non-stale store built before the registrations existed
    lacks the columns; the guard rebuilds it once instead of skipping."""
    w = _workload(LDBCRealSf100)
    build = next(q for q, _ in w.post_load_queries() if "pdb_graph_store_build()" in q)
    assert "pdb_store_hot_prop_report()" in build
    assert "('creationDate', 'Post')" in build and "('id', 'Person')" in build
    # the reference schema's id indexes, registered as value pairs
    regs = [q for q, _ in w.post_load_queries() if "register_node_index" in q]
    for label in ("Person", "Post", "Comment"):
        assert any(f"('{label}', 'id', 'int64')" in q for q in regs), label
    assert "r.clean" in build


@pytest.mark.parametrize(
    "method, primitives, gone",
    [
        ("ic2_recent_messages", ["pdb_csr_topk(", "'creationDate', 20, true"], ["EXECUTE ic2_prepared", "idx_pdb_nodes_msg_creationdate"]),
        ("ic3_friends_in_countries", ["pdb_friends_within(", "pdb_csr_expand(friends.ids, 'IS_LOCATED_IN', 0)", "pdb_csr_expand(cities.ids, 'IS_PART_OF', 0)"], ["JOIN pdb_edges loc", "JOIN pdb_edges part"]),
        ("ic5_forum_activity", ["pdb_csr_expand(friends.ids, 'HAS_MEMBER', 1)", "pdb_csr_degree(forums.ids, 'CONTAINER_OF', 0)", "BETWEEN 300000000000000"], ["JOIN pdb_edges m ON", "JOIN friend_forums ff ON ff.forum_id = c.from_node"]),
        ("ic11_friends_at_company", ["pdb_csr_expand(companies.ids, 'IS_LOCATED_IN', 0)", "pdb_csr_expand(friends.ids, 'WORKS_AT', 0)", "e.edge_id = wk.edge_id"], ["loc.to_node = ANY((", "JOIN pdb_edges w ON w.from_node = f.node_id"]),
        ("ic4_new_topics", ["pdb_csr_expand(friends.ids, 'HAS_CREATOR', 1)", "pdb_csr_expand(dated.in_window, 'HAS_TAG', 0)", "pdb_node_key_text(post, 'creationDate')"], ["JOIN pdb_edges"]),
        ("ic7_recent_likers", ["pdb_csr_expand(msgs.ids, 'LIKES', 1)", "DISTINCT ON (liker)", "e.edge_id = l.edge_id"], ["e.to_node = ANY("]),
        ("ic8_recent_replies", ["pdb_csr_topk(msgs.ids, 'REPLY_OF', 1, 'creationDate', 20, true)", "pdb_csr_expand(t.ids, 'HAS_CREATOR', 0)"], ["JOIN pdb_edges"]),
        # the date bound and the top-20 go into the walk, so there is no
        # per-row key read over every message of the two-hop circle
        ("ic9_recent_messages_fof", ["pdb_friends_within(", "pdb_csr_topk(friends.ids, 'HAS_CREATOR', 1, 'creationDate', 20, true, "], ["JOIN pdb_edges", "pdb_csr_expand(friends.ids, 'HAS_CREATOR', 1)", "pdb_node_key_text(c.from_node"]),
        ("ic10_friend_recommendation", ["pdb_csr_expand(f1.ids, 'KNOWS', 0)", "pdb_csr_expand(sel_ids.ids, 'HAS_CREATOR', 1)", "pdb_csr_expand(post_ids.ids, 'HAS_TAG', 0)", "pdb_csr_expand(sel_ids.ids, 'IS_LOCATED_IN', 0)", "AT TIME ZONE 'UTC'", "score AS MATERIALIZED", "city AS MATERIALIZED"], ["JOIN pdb_edges", "pdb_csr_expand(ARRAY[ps.post]"]),
        ("ic12_expert_search", ["node_labels @> ARRAY['TagClass']", "pdb_csr_expand(classes.ids, 'IS_SUBCLASS_OF', 0)", "pdb_csr_expand(cl.ids, 'HAS_TYPE', 1)", "pdb_csr_expand(cm.ids, 'REPLY_OF', 0)", "pdb_csr_expand(rpa.post_ids, 'HAS_TAG', 0)", "WITH RECURSIVE", "LATERAL"], ["JOIN pdb_edges", "JOIN replies rp", "node_type = 'TagClass'"]),
        ("ic14_trusted_paths", ["pdb_friends_within(", "generate_series(1, 6)", "pdb_csr_expand(g.ids, 'KNOWS', 0)", "pdb_csr_expand(ARRAY[pr.a, pr.b], 'HAS_CREATOR', 1)", "WITH RECURSIVE", "pair_weight AS MATERIALIZED"], ["JOIN pdb_edges"]),
        ("is2_person_recent_messages", ["pdb_csr_topk(ARRAY[", "'HAS_CREATOR', 1, 'creationDate', 10, true", "pdb_csr_expand(ARRAY[ch.cur], 'REPLY_OF', 0)"], ["JOIN pdb_edges"]),
        ("is3_person_friends", ["'KNOWS', 0)", "'KNOWS', 1)", "e.edge_id = k.edge_id"], ["e.from_node ="]),
        ("is7_message_replies", ["'REPLY_OF', 1)", "pdb_csr_expand(rp.ids, 'HAS_CREATOR', 0)", "ra.person = ANY(ak.ids)"], ["JOIN pdb_edges"]),
    ],
)
def test_native_sf100_shapes_lead_with_the_store(method, primitives, gone):
    """Each rewritten native query expands from the CSR and joins heap
    rows for the survivors only."""
    w = _workload(LDBCRealSf100)
    sql, _ = getattr(w, "benchmark__interactive__" + method)()
    for p in primitives:
        assert p in sql, f"{method}: {p} missing"
    for g in gone:
        assert g not in sql, f"{method}: old shape {g} still present"


def test_no_prepared_ic2_remains():
    qs = _post_load(LDBCRealSf100, "plexaridb")
    assert not any("ic2_prepared" in q for q in qs)
    assert any("ic6_prepared" in q for q in qs)


def test_real_ic6_prepared_leads_with_the_store():
    """ic6's prepared statement walks HAS_CREATOR, HAS_TAG and HAS_TAG
    again over the CSR and reads tag names for the survivors only, with
    no join against pdb_edges."""
    from workloads.ldbc_snb import _build_ic6_prepared
    sql, _ = _build_ic6_prepared(True)
    for p in ("pdb_csr_expand(friends.ids, 'HAS_CREATOR', 1)",
              "pdb_csr_expand(fp.ids, 'HAS_TAG', 0)",
              "pdb_csr_expand(pwt.ids, 'HAS_TAG', 0)",
              "GROUP BY other_tag.properties->>'name'"):
        assert p in sql, p
    assert "JOIN pdb_edges" not in sql


def test_store_first_shapes_tolerate_an_empty_anchor_set():
    """A CSR anchor array is NULL when the aggregate sees no rows and
    pdb_csr_expand / pdb_csr_topk refuse NULL; every anchor array is
    COALESCEd to empty so a seed with no friends answers no rows."""
    import re
    from workloads.ldbc_snb import _build_ic6_prepared
    w = _workload(LDBCRealSf100)
    sqls = [getattr(w, "benchmark__interactive__" + m)()[0] for m in
            ("ic2_recent_messages", "ic3_friends_in_countries",
             "ic5_forum_activity", "ic11_friends_at_company",
             "ic4_new_topics", "ic7_recent_likers", "ic8_recent_replies",
             "ic9_recent_messages_fof", "ic10_friend_recommendation",
             "ic12_expert_search", "ic14_trusted_paths",
             "is2_person_recent_messages", "is7_message_replies")]
    sqls.append(_build_ic6_prepared(True)[0])
    for sql in sqls:
        for m in re.finditer(r"array_agg\(", sql):
            assert sql[max(0, m.start() - 9):m.start()] == "COALESCE(", sql[m.start()-40:m.start()+40]


def test_validator_expects_the_workload_person_count():
    """validate_ldbc.py keeps its own expected Person counts; they must
    equal the workload's, or the validator warns 'dataset size mismatch'
    on a matching load."""
    import re
    src = open(os.path.join(ROOT, "bench", "comparisons", "validate_ldbc.py")).read()
    m = re.search(r'"real_sf100":\s*(\d+)', src[src.index('"real_sf10": 65645'):])
    assert int(m.group(1)) == LDBCRealSf100.EXPECTED_PERSONS
    m30 = re.search(r'"real_sf30":\s*(\d+)', src)
    assert int(m30.group(1)) == LDBCRealSf30.EXPECTED_PERSONS


# ---------------------------------------------------------------------------
# Parameter sets: the seeded queries run over Persons drawn from the data
# across the KNOWS-degree distribution, not from one fixed seed.
# ---------------------------------------------------------------------------

import json  # noqa: E402

PARAMS_SF100 = os.path.join(ROOT, "bench", "comparisons", "params", "ldbc_real_sf100.json")


def _real_sf100(monkeypatch, params="default"):
    """An LDBCRealSf100 workload through its constructor, with the parameter
    file resolved the way the bench resolves it."""
    if params == "default":
        monkeypatch.delenv("LDBC_PARAMS", raising=False)
    else:
        monkeypatch.setenv("LDBC_PARAMS", params)
    from workloads.ldbc_snb import LDBCRealSf100 as Cls
    return Cls(_Ctx())


def test_sf100_parameter_file_spans_the_degree_distribution():
    """Ten distinct Persons, degrees non-decreasing with
    the quantile, each with a tag its friends' Posts carry and an IC13
    partner from the same set."""
    doc = json.load(open(PARAMS_SF100))
    sets = doc["sets"]
    assert len(sets) == 10
    ids = [s["person_id"] for s in sets]
    assert len(set(ids)) == 10
    degrees = [s["knows_degree"] for s in sets]
    assert degrees == sorted(degrees) and degrees[0] < degrees[-1]
    assert degrees[0] <= 5 and degrees[-1] >= 300, degrees  # light tail and heavy tail both present
    for s in sets:
        assert s["ic6_tag"] and s["ic6_tag_posts"] > 0
        assert s["ic13_target"] in ids and s["ic13_target"] != s["person_id"]
    assert doc["method"] and doc["generated"]


def test_generator_steps_past_tagless_persons_and_pairs_across():
    """The pick is deterministic: rank by (degree, id), take the quantile
    rank, step up by degree while the Person has no IC6 tag; IC13 pairs
    set i with set i + n/2."""
    from ldbc_params import build
    degrees = {pid: (pid % 50) + 1 for pid in range(1000, 1200)}
    # Degrees cycle 1..50, so the lightest Persons are 1000, 1050, 1100,
    # 1150 (degree 1) in id order; the first two carry no tag.
    tagless = {1000, 1050}

    def tag_for(pid):
        return None if pid in tagless else (f"tag{pid}", pid % 7 + 1)

    doc = build("test", degrees, tag_for, quantiles=(0.0, 0.5, 1.0))
    sets = doc["sets"]
    assert [s["label"] for s in sets] == ["q00", "q50", "q100"]
    assert not tagless & {s["person_id"] for s in sets}
    ranked = sorted(degrees.items(), key=lambda kv: (kv[1], kv[0]))
    assert [pid for pid, _ in ranked[:3]] == [1000, 1050, 1100]
    assert sets[0]["person_id"] == 1100                # ranks 0 and 1 were tagless
    assert sets[2]["person_id"] == ranked[-1][0]
    assert sets[0]["ic13_target"] == sets[1]["person_id"]
    assert sets[1]["ic13_target"] == sets[2]["person_id"]
    assert build("test", degrees, tag_for, quantiles=(0.0, 0.5, 1.0))["sets"] == sets


def test_seeded_queries_run_every_set_on_every_vendor(monkeypatch):
    """With the file present the interactive queries have
    one variant per set on every vendor and the algorithms one; under
    activate() the SQL and both Cypher dialects name the set's Person,
    IC6 the set's tag, IC13 the set's partner; outside it the fixed seed."""
    from workloads.ldbc_snb import LDBCRealSf100 as Cls
    doc = json.load(open(PARAMS_SF100))
    heavy = doc["sets"][-1]
    ws = {}
    for vendor in ("plexaridb", "plexaridb-bolt", "neo4j"):
        ctx = _Ctx(); ctx.vendor_name = vendor
        monkeypatch.delenv("LDBC_PARAMS", raising=False)
        ws[vendor] = Cls(ctx)
    w = ws["plexaridb"]
    assert w.parameter_file and w.parameter_file.endswith("ldbc_real_sf100.json")
    assert len(w.parameter_sets("interactive.ic1_friends_by_name")) == 10
    assert w.parameter_sets("performance.pagerank_social") == [None]
    for vendor, wv in ws.items():
        with wv.activate(heavy):
            for m in ("ic1_friends_by_name", "ic2_recent_messages", "ic3_friends_in_countries",
                      "ic5_forum_activity", "ic11_friends_at_company"):
                q, _ = getattr(wv, "benchmark__interactive__" + m)()
                assert str(heavy["person_id"]) in q, (vendor, m)
                assert str(Cls.SEED_PERSON_ID) + "," not in q and f"{{id: {Cls.SEED_PERSON_ID}}}" not in q
            q, _ = wv.benchmark__interactive__ic6_tag_cooccurrence()
            assert str(heavy["person_id"]) in q and heavy["ic6_tag"] in q, vendor
            assert str(Cls.SEED_IC6_PERSON_ID) not in q
            q, _ = wv.benchmark__interactive__ic13_shortest_path()
            assert str(heavy["person_id"]) in q and str(heavy["ic13_target"]) in q, vendor
            q, _ = wv.benchmark__interactive__ic14_trusted_paths()
            assert str(heavy["person_id"]) in q and str(heavy["ic13_target"]) in q, vendor
            q, _ = wv.benchmark__interactive__ic4_new_topics()
            assert str(heavy["ic4_start_date"]) in q and str(heavy["ic4_end_date"]) in q, vendor
            q, _ = wv.benchmark__interactive__ic9_recent_messages_fof()
            assert str(heavy["ic9_max_date"]) in q, vendor
            q, _ = wv.benchmark__interactive__ic10_friend_recommendation()
            assert str(heavy["person_id"]) in q, vendor
            q, _ = wv.benchmark__interactive__ic12_expert_search()
            assert heavy["ic12_tag_class"] in q, vendor
            for m in ("ic7_recent_likers", "ic8_recent_replies", "is1_person_profile",
                      "is2_person_recent_messages", "is3_person_friends"):
                q, _ = getattr(wv, "benchmark__interactive__" + m)()
                assert str(heavy["person_id"]) in q, (vendor, m)
            for m in ("is4_message_content", "is5_message_creator",
                      "is6_message_forum", "is7_message_replies"):
                q, _ = getattr(wv, "benchmark__interactive__" + m)()
                assert str(heavy["message_id"]) in q, (vendor, m)
                if vendor == "plexaridb":
                    off = Cls.POST_OFF if heavy["message_kind"] == "Post" else Cls.COMMENT_OFF
                    assert str(heavy["message_id"] + off) in q, (vendor, m)
                else:
                    assert f"(m:{heavy['message_kind']} {{id: {heavy['message_id']}}})" in q, (vendor, m)
        q, _ = wv.benchmark__interactive__ic1_friends_by_name()
        assert str(Cls.SEED_PERSON_ID) in q and str(heavy["person_id"]) not in q


def test_no_parameter_file_keeps_the_single_seed(monkeypatch):
    """LDBC_PARAMS=none (or a scale with no file) is the
    single fixed seed on every query."""
    w = _real_sf100(monkeypatch, params="none")
    assert w.parameter_file is None
    assert w.parameter_sets("interactive.ic1_friends_by_name") == [None]
    with w.activate(None):
        q, _ = w.benchmark__interactive__ic6_tag_cooccurrence()
    assert str(w.SEED_IC6_PERSON_ID) in q and w.SEED_TAG_NAME in q


def test_stale_parameter_file_fails_at_load(monkeypatch, tmp_path):
    bad = tmp_path / "p.json"
    bad.write_text(json.dumps({"sets": [{"label": "x", "person_id": 1}]}))
    with pytest.raises(ValueError, match="lacks"):
        _real_sf100(monkeypatch, params=str(bad))


def test_tag_literals_are_quoted_for_both_dialects():
    from workloads.ldbc_snb import _quote_literal
    assert _quote_literal("O'Neill") == "O''Neill"
    assert _quote_literal("Humayun") == "Humayun"


def test_aggregate_keeps_the_single_shape_and_folds_sets():
    """One implicit set is the record every consumer
    already reads; several sets fold to the median over all samples and
    keep each set's samples, median and rows."""
    from benchmark import _aggregate_parameter_runs
    one = _aggregate_parameter_runs([{
        "param_set": None, "query": "Q", "params": {}, "samples_ms": [1, 2, 3, 4, 5],
        "median_ms": 3, "result_count": 7}])
    assert one == {"execution_time_ms": 3, "execution_time_samples_ms": [1, 2, 3, 4, 5],
                   "query_string": "Q", "parameters": {}, "result_count": 7}
    many = _aggregate_parameter_runs([
        {"param_set": {"label": "q05", "person_id": 1, "knows_degree": 3},
         "query": "Q1", "params": {}, "samples_ms": [1, 1, 1, 1, 1], "median_ms": 1, "result_count": 2},
        {"param_set": {"label": "q99", "person_id": 2, "knows_degree": 500},
         "query": "Q2", "params": {}, "samples_ms": [9, 9, 9, 9, 9], "median_ms": 9, "result_count": 20},
    ], parameter_file="/x/params/ldbc_real_sf100.json")
    assert many["execution_time_samples_ms"] == [1] * 5 + [9] * 5
    assert many["execution_time_ms"] == 9  # median of ten samples: the upper middle
    assert many["parameters"] == {"parameter_file": "ldbc_real_sf100.json", "sets": 2}
    assert many["result_count"] == 22
    assert [s["label"] for s in many["parameter_sets"]] == ["q05", "q99"]
    assert many["parameter_sets"][1] == {
        "label": "q99", "person_id": 2, "knows_degree": 500, "samples_ms": [9] * 5,
        "median_ms": 9, "result_count": 20, "query_string": "Q2"}


def test_validator_reports_the_worst_set():
    """A query matches only when every set matches; the
    detail names the sets that did not."""
    from validate_ldbc import _fold
    assert _fold([("q05", "match", "3 rows"), ("q99", "match", "20 rows")]) == ("match", "2 sets")
    st, d = _fold([("q05", "match", "3 rows"), ("q50", "reorder", "same rows"),
                   ("q99", "mismatch", "PG 3 rows, Neo4j 4 rows")])
    assert st == "mismatch" and "q50: reorder" in d and "q99: mismatch" in d and "q05" not in d
    assert _fold([(None, "subset", "PG 2 ⊆ Neo4j 3")]) == ("subset", "PG 2 ⊆ Neo4j 3")


def test_kit_pins_the_neo4j_baseline_by_environment():
    """The kit's Neo4j image is NEO4J_IMAGE with a
    current 5.x LTS default, and every runner records the versions it
    measured for the export."""
    compose = open(os.path.join(ROOT, "bench", "kit", "docker-compose.yml")).read()
    assert 'neo4j:${NEO4J_IMAGE:-5.26-community}' in compose
    assert "neo4j:5.15" not in compose
    from runners.neo4j import Neo4jRunner
    from runners.plexaridb import PlexariDBRunner
    from runners.plexaridb_bolt import PlexariDBBoltRunner
    for cls in (Neo4jRunner, PlexariDBRunner, PlexariDBBoltRunner):
        assert callable(getattr(cls, "engine_info", None)), cls


def test_run_script_summary_has_no_backticks():
    """The comparison summary is a Python heredoc inside run_ldbc.sh; an
    unquoted heredoc hands backticks to the shell as command
    substitution, which would blank what they quote in the summary.
    Python needs none, so the block has none."""
    src = open(os.path.join(ROOT, "bench", "run_ldbc.sh")).read()
    block = src[src.index("python3 - <<PYEOF"):src.index("\nPYEOF")]
    assert "`" not in block


def test_post_load_creates_only_registry_or_declared_indexes():
    """The harness's PlexariDB setup creates no index the engine's
    registry (sql/indexes.toml) does not list, other than the bench
    accelerators BENCH_INDEXES declares with a reason.  A post-load that
    recreates a retired index (the covering pair) has the numbers
    measure indexes the engine does not build."""
    import re
    from workloads.ldbc_snb import BENCH_INDEXES, LDBCRealSf100 as Cls
    registry = set(re.findall(r'^name\s*=\s*"([^"]+)"',
                              open(os.path.join(ROOT, "sql", "indexes.toml")).read(), re.M))
    retired = {"idx_pdb_edges_from_type_covering", "idx_pdb_edges_to_type_covering"}
    assert not retired & registry
    created = set()
    for vendor in ("plexaridb", "plexaridb-bolt"):
        ctx = _Ctx(); ctx.vendor_name = vendor
        for q, _ in Cls(ctx).post_load_queries():
            for m in re.finditer(r"CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF NOT EXISTS\s+)?(\w+)\s+ON\s+pdb_", q, re.I):
                created.add(m.group(1))
    assert created, "the setup creates the bench accelerators"
    assert not created & retired
    assert created <= registry | set(BENCH_INDEXES), created - registry - set(BENCH_INDEXES)
    for name, reason in BENCH_INDEXES.items():
        assert reason.strip()
    # The accelerators are heap indexes: a store-backed pdb_nodes (the node
    # table on the graph access method) refuses every index but its own,
    # and the typed column and the pairs serve those lookups there.  Each
    # accelerator's statement decides on the table's access method.
    ctx = _Ctx(); ctx.vendor_name = "plexaridb"
    for q, _ in Cls(ctx).post_load_queries():
        for name in BENCH_INDEXES:
            if name in q:
                assert "pg_am" in q and "'heap'" in q, name


def test_drift_checker_covers_indexes():
    """The bench schema drift check compares the core
    tables' indexes against the registry, not only functions and the .so."""
    src = open(os.path.join(ROOT, "scripts", "check-bench-schema-drift.sh")).read()
    assert "sql/indexes.toml" in src and "pg_indexes" in src
    for t in ("pdb_edges", "pdb_nodes", "pdb_edge_scope", "pdb_node_graphs"):
        assert t in src


# ---------------------------------------------------------------------------
# The hybrid benchmark reads the store-backed layout: the node table takes
# no added column and no index (it is served by the graph store), so the
# full-text documents come from pdb_node_fulltext and the embeddings from
# pdb_node_embeddings.  A script that names a column pdb_nodes does not
# have, or alters or indexes the table, would fail at the bench's first
# statement.
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("script", [
    "bench/augment_ldbc_hybrid.sh",
    "bench/run_hybrid.sh",
    "bench/load_ldbc.sh",
])
def test_hybrid_bench_scripts_read_the_store_backed_layout(script):
    text = open(os.path.join(ROOT, script)).read()
    assert "content_fts" not in text, f"{script} names pdb_nodes.content_fts, which the node kind does not have"
    for line in text.splitlines():
        if "ALTER TABLE pdb_nodes" in line and "TRIGGER" not in line \
                and "SET ACCESS METHOD heap" not in line \
                and "ADD CONSTRAINT pdb_nodes_pkey" not in line:
            # the loader's heap route moves the table itself, not its columns
            raise AssertionError(f"{script} alters pdb_nodes' columns, which the graph store refuses: {line.strip()}")
    for line in text.splitlines():
        if "CREATE INDEX" in line and "pdb_nodes" in line and "pdb_node_" not in line:
            raise AssertionError(f"{script} indexes pdb_nodes, which the graph store refuses: {line.strip()}")


def test_hybrid_augmenter_embeds_in_resumable_batches():
    """The hash-mode embedding goes in batches taken in node_id order above
    the last id written, each its own statement, so a killed run resumes
    and progress is visible.  A single statement selecting its targets
    with an anti-join against the embeddings would slow with every row
    written, scan the whole node table each run, and could not resume."""
    aug = open(os.path.join(ROOT, "bench", "augment_ldbc_hybrid.sh")).read()
    hash_block = aug[aug.index('if [ "$EMBED_MODE" = "hash" ]'):aug.index("# real mode")]
    assert "EMBED_BATCH" in hash_block and "while :; do" in hash_block
    assert "n.node_id > $LAST_ID" in hash_block, "batches are taken above the last id written"
    assert "NOT EXISTS" not in hash_block, "the anti-join over the embeddings table is gone"
    assert "ON CONFLICT (nid) DO UPDATE" in hash_block, "a re-run over a written range is harmless"
    assert "pdb_vector_index_drop" in hash_block, "the ANN index is dropped before the bulk load"


def test_hybrid_augmenter_real_mode_is_wired_and_guarded():
    """EMBED_MODE=real runs bench/embed_ldbc_content.py, which is in the
    tree, from the bench's own environment, and refuses with the install
    line when that environment is absent."""
    aug = open(os.path.join(ROOT, "bench", "augment_ldbc_hybrid.sh")).read()
    assert os.path.exists(os.path.join(ROOT, "bench", "embed_ldbc_content.py"))
    real = aug[aug.index("# real mode"):]
    assert ".venv-embed/bin/python" in real and "embed_ldbc_content.py" in real
    assert "EMBED_MODE=real needs the bench embedding environment" in real
    assert "pdb_vector_index_drop" in real, "the ANN index is dropped before a real-mode bulk load too"


def test_hybrid_runner_quotes_the_probe_term():
    """The probe term is a lexeme read back from the corpus; it reaches every
    statement as a quoted literal (FTS_LIT, quotes doubled), never spliced
    raw into a string literal."""
    run = open(os.path.join(ROOT, "bench", "run_hybrid.sh")).read()
    assert "FTS_LIT=" in run
    for line in run.splitlines():
        if "'$FTS_TERM'" in line and not line.lstrip().startswith("echo"):
            raise AssertionError(f"the probe term is spliced raw into SQL: {line.strip()}")


def test_hybrid_bench_reads_the_registered_full_text_index():
    run = open(os.path.join(ROOT, "bench", "run_hybrid.sh")).read()
    aug = open(os.path.join(ROOT, "bench", "augment_ldbc_hybrid.sh")).read()
    assert "pdb_fulltext_create_index('nodes', 'content'" in aug
    assert "pdb_node_fulltext" in run and "index_name = 'content'" in run


# ---------------------------------------------------------------------------
# The TCK runner's Neo4j backend: the same scenarios over Bolt,
# for the delta between engines.  Skipped when no throwaway Neo4j is
# reachable (TCK_BOLT_URL / TCK_BOLT_PASSWORD), never pointed at a
# database holding data -- and never while a full run uses the same
# container: Community edition has one database and every scenario
# clears it, so two runners on it read each other's fixtures.
# ---------------------------------------------------------------------------

def test_tck_neo4j_backend_runs_scenarios():
    import importlib.util, sys as _sys
    url = os.environ.get("TCK_BOLT_URL", "bolt://localhost:17687")
    pw = os.environ.get("TCK_BOLT_PASSWORD")
    if not pw:
        pytest.skip("no TCK_BOLT_PASSWORD: no throwaway Neo4j to run against")
    try:
        import neo4j  # noqa: F401
    except ImportError:
        pytest.skip("the neo4j driver is not installed")
    spec = importlib.util.spec_from_file_location("run_tck", os.path.join(ROOT, "tck", "run_tck.py"))
    mod = importlib.util.module_from_spec(spec)
    _sys.modules["run_tck"] = mod   # dataclasses resolve the module by name
    spec.loader.exec_module(mod)
    try:
        ex = mod.Neo4jExecutor(url, os.environ.get("TCK_BOLT_USER", "neo4j"), pw)
    except Exception as e:  # unreachable container
        pytest.skip(f"no Neo4j at {url}: {e}")
    feats = sorted(mod.FEATURES_DIR.rglob("Match1.feature"))
    assert feats, "Match1.feature is in the TCK"
    scenarios = mod.parse_feature_file(feats[0])[:5]
    results = [mod.run_scenario(ex, sc) for sc in scenarios]
    ex.teardown()
    assert results and all(r.status == "pass" for r in results), [(r.scenario.name, r.status, r.detail) for r in results]


def test_parameter_file_carries_the_later_queries_keys():
    """Every set names IC4's window, IC9's bound, IC10's month, IC12's
    tag class and the short reads' message; the loader refuses a file
    without them so a stale file fails at construction."""
    import json
    path = os.path.join(ROOT, "bench", "comparisons", "params", "ldbc_real_sf100.json")
    doc = json.load(open(path))
    for st in doc["sets"]:
        assert st["ic4_start_date"] < st["ic4_end_date"]
        assert st["ic4_end_date"] - st["ic4_start_date"] == 28 * 86_400_000
        assert st["ic9_max_date"] % 86_400_000 == 0
        assert 1 <= st["ic10_month"] <= 12
        assert st["ic12_tag_class"]
        assert st["message_kind"] in ("Post", "Comment")
        assert 0 < st["message_id"] < 100_000_000_000_000


def test_later_queries_send_identical_cypher_to_both_engines():
    """The like-for-like comparison: the Bolt path and Neo4j receive the
    same Cypher text for every one of the fourteen queries added after
    the first ten (IC13's shortest-path call is the one known
    difference among the earlier ten)."""
    ws = {}
    for vendor in ("plexaridb-bolt", "neo4j"):
        ws[vendor] = _workload(LDBCRealSf100)
        ws[vendor].benchmark_context.vendor_name = vendor
    for m in ("ic4_new_topics", "ic7_recent_likers", "ic8_recent_replies",
              "ic9_recent_messages_fof", "ic10_friend_recommendation",
              "ic12_expert_search", "ic14_trusted_paths",
              "is1_person_profile", "is2_person_recent_messages",
              "is3_person_friends", "is4_message_content",
              "is5_message_creator", "is6_message_forum",
              "is7_message_replies"):
        texts = {v: getattr(w, "benchmark__interactive__" + m)()[0] for v, w in ws.items()}
        assert texts["plexaridb-bolt"] == texts["neo4j"], m
        assert "MATCH" in texts["neo4j"], m


def test_ic14_paths_compare_as_a_weighted_multiset():
    """IC14 orders by weight only; equal-weight paths come in either
    order and Neo4j returns floats where PG returns numerics."""
    from decimal import Decimal
    from validate_ldbc import _compare_weighted_paths, _compare_named, _sort_lists
    pg = [([1, 5, 9], Decimal("2.5")), ([1, 6, 9], Decimal("2.5")), ([1, 7, 9], Decimal("1.0"))]
    ne = [([1, 6, 9], 2.5), ([1, 5, 9], 2.5000000001), ([1, 7, 9], 1.0)]
    assert _compare_weighted_paths(pg, ne)[0] == "match"
    assert _compare_weighted_paths(pg, ne[:2])[0] == "mismatch"
    assert _compare_weighted_paths(pg, [([1, 6, 9], 2.5), ([1, 5, 9], 3.0), ([1, 7, 9], 1.0)])[0] == "mismatch"
    assert _compare_weighted_paths([], [])[0] == "match"
    assert _compare_named("interactive.ic14_trusted_paths", pg, ne, True)[0] == "match"
    # IC12's tag list is unordered on both engines
    assert _sort_lists([(1, ["b", "a"])]) == [(1, ("a", "b"))]
    st, _ = _compare_named("interactive.ic12_expert_search",
                           [(1, "A", "B", ["x", "y"], 3)], [(1, "A", "B", ["y", "x"], 3)], True)
    assert st == "match"


def test_loader_loads_edges_through_heap_tables_on_a_store_backed_layout():
    """An edge written through the graph access method probes the delta
    for a duplicate id, and once the delta buffer overflows every
    transaction's first probe reads and sorts the whole journal, which at
    a bulk load's size makes every chunk slow.  The loader switches the two edge tables to heap after its TRUNCATE,
    lets the build read them, and moves them and pdb_nodes back through
    the three migrations that moved them the first time."""
    text = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    trunc = text.index("TRUNCATE pdb_edges_topology")
    switch = text.index("ALTER TABLE pdb_edges_topology SET ACCESS METHOD heap")
    build = text.index("\nif ! build_store; then")
    back = text.index("for m in topology payload nodes")
    assert trunc < switch < build < back, "truncate, switch, build, swap back: in that order"
    assert 'migrate-$m-tam.sh' in text, "the three migrations, in the order they were written for"
    assert '[ "$rc" -eq 2 ]' in text, "a migration's review status (2) is not a failure"
    assert "ALTER TABLE pdb_edge_payload SET ACCESS METHOD heap" in text
    assert "ADD CONSTRAINT pdb_edge_payload_pkey PRIMARY KEY (edge_id)" in text, \
        "the payload migration renames the heap's primary-key constraint"
    assert 'TOPOLOGY_AM" = "pdb_graph_am"' in text, "the switch is for a store-backed layout only"
    assert "MIGRATE_SKIP_BUILD=1" in text, "the loader's own build is the last heap-sourced one"
    # the bundle and the modules are re-applied once, by the last migration;
    # the first two tables are verified after it by their own post scripts
    assert 'MIGRATE_SKIP_REAPPLY=$skip' in text and '[ "$m" = nodes ] && skip=0' in text
    posts = text.index("for m in topology payload; do")
    assert back < posts and "_tam_post.sql" in text[posts:posts + 300], \
        "the deferred tables are verified after the last migration"
    for m in ("topology", "payload"):
        mig = open(os.path.join(ROOT, "scripts", f"migrate-{m}-tam.sh")).read()
        defer = mig.index('MIGRATE_SKIP_REAPPLY:-0}" = "1"')
        assert mig.index("== 2/5 the swap") < defer < mig.index("== 3/5 the extension SQL bundle"), \
            f"migrate-{m}-tam.sh defers only after its swap"
    assert 'STORE_BUILD_FAILED" = "0"' in text, "no swap over a failed build"
    assert "expected none after the TRUNCATE" in text, "the switch checks the heap took no journaled rows"
    # the build reads a store-backed node table's nodes from the store and
    # refuses a heap topology beside it: all three tables go to heap, the
    # nodes then load into pdb_nodes itself, and the node swap comes last
    assert "ALTER TABLE pdb_nodes SET ACCESS METHOD heap" in text
    assert "ADD CONSTRAINT pdb_nodes_pkey PRIMARY KEY (node_id)" in text
    assert switch < text.index("COPY pdb_nodes(node_id"), "the nodes load after the switch"
    assert "DROP TABLE pdb_nodes_heap" in text
    assert text.index('echo "SELECT * FROM pdb_count_store_rebuild();" | $PSQL') > text.index("DROP TABLE pdb_nodes_heap"), \
        "the count store the Cypher planner reads is rebuilt after the swaps (the COPY ran without its triggers)"
    build_stmt = text[text.index("SELECT 'built: ' || pdb_graph_store_build();"):]
    build_stmt = build_stmt[:build_stmt.index("|| return 1")]
    assert "ON_ERROR_STOP=1" in build_stmt, "psql exits 0 on an ERROR without it; the failed-build guard never fired"


def test_bench_skip_queries_leaves_named_queries_out(monkeypatch):
    """BENCH_SKIP_QUERIES names the queries a pass leaves out (the Bolt
    pass, for the queries the engine does not yet answer on that path);
    the campaign script sets it from BOLT_SKIP_QUERIES for that vendor
    only, and the record marks them not run."""
    w = _workload(LDBCRealSf100)
    monkeypatch.delenv("BENCH_SKIP_QUERIES", raising=False)
    full = w.get_benchmark_queries()
    assert "interactive.ic9_recent_messages_fof" in full and "interactive.is4_message_content" in full
    monkeypatch.setenv("BENCH_SKIP_QUERIES", "interactive.ic9_recent_messages_fof, interactive.is4_message_content")
    part = w.get_benchmark_queries()
    assert "interactive.ic9_recent_messages_fof" not in part and "interactive.is4_message_content" not in part
    assert len(part) == len(full) - 2
    sh = open(os.path.join(ROOT, "bench", "run_ldbc.sh")).read()
    assert 'BENCH_SKIP_QUERIES=$BOLT_SKIP_QUERIES' in sh
    assert '"$vendor" = "plexaridb-bolt" ] && [ -n "${BOLT_SKIP_QUERIES:-}" ]' in sh


# ---------------------------------------------------------------------------
# The update streams' decoder and the read-write mode's bookkeeping.
# No database: fixed stream lines against the writes the loader would have
# made, the merge of the two streams, the regime bucketing and the truth
# compare.
# ---------------------------------------------------------------------------
sys.path.insert(0, os.path.join(ROOT, "bench", "snb"))
import updates  # noqa: E402
import readwrite  # noqa: E402

PERSON = ("1347529136708|0|1|35184372567437|Rahul|Singh|female|327715200000|"
          "1347529136708|14.102.14.23|Chrome|291|mr;en|Rahul@zoho.com|1929|"
          "547,2007|548,1999;549,2006\n")
POST_LIKE = "1347528960014|1266467587485|2|167299|4398056077692|1347528960014\n"
COMMENT_LIKE = "1347528960212|1346334830006|3|32985348960013|57174748081531|1347528960212\n"
FORUM = "1347528963327|1288164479161|4|70368771457731|Album 20 of James Nelson|1347528963327|8796093065122|5158\n"
MEMBERSHIP = "1347528960337|1313121577352|5|65970744872038|19791209437214|1347528960337\n"
POST = ("1347528960514|1270530157532|6|70368960969451|photo70368960969451.jpg|1347528960514|"
        "83.166.213.190|Internet Explorer|||0|2199023324196|70368758914768|95|\n")
COMMENT = ("1347528960257|1330201062234|7|70368889851042|1347528960257|31.204.162.218|Chrome|"
           "About Laos|75|26388279198286|56|-1|70368889851035|251;6376\n")
FRIENDSHIP = "1347528962342|1347088196990|8|6597069963950|32985349174688|1347528962342\n"


def _kinds(writes):
    return [(w[0], w[3] if w[0] == "edge" else w[2]) for w in writes]


def test_decode_person_is_the_loader_shape():
    sched, name, w = updates.decode(PERSON)
    assert sched == 1347529136708 and name == "AddPerson"
    node = w[0]
    assert node[:3] == ("node", 35184372567437, "Person")
    # the loader's property set, birthday as the string it ships
    assert node[3] == dict(id=35184372567437, firstName="Rahul", lastName="Singh",
                           gender="female", birthday="327715200000",
                           creationDate=1347529136708, locationIP="14.102.14.23",
                           browserUsed="Chrome")
    assert _kinds(w[1:]) == [("edge", "IS_LOCATED_IN"), ("edge", "HAS_INTEREST"),
                             ("edge", "STUDY_AT"), ("edge", "WORKS_AT"), ("edge", "WORKS_AT")]
    assert w[1][2] == updates.OFFS["Place"] + 291
    assert w[2][2] == updates.OFFS["Tag"] + 1929
    assert w[3][2:] == (updates.OFFS["Org"] + 547, "STUDY_AT", {"classYear": 2007})
    assert w[4][4] == {"workFrom": 1999} and w[5][4] == {"workFrom": 2006}


def test_decode_likes_carry_the_offset_and_the_date():
    _, name, w = updates.decode(POST_LIKE)
    assert name == "AddPostLike"
    assert w == [("edge", 167299, updates.OFFS["Post"] + 4398056077692, "LIKES",
                  {"creationDate": 1347528960014})]
    _, name, w = updates.decode(COMMENT_LIKE)
    assert name == "AddCommentLike"
    assert w[0][2] == updates.OFFS["Comment"] + 57174748081531


def test_decode_forum_moderator_and_membership():
    _, name, w = updates.decode(FORUM)
    assert name == "AddForum"
    assert w[0] == ("node", updates.OFFS["Forum"] + 70368771457731, "Forum",
                    dict(id=70368771457731, title="Album 20 of James Nelson", creationDate=1347528963327))
    assert w[1] == ("edge", updates.OFFS["Forum"] + 70368771457731, 8796093065122, "HAS_MODERATOR", {})
    # a forum's tags are not loaded by the loader, so not here either
    assert len(w) == 2
    _, name, w = updates.decode(MEMBERSHIP)
    assert w == [("edge", updates.OFFS["Forum"] + 65970744872038, 19791209437214,
                  "HAS_MEMBER", {"joinDate": 1347528960337})]


def test_decode_post_photo_and_comment_reply():
    _, name, w = updates.decode(POST)
    assert name == "AddPost"
    props = w[0][3]
    assert props["imageFile"] == "photo70368960969451.jpg" and "content" not in props \
        and "language" not in props and props["length"] == 0
    assert _kinds(w[1:]) == [("edge", "HAS_CREATOR"), ("edge", "CONTAINER_OF"), ("edge", "IS_LOCATED_IN")]
    assert w[2][1] == updates.OFFS["Forum"] + 70368758914768
    _, name, w = updates.decode(COMMENT)
    assert name == "AddComment"
    assert w[0][3]["content"] == "About Laos"
    kinds = _kinds(w[1:])
    assert kinds[:3] == [("edge", "HAS_CREATOR"), ("edge", "IS_LOCATED_IN"), ("edge", "REPLY_OF")]
    # replyOfPost is -1: the reply is to the comment
    assert w[3][2] == updates.OFFS["Comment"] + 70368889851035
    assert [x[2] for x in w[4:]] == [updates.OFFS["Tag"] + 251, updates.OFFS["Tag"] + 6376]


def test_decode_friendship_and_unknown_type():
    _, name, w = updates.decode(FRIENDSHIP)
    assert name == "AddFriendship"
    assert w == [("edge", 6597069963950, 32985349174688, "KNOWS", {"creationDate": 1347528962342})]
    with pytest.raises(ValueError):
        updates.decode("1|0|9|x\n")


def test_merged_events_follow_scheduled_time(tmp_path):
    person = tmp_path / "updateStream_0_0_person.csv"
    forum = tmp_path / "updateStream_0_0_forum.csv"
    person.write_text("5|0|8|1|2|5\n30|0|8|3|4|30\n")
    forum.write_text("10|0|8|5|6|10\n20|0|8|7|8|20\n40|0|8|9|10|40\n")
    order = [int(ln.split("|")[0]) for ln in updates.merged_events(str(person), str(forum))]
    assert order == [5, 10, 20, 30, 40]
    # a missing stream is simply absent
    assert [int(ln.split("|")[0]) for ln in updates.merged_events(str(person), str(tmp_path / "none"))] == [5, 30]


def test_event_sql_is_idempotent_on_nodes_and_plain_on_edges():
    _, _, w = updates.decode(FORUM)
    stmts = updates.event_sql(w)
    # not ON CONFLICT: the nodes table's access method does not arbitrate it
    assert "WHERE NOT EXISTS" in stmts[0][0] and "ON CONFLICT" not in stmts[0][0]
    assert stmts[0][1][:3] == (updates.OFFS["Forum"] + 70368771457731, "Forum", "Forum")
    assert stmts[0][1][-1] == updates.OFFS["Forum"] + 70368771457731
    assert stmts[1][0].startswith("INSERT INTO plexaridb.pdb_edges (from_node, to_node, edge_type, properties)")
    assert stmts[1][1] == (updates.OFFS["Forum"] + 70368771457731, 8796093065122, "HAS_MODERATOR", "{}")


def test_replay_dry_run_tallies_without_a_connection():
    t = updates.replay(None, [PERSON, POST, FRIENDSHIP], dry_run=True)
    assert t["events"] == 3 and t["nodes"] == 2 and t["edges"] == 5 + 3 + 1
    assert t["by_type"] == {"AddPerson": 1, "AddPost": 1, "AddFriendship": 1}
    assert t["errors"] == 0
    t = updates.replay(None, [PERSON, POST, FRIENDSHIP], dry_run=True, count=2)
    assert t["events"] == 2


def test_regime_buckets(monkeypatch):
    # main() reads the cap from the server; here it is set as main() would
    # for a server at the default capacity.
    monkeypatch.setattr(readwrite, "CAP_ENTRIES", [readwrite.ENTRIES_PER_EDGE_OP * 1_000_000])
    cap = readwrite.CAP_ENTRIES[0]
    h = dict(loaded=True, stale=False, dropped_count=0, delta_pending=0)
    assert readwrite.regime(h, True) == "fresh"
    assert readwrite.regime(h, False) == "node_epoch_stale"
    assert readwrite.regime(dict(h, delta_pending=5), True) == "under_cap"
    assert readwrite.regime(dict(h, delta_pending=cap - 1), True) == "under_cap"
    assert readwrite.regime(dict(h, delta_pending=cap), True) == "over_cap"
    assert readwrite.regime(dict(h, delta_pending=5, dropped_count=1), True) == "dropped"
    assert readwrite.regime(dict(h, stale=True), True) == "dropped"
    assert readwrite.regime(dict(h, loaded=False), True) == "unloaded"


def test_regime_refuses_before_the_cap_is_read(monkeypatch):
    monkeypatch.setattr(readwrite, "CAP_ENTRIES", [None])
    h = dict(loaded=True, stale=False, dropped_count=0, delta_pending=5)
    with pytest.raises(RuntimeError):
        readwrite.regime(h, True)


def test_truth_compare_normalises_numbers_only():
    assert readwrite.rows_equal([(1, "2", 3.0)], [("1", 2, 3)])
    assert not readwrite.rows_equal([(1, "a")], [(1, "b")])
    assert not readwrite.rows_equal([(1,)], [(1,), (2,)])


def test_summary_per_query_path_regime():
    samples = [
        dict(query="ic2", path="sql", regime="fresh", latency_ms=8.0, served=True),
        dict(query="ic2", path="sql", regime="fresh", latency_ms=10.0, served=True),
        dict(query="ic2", path="sql", regime="over_cap", latency_ms=400.0, served=False),
        dict(query="ic2", path="sql", regime="over_cap", error="boom"),
        dict(query="ic2", path="bolt", regime="fresh", latency_ms=9.0),
    ]
    s = readwrite.summarize(samples)
    assert s["ic2"]["sql"]["fresh"] == dict(n=2, errors=0, checked=0, mismatches=None,
                                            served=2, p50_ms=9.0, p95_ms=8.0)
    assert s["ic2"]["sql"]["over_cap"]["errors"] == 1 and s["ic2"]["sql"]["over_cap"]["served"] == 0
    assert s["ic2"]["bolt"]["fresh"]["p50_ms"] == 9.0


def test_summary_an_unchecked_bucket_is_not_a_clean_one():
    # no sample's answer was checked: mismatches is null, never 0
    s = readwrite.summarize([dict(query="is1", path="sql", regime="under_cap", latency_ms=1.0)])
    assert s["is1"]["sql"]["under_cap"]["checked"] == 0
    assert s["is1"]["sql"]["under_cap"]["mismatches"] is None
    # checked samples count their mismatches
    s = readwrite.summarize([
        dict(query="is1", path="sql", regime="under_cap", latency_ms=1.0, truth=True),
        dict(query="is1", path="sql", regime="under_cap", latency_ms=2.0, truth=True, mismatch=True),
        dict(query="is1", path="sql", regime="under_cap", latency_ms=3.0)])
    assert s["is1"]["sql"]["under_cap"]["checked"] == 2
    assert s["is1"]["sql"]["under_cap"]["mismatches"] == 1


def test_rw_artifact_folds_runs_and_prints_the_harness_figures(tmp_path):
    import rw_artifact
    run = dict(rate=10, writers=1, offset=0, duration_s=600.0, path="both",
               disclosure="d", params={"personId": 1},
               writer_tallies=[dict(events=100, nodes=5, edges=150, errors=2,
                                    errors_by_state={"23503": 2}, rate_achieved=10.0)],
               health_end={}, mismatches=0, truth_checked=0,
               final_state=dict(rebuild_s=600.0, queries={
                   "ic2": dict(same=True), "ic1": dict(same=None), "ic3": dict(same=False)}),
               samples=[{}] * 3,
               summary={"ic2": {"sql": {"under_cap": dict(n=2, errors=0, mismatches=0, served=2,
                                                          p50_ms=381.2, p95_ms=134.5)},
                                "bolt": {"under_cap": dict(n=2, errors=0, mismatches=0, served=0,
                                                           p50_ms=374.1, p95_ms=90.3)}},
                        "ic1": {"sql": {"under_cap": dict(n=1, errors=1, mismatches=0, served=0,
                                                          p50_ms=None, p95_ms=None)}}})
    p = tmp_path / "r10.json"
    p.write_text(json.dumps(run))
    art = rw_artifact.fold([("r10", str(p))])
    assert art["runs"]["r10"]["samples_n"] == 3
    assert "samples" not in art["runs"]["r10"]
    md = rw_artifact.table(art)
    assert "| ic2_recent_messages" not in md      # the table names the queries as the runs do
    assert "| ic2 | 381.2 (2) |" in md
    assert "| ic1 | timeout x1 |" in md
    assert "| r10 | 600.0 | 1 | 1 | 1 |" in md
    assert "| r10 | 10 | 10.0 | 100 | 5 | 150 | 2" in md


def _rw_run(**kw):
    run = dict(rate=10, writers=1, offset=0, duration_s=600.0, path="both",
               disclosure="d", params={}, writer_tallies=[], health_end={},
               mismatches=0, truth_checked=0,
               final_state=dict(rebuild_s=1.0, queries={"ic2": dict(same=True),
                                                        "ic3": dict(same=True)}),
               samples=[], summary={})
    run.update(kw)
    return run


def test_rw_artifact_splits_an_old_total_into_what_was_checked(tmp_path):
    import rw_artifact
    # a run whose record holds one total, and no sample's answer was checked
    p = tmp_path / "old.json"
    p.write_text(json.dumps(_rw_run(
        summary={"ic2": {"sql": {"under_cap": dict(n=2, errors=0, mismatches=0, served=2,
                                                   p50_ms=5.0, p95_ms=6.0)}}})))
    r = rw_artifact.fold([("r10", str(p))])["runs"]["r10"]
    assert r["sample_mismatches"] is None           # never checked: not 0
    assert r["final_mismatches"] == 0 and r["mismatches"] == 0
    assert r["summary"]["ic2"]["sql"]["under_cap"]["mismatches"] is None
    assert r["read_timeout_s"] is None and r["argv"] is None
    md = rw_artifact.table(rw_artifact.fold([("r10", str(p))]))
    assert "| r10 | 0 | not recorded | 0 | unchecked | 2 | 0 |" in md


def test_rw_artifact_ratio_tables_and_one_median(tmp_path):
    import rw_artifact
    base = tmp_path / "r0.json"
    base.write_text(json.dumps(_rw_run(
        rate=0, final_state=None,
        summary={"ic2": {"sql": {"fresh": dict(n=3, errors=0, mismatches=0, served=3,
                                               p50_ms=10.0, p95_ms=12.0)},
                         "bolt": {"fresh": dict(n=3, errors=0, mismatches=0, served=0,
                                                p50_ms=20.0, p95_ms=22.0)}}})))
    run = tmp_path / "r10.json"
    run.write_text(json.dumps(_rw_run(
        date="2026-01-02", read_timeout_s=60, argv=["--rate", "10"],
        summary={"ic2": {"sql": {"under_cap": dict(n=4, errors=0, mismatches=0, served=4,
                                                   p50_ms=14.0, p95_ms=15.0)},
                         "bolt": {"under_cap": dict(n=4, errors=0, mismatches=0, served=0,
                                                    p50_ms=50.0, p95_ms=55.0)}}},
        samples=[dict(query="ic2", path="sql", latency_ms=v, delta_pending=100)
                 for v in (1.0, 2.0, 3.0, 4.0)])))
    art = rw_artifact.fold([("r0", str(base)), ("r10", str(run))])
    md = rw_artifact.table(art)
    # a re-fold is not a new measurement: the artifact carries its runs' date
    assert art["date"] == "2026-01-02"
    # each path's ratio against the no-writer run's fresh p50
    assert "### SQL path, p50 against r0's fresh p50" in md
    assert "| ic2 | 10.0 | 14.0 (4) | 1.4x |" in md
    assert "| ic2 | 20.0 | 50.0 (4) | 2.5x |" in md
    assert "| widest | |  | 1.4x |" in md and "| widest | |  | 2.5x |" in md
    # the growth table takes the summary's median: an even count averages
    assert art["runs"]["r10"]["growth"]["ic2"]["0"]["p50_ms"] == 2.5
    assert "| r10 | 4 | 60 |" in md


# --- the LDBC registrations: one list, loader and harness -------------------

REGISTRATIONS_SQL = os.path.join(ROOT, "bench", "ldbc_registrations.sql")


def test_ldbc_registrations_are_one_list():
    """The loader and the harness declare the same store columns: the loader
    feeds bench/ldbc_registrations.sql in before its build, in the build's
    own transaction; the harness reads the same file, and neither keeps a
    second copy to drift.
    A column the harness registers and the loader does not is missing from
    the loaded graph's store until another build captures it."""
    from workloads.ldbc_snb import HOT_PROPERTY_REGISTRATIONS, REQUIRED_HOT_COLUMNS
    stmts = [l.split("--", 1)[0].strip() for l in open(REGISTRATIONS_SQL)]
    stmts = [s.rstrip(";").strip() for s in stmts if s]
    assert stmts and all(s.startswith("SELECT pdb_store_register_") for s in stmts)
    assert tuple(stmts) == HOT_PROPERTY_REGISTRATIONS
    joined = " ".join(stmts)
    for key, label in REQUIRED_HOT_COLUMNS:
        assert f"('{key}', '{label}')" in joined, (key, label)
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    harness = open(os.path.join(ROOT, "bench", "comparisons", "workloads", "ldbc_snb.py")).read()
    assert "pdb_store_register" not in loader, "the loader declares a registration outside the list"
    assert "pdb_store_register" not in harness, "the harness declares a registration outside the list"
    cat, call, commit = 'cat "$REGISTRATIONS"', "pdb_graph_store_build()", 'echo "COMMIT;"'
    assert loader.count(cat) == 1
    at = loader.index(cat)
    assert loader.index('REGISTRATIONS="$(cd') < at < loader.index(call, at) < loader.index(commit, at), \
        "registered in the build's own transaction, before it"


@pytest.mark.parametrize("builds,error,status,tries", [
    ("true", "", 0, 1),
    ("false true", "", 0, 2),           # another build was running once
    ("false false false", "", 1, 3),    # never this loader's own build
    ("true", "1", 1, 1),                # the build raises
])
def test_loader_retries_until_its_own_build_ran(tmp_path, builds, error, status, tries):
    """The loader's build step, run against a stand-in for psql that answers
    each build in turn: a build that another one made skip is no build."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    body = loader[loader.index("build_store() {"):]
    body = body[:body.index("\n}\n") + 3]
    count = tmp_path / "builds"
    count.write_text("0")
    psql = tmp_path / "psql.sh"
    psql.write_text("""cat > /dev/null; n=$(($(cat "$COUNT") + 1)); echo $n > "$COUNT"
[ -z "$ERROR" ] || exit 3
shift $#; set -- $BUILDS; shift $((n - 1)); echo "built: $1"
""")
    script = tmp_path / "run.sh"
    script.write_text("sleep() { :; }\n" + body + "build_store\n")
    done = subprocess.run(["bash", str(script)], capture_output=True, text=True, env=dict(
        os.environ, PSQL=f"bash {psql}", COUNT=str(count), BUILDS=builds, ERROR=error,
        REGISTRATIONS="/dev/null", LDBC_BUILD_TRIES="3"))
    assert (done.returncode, count.read_text().strip()) == (status, str(tries)), done.stdout + done.stderr


@pytest.mark.parametrize("refused", ["", "1"])
def test_loader_stops_when_the_tables_cannot_be_emptied(tmp_path, refused):
    """The step that empties the graph's tables, run with a psql that refuses
    the TRUNCATE.  Going on would convert tables that still hold a graph.  As
    the real one, this psql reports the error only with ON_ERROR_STOP."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    step = loader[loader.index('echo "Preparing database..."'):loader.index("\nEDGES_ON_HEAP=0")]
    (tmp_path / "psql.sh").write_text(
        'if grep -q "^TRUNCATE" && [ -n "$REFUSED" ]; then case "$*" in *ON_ERROR_STOP=1*) exit 3;; esac; fi\n')
    done = subprocess.run(["bash", "-c", "set -e\n" + step + "\necho converting"], capture_output=True, text=True,
                          env=dict(os.environ, PSQL=f"bash {tmp_path}/psql.sh", REFUSED=refused))
    assert (done.returncode != 0, "converting" in done.stdout) == (bool(refused), not refused), done.stdout + done.stderr


def _loader_function(text, name):
    body = text[text.index(name + "() {"):]
    return body[:body.index("\n}\n") + 3]


@pytest.mark.parametrize("parallel", ["1", "2"])
@pytest.mark.parametrize("stage", ["_nodes_stream", "_edges_stream"])
def test_loader_stops_when_a_copy_failed(tmp_path, stage, parallel):
    """The loader's two COPY stages, run with a psql that fails on the second
    file and one that does not fail.  With LDBC_PARALLEL a stage runs in the
    background, where set -e does not see it fail: the barrier does."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    setup = loader[loader.index('PAR="${LDBC_PARALLEL:-1}"'):loader.index("# A row cap (0 = all)")]
    for n in (1, 2, 3):
        (tmp_path / f"f{n}").write_text(f"a|b\n{n}|{n}\n")
    psql = tmp_path / "psql.sh"
    psql.write_text('if grep -q "^2" && [ -n "$FAIL" ]; then exit 3; fi\n')
    call = {"_nodes_stream": """run_stage _nodes_stream "$D/f$n" 0 T '{ print $1 }'""",
            "_edges_stream": """run_stage _edges_stream "$D/f$n" $n 0 0 T '{ print eid "\\t" $1 "\\t" $2 "\\t" t "\\t{}" }' 7"""}[stage]
    script = tmp_path / "run.sh"
    script.write_text("set -e\nAWK_JESC=\nphase_end() { :; }\n" + setup + _loader_function(loader, stage)
                      + f"for n in 1 2 3; do {call}; done\nstage_barrier\necho loaded\n")
    for fail in ("", "1"):
        done = subprocess.run(["bash", str(script)], capture_output=True, text=True, env=dict(
            os.environ, D=str(tmp_path), PSQL=f"bash {psql}", FAIL=fail, LDBC_PARALLEL=parallel,
            TMPDIR=str(tmp_path), PHASE_LOG="/dev/null", EDGES_ON_HEAP="1"))
        assert (done.returncode != 0, "loaded" in done.stdout) == (bool(fail), not fail), done.stdout + done.stderr
        assert ("load into a new database" in done.stderr) == bool(fail), done.stderr
        assert not list(tmp_path.glob("ldbc_payload_*")), "a stage leaves no temporary file"
        assert not list(tmp_path.glob("tmp.*")), "nor does the loader"


@pytest.mark.parametrize("setup,path,props,reason", [
    ("", "pay", "{k: 1}", None),
    ("", "pay", "{}", None),                                                    # no properties at all
    ("", "gone/pay", "{k: 1}", "could not write"),                              # the directory is gone
    ("ulimit -f 1; trap '' XFSZ;", "pay", "{k: 1}", "could not write"),         # the disk fills up
    ("cat() { head -c 700 \"$1\"; return 1; };", "pay", "{k: 1}", "could not read"),
])
def test_loader_commits_no_edges_without_their_properties(tmp_path, setup, path, props, reason):
    """The stage writes the properties to a temporary file while it sends the
    relationships, and sends that file after them.  When either step fails, it
    sends an error and no COMMIT.  A limit on the size of a file stands in for
    a full disk: the rows fit in awk's buffer, so the write fails only when awk
    closes the file.  A chunk without properties never opens that file, and is
    committed."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    (tmp_path / "edges").write_text("a|b\n" + "1|2\n" * 200)
    (tmp_path / "psql.sh").write_text("cat\n")
    (tmp_path / "pay").touch()      # mktemp makes the file
    call = """_edges_stream "$D/edges" 1 0 0 T '{ print eid + NR "\t" $1 "\t" $2 "\t" t "\tPROPS" }' 7""".replace("PROPS", props)
    script = f"mktemp() {{ echo {tmp_path}/{path}; }}\n" + _loader_function(loader, "_edges_stream") + setup + call
    sent = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=30,
                          env=dict(os.environ, D=str(tmp_path), PSQL=f"bash {tmp_path}/psql.sh")).stdout
    assert ("COMMIT;" in sent, "RAISE EXCEPTION" in sent) == (reason is None, reason is not None), sent
    assert reason is None or f"\n\\.\nDO 'BEGIN RAISE EXCEPTION ''{reason}" in sent, sent


@pytest.mark.parametrize("on_heap,says,not_says", [
    ("0", "pdb_count_store_rebuild()", "new database"),
    ("1", "new database", "pdb_count_store_rebuild()"),
])
def test_loader_says_how_to_finish_after_a_failed_build(on_heap, says, not_says):
    """A load through heap tables is not finished by a build: the tables
    would stay heap tables."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    block = loader[loader.index("\nif ! build_store; then"):]
    block = block[:block.index("\nfi\n") + 4]
    done = subprocess.run(["bash", "-c", "set -e\nbuild_store() { return 1; }\n" + block + 'echo "failed=$STORE_BUILD_FAILED"'],
                          capture_output=True, text=True, env=dict(os.environ, EDGES_ON_HEAP=on_heap))
    assert says in done.stdout and not_says not in done.stdout and "failed=1" in done.stdout, done.stdout + done.stderr


@pytest.mark.parametrize("rows,chunk,copies", [
    (7, 3, [3, 3, 1]),    # the last chunk is short
    (6, 3, [3, 3]),       # the file ends with a chunk
    (2, 3, [2]),
    (0, 3, []),
])
def test_loader_splits_a_node_file_into_copies(tmp_path, rows, chunk, copies):
    """Each COPY of a node file holds at most NODE_CHUNK rows, and has its own
    header and terminator; no row is lost or repeated between two of them."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    (tmp_path / "nodes").write_text("id\n" + "".join(f"{n}\n" for n in range(1, rows + 1)))
    script = tmp_path / "run.sh"
    script.write_text("set -e\nAWK_JESC=\n" + _loader_function(loader, "_nodes_stream")
                      + """_nodes_stream "$D/nodes" 100 T '{ print off + $1 }'\n""")
    (tmp_path / "psql.sh").write_text("cat\n")
    sent = subprocess.run(["bash", str(script)], capture_output=True, text=True, check=True, env=dict(
        os.environ, D=str(tmp_path), PSQL=f"bash {tmp_path / 'psql.sh'}", NODE_CHUNK=str(chunk))).stdout
    ids = iter(range(101, 101 + rows))
    assert sent == "".join(
        "COPY pdb_nodes(node_id, node_type, node_labels, properties) FROM STDIN;\n"
        + "".join(f"{next(ids)}\n" for _ in range(size)) + "\\.\n" for size in copies)


@pytest.mark.parametrize("chunk,accepted", [("1", True), ("500000", True), ("0", False), ("-5", False), ("5k", False), ("", True)])
def test_loader_refuses_an_invalid_node_chunk(tmp_path, chunk, accepted):
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    check = loader[loader.index('NODE_CHUNK="${NODE_CHUNK:-500000}"'):loader.index("# A row cap (0 = all)")]
    done = subprocess.run(["bash", "-c", "set -e\n" + check], capture_output=True, text=True,
                          env=dict(os.environ, NODE_CHUNK=chunk))
    assert (done.returncode == 0, "NODE_CHUNK" in done.stderr) == (accepted, not accepted), done.stderr


def test_loader_writes_nodes_to_the_node_table():
    """The WAL carries what is written to pdb_nodes on the graph access method,
    which the loader uses with LDBC_HEAP_LOAD=0: a standby and a restore of an
    older base backup then have the nodes.  They do not after a load on the
    default path, which goes through ordinary tables.  This test reads only
    which table the loader names."""
    loader = open(os.path.join(ROOT, "bench", "load_ldbc.sh")).read()
    assert "COPY pdb_nodes(node_id" in loader and "pdb_nodes_staging" not in loader


def _write_ldbc_fixture(root, sf="tiny"):
    """A tiny LDBC SNB CsvBasic dataset: every file load_ldbc.sh reads,
    every label and every registered property present."""
    base = os.path.join(root, sf, f"social_network-{sf}-CsvBasic-LongDateFormatter")
    d0 = 1300000000000
    files = {
        "static/organisation_0_0.csv": ("id|type|name|url", ["1|company|Acme|u", "2|university|Uni|u"]),
        "static/organisation_isLocatedIn_place_0_0.csv": ("Organisation.id|Place.id", ["1|2", "2|1"]),
        "static/place_0_0.csv": ("id|name|url|type", ["1|Land|u|country", "2|Town|u|city"]),
        "static/place_isPartOf_place_0_0.csv": ("Place.id|Place.id", ["2|1"]),
        "static/tag_0_0.csv": ("id|name|url", ["1|Alpha|u", "2|Beta|u"]),
        "static/tagclass_0_0.csv": ("id|name|url", ["1|Thing|u", "2|Sub|u"]),
        "static/tagclass_isSubclassOf_tagclass_0_0.csv": ("TagClass.id|TagClass.id", ["2|1"]),
        "static/tag_hasType_tagclass_0_0.csv": ("Tag.id|TagClass.id", ["1|2", "2|2"]),
        "dynamic/person_0_0.csv": ("id|firstName|lastName|gender|birthday|creationDate|locationIP|browserUsed",
            [f"{i}|Name{i}|Last{i}|{'female' if i % 2 else 'male'}|1990-01-0{i}|{d0 + i}|1.2.3.{i}|Firefox" for i in range(1, 5)]),
        "dynamic/person_hasInterest_tag_0_0.csv": ("Person.id|Tag.id", ["1|1", "2|2"]),
        "dynamic/person_isLocatedIn_place_0_0.csv": ("Person.id|Place.id", [f"{i}|2" for i in range(1, 5)]),
        "dynamic/person_knows_person_0_0.csv": ("Person.id|Person.id|creationDate", [f"1|2|{d0}", f"2|3|{d0}", f"3|4|{d0}"]),
        "dynamic/person_likes_comment_0_0.csv": ("Person.id|Comment.id|creationDate", [f"1|11|{d0 + 50}"]),
        "dynamic/person_likes_post_0_0.csv": ("Person.id|Post.id|creationDate", [f"2|1|{d0 + 60}"]),
        "dynamic/person_studyAt_organisation_0_0.csv": ("Person.id|Organisation.id|classYear", ["1|2|2010"]),
        "dynamic/person_workAt_organisation_0_0.csv": ("Person.id|Organisation.id|workFrom", ["2|1|2012"]),
        "dynamic/forum_0_0.csv": ("id|title|creationDate", [f"1|Wall|{d0}"]),
        "dynamic/forum_containerOf_post_0_0.csv": ("Forum.id|Post.id", ["1|1", "1|2"]),
        "dynamic/forum_hasMember_person_0_0.csv": ("Forum.id|Person.id|joinDate", [f"1|2|{d0 + 5}", f"1|3|{d0 + 6}"]),
        "dynamic/forum_hasModerator_person_0_0.csv": ("Forum.id|Person.id", ["1|1"]),
        "dynamic/post_0_0.csv": ("id|imageFile|creationDate|locationIP|browserUsed|language|content|length",
            [f"1||{d0 + 10}|1.2.3.4|Firefox|en|hello|5", f"2|photo.jpg|{d0 + 20}|1.2.3.4|Chrome|||0"]),
        "dynamic/post_hasCreator_person_0_0.csv": ("Post.id|Person.id", ["1|1", "2|2"]),
        "dynamic/post_hasTag_tag_0_0.csv": ("Post.id|Tag.id", ["1|1", "2|2"]),
        "dynamic/post_isLocatedIn_place_0_0.csv": ("Post.id|Place.id", ["1|1", "2|1"]),
        "dynamic/comment_0_0.csv": ("id|creationDate|locationIP|browserUsed|content|length",
            [f"11|{d0 + 30}|1.2.3.4|Firefox|yes|3", f"12|{d0 + 40}|1.2.3.4|Firefox|no|2"]),
        "dynamic/comment_hasCreator_person_0_0.csv": ("Comment.id|Person.id", ["11|3", "12|4"]),
        "dynamic/comment_hasTag_tag_0_0.csv": ("Comment.id|Tag.id", ["11|1"]),
        "dynamic/comment_isLocatedIn_place_0_0.csv": ("Comment.id|Place.id", ["11|1", "12|1"]),
        "dynamic/comment_replyOf_comment_0_0.csv": ("Comment.id|Comment.id", ["12|11"]),
        "dynamic/comment_replyOf_post_0_0.csv": ("Comment.id|Post.id", ["11|1"]),
    }
    for rel, (header, rows) in files.items():
        p = os.path.join(base, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(header + "\n" + "".join(r + "\n" for r in rows))
    return base


def _dev_container():
    """The dev container, resolved one way for every runner (tools/pdb_env.py)."""
    sys.path.insert(0, os.path.join(ROOT, "tools"))
    import pdb_env
    return pdb_env.container()


def _dev_psql(db, sql):
    import subprocess
    r = subprocess.run(["docker", "exec", "-i", "-e", "PGOPTIONS=-csearch_path=plexaridb,public",
                        _dev_container(),
                        "psql", "-U", "postgres", "-d", db, "-Atq", "-v", "ON_ERROR_STOP=1", "-c", sql],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def _dev_reachable():
    import shutil
    import subprocess
    if shutil.which("docker") is None:
        return False
    r = subprocess.run(["docker", "exec", _dev_container(),
                        "pg_isready", "-U", "postgres"], capture_output=True)
    return r.returncode == 0


LOADER_TEMPLATE = "ldbc_loader_template"


def _library_id():
    """The installed library's hash, as scripts/ci/library-id.sh gives it."""
    import subprocess
    r = subprocess.run(["docker", "exec", _dev_container(), "sh",
                        "/plexaridb/scripts/ci/library-id.sh"], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def _loader_template():
    """A template of the loader check's own, built now by the regress
    runner from the library installed now, and its stamp compared with
    that library: a template another build made (an earlier install's, or
    one a run of the regress suite left) can lack a table the installed
    library reads, and the load would fail for that, not for the loader."""
    import subprocess
    r = subprocess.run(["bash", os.path.join(ROOT, "test", "run_regress.sh"), "--template-only"],
                       cwd=ROOT, capture_output=True, text=True,
                       env=dict(os.environ, PDB_CONTAINER=_dev_container(),
                                REGRESS_TEMPLATE=LOADER_TEMPLATE))
    assert r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]
    stamp = _dev_psql("postgres", "SELECT coalesce(shobj_description(oid, 'pg_database'), '') "
                                  f"FROM pg_database WHERE datname = '{LOADER_TEMPLATE}'")
    installed = _library_id()
    if stamp != f"plexaridb library {installed}":
        pytest.fail(f"{LOADER_TEMPLATE} was built by another library (stamp {stamp!r}, "
                    f"installed {installed}): rebuild it with "
                    f"REGRESS_TEMPLATE={LOADER_TEMPLATE} ./test/run_regress.sh --template-only")
    return LOADER_TEMPLATE


_EXTENSION_MEMBERS = ("SELECT pg_describe_object(classid, objid, objsubid) FROM pg_depend "
                      "WHERE refclassid = 'pg_extension'::regclass AND deptype = 'e' "
                      "AND refobjid = (SELECT oid FROM pg_extension WHERE extname = 'plexaridb')")


@pytest.mark.parametrize("heap_load", ["0", "1"])
def test_loaded_graph_carries_every_registration_and_needs_no_rebuild(tmp_path, heap_load):
    """A graph loaded by bench/load_ldbc.sh carries every registered column
    and index, clean and online, at the end of the load: the harness's
    guarded build finds nothing missing and does not rebuild.  The load runs
    against a scratch database cloned from a template of its own, built at
    its start from the installed library (_loader_template); the gate
    sets BENCH_LOADER_DB=1, so a missing container fails instead of skipping.
    It runs both ways the loader fills the tables: through the access method,
    and through heap tables it then moves back onto the store, which is the
    loader's default and the path a load of any size takes.  That move drops
    and re-creates objects of the extension's, so the loaded database must
    still hold every object the extension held before it."""
    import subprocess
    if not _dev_reachable():
        if os.environ.get("BENCH_LOADER_DB") == "1":
            pytest.fail("the dev container is not reachable and BENCH_LOADER_DB=1")
        pytest.skip("needs the dev container (BENCH_LOADER_DB=1 makes this a failure)")
    from workloads.ldbc_snb import HOT_PROPERTY_REGISTRATIONS, _guarded_store_build
    db = "ldbc_loader_check"
    template = _loader_template()
    _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db}")
    _dev_psql("postgres", f"CREATE DATABASE {db} TEMPLATE {template}")
    try:
        members_before = set(_dev_psql(db, _EXTENSION_MEMBERS).splitlines())
        _write_ldbc_fixture(str(tmp_path))
        env = dict(os.environ, PDB_CONTAINER=_dev_container(),
                   LDBC_DATA_ROOT=str(tmp_path), PDB_DATABASE=db,
                   LDBC_HEAP_LOAD=heap_load, LDBC_SKIP_INTEGRITY="1",
                   LDBC_PHASE_LOG=str(tmp_path / "phases.tsv"))
        r = subprocess.run(["bash", os.path.join(ROOT, "bench", "load_ldbc.sh"), "tiny"],
                           cwd=ROOT, env=env, capture_output=True, text=True)
        assert r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]
        phases = (tmp_path / "phases.tsv").read_text().split()
        assert phases.count("csr_build") == 1, "the load builds the store from the tables once"
        assert ("swap_back" in phases) == (heap_load == "1"), "the load took the path this case names"
        info = _dev_psql(db, "SELECT pdb_graph_store_info()")
        assert "heap_tids=no" in info, f"the loaded store keeps row locations of tables the load dropped: {info}"
        lost = members_before - set(_dev_psql(db, _EXTENSION_MEMBERS).splitlines())
        assert not lost, f"the load left the extension without: {sorted(lost)}"
        # The label counts are those of the loaded rows, and every type's
        # count is in the table the Cypher planner reads.
        assert _dev_psql(db, "SELECT label || '=' || count FROM pdb_label_counts ORDER BY label").split() == [
            "Comment=2", "Forum=1", "Organisation=2", "Person=4", "Place=2", "Post=2", "Tag=2", "TagClass=2"]
        assert _dev_psql(db, "SELECT count(*) FROM (SELECT edge_type, count(*) FROM pdb_edges GROUP BY 1 "
                             "EXCEPT SELECT edge_type, count FROM pdb_edge_type_counts) d") == "0"
        nodes = set(_dev_psql(db, "SELECT prop_key || '/' || node_type FROM pdb_store_hot_prop_report() "
                                  "WHERE clean AND captured > 0").split())
        edges = set(_dev_psql(db, "SELECT prop_key || '/' || edge_type FROM pdb_store_hot_eprop_report() "
                                  "WHERE clean AND captured = total AND total > 0").split())
        online = set(_dev_psql(db, "SELECT (r->'properties'->>0) || '/' || (r->'labelsOrTypes'->>0) "
                                   "FROM pdb_cypher('SHOW INDEXES') r "
                                   "WHERE r->>'state' = 'ONLINE' AND r->'properties' <> 'null'").split())
        import re
        for stmt in HOT_PROPERTY_REGISTRATIONS:
            args = re.findall(r"'([^']*)'", stmt)
            if "register_hot_edge_property" in stmt:
                assert f"{args[0]}/{args[1]}" in edges, stmt
            elif "register_hot_property" in stmt:
                assert f"{args[0]}/{args[1]}" in nodes, stmt
            elif "register_node_index" in stmt:
                assert f"{args[1]}/{args[0]}" in nodes, stmt
                assert f"{args[1]}/{args[0]}" in online, stmt
            else:
                assert f"{args[1]}/{args[0]}" in nodes, stmt
        # the harness's setup builds only when a registered column is missing
        guard = _guarded_store_build().replace("SELECT pdb_graph_store_build()", "SELECT 1", 1)
        assert _dev_psql(db, guard) == "", "the harness would rebuild a freshly loaded graph"
    finally:
        _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")


def test_drift_check_passes_a_fresh_install():
    """scripts/check-bench-schema-drift.sh finds every function of the tracked
    inventory and of the default modules in a database the installed library
    made, whichever schema holds the function, and does not count an optional
    module the database never loaded."""
    import subprocess
    if not _dev_reachable():
        if os.environ.get("BENCH_LOADER_DB") == "1":
            pytest.fail("the dev container is not reachable and BENCH_LOADER_DB=1")
        pytest.skip("needs the dev container (BENCH_LOADER_DB=1 makes this a failure)")
    db = "ldbc_drift_check"
    template = _loader_template()
    _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db}")
    _dev_psql("postgres", f"CREATE DATABASE {db} TEMPLATE {template}")
    try:
        r = subprocess.run(["bash", os.path.join(ROOT, "scripts", "check-bench-schema-drift.sh"),
                            _dev_container(), db],
                           cwd=ROOT, env=dict(os.environ, PDB_CONTAINER=_dev_container()),
                           capture_output=True, text=True)
        assert "extension bundle matches the tracked inventory" in r.stdout, r.stdout[-2000:]
        assert "module functions present" in r.stdout, r.stdout[-2000:]
    finally:
        _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")


def test_subset_load_completes(tmp_path):
    """LDBC_SUBSET=hybrid loads Persons, the first messages and the edges
    among them, and ends with the tables on the store: every edge it loads
    has both its nodes, so the store and the heap agree on the count."""
    import subprocess
    if not _dev_reachable():
        if os.environ.get("BENCH_LOADER_DB") == "1":
            pytest.fail("the dev container is not reachable and BENCH_LOADER_DB=1")
        pytest.skip("needs the dev container (BENCH_LOADER_DB=1 makes this a failure)")
    db = "ldbc_loader_subset_check"
    template = _loader_template()
    _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db}")
    _dev_psql("postgres", f"CREATE DATABASE {db} TEMPLATE {template}")
    try:
        _write_ldbc_fixture(str(tmp_path))
        env = dict(os.environ, PDB_CONTAINER=_dev_container(),
                   LDBC_DATA_ROOT=str(tmp_path), PDB_DATABASE=db, TMPDIR=str(tmp_path),
                   LDBC_SUBSET="hybrid", MESSAGE_LIMIT="1", LDBC_SKIP_INTEGRITY="1",
                   LDBC_PHASE_LOG=str(tmp_path / "phases.tsv"))
        r = subprocess.run(["bash", os.path.join(ROOT, "bench", "load_ldbc.sh"), "tiny"],
                           cwd=ROOT, env=env, capture_output=True, text=True)
        assert r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]
        assert "swap_back" in (tmp_path / "phases.tsv").read_text().split()
        assert _dev_psql(db, "SELECT count(*) FROM pdb_nodes") == "6"      # 4 Persons, a Post, a Comment
        assert _dev_psql(db, "SELECT count(*) FROM pdb_edges") == "5"      # 3 KNOWS, 2 HAS_CREATOR
    finally:
        _dev_psql("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")


def test_exported_record_names_no_checkout_location(tmp_path):
    """A record written under the repository names its paths from the root."""
    import json
    import types
    out_dir = os.path.join(ROOT, "bench", "comparisons", "results")
    target = os.path.join(out_dir, f"harness_test_{os.getpid()}.json")
    ctx = types.SimpleNamespace(export_results=target, vendor_name="plexaridb")
    os.makedirs(out_dir, exist_ok=True)
    try:
        _export_results(target, "plexaridb", "w/*/*", ctx, [])
        record = json.load(open(target))
    finally:
        if os.path.exists(target):
            os.remove(target)
    recorded = record["metadata"]["benchmark_context"]["export_results"]
    assert recorded == os.path.relpath(target, ROOT)
    assert ROOT not in json.dumps(record)
    assert ctx.export_results == target    # the caller's context is unchanged

    outside = str(tmp_path / "r.json")
    ctx = types.SimpleNamespace(export_results=outside)
    _export_results(outside, "plexaridb", "w/*/*", ctx, [])
    assert json.load(open(outside))["metadata"]["benchmark_context"]["export_results"] == outside


def test_source_digest_follows_content_not_file_times(tmp_path):
    """scripts/source-digest.sh gives one hash for the C sources under src/:
    the same hash when a file is only re-dated, as a fresh checkout re-dates
    every file, and another when a file's content or path changes."""
    import shutil, subprocess
    (tmp_path / "scripts").mkdir()
    (tmp_path / "src" / "engine").mkdir(parents=True)
    script = tmp_path / "scripts" / "source-digest.sh"
    shutil.copy(os.path.join(ROOT, "scripts", "source-digest.sh"), script)
    a = tmp_path / "src" / "engine" / "a.c"
    a.write_text("int a(void) { return 1; }\n")
    (tmp_path / "src" / "a.h").write_text("int a(void);\n")
    inc = tmp_path / "src" / "names.inc"
    inc.write_text("X(a)\n")
    (tmp_path / "src" / "notes.txt").write_text("not a source\n")

    def digest():
        r = subprocess.run(["bash", str(script)], capture_output=True, text=True)
        assert r.returncode == 0 and len(r.stdout.strip()) == 64, r.stdout + r.stderr
        return r.stdout.strip()

    first = digest()
    os.utime(a, (1, 1))
    (tmp_path / "src" / "notes.txt").write_text("still not a source\n")
    assert digest() == first, "a re-dated source or another kind of file changed the hash"
    a.write_text("int a(void) { return 2; }\n")
    edited = digest()
    assert edited != first, "an edited source kept the hash"
    a.rename(tmp_path / "src" / "engine" / "b.c")
    renamed = digest()
    assert renamed != edited, "a renamed source kept the hash"
    inc.write_text("X(a)\nX(b)\n")
    assert digest() != renamed, "an edited include file kept the hash"


def test_bench_image_records_the_sources_the_drift_check_compares():
    """The benchmark image carries the hash of the C sources it was built
    from beside the library, taken before the build writes anything, and the
    drift check compares that record with the tree's hash before it falls
    back to file times."""
    docker = open(os.path.join(ROOT, "docker", "Dockerfile")).read()
    production = docker.split("FROM base AS production", 1)[1].split("\nFROM ", 1)[0]
    record = production.index("scripts/source-digest.sh > /tmp/plexaridb.sources.sha256")
    assert record < production.index("make clean"), "the hash must be taken before the build"
    bench = docker.split("AS bench-runtime", 1)[1].split("\nFROM ", 1)[0]
    assert ("COPY --from=production /tmp/plexaridb.sources.sha256 "
            "/usr/lib/postgresql/16/lib/plexaridb.sources.sha256") in bench
    check = open(os.path.join(ROOT, "scripts", "check-bench-schema-drift.sh")).read()
    assert "plexaridb.sources.sha256" in check and "scripts/source-digest.sh" in check
    assert check.index('if [ -n "$SO_DIGEST" ]') < check.index('elif [ -n "$NEWEST_C" ]')


def test_neo4j_loader_imports_while_the_container_is_stopped(tmp_path):
    """The import runs in a temporary container, with the server's stopped.

    Neo4j is its container's main process: stopping it from the inside ends
    the container, a restart policy starts it again, and the import refuses a
    database that is online.  The database name comes before the input files,
    because neo4j-admin reads a name after them as one more file.  A stand-in
    for docker records the calls, so no container is touched.
    """
    import shutil
    import subprocess

    (tmp_path / "bench").mkdir()
    script = tmp_path / "bench" / "load_ldbc_neo4j.sh"
    shutil.copy(os.path.join(ROOT, "bench", "load_ldbc_neo4j.sh"), script)
    for part in ("dynamic", "static"):
        (tmp_path / "data/ldbc/tiny/social_network-tiny-CsvBasic-LongDateFormatter"
         / part).mkdir(parents=True)
    log = tmp_path / "calls"
    fake = tmp_path / "bin" / "docker"
    fake.parent.mkdir()
    fake.write_text(
        "#!/bin/bash\n"
        f"printf '%s\\n' \"$*\" >> '{log}'\n"
        "case \"$1\" in\n"
        "  ps) echo some-neo4j ;;\n"
        "  inspect) echo neo4j:test-image ;;\n"
        "  run) exit \"${IMPORT_RC:-0}\" ;;\n"
        "esac\n")
    fake.chmod(0o755)

    def load(import_rc):
        log.write_text("")
        env = dict(os.environ, PATH=f"{fake.parent}:{os.environ['PATH']}",
                   NEO4J_CONTAINER="some-neo4j", NEO4J_DATABASE="graphdb",
                   IMPORT_RC=str(import_rc))
        done = subprocess.run(["bash", str(script), "tiny"], env=env,
                              capture_output=True, text=True, timeout=60)
        return done.returncode, log.read_text().splitlines()

    def first(calls, verb):
        return next(i for i, call in enumerate(calls) if call.startswith(verb + " "))

    rc, calls = load(0)
    assert rc == 0
    assert first(calls, "stop") < first(calls, "run") < first(calls, "start")
    imported = calls[first(calls, "run")]
    assert "--volumes-from some-neo4j neo4j:test-image " in imported
    assert " database import full graphdb --" in imported
    assert not any("neo4j stop" in call for call in calls)

    rc, calls = load(1)
    assert rc != 0
    assert calls[-1] == "start some-neo4j"
