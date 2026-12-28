#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""The fast-path differential: generated Cypher at the default switches
against the same statement with every result-preserving switch at its
fallback (test/fastpath/switches.txt).  The two must agree.

For each seed it creates a database of its own, loads a generated graph,
builds the store and runs the generated statements in three store states:

  fresh     the base just built
  overlay   the base with committed generated writes pending
  rebuilt   rebuilt over that delta (the build copies from the old base
            the runs of nodes the delta did not change)

and once more after a rebuild under each store layout the manifest lists.
A read runs in a session at the defaults (inline literals, then the same
values as parameters) and in a session with the fallbacks set; a write
runs in a transaction in each session, reads a digest of the graph and
rolls back.  The sessions are separate so neither reuses a plan the other
cached.

The scoped profile runs the reads once more under one scoping setting at
a time (a node predicate, a label list, a type list, an edge predicate),
against the same read unscoped on the graph with every row outside the
scope deleted, and the scoped read on that trimmed graph, both rolled
back: a row the scope hides must be as absent as a deleted one.

The grants profile runs the same reads as a role under the enterprise
grant policies (pdb_enable_graph_rls; skipped where the enterprise extension
is not available, as in the public tree), granted some labels and some
relationship types: with the store's row filter at its default, with it
off (the SQL form), and against the unrestricted read on the graph with
every row the grants hide deleted.  The three must agree.

The login profile runs the same reads, and counts and PageRank besides, as
a role under the core row policies (pdb_enable_rls, a tenant and a label
list) that logs in: once a session connected as the role at the defaults,
once with the store's row filter off (the SQL form), and once more as a
superuser's session that reached the role by SET ROLE with the same scope,
against the unrestricted read on the graph with every row the policies
hide deleted.  The four must agree, and the store's filter must have
judged a node in each of the sessions that leave it on.

The policies profile runs some of those reads as a login role under node
policies drawn from a small grammar (gen.policy_shapes: CASE, OR, AND,
COALESCE over labels and tenant comparisons, a sub-select, an arm that
raises if it is evaluated, a membership table read by IN, NOT IN and a
correlated EXISTS, tenant functions the planner inlines), one policy at a
time beside the core ones,
with the store's row filter on and off.  The two must agree.

The departed profile takes some nodes out of the default graph by a raw
UPDATE of their membership bit, the route a trusted session can take,
which leaves their relationships' own bits set and records the departure
marker.  A relationship is in the default graph only when both its ends
are, so each read at the defaults must agree with its fallbacks and with
the same read on the graph with the departed nodes and their
relationships deleted (rolled back).  The marker it sets stays, so only
the named profile runs after it.

The named profile reads and writes inside a named graph.  The graph holds
two of every three nodes (and the relationships between them), a third of
those taken out of the default graph so that they exist only there; a
store build follows, and a few nodes are created in the graph after it.
The store holds the default graph's rows, so every fast path must either
apply the named graph's membership or hand the statement on.  Each read
with the session's graph set to it must agree at the defaults and at the
fallbacks, and with the same read in the default graph of the database
trimmed to the named graph's members, every one of them made a member of
the default graph (rolled back).

The warm-session pass compares a path with itself.  The engine keeps
plans and prepared statements for a statement's shape for the life of a
session, and both sides of the comparisons above can keep the same wrong
thing.  So in the fresh and overlay states each read is followed, in the
same sessions, by its sibling (gen.sibling: the same shape with other
constants, and as parameters the same text), and the sibling's rows must
be those a session opened for it alone returns.  A LIMIT with no order
runs under two counts in one session and must return as many rows as its
count or the read allows, each of them a row of the unlimited read; plain
hops are drawn for this (gen: plain_limit), and they run once more while a
relationship type the store has never built is pending, when the store's
tiers decline and a hop runs by the SQL statement kept for its shape.

A finding is: different rows; rows on one side and an error on the
other; errors of different SQLSTATE classes; a lost connection.  Errors
of one class on both sides agree, and a statement timeout is counted, not
reported.  Each finding names the switch whose fallback alone restores
the fallback's answer, and carries the statement shrunk to the smallest
form that still differs.

Every pdb_*_hits() counter is read around each read in the defaults
session; the report says how many statements each one served.

Usage:
  test/fastpath/fastpath_diff.py                       # the gate's seeds
  test/fastpath/fastpath_diff.py --seeds 7,8 --reads 400
  test/fastpath/fastpath_diff.py --campaign 3600       # seeds until the time is up

Exit status: 0 when nothing differs, 1 on any finding, 2 on a harness
error.  Findings land in --out (default test/fastpath/results/).
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import random
import re
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from threading import BoundedSemaphore, Lock
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gen  # noqa: E402

# The dev container, named as every runner names it (PDB_CONTAINER).  A run
# that sets PLEXARIDB_CONTAINER expects it to be read; it is not, so the run
# would land in the default container and drop its databases there.  It
# stops instead.
if "PLEXARIDB_CONTAINER" in os.environ:
    sys.exit("fastpath_diff: PLEXARIDB_CONTAINER is no longer read; "
             "set PDB_CONTAINER to the dev container")
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
CONTAINER = pdb_env.container()
GATE_SEEDS = [1, 2]
STATEMENT_TIMEOUT_S = 8
# A third session at the defaults except two switches: counts answered
# from the count store, and hop chains traversed in C.  Each of those
# answers ahead of SQL forms of the same query (the hub and reverse
# collapses among them), which the default session never reaches; this
# session reaches them.
BELOW = [("plexaridb.count_store_paths", "off"), ("plexaridb.exec_native_chain", "off")]
ERR_RE = re.compile(r"(ERROR|FATAL|PANIC):\s+([0-9A-Z]{5}):\s*(.*)")
FINDINGS_LOCK = Lock()
# A trim (trim_sql) takes a store lock per row it deletes, held to the end
# of its transaction: a few thousand on the gate's graphs.  Three at once
# fill a lock table of the default size (max_locks_per_transaction 64), and
# whatever statement asks next fails with "out of shared memory".  The
# pieces run side by side in this one process, so a count bounds them.
TRIM_SLOTS = BoundedSemaphore(int(os.environ.get("FASTPATH_TRIMS", "2")))
LOST_RE = re.compile(r"server closed the connection|connection to server was lost|"
                     r"terminating connection|could not connect")


# ---------------------------------------------------------------------------
# The manifest
# ---------------------------------------------------------------------------

def load_known(path):
    """The held-out findings: statement text -> (cause, hold|skip).  A
    held statement runs and its difference is reported without failing
    the run; a skipped one does not run (it takes the server down)."""
    out = {}
    if not path or not Path(path).is_file():
        return out
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        cause, mode, stmt = line.split(None, 2)
        if mode not in ("hold", "skip"):
            raise ValueError(f"known.txt: {mode!r} is neither hold nor skip")
        out[stmt] = (cause, mode)
    return out


def load_manifest(path=HERE / "switches.txt"):
    out = []
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, cls, value, *reason = line.split()
        out.append((name, cls, value, " ".join(reason)))
    return out


# ---------------------------------------------------------------------------
# A persistent psql session in the container
# ---------------------------------------------------------------------------

class Session:
    """One psql process: statements in, (rows, error, lost) out.  Each
    batch is framed by a sentinel echoed to stdout and warned to stderr,
    so both streams are read to the same point."""

    def __init__(self, db, settings=(), label="", user="postgres"):
        self.db = db
        self.settings = list(settings)
        self.label = label
        self.user = user
        self.n = 0
        self.proc = None
        self.open()

    def open(self):
        self.proc = subprocess.Popen(
            ["docker", "exec", "-i", CONTAINER, "psql", "-U", self.user, "-X", "-q",
             "-A", "-t", "-v", "ON_ERROR_STOP=0", "-v", "VERBOSITY=verbose", "-d", self.db],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1)
        init = ["SET client_min_messages = warning",
                f"SET statement_timeout = '{STATEMENT_TIMEOUT_S}s'"]
        init += [f"SET {k} = {v}" for k, v in self.settings]
        _, err, lost = self.batch(init)
        if lost or err:
            raise RuntimeError(f"session {self.label}: {err or 'lost at start'}")

    def close(self):
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.stdin.close()
                self.proc.wait(timeout=10)
            except Exception:
                self.proc.kill()

    def batch(self, statements):
        """Run statements; return (stdout lines, first error, lost).  A
        statement's own text must not span the sentinel."""
        self.n += 1
        sent = f"@@fp{self.n}@@"
        # A statement timeout that fires just as its statement ends is raised
        # when the next one arrives, and that one is dropped.  The last line
        # here is for it to take, or it would take the next batch's BEGIN.
        payload = "".join(s.rstrip().rstrip(";") + ";\n"
                          for s in [*statements, "SET client_min_messages = warning"])
        payload += f"\\echo {sent}\n\\warn {sent}\n"
        try:
            self.proc.stdin.write(payload)
            self.proc.stdin.flush()
        except (BrokenPipeError, OSError):
            return [], None, True
        out = []
        while True:
            line = self.proc.stdout.readline()
            if not line:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                return out, err.strip() or "connection lost", True
            line = line.rstrip("\n")
            if line == sent:
                break
            out.append(line)
        errs = []
        while True:
            line = self.proc.stderr.readline()
            if not line or line.rstrip("\n") == sent:
                break
            errs.append(line.rstrip("\n"))
        err = None
        for e in errs:
            m = ERR_RE.search(e)
            if m:
                err = f"{m.group(2)}: {m.group(3)}"
                break
            if LOST_RE.search(e):
                return out, e, True
        # When the one dropped was the ROLLBACK, the transaction stays open and
        # failed for the next batch.
        if err and err.startswith("57014") and statements[-1].startswith(("ROLLBACK", "COMMIT")):
            last = statements[-1] if statements[-1].startswith("ROLLBACK TO") else "ROLLBACK"
            if self.batch([last, "SELECT 1"])[2]:
                return out, "connection lost", True
        return out, err, False


def psql_once(db, sql):
    r = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", "postgres", "-X", "-q",
                        "-A", "-t", "-v", "ON_ERROR_STOP=1", "-d", db],
                       input=sql, text=True, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError(f"{db}: {r.stderr.strip()}")
    return r.stdout


