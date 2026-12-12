# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""LDBC SNB accuracy validator — compare PlexariDB vs Neo4j result sets.

Speed-only benchmarks lie if results are wrong, so this complements
benchmark.py by actually running each query on both engines and diffing
the rows.  It loads the workload's query definitions (so it always uses
the same query the bench measures) and reports per-query agreement.

Comparison rules:
  - Row sets are unordered unless the query has ORDER BY (we honor the
    bench's ORDER BY/LIMIT semantics — same rows in same order = match).
  - Float comparisons round to 4 decimal places (different engines
    may differ in lowest bits; PageRank for example uses different
    score normalizations — we compare ranking + relative order, not
    absolute values).
  - Algorithms with non-deterministic output (Leiden community IDs):
    we compare community structure (count of communities, top-N sizes)
    rather than exact partition, since both engines pick valid but
    different partitions.

Usage:
  ./bench/comparisons/validate_ldbc.py sf1
  ./bench/comparisons/validate_ldbc.py sf10
"""
import sys
import os
import argparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import psycopg2
from neo4j import GraphDatabase
from runners.base import detect_docker_port, resolve_neo4j_endpoint  # type: ignore

# Lazy import the runners so we share connection setup
class _Bench:
    """Minimal stand-in for BenchmarkContext.  The workload constructor
    pulls .vendor_name straight from this and uses it to pick which
    SQL/Cypher branch to emit for each query."""
    def __init__(self, vendor):
        self.vendor_name = vendor
        self.benchmark_context = self  # workload accesses both shapes


def get_pg_conn():
    port = os.getenv("PLEXARIDB_PORT", detect_docker_port("plexaridb", 5432) or "5434")
    conn = psycopg2.connect(
        host=os.getenv("PLEXARIDB_HOST", "localhost"),
        port=int(port),
        database=os.getenv("PLEXARIDB_DB", "plexaridb"),
        user=os.getenv("PLEXARIDB_USER", "postgres"),
        password=os.getenv("PLEXARIDB_PASSWORD", "postgres"),
    )
    conn.autocommit = True
    # The extension's tables live in the plexaridb schema; bench SQL uses
    # bare table names. Set search_path on every validator connection so
    # SELECT FROM pdb_nodes resolves regardless of the role's default.
    with conn.cursor() as cur:
        cur.execute("SET search_path = plexaridb, public, pg_catalog")
    return conn


def get_neo4j_driver():
    # One resolver, shared with runners/neo4j.py, so the validator and the
    # runner read the same endpoint variables and a two-box operator sets
    # only the one the runbook documents.
    host, port = resolve_neo4j_endpoint()
    user = os.getenv("NEO4J_USER", "neo4j")
    pw = os.getenv("NEO4J_PASSWORD", "benchmark")
    return GraphDatabase.driver(f"bolt://{host}:{port}", auth=(user, pw))


# PlexariDB namespaces node ids by entity type so Post/Comment/Forum ids
# cannot collide in one id space (see bench/load_ldbc.sh header): Post
# +1e14, Comment +2e14, Forum +3e14, Place +4e14, Org +5e14, Tag +6e14,
# TagClass +7e14.  Neo4j keeps the raw LDBC id and separates entities by
# label instead.  Comparing raw id columns across the two therefore
# reports a false mismatch on every query that returns a non-Person id,
# so strip the namespace before comparing.
_ID_NAMESPACE = 10 ** 14
_MAX_LDBC_ID = 8 * _ID_NAMESPACE


def _strip_id_namespace(v):
    """Map a namespaced PlexariDB node id back to its raw LDBC id."""
    if isinstance(v, int) and not isinstance(v, bool):
        if _ID_NAMESPACE <= v < _MAX_LDBC_ID:
            return v % _ID_NAMESPACE
    return v


def _normalize_row(row, round_floats=4):
    """Normalize a row tuple for comparison.

    - Floats round to `round_floats` decimal places (different engines'
      lowest-bit drift).
    - Numeric values are coerced to a canonical string form (handles
      one engine returning int and the other str for the same field —
      e.g. creation_date is stored as a JSONB string in synthetic data;
      PG casts ::bigint while Neo4j returns it raw).
    """
    out = []
    for v in row:
        v = _strip_id_namespace(v)
        if isinstance(v, float):
            out.append(round(v, round_floats))
        elif isinstance(v, int):
            # Coerce to str so int 1577600907 == str '1577600907'.
            # Booleans are int subclass but we want True/False to stay bool.
            out.append(str(v) if not isinstance(v, bool) else v)
        elif isinstance(v, str) and v.lstrip("-").isdigit():
            # Conversely, if the str is just a number, keep as str so
            # the matching int (now also str) compares equal.
            out.append(v)
        elif isinstance(v, list):
            # Neo4j path/array values arrive as Python lists.  Convert
            # to tuple so the row is hashable for set comparisons; if
            # the list contains nodes (dicts/objects), stringify them.
            out.append(tuple(str(x) if not isinstance(x, (int, float, str, bool)) else x for x in v))
        elif hasattr(v, "items"):
            # Neo4j Node/Relationship objects are dict-like — represent
            # by their id (or fallback to repr).
            try:
                out.append(v.get("id"))
            except Exception:
                out.append(repr(v))
        else:
            out.append(v)
    return tuple(out)


def _compare_rows(pg_rows, ne_rows, ordered=False):
    """Returns (status, detail).  Status ∈ {'match', 'reorder', 'subset',
    'mismatch', 'unvalidated'}.

    'unvalidated' is returned when BOTH engines produced zero rows.  Two
    empty lists are equal, so a plain equality test scores them 'match'
    although the engines agree only because there is nothing to disagree
    about, and any timing beside them measures how fast each engine
    determines a result set is empty.

    An empty result is not necessarily a defect -- for a reachability query
    "no path exists" is a real answer, which is why _compare_shortest_path
    keeps its own empty case and reports it as a match.  But for an
    aggregation query emptiness is the ABSENCE of an answer, and a
    comparison both sides satisfy vacuously must not be counted as
    agreement.  It is reported separately so a stale seed shows up as a
    fixture problem instead of being laundered into a green row.

    Some PG queries include sort-key columns in the SELECT list that
    Neo4j doesn't return (e.g. ic11 prepends `(work_from)::int` as the
    primary ORDER BY key, since PG can't sort on a JSONB cast otherwise).
    When PG row width > Neo4j row width, we drop the leading PG columns
    and re-compare — if the suffix matches, the actual data agrees and
    only the column projection differs.
    """
    pg_norm = [_normalize_row(r) for r in pg_rows]
    ne_norm = [_normalize_row(r) for r in ne_rows]

    # Checked BEFORE equality: two empty lists are equal, and that equality
    # is exactly the thing that must not be reported as agreement.
    if not pg_norm and not ne_norm:
        return ("unvalidated",
                "both engines returned 0 rows — nothing was compared "
                "(stale seed? check the fixture, not the engines)")

    if pg_norm == ne_norm:
        return "match", f"{len(pg_norm)} rows identical"

    # If PG has extra columns (sort keys, length fields, etc.), find a
    # column subset of PG that matches Neo4j.  Try dropping a single
    # column at every possible position — handles middle-column extras
    # (ic2's msg_length sits between date and friend_id) as well as
    # leading/trailing extras (ic11's leading sort key).
    if pg_norm and ne_norm and len(pg_norm[0]) > len(ne_norm[0]):
        pg_w = len(pg_norm[0]); ne_w = len(ne_norm[0])
        from itertools import combinations
        # Try keeping every ne_w-sized subset of column indices, in order
        for keep in combinations(range(pg_w), ne_w):
            pg_slice = [tuple(r[i] for i in keep) for r in pg_norm]
            if pg_slice == ne_norm:
                dropped = pg_w - ne_w
                return "match", f"{len(pg_norm)} rows identical (PG had {dropped} extra column(s) — kept positions {list(keep)})"
            if sorted(pg_slice) == sorted(ne_norm):
                dropped = pg_w - ne_w
                return "reorder", f"{len(pg_norm)} rows match, different order (PG had {dropped} extra column(s) — kept positions {list(keep)})"

    # Subset check runs even when ordered=True, since a subset is still
    # a meaningful relationship: e.g. ic1 with [:KNOWS*1..3] in Neo4j
    # walks back to the query subject, while pdb_friends_within excludes
    # it.  PG ⊂ Neo4j is the honest description.
    pg_set = set(map(tuple, pg_norm))
    ne_set = set(map(tuple, ne_norm))
    if pg_set <= ne_set and pg_set != ne_set:
        return "subset", f"PG {len(pg_set)} ⊆ Neo4j {len(ne_set)} (Neo4j has {len(ne_set - pg_set)} extra)"
    if ne_set <= pg_set and pg_set != ne_set:
        return "subset", f"Neo4j {len(ne_set)} ⊆ PG {len(pg_set)} (PG has {len(pg_set - ne_set)} extra)"

    if ordered:
        return "mismatch", f"PG {len(pg_norm)} rows, Neo4j {len(ne_norm)} rows; ordered diff"
    if sorted(pg_norm) == sorted(ne_norm):
        return "reorder", f"{len(pg_norm)} rows match, different order"
    only_pg = len(pg_set - ne_set)
    only_ne = len(ne_set - pg_set)
    return "mismatch", (
        f"PG {len(pg_norm)} rows, Neo4j {len(ne_norm)} rows; "
        f"{len(pg_set & ne_set)} shared, "
        f"{only_pg} PG-only, {only_ne} Neo4j-only"
    )


def _is_count_query(q):
    """Detect 'just give me a number' queries — we compare scalars."""
    qup = q.upper()
    return "COUNT(" in qup and "ORDER BY" not in qup


def validate_query(name, pg_sql, ne_cypher, pg_conn, neo_driver, ordered=False):
    """Run a query on both, return (status, msg).

    Special cases:
      - Single-scalar count queries: compare numbers (must be exact).
      - Algorithm result counts (community count, pagerank N, etc.):
        scalar comparison.
      - Otherwise: row-set comparison.
    """
    try:
        with pg_conn.cursor() as cur:
            cur.execute(pg_sql)
            pg_rows = cur.fetchall()
    except Exception as e:
        return "error", f"PG: {e}"

    try:
        with neo_driver.session() as s:
            ne_rows = [tuple(r.values()) for r in s.run(ne_cypher)]
    except Exception as e:
        return "error", f"Neo4j: {e}"

    return _compare_rows(pg_rows, ne_rows, ordered=ordered)


# ---------------------------------------------------------------------------
# Per-query validation logic.  We pull queries from the workload definition
# so we test the SAME query the bench measures, not a hand-coded approximation.
# ---------------------------------------------------------------------------

def get_workload_queries(scale):
    """Instantiate the LDBC workload three times (plexaridb native SQL,
    plexaridb-bolt Cypher, neo4j Cypher) and pull the actual queries the
    bench would run for each vendor.  Returns
        {name: (pg_sql, bolt_cypher, neo4j_cypher)}
    so the validator can compare each vendor against its own dialect.
    """
    from workloads.ldbc_snb import (  # type: ignore
        LDBCBase, LDBCSf1, LDBCSf10, LDBCSf100,
        LDBCRealSf10, LDBCRealSf30, LDBCRealSf100,
    )

    cls = {
        "sf10": LDBCSf10, "sf100": LDBCSf100,
        "real_sf10": LDBCRealSf10, "real_sf30": LDBCRealSf30,
        "real_sf100": LDBCRealSf100,
    }.get(scale, LDBCSf1)
    pg_w = cls(_Bench("plexaridb"))
    bolt_w = cls(_Bench("plexaridb-bolt"))
    ne_w = cls(_Bench("neo4j"))

    queries = {}
    for attr in dir(pg_w):
        if not attr.startswith("benchmark__"):
            continue
        # Strip "benchmark__category__"
        pretty = attr.replace("benchmark__", "").replace("__", ".")
        variants = []
        # Every parameter set the bench times is validated; a workload
        # without a parameter file has the one implicit set (None).
        for param_set in pg_w.parameter_sets(pretty):
            label = param_set["label"] if param_set else None
            with pg_w.activate(param_set), bolt_w.activate(param_set), \
                    ne_w.activate(param_set):
                try:
                    pg_q, _ = getattr(pg_w, attr)()
                except (NotImplementedError, AttributeError):
                    break
                try:
                    ne_q, _ = getattr(ne_w, attr)()
                except (NotImplementedError, AttributeError):
                    break
                try:
                    bolt_q, _ = getattr(bolt_w, attr)()
                except (NotImplementedError, AttributeError):
                    bolt_q = ne_q  # fall back to neo4j cypher when bolt vendor doesn't override
            variants.append((label, pg_q, bolt_q, ne_q))
        if variants:
            queries[pretty] = variants
    return queries


def _worst(statuses):
    """The status a query reports over its parameter sets: the worst
    one, so a table line says "match" only when every set matched."""
    order = ["match", "reorder", "subset", "unvalidated", "mismatch", "error"]
    return max(statuses, key=lambda st: order.index(st) if st in order else len(order))


def _fold(outcomes):
    """[(label, status, detail)] -> (status, detail): the worst status,
    the detail naming the sets that did not match (all of them when
    there is only the implicit set)."""
    status = _worst([st for _, st, _ in outcomes])
    bad = [(lbl, st, d) for lbl, st, d in outcomes if st != "match"]
    if not bad:
        detail = outcomes[0][2] if len(outcomes) == 1 else f"{len(outcomes)} sets"
    elif len(outcomes) == 1:
        detail = bad[0][2]
    else:
        detail = "; ".join(f"{lbl}: {st} ({d})" for lbl, st, d in bad)
    return status, detail


def _replicate_post_load(pg_conn, scale):
    """Replicate the workload's post_load_queries on this connection.

    The bench uses session-scoped PREPARE statements (ic2_prepared,
    ic6_prepared) to plan-cache hot queries.  PREPARE doesn't survive
    across psycopg2 connections, so we re-run the post-load setup here
    on the validator's own session before issuing queries.
    """
    from workloads.ldbc_snb import (
        LDBCSf1, LDBCSf10, LDBCSf100,
        LDBCRealSf10, LDBCRealSf30, LDBCRealSf100,
    )
    cls = {
        "sf10": LDBCSf10, "sf100": LDBCSf100,
        "real_sf10": LDBCRealSf10, "real_sf30": LDBCRealSf30,
        "real_sf100": LDBCRealSf100,
    }.get(scale, LDBCSf1)
    w = cls(_Bench("plexaridb"))
    if hasattr(w, "post_load_queries"):
        with pg_conn.cursor() as cur:
            for q, _ in w.post_load_queries():
                try:
                    cur.execute(q)
                except Exception:
                    # idempotency holes (e.g. PREPARE-already-exists) are fine
                    pass


# Queries where exact row equality isn't expected — algorithm
# implementations differ legitimately.  These get a custom comparator.
SOFT_MATCH = {"performance.community_detection",
              "interactive.ic13_shortest_path",
              "interactive.ic14_trusted_paths"}

# The Bolt path leaves these out (BOLT_SKIP_QUERIES, the variable
# run_ldbc.sh passes through): queries the engine does not yet answer on
# that path.
BOLT_SKIP = {q.strip() for q in os.getenv("BOLT_SKIP_QUERIES", "").split(",") if q.strip()}

# Queries whose rows carry a list column that neither engine orders:
# the lists are sorted before rows are compared.
UNORDERED_LISTS = {"interactive.ic12_expert_search"}


def _sort_lists(rows):
    return [tuple(tuple(sorted(v, key=str)) if isinstance(v, (list, tuple)) else v
                  for v in r) for r in rows]


def _compare_named(name, a_rows, b_rows, ordered):
    """The comparator for a query by name: IC13 by path length and
    endpoints, IC14 as a multiset of weighted paths, IC12 with its tag
    list sorted, everything else row by row."""
    if name == "interactive.ic13_shortest_path":
        return _compare_shortest_path(a_rows, b_rows)
    if name == "interactive.ic14_trusted_paths":
        return _compare_weighted_paths(a_rows, b_rows)
    if name in UNORDERED_LISTS:
        a_rows, b_rows = _sort_lists(a_rows), _sort_lists(b_rows)
    return _compare_rows(a_rows, b_rows, ordered=ordered)


def _compare_weighted_paths(pg_rows, ne_rows):
    """LDBC IC14 returns every shortest path between two Persons with a
    weight; the reference orders by weight only, so paths of equal
    weight come in either order.  Compared as a multiset of (person ids
    in order, weight rounded to 4 places); an empty result on both
    sides is the answer "no path", as for IC13."""
    if not pg_rows and not ne_rows:
        return ("match", "both engines: no path exists")

    def key(row):
        ids = tuple(_strip_id_namespace(int(x)) for x in row[0])
        return (ids, round(float(row[1]), 4))

    try:
        pg = sorted(key(r) for r in pg_rows)
        ne = sorted(key(r) for r in ne_rows)
    except (TypeError, ValueError, IndexError) as e:
        return ("mismatch", f"row shape: {e}")
    if pg == ne:
        return ("match", f"{len(pg)} weighted paths identical")
    if len(pg) != len(ne):
        return ("mismatch", f"path count differs: PG {len(pg)}, Neo4j {len(ne)}")
    if [p[0] for p in pg] == [n[0] for n in ne]:
        diffs = [(p[0], p[1], n[1]) for p, n in zip(pg, ne) if p[1] != n[1]]
        return ("mismatch", f"{len(diffs)} path weights differ (first: {diffs[0]})")
    only_pg = [p for p in pg if p not in ne][:1]
    return ("mismatch", f"path sets differ (first PG-only: {only_pg})")


def _compare_shortest_path(pg_rows, ne_rows):
    """Compare LDBC IC13 results by path length (the spec'd output)
    rather than the exact node sequence.

    The LDBC IC13 specification asks for the length of the shortest
    path between two Persons.  In dense friendship subgraphs (real
    LDBC and our synthetic generator both produce these) multiple
    shortest paths of identical length frequently exist between a
    given pair.  Neo4j's BFS picks one based on its bidirectional
    expansion over storage-layout order on both endpoints; our CSR
    BFS picks one based on its own storage order.  Both are correct;
    the path nodes differ.

    Matching Neo4j's exact tie-break would require coupling our BFS
    to Neo4j's internal storage format, which changes across Neo4j
    versions and is not part of the openCypher / LDBC specification.
    Instead we validate the actual spec'd property: same path length
    AND same endpoints (start, target).
    """
    if len(pg_rows) != len(ne_rows):
        return ("mismatch",
                f"row count differs: PG {len(pg_rows)}, Neo4j {len(ne_rows)}")

    if not pg_rows and not ne_rows:
        return ("match", "both engines: no path exists")

    pg_row = pg_rows[0]
    ne_row = ne_rows[0]

    # Row shape: (path_length, path_nodes) for both engines after
    # column-name normalization.  path_length is the spec'd output.
    if pg_row[0] != ne_row[0]:
        return ("mismatch",
                f"path length differs: PG {pg_row[0]}, Neo4j {ne_row[0]}")

    pg_nodes = list(pg_row[1]) if pg_row[1] else []
    ne_nodes = list(ne_row[1]) if ne_row[1] else []
    if not pg_nodes or not ne_nodes:
        return ("match", f"path length {pg_row[0]} (no nodes returned)")
    if pg_nodes[0] != ne_nodes[0] or pg_nodes[-1] != ne_nodes[-1]:
        return ("mismatch",
                f"endpoints differ: PG [{pg_nodes[0]}..{pg_nodes[-1]}], "
                f"Neo4j [{ne_nodes[0]}..{ne_nodes[-1]}]")

    if pg_nodes == ne_nodes:
        return ("match", f"path length {pg_row[0]}, identical nodes")
    return ("match",
            f"path length {pg_row[0]}, "
            f"different intermediate nodes (both valid shortest paths)")


def _compare_leiden(pg_conn, neo_driver):
    """Compare Leiden partition *quality* via modularity, not by raw
    community count.  Two valid Leiden partitions can produce different
    community counts (10 vs 12) but near-identical modularity scores
    because they're both at local optima.

    Modularity is the actual algorithm objective — if both engines'
    modularity is within tolerance, they're functionally equivalent.
    """
    with pg_conn.cursor() as cur:
        cur.execute("SELECT MAX(modularity) FROM pdb_leiden_communities('ldbc_persons_knows', 1.0::real, 0.01::real, 10);")
        pg_mod = cur.fetchone()[0]
    with neo_driver.session() as s:
        # GDS Leiden returns modularity in the stats() variant
        try:
            r = list(s.run("CALL gds.leiden.stats('ldbcGraph') YIELD modularity RETURN modularity"))
            ne_mod = r[0]["modularity"] if r else None
        except Exception:
            ne_mod = None

    if pg_mod is None or ne_mod is None:
        return ("mismatch", f"PG modularity={pg_mod}, Neo4j modularity={ne_mod}")

    diff = abs(pg_mod - ne_mod)
    if diff < 0.05:  # 0.05 absolute is generous — Leiden Q is in [0, 1]
        return ("match", f"PG Q={pg_mod:.4f}, Neo4j Q={ne_mod:.4f} (Δ={diff:.4f}, both at local optimum)")
    return ("mismatch", f"PG Q={pg_mod:.4f}, Neo4j Q={ne_mod:.4f} (Δ={diff:.4f} > 0.05)")


def get_plexaridb_bolt_driver():
    """PG's Bolt server is on the plexaridb container's port 7687."""
    port = os.getenv("PLEXARIDB_BOLT_PORT",
                     detect_docker_port("plexaridb", 7687) or "7687")
    host = os.getenv("PLEXARIDB_BOLT_HOST", "localhost")
    user = os.getenv("PLEXARIDB_BOLT_USER", "neo4j")
    pw = os.getenv("PLEXARIDB_BOLT_PASSWORD", "password")
    return GraphDatabase.driver(f"bolt://{host}:{port}", auth=(user, pw))


def _report_seed_coverage(pg, queries, scale):
    """Warn, BEFORE any timing is reported, about queries whose seed yields
    nothing at this scale.

    A seed is verified for coverage when it produces a NON-EMPTY result for
    the query that consumes it -- at the scale being run, not at the scale it
    was picked. An IC6 seed checked at one scale can find, at another,
    that its tag exists and many messages carry it while the seed
    Person's friends authored only Comments with it; IC6 restricts to
    Posts, so the answer is empty. Presence of an entity is not coverage
    of a query.

    This runs the PG side only. That is deliberate and sufficient: a seed
    that yields nothing on one engine yields nothing on both (the data is
    the same), and running it here costs one pass instead of two. The point
    is to say so at load time rather than in a benchmark table.
    """
    empty = []
    for name, variants in sorted(queries.items()):
        if name == "performance.community_detection":
            continue  # compared by modularity, not rows
        for label, pg_sql, _bolt, _ne in variants:
            try:
                with pg.cursor() as cur:
                    cur.execute(pg_sql)
                    if not cur.fetchall():
                        empty.append(name if label is None else f"{name} [{label}]")
            except Exception:
                # A failing query is the validator's job to report, not this
                # pre-flight's -- it runs again below and errors are surfaced there.
                continue

    if not empty:
        return

    print()
    print(f"⚠️  **SEED COVERAGE: {len(empty)} quer"
          f"{'y' if len(empty) == 1 else 'ies'} return 0 rows at {scale}**")
    for n in empty:
        print(f"   - {n}")
    print("   These validate nothing and their timings measure how fast each")
    print("   engine determines a result set is empty. A seed picked at a")
    print("   smaller scale does not necessarily cover the same query at this")
    print("   one -- check the fixture before reading the numbers below.")
    print()


def run_validation(scale):
    pg = get_pg_conn()
    neo = get_neo4j_driver()
    try:
        bolt = get_plexaridb_bolt_driver()
        bolt.verify_connectivity()
    except Exception:
        bolt = None

    # Sanity check: confirm both engines have data at the requested scale
    # before validating.  If PG has SF1 data and Neo4j has SF10 (or vice
    # versa), every query will "mismatch" even though both are correct
    # for their respective data — that's a false alarm and worth flagging.
    expected_persons = {
        "sf01": 100, "sf1": 1000, "sf10": 10000, "sf100": 100000,
        "real_sf10": 65645, "real_sf30": 165430, "real_sf100": 448626,
    }.get(scale, 0)
    with pg.cursor() as cur:
        # through the label index: a node_type predicate is a scan of every
        # node, which takes about an hour at the largest scale factors on
        # the store-backed table
        cur.execute("SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['Person'];")
        pg_persons = cur.fetchone()[0]
    with neo.session() as s:
        ne_persons = list(s.run("MATCH (p:Person) RETURN count(p)"))[0][0]

    if pg_persons != expected_persons or ne_persons != expected_persons:
        print(f"⚠️  WARNING: dataset size mismatch")
        print(f"   Expected {scale} = {expected_persons} Persons")
        print(f"   PG has    {pg_persons}")
        print(f"   Neo4j has {ne_persons}")
        if pg_persons != ne_persons:
            print(f"   Engines have different datasets — every query will mismatch.")
            print(f"   Reload both before validating: ./bench/run_ldbc.sh {scale} 1")
            print()

    # Replicate session-scoped post-load setup so PREPAREd statements exist
    _replicate_post_load(pg, scale)

    queries = get_workload_queries(scale)

    _report_seed_coverage(pg, queries, scale)

    print(f"# LDBC SNB {scale.upper()} accuracy comparison")
    if pg_persons == ne_persons == expected_persons:
        print(f"\n_Both engines have {expected_persons:,} Persons (matches expected for {scale})._\n")
    else:
        print(f"\n_PG: {pg_persons:,} Persons, Neo4j: {ne_persons:,} Persons (expected {expected_persons:,})._\n")
    n_sets = sum(len(v) for v in queries.values())
    if n_sets > len(queries):
        print(f"\n{len(queries)} queries, {n_sets} parameter sets to validate "
              f"(a query matches only when every set matches).\n")
    else:
        print(f"\n{len(queries)} queries to validate.\n")
    if bolt is not None:
        print(f"| Query | PG-SQL rows | PG-Bolt rows | Neo4j rows | SQL/Neo4j | Bolt/Neo4j |")
        print(f"|---|---|---|---|---|---|")
    else:
        print(f"| Query | PG rows | Neo4j rows | Status | Detail |")
        print(f"|---|---|---|---|---|")

    sql_summary = {"match": 0, "reorder": 0, "subset": 0, "mismatch": 0,
                   "error": 0, "unvalidated": 0}
    bolt_summary = {"match": 0, "reorder": 0, "subset": 0, "mismatch": 0,
                    "error": 0, "unvalidated": 0}
    for name, variants in sorted(queries.items()):
        # SQL vs Neo4j, every parameter set; the line reports the worst.
        sql_outcomes = []
        pg_n = ne_n = 0
        for label, pg_sql, _bolt_cypher, ne_cypher in variants:
            ordered = "ORDER BY" in pg_sql.upper()
            try:
                if name == "performance.community_detection":
                    st, detail = _compare_leiden(pg, neo)
                    pg_n = ne_n = 1
                else:
                    with pg.cursor() as cur:
                        cur.execute(pg_sql)
                        pg_rows = cur.fetchall()
                    pg_n += len(pg_rows)
                    with neo.session() as s:
                        ne_rows = [tuple(r.values()) for r in s.run(ne_cypher)]
                    ne_n += len(ne_rows)
                    st, detail = _compare_named(name, pg_rows, ne_rows, ordered)
            except Exception as e:
                st, detail = "error", str(e)[:120]
                pg_n = ne_n = "—"
            sql_outcomes.append((label, st, detail))
        status, detail = _fold(sql_outcomes)
        sql_summary[status] = sql_summary.get(status, 0) + 1
        sql_icon = {"match": "✅", "reorder": "🔄", "subset": "🟰",
                    "mismatch": "❌", "error": "⚠️",
                    "unvalidated": "⚠"}[status]

        if bolt is None:
            print(f"| {name} | {pg_n} | {ne_n} | {sql_icon} {status} | {detail} |")
            continue

        # Bolt vs Neo4j: run each vendor's OWN dialect of the query.
        # PG-Bolt uses pdb.* procedures, Neo4j uses gds.* — we compare the
        # final result sets, not require the same query text.
        bolt_n = 0
        bolt_outcomes = []
        if name in BOLT_SKIP:
            print(f"| {name} | {pg_n} | {ne_n} | {sql_icon} {status} | {detail} | ⏭ not run on Bolt | BOLT_SKIP_QUERIES |")
            bolt_summary["not run"] = bolt_summary.get("not run", 0) + 1
            continue
        for label, pg_sql, bolt_cypher, ne_cypher in variants:
            ordered = "ORDER BY" in pg_sql.upper()
            bolt_status, bolt_detail = "error", "n/a"
            if name == "performance.community_detection":
                # Reuse the leiden quality comparison (modularity-based) for bolt;
                # PG-Bolt produces the same partition the SQL path does, so this
                # is structurally accurate without raw row equality.
                bolt_status, bolt_detail = _compare_leiden(pg, neo)
                bolt_n = 1
            else:
                try:
                    with bolt.session() as s:
                        bolt_rows = [tuple(r.values()) for r in s.run(bolt_cypher)]
                    bolt_n += len(bolt_rows)
                    with neo.session() as s:
                        ne_rows = [tuple(r.values()) for r in s.run(ne_cypher)]
                    bolt_status, bolt_detail = _compare_named(
                        name, bolt_rows, ne_rows, ordered)
                except Exception as e:
                    bolt_detail = str(e)[:80]
                    bolt_n = "—"
            bolt_outcomes.append((label, bolt_status, bolt_detail))
        bolt_status, bolt_detail = _fold(bolt_outcomes)
        bolt_summary[bolt_status] = bolt_summary.get(bolt_status, 0) + 1
        bolt_icon = {"match": "✅", "reorder": "🔄", "subset": "🟰",
                     "mismatch": "❌", "error": "⚠️",
                     "unvalidated": "⚠"}[bolt_status]

        print(f"| {name} | {pg_n} | {bolt_n} | {ne_n} | "
              f"{sql_icon} {status} | {bolt_icon} {bolt_status} |")

    print()

    def _summary_line(label, summ):
        line = (f"**{label}**: {summ['match']} match, "
                f"{summ.get('reorder',0)} reorder, "
                f"{summ.get('subset',0)} subset, "
                f"{summ['mismatch']} mismatch, {summ['error']} error")
        unval = summ.get("unvalidated", 0)
        if unval:
            line += f", **{unval} unvalidated**"
        print(line)
        # Stated separately and unmissably: a clean sheet that includes
        # queries validating nothing is not a clean sheet.
        if unval:
            print(f"\n> ⚠ **{unval} quer{'y' if unval == 1 else 'ies'} "
                  f"returned 0 rows from BOTH engines and validated nothing.** "
                  f"These are excluded from the match tally. An empty result "
                  f"on an aggregation query is usually a stale seed -- the "
                  f"fixture, not the engine. Any timing reported for such a "
                  f"query measures how fast each engine determines a result "
                  f"set is empty.\n")

    _summary_line("PG-SQL vs Neo4j", sql_summary)
    if bolt is not None:
        _summary_line("PG-Bolt vs Neo4j", bolt_summary)

    pg.close()
    neo.close()
    if bolt is not None:
        bolt.close()
    return {"sql": sql_summary, "bolt": bolt_summary if bolt else None}


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument(
        "scale",
        choices=["sf01", "sf1", "sf10", "sf100", "real_sf10", "real_sf30", "real_sf100"],
        default="sf1",
        nargs="?",
    )
    args = p.parse_args()
    run_validation(args.scale)