def wait_ready(timeout=300):
    end = time.time() + timeout
    while time.time() < end:
        r = subprocess.run(["docker", "exec", CONTAINER, "psql", "-U", "postgres", "-X", "-At",
                            "-d", "postgres", "-c", "SELECT 1"], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip() == "1":
            return
        time.sleep(2)
    raise RuntimeError("the server did not come back")


# ---------------------------------------------------------------------------
# Results and their comparison
# ---------------------------------------------------------------------------

def norm_value(v, bag=False):
    if isinstance(v, float):
        return float(f"{v:.9g}")
    if isinstance(v, list):
        items = [norm_value(x) for x in v]
        if bag:
            items.sort(key=lambda x: json.dumps(x, sort_keys=True))
        return items
    if isinstance(v, dict):
        return {k: norm_value(x) for k, x in v.items()}
    return v


class Outcome:
    """What one execution answered: rows (normalised JSON texts), or an
    error, or a timeout, or a lost connection."""

    def __init__(self, rows=None, err=None, lost=False):
        self.rows = rows
        self.err = err
        self.lost = lost

    @property
    def timeout(self):
        return bool(self.err) and self.err.startswith("57014")

    def key(self, ordered):
        if self.lost:
            return ("lost",)
        if self.err:
            return ("error", self.err[:2])
        return ("rows", tuple(self.rows) if ordered else tuple(sorted(self.rows)))

    def summary(self, n=6):
        if self.lost:
            return {"lost": self.err}
        if self.err:
            return {"error": self.err}
        return {"rows": len(self.rows), "first": self.rows[:n]}


def outcome_of(lines, err, lost, bags):
    if lost:
        return Outcome(err=err, lost=True)
    if err:
        return Outcome(err=err)
    rows = []
    for line in lines:
        try:
            obj = json.loads(line)
        except ValueError:
            rows.append(line)
            continue
        if isinstance(obj, dict):
            obj = {k: norm_value(v, k in bags) for k, v in obj.items()}
        rows.append(json.dumps(obj, sort_keys=True))
    return Outcome(rows=rows)


def differs(a: Outcome, b: Outcome, ordered):
    if a.timeout or b.timeout:
        return False
    return a.key(ordered) != b.key(ordered)


def is_ordered(q: gen.Query):
    last = q.clauses[-1]
    if getattr(q, "ordered", None) is not None:
        return q.ordered
    return (isinstance(last, gen.Proj) and last.order == "all"
            and all(it.kind in ("scalar", "node", "rel") for it in last.items))


def read_sql(q, params_mode=False):
    """A read as the SQL the harness sends: Cypher through pdb_cypher, or
    a statement the generator wrote as SQL (gen: q.sql) as written."""
    text, params = q.render(params_mode)
    return text if getattr(q, "sql", False) else cypher_sql(text, params)


def cypher_sql(text, params):
    p = json.dumps(params) if params else "{}"
    return (f"SELECT r::text FROM pdb_cypher($fpq${text}$fpq$, "
            f"$fpp${p}$fpp$::jsonb) r")


# The scoped profile: (name, settings, node visible, relationship visible);
# {a} is the alias the visibility is written over.  A relationship is
# visible when both its endpoints are.
SCOPES = [
    ("node predicate", [("plexaridb.acl_node_predicate", "'(node_id % 3) <> 0'")],
     "({a}.node_id % 3) <> 0", "true"),
    ("labels", [("plexaridb.allowed_labels", "'Person,Post,Tag'")],
     "{a}.node_labels && ARRAY['Person', 'Post', 'Tag']", "true"),
    ("types", [("plexaridb.allowed_edge_types", "'KNOWS,LIKES,HAS_TAG'")],
     "true", "{a}.edge_type IN ('KNOWS', 'LIKES', 'HAS_TAG')"),
    ("edge predicate", [("plexaridb.acl_edge_predicate", "'(edge_id % 4) <> 0'")],
     "true", "({a}.edge_id % 4) <> 0"),
]


# The states in the order a seed runs them; each commits on top of the ones
# before it.
STATE_ORDER = ["fresh", "scoped", "grants", "edges", "overlay", "rebuilt", "layouts", "login",
               "policies", "departed", "named"]
GRANT_PARTS = 3
LOGIN_PARTS = 3
POLICY_PARTS = 2


def pieces_of(states):
    """The pieces --split runs for one seed: each state, the scoped pass
    a piece per scope, the grants pass in GRANT_PARTS parts, the login
    pass in LOGIN_PARTS, the policy shapes in POLICY_PARTS."""
    out = []
    for st in STATE_ORDER:
        if st not in states:
            continue
        if st == "scoped":
            out += [(st, i) for i in range(len(SCOPES))]
        elif st == "grants":
            out += [(st, (k, GRANT_PARTS)) for k in range(GRANT_PARTS)]
        elif st == "login" and LOGIN_PARTS > 1:
            out += [(st, (k, LOGIN_PARTS)) for k in range(LOGIN_PARTS)]
        elif st == "policies" and POLICY_PARTS > 1:
            out += [(st, (k, POLICY_PARTS)) for k in range(POLICY_PARTS)]
        else:
            out.append((st, None))
    return out


# Each piece's approximate wall time in seconds, with the gate's seeds and
# twelve pieces side by side: --split starts the longest first, so none is
# left running alone at the end.  A piece not named here starts after these.
PIECE_SECONDS = {"scoped 1": 146, "login 1": 138, "overlay": 127, "scoped 2": 123,
                 "scoped 3": 120, "scoped 0": 118, "scoped 4": 120, "scoped 5": 120, "edges": 97, "login 0": 97, "fresh": 96,
                 "rebuilt": 95, "grants 1": 92, "grants 2": 88, "login 2": 84,
                 "policies 1": 59, "policies 0": 50, "grants 0": 45, "layouts": 35,
                 "departed": 60, "named": 90}


def piece_name(piece, sep=" "):
    st, part = piece
    if part is None:
        return st
    return f"{st}{sep}{part[0] if isinstance(part, tuple) else part}"


# The grants profile: the labels and the relationship types its role holds.
GRANT_LABELS = ["Person", "Post", "Tag"]
GRANT_TYPES = ["KNOWS", "LIKES", "HAS_TAG"]


def grant_vis():
    """What the grant policies admit, written as trim_sql takes it."""
    labels = ", ".join(f"'{l}'" for l in GRANT_LABELS)
    types = ", ".join(f"'{t}'" for t in GRANT_TYPES)
    return (f"({{a}}.node_type IN ({labels}) OR {{a}}.node_labels && ARRAY[{labels}])",
            f"{{a}}.edge_type IN ({types})")


# The login profile: its role's tenant and label list, and the tenant ids it
# writes over the graph: most nodes the role's tenant, some another's, some
# a number (not the tenant's string), some none.  Capital is the second
# label of a few City nodes, so a node can be admitted by its second label.
def policy_membership_sql(role):
    """The membership table and the tenant functions gen.policy_shapes'
    membership shapes read: the role may read Person, Post and Tag nodes,
    another member City nodes; the functions are STABLE SQL the planner
    inlines, one naming a label, one reading the role's tenant setting."""
    return [f"DROP TABLE IF EXISTS {gen.POLICY_MEMBERS}",
            f"CREATE TABLE {gen.POLICY_MEMBERS} (label text, member name)",
            f"INSERT INTO {gen.POLICY_MEMBERS} VALUES ('Person', '{role}'), ('Post', '{role}'), "
            f"('Tag', '{role}'), ('City', 'fastpath_someone_else')",
            f"GRANT SELECT ON {gen.POLICY_MEMBERS} TO {role}",
            "CREATE OR REPLACE FUNCTION public.fastpath_hidden_label() RETURNS text "
            "LANGUAGE sql STABLE AS $f$ SELECT 'Tag'::text $f$",
            "CREATE OR REPLACE FUNCTION public.fastpath_tenant() RETURNS text "
            "LANGUAGE sql STABLE AS $f$ SELECT current_setting('plexaridb.tenant_id', true) $f$"]


LOGIN_TENANT = "T1"
LOGIN_LABELS = ["Person", "Post", "Tag", "Capital"]
# Few are hidden: the trim that deletes them takes a store lock per row
# it deletes, held to the end of its transaction, beside the scoped and
# grants passes' trims in one shared lock table.
LOGIN_TENANTS_SQL = (
    "UPDATE pdb_nodes SET properties = properties || jsonb_build_object('tenant_id', "
    "CASE WHEN node_id % 29 = 0 THEN to_jsonb('T2'::text) "
    "WHEN node_id % 53 = 0 THEN to_jsonb(1) "
    f"ELSE to_jsonb('{LOGIN_TENANT}'::text) END) WHERE node_id % 61 <> 0")


# Scopes over the tenant: the graph is stamped with tenant ids inside each
# comparison's transaction (the scoped state's graph carries none), with
# the tenant cleared for the stamp, since the tenant trigger refuses to
# retag a node under a tenant.  The fifth element is that setup.
TENANT_STAMP = ["SET LOCAL plexaridb.tenant_id = ''", LOGIN_TENANTS_SQL]
TENANT_VIS = f"coalesce({{a}}.properties->'tenant_id' = to_jsonb('{LOGIN_TENANT}'::text), false)"
SCOPES += [
    ("tenant", [("plexaridb.tenant_id", f"'{LOGIN_TENANT}'")], TENANT_VIS, "true", TENANT_STAMP),
    ("tenant, labels, types and edge predicate",
     [("plexaridb.tenant_id", f"'{LOGIN_TENANT}'"),
      ("plexaridb.allowed_labels", "'Person,Post,Tag'"),
      ("plexaridb.allowed_edge_types", "'KNOWS,LIKES,HAS_TAG'"),
      ("plexaridb.acl_edge_predicate", "'(edge_id % 4) <> 0'")],
     f"{TENANT_VIS} AND {{a}}.node_labels && ARRAY['Person', 'Post', 'Tag']",
     "{a}.edge_type IN ('KNOWS', 'LIKES', 'HAS_TAG') AND ({a}.edge_id % 4) <> 0",
     TENANT_STAMP),
]


def scope_parts(entry):
    """(name, settings, node visible, relationship visible, setup) of a
    SCOPES entry; setup is empty for the scopes the graph needs nothing
    for."""
    name, settings, node_vis, edge_vis = entry[:4]
    return name, settings, node_vis, edge_vis, (entry[4] if len(entry) > 4 else [])


def bare_limit_variants(q):
    """For a read whose last projection carries a LIMIT: the same read with
    the LIMIT and no ORDER BY or SKIP, and the same read with neither, or
    None.  A LIMIT with no order may return any of the rows; the pass
    checks the count and that each row is one the read can return."""
    last = q.clauses[-1]
    if not isinstance(last, gen.Proj) or last.limit is None:
        return None
    # Sound only when the last projection's limit is the read's one choice
    # among rows: an earlier limit or a collect() makes the unlimited read
    # no longer the set the limited one draws from.
    if any(isinstance(c, gen.Proj) and (c.limit is not None or c.skip is not None)
           for c in q.clauses[:-1]) or "collect(" in q.render(False)[0]:
        return None
    bare = copy.deepcopy(q)
    bare.clauses[-1].order = None
    bare.clauses[-1].skip = None
    bare.ordered = False
    full = copy.deepcopy(bare)
    full.clauses[-1].limit = None
    return bare, full, last.limit


def login_vis():
    """What the login profile's policies admit, written as trim_sql takes
    it: a relationship follows its endpoints, and a node without a
    tenant id is hidden (trim_sql deletes where the test is false, not
    null)."""
    labels = ", ".join(f"'{l}'" for l in LOGIN_LABELS)
    return (f"coalesce({{a}}.properties->'tenant_id' = to_jsonb('{LOGIN_TENANT}'::text) "
            f"AND {{a}}.node_labels && ARRAY[{labels}], false)", "true")


def trim_sql(node_vis, edge_vis):
    """Delete every row a scope hides: relationships first, then nodes."""
    nv = lambda a: node_vis.format(a=a)
    return [
        "DELETE FROM pdb_edges_topology t WHERE t.edge_id IN ("
        "SELECT e.edge_id FROM pdb_edges e JOIN pdb_nodes s ON s.node_id = e.from_node "
        "JOIN pdb_nodes d ON d.node_id = e.to_node "
        f"WHERE NOT (({edge_vis.format(a='e')}) AND ({nv('s')}) AND ({nv('d')})))",
        f"DELETE FROM pdb_nodes n WHERE NOT ({nv('n')})",
    ]


# The departed profile's nodes: taken out of the default graph by a raw
# UPDATE of the bit, their relationships' bits left set.
DEPARTED_SQL = "UPDATE pdb_nodes SET in_default = false WHERE node_id % 11 = 0"


# The named profile's graph: two of every three nodes are members, and a
# third of the members leave the default graph (by the supported route,
# which takes their relationships' bits with them).
NAMED_GRAPH = "fp_named"
NAMED_GID = f"(SELECT graph_id FROM pdb_graphs WHERE graph_name = '{NAMED_GRAPH}')"
NAMED_SETUP = [
    f"SELECT pdb_create_graph('{NAMED_GRAPH}') IS NOT NULL",
    f"SELECT count(pdb_add_node_to_graph_id(node_id, {NAMED_GID})) FROM pdb_nodes "
    "WHERE node_id % 3 <> 1",
    "SELECT count(pdb_remove_node_from_graph_id(node_id, 1)) FROM pdb_nodes "
    "WHERE node_id % 3 = 0 AND node_id % 2 = 0 AND in_default",
    "SELECT pdb_graph_store_build() IS NOT NULL",
]
NAMED_NODE_VIS = ("EXISTS (SELECT 1 FROM pdb_node_graphs g WHERE g.node_id = {a}.node_id "
                  f"AND g.graph_id = {NAMED_GID})")
NAMED_EDGE_VIS = ("EXISTS (SELECT 1 FROM pdb_edge_scope g WHERE g.edge_id = {a}.edge_id "
                  f"AND g.graph_id = {NAMED_GID})")


def named_members(graph):
    """The graph with its anchor ids cut to the named graph's members
    (NAMED_SETUP's arithmetic on the node id), the ones it takes out of
    the default graph listed twice."""
    import copy
    g = copy.copy(graph)
    ids = {label: [] for label in graph.ids}
    for nid, labels, props in graph.nodes:
        if nid % 3 == 1 or "id" not in props or labels[0] not in ids:
            continue
        ids[labels[0]] += [props["id"]] * (2 if nid % 6 == 0 else 1)
    g.ids = {label: ids[label] or graph.ids[label] for label in graph.ids}
    return g


DIGEST_SQL = """
SELECT md5(coalesce((SELECT string_agg(x, ',' ORDER BY x) FROM (
         SELECT coalesce(properties->>'id', 'x' || node_labels::text || properties::text)
                || node_labels::text || properties::text AS x FROM pdb_nodes) n), ''))
    || ':' ||
       md5(coalesce((SELECT string_agg(x, ',' ORDER BY x) FROM (
         SELECT e.edge_type || '|' || coalesce(f.properties->>'id', f.properties::text)
                || '|' || coalesce(t.properties->>'id', t.properties::text)
                || '|' || e.properties::text AS x
           FROM pdb_edges e JOIN pdb_nodes f ON f.node_id = e.from_node
                            JOIN pdb_nodes t ON t.node_id = e.to_node) e), ''))
"""


# ---------------------------------------------------------------------------
# The run
# ---------------------------------------------------------------------------

class Run:
    def __init__(self, args, manifest):
        self.args = args
        self.manifest = manifest
        self.fallback = [(n, v) for n, c, v, _ in manifest if c == "fallback"]
        self.fast = [(n, v) for n, c, v, _ in manifest if c == "fast"]
        self.build = [(n, v) for n, c, v, _ in manifest if c == "build"]
        self.findings = []
        self.known = load_known(args.known)
        self.known_seen = set()
        self.slow = []
        self.generated = set()
        self.shrunk = {}                    # (seed, index, kind) -> attribution
        self.stats = Counter()
        self.both_errors = Counter()        # (family, error) -> statements
        self.both_error_text = {}           # (family, error) -> one statement
        self.coverage = Counter()           # counter -> statements it served
        self.coverage_by_state = {}
        self.counters = []
        self.started = time.time()
        self.pool = ThreadPoolExecutor(max_workers=8)
        self.extra_specs = [] if args.no_below else [("below", BELOW)]
        self.extra = []
        self.out = Path(args.out)
        self.out.mkdir(parents=True, exist_ok=True)

    def log(self, msg):
        tag = f" seed {self.cur_seed}" if getattr(self, "cur_seed", None) is not None else ""
        print(f"[{time.time() - self.started:7.1f}s{tag}] {msg}", flush=True)

    # -- setup
    def create_db(self, db, graph):
        psql_once("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE);\n")
        psql_once("postgres", f"CREATE DATABASE {db};\n")
        psql_once("postgres", f"ALTER DATABASE {db} SET search_path = plexaridb, public, pg_catalog;\n")
        psql_once(db, "CREATE EXTENSION plexaridb;\nCREATE EXTENSION IF NOT EXISTS pgcrypto;\n")
        load = ["SET client_min_messages = warning;"] + [s + ";" for s in gen.REGISTRATIONS]
        load += [s + ";" for s in graph.load_sql()]
        # the loader writes explicit ids; CREATE takes the next from these
        load.append("SELECT setval('pdb_node_id_seq', (SELECT max(node_id) FROM pdb_nodes));")
        load.append("SELECT setval('pdb_edge_id_seq', (SELECT max(edge_id) FROM pdb_edges));")
        load.append("SELECT pdb_graph_store_build() IS NOT NULL;")
        psql_once(db, "\n".join(load) + "\n")
        names = psql_once(db, "SELECT p.proname FROM pg_proc p JOIN pg_namespace n "
                              "ON n.oid = p.pronamespace WHERE n.nspname = 'plexaridb' "
                              "AND p.proname LIKE 'pdb\\_%\\_hits' AND p.pronargs = 0 "
                              "ORDER BY 1;\n").split()
        self.counters = names

    def sessions(self, db):
        self.D = Session(db, label="defaults")
        self.F = Session(db, self.fallback, label="fallback")
        self.extra = [(name, Session(db, st, label=name)) for name, st in self.extra_specs]

    def close_sessions(self):
        for s in [getattr(self, "D", None), getattr(self, "F", None)] + [x for _, x in self.extra]:
            if s:
                s.close()
        self.extra = []

    def reconnect(self, db):
        self.close_sessions()
        wait_ready()
        self.sessions(db)

    def counters_sql(self):
        return "SELECT " + " || ',' || ".join(f"{c}()" for c in self.counters)

    # -- one read
    def run_read(self, sess, q, params_mode=False, with_counters=False):
        stmts = [read_sql(q, params_mode)]
        # A statement can hold switches at a value in every session
        # (gen: q.hold), for a form only that value can answer; SET LOCAL
        # leaves the session's own setting as it was.
        hold = getattr(q, "hold", ())
        if hold:
            stmts = (["BEGIN"] + [f"SET LOCAL {k} = {v}" for k, v in hold]
                     + stmts + ["COMMIT"])
        if with_counters:
            stmts = [self.counters_sql()] + stmts + [self.counters_sql()]
        lines, err, lost = sess.batch(stmts)
        served = []
        if with_counters and not lost and len(lines) >= 2:
            before = [int(x) for x in lines[0].split(",")]
            after = [int(x) for x in lines[-1].split(",")]
            served = [c for c, b, a in zip(self.counters, before, after) if a > b]
            lines = lines[1:-1]
        return outcome_of(lines, err, lost, q.bags()), served

    def run_write(self, sess, q):
        text, params = q.render(False)
        lines, err, lost = sess.batch(["BEGIN", cypher_sql(text, params), DIGEST_SQL, "ROLLBACK"])
        if lost:
            return Outcome(err=err, lost=True)
        if err:
            return Outcome(err=err)
        return Outcome(rows=[json.dumps(norm_value(json.loads(l)), sort_keys=True)
                             if l.startswith("{") else l for l in lines])

    def note_both_error(self, q, err):
        """A statement both sides refuse agrees with itself and tests
        nothing past the refusal: count it by family and error, so a draw
        the generator writes wrong shows up in the summary."""
        self.stats["both_error"] += 1
        key = (q.family, err.split("\n")[0][:160])
        self.both_errors[key] += 1
        self.both_error_text.setdefault(key, q.render(False)[0][:300])

    def refused_by_parser(self, db, state, seed, idx, q, d, f):
        """The generator writes Cypher that parses: a syntax error (42601)
        at the defaults is the same on every side, so the statement would
        test nothing past the parser.  A finding, whether the generator
        wrote it wrong or the parser refuses valid Cypher."""
        if d.err and d.err.startswith("42601"):
            self.report(db, state, seed, idx, q, "expected to parse (42601 at the defaults)", d, f)
            return True
        return False

    # -- the differential over one statement
    def check(self, db, state, seed, idx, q):
        t0 = time.time()
        try:
            self._check(db, state, seed, idx, q)
        finally:
            el = time.time() - t0
            self.slow.append((el, state, seed, idx, q.family, q.render(False)[0]))
            self.slow = sorted(self.slow, reverse=True)[:20]

    def _check(self, db, state, seed, idx, q):
        inline = q.render(False)[0]
        self.generated.add(inline)
        if self.known.get(inline, ("", ""))[1] == "skip":
            self.known_seen.add(inline)
            self.stats["skipped"] += 1
            return
        self.stats["statements"] += 1
        if q.write:
            self.stats["writes"] += 1
            d = self.run_write(self.D, q)
            f = self.run_write(self.F, q)
            if d.lost or f.lost:
                self.report(db, state, seed, idx, q, "lost connection", d, f)
                self.reconnect(db)
                return
            if d.timeout or f.timeout:
                self.stats["timeouts"] += 1
            if differs(d, f, ordered=True):
                self.report(db, state, seed, idx, q, "write differs", d, f)
            if d.err and f.err:
                self.note_both_error(q, d.err)
            self.refused_by_parser(db, state, seed, idx, q, d, f)
            return
        self.stats["reads"] += 1
        ordered = is_ordered(q)
        # the fallback and the extra sessions run beside the defaults
        # session, which runs the inline literals and then the parameters
        f_fut = self.pool.submit(self.run_read, self.F, q)
        x_futs = [(name, self.pool.submit(self.run_read, sess, q, False, True))
                  for name, sess in self.extra]
        d, served = self.run_read(self.D, q, with_counters=True)
        p = self.run_read(self.D, q, params_mode=True)[0] if not d.lost else None
        f, _ = f_fut.result()
        xs = [(name, *fut.result()) for name, fut in x_futs]
        for c in set(served).union(*[set(sv) for _, _, sv in xs]):
            self.coverage[c] += 1
            self.coverage_by_state.setdefault(state, Counter())[c] += 1
        lost = [(k, o) for k, o in [("", d), (" (fallback)", f), (" (parameters)", p)]
                + [(f" ({n})", x) for n, x, _ in xs] if o is not None and o.lost]
        if lost:
            self.report(db, state, seed, idx, q, "lost connection" + lost[0][0], lost[0][1], f)
            self.reconnect(db)
            return
        if d.timeout or f.timeout:
            self.stats["timeouts"] += 1
        if d.err and f.err:
            self.note_both_error(q, d.err)
        if self.refused_by_parser(db, state, seed, idx, q, d, f):
            return
        # a statement that knows its answer (gen: q.expect): every session
        # gives it, so a wrong answer the paths share is a finding too
        expect = getattr(q, "expect", None)
        if expect is not None:
            self.stats["known_answers"] += 1
            for name, o in [("defaults", d), ("fallback", f), ("parameters", p)]:
                if o is not None and not o.err and o.key(False) != Outcome(rows=list(expect)).key(False):
                    self.report(db, state, seed, idx, q, f"expected answer differs ({name})",
                                o, Outcome(rows=list(expect)))
                    return
        if differs(d, f, ordered):
            self.report(db, state, seed, idx, q, "rows differ", d, f)
            return
        if differs(p, f, ordered):
            self.report(db, state, seed, idx, q, "parameters differ", p, f, params_mode=True)
        for name, x, _ in xs:
            if differs(x, f, ordered):
                self.report(db, state, seed, idx, q, f"subset {name} differs", x, f)

    # -- a finding: attribute, shrink, record
    def report(self, db, state, seed, idx, q, kind, d, f, params_mode=False):
        text, params = q.render(params_mode)
        inline = q.render(False)[0]
        held = self.known.get(inline, (None,))[0]
        self.log(f"{'HELD ' + held if held else 'FINDING'} {kind}: seed {seed} {state} "
                 f"#{idx} {q.family}: {text}")
        finding = {"kind": kind, "seed": seed, "state": state, "index": idx,
                   "family": q.family, "statement": text, "params": params, "inline": inline,
                   "defaults": d.summary() if d else None,
                   "fallback": f.summary() if f else None}
        key = (seed, idx, kind)
        base = dict(self.extra_specs).get(kind.split()[1], []) if kind.startswith("subset") else []
        if held:
            finding["held"] = held
            self.known_seen.add(inline)
        elif key in self.shrunk:
            finding.update(self.shrunk[key])
            finding["repeat"] = True
        elif (not self.args.no_shrink and "lost" not in kind and not q.write
              and not kind.startswith("scope") and not kind.startswith("expected")
              and not kind.startswith("login") and not kind.startswith("policy")
              and not kind.startswith("union") and not kind.startswith("warm")):
            try:
                finding["switches"] = self.attribute(db, q, params_mode, base)
                small = self.shrink(db, q, params_mode, base)
                finding["minimized"] = small.render(params_mode)[0]
                finding["minimized_params"] = small.render(params_mode)[1]
                self.shrunk[key] = {k: finding[k] for k in ("switches", "minimized", "minimized_params")}
            except Exception as e:                      # keep the finding
                finding["attribution_error"] = repr(e)
        self.findings.append(finding)
        with FINDINGS_LOCK, open(self.out / "findings.jsonl", "a") as fh:
            fh.write(json.dumps(finding, sort_keys=True) + "\n")

    def attribute(self, db, q, params_mode, base=()):
        """The switches whose fallback alone, added to the differing
        session's own settings in a fresh session, gives the fallback's
        answer."""
        ordered = is_ordered(q)
        f, _ = self.run_read(self.F, q)
        taken = {n for n, _ in base}

        def one(name, value):
            s = Session(db, list(base) + [(name, value)], name)
            try:
                x, _ = self.run_read(s, q, params_mode=params_mode)
            finally:
                s.close()
            return name, (not x.timeout and not differs(x, f, ordered))

        futs = [self.pool.submit(one, n, v) for n, v in self.fallback if n not in taken]
        hits = [name for name, hit in (fu.result() for fu in futs) if hit]
        return hits or ["(no single switch: an interaction)"]

    def shrink(self, db, q, params_mode, base=(), budget=300):
        """Remove parts while the differing session still differs from
        the fallback and the statement does not error on both."""
        sess = Session(db, list(base), label="shrink") if base else self.D
        try:
            def still(c):
                ordered = is_ordered(c)
                d, _ = self.run_read(sess, c, params_mode=params_mode)
                f, _ = self.run_read(self.F, c)
                if d.lost or f.lost:
                    raise RuntimeError("lost the connection while shrinking")
                return not (d.err and f.err) and differs(d, f, ordered)
            tried, progress = 0, True
            until = time.time() + self.args.shrink_seconds
            while progress and tried < budget and time.time() < until:
                progress = False
                for cand in q.smaller():
                    tried += 1
                    if still(cand):
                        q, progress = cand, True
                        break
                    if tried >= budget or time.time() >= until:
                        break
            return q
        finally:
            if base:
                sess.close()

    # -- a seed
    # -- a session that has seen the shape before
    def warm_pass(self, db, seed, graph, reads, plain, state):
        """Each read's sibling (the same shape, other constants) in the
        sessions that have just run the read, against a session opened for
        the sibling alone.  The other passes compare paths, and both paths
        of a pair can keep the same thing for a shape; this one compares a
        path with itself, with and without a statement of the shape before
        it.  Then the same for a LIMIT with no order, by its row count: the
        reads that carry a LIMIT, and the plain hops drawn for this pass.
        It runs over a store just built and again with writes pending,
        since which path serves a hop depends on that."""
        rng = random.Random(f"siblings:{seed}")
        state = f"warm:{state}"
        for i, q in enumerate(reads):
            s = gen.sibling(q, rng, graph)
            if s is not None:
                self.warm_check(db, state, seed, 30_000 + i, q, s)
            self.warm_limit_check(db, state, seed, 40_000 + i, q, rng)
        for i, q in enumerate(plain):
            self.warm_limit_check(db, state, seed, 50_000 + i, q, rng)

    def warm_new_type(self, db, seed, graph, plain):
        """The unordered limits once more while a relationship type the
        store has never built is pending: the store's tiers decline then,
        and a hop runs by the SQL statement the engine prepares and keeps
        for its shape.  The relationship is deleted afterwards; the next
        build clears what is left of it."""
        a, b = graph.ids["Person"][:2]
        _, err, lost = self.D.batch([cypher_sql(
            f"MATCH (a:Person {{id: {a}}}), (b:Person {{id: {b}}}) CREATE (a)-[:WARM_NEW]->(b)", {})])
        if err or lost:
            self.log(f"warm pass: the new relationship type was refused: {err}")
            return
        rng = random.Random(f"newtype:{seed}")
        try:
            for i, q in enumerate(plain):
                self.warm_limit_check(db, "warm:new type", seed, 60_000 + i, q, rng)
        finally:
            self.D.batch([cypher_sql("MATCH ()-[r:WARM_NEW]->() DELETE r", {})])

    def cold_read(self, db, settings, q):
        """A read in a session of its own, which has kept nothing."""
        sess = Session(db, settings, label="cold")
        try:
            return self.run_read(sess, q)[0]
        finally:
            sess.close()

    def warm_check(self, db, state, seed, idx, q, s):
        self.stats["warm"] += 1
        ordered = is_ordered(s)
        sides = [("defaults", self.D, []), ("fallback", self.F, self.fallback)]
        cold = [self.pool.submit(self.cold_read, db, st, s) for _, _, st in sides]
        for (name, sess, _), fut in zip(sides, cold):
            # the read and then its sibling, with literals and with parameters
            self.run_read(sess, q)
            inline = self.run_read(sess, s)[0]
            self.run_read(sess, q, params_mode=True)
            params = self.run_read(sess, s, params_mode=True)[0]
            want = fut.result()
            if inline.lost or params.lost or want.lost:
                self.report(db, state, seed, idx, s, f"warm session: lost connection ({name})",
                            inline if inline.lost else params, want)
                self.reconnect(db)
                return
            if inline.timeout or params.timeout or want.timeout:
                self.stats["timeouts"] += 1
                continue
            for how, got in (("literals", inline), ("parameters", params)):
                if differs(got, want, ordered):
                    self.report(db, state, seed, idx, s,
                                f"warm session differs from a new one ({name}, {how}; "
                                f"after: {q.render(False)[0][:300]})", got, want,
                                params_mode=how == "parameters")
                    break

    def warm_limit_check(self, db, state, seed, idx, q, rng):
        """A LIMIT with no order, after the same read under another count:
        as many rows as the count or the read allows, each one a row the
        unlimited read returns.  The two counts run in either order, one
        of them past what a path may fetch for the other."""
        variants = bare_limit_variants(q)
        if variants is None or getattr(q, "expect", None) is not None:
            return
        bare, full, limit = variants
        other = copy.deepcopy(bare)
        other.clauses[-1].limit = rng.choice([n for n in (2, 150, 700, 5000) if n != limit])
        first, second = (bare, other) if rng.random() < 0.7 else (other, bare)
        self.stats["warm_limit"] += 1
        want = self.cold_read(db, self.fallback, full)
        for name, sess in (("defaults", self.D), ("fallback", self.F)):
            self.run_read(sess, first)
            got = self.run_read(sess, second)[0]
            if got.lost or want.lost:
                self.report(db, state, seed, idx, second,
                            f"warm limit: lost connection ({name})", got, want)
                self.reconnect(db)
                return
            if got.timeout or want.timeout:
                self.stats["timeouts"] += 1
                return
            if got.err or want.err:
                if differs(got, want, False):
                    self.report(db, state, seed, idx, second,
                                f"warm limit: an error on one side only ({name})", got, want)
                continue
            expect = min(second.clauses[-1].limit, len(want.rows))
            if len(want.rows) > min(first.clauses[-1].limit, second.clauses[-1].limit):
                self.stats["warm_limit_binding"] += 1
            if len(got.rows) != expect or Counter(got.rows) - Counter(want.rows):
                self.report(db, state, seed, idx, second,
                            f"warm limit: {len(got.rows)} rows where {expect} were due, or a "
                            f"row the read does not return ({name}; after: "
                            f"{first.render(False)[0][:300]})", got, want)

    def health(self, db):
        lines, err, _ = self.D.batch(["SELECT delta_pending FROM pdb_graph_store_health()"])
        return lines[0] if lines else err

    def pass_over(self, db, state, seed, reads, writes):
        for i, q in enumerate(reads):
            self.check(db, state, seed, i, q)
        for i, q in enumerate(writes):
            self.check(db, state, seed, 10_000 + i, q)

    def union_pass(self, db, seed, unions):
        """Each UNION / UNION ALL against its branches run alone: their
        rows concatenated, or made distinct for UNION.  A branch that
        reuses an earlier branch's names answers as it does alone."""
        for i, q in enumerate(unions):
            self.union_check(db, seed, 20_000 + i, q)

    def union_check(self, db, seed, idx, q):
        self.stats["unions"] += 1
        got, _ = self.run_read(self.D, q)
        parts = [self.run_read(self.D, b)[0] for b in q.branches]
        if got.lost or any(p.lost for p in parts):
            self.report(db, "union", seed, idx, q, "union: lost connection", got, None)
            self.reconnect(db)
            return
        if got.timeout or any(p.timeout for p in parts):
            self.stats["timeouts"] += 1
            return
        if got.err or any(p.err for p in parts):
            if not (got.err and any(p.err for p in parts)):
                self.report(db, "union", seed, idx, q,
                            "union errs where its branches do not, or the reverse",
                            got, next((p for p in parts if p.err), None))
            return
        rows = [r for p in parts for r in p.rows]
        want = Outcome(rows=rows if q.union_all else sorted(set(rows)))
        if differs(got, want, False):
            self.report(db, "union", seed, idx, q,
                        "differs from the same question asked another way"
                        if getattr(q, "equiv", False)
                        else "union differs from its branches run alone",
                        got, want)

    def scoped_pass(self, db, seed, reads, scope=None):
        """Each read under each scope (or the one scope given), against
        the graph with the rows the scope hides deleted (rolled back)."""
        for entry in (SCOPES if scope is None else [SCOPES[scope]]):
            name, settings, node_vis, edge_vis, setup = scope_parts(entry)
            sess = Session(db, settings, label=f"scope:{name}")
            trim = setup + trim_sql(node_vis, edge_vis)
            # the scope's own settings again after the setup cleared any
            restore = [f"SET LOCAL {k} = {v}" for k, v in settings] if setup else []
            try:
                for i, q in enumerate(reads):
                    if q.write or self.known.get(q.render(False)[0], ("", ""))[1] == "skip":
                        continue
                    # a form a scope refuses by design (gen: q.unscoped)
                    if getattr(q, "unscoped", False):
                        continue
                    self.scoped_check(db, seed, i, q, name, sess, trim, setup + restore, restore)
            finally:
                sess.close()

    def scoped_check(self, db, seed, idx, q, name, sess, trim, setup=(), restore=()):
        self.stats["scoped"] += 1
        ordered = is_ordered(q)
        text, params = q.render(False)
        if setup:
            lines, err, lost = sess.batch(["BEGIN"] + list(setup)
                                          + [cypher_sql(text, params), "ROLLBACK"])
            scoped = outcome_of(lines, err, lost, q.bags())
        else:
            scoped, _ = self.run_read(sess, q)
        with TRIM_SLOTS:
            lines, err, lost = self.D.batch(["BEGIN"] + trim + [cypher_sql(text, params), "ROLLBACK"])
        trimmed = outcome_of(lines, err, lost, q.bags())
        with TRIM_SLOTS:
            # the trim's setup may clear a scope setting: the scope again
            lines, err, lost = sess.batch(["BEGIN"] + trim + list(restore)
                                          + [cypher_sql(text, params), "ROLLBACK"])
        both = outcome_of(lines, err, lost, q.bags())
        state = f"scope:{name}"
        if scoped.lost or trimmed.lost or both.lost:
            self.report(db, state, seed, idx, q, "scoped: lost connection", scoped, trimmed)
            self.reconnect(db)
            return
        if differs(scoped, trimmed, ordered):
            self.report(db, state, seed, idx, q,
                        "scoped differs from the graph without the hidden rows", scoped, trimmed)
        elif differs(both, trimmed, ordered):
            self.report(db, state, seed, idx, q,
                        "scoped on the trimmed graph differs (it filters what it should see)",
                        both, trimmed)
        else:
            self.scoped_bare_limit(db, seed, idx, q, name, sess, trim, setup)

    def scoped_bare_limit(self, db, seed, idx, q, name, sess, trim, setup):
        """A limited read without its order, under the scope: as many rows
        as the limit or the trimmed graph allows, each one a row the
        unlimited read returns on the trimmed graph."""
        variants = bare_limit_variants(q)
        if variants is None:
            return
        bare, full, limit = variants
        self.stats["scoped_bare_limit"] += 1
        btext, bparams = bare.render(False)
        ftext, fparams = full.render(False)
        lines, err, lost = sess.batch(["BEGIN"] + list(setup)
                                      + [cypher_sql(btext, bparams), "ROLLBACK"])
        got = outcome_of(lines, err, lost, bare.bags())
        with TRIM_SLOTS:
            lines, err, lost = self.D.batch(["BEGIN"] + trim + [cypher_sql(ftext, fparams), "ROLLBACK"])
        want = outcome_of(lines, err, lost, full.bags())
        state = f"scope:{name}"
        if got.lost or want.lost:
            self.report(db, state, seed, idx, bare, "scoped bare limit: lost connection", got, want)
            self.reconnect(db)
            return
        if got.timeout or want.timeout:
            self.stats["timeouts"] += 1
            return
        if got.err or want.err:
            if differs(got, want, False):
                self.report(db, state, seed, idx, bare,
                            "scoped bare limit: an error on one side only", got, want)
            return
        expect = min(limit, len(want.rows))
        if len(got.rows) != expect or Counter(got.rows) - Counter(want.rows):
            self.report(db, state, seed, idx, bare,
                        f"scoped bare limit: {len(got.rows)} rows where {expect} visible ones "
                        "were due, or a row the scope hides", got, want)

    def departed_pass(self, db, seed, reads):
        """Commit the departure of some nodes (DEPARTED_SQL), then each
        read at the defaults against its fallbacks, and against the graph
        with the departed nodes and their relationships deleted (rolled
        back): a relationship whose end left the graph must be as absent
        as a deleted one.  The sessions are the ones the earlier states
        used, so a plan or cache kept from before the departure is read
        too."""
        _, err, _ = self.D.batch([DEPARTED_SQL])
        if err:
            raise RuntimeError(f"departed: the departure failed: {err}")
        lines, _, _ = self.D.batch(["SELECT count(*) FROM pdb_default_graph_partial"])
        self.log(f"departed: marker rows {lines[0] if lines else '?'}")
        trim = trim_sql("{a}.in_default", "true")
        for i, q in enumerate(reads):
            if q.write or self.known.get(q.render(False)[0], ("", ""))[1] == "skip":
                continue
            self.check(db, "departed", seed, i, q)
            self.departed_check(db, seed, i, q, trim)

    def departed_check(self, db, seed, idx, q, trim):
        self.stats["departed"] += 1
        ordered = is_ordered(q)
        text, params = q.render(False)
        got, _ = self.run_read(self.D, q)
        with TRIM_SLOTS:
            lines, err, lost = self.D.batch(["BEGIN"] + trim + [cypher_sql(text, params), "ROLLBACK"])
        trimmed = outcome_of(lines, err, lost, q.bags())
        if got.lost or trimmed.lost:
            self.report(db, "departed", seed, idx, q, "departed: lost connection", got, trimmed)
            self.reconnect(db)
            return
        if got.timeout or trimmed.timeout:
            self.stats["timeouts"] += 1
            return
        if differs(got, trimmed, ordered):
            self.report(db, "departed", seed, idx, q,
                        "departed differs from the graph without the departed nodes",
                        got, trimmed)

    def named_pass(self, db, seed, reads, writes):
        """Commit the named graph (NAMED_SETUP) and a few nodes created in
        it after the build, then, with every session's graph set to it,
        each read and write at the defaults against its fallbacks, and
        each read against the default graph of the database trimmed to
        the named graph's members (rolled back)."""
        _, err, _ = self.D.batch(NAMED_SETUP)
        if err:
            raise RuntimeError(f"named: the setup failed: {err}")
        use = f"SET plexaridb.current_graph = '{NAMED_GRAPH}'"
        everyone = [self.D, self.F] + [x for _, x in self.extra]
        for sess in everyone:
            _, err, _ = sess.batch([use])
            if err:
                raise RuntimeError(f"named: the graph was refused: {err}")
        _, err, _ = self.D.batch([cypher_sql(
            "UNWIND range(1, 6) AS i CREATE (:Person {id: 900000 + i, k: i})"
            "-[:KNOWS]->(:Person {id: 900100 + i, k: i})", {})])
        if err:
            raise RuntimeError(f"named: the writes after the build failed: {err}")
        lines, _, _ = self.D.batch([
            f"SELECT count(*) || ' members, ' || count(*) FILTER (WHERE NOT n.in_default) "
            f"|| ' only there' FROM pdb_node_graphs g JOIN pdb_nodes n USING (node_id) "
            f"WHERE g.graph_id = {NAMED_GID}"])
        self.log(f"named: {lines[0] if lines else '?'}")
        trim = trim_sql(NAMED_NODE_VIS, NAMED_EDGE_VIS) + [
            "UPDATE pdb_nodes SET in_default = true WHERE NOT in_default",
            "UPDATE pdb_edges_topology SET in_default = true WHERE NOT in_default",
            "SET LOCAL plexaridb.current_graph = 'default'",
        ]
        try:
            for i, q in enumerate(reads + writes):
                if self.known.get(q.render(False)[0], ("", ""))[1] == "skip":
                    continue
                self.check(db, "named", seed, i, q)
                if not q.write:
                    self.named_check(db, seed, i, q, trim)
        finally:
            for sess in [self.D, self.F] + [x for _, x in self.extra]:
                sess.batch(["RESET plexaridb.current_graph"])
        # Inside a named graph the store names the nodes holding an id in
        # every graph: a pass in which it never did compared nothing of that.
        asked = self.coverage_by_state.get("named", {}).get("pdb_hot_id_probe_hits", 0)
        self.log(f"named: the store named an id's nodes for {asked} statements")
        if asked == 0 and len(reads) >= 100:
            self.log(f"FINDING named: the store was never asked: seed {seed}")
            self.findings.append({"kind": "named: the store was never asked", "seed": seed,
                                  "state": "named", "index": -1, "family": "-",
                                  "statement": "", "params": {}, "inline": "",
                                  "defaults": None, "fallback": None})

    def named_check(self, db, seed, idx, q, trim):
        self.stats["named"] += 1
        ordered = is_ordered(q)
        text, params = q.render(False)
        got, _ = self.run_read(self.D, q)
        with TRIM_SLOTS:
            lines, err, lost = self.D.batch(["BEGIN"] + trim + [cypher_sql(text, params), "ROLLBACK"])
        trimmed = outcome_of(lines, err, lost, q.bags())
        if got.lost or trimmed.lost:
            self.report(db, "named", seed, idx, q, "named: lost connection", got, trimmed)
            self.reconnect(db)
            for sess in [self.D, self.F] + [x for _, x in self.extra]:
                sess.batch([f"SET plexaridb.current_graph = '{NAMED_GRAPH}'"])
            return
        if got.timeout or trimmed.timeout:
            self.stats["timeouts"] += 1
            return
        if differs(got, trimmed, ordered):
            self.report(db, "named", seed, idx, q,
                        "named differs from the default graph of the members alone",
                        got, trimmed)

    def grants_pass(self, db, seed, reads, part=(0, 1)):
        """Each read as a role under the grant policies, the store's
        filter on and off, against the graph with the hidden rows deleted
        (rolled back).  The policies are switched off again after.  A part
        (k, n) runs the reads whose index is k modulo n, as a role of its
        own (roles are the cluster's, not the database's)."""
        k, n = part
        role = f"fastpath_grants_{seed}" + ("" if n == 1 else f"_{k}")
        # The grant policies are the enterprise extension's; the public tree
        # (core only) has none to run, and says so.
        lines, err, lost = self.D.batch(
            ["SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'"])
        if not err and not lost and any(l.strip() == "0" for l in lines):
            self.log("grants profile skipped: plexaridb_enterprise is not available here")
            return
        setup = [f"DROP ROLE IF EXISTS {role}", f"CREATE ROLE {role}",
                 "CREATE EXTENSION IF NOT EXISTS plexaridb_enterprise",
                 f"SELECT pdb_grant_tenant_access('{role}') IS NOT NULL"]
        setup += [f"SELECT pdb_grant_label('{role}', '{l}', 'SELECT') IS NOT NULL"
                  for l in GRANT_LABELS]
        setup += [f"SELECT pdb_grant_relationship('{role}', '{t}', 'SELECT') IS NOT NULL"
                  for t in GRANT_TYPES]
        setup += ["SELECT pdb_enable_graph_rls() IS NOT NULL"]
        _, err, lost = self.D.batch(setup)
        if err or lost:
            raise RuntimeError(f"grants profile setup: {err or 'connection lost'}")
        on = Session(db, [("role", role)], label="grants")
        off = Session(db, [("role", role), ("plexaridb.store_row_filter", "off")],
                      label="grants:sql")
        trim = trim_sql(*grant_vis())
        try:
            for i, q in enumerate(reads):
                if i % n != k:
                    continue
                if q.write or self.known.get(q.render(False)[0], ("", ""))[1] == "skip":
                    continue
                if getattr(q, "unscoped", False):
                    continue
                self.grants_check(db, seed, i, q, on, off, trim)
        finally:
            on.close()
            off.close()
            self.D.batch(["SELECT pdb_disable_graph_rls() IS NOT NULL",
                          f"DELETE FROM pdb_label_grants WHERE role_id::text = '{role}'",
                          f"DELETE FROM pdb_relationship_grants WHERE role_id::text = '{role}'",
                          f"DROP OWNED BY {role}", f"DROP ROLE {role}"])

    def grants_check(self, db, seed, idx, q, on, off, trim):
        self.stats["grants"] += 1
        ordered = is_ordered(q)
        text, params = q.render(False)
        store, _ = self.run_read(on, q)
        sql, _ = self.run_read(off, q)
        with TRIM_SLOTS:
            lines, err, lost = self.D.batch(["BEGIN"] + trim + [cypher_sql(text, params), "ROLLBACK"])
        trimmed = outcome_of(lines, err, lost, q.bags())
        if store.lost or sql.lost or trimmed.lost:
            self.report(db, "grants", seed, idx, q, "grants: lost connection", store, sql)
            self.reconnect(db)
            return
        if store.timeout or sql.timeout:
            self.stats["timeouts"] += 1
            return
        if differs(store, sql, ordered):
            self.report(db, "grants", seed, idx, q,
                        "grants: the store's filter differs from the SQL form", store, sql)
        elif differs(sql, trimmed, ordered):
            self.report(db, "grants", seed, idx, q,
                        "grants differ from the graph without the hidden rows", sql, trimmed)

    def login_pass(self, db, seed, reads, part=(0, 1)):
        """Each read as a login role under the core row policies: connected
        as the role with the store's filter on and off, and reached by SET
        ROLE from a superuser's session with the same scope, against the
        graph with the hidden rows deleted (rolled back, and run before the
        role's sessions open, so its pending deletes are no write the
        store's filter must wait for).  The tenant ids written
        here and the policies stay until the database is dropped, so this
        pass runs last; the role (the cluster's) is dropped after."""
        k, n = part
        role = f"fastpath_login_{seed}" + ("" if n == 1 else f"_{k}")
        mine = [q for i, q in enumerate(reads) if i % n == k and not q.write
                and self.known.get(q.render(False)[0], ("", ""))[1] != "skip"
                and not getattr(q, "unscoped", False)]
        sessions = []
        try:
            self.policy_setup(db, role, LOGIN_LABELS)
            trimmed = self.login_oracle(mine)
            login = Session(db, label="login", user=role)
            sessions.append(login)
            sql = Session(db, [("plexaridb.store_row_filter", "off")], label="login:sql", user=role)
            sessions.append(sql)
            switched = Session(db, [("plexaridb.tenant_id", f"'{LOGIN_TENANT}'"),
                                    ("plexaridb.allowed_labels", f"'{','.join(LOGIN_LABELS)}'"),
                                    ("role", role)], label="login:set-role")
            sessions.append(switched)
            # The same scope in a superuser's session, which row security
            # does not reach: the engine's own tenant and label filters
            # alone must hide what the policies hide, in each Cypher read
            # (the settings scope Cypher; a read written as SQL is the
            # policies' alone).
            alone = Session(db, [("plexaridb.tenant_id", f"'{LOGIN_TENANT}'"),
                                 ("plexaridb.allowed_labels", f"'{','.join(LOGIN_LABELS)}'")],
                            label="login:scope-alone")
            sessions.append(alone)
            before = [self.admitted(s) for s in (login, switched)]
            for i, (q, t) in enumerate(zip(mine, trimmed)):
                self.login_check(db, seed, i, q, login, sql, switched, alone, t)
            after = [self.admitted(s) for s in (login, switched)]
            for name, b, a in zip(("login", "set role"), before, after):
                self.log(f"login profile: the store's filter admitted {a - b} node(s) ({name})")
                if mine and a - b <= 0:
                    # nothing judged: the pass would compare the SQL form with itself
                    self.report(db, "login", seed, -1, mine[0],
                                f"login: the store's filter judged no node ({name})",
                                Outcome(rows=[str(a - b)]), None)
        finally:
            for s in sessions:
                s.close()
            self.D.batch(["SELECT pdb_disable_rls() IS NOT NULL",
                          f"DROP OWNED BY {role}", f"DROP ROLE IF EXISTS {role}"])

    def policy_setup(self, db, role, labels):
        """A login role holding the tenant (and the label list, when one
        is given) for this database, the tenant ids over the graph, the
        core row policies, and a store built over all of it."""
        setup = [f"DROP ROLE IF EXISTS {role}", f"CREATE ROLE {role} LOGIN",
                 f"ALTER ROLE {role} IN DATABASE {db} SET plexaridb.tenant_id = '{LOGIN_TENANT}'"]
        if labels:
            setup.append(f"ALTER ROLE {role} IN DATABASE {db} SET plexaridb.allowed_labels = "
                         f"'{','.join(labels)}'")
        setup += [f"SELECT pdb_grant_tenant_access('{role}') IS NOT NULL",
                  LOGIN_TENANTS_SQL,
                  "SELECT pdb_enable_rls() IS NOT NULL",
                  "SELECT pdb_graph_store_build() IS NOT NULL"]
        _, err, lost = self.D.batch(setup)
        if err or lost:
            raise RuntimeError(f"row-policy setup for {role}: {err or 'connection lost'}")

    def policies_pass(self, db, seed, reads, part=(0, 1)):
        """Each read as a login role under a hand-written node policy drawn
        by gen.policy_shapes (beside the core policies), with the store's
        filter on and off: the two must agree, whatever the policy's shape
        (a CASE, a sub-select, an arm that raises if it is evaluated).  The
        shapes whose index is k modulo n, one at a time; the policy and the
        role are dropped after."""
        k, n = part
        role = f"fastpath_policy_{seed}" + ("" if n == 1 else f"_{k}")
        mine = [q for q in reads if not q.write
                and self.known.get(q.render(False)[0], ("", ""))[1] != "skip"
                and not getattr(q, "unscoped", False)]
        shapes = [(i, kind, e) for i, (kind, e) in
                  enumerate(gen.policy_shapes(seed, self.args.policy_shapes)) if i % n == k]
        try:
            self.policy_setup(db, role, None)
            _, err, lost = self.D.batch(policy_membership_sql(role))
            if err or lost:
                raise RuntimeError(f"membership setup for {role}: {err or 'connection lost'}")
            for i, kind, expr in shapes:
                pol = f"fastpath_shape_{i}"
                _, err, lost = self.D.batch([f"DROP POLICY IF EXISTS {pol} ON pdb_nodes",
                                             f"CREATE POLICY {pol} ON pdb_nodes AS RESTRICTIVE "
                                             f"FOR SELECT USING ({expr})"])
                if err or lost:
                    raise RuntimeError(f"policy {i}: {err or 'connection lost'}")
                state = f"policy {i} ({kind})"
                self.log(f"{state}: {expr}")
                on = Session(db, label=f"policy:{i}", user=role)
                off = Session(db, [("plexaridb.store_row_filter", "off")],
                              label=f"policy:{i}:sql", user=role)
                try:
                    before = self.admitted(on)
                    for j, q in enumerate(mine):
                        self.policy_check(db, seed, state, j, q, on, off, expr)
                    self.log(f"{state}: the store's filter admitted "
                             f"{self.admitted(on) - before} node(s)")
                    self.forged_check(db, seed, state, on, expr)
                finally:
                    on.close()
                    off.close()
                    self.D.batch([f"DROP POLICY IF EXISTS {pol} ON pdb_nodes"])
        finally:
            self.D.batch(["SELECT pdb_disable_rls() IS NOT NULL",
                          f"DROP TABLE IF EXISTS {gen.POLICY_MEMBERS}",
                          "DROP FUNCTION IF EXISTS public.fastpath_hidden_label()",
                          "DROP FUNCTION IF EXISTS public.fastpath_tenant()",
                          f"DROP OWNED BY {role}", f"DROP ROLE IF EXISTS {role}"])

    def policy_check(self, db, seed, state, idx, q, on, off, expr):
        self.stats["policies"] += 1
        ordered = is_ordered(q)
        store, _ = self.run_read(on, q)
        sql, _ = self.run_read(off, q)
        if store.lost or sql.lost:
            self.report(db, state, seed, idx, q, "policy: lost connection", store, sql)
            raise RuntimeError("policy shapes: lost a role's connection")
        if store.timeout or sql.timeout:
            self.stats["timeouts"] += 1
            return
        if differs(store, sql, ordered):
            self.report(db, state, seed, idx, q,
                        f"policy: the store's filter differs from the SQL form under {expr}",
                        store, sql)

    def forged_check(self, db, seed, state, sess, expr, sample=200, per_form=2):
        """Deletes by a map naming a node the policy hides (gen.forged_delete),
        as the policy role, each rolled back: the answer must be the one the
        same form gives an id that does not exist.  The hidden nodes are the
        first of the lowest ids the superuser reads and the role does not."""
        lines, err, lost = self.D.batch([f"SELECT node_id FROM pdb_nodes ORDER BY node_id LIMIT {sample}"])
        if err or lost:
            raise RuntimeError(f"{state}: the node ids: {err or 'connection lost'}")
        ids = [int(x) for x in lines]
        seen, err, lost = sess.batch([f"SELECT node_id FROM pdb_nodes WHERE node_id = ANY "
                                      f"(ARRAY[{','.join(map(str, ids)) or 'NULL'}]::bigint[])"])
        if err or lost:
            raise RuntimeError(f"{state}: the role's node ids: {err or 'connection lost'}")
        hidden = [i for i in ids if str(i) not in set(seen)][:per_form]
        self.log(f"{state}: forged deletes of {len(hidden)} hidden node(s)")
        for form in range(len(gen.FORGED_DELETE_FORMS)):
            absent = gen.forged_delete(form, gen.ABSENT_ID)
            want = self.run_write_answer(sess, absent)
            for k, hid in enumerate(hidden):
                self.stats["forged"] += 1
                q = gen.forged_delete(form, hid)
                got = self.run_write_answer(sess, q)
                if got.lost or want.lost:
                    self.report(db, state, seed, form, q, "policy: lost connection", got, want)
                    raise RuntimeError("forged deletes: lost the role's connection")
                if differs(got, want, False):
                    self.report(db, state, seed, form * per_form + k, q,
                                f"policy: a delete naming a node hidden under {expr} answers "
                                f"otherwise than one naming no node", got, want)

    def run_write_answer(self, sess, q):
        """A write's answer alone, in a transaction rolled back."""
        text, params = q.render(False)
        lines, err, lost = sess.batch(["BEGIN", cypher_sql(text, params), "ROLLBACK"])
        return outcome_of(lines, err, lost, q.bags())

    def admitted(self, sess):
        """The nodes the store's row filter has admitted in this session."""
        lines, err, _ = sess.batch(
            ["SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint"])
        if err or not lines:
            raise RuntimeError(f"session {sess.label}: {err or 'no tally'}")
        return int(lines[0])

    def login_oracle(self, reads, chunk=5):
        """Each read on the graph with every row the policies hide deleted,
        as the superuser: chunk reads to a transaction, each rolled back
        (the trim's locks are released between them); a read that errs is
        rolled back to its savepoint."""
        out = []
        for c in range(0, len(reads), chunk):
            with TRIM_SLOTS:
                _, err, lost = self.D.batch(["BEGIN"] + trim_sql(*login_vis()))
                if err or lost:
                    self.D.batch(["ROLLBACK"])
                    raise RuntimeError(f"login profile trim: {err or 'connection lost'}")
                try:
                    for q in reads[c:c + chunk]:
                        lines, err, lost = self.D.batch(["SAVEPOINT fp_login", read_sql(q),
                                                         "ROLLBACK TO SAVEPOINT fp_login"])
                        if lost:
                            raise RuntimeError("login profile: lost the connection on the trimmed graph")
                        out.append(outcome_of(lines, err, lost, q.bags()))
                finally:
                    self.D.batch(["ROLLBACK"])
        return out

    def login_check(self, db, seed, idx, q, login, sql, switched, alone, trimmed):
        self.stats["login"] += 1
        ordered = is_ordered(q)
        store, _ = self.run_read(login, q)
        off, _ = self.run_read(sql, q)
        via, _ = self.run_read(switched, q)
        bare, _ = self.run_read(alone, q)
        if store.lost or off.lost or via.lost or bare.lost:
            self.report(db, "login", seed, idx, q, "login: lost connection", store, off)
            raise RuntimeError("login profile: lost a role's connection")
        if store.timeout or off.timeout or via.timeout or bare.timeout or trimmed.timeout:
            self.stats["timeouts"] += 1
            return
        if differs(store, off, ordered):
            self.report(db, "login", seed, idx, q,
                        "login: the store's filter differs from the SQL form", store, off)
        elif differs(via, off, ordered):
            self.report(db, "login", seed, idx, q,
                        "login: the role reached by SET ROLE differs from the login", via, off)
        elif differs(off, trimmed, ordered):
            self.report(db, "login", seed, idx, q,
                        "login differs from the graph without the hidden rows", off, trimmed)
        elif not getattr(q, "sql", False) and differs(bare, trimmed, ordered):
            self.report(db, "login", seed, idx, q,
                        "login: the scope without row security differs from the graph "
                        "without the hidden rows", bare, trimmed)

    def commit_writes(self, qs):
        n_ok = 0
        for q in qs:
            text, params = q.render(False)
            _, err, lost = self.D.batch([cypher_sql(text, params)])
            if lost:
                raise RuntimeError("lost the connection committing writes")
            n_ok += err is None
        return n_ok

    def seed(self, seed, piece=None):
        """One seed's states in order, in one database; or, with a piece
        (a state, and for scoped and grants a part of it), that state alone
        in a database of its own, after the commits the states before it
        make, in the same order (a piece's answers are the chain's)."""
        a = self.args
        self.cur_seed = seed if piece is None else f"{seed} {piece_name(piece)}"
        db = f"fastpath_diff_{seed}" + ("" if piece is None else f"_{piece_name(piece, '_')}")
        kind = None if piece is None else piece[0]

        def runs(st):
            return st in states and (kind is None or kind == st)

        def reaches(st):
            return kind is None or STATE_ORDER.index(kind) >= STATE_ORDER.index(st)
        graph = gen.Graph(seed, a.scale)
        qg = gen.QueryGen(graph, seed)
        reads = [qg.read() for _ in range(a.reads)]
        writes = [qg.write() for _ in range(a.writes)]
        commits = [qg.write() for _ in range(a.commits)]
        commits2 = [qg.write() for _ in range(a.commits)]
        edge_commits = [qg.edge_write() for _ in range(a.commits // 2)]
        reads += [qg.vector_read() for _ in range(a.vector_reads)]
        reads += [qg.membership() for _ in range(a.membership_reads)]
        reads += [qg.middle_count() for _ in range(a.middle_reads)]
        reads += [qg.rel_pred_count() for _ in range(a.rel_pred_reads)]
        reads += [qg.not_pattern() for _ in range(a.not_pattern_reads)]
        reads += [qg.clause_share() for _ in range(a.share_reads)]
        reads += [qg.limit_chain() for _ in range(a.limit_chain_reads)]
        reads += [qg.shadow_sort() for _ in range(a.shadow_reads)]
        reads += [qg.tier_shapes() for _ in range(a.tier_reads)]

        closing = [qg.closing_pred() for _ in range(a.closing_reads)]
        reads += closing

        unions = [qg.union_read() for _ in range(a.union_reads)]
        unions += [qg.optional_where_read() for _ in range(a.optional_where_reads)]
        reads += unions
        id_sql = [qg.id_sql() for _ in range(a.id_sql_reads)]
        walks = [qg.anchor_walk() for _ in range(a.anchor_walk_reads)]
        reads += id_sql
        reads += [qg.label_or() for _ in range(a.label_or_reads)]
        reads += walks
        # the warm-session pass's own, from a generator of their own
        plain = [qg.plain_limit() for _ in range(a.warm_limit_reads)]
        # the login profile's own: counts and PageRank, drawn last
        policy = [qg.policy_read() for _ in range(a.policy_reads)]
        # the named profile's own, from a generator of its own whose anchors
        # are the named graph's members, those only it holds drawn twice as
        # often: a read anchored on a node the graph does not hold answers
        # nothing on every path
        named_gen = gen.QueryGen(named_members(graph), seed + 1000)
        named_reads = [named_gen.read() for _ in range(a.scoped_reads)]
        named_writes = [named_gen.write() for _ in range(a.scoped_reads // 4)]
        # the store layouts read these too: whether a fast path answers
        # them or hands them on depends on what the build wrote
        layout_extra = id_sql + walks
        self.log(f"seed {seed}: {len(graph.nodes)} nodes, {len(graph.edges)} edges; "
                 f"{len(reads)} reads, {len(writes)} writes")
        self.extra_specs = [] if a.no_below else [("below", BELOW)]
        if a.subsets:
            rng = random.Random(f"subsets:{seed}")
            for i in range(a.subsets):
                pick = [(n, v) for n, v in self.fallback if rng.random() < 0.3]
                pick += [(n, v) for n, v in self.fast if rng.random() < 0.5]
                self.extra_specs.append((f"s{i}", pick))
                self.log(f"subset s{i}: {', '.join(n for n, _ in pick)}")
        # a database left behind by a failed setup keeps its delta slot
        # until it is dropped, and the pieces after it find the pool full
        try:
            self.create_db(db, graph)
            self.sessions(db)
        except BaseException:
            self.close_sessions()
            if not a.keep_db:
                psql_once("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE);\n")
            raise
        states = set(a.states.split(","))
        try:
            if runs("fresh"):
                self.pass_over(db, "fresh", seed, reads, writes)
                self.union_pass(db, seed, unions)
                self.warm_pass(db, seed, graph, reads[:a.warm_reads], plain, "fresh")
            if runs("scoped"):
                self.scoped_pass(db, seed, reads[:a.scoped_reads] + closing,
                                 None if kind is None else piece[1])
            if runs("grants"):
                self.grants_pass(db, seed, reads[:a.scoped_reads] + closing,
                                 (0, 1) if kind is None else piece[1])
            elif "grants" in states and kind is not None and reaches("grants"):
                # the grants pass leaves the enterprise extension created
                self.D.batch(["DO $$ BEGIN IF EXISTS (SELECT 1 FROM pg_available_extensions "
                              "WHERE name = 'plexaridb_enterprise') THEN "
                              "CREATE EXTENSION IF NOT EXISTS plexaridb_enterprise; END IF; END $$"])
            if "edges" in states and reaches("edges"):
                ok = self.commit_writes(edge_commits)
                self.log(f"{ok} of {len(edge_commits)} edge writes committed; "
                         f"delta pending {self.health(db)}")
            if runs("edges"):
                self.pass_over(db, "edges", seed, reads, [])
            if states & {"overlay", "rebuilt", "layouts"} and reaches("overlay"):
                ok = self.commit_writes(commits)
                self.log(f"{ok} of {len(commits)} writes committed; delta pending {self.health(db)}")
            if runs("overlay"):
                self.pass_over(db, "overlay", seed, reads, writes)
                self.warm_pass(db, seed, graph, reads[:a.warm_reads], plain, "overlay")
                self.warm_new_type(db, seed, graph, plain)
            if states & {"rebuilt", "layouts"} and reaches("rebuilt"):
                self.D.batch(["SELECT pdb_graph_store_build() IS NOT NULL"])
                self.log(f"rebuilt; delta pending {self.health(db)}")
            if runs("rebuilt"):
                self.pass_over(db, "rebuilt", seed, reads, [])
            for name, value in (self.build if runs("layouts") else []):
                self.commit_writes(commits2[:max(1, len(commits2) // len(self.build))])
                _, err, _ = self.D.batch([f"SET {name} = {value}",
                                          "SELECT pdb_graph_store_build() IS NOT NULL",
                                          f"RESET {name}"])
                if err:
                    self.log(f"layout {name}={value}: build refused: {err}")
                    continue
                self.reconnect(db)
                self.log(f"layout {name}={value} built")
                self.pass_over(db, f"layout:{name}={value}", seed,
                               reads[:a.layout_reads] + layout_extra, [])
            if runs("login"):
                self.login_pass(db, seed, reads[:a.scoped_reads] + closing + policy,
                                (0, 1) if kind is None or piece[1] is None else piece[1])
            if runs("policies"):
                self.policies_pass(db, seed, reads[:a.policy_shape_reads] + policy[:5],
                                   (0, 1) if kind is None or piece[1] is None else piece[1])
            if runs("departed"):
                self.departed_pass(db, seed, reads[:a.scoped_reads] + closing)
            elif "departed" in states and runs("named"):
                # a piece of its own: the chain's departures come first
                self.D.batch([DEPARTED_SQL])
            if runs("named"):
                self.named_pass(db, seed, named_reads + reads[:a.scoped_reads] + closing,
                                named_writes)
            self.D.batch(["SELECT pdb_graph_store_build() IS NOT NULL"])
        finally:
            self.close_sessions()
            if not a.keep_db:
                psql_once("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE);\n")

    def merge(self, other):
        """Fold another seed's run into this one, for one report."""
        self.stats.update(other.stats)
        self.both_errors.update(other.both_errors)
        for k, t in other.both_error_text.items():
            self.both_error_text.setdefault(k, t)
        self.coverage.update(other.coverage)
        for st, c in other.coverage_by_state.items():
            self.coverage_by_state.setdefault(st, Counter()).update(c)
        self.findings += other.findings
        self.slow = sorted(self.slow + other.slow, reverse=True)[:20]
        self.known_seen |= other.known_seen
        self.generated |= other.generated
        self.counters = self.counters or other.counters
        self.started = min(self.started, other.started)

    # -- the report
    def summary(self):
        el = time.time() - self.started
        s = self.stats
        print()
        new = [f for f in self.findings if not f.get("held")]
        print(f"fastpath-diff: {s['statements']} statements ({s['reads']} reads, {s['writes']} writes, "
              f"{s['scoped']} scoped reads, {s['grants']} reads under grants, {s['login']} as a login under row policies, {s['policies']} under drawn node policies, {s['unions']} unions against their branches, {s['warm']} siblings and {s['warm_limit']} unordered limits in a session that had seen the shape) "
              f"in {el:.0f}s; {s['both_error']} errored on both sides, {s['timeouts']} timed out, "
              f"{s['skipped']} skipped, {s['known_answers']} checked against a known answer; "
              f"{len(new)} finding(s), "
              f"{len(self.findings) - len(new)} held out (test/fastpath/known.txt)")
        gone = [t for t in self.known if t in self.generated and t not in self.known_seen]
        for t in gone:
            print(f"fastpath-diff: no longer differs -- remove it from known.txt "
                  f"({self.known[t][0]}): {t}")
        if self.both_errors:
            print("errored on both sides, by family and error:")
            for (fam, e), n in self.both_errors.most_common():
                print(f"  {n:>5}  {fam}: {e}")
                print(f"         {self.both_error_text[(fam, e)][:150]}")
        print("coverage (statements each tier served, at the defaults):")
        for c in self.counters:
            n = self.coverage.get(c, 0)
            print(f"  {c:<34} {n:>6}{'   UNCOVERED' if n == 0 else ''}")
        print("slowest statements:")
        for t, st, sd, i, fam, txt in self.slow[:8]:
            print(f"  {t:6.1f}s  seed {sd} {st} #{i} {fam}: {txt[:150]}")
        report = {"stats": dict(s), "elapsed_s": round(el, 1),
                  "slowest": [dict(seconds=round(t, 2), state=st, seed=sd, index=i, family=fam,
                                   statement=txt) for t, st, sd, i, fam, txt in self.slow],
                  "coverage": {c: self.coverage.get(c, 0) for c in self.counters},
                  "coverage_by_state": {k: dict(v) for k, v in self.coverage_by_state.items()},
                  "both_errors": [dict(family=fam, error=e, statements=n,
                                       statement=self.both_error_text[(fam, e)])
                                  for (fam, e), n in self.both_errors.most_common()],
                  "findings": self.findings, "args": vars(self.args)}
        (self.out / "report.json").write_text(json.dumps(report, indent=1, sort_keys=True))
        for f in new:
            print(f"FINDING {f['kind']} [{f['state']}, seed {f['seed']}, {f['family']}]")
            print(f"  statement: {f['statement']}  params={f['params']}")
            if f.get("minimized"):
                print(f"  minimized: {f['minimized']}  params={f.get('minimized_params')}")
            if f.get("switches"):
                print(f"  switches:  {', '.join(f['switches'])}")
            print(f"  defaults:  {json.dumps(f['defaults'])[:400]}")
            print(f"  fallback:  {json.dumps(f['fallback'])[:400]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seeds", default=",".join(map(str, GATE_SEEDS)))
    ap.add_argument("--reads", type=int, default=220, help="read statements per seed")
    ap.add_argument("--vector-reads", type=int, default=40,
                    help="vector-search statements per seed, drawn after the rest")
    ap.add_argument("--membership-reads", type=int, default=30,
                    help="IN over short and long lists and float literals against "
                         "stored floats, per seed (gen.membership, its own generator)")
    ap.add_argument("--middle-reads", type=int, default=20,
                    help="two-hop counts grouped by the middle node per seed")
    ap.add_argument("--rel-pred-reads", type=int, default=20,
                    help="one-hop counts under a WHERE on the relationship's id or type per seed")
    ap.add_argument("--not-pattern-reads", type=int, default=30,
                    help="pattern predicates with maps and labels on a bound node, the "
                         "pushed anti-join and closure forms, per seed (gen.not_pattern)")
    ap.add_argument("--share-reads", type=int, default=20,
                    help="two relationships of one MATCH clause per seed (comma patterns, "
                         "a walk beside a hop); the ones binding one twice know their answer")

    ap.add_argument("--limit-chain-reads", type=int, default=20,
                    help="a LIMIT over a chain whose first hops mostly lead nowhere, "
                         "counted against the whole pattern, per seed (gen.limit_chain, "
                         "its own generator, a known answer)")
    ap.add_argument("--id-sql-reads", type=int, default=30,
                    help="a pattern node under id(x) [NOT] IN pdb_sql(...), counted, "
                         "aggregated or returned, per seed (gen.id_sql, its own generator)")
    ap.add_argument("--label-or-reads", type=int, default=30,
                    help="a label disjunction on a node a hop reaches against its WHERE "
                         "form, per seed (gen.label_or, its own generator, a known answer)")
    ap.add_argument("--anchor-walk-reads", type=int, default=30,
                    help="variable-length walks from anchors that reach one another, "
                         "counted distinct, per seed (gen.anchor_walk, its own generator; "
                         "also read in every store layout)")
    ap.add_argument("--tier-reads", type=int, default=20,
                    help="the top-N degree, GAI hub and aggregate tree shapes per seed")
    ap.add_argument("--shadow-reads", type=int, default=20,
                    help="ORDER BY ... LIMIT over aliases that shadow pattern variables per seed")
    ap.add_argument("--closing-reads", type=int, default=20,
                    help="two-hop chains closed by a WHERE pattern per seed (also scoped)")

    ap.add_argument("--union-reads", type=int, default=20,
                    help="UNIONs of branches that reuse their names, checked against the "
                         "branches alone, per seed")
    ap.add_argument("--optional-where-reads", type=int, default=12,
                    help="OPTIONAL MATCHes with a WHERE on the input variable, checked "
                         "against the same question as a pattern comprehension, per seed")
    ap.add_argument("--warm-reads", type=int, default=120,
                    help="reads whose sibling (the same shape, other constants) runs in a "
                         "session that has seen the shape, against a new session")
    ap.add_argument("--warm-limit-reads", type=int, default=40,
                    help="plain hops under a LIMIT with no order, each run under two counts "
                         "in one session")
    ap.add_argument("--writes", type=int, default=25, help="rolled-back writes per state")
    ap.add_argument("--commits", type=int, default=40, help="writes committed for the overlay")
    ap.add_argument("--layout-reads", type=int, default=60,
                    help="reads in each store-layout pass (the first N of the seed's reads)")
    ap.add_argument("--scale", type=float, default=1.0)
    ap.add_argument("--subsets", type=int, default=0,
                    help="extra sessions, each with a random subset of the switches")
    ap.add_argument("--campaign", type=int, default=0,
                    help="seconds: run fresh seeds from --seeds' first until the time is up")
    ap.add_argument("--out", default=str(HERE / "results"))
    ap.add_argument("--known", default=str(HERE / "known.txt"),
                    help="held-out findings; '' for none")
    ap.add_argument("--scoped-reads", type=int, default=80,
                    help="reads run under each scope in the scoped profile")
    ap.add_argument("--states",
                    default="fresh,scoped,grants,edges,overlay,rebuilt,layouts,login,policies,"
                            "departed,named",
                    help="which passes to run (fresh, scoped, grants, edges, overlay, rebuilt, "
                         "layouts, login, policies, departed, named)")
    ap.add_argument("--policy-shapes", type=int, default=13,
                    help="hand-written node policies per seed (gen.policy_shapes)")
    ap.add_argument("--policy-shape-reads", type=int, default=40,
                    help="reads run under each policy shape (the first N of the seed's reads)")
    ap.add_argument("--policy-reads", type=int, default=20,
                    help="counts and PageRank top-k per seed, read in the login profile only "
                         "(gen.policy_read)")
    ap.add_argument("--no-below", action="store_true",
                    help="skip the session with only the count tier and native chain off")
    ap.add_argument("--jobs", type=int, default=2,
                    help="seeds (or with --split, pieces) run side by side")
    ap.add_argument("--split", action="store_true",
                    help="each state of each seed (scoped by scope, grants and login in parts) in a "
                         "database of its own, after the commits the states before it make")
    ap.add_argument("--keep-db", action="store_true")
    ap.add_argument("--no-shrink", action="store_true",
                    help="report a finding without naming its switch or shrinking it")
    ap.add_argument("--shrink-seconds", type=int, default=60,
                    help="time spent shrinking one finding")
    args = ap.parse_args()
    manifest = load_manifest()
    seeds = [int(x) for x in args.seeds.split(",") if x]
    run = Run(args, manifest)
    errors = []

    took = []

    def one(seed, piece=None):
        r = Run(args, manifest)
        t0 = time.time()
        try:
            r.seed(seed, piece)
        except Exception as e:                      # report what ran
            errors.append(f"seed {seed}{'' if piece is None else ' ' + piece_name(piece)}: {e!r}")
        took.append((time.time() - t0, seed, "" if piece is None else piece_name(piece)))
        return r

    def pieces_report():
        # the step's wall time is its longest piece's at the least
        print("slowest pieces:")
        for t, sd, pc in sorted(took, reverse=True)[:8]:
            print(f"  {t:6.1f}s  seed {sd} {pc}")

    if args.split and args.campaign:
        ap.error("--split runs the gate's seeds; a campaign runs whole seeds")
    if args.split:
        work = [(sd, pc) for sd in seeds for pc in pieces_of(set(args.states.split(",")))]
        # longest first; of one piece, the later seed (the larger graph here)
        work.sort(key=lambda w: (-PIECE_SECONDS.get(piece_name(w[1]), 0), -w[0]))
        with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
            for r in list(ex.map(lambda w: one(*w), work)):
                run.merge(r)
        run.summary()
        pieces_report()
        for e in errors:
            print(f"fastpath-diff: harness error: {e}", file=sys.stderr)
        if errors:
            return 2
        return 1 if any(not f.get("held") for f in run.findings) else 0

    # seeds run side by side, each in its own database and sessions
    batches = ([seeds] if not args.campaign else
               ([seeds[0] + i for i in range(k, k + args.jobs)] for k in range(0, 1 << 30, args.jobs)))
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        for batch in batches:
            for r in list(ex.map(one, batch)):
                run.merge(r)
            if not args.campaign or time.time() - run.started >= args.campaign or errors:
                break
    run.summary()
    for e in errors:
        print(f"fastpath-diff: harness error: {e}", file=sys.stderr)
    if errors:
        return 2
    return 1 if any(not f.get("held") for f in run.findings) else 0


if __name__ == "__main__":
    sys.exit(main())
