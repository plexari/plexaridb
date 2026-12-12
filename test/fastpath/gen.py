# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Seeded generators for the fast-path differential: a small graph shaped
for the paths the engine's switches select, and Cypher statements built
from parts the shrinker can remove one at a time.

Everything here is deterministic in its seed.  Nothing here talks to a
database; fastpath_diff.py runs what this module builds.
"""

from __future__ import annotations

import zlib
import json
import random

# ---------------------------------------------------------------------------
# The schema.  Labels name node types (a node's first label is its type).
# Person, Post and Tag nodes carry one label each, as most tiers that read
# the store require; a few City nodes carry a second label, so City does not.
# ---------------------------------------------------------------------------

EXTRA_LABEL = {"City": "Capital"}
RELS = [
    # type, source label, destination label
    ("KNOWS", "Person", "Person"),
    ("LIKES", "Person", "Post"),
    ("CREATED", "Person", "Post"),
    ("HAS_TAG", "Post", "Tag"),
    ("LIVES_IN", "Person", "City"),
    ("REPLY_OF", "Post", "Post"),
]
SELF_TYPED = ["KNOWS", "REPLY_OF"]
NODE_PROPS = {
    "Person": ["id", "k", "name", "f", "b", "born", "tags"],
    "Post": ["id", "k", "len", "lang", "f", "created"],
    "Tag": ["id", "name"],
    "City": ["id", "name"],
}
INT_PROPS = {"id", "k", "born", "len", "created", "w", "since", "at"}
# Persons whose id property is another person's node id (see Graph).
ID_COLLISIONS = 40
EDGE_PROPS = {"KNOWS": ["w", "since"], "LIKES": ["at", "w"], "CREATED": [], "HAS_CREATOR": [],
              "HAS_TAG": [], "LIVES_IN": [], "REPLY_OF": ["w"]}
NAMES = ["ann", "bob", "cid", "dee", "eve", "fay", "gus", "hal", "ida", "jo"]
LANGS = ["en", "fr", "de"]

# The store registrations the graph declares before its first build: hot
# properties, typed columns, a node index and hot edge properties.
REGISTRATIONS = [
    "SELECT pdb_store_register_hot_property('id', 'Person')",
    "SELECT pdb_store_register_hot_property('k', 'Person')",
    "SELECT pdb_store_register_hot_property('id', 'Post')",
    "SELECT pdb_store_register_hot_property('created', 'Post')",
    "SELECT pdb_store_register_node_column('Person', 'name', 'str')",
    "SELECT pdb_store_register_node_column('Person', 'born', 'int64')",
    "SELECT pdb_store_register_node_column('Tag', 'name', 'interned')",
    "SELECT pdb_store_register_node_index('Post', 'len', 'int64')",
    "SELECT pdb_store_register_hot_edge_property('w', 'KNOWS')",
    "SELECT pdb_store_register_hot_edge_property('at', 'LIKES')",
    # A uniqueness constraint (each tag's id is its own): a MERGE on it
    # finds its node through the constraint's keys (w_merge_set_rows).
    "SELECT pdb_cypher('CREATE CONSTRAINT fp_tag_id FOR (n:Tag) REQUIRE n.id IS UNIQUE') IS NOT NULL",
]

# Ids the write statements create start here, past every loaded id.
NEW_ID_BASE = 10_000_000


def sql_text(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def json_text(v) -> str:
    import json
    return json.dumps(v, sort_keys=True)


class Graph:
    """The generated graph: nodes and edges as rows, and the property ids
    of each label, which the query generator anchors on."""

    def __init__(self, seed: int, scale: float = 1.0):
        rng = random.Random(f"graph:{seed}")
        self.seed = seed
        self.nodes: list[tuple[int, list[str], dict]] = []
        self.edges: list[tuple[int, int, int, str, dict]] = []
        self.ids: dict[str, list[int]] = {}
        node_of: dict[str, list[int]] = {}
        sizes = {"Person": int(300 * scale), "Post": int(900 * scale),
                 "Tag": 30, "City": 12}
        nid = 0
        for label, n in sizes.items():
            node_of[label] = []
            self.ids[label] = []
            for _ in range(n):
                nid += 1
                pid = nid * 3 + 1000          # the id property, not the node id
                # The first persons' id properties are other persons' node
                # ids, reversed: {id: N} names one person by its property
                # and another by its node id -- the property must win.
                if label == "Person" and nid <= ID_COLLISIONS:
                    pid = ID_COLLISIONS + 1 - nid
                props = self._node_props(rng, label, pid)
                labels = [label]
                # City and Tag nodes each draw for a second label; only a
                # City takes one.
                roll = rng.random() if label in ("City", "Tag") else 1.0
                if label in EXTRA_LABEL and roll < 0.08:
                    labels.append(EXTRA_LABEL[label])
                self.nodes.append((nid, labels, props))
                node_of[label].append(nid)
                self.ids[label].append(pid)
        self.max_node_id = nid
        # Vectors, from a stream of their own (the rest of the graph draws
        # the same values with or without them): every Person and Post
        # holds one as the property `emb` and, equal, as its stored
        # embedding -- the vector search ranks the stored embeddings, the
        # Sort it stands in for reads the property.  The search is held off
        # by default (switches.txt: exempt off), so the gate runs these
        # shapes as the scan and the Sort on both legs.  Cities lie near the
        # axes the queries favour, so another label's nodes compete for the
        # k nearest.
        vrng = random.Random(f"vectors:{seed}")
        for _nid, labels_, props_ in self.nodes:
            if labels_[0] in ("Person", "Post"):
                vec = [0.0, 0.0, 0.0]
                while sum(x * x for x in vec) < 0.04:
                    vec = [round(vrng.uniform(-1, 1), 3) for _ in range(3)]
                props_["emb"] = vec
            elif labels_[0] == "City":
                vec = [round(vrng.uniform(-0.05, 0.05), 3) for _ in range(3)]
                vec[vrng.randrange(3)] = round(vrng.uniform(0.9, 1.0), 3)
                props_["emb"] = vec
        # Maps, from a stream of their own as well: some persons hold `m`,
        # a map (nested at times).  An inline map or a WHERE equality over
        # it, or over a person's `tags` list, compares by equality, where
        # containment would read {a: 1} into {a: 1, b: 0} and [3, 1] into
        # [1, 2, 3].
        mrng = random.Random(f"maps:{seed}")
        for _nid, labels_, props_ in self.nodes:
            if labels_[0] == "Person" and mrng.random() < 0.4:
                m = {"a": mrng.randrange(3)}
                if mrng.random() < 0.5:
                    m["b"] = mrng.randrange(2)
                if mrng.random() < 0.2:
                    m["c"] = {"x": mrng.randrange(2)}
                props_["m"] = m
        self.held = {key: [props[key] for _, labels, props in self.nodes
                           if labels[0] == "Person" and props.get(key)]
                     for key in ("tags", "m")}
        self.tag_names = sorted({props["name"] for _, labels, props in self.nodes
                                 if labels[0] == "Tag"})
        self.city_names = sorted({props["name"] for _, labels, props in self.nodes
                                  if labels[0] == "City"})

        eid = 0

        def edge(src, dst, etype):
            nonlocal eid
            eid += 1
            self.edges.append((eid, src, dst, etype, self._edge_props(rng, etype)))

        persons, posts = node_of["Person"], node_of["Post"]
        hubs = rng.sample(persons, 4)
        self.hubs = [h for h in hubs]
        # A hub is named by its id property, which the hub tier resolves
        # to the node through the store's id column.
        self.hub_ids = [self.nodes[h - 1][2]["id"] for h in hubs]
        for p in persons:
            deg = 120 if p in hubs else min(int(rng.expovariate(1 / 4)), 30)
            for q in rng.sample(persons, min(deg, len(persons))):
                edge(p, q, "KNOWS")
        for p in rng.sample(persons, 3):                  # self-loops
            edge(p, p, "KNOWS")
        for _ in range(12):                               # parallel edges
            e = rng.choice([x for x in self.edges if x[3] == "KNOWS"])
            edge(e[1], e[2], "KNOWS")
        like_hubs = rng.sample(persons, 3)
        for p in persons:
            deg = 60 if p in like_hubs else int(rng.expovariate(1 / 4))
            for q in rng.sample(posts, min(deg, len(posts))):
                edge(p, q, "LIKES")
        for q in posts:
            edge(rng.choice(persons), q, "CREATED")
            for t in rng.sample(node_of["Tag"], rng.choice([0, 1, 1, 2, 3])):
                edge(q, t, "HAS_TAG")
        for p in persons:
            if rng.random() < 0.95:
                edge(p, rng.choice(node_of["City"]), "LIVES_IN")
        for i, q in enumerate(posts):
            if i > 0 and rng.random() < 0.4:
                edge(q, posts[rng.randrange(i)], "REPLY_OF")
        # Each post also points at its creator, LDBC's direction for the
        # creator hop; mirrored from CREATED, drawing nothing from the seed.
        for e_ in [x for x in self.edges if x[3] == "CREATED"]:
            eid += 1
            self.edges.append((eid, e_[2], e_[1], "HAS_CREATOR", {}))
        self.max_edge_id = eid

    @staticmethod
    def _node_props(rng, label, pid):
        p = {"id": pid}

        def maybe(key, value, present=0.85):
            r = rng.random()
            if r < present:
                p[key] = value
            elif r < present + 0.03:
                p[key] = None                     # a JSON null written by SQL

        if label in ("Person", "Post"):
            k = rng.randrange(10)
            p["k"] = str(k) if rng.random() < 0.01 else k     # a mistyped value
            maybe("f", round(rng.uniform(0, 100), 2), 0.7)
        if label == "Person":
            maybe("name", rng.choice(NAMES), 0.9)
            p["b"] = rng.random() < 0.5
            maybe("born", rng.randrange(1950, 2006))
            if rng.random() < 0.3:
                p["tags"] = [rng.randrange(20) for _ in range(rng.randrange(4))]
        elif label == "Post":
            p["len"] = rng.randrange(500)
            maybe("lang", rng.choice(LANGS), 0.8)
            p["created"] = rng.randrange(1000)
        elif label == "Tag":
            p["name"] = f"t{pid % 97}"
        elif label == "City":
            p["name"] = rng.choice(NAMES).upper() + str(pid % 7)
        return p

    @staticmethod
    def _edge_props(rng, etype):
        p = {}
        for key in EDGE_PROPS[etype]:
            if rng.random() < 0.8:
                p[key] = rng.randrange(10) if key == "w" else rng.randrange(1000)
        return p

    def load_sql(self, batch: int = 500) -> list[str]:
        """INSERT statements that load the graph, in batches."""
        out = []
        for i in range(0, len(self.nodes), batch):
            rows = ", ".join(
                f"({nid}, {sql_text(labels[0])}, ARRAY[{', '.join(sql_text(l) for l in labels)}], "
                f"{sql_text(json_text(props))}::jsonb)"
                for nid, labels, props in self.nodes[i:i + batch])
            out.append("INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES " + rows)
        for i in range(0, len(self.edges), batch):
            rows = ", ".join(
                f"({eid}, {src}, {dst}, {sql_text(etype)}, {sql_text(json_text(props))}::jsonb)"
                for eid, src, dst, etype, props in self.edges[i:i + batch])
            out.append("INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES " + rows)
        vecs = [(nid, props["emb"]) for nid, _labels, props in self.nodes if "emb" in props]
        for i in range(0, len(vecs), batch):
            rows = ", ".join(
                f"({nid}, ARRAY[{', '.join(repr(x) for x in vec)}]::real[])"
                for nid, vec in vecs[i:i + batch])
            out.append("INSERT INTO pdb_node_embeddings (nid, embedding) VALUES " + rows)
        return out


# ---------------------------------------------------------------------------
# Statement parts.  A statement is a list of clauses; each clause holds
# lists the shrinker may remove elements from.  A token tree is a str, a
# Lit, or a list of token trees; a Lit renders inline or as a parameter.
# ---------------------------------------------------------------------------


class Lit:
    __slots__ = ("v",)

    def __init__(self, v):
        self.v = v


def lit_text(v) -> str:
    if v is None:
        return "null"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    if isinstance(v, str):
        return "'" + v.replace("\\", "\\\\").replace("'", "\\'") + "'"
    if isinstance(v, list):
        return "[" + ", ".join(lit_text(x) for x in v) + "]"
    if isinstance(v, dict):
        return "{" + ", ".join(f"{k}: {lit_text(x)}" for k, x in v.items()) + "}"
    raise TypeError(v)


def cy_eq(a, b):
    """Cypher's `=`: True, False or None (unknown).  Numbers compare by
    value across integer and float, a number never equals a string or a
    boolean, lists element by element and maps member by member, a null
    anywhere in them unknown unless another pair already differs."""
    if a is None or b is None:
        return None
    if isinstance(a, bool) or isinstance(b, bool):
        return a == b if isinstance(a, bool) and isinstance(b, bool) else False
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b
    if isinstance(a, str) and isinstance(b, str):
        return a == b
    if isinstance(a, list) and isinstance(b, list):
        pairs = list(zip(a, b)) if len(a) == len(b) else None
    elif isinstance(a, dict) and isinstance(b, dict):
        pairs = [(a[k], b[k]) for k in a] if set(a) == set(b) else None
    else:
        return False
    if pairs is None:
        return False
    unknown = False
    for x, y in pairs:
        r = cy_eq(x, y)
        if r is False:
            return False
        unknown = unknown or r is None
    return None if unknown else True


def cy_in(x, lst):
    """Cypher's `x IN lst`: `=` against each element, three-valued."""
    if x is None:
        return None if lst else False
    unknown = False
    for e in lst:
        r = cy_eq(x, e)
        if r is True:
            return True
        unknown = unknown or r is None
    return None if unknown else False


class Ctx:
    def __init__(self, params_mode: bool):
        self.params_mode = params_mode
        self.params: dict = {}

    def lit(self, v) -> str:
        if not self.params_mode:
            return lit_text(v)
        name = f"p{len(self.params)}"
        self.params[name] = v
        return "$" + name


def R(t, ctx: Ctx) -> str:
    if isinstance(t, str):
        return t
    if isinstance(t, Lit):
        return ctx.lit(t.v)
    if isinstance(t, (list, tuple)):
        return "".join(R(x, ctx) for x in t)
    return t.render(ctx)


class NodeP:
    def __init__(self, var="", labels=None, props=None):
        self.var = var
        self.labels = list(labels or [])
        self.props = list(props or [])           # [(key, token tree)]

    def render(self, ctx):
        s = self.var + "".join(":" + l for l in self.labels)
        if self.props:
            s += " {" + ", ".join(f"{k}: {R(v, ctx)}" for k, v in self.props) + "}"
        return "(" + s + ")"


class RelP:
    def __init__(self, var="", types=None, direction="->", varlen=None, props=None):
        self.var = var
        self.types = list(types or [])
        self.direction = direction               # '->', '<-', '-'
        self.varlen = varlen                     # None or text after '*'
        self.props = list(props or [])

    def render(self, ctx):
        inner = self.var
        if self.types:
            inner += ":" + "|".join(self.types)
        if self.varlen is not None:
            inner += "*" + self.varlen
        if self.props:
            inner += " {" + ", ".join(f"{k}: {R(v, ctx)}" for k, v in self.props) + "}"
        left = "<-" if self.direction == "<-" else "-"
        right = "->" if self.direction == "->" else "-"
        return left + ("[" + inner + "]" if inner else "") + right


class PathP:
    def __init__(self, elems, pvar="", func=""):
        self.elems = elems                       # NodeP, RelP, NodeP, ...
        self.pvar = pvar
        self.func = func                         # '' or 'shortestPath' ...

    def render(self, ctx):
        body = "".join(e.render(ctx) for e in self.elems)
        if self.func:
            body = f"{self.func}({body})"
        return (self.pvar + " = " if self.pvar else "") + body


class Match:
    def __init__(self, paths, where=None, optional=False, shortest_k=0):
        self.paths = paths
        self.where = list(where or [])           # conjuncts, token trees
        self.optional = optional
        self.shortest_k = shortest_k             # > 0: MATCH SHORTEST k

    def render(self, ctx):
        s = ("OPTIONAL MATCH " if self.optional else "MATCH ")
        if self.shortest_k:
            s += f"SHORTEST {self.shortest_k} "
        s += ", ".join(p.render(ctx) for p in self.paths)
        if self.where:
            s += " WHERE " + " AND ".join("(" + R(w, ctx) + ")" for w in self.where)
        return s


class SharedLit:
    """A literal that renders as one parameter however often it appears,
    so two calls that name it read the same value in both modes."""
    __slots__ = ("v", "name")

    def __init__(self, v, name):
        self.v = v
        self.name = name

    def render(self, ctx):
        if not ctx.params_mode:
            return lit_text(self.v)
        ctx.params[self.name] = self.v
        return "$" + self.name


class Item:
    # kind: scalar node rel list bag map path; a bag is a list whose order
    # the language leaves open (collect without an ORDER BY feeding it)
    def __init__(self, expr, alias, kind="scalar", desc=False):
        self.expr = expr
        self.alias = alias
        self.kind = kind
        self.desc = desc


class Proj:
    def __init__(self, head, items, distinct=False, where=None, order=None,
                 skip=None, limit=None):
        self.head = head                         # 'WITH' or 'RETURN'
        self.items = items
        self.distinct = distinct
        self.where = list(where or [])
        self.order = order                       # None, 'all', or [(tokens, desc)]
        self.skip = skip
        self.limit = limit

    def render(self, ctx):
        parts = []
        for it in self.items:
            e = R(it.expr, ctx)
            parts.append(e if e == it.alias else f"{e} AS {it.alias}")
        s = self.head + (" DISTINCT " if self.distinct else " ") + ", ".join(parts)
        keys = []
        if self.order == "all":
            for it in self.items:
                if it.kind == "node":
                    keys.append(f"{it.alias}.id" + (" DESC" if it.desc else ""))
                elif it.kind == "rel":
                    keys.append(f"id({it.alias})" + (" DESC" if it.desc else ""))
                elif it.kind == "scalar":
                    keys.append(it.alias + (" DESC" if it.desc else ""))
        elif self.order:
            keys = [R(t, ctx) + (" DESC" if d else "") for t, d in self.order]
        if keys:
            s += " ORDER BY " + ", ".join(keys)
        if self.skip is not None:
            s += f" SKIP {self.skip}"
        if self.limit is not None:
            s += f" LIMIT {self.limit}"
        if self.where:
            s += " WHERE " + " AND ".join("(" + R(w, ctx) + ")" for w in self.where)
        return s


class Clause:
    """A clause the shrinker treats as a unit (UNWIND, CALL, SET, ...)."""

    def __init__(self, tokens):
        self.tokens = tokens

    def render(self, ctx):
        return R(self.tokens, ctx)


class Query:
    def __init__(self, family, clauses, write=False):
        self.family = family
        self.clauses = clauses
        self.write = write

    def render(self, params_mode=False):
        ctx = Ctx(params_mode)
        text = " ".join(c.render(ctx) for c in self.clauses)
        return text, ctx.params

    def bags(self) -> set:
        last = self.clauses[-1]
        if isinstance(last, Proj):
            return {it.alias for it in last.items if it.kind == "bag"}
        return set()

    # -- shrinking: every way to make the statement one part smaller
    def smaller(self):
        import copy
        n = len(self.clauses)
        for i in range(1, n - 1):                      # drop a middle clause
            q = copy.deepcopy(self)
            del q.clauses[i]
            yield q
        for i, c in enumerate(self.clauses):
            for path in _clause_lists(c):
                for j in range(len(path[1])):
                    q = copy.deepcopy(self)
                    lst = _clause_lists(q.clauses[i])[path[0]][1]
                    if path[2] and len(lst) <= 1:
                        continue
                    del lst[j]
                    yield q
            if isinstance(c, Match):
                for pi, p in enumerate(c.paths):
                    if len(p.elems) > 3:               # drop the last hop
                        q = copy.deepcopy(self)
                        del q.clauses[i].paths[pi].elems[-2:]
                        yield q
                    for ei, e in enumerate(p.elems):
                        if isinstance(e, NodeP) and (e.labels or e.props):
                            if e.props:
                                q = copy.deepcopy(self)
                                q.clauses[i].paths[pi].elems[ei].props.pop()
                                yield q
                            if e.labels:
                                q = copy.deepcopy(self)
                                q.clauses[i].paths[pi].elems[ei].labels.pop()
                                yield q
                        if isinstance(e, RelP) and e.varlen is not None:
                            q = copy.deepcopy(self)
                            q.clauses[i].paths[pi].elems[ei].varlen = None
                            yield q
            if isinstance(c, Proj):
                if c.limit is not None or c.skip is not None:
                    q = copy.deepcopy(self)
                    q.clauses[i].limit = q.clauses[i].skip = None
                    yield q
                if c.distinct:
                    q = copy.deepcopy(self)
                    q.clauses[i].distinct = False
                    yield q


def _clause_lists(c):
    """(index, list, keep_one) for each list in a clause the shrinker may
    take an element from."""
    if isinstance(c, Match):
        return [(0, c.where, False)]
    if isinstance(c, Proj):
        return [(0, c.items, True), (1, c.where, False)]
    return []


# ---------------------------------------------------------------------------
# The statement generator.
# ---------------------------------------------------------------------------


def _lits(t, out, seen):
    """Every literal under a clause, each once however often it is named."""
    if isinstance(t, (Lit, SharedLit)):
        if id(t) not in seen:
            seen.add(id(t))
            out.append(t)
    elif isinstance(t, (list, tuple)):
        for x in t:
            _lits(x, out, seen)
    elif hasattr(t, "__dict__"):
        for x in vars(t).values():
            _lits(x, out, seen)


def _other_value(v, rng, pools):
    """A value of the same type as v and another content: the next whole
    number or so, another word of the vocabulary v comes from, a list of
    another length.  A boolean, a null and a word of no known vocabulary
    stay as they are."""
    if v is None or isinstance(v, bool):
        return v
    if isinstance(v, int):
        return max(0, v + rng.choice([-3, -1, 1, 2, 7]))
    if isinstance(v, float):
        return round(v + rng.choice([-10.5, 0.5, 12.5]), 1)
    if isinstance(v, str):
        for pool in pools:
            if v in pool and len(pool) > 1:
                return rng.choice([w for w in pool if w != v])
        return v
    if isinstance(v, list):
        out = [_other_value(x, rng, pools) for x in v]
        if out and all(isinstance(x, int) and not isinstance(x, bool) for x in out):
            # a list of whole numbers stays one, a member longer or shorter
            if rng.random() < 0.5:
                out.append(max(out) + 1)
            elif len(out) > 1:
                out.pop()
        return out
    if isinstance(v, dict):
        return {k: _other_value(x, rng, pools) for k, x in v.items()}
    return v


def sibling(q: "Query", rng, graph: "Graph"):
    """The same read with other constants: every literal another value of
    its type, and a LIMIT another count.  The two statements have one
    shape, and written with parameters one text, so whatever the engine
    keeps for a shape between statements of a session (a plan, a prepared
    statement, a row limit worked out from the first count) is offered to
    the second.  A LIMIT changes only under an ORDER BY over every column,
    where any count cuts the same sequence of rows.  None for a write, a
    statement written as SQL, one that carries its own answer, and one
    with nothing to change."""
    import copy
    if q.write or getattr(q, "sql", False) or getattr(q, "expect", None) is not None:
        return None
    s = copy.deepcopy(q)
    pools = [NAMES, LANGS, [w[:1] for w in NAMES], [w[:1] for w in LANGS],
             graph.tag_names, graph.city_names]
    found: list = []
    _lits(s.clauses, found, set())
    shared: dict = {}                    # a shared literal's name -> its new value
    for lit in found:
        if isinstance(lit, SharedLit):
            if lit.name not in shared:
                shared[lit.name] = _other_value(lit.v, rng, pools)
            lit.v = shared[lit.name]
        else:
            lit.v = _other_value(lit.v, rng, pools)
    for c in s.clauses:
        if (isinstance(c, Proj) and c.limit is not None and c.order == "all"
                and all(it.kind in ("scalar", "node", "rel") for it in c.items)):
            c.limit = rng.choice([n for n in (1, 4, 30, 150, 700) if n != c.limit])
    if s.render(False)[0] == q.render(False)[0]:
        return None
    return s


class QueryGen:
    def __init__(self, graph: Graph, seed: int):
        self.g = graph
        self.rng = random.Random(f"queries:{seed}")
        self.crng = random.Random(f"containers:{seed}")
        self.brng = random.Random(f"bare:{seed}")
        self.srng = random.Random(f"subq:{seed}")
        self.mrng = random.Random(f"membership:{seed}")
        self.idrng = random.Random(f"whereid:{seed}")
        self.frng = random.Random(f"frontierwhere:{seed}")
        self.new_id = NEW_ID_BASE + seed * 100_000
        self._vn = 0
        self.reads = [
            (self.chain, 6), (self.optional, 3), (self.with_continue, 4),
            (self.unwind_anchor, 3), (self.pattern_pred, 4),
            (self.pattern_count, 3), (self.meet, 2),
            (self.varlen, 4), (self.shortest, 2), (self.closure, 2),
            (self.latest, 2), (self.topk, 3), (self.counts, 3),
            (self.call_sub, 2), (self.comprehension, 2),
            (self.distinct_limit, 3), (self.or_filter, 2), (self.prop_flow, 4),
            (self.cotag, 2),
            # shapes that tiers reading the store answer, at times with a part
            # that makes them decline
            (self.bound_dst, 1), (self.frontier_count, 3), (self.chain_fusion, 2),
            (self.topk_hop, 3), (self.degree2, 2), (self.fof, 3), (self.hub, 1),
            (self.hot_id, 2), (self.ic9, 3), (self.pcomp, 2), (self.reverse, 1),
            (self.closure2, 2),
        ]
        self.writes = [
            (self.w_create, 2), (self.w_create_edge, 2), (self.w_set, 3),
            (self.w_remove, 2), (self.w_delete_edge, 2), (self.w_detach, 1),
            (self.w_merge, 2), (self.w_foreach, 2), (self.w_varlen_set, 2), (self.w_set_rows, 2),
            (self.w_merge_set_rows, 2), (self.w_merge_path_rows, 2),
            (self.w_post, 3),
        ]

    # -- helpers
    def var(self, prefix):
        """A variable name no other part of the statement uses."""
        self._vn += 1
        return f"{prefix}{self._vn}"

    def pick(self, weighted):
        total = sum(w for _, w in weighted)
        r = self.rng.uniform(0, total)
        for f, w in weighted:
            r -= w
            if r <= 0:
                return f
        return weighted[-1][0]

    def anchor_id(self, label):
        if self.rng.random() < 0.05:
            return 999_999_999                           # no such node
        return self.rng.choice(self.g.ids[label])

    def fresh(self):
        self.new_id += 1
        return self.new_id

    def container(self, key):
        """A list or map some person holds under key: as held, or cut to
        its first entry, or (a list) reversed -- containment and equality
        disagree on the last two."""
        crng = self.crng
        v = crng.choice(self.g.held[key])
        r = crng.random()
        if isinstance(v, list):
            if r < 0.3 and len(v) > 1:
                return list(reversed(v))
            if r < 0.5:
                return v[:1]
            return list(v)
        if r < 0.4 and len(v) > 1:
            return {k: v[k] for k in list(v)[:1]}
        return dict(v)

    def subq_where(self, v, label):
        """A typed comparison on a subquery body's end node: a property
        against a literal of its type or of another (an integer against a
        float or a string, a string against a number), negated at times."""
        s = self.srng
        props = {"Person": [("k", "i"), ("born", "i"), ("f", "f"), ("name", "s")],
                 "Post": [("k", "i"), ("len", "i"), ("f", "f"), ("lang", "s")],
                 "Tag": [("name", "s"), ("id", "i")],
                 "City": [("name", "s"), ("id", "i")]}.get(label, [("id", "i")])
        key, kind = s.choice(props)
        op = s.choice(["=", "<>", "<", ">", "<=", ">="])
        r = s.random()
        if kind == "s":
            vocab = NAMES if key == "name" else LANGS
            val = s.choice(vocab) if r < 0.7 else s.randrange(10)
        elif kind == "f":
            val = round(s.uniform(0, 100), 1) if r < 0.6 else s.randrange(100)
        else:
            lo, hi = {"k": (0, 10), "born": (1950, 2006), "len": (0, 500)}.get(key, (1000, 5000))
            n = s.randrange(lo, hi)
            val = n if r < 0.6 else (float(n) if r < 0.8 else str(n))
        cmp = [f"{v}.{key} {op} ", Lit(val)]
        return ["NOT (", cmp, ")"] if s.random() < 0.2 else cmp

    def subq_body_where(self, v, rel, other):
        """Sometimes, an EXISTS / COUNT body on (v) with a typed WHERE on its
        end node, in place of a bare pattern; None otherwise."""
        s = self.srng
        if other is None or s.random() >= 0.5:
            return None
        end = f"(sq:{other})" if s.random() < 0.6 else "(sq)"
        head = "MATCH " if s.random() < 0.6 else ""
        body = [f"{{ {head}({v}){rel}{end} WHERE ", self.subq_where("sq", other), " }"]
        form = s.choice(["EXISTS", "NOT EXISTS", "COUNT"])
        if form == "COUNT":
            return ["COUNT "] + body + [f" {s.choice(['>', '=', '<'])} ", Lit(s.randrange(0, 4))]
        return [f"{form} "] + body

    def container_prop(self, label):
        """Sometimes, a person's inline (key, list-or-map literal)."""
        if label != "Person" or self.crng.random() >= 0.08:
            return None
        key = self.crng.choice(["tags", "m"])
        return (key, Lit(self.container(key)))

    def rel_from(self, label, allow_any=True):
        """A (type, direction, other label) hop from a node of `label`."""
        opts = []
        for t, s, d in RELS:
            if s == label:
                opts.append((t, "->", d))
            if d == label:
                opts.append((t, "<-", s))
        if not opts or (allow_any and self.rng.random() < 0.04):
            return None, "-", None
        t, direction, other = self.rng.choice(opts)
        if self.rng.random() < 0.15:
            direction = "-"
        return t, direction, other

    def node_pred(self, v, label):
        p = self._node_pred(v, label)
        if label == "Person" and self.crng.random() < 0.06:
            key = self.crng.choice(["tags", "m"])
            op = "=" if self.crng.random() < 0.8 else "<>"
            return [f"{v}.{key} {op} ", Lit(self.container(key))]
        bare = self.bare_pred(v, label)
        return bare or p

    def bare_pred(self, v, label):
        """Sometimes, a property read as a predicate, negated at times.  Only
        the boolean `b` stands bare (null on a node without it): a number or
        a string standing as a predicate is Cypher's type error, raised for
        the rows a plan reads, and plans read different rows -- one anchored
        on an id never evaluates the predicate on another node.  The draws
        that once named a number or a string name `b` or test the drawn
        property for null instead, chosen from a hash of the item so the
        stream, and every other draw of the seed, stays as it was."""
        s = self.brng
        if s.random() >= 0.05:
            return None
        keys = {"Person": ["b", "b", "b", "k", "name"],
                "Post": ["k", "lang"]}.get(label or "", ["name"])
        key = s.choice(keys)
        neg = "NOT " if s.random() < 0.3 else ""
        if key == "b":
            return [neg + f"{v}.b"]
        if zlib.crc32(f"{v} {label} {key}".encode()) % 2 == 0:
            return [neg + f"{v}.b"]
        return [neg + f"({v}.{key} IS NULL)"]

    def _node_pred(self, v, label):
        rng = self.rng
        props = NODE_PROPS.get(label or "Person", NODE_PROPS["Person"])
        key = rng.choice(props)
        r = rng.random()
        if key in ("id",):
            return [f"{v}.id ", rng.choice(["=", "<", ">=", "<>"]), " ",
                    Lit(self.anchor_id(label) if label in self.g.ids else rng.randrange(1000, 5000))]
        if key in INT_PROPS:
            lo = {"k": 10, "born": 2006, "len": 500, "created": 1000}.get(key, 10)
            base = {"born": 1950}.get(key, 0)
            if r < 0.15:
                return [f"{v}.{key} IN ", Lit(sorted(rng.sample(range(base, base + lo), 3)))]
            if r < 0.25:
                return [f"{v}.{key} IS ", rng.choice(["NULL", "NOT NULL"])]
            if r < 0.3:
                return [f"{v}.{key} % 2 = ", Lit(rng.randrange(2))]
            return [f"{v}.{key} ", rng.choice(["=", "<", ">", "<=", ">=", "<>"]), " ",
                    Lit(base + rng.randrange(lo))]
        if key in ("name", "lang"):
            vocab = NAMES if key == "name" else LANGS
            if r < 0.3:
                return [f"{v}.{key} STARTS WITH ", Lit(rng.choice(vocab)[:1])]
            if r < 0.4:
                return [f"{v}.{key} IS NULL"]
            return [f"{v}.{key} = ", Lit(rng.choice(vocab))]
        if key == "f":
            return [f"{v}.f ", rng.choice(["<", ">"]), " ", Lit(round(rng.uniform(0, 100), 1))]
        if key == "b":
            return [f"{v}.b = ", Lit(rng.random() < 0.5)]
        if key == "tags":
            return [Lit(rng.randrange(20)), f" IN {v}.tags"]
        return [f"{v}.{key} IS NOT NULL"]

    def rel_pred(self, r, etype):
        keys = EDGE_PROPS.get(etype or "", []) or ["w"]
        key = self.rng.choice(keys)
        if key == "w":
            return [f"{r}.w ", self.rng.choice(["=", "<", ">="]), " ", Lit(self.rng.randrange(10))]
        return [f"{r}.{key} > ", Lit(self.rng.randrange(1000))]

    def some_preds(self, scope, n_max=2):
        out = []
        for _ in range(self.rng.randrange(n_max + 1)):
            v, (kind, label) = self.rng.choice(list(scope.items()))
            if kind == "node":
                p = self.node_pred(v, label)
                if self.rng.random() < 0.15:
                    p = ["NOT (", p, ")"]
                elif self.rng.random() < 0.15:
                    p = ["(", p, ") OR (", self.node_pred(v, label), ")"]
                out.append(p)
            elif kind == "rel":
                out.append(self.rel_pred(v, label))
        return out

    def chain_path(self, start_var, start_label, hops, scope, anchor_p=0.5,
                   named_rel_p=0.4, dst_label_p=0.7, allow_varlen=False):
        rng = self.rng
        first = NodeP(start_var, [start_label] if start_label else [])
        if start_label and rng.random() < anchor_p:
            first.props.append(("id", Lit(self.anchor_id(start_label))))
        cp = self.container_prop(start_label)
        if cp:
            first.props.append(cp)
        elems = [first]
        scope[start_var] = ("node", start_label)
        label = start_label
        for h in range(hops):
            t, direction, other = self.rel_from(label or "Person")
            rv = self.var("r") if rng.random() < named_rel_p else ""
            varlen = None
            if allow_varlen and t in SELF_TYPED and rng.random() < 0.3:
                varlen = rng.choice(["1..2", "1..3", "2", "0..2", "..2"])
            rel = RelP(rv, [t] if t else [], direction, varlen)
            nv = self.var("n")
            dst = NodeP(nv, [other] if other and rng.random() < dst_label_p else [])
            if other and rng.random() < 0.1:
                k = rng.choice(["k", "id"] if other in ("Person", "Post") else ["id"])
                dst.props.append((k, Lit(self.anchor_id(other) if k == "id" else rng.randrange(10))))
            cp = self.container_prop(other)
            if cp:
                dst.props.append(cp)
            elems += [rel, dst]
            if rv:
                scope[rv] = ("rels" if varlen is not None else "rel", t)
            scope[nv] = ("node", other)
            label = other
        return PathP(elems)

    def scalar_items(self, scope, n, agg=False):
        """Return items over the scope; aggregates when agg."""
        rng = self.rng
        items = []
        nodes = [(v, l) for v, (k, l) in scope.items() if k == "node"]
        rels = [(v, l) for v, (k, l) in scope.items() if k == "rel"]
        for i in range(n):
            alias = f"c{i}"
            v, label = rng.choice(nodes)
            key = rng.choice(NODE_PROPS.get(label or "Person", ["id"]))
            if rels and rng.random() < 0.2:
                rv, rt = rng.choice(rels)
                items.append(Item(f"{rv}.{rng.choice(EDGE_PROPS.get(rt or '', []) or ['w'])}", alias))
                continue
            if agg and rng.random() < 0.6:
                f = rng.choice(["count(*)", f"count({v})", f"count(DISTINCT {v})",
                                f"sum({v}.k)", f"min({v}.{key})", f"max({v}.{key})",
                                f"avg({v}.f)", f"count({v}.{key})"])
                # Now and then the aggregate takes the name of a variable of
                # the pattern (RETURN a.k AS c0, count(*) AS a): a tier that
                # writes an output into the slot of the variable its alias
                # names puts it over a sibling's.  Chosen by the item's
                # text, not the random stream, so a seed's other draws stay.
                if v not in {it.alias for it in items} and \
                        zlib.crc32(f"{f} {v} {i}".encode()) % 5 == 0:
                    alias = v
                items.append(Item(f, alias))
            else:
                items.append(Item(f"{v}.{key}", alias))
        return items

    def finish(self, scope, family, clauses, allow_rich=True):
        """A RETURN over the scope: grouping keys and aggregates, perhaps
        DISTINCT, perhaps ORDER BY every column with SKIP/LIMIT."""
        rng = self.rng
        limited = rng.random() < 0.35
        agg = rng.random() < 0.5
        items = self.scalar_items(scope, rng.randrange(1, 4), agg=agg)
        nodes = [v for v, (k, _) in scope.items() if k == "node"]
        if allow_rich and not limited and rng.random() < 0.35:
            v = rng.choice(nodes)
            r = rng.random()
            if r < 0.3:
                items.append(Item(v, "x", "node"))
            elif r < 0.5:
                items.append(Item(f"{v}{{.id, .k, .name}}", "x", "map"))
            elif r < 0.7 and agg:
                items.append(Item(f"collect({v}.id)", "x", "bag"))
            elif r < 0.85:
                items.append(Item(f"labels({v})", "x", "list"))
            else:
                rels = [rv for rv, (k, _) in scope.items() if k == "rel"]
                if rels:
                    items.append(Item(rng.choice(rels), "x", "rel"))
        distinct = (not agg) and rng.random() < 0.25
        p = Proj("RETURN", items, distinct=distinct)
        if limited:
            p.order = "all"
            for it in items:
                it.desc = rng.random() < 0.4
            p.limit = rng.choice([1, 3, 5, 10, 25])
            if rng.random() < 0.3:
                p.skip = rng.choice([1, 2, 5])
        elif rng.random() < 0.2:
            p.order = "all"
        return Query(family, clauses + [p])

    # -- read families
    def chain(self):
        scope = {}
        label = self.rng.choice(["Person", "Person", "Post", "Tag", None])
        hops = self.rng.randrange(1, 5)
        path = self.chain_path("a", label, hops, scope, anchor_p=0.6,
                               allow_varlen=self.rng.random() < 0.2)
        if not path.elems[0].props and hops > 3:
            for e in path.elems[-2:]:
                scope.pop(e.var, None)
            del path.elems[-2:]
        m = Match([path], self.some_preds(scope))
        return self.finish(scope, "chain", [m])

    def optional(self):
        scope = {}
        label = self.rng.choice(["Person", "Post"])
        m = Match([self.chain_path("a", label, self.rng.randrange(0, 2), scope, anchor_p=0.6)],
                  self.some_preds(scope, 1))
        sub = {}
        last = [v for v, (k, _) in scope.items() if k == "node"][-1]
        p2 = self.chain_path(last, scope[last][1], self.rng.randrange(1, 3), sub, anchor_p=0)
        p2.elems[0] = NodeP(last)
        scope.update({k: v for k, v in sub.items() if k != last})
        om = Match([p2], self.some_preds({k: v for k, v in sub.items() if k != last}, 1), optional=True)
        return self.finish(scope, "optional", [m, om])

    def with_continue(self):
        rng = self.rng
        scope = {}
        m = Match([self.chain_path("a", "Person", rng.randrange(1, 3), scope, anchor_p=0.5)],
                  self.some_preds(scope, 1))
        keep = "a"
        others = [v for v, (k, _) in scope.items() if k == "node" and v != "a"]
        agg_v = rng.choice(others) if others else "a"
        w_items = [Item("a", "a", "node"),
                   Item(rng.choice([f"count({agg_v})", f"count(DISTINCT {agg_v})",
                                    f"sum({agg_v}.k)", f"max({agg_v}.id)"]), "c")]
        w = Proj("WITH", w_items)
        if rng.random() < 0.4:
            w.where = [["c ", rng.choice([">", ">=", "<"]), " ", Lit(rng.randrange(1, 6))]]
        if rng.random() < 0.4:
            w.order = "all"
            for it in w_items:
                it.desc = rng.random() < 0.5
            w.limit = rng.choice([1, 5, 20])
        nscope = {keep: ("node", "Person"), "c": ("scalar", None)}
        p2 = self.chain_path(keep, "Person", rng.randrange(1, 3), nscope, anchor_p=0)
        p2.elems[0] = NodeP(keep)
        m2 = Match([p2], self.some_preds({k: v for k, v in nscope.items() if v[0] != "scalar"}, 1))
        q = self.finish({k: v for k, v in nscope.items() if v[0] != "scalar"},
                        "with_continue", [m, w, m2])
        q.clauses[-1].items.append(Item("c", "cw"))
        if q.clauses[-1].order == "all":
            q.clauses[-1].items[-1].desc = rng.random() < 0.5
        return q

    def unwind_anchor(self):
        rng = self.rng
        label = rng.choice(["Person", "Post"])
        ids = [self.anchor_id(label) for _ in range(rng.randrange(1, 6))]
        u = Clause(["UNWIND ", Lit(ids), " AS x"])
        scope = {}
        style = rng.random()
        path = self.chain_path("a", label, rng.randrange(0, 3), scope, anchor_p=0)
        where = self.some_preds(scope, 1)
        if style < 0.5:
            path.elems[0].props = [("id", "x")]
        elif style < 0.8:
            where.append(["a.id = x"])
        else:
            u = Clause(["WITH ", Lit(ids), " AS xs"])
            where.append(["a.id IN xs"])
        q = self.finish(scope, "unwind_anchor", [u, Match([path], where)])
        return q

    def pattern_pred(self):
        rng = self.rng
        scope = {}
        m = Match([self.chain_path("a", "Person", rng.randrange(0, 2), scope, anchor_p=0.3)])
        t, direction, other = self.rel_from("Person", allow_any=False)
        rel = RelP("", [t], direction).render(Ctx(False))
        dst = f"(:{other})" if rng.random() < 0.5 else "()"
        forms = [
            ["EXISTS { (a)", rel, dst, " }"],
            ["NOT EXISTS { (a)", rel, dst, " }"],
            ["COUNT { (a)", rel, dst, " } ", rng.choice([">", "=", "<"]), " ", Lit(rng.randrange(0, 5))],
            ["(a)", rel, dst],
            ["NOT (a)", rel, "()"],
            ["size([(a)", rel, "(y) | y]) > ", Lit(rng.randrange(0, 4))],
        ]
        m.where = [rng.choice(forms)] + self.some_preds(scope, 1)
        typed = self.subq_body_where("a", rel, other)
        if typed:
            m.where[0] = typed
        q = self.finish(scope, "pattern_pred", [m])
        if rng.random() < 0.4 and isinstance(q.clauses[-1], Proj):
            q.clauses[-1].items.append(Item(["COUNT { (a)", rel, "() }"], "deg"))
        return q

    def pattern_count(self):
        """A pattern predicate under a count or a grouped count: the shapes
        the count and degree tiers serve from a label's extent, which keep
        the predicate only by rendering it.  Negated or not, either
        direction, an end label or none, on the hop's start or its end."""
        rng = self.rng
        label = rng.choice(["Person", "Person", "Post"])

        def pattern(v, vlabel):
            t, direction, other = self.rel_from(vlabel, allow_any=False)
            rel = RelP("", [t], direction).render(Ctx(False))
            end = f"(:{other})" if rng.random() < 0.3 else "()"
            body = f"({v}){rel}{end}"
            plain = rng.choice([f"NOT {body}", f"NOT {body}",
                                f"NOT EXISTS {{ {body} }}", body,
                                f"EXISTS {{ {body} }}"])
            return self.subq_body_where(v, rel, other) or plain

        def where(v, vlabel):
            w = [pattern(v, vlabel)]
            if rng.random() < 0.3:
                w += [" AND ", pattern(v, vlabel)]
            if rng.random() < 0.3:
                w += [" AND ", self.node_pred(v, vlabel)]
            return w

        keys = [k for k in NODE_PROPS[label] if k != "tags"]
        shape = rng.random()
        if shape < 0.2:                          # two hops, the pattern on any node
            t1, d1, l1 = self.rel_from(label, allow_any=False)
            t2, d2, l2 = self.rel_from(l1, allow_any=False)
            on, on_label = rng.choice([("a", label), ("b", l1), ("c", l2)])
            anchored = rng.random() < 0.6
            start = (["(a:", label, " {id: ", Lit(self.anchor_id(label)), "})"]
                     if anchored else [f"(a:{label})"])
            path = start + [RelP("", [t1], d1).render(Ctx(False)), f"(b:{l1})",
                            RelP("", [t2], d2).render(Ctx(False)), "(c)"]
            ret = rng.choice(["count(*) AS n", "count(DISTINCT c) AS n",
                              f"a.{rng.choice(keys)} AS g, count(c) AS n"]
                             + ([f"c.id AS c"] if anchored else []))
            return Query("pattern_count", [Clause(
                ["MATCH "] + path + [" WHERE ", where(on, on_label), f" RETURN {ret}"])])
        shape = (shape - 0.2) / 0.8
        if shape < 0.25:                         # the label's count
            agg = rng.choice(["count(*) AS n", "count(a) AS n",
                              "count(*) AS n, count(a) AS m"])
            return Query("pattern_count", [Clause(
                [f"MATCH (a:{label}) WHERE ", where("a", label), f" RETURN {agg}"])])
        if shape < 0.5:                          # grouped by a property
            lim = rng.choice(["", f" ORDER BY n DESC, g LIMIT {rng.choice([1, 2, 5])}"])
            q = Query("pattern_count", [Clause(
                [f"MATCH (a:{label}) WHERE ", where("a", label),
                 f" RETURN a.{rng.choice(keys)} AS g, count(*) AS n{lim}"])])
            q.ordered = bool(lim)
            return q
        t, direction, other = self.rel_from(label, allow_any=False)
        rel = RelP("r", [t], direction).render(Ctx(False))
        dst = f"(b:{other})" if rng.random() < 0.5 else "(b)"
        on, on_label = rng.choice([("a", label), ("a", label), ("b", other)])
        head = [f"MATCH (a:{label}){rel}{dst} WHERE ", where(on, on_label)]
        if shape < 0.75:                         # grouped by the hop's start
            g = rng.choice(["a", f"a.{rng.choice(keys)}", "id(a)"])
            c = rng.choice(["count(*)", "count(b)", "count(r)"])
            q = Query("pattern_count", [Clause(head + [f" RETURN {g} AS g, {c} AS n"])])
            q.ordered = False
            return q
        if shape < 0.9:                          # the top degrees
            q = Query("pattern_count", [Clause(
                head + [f" WITH a, count(r) AS c ORDER BY c DESC "
                        f"LIMIT {rng.choice([1, 3])} RETURN c"])])
            q.ordered = True
            return q
        return Query("pattern_count", [Clause(head + [" RETURN count(*) AS n"])])

    def not_pattern(self) -> Query:
        """Pattern predicates the anti-join and the triadic closure push down,
        with the parts they do not render: an end's map, a relationship's
        map, NOT EXISTS, from a hop's target, a closure with a map -- each
        compared with predicate pushdown off.  And patterns that write labels
        or a map on the bound node itself, which no node satisfies here (a
        label and a value no write sets), so the answer is known whatever the
        state: a pattern predicate, NOT, COUNT and a comprehension, all 0.
        Drawn from a generator of its own after the rest of the stream."""
        self._vn = 0
        if not hasattr(self, "nrng"):
            self.nrng = random.Random(f"not_pattern:{self.g.seed}")
        m = self.nrng
        k, w = m.randrange(11), m.randrange(10)
        shape = m.choice(["end_map", "rel_map", "not_exists", "hop_target", "closure",
                          "known", "known"])
        if shape in ("end_map", "rel_map", "not_exists"):
            end = ["(:Person {k: ", Lit(k), "})"] if shape != "rel_map" else ["()"]
            rel = ["-[:KNOWS {w: ", Lit(w), "}]->"] if shape == "rel_map" else ["-[:KNOWS]->"]
            pat = ["(a)", *rel, *end]
            pred = ["NOT EXISTS { ", *pat, " }"] if shape == "not_exists" else ["NOT ", *pat]
            q = Query("not_pattern", [Clause(["MATCH (a:Person) WHERE ", *pred,
                                              " RETURN count(*) AS n"])])
        elif shape == "hop_target":
            q = Query("not_pattern", [Clause(["MATCH (x:Person {id: ", Lit(m.choice(self.g.ids["Person"])),
                                              "})-[:KNOWS]->(a) WHERE NOT (a)-[:KNOWS]->(:Person {k: ",
                                              Lit(k), "}) RETURN count(*) AS n"])])
        elif shape == "closure":
            close = m.choice([["(a)-[:KNOWS {w: ", Lit(w), "}]->(c)"],
                              ["(a)-[:KNOWS]->(c {k: ", Lit(k), "})"],
                              ["(a)-[:KNOWS]->(c)"]])
            q = Query("not_pattern", [Clause(["MATCH (a:Person {id: ", Lit(m.choice(self.g.ids["Person"])),
                                              "})-[:KNOWS]->(b)-[:KNOWS]->(c) WHERE ", *close,
                                              " RETURN count(*) AS n"])])
        else:
            on_a = m.choice(["(a:NoSuchLabel408)", "(a {k: -999})"])
            form = m.choice(["pred", "not", "count", "comp"])
            pat = f"{on_a}-[:KNOWS]->()"
            if form == "pred":
                text, key = f"MATCH (a:Person) WHERE {pat} RETURN count(*) AS n", "n"
            elif form == "not":
                text, key = (f"MATCH (a:Person) WITH count(*) AS total MATCH (a:Person) "
                             f"WHERE NOT {pat} WITH total, count(*) AS kept "
                             f"RETURN total - kept AS n"), "n"
            elif form == "count":
                text, key = f"MATCH (a:Person) RETURN sum(COUNT {{ {pat} }}) AS n", "n"
            else:
                text, key = f"MATCH (a:Person) RETURN sum(size([{pat} | 1])) AS n", "n"
            q = Query("not_pattern", [Clause([text])])
            q.expect = [json.dumps({key: 0})]
        q.ordered = False
        return q

    def middle_count(self) -> Query:
        """A two-hop count grouped by its middle node, the pattern_count
        family's middle-node shape, drawn after every other statement of the
        seed so the rest of the stream is the same with or without it.  The
        count tiers add the middle node's degree per row, and the two hops of
        one MATCH must not share a relationship; half carry a predicate, half
        none (a bare chain is what the degree tiers serve)."""
        self._vn = 0
        rng = self.rng
        label = rng.choice(["Person", "Person", "Post"])
        t1, d1, l1 = self.rel_from(label, allow_any=False)
        t2, d2, l2 = self.rel_from(l1, allow_any=False)
        start = (["(a:", label, " {id: ", Lit(self.anchor_id(label)), "})"]
                 if rng.random() < 0.3 else [f"(a:{label})"])
        path = start + [RelP("", [t1], d1).render(Ctx(False)), f"(b:{l1})",
                        RelP("", [t2], d2).render(Ctx(False)), "(c)"]
        bkeys = [k for k in NODE_PROPS.get(l1, ["id"]) if k != "tags"]
        ret = rng.choice([f"b.{rng.choice(bkeys)} AS g, count(*) AS n",
                          "id(b) AS g, count(c) AS n",
                          "b AS g, count(*) AS n",
                          f"b.{rng.choice(bkeys)} AS g, count(DISTINCT c) AS n"])
        cond = []
        if rng.random() < 0.5:
            on, on_label = rng.choice([("a", label), ("b", l1)])
            cond = [" WHERE ", self.node_pred(on, on_label)]
        q = Query("pattern_count", [Clause(["MATCH "] + path + cond + [f" RETURN {ret}"])])
        q.ordered = False
        return q

    def id_sql(self) -> Query:
        """A node of a pattern filtered by `id(x) [NOT] IN pdb_sql(...)`, drawn
        from a generator of its own (irng) after every other statement of the
        seed so the rest of the stream is the same with or without it.  The
        planner moves the predicate onto the node's scan or its hop's end, out
        of every Filter, so a tier that renders that node into its own SQL or
        walks the store from it must apply the subquery or decline: dropping it
        widens the answer to the whole label.  The filtered node is the scan's,
        a hop's end, a middle node or a variable-length end, under a point
        anchor at times (the hub and anchored tiers), counted, aggregated,
        grouped or returned."""
        if not hasattr(self, "irng"):
            self.irng = random.Random(f"id_sql:{self.g.seed}")
        self._vn = 0
        r = self.irng
        nodes = self.g.nodes

        def sql_text_for():
            """SQL naming some nodes by id: a residue class, a property
            test, a few real ids, or none."""
            kind = r.choice(["mod", "mod", "prop", "ids", "ids", "none"])
            if kind == "mod":
                m = r.choice([2, 3, 5, 7])
                return (f"SELECT node_id FROM plexaridb.pdb_nodes "
                        f"WHERE node_id % {m} = {r.randrange(m)}")
            if kind == "prop":
                return ("SELECT node_id FROM plexaridb.pdb_nodes "
                        f"WHERE properties->>'k' = '{r.randrange(10)}'")
            if kind == "ids":
                ids = sorted({r.choice(nodes)[0] for _ in range(r.randrange(1, 6))})
                return " UNION ".join(f"SELECT {i}" for i in ids)
            return "SELECT 999999999"

        def pred(v):
            neg = "NOT " if r.random() < 0.3 else ""
            return f'{neg}id({v}) IN pdb_sql("{sql_text_for()}")'

        shape = r.choice(["scan", "scan", "hop", "hop", "hop", "middle",
                          "varlen", "hub", "with", "optional"])
        if shape == "scan":
            label = r.choice(["Person", "Person", "Post", "City"])
            lab = f":{label}" if r.random() < 0.85 else ""
            ret = r.choice(["count(*) AS n", "count(a) AS n", "count(DISTINCT a) AS n",
                            "sum(a.k) AS s, min(a.id) AS lo, max(a.id) AS hi",
                            "count(a.k) AS n, avg(a.k) AS m",
                            "a.k AS g, count(*) AS n", "id(a) AS v"])
            text = f"MATCH (a{lab}) WHERE {pred('a')} RETURN {ret}"
        elif shape == "hop":
            label = r.choice(["Person", "Person", "Post"])
            t, direction, other = self.rel_from(label, allow_any=False)
            rel = RelP("r", [t], direction).render(Ctx(False))
            dst = r.choice(["(b)", f"(b:{other})"])
            on = r.choice(["a", "a", "b"])
            ret = r.choice(["count(*) AS n", "count(b) AS n", "count(r) AS n",
                            "count(DISTINCT b) AS n", "count(DISTINCT a) AS n",
                            "a.k AS g, count(b) AS n", "b.k AS g, count(*) AS n",
                            "id(a) AS u, id(b) AS v", "sum(b.k) AS s"])
            text = f"MATCH (a:{label}){rel}{dst} WHERE {pred(on)} RETURN {ret}"
        elif shape == "middle":
            on = r.choice(["b", "b", "c"])
            ret = r.choice(["count(*) AS n", "count(DISTINCT c) AS n",
                            "b.k AS g, count(c) AS n"])
            text = (f"MATCH (a:Person)-[:KNOWS]->(b:Person)-[:CREATED]->(c) "
                    f"WHERE {pred(on)} RETURN {ret}")
        elif shape == "varlen":
            # The subquery on the walk's start (its end is not a form
            # the planner pushes pdb_sql() to).
            hop = r.choice(["1..2", "1..1", "2..2"])
            rel = r.choice([f"-[:KNOWS*{hop}]->", f"-[:KNOWS*{hop}]-"])
            ret = r.choice(["count(DISTINCT b) AS n", "count(*) AS n", "id(b) AS v"])
            text = (f"MATCH (a:Person) WHERE {pred('a')} "
                    f"MATCH (a){rel}(b:Person) RETURN {ret}")
        elif shape == "hub":
            # A point-anchored chain: the hub and anchored-walk tiers
            # start from the anchor, so the subquery on it or on the
            # chain's next node must still hold.
            on = r.choice(["a", "a", "b"])
            if r.random() < 0.5:
                head = f"MATCH (a:Person {{id: {r.choice(self.g.hub_ids)}}})"
                if on == "a":
                    head += f" WHERE {pred('a')}"
            else:
                head = f"MATCH (a) WHERE id(a) = {r.choice(self.g.hubs)}"
                if on == "a":
                    head += f" AND {pred('a')}"
            mid = r.choice(["-[:KNOWS]->(b:Person)-[:LIKES]->(c:Post)",
                            "-[:KNOWS]-(b:Person)-[:CREATED]->(c:Post)"])
            tail = f" MATCH (a){mid}" + (f" WHERE {pred('b')}" if on == "b" else "")
            ret = r.choice(["b.k AS g, count(DISTINCT c) AS n", "count(DISTINCT c) AS n",
                            "count(*) AS n"])
            text = f"{head}{tail} RETURN {ret}"
        elif shape == "with":
            label = r.choice(["Person", "Post"])
            text = (f"MATCH (a:{label}) WHERE {pred('a')} "
                    f"WITH count(a) AS n RETURN n")
        else:
            text = (f"MATCH (a:Person) WHERE {pred('a')} OPTIONAL MATCH "
                    f"(a)-[:LIVES_IN]->(c:City) RETURN count(c) AS n, count(a) AS m")
        q = Query("id_sql", [Clause([text])])
        q.ordered = False
        # pdb_sql() runs only where the planner pushed it into a scan or a
        # hop's end; with predicate pushdown off it is refused, so every
        # session keeps pushdown on and the other switches' fallbacks are
        # what the statement compares.
        q.hold = [("plexaridb.optimizer_predicate_pushdown", "on")]
        # A scope refuses pdb_sql(): its text runs as SQL the scope does
        # not reach.  The scoped pass has nothing to compare.
        q.unscoped = True
        return q

    def anchor_walk(self) -> Query:
        """A variable-length walk from several anchors that reach one
        another, counted or returned distinct (the walk then emits each
        end once across its sources): two persons that share a KNOWS
        neighbor, at times with a third.  One source's walk expands the
        shared neighbor without the relationship it came by; another's
        must not take that expansion for its own, or it misses the first
        anchor.  Drawn from a generator of its own (wrng) after every other
        statement of the seed, and read in every store layout too."""
        if not hasattr(self, "wrng"):
            self.wrng = random.Random(f"anchor_walk:{self.g.seed}")
            nbr: dict[int, set] = {}
            for _eid, s, d, t, _p in self.g.edges:
                if t == "KNOWS" and s != d:
                    nbr.setdefault(s, set()).add(d)
                    nbr.setdefault(d, set()).add(s)
            self._walk_mid = sorted(n for n, ns in nbr.items() if len(ns) >= 2)
            self._walk_nbr = nbr
        self._vn = 0
        r = self.wrng
        mid = r.choice(self._walk_mid)
        anchors = r.sample(sorted(self._walk_nbr[mid]), 2)
        if r.random() < 0.3:
            anchors.append(r.choice(self.g.nodes)[0])
        r.shuffle(anchors)
        hop = r.choice(["1..2", "1..2", "1..3", "1..1"])
        rel = r.choice([f"-[:KNOWS*{hop}]-", f"-[:KNOWS*{hop}]-", f"-[:KNOWS*{hop}]->",
                        f"<-[:KNOWS*{hop}]-"])
        end = r.choice(["(b:Person)", "(b)"])
        ret = r.choice(["count(DISTINCT b) AS n", "count(DISTINCT b) AS n",
                        "count(DISTINCT b.k) AS n", "id(b) AS v"])
        distinct = "DISTINCT " if ret.startswith("id(") else ""
        head = (f"MATCH (a:Person) WHERE id(a) IN {anchors} "
                f"MATCH (a){rel}{end} ")
        # A predicate on the walk's destination, drawn from a stream of its
        # own so the statements above stay those of the seed: the frontier
        # count decides what the integer columns can in the walk and tests
        # the rest on each destination's node (a parameter, a string, a
        # float, a boolean, an OR, a missing key).
        fr = self.frng
        form = fr.choice(["none", "none", "id_ne", "name_eq", "id_ne_name", "k_ne",
                          "name_starts", "f_gt", "b_true", "name_or_null"])
        if not hasattr(self, "_walk_prop_id"):
            self._walk_prop_id = {nid: props.get("id") for nid, _l, props in self.g.nodes}
        aid = self._walk_prop_id.get(anchors[0])
        if not isinstance(aid, int):
            aid = 0
        name = fr.choice(NAMES)
        where = {
            "none": [],
            "id_ne": ["WHERE b.id <> ", Lit(aid), " "],
            "name_eq": ["WHERE b.name = ", Lit(name), " "],
            "id_ne_name": ["WHERE b.id <> ", Lit(aid), " AND b.name = ", Lit(name), " "],
            "k_ne": ["WHERE b.k <> ", Lit(fr.randrange(10)), " "],
            "name_starts": ["WHERE b.name STARTS WITH ", Lit(name[:1]), " "],
            "f_gt": ["WHERE b.f > ", Lit(50.5), " "],
            "b_true": ["WHERE b.b = true "],
            "name_or_null": ["WHERE b.name IS NULL OR b.name <> ", Lit(name), " "],
        }[form]
        text = [head] + where + [f"RETURN {distinct}{ret}"]
        q = Query("anchor_walk", [Clause(text)])
        q.ordered = False
        return q

    def label_or(self) -> Query:
        """A label disjunction (:A|B, with & groups and ! labels) on a node
        a hop reaches, against the same test written in the WHERE, in one
        statement that knows its answer: the two counts agree.  Drawn from
        a generator of its own (lrng) after every other statement of the
        seed.  The parser keeps a disjunction apart from a node's plain
        labels, so a reader of the labels alone drops it; the forms here
        are a hop's end, a middle node, a walk's end (the two-label City
        nodes among them), a pattern predicate and COUNT {}."""
        if not hasattr(self, "lrng"):
            self.lrng = random.Random(f"label_or:{self.g.seed}")
        self._vn = 0
        r = self.lrng
        ends = {"KNOWS": "Person", "LIKES": "Post", "CREATED": "Post",
                "LIVES_IN": "City"}

        def disjunction(label):
            """Groups of (negated, label): the label the hop reaches, behind
            or before a label no node has, an AND-group, a negation."""
            extra = "Capital" if label == "City" else label
            return r.choice([
                [[(False, "Nope")], [(False, label)]],
                [[(False, label)], [(False, "Nope")]],
                [[(False, "Nope")], [(False, label), (False, extra)]],
                [[(False, "Nope")], [(True, extra)]],
                [[(False, "Nope")], [(False, "Tag")], [(False, extra)]],
            ])

        def pattern(groups):
            return "|".join("&".join(("!" if n else "") + l for n, l in g) for g in groups)

        def where(v, groups):
            return " OR ".join("(" + " AND ".join(("NOT " if n else "") + f"{v}:{l}" for n, l in g) + ")"
                               for g in groups)

        a = r.choice(self.g.hub_ids + [r.choice(self.g.ids["Person"])] * 3)
        anchor = r.choice([f"(a:Person {{id: {a}}})", "(a:Person)"])
        t = r.choice(list(ends))
        groups = disjunction(ends[t])
        shape = r.choice(["end", "end", "middle", "walk", "walk", "pred", "count"])
        if shape == "end":
            p1 = f"MATCH {anchor}-[:{t}]->(b:{pattern(groups)})"
            p2 = f"MATCH {anchor}-[:{t}]->(b) WHERE {where('b', groups)}"
            ret = "count(*) AS n{i}, count(DISTINCT b) AS d{i}"
        elif shape == "middle":
            groups = disjunction("Person")
            last = r.choice(["-[:LIKES]->(c)", "-[:LIVES_IN]->(c)", "<-[:KNOWS]-(c)"])
            p1 = f"MATCH {anchor}-[:KNOWS]->(m:{pattern(groups)}){last}"
            p2 = f"MATCH {anchor}-[:KNOWS]->(m){last} WHERE {where('m', groups)}"
            ret = "count(*) AS n{i}, count(DISTINCT c) AS d{i}"
        elif shape == "walk":
            hop = r.choice(["1..2", "1..1", "2..2"])
            if r.random() < 0.5:
                rel, groups = f"-[:KNOWS*{hop}]->", disjunction("Person")
            else:
                rel, groups = "-[:LIVES_IN*1..1]->", disjunction("City")
            anchor = f"(a:Person {{id: {a}}})"
            p1 = f"MATCH {anchor}{rel}(b:{pattern(groups)})"
            p2 = f"MATCH {anchor}{rel}(b) WHERE {where('b', groups)}"
            ret = "count(*) AS n{i}, count(DISTINCT b) AS d{i}"
        elif shape == "pred":
            neg = r.choice(["", "NOT "])
            p1 = f"MATCH (a:Person) WHERE {neg}(a)-[:{t}]->(:{pattern(groups)})"
            p2 = (f"MATCH (a:Person) WHERE {neg}EXISTS {{ MATCH (a)-[:{t}]->(x) "
                  f"WHERE {where('x', groups)} }}")
            ret = "count(*) AS n{i}, count(DISTINCT a) AS d{i}"
        else:
            p1 = f"MATCH {anchor} WITH a, COUNT {{ (a)-[:{t}]->(:{pattern(groups)}) }} AS k"
            p2 = (f"MATCH {anchor} WITH a, COUNT {{ MATCH (a)-[:{t}]->(x) "
                  f"WHERE {where('x', groups)} }} AS k")
            ret = "sum(k) AS n{i}, count(DISTINCT a) AS d{i}"
        text = (f"CALL {{ {p1} RETURN {ret.format(i=1)} }} "
                f"CALL {{ {p2} RETURN {ret.format(i=2)} }} "
                "RETURN n1 = n2 AND d1 = d2 AS same")
        q = Query("label_or", [Clause([text])])
        q.ordered = False
        q.expect = [json.dumps({"same": True}, sort_keys=True)]
        return q

    def limit_chain(self) -> Query:
        """A LIMIT over a chain most of whose first hops lead nowhere: the
        last node carries a map few nodes satisfy, so the rows of the first
        hop are dead ends but for a few.  A LIMIT bounds the rows the last
        hop returns and nothing below it; a first hop that stopped at the
        same count (or at the floor its SQL keeps) would leave the last hop
        fewer rows than exist.  The statement counts the pattern whole and
        under the LIMIT and compares the two itself, so it knows its answer
        whatever the state and whichever path serves it.  Typed chains, one
        with its path bound, an untyped last hop and a variable-length first
        one.  And a chain closed by a pattern in its WHERE, which the planner
        folds into the last hop and which is tested on that hop's rows: there
        the last hop itself may not stop at the count.  Drawn from a
        generator of its own after the rest of the stream."""
        if not hasattr(self, "lrng"):
            self.lrng = random.Random(f"limit_chain:{self.g.seed}")
        r = self.lrng
        k = r.choice([10, 25, 40])
        if r.random() < 0.5:
            end = f"(c:Tag {{name: {lit_text(r.choice(self.g.tag_names))}}})"
            first, mid, last = "-[:LIKES]->", "(b:Post)", "-[:HAS_TAG]->"
        else:
            end = f"(c:City {{name: {lit_text(r.choice(self.g.city_names))}}})"
            first, mid, last = "-[:KNOWS]->", "(b:Person)", "-[:LIVES_IN]->"
        shape = r.choice(["typed", "typed", "path", "untyped", "varlen",
                          "closed", "closed_path"])
        keep = "c"
        if shape.startswith("closed"):
            # most persons know someone who lives elsewhere: few of the
            # last hop's rows close
            k = r.choice([40, 150])
            pat = "(a:Person)-[:KNOWS]->(b:Person)-[:LIVES_IN]->(c:City)"
            if shape == "closed_path":
                pat, keep = f"p = {pat}", "p"
            pat += " WHERE (a)-[:LIVES_IN]->(c)"
            text = (f"CALL {{ MATCH {pat} RETURN count(*) AS total }} "
                    f"CALL {{ MATCH {pat} WITH {keep} LIMIT {k} RETURN count(*) AS got }} "
                    f"RETURN got = CASE WHEN total < {k} THEN total ELSE {k} END AS same")
            q = Query("limit_chain", [Clause([text])])
            q.ordered = False
            q.expect = [json.dumps({"same": True}, sort_keys=True)]
            return q
        if shape == "untyped":
            last = "-[r2]->"
        elif shape == "varlen":
            first = first.replace("]->", "*1..1]->")
        pat = f"(a:Person){first}{mid}{last}{end}"
        if shape == "path":
            pat, keep = f"p = {pat}", "p"
        text = (f"CALL {{ MATCH {pat} RETURN count(*) AS total }} "
                f"CALL {{ MATCH {pat} WITH {keep} LIMIT {k} RETURN count(*) AS got }} "
                f"RETURN got = CASE WHEN total < {k} THEN total ELSE {k} END AS same")
        q = Query("limit_chain", [Clause([text])])
        q.ordered = False
        q.expect = [json.dumps({"same": True}, sort_keys=True)]
        return q

    def plain_limit(self) -> Query:
        """One or two typed hops whose rows are returned as they come, under
        a LIMIT and no order: the form in which a LIMIT is handed down to
        the hop that produces the rows, a path bound to a variable at
        times, the last relationship untyped at times.  The warm-session
        pass runs each under two counts in one session.  Drawn from a
        generator of its own, so the rest of the stream is as it was."""
        if not hasattr(self, "prng"):
            self.prng = random.Random(f"plain_limit:{self.g.seed}")
        r = self.prng
        t, src, dst = r.choice(RELS)
        elems = [NodeP("a", [src]), RelP("r1", [t]), NodeP("b", [dst])]
        last, last_rel, end = "b", "r1", dst
        onward = [x for x in RELS if x[1] == dst]
        if onward and r.random() < 0.35:
            t2, _, end = r.choice(onward)
            elems += [RelP("r2", [] if r.random() < 0.3 else [t2]), NodeP("c", [end])]
            last, last_rel = "c", "r2"
        bound = r.random() < 0.4
        path = PathP(elems, pvar="p" if bound else "")
        choices = [[Item(f"{last}.id", "x")], [Item(f"id({last})", "x")],
                   [Item(f"a.id", "x"), Item(f"{last}.id", "y")],
                   [Item(f"type({last_rel})", "x"), Item(f"{last}.id", "y")]]
        if bound:
            choices += [[Item("length(p)", "x")]] * 3
        proj = Proj("RETURN", r.choice(choices), limit=r.choice([1, 3, 5, 10, 25]))
        return Query("plain_limit", [Match([path]), proj])

    def rel_pred_count(self) -> Query:
        """A count over one hop under a WHERE on the relationship's id or type,
        the pattern_count family's relationship predicates, drawn after every
        other statement of the seed so the rest of the stream is the same with
        or without it.  A count tier that matches through the Filter renders it
        or declines; an end with no variable name is among the forms drawn."""
        self._vn = 0
        rng = self.rng
        label = rng.choice(["Person", "Person", "Post"])
        t, direction, other = self.rel_from(label, allow_any=True)
        rel = RelP("r", [t] if t else [], direction).render(Ctx(False))
        dst = rng.choice(["()", "()", "(b)", f"(b:{other})" if other else "(b)"])
        eid = rng.randint(1, self.g.max_edge_id)
        pred = rng.choice([["id(r) = ", Lit(eid)], ["id(r) > ", Lit(eid)],
                           ["id(r) <> ", Lit(eid)], ["id(r) IN [", Lit(eid), ", ", Lit(eid + 1), "]"],
                           ["id(r) = ", Lit(999999999)],
                           ["type(r) = ", Lit(t or "KNOWS")], ["type(r) = ", Lit("NOPE")]])
        keys = [k for k in NODE_PROPS[label] if k != "tags"]
        key = rng.choice(keys)
        shape = rng.random()
        if shape < 0.4:
            ret = [rng.choice(["count(r) AS n", "count(*) AS n"])]
        elif shape < 0.8:
            ret = [f"a.{key} AS g, ", rng.choice(["count(r) AS n", "count(*) AS n"])]
        else:
            ret = [f"a.{key} AS g, count(r) AS n ORDER BY n DESC, g LIMIT 3"]
        q = Query("pattern_count", [Clause([f"MATCH (a:{label}){rel}{dst} WHERE "] + pred
                                           + [" RETURN "] + ret)])
        q.ordered = shape >= 0.8
        return q

    def clause_share(self) -> Query:
        """Two relationships of one MATCH clause -- comma-separated patterns, a
        walk then a hop, a hop then a walk, a walk on each side -- drawn after
        every other statement of the seed so the rest of the stream is the same
        with or without it.  One clause binds a relationship once, so a draw
        that asks for one bound twice (r = s, s IN r) knows its answer, a count
        of 0, whichever path serves it (q.expect, the rows as the runner
        normalises them); the rest are counts the paths must agree on."""
        self._vn = 0
        rng = self.rng
        t = rng.choice(["KNOWS", "KNOWS", "REPLY_OF"])
        label = "Person" if t == "KNOWS" else "Post"
        a_id = self.anchor_id(label)
        c_id = self.anchor_id(label) if rng.random() < 0.3 else a_id
        d1, d2 = rng.choice(["-", "->", "<-"]), rng.choice(["-", "->", "<-"])

        def hop(v, d, walk=""):
            body = f"[{v}:{t}{walk}]"
            return {"-": f"-{body}-", "->": f"-{body}->", "<-": f"<-{body}-"}[d]

        def node(v, nid):
            return [f"({v}:{label} {{id: ", Lit(nid), "})"]

        walk = rng.choice(["*1..2", "*2..2", "*1..3"])
        shared = rng.random() < 0.6
        rv = "r" if shared or rng.random() < 0.5 else ""
        shape = rng.choice(["comma", "comma3", "walk_hop", "hop_walk", "walks", "walk_beside"])
        if shape == "comma":
            pat = node("a", a_id) + [hop("r", d1), "(b), "] + node("c", c_id) + [hop("s", d2), "(d)"]
            preds = ["r = s", "id(r) = id(s)", "s = r"]
        elif shape == "comma3":
            pat = (node("a", a_id) + [hop("r", d1), "(b), "] + node("c", c_id)
                   + [hop("s", d2), "(d), (b)", hop("u", rng.choice(["-", "->", "<-"])), "(e)"])
            preds = ["r = u", "s = u", "id(u) IN [id(r), id(s)]"]
        elif shape == "walk_hop":
            pat = node("a", a_id) + [hop(rv, d1, walk), "(b)", hop("s", d2), "(c)"]
            preds = ["s IN r", "any(x IN r WHERE x = s)", "size([x IN r WHERE id(x) = id(s)]) > 0"]
        elif shape == "hop_walk":
            pat = node("a", a_id) + [hop("s", d1), "(b)", hop(rv, d2, walk), "(c)"]
            preds = ["s IN r", "any(x IN r WHERE x = s)"]
        elif shape == "walks":
            pat = (node("a", a_id) + [hop(rv, d1, "*1..2"), "(b), "] + node("c", c_id)
                   + [hop("s" if rv else "", d2, "*1..2"), "(d)"])
            preds = ["any(x IN r WHERE x IN s)"]
        else:
            pat = node("a", a_id) + [hop(rv, d1, walk), "(b), "] + node("c", c_id) + [hop("s", d2), "(d)"]
            preds = ["s IN r", "any(x IN r WHERE x = s)"]
        cond = [" WHERE " + rng.choice(preds)] if shared else []
        if shared or rng.random() < 0.5:
            ret = " RETURN count(*) AS n"
        else:
            ret = " RETURN b.k AS g, count(*) AS n"
        q = Query("pattern_count", [Clause(["MATCH "] + pat + cond + [ret])])
        q.ordered = False
        if shared:
            q.expect = ['{"n": 0}']
        return q

    def hub_ids(self):
        """The id properties of the Persons with 100 relationships or more:
        the GAI (graph adjacency index) hub walk serves only a start that is
        a hub.  Read from the graph, so it draws no random number."""
        if not hasattr(self, "_hubs"):
            import collections
            deg = collections.Counter()
            for _eid, s, d, _t, _p in self.g.edges:
                deg[s] += 1
                deg[d] += 1
            self._hubs = sorted(props["id"] for nid, labels, props in self.g.nodes
                                if labels[0] == "Person" and deg[nid] >= 100)
        return self._hubs

    def tier_shapes(self) -> Query:
        """The shapes three aggregate tiers serve, each behind its switch,
        drawn after every other statement of the seed so the rest of the stream
        is the same with or without it: the top-N degree count (ORDER BY count
        DESC LIMIT k, read through a WITH so tied sources do not decide the
        rows), the GAI hub walk (count(DISTINCT) over a chain from a hub,
        grouped on a chain node), and the aggregate tree (sibling hops from a
        node a chain reaches from a point)."""
        self._vn = 0
        rng = self.rng
        shape = rng.choice(["topn", "topn", "hub", "hub", "tree", "tree"])
        if shape == "topn":
            label, t, d = rng.choice([("Person", "KNOWS", "->"), ("Person", "KNOWS", "<-"),
                                      ("Person", "LIKES", "->"), ("Person", "CREATED", "->"),
                                      ("Post", "HAS_TAG", "->"), ("Post", "LIKES", "<-")])
            hop = f"-[r:{t}]->" if d == "->" else f"<-[r:{t}]-"
            cnt = rng.choice(["count(*)", "count(r)", "count(DISTINCT b)"])
            k = rng.choice([1, 3, 5])
            q = Query("tier_shape", [Clause([f"MATCH (a:{label}){hop}(b) WITH a, {cnt} AS n "
                                             f"ORDER BY n DESC LIMIT {k} RETURN n"])])
        elif shape == "hub":
            hubs = self.hub_ids()
            hub = hubs[rng.randrange(len(hubs))] if hubs else self.anchor_id("Person")
            chain, keys, target = rng.choice([
                ("-[:KNOWS]-(f:Person)-[:CREATED]->(p:Post)-[:HAS_TAG]->(t:Tag)", ["f.k", "f.id", "p.lang"], "t"),
                ("-[:KNOWS]-(f:Person)-[:LIKES]->(p:Post)", ["f.k", "f.id"], "p"),
                ("-[:KNOWS]-(f:Person)-[:KNOWS]-(p:Person)", ["f.k"], "p"),
                ("-[:KNOWS]->(f:Person)-[:CREATED]->(p:Post)", ["f.b", "f.k"], "p")])
            key = rng.choice(keys)
            q = Query("tier_shape", [Clause(["MATCH (h:Person {id: ", Lit(hub), "})", chain,
                                             f" RETURN {key} AS g, count(DISTINCT {target}) AS n"])])
        else:
            # the target hop last: the tree's first sibling is the plan's
            # top hop, which the group key must be on
            a = self.anchor_id("Person")
            sib = rng.choice(["", ", (p)<-[:LIKES]-(l:Person)", ", (p)<-[:LIKES]-(l)"])
            key = rng.choice(["t.name", "t.id"])
            lim = rng.choice(["", " ORDER BY n DESC, g LIMIT 5"])
            q = Query("tier_shape", [Clause(["MATCH (s:Person {id: ", Lit(a), "})-[:KNOWS]->(f:Person)"
                                             "-[:CREATED]->(p:Post)", sib, ", (p)-[:HAS_TAG]->(t:Tag)",
                                             f" RETURN {key} AS g, count(*) AS n{lim}"])])
            q.ordered = bool(lim)
            return q
        q.ordered = False
        return q

    def shadow_sort(self) -> Query:
        """ORDER BY ... LIMIT over aliases that shadow the pattern's variables
        -- RETURN b.k AS b, a.k AS b, a relationship's property as r, two
        aliases swapped, DISTINCT, through a WITH -- drawn after every other
        statement of the seed so the rest of the stream is the same with or
        without it.  The sort+limit pushdown projects these itself; its switch's
        fallback sorts every row.  The ORDER BY lists every item, so rows that
        tie are the same rows whichever survive the LIMIT."""
        self._vn = 0
        rng = self.rng
        label = rng.choice(["Person", "Person", "Post"])
        t, direction, other = self.rel_from(label, allow_any=False)
        eprops = EDGE_PROPS.get(t, [])
        rel_named = bool(eprops) and rng.random() < 0.3
        relp = RelP("r" if rel_named else "", [t], direction).render(Ctx(False))
        akeys = [k for k in NODE_PROPS[label] if k in INT_PROPS]
        bkeys = [k for k in NODE_PROPS.get(other, ["id"]) if k in INT_PROPS] or ["id"]
        ak, bk = rng.choice(akeys), rng.choice(bkeys)
        start = (["(a:", label, " {id: ", Lit(self.anchor_id(label)), "})"]
                 if rng.random() < 0.5 else [f"(a:{label})"])
        shape = rng.choice(["b", "b", "a_as_b", "swap", "rel", "two"])
        if shape == "rel" and not rel_named:
            shape = "b"
        items = {"b": [(f"b.{bk}", "b")],
                 "a_as_b": [(f"a.{ak}", "b")],
                 "swap": [(f"a.{ak}", "b"), (f"b.{bk}", "a")],
                 "rel": [(f"r.{rng.choice(eprops) if eprops else 'w'}", "r")],
                 "two": [(f"b.{bk}", "b"), (f"a.{ak}", "x")]}[shape]
        proj = ", ".join(f"{e} AS {al}" for e, al in items)
        desc = " DESC" if rng.random() < 0.4 else ""
        order = ", ".join(f"{al}{desc if i == 0 else ''}" for i, (_, al) in enumerate(items))
        distinct = "DISTINCT " if rng.random() < 0.25 else ""
        skip = f" SKIP {rng.choice([1, 2])}" if rng.random() < 0.2 else ""
        limit = f" LIMIT {rng.choice([1, 2, 3, 5, 10])}"
        if rng.random() < 0.2:
            tail = (f" WITH {distinct}{proj} ORDER BY {order}{skip}{limit}"
                    f" RETURN {', '.join(al for _, al in items)}")
        else:
            tail = f" RETURN {distinct}{proj} ORDER BY {order}{skip}{limit}"
        q = Query("order_limit", [Clause(["MATCH "] + start + [relp, "(b)", tail])])
        q.ordered = True
        return q

    def closing_pred(self) -> Query:
        """A two-hop chain whose WHERE closes it -- (a)-->(c) on
        (a)-->(b)-->(c) -- typed or untyped, the closure reversed or negated,
        sometimes under an untyped hop.  The planner folds the closure into the
        chain's top hop; the multi-hop collapse renders it and every other path
        tests it on the rows.  Drawn after every other statement of the seed so
        the rest of the stream is the same with or without it."""
        self._vn = 0
        rng = self.rng
        t = rng.choice(SELF_TYPED)
        label = "Person" if t == "KNOWS" else "Post"
        typed = rng.random() < 0.6
        rel = f"-[:{t}]->" if typed else "-->"
        hop2 = rel if rng.random() < 0.8 else "-->"
        start = (["(a:", label, " {id: ", Lit(self.anchor_id(label)), "})"]
                 if rng.random() < 0.3 else [f"(a:{label})"])
        below = rng.random() < 0.2
        if below:
            path = start + ["-->(z)", f"-[:{t}]->", "(b)", f"-[:{t}]->", "(c)"]
        else:
            path = start + [rel, "(b)", hop2, "(c)"]
        crel = f"-[:{t}]->" if typed or below else "-->"
        closure = rng.choice([f"(a){crel}(c)", f"(c){crel.replace('->', '-').replace('-[', '<-[') if typed or below else '<--'}(a)"])
        cond = ([" WHERE NOT ", closure] if rng.random() < 0.3 else [" WHERE ", closure])
        if rng.random() < 0.3:
            cond += [" AND ", self._node_pred("b", label)]
        ret = rng.choice(["a.id AS x, b.id AS y, c.id AS w",
                          "count(*) AS n",
                          "a.id AS x, count(DISTINCT c) AS n"]
                         + (["z.id AS v, c.id AS w"] if below else []))
        q = Query("closing_pred", [Clause(["MATCH "] + path + cond + [f" RETURN {ret}"])])
        q.ordered = False
        return q

    def optional_where_read(self) -> Query:
        """An OPTIONAL MATCH whose WHERE reads the input variable, the
        optional one, or both.  The WHERE decides which optional binds
        occur: an input row with none survives once with the optional
        variable null.  The pattern's plan ends at the input it shares
        with the Optional, and a predicate placed there drops input rows.
        The differential checks the rows against the same question asked
        as a pattern comprehension, which shares nothing (union_pass,
        q.equiv)."""
        rng = self.rng
        op = rng.choice(["=", "<>", "<", ">="])
        on_a = f"a.k {op} {rng.randint(0, 9)}"
        on_b = f"b.k {rng.choice(['=', '<', '>='])} {rng.randint(0, 9)}"
        where = rng.choice([on_a, on_b, f"{on_a} AND {on_b}", f"{on_a} OR {on_b}",
                            f"NOT ({on_a})"])
        head = rng.choice(["MATCH (a:Person)", f"MATCH (a:Person) WHERE a.k < {rng.randint(3, 9)}"])
        rel = rng.choice(["-[:KNOWS]->", "<-[:KNOWS]-", "-[:KNOWS]-"])
        text = (f"{head} OPTIONAL MATCH (a){rel}(b:Person) WHERE {where} "
                f"RETURN a.id AS u, b.id AS v")
        equiv = (f"{head} WITH a, [(a){rel}(b:Person) WHERE {where} | b.id] AS vs "
                 f"UNWIND CASE WHEN size(vs) = 0 THEN [null] ELSE vs END AS v "
                 f"RETURN a.id AS u, v")
        q = Query("optional_where", [Clause([text])])
        q.ordered = False
        q.union_all = True
        q.equiv = True
        q.branches = [Query("optional_where_equiv", [Clause([equiv])])]
        return q

    def union_read(self) -> Query:
        """Two or three branches that reuse their variable names with
        different literals, under UNION or UNION ALL.  Drawn after every
        other statement of the seed; the differential checks the union
        against its branches run alone (union_pass)."""
        self._vn = 0
        rng = self.rng
        t, d, _ = self.rel_from("Person", allow_any=False)
        rel = RelP("", [t], d).render(Ctx(False))
        shape = rng.choice(["count where", "count map", "rows", "optional",
                            "two hops", "walk"])

        def branch(aid):
            if shape == "count where":
                return f"MATCH (a:Person){rel}(b) WHERE a.id = {aid} RETURN count(*) AS n"
            if shape == "count map":
                return f"MATCH (a:Person {{id: {aid}}}){rel}(b) RETURN count(*) AS n"
            if shape == "rows":
                return f"MATCH (a:Person){rel}(b) WHERE a.id = {aid} RETURN id(b) AS v"
            if shape == "optional":
                return (f"MATCH (a:Person {{id: {aid}}}) OPTIONAL MATCH (a){rel}(b) "
                        f"RETURN a.id AS u, id(b) AS v")
            if shape == "two hops":
                return (f"MATCH (a:Person {{id: {aid}}})-[:KNOWS]->(b)-[:KNOWS]->(c) "
                        f"RETURN c.id AS v")
            return f"MATCH (a:Person {{id: {aid}}})-[:KNOWS*1..2]->(b) RETURN b.id AS v"

        texts = [branch(self.anchor_id("Person")) for _ in range(rng.choice([2, 2, 3]))]
        union_all = rng.random() < 0.6
        q = Query("union", [Clause([(" UNION ALL " if union_all else " UNION ").join(texts)])])
        q.ordered = False
        q.union_all = union_all
        q.branches = [Query("union_branch", [Clause([b])]) for b in texts]
        return q

    def meet(self):
        rng = self.rng
        a = self.anchor_id("Person")
        bl = rng.choice(["Post", "Person"])
        if bl == "Post":
            mid = ["(a)-[:KNOWS]->()-[:", rng.choice(["LIKES", "CREATED"]), "]->(b)"]
        else:
            mid = ["(a)-[:LIKES]->()<-[:CREATED]-(b)"]
        m = Match([PathP([NodeP("a", ["Person"], [("id", Lit(a))])]), PathP([NodeP("b", [bl])])],
                  [["b.k = ", Lit(rng.randrange(10))]])
        items = [Item("b.id", "bid"),
                 Item(["EXISTS { ", mid, " }"], "e"),
                 Item(["COUNT { ", mid, " }"], "n")]
        p = Proj("RETURN", items)
        if rng.random() < 0.4:
            p.order = "all"
            p.limit = rng.choice([3, 10])
        return Query("meet", [m, p])

    def varlen(self):
        rng = self.rng
        a = self.anchor_id("Person")
        t = rng.choice(SELF_TYPED) if rng.random() < 0.3 else "KNOWS"
        label = "Person" if t == "KNOWS" else "Post"
        if t == "REPLY_OF":
            a = self.anchor_id("Post")
        rng_len = rng.choice(["1..2", "1..3", "2..3", "..2", "1", "0..2"])
        direction = rng.choice(["->", "<-", "-"])
        scope = {"a": ("node", label), "b": ("node", label)}
        rel = RelP("r" if rng.random() < 0.5 else "", [t], direction, rng_len)
        path = PathP([NodeP("a", [label], [("id", Lit(a))]), rel, NodeP("b", [label] if rng.random() < 0.6 else [])])
        where = []
        if rel.var and rng.random() < 0.6:
            q = rng.choice(["all", "any", "none", "single"])
            where.append([f"{q}(e IN r WHERE e.w ", rng.choice([">", "<", "="]), " ", Lit(rng.randrange(10)), ")"])
        where += self.some_preds({"b": ("node", label)}, 1)
        clauses = [Match([path], where)]
        if rng.random() < 0.35 and t == "KNOWS":
            scope2 = {"b": ("node", "Person")}
            p2 = self.chain_path("b", "Person", 1, scope2, anchor_p=0)
            p2.elems[0] = NodeP("b")
            clauses.append(Match([p2]))
            scope.update(scope2)
        form = rng.random()
        if form < 0.35:
            p = Proj("RETURN", [Item("count(DISTINCT b)", "n")])
        elif form < 0.5:
            p = Proj("RETURN", [Item("count(*)", "n")])
        elif form < 0.6 and rel.var:
            p = Proj("RETURN", [Item("b.id", "bid"), Item("size(r)", "len"),
                                Item("[e IN r | e.w]", "ws", "list")])
        else:
            return self.finish(scope, "varlen", clauses, allow_rich=False)
        return Query("varlen", clauses + [p])

    def shortest(self):
        rng = self.rng
        a, b = self.anchor_id("Person"), self.anchor_id("Person")
        f = rng.choice(["shortestPath", "shortestPath", "allShortestPaths"])
        rel = RelP("", ["KNOWS"], rng.choice(["-", "->"]), rng.choice(["..4", "1..5", "..3"]))
        # GQL SHORTEST k in place of half the allShortestPaths statements,
        # chosen from the ids already drawn: it draws no random number of
        # its own.  Which tied paths it keeps is open, so the row reads only
        # counts and lengths.
        k = 2 + (a + b) % 3 if f == "allShortestPaths" and (a + b) % 2 == 0 else 0
        path = PathP([NodeP("a", ["Person"], [("id", Lit(a))]), rel,
                      NodeP("b", ["Person"], [("id", Lit(b))])], pvar="p",
                     func="" if k else f)
        items = [Item("length(p)", "len")] if f == "shortestPath" else \
                [Item("count(p)", "n"), Item("min(length(p))", "len")]
        if k:
            items.append(Item("max(length(p))", "longest"))
        # Each hop's relationship joins that hop's two nodes, KNOWS, in
        # the pattern's direction: true of every shortest path, whichever
        # tie a tier keeps, and false of a path through a pair the graph
        # does not join.
        hop = ("startNode(relationships(p)[i]) = nodes(p)[i] AND "
               "endNode(relationships(p)[i]) = nodes(p)[i + 1]")
        if rel.direction == "-":
            hop = (f"({hop}) OR (endNode(relationships(p)[i]) = nodes(p)[i] AND "
                   f"startNode(relationships(p)[i]) = nodes(p)[i + 1])")
        joined = (f"all(i IN range(0, length(p) - 1) WHERE "
                  f"type(relationships(p)[i]) = 'KNOWS' AND ({hop}))")
        if f != "shortestPath":
            items.append(Item(f"count(CASE WHEN {joined} THEN 1 END)", "joined"))
        # shortestPath answers one of the shortest paths, which one is
        # open (each tier breaks ties its own way): the row reads what
        # every one of them shares, its ends, and that its hops are joined
        if f == "shortestPath" and rng.random() < 0.4:
            items.append(Item("[nodes(p)[0].id, last(nodes(p)).id]", "endpoints", "list"))
            items.append(Item(joined, "joined"))
        return Query("shortest", [Match([path], shortest_k=k), Proj("RETURN", items)])

    def closure(self):
        rng = self.rng
        a = self.anchor_id("Person")
        dirs = [rng.choice(["->", "<-"]) for _ in range(3)]
        elems = [NodeP("a", ["Person"], [("id", Lit(a))]), RelP("", ["KNOWS"], dirs[0]),
                 NodeP("b"), RelP("", ["KNOWS"], dirs[1]), NodeP("c"),
                 RelP("", ["KNOWS"], dirs[2]), NodeP("a")]
        m = Match([PathP(elems)], self.some_preds({"b": ("node", "Person")}, 1))
        if rng.random() < 0.5:
            p = Proj("RETURN", [Item("count(*)", "n")])
        else:
            p = Proj("RETURN", [Item("b.id", "bid"), Item("c.id", "cid")], order="all")
        return Query("closure", [m, p])

    def latest(self):
        rng = self.rng
        a = self.anchor_id("Person")
        hop = rng.choice(["-[:KNOWS]-", "-[:KNOWS]->", "<-[:KNOWS]-"])
        rel2 = rng.choice(["LIKES", "CREATED"])
        k = rng.choice([3, 5, 10])
        text = [f"MATCH (a:Person {{id: ", Lit(a), f"}}){hop}(f:Person)-[:{rel2}]->(p:Post) "
                "WITH f, p ORDER BY p.created DESC, p.id DESC "
                "WITH f, head(collect(p)) AS latest "
                f"RETURN f.id AS fid, latest.id AS pid, latest.created AS cr "
                f"ORDER BY cr DESC, fid LIMIT {k}"]
        return Query("latest", [Clause(text)])

    def topk(self):
        rng = self.rng
        scope = {}
        path = self.chain_path("a", "Person", rng.randrange(1, 3), scope, anchor_p=1.0,
                               named_rel_p=0.2)
        last = [v for v, (kk, _) in scope.items() if kk == "node"][-1]
        if rng.random() < 0.6:
            path.elems += [RelP("", ["CREATED"], "->"), NodeP("p", ["Post"])]
            scope["p"] = ("node", "Post")
            last = "p"
            key = rng.choice(["created", "id", "len", "k"])
        else:
            key = "id"
        m = Match([path], self.some_preds(scope, 1))
        items = [Item(f"{last}.{key}", "key"), Item(f"{last}.id", "lid")]
        if rng.random() < 0.3:
            items.insert(0, Item(f"count(*)", "n"))
        p = Proj("RETURN", items, distinct=rng.random() < 0.3, order="all",
                 limit=rng.choice([1, 5, 10, 20]))
        for it in items:
            it.desc = rng.random() < 0.6
        return Query("topk", [m, p])

    def counts(self):
        rng = self.rng
        forms = [
            "MATCH (a:Person)-[:KNOWS]->(b) RETURN count(*) AS n",
            "MATCH ()-[r:LIKES]->() RETURN count(r) AS n",
            "MATCH (n:Post) RETURN count(n) AS n",
            "MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.k AS k, count(b) AS n",
            "MATCH (p:Post)<-[:CREATED]-(a) RETURN count(DISTINCT a) AS n",
            "MATCH (a:Person)-[:KNOWS]-(b) RETURN count(DISTINCT b) AS n",
            "MATCH (a:Capital) RETURN count(a) AS n",
            "MATCH (t:Tag)<-[:HAS_TAG]-(p:Post) RETURN t.name AS t, count(p) AS n",
        ]
        if rng.random() < 0.6:
            return Query("counts", [Clause([rng.choice(forms)])])
        a = self.anchor_id("Person")
        t, direction, other = self.rel_from("Person", allow_any=False)
        rel = RelP("", [t], direction).render(Ctx(False))
        dst = f"(b:{other})" if rng.random() < 0.5 else "(b)"
        agg = rng.choice(["count(b)", "count(DISTINCT b)", "count(*)"])
        return Query("counts", [Clause([f"MATCH (a:Person {{id: ", Lit(a), f"}}){rel}{dst} RETURN {agg} AS n"])])

    def call_sub(self):
        rng = self.rng
        k = rng.randrange(10)
        t, direction, other = self.rel_from("Person", allow_any=False)
        rel = RelP("", [t], direction).render(Ctx(False))
        inner = rng.choice([f"RETURN count(x) AS c", f"RETURN collect(x.id) AS c",
                            f"RETURN max(x.id) AS c"])
        kind = "bag" if "collect" in inner else "scalar"
        text = ["MATCH (a:Person) WHERE a.k = ", Lit(k),
                f" CALL {{ WITH a MATCH (a){rel}(x) {inner} }}"]
        p = Proj("RETURN", [Item("a.id", "aid"), Item("c", "c", kind)])
        return Query("call_sub", [Clause(text), p])

    def comprehension(self):
        rng = self.rng
        scope = {}
        m = Match([self.chain_path("a", "Person", 0, scope, anchor_p=0.4)],
                  [["a.k = ", Lit(rng.randrange(10))]])
        t, direction, other = self.rel_from("Person", allow_any=False)
        rel = RelP("", [t], direction).render(Ctx(False))
        items = [Item("a.id", "aid"),
                 Item([f"[(a){rel}(y) WHERE y.id > ", Lit(rng.randrange(1000, 4000)), " | y.id]"], "ys", "bag"),
                 Item(f"size([(a){rel}(y) | y])", "n")]
        if rng.random() < 0.3:
            items.append(Item("CASE WHEN a.f IS NULL THEN 'none' WHEN a.f > 50 THEN 'hi' ELSE 'lo' END", "band"))
        return Query("comprehension", [m, Proj("RETURN", items)])

    def distinct_limit(self):
        rng = self.rng
        scope = {}
        path = self.chain_path("a", "Person", rng.randrange(1, 4), scope, anchor_p=0.7)
        m = Match([path], self.some_preds(scope, 1))
        last = [v for v, (k, _) in scope.items() if k == "node"][-1]
        items = [Item(f"{last}.id", "lid")]
        if rng.random() < 0.4:
            items.append(Item(f"{last}.k", "lk"))
        p = Proj("RETURN", items, distinct=True, order="all", limit=rng.choice([1, 7, 20]))
        for it in items:
            it.desc = rng.random() < 0.5
        return Query("distinct_limit", [m, p])

    def or_filter(self):
        rng = self.rng
        scope = {}
        m = Match([self.chain_path("a", "Person", rng.randrange(0, 2), scope, anchor_p=0)])
        m.where = [[f"a.k = ", Lit(rng.randrange(10)), " OR a.name = ", Lit(rng.choice(NAMES)),
                    " OR a.born = ", Lit(rng.randrange(1950, 2006))]]
        if rng.random() < 0.4:
            m.where.append(["a.k IN ", Lit([1, 2, 3]), " AND a.k = ", Lit(rng.choice([2, 4]))])
        return self.finish(scope, "or_filter", [m])

    def prop_flow(self):
        """An expanded variable's properties read only through UNWIND, a
        correlated MATCH's inline map or a WITH-bound predicate: what
        the column-pruning walks must see."""
        rng = self.rng
        scope = {}
        path = self.chain_path("a", "Person", rng.randrange(1, 3), scope, anchor_p=0.85,
                               named_rel_p=0.6)
        anchored = bool(path.elems[0].props)
        m = Match([path], self.some_preds(scope, 1))
        nodes = [v for v, (k, _) in scope.items() if k == "node" and v != "a"] or ["a"]
        rels = [v for v, (k, _) in scope.items() if k == "rel"]
        v = rng.choice(nodes)
        forms = [
            (f"UNWIND keys({v}) AS x", [Item("x", "x"), Item("count(*)", "n")]),
            (f"UNWIND [{v}] AS x", [Item("x.k", "k"), Item("x.id", "xid")]),
            (f"UNWIND {v}.tags AS x", [Item("x", "x"), Item("count(*)", "n")]),
            (f"MATCH (q:Person {{k: {v}.k}})", [Item(f"{v}.id", "vid"), Item("count(q)", "n")]),
            (f"WITH {v} MATCH (q:Post) WHERE q.k = {v}.k", [Item("count(*)", "n")]),
            (f"WITH {v}, {v}.name AS nm", [Item("nm", "nm"), Item("count(*)", "n")]),
        ]
        if rels:
            r = rng.choice(rels)
            forms += [(f"UNWIND keys({r}) AS x", [Item("x", "x"), Item("count(*)", "n")]),
                      (f"MATCH (q:Person {{k: {r}.w}})", [Item("count(q)", "n")])]
        if not anchored:                    # the per-row MATCH forms, anchored only
            forms = [f for f in forms if not f[0].startswith(("MATCH", "WITH " + v + " MATCH"))]
        clause, items = rng.choice(forms)
        if anchored and self.crng.random() < 0.15:
            key = self.crng.choice(["tags", "m"])
            clause, items = (f"MATCH (q:Person {{{key}: {v}.{key}}})",
                             [Item(f"{v}.id", "vid"), Item("count(q)", "n")])
        p = Proj("RETURN", items)
        if rng.random() < 0.3:
            p.order = "all"
            p.limit = rng.choice([3, 10])
        return Query("prop_flow", [m, Clause([clause]), p])

    def cotag(self):
        """Tags co-occurring on posts a person's friends created, counted by
        tag (the shape the tag-first tally serves)."""
        rng = self.rng
        a = rng.choice(self.g.hub_ids) if rng.random() < 0.5 else self.anchor_id("Person")
        tag = self.popular_tag()
        hops = rng.choice(["1..2", "1..1", "1..2", "1..3"])
        filt = rng.choice(["", " WHERE f.id <> 999", " WHERE f.k <> 3"])
        k = rng.choice([5, 10, 20])
        text = [f"MATCH (p:Person {{id: ", Lit(a), f"}})-[:KNOWS*{hops}]-(f:Person)<-[:HAS_CREATOR]-"
                f"(post:Post)-[:HAS_TAG]->(t:Tag {{name: ", Lit(tag), f"}}){filt} "
                "WITH DISTINCT post MATCH (post)-[:HAS_TAG]->(other:Tag) WHERE other.name <> ",
                Lit(tag), " RETURN other.name AS tagName, count(post) AS postCount "
                f"ORDER BY postCount DESC, tagName ASC LIMIT {k}"]
        q = Query("cotag", [Clause(text)])
        q.ordered = True
        return q

    def popular_tag(self):
        """Mostly one of five tags, so posts written for the overlay
        meet the co-tag queries' tags."""
        if self.rng.random() < 0.6:
            return self.rng.choice(self.g.tag_names[:5])
        return self.rng.choice(self.g.tag_names)

    def maybe(self, p, text):
        return text if self.rng.random() < p else ""

    def bound_dst(self):
        rng = self.rng
        ids = sorted(rng.sample(self.g.ids["Person"], rng.randrange(2, 5)))
        f = self.anchor_id("Person")
        mid = rng.choice([("LIKES", "Post"), ("LIVES_IN", "City"), ("KNOWS", "Person")])
        text = ["MATCH (p:Person), (f:Person {id: ", Lit(f), "}) WHERE p.id IN ", Lit(ids),
                f" MATCH (f)-[:{mid[0]}]->(t:{mid[1]})<-[:{mid[0]}]-(p) "
                "RETURN p.id AS pid, count(t) AS c ORDER BY pid"]
        q = Query("bound_dst", [Clause(text)])
        q.ordered = True
        return q

    def frontier_count(self):
        """count over a var-expand and one more hop: the chained, fused,
        functional and frontier counts."""
        rng = self.rng
        a = rng.choice(self.g.hubs + [self.anchor_id("Person")] * 3)
        hop = rng.choice(["1..2", "1..2", "1..3", "1..1", "2..2"])
        d = rng.choice(["-", "->", "<-"])
        rel = {"-": f"-[:KNOWS*{hop}]-", "->": f"-[:KNOWS*{hop}]->", "<-": f"<-[:KNOWS*{hop}]-"}[d]
        last = rng.choice(["-[:CREATED]->(c:Post)", "-[:LIKES]->(c:Post)", "-[:LIVES_IN]->(c:City)",
                           "-[:CREATED]->(c)", "<-[:KNOWS]-(c:Person)"])
        if rng.random() < 0.3:
            # an edge quantifier decided per distinct edge class of the walk
            qf = rng.choice(["none", "all", "any", "single"])
            cond = rng.choice([f"x.w > {rng.randrange(10)}", f"x.w = {rng.randrange(10)}",
                               f"x.w > {rng.randrange(5)} AND x.w < {rng.randrange(5, 10)}"])
            text = ["MATCH (m:Person {id: ", Lit(a), f"}})-[r:KNOWS*{hop}]-(f) WHERE {qf}(x IN r WHERE {cond}) "
                    "RETURN count(DISTINCT f) AS n"]
            return Query("frontier_count", [Clause(text)])
        where = rng.choice(["", "", " WHERE c.id > 2000", " WHERE c.k = 3", " WHERE f.k <> 4"])
        agg = rng.choice(["count(DISTINCT c)", "count(DISTINCT c)", "count(c)", "count(*)"])
        text = [f"MATCH (a:Person {{id: ", Lit(a), f"}}){rel}(f:Person){last}{where} RETURN {agg} AS n"]
        return Query("frontier_count", [Clause(text)])

    def chain_fusion(self):
        rng = self.rng
        a = self.anchor_id("Person")
        names = sorted({rng.choice(self.g.city_names) for _ in range(rng.randrange(1, 3))})
        ve = rng.choice(["", "ve"])
        text = [f"MATCH (r:Person {{id: ", Lit(a), f"}})-[{ve}:KNOWS*1..2]->(f:Person)-[:LIVES_IN]->"
                "(p:City) WHERE p.name IN ", Lit(names)]
        if rng.random() < 0.5:
            text.append(" RETURN DISTINCT f.id AS id, f.name AS nick ORDER BY id LIMIT 3")
            q = Query("chain_fusion", [Clause(text)])
            q.ordered = True
        else:
            text.append(" RETURN DISTINCT f.id AS id, p.name AS c")
            q = Query("chain_fusion", [Clause(text)])
        return q

    def topk_hop(self):
        rng = self.rng
        a = rng.choice(self.g.hubs + [self.anchor_id("Person")] * 2)
        first = rng.choice(["-[:KNOWS]-", "-[:KNOWS]->", "<-[:KNOWS]-"])
        bound = rng.choice(["", " WHERE m.created < 700", " WHERE m.created <= 300",
                            " WHERE m.created < 700 AND m.id <> 2000"])
        desc = rng.choice([" DESC", " DESC", ""])
        k = rng.choice([1, 3, 5, 20])
        if rng.random() < 0.5:
            text = [f"MATCH (p:Person {{id: ", Lit(a), f"}}){first}(f:Person) MATCH (f)-[:CREATED]->(m)"
                    f"{bound} RETURN m.id AS id, m.created AS cd ORDER BY cd{desc}, id LIMIT {k}"]
        else:
            text = [f"MATCH (p:Person {{id: ", Lit(a), f"}}){first}(f:Person)-[:CREATED]->(m){bound} "
                    f"RETURN m.id AS id, m.created AS cd, f.id AS fid ORDER BY cd{desc}, id, fid LIMIT {k}"]
        q = Query("topk_hop", [Clause(text)])
        q.ordered = True
        return q

    def degree2(self):
        rng = self.rng
        a = rng.choice(self.g.hubs + [self.anchor_id("Person")] * 2)
        first = rng.choice(["-[:KNOWS]-", "-[:KNOWS]->"])
        mid, term = rng.choice([("-[:LIKES]->(m:Post)", "-[:HAS_TAG]->(t:Tag)"),
                                ("-[:CREATED]->(m:Post)", "-[:HAS_TAG]->(t:Tag)"),
                                ("-[:CREATED]->(m:Post)", "<-[:REPLY_OF]-(t:Post)")])
        keys = rng.choice(["m.id AS mid", "m.id AS mid, m.k AS mk", "m.k AS mk"])
        lim = rng.choice(["", " LIMIT 2", " LIMIT 10"])
        order = "ORDER BY n DESC, mid" if "mid" in keys else "ORDER BY n DESC, mk"
        if not lim and rng.random() < 0.5:
            order = "ORDER BY mid" if "mid" in keys else "ORDER BY mk"
        text = [f"MATCH (s:Person {{id: ", Lit(a), f"}}){first}(f:Person){mid}{term} "
                f"RETURN {keys}, count(DISTINCT t) AS n {order}{lim}"]
        q = Query("degree2", [Clause(text)])
        q.ordered = "mid" in keys or not lim
        return q

    def fof(self):
        rng = self.rng
        a = rng.choice(self.g.hubs + [self.anchor_id("Person")] * 3)
        lab = rng.choice(["", ":Person"])
        if rng.random() < 0.5:
            text = [f"MATCH (p:Person {{id: ", Lit(a), f"}})-[:KNOWS]-(f)-[:KNOWS]-(fof{lab}) "
                    "WHERE NOT (p)-[:KNOWS]-(fof) AND fof.id <> ", Lit(a),
                    " RETURN count(DISTINCT fof) AS n"]
            return Query("fof", [Clause(text)])
        mid = rng.choice(["(:Person)", "()"])
        k = rng.choice([3, 10])
        text = [f"MATCH (p:Person {{id: ", Lit(a), f"}})-[:KNOWS]-{mid}-[:KNOWS]-(fof:Person) "
                "WHERE fof.id <> ", Lit(a), " AND NOT (p)-[:KNOWS]-(fof) WITH DISTINCT p, fof "
                "MATCH (fof)-[:LIKES]->(t:Post)<-[:LIKES]-(p) RETURN fof.id AS personId, "
                "fof.name AS firstName, fof.born AS lastName, count(t) AS commonScore "
                f"ORDER BY commonScore DESC, personId ASC LIMIT {k}"]
        q = Query("fof", [Clause(text)])
        q.ordered = True
        return q

    def vector(self):
        """A scan sorted by a vector score under a LIMIT: the vector
        search's shape, with what it must apply before the k -- a label
        mix, a WHERE on the node, inline properties -- and a threshold on
        the same score (kept above the search) or on another vector (the
        search declines).  `n.emb IS NOT NULL` keeps to the nodes whose
        property and stored embedding agree: a node written since the load
        has no embedding."""
        rng = self.rng
        labels = rng.choice([["Person"], ["Post"], ["Person|Post"], ["Person|City"]])
        n = self.var("n")
        props = []
        if rng.random() < 0.25:
            props = [("k", Lit(rng.randrange(10)))]
        vec = [round(rng.uniform(-1, 1), 2) for _ in range(3)]
        if all(x == 0 for x in vec):
            vec[0] = 1.0
        q = SharedLit(vec, "vq")
        cosine = rng.random() < 0.7
        fn = "cosineSimilarity" if cosine else "euclideanDistance"
        score = [f"{fn}({n}.emb, ", q, ")"]
        where = [[f"{n}.emb IS NOT NULL"]]
        if rng.random() < 0.5:
            where.append(self.node_pred(n, labels[0].split("|")[0]))
        r = rng.random()
        if r < 0.2:
            # the same score: a prefix of the search's order
            bound = round(rng.uniform(0.2, 0.9), 2) if cosine else round(rng.uniform(0.5, 1.5), 2)
            where.append(score + [" > " if cosine else " < ", Lit(bound)])
        elif r < 0.3:
            # another vector: the search cannot apply it before the k
            other = [round(rng.uniform(-1, 1), 2) for _ in range(3)]
            where.append([f"cosineSimilarity({n}.emb, ", Lit(other), ") > ", Lit(0.0)])
        m = Match([PathP([NodeP(n, labels, props)])], where)
        items = [Item(f"{n}.id", "id")]
        if rng.random() < 0.3:
            items.append(Item(score, "s"))
        p = Proj("RETURN", items, order=[(score, cosine)],
                 limit=rng.choice([1, 3, 5, 10]))
        return Query("vector", [m, p])

    def hub(self):
        rng = self.rng
        h = rng.choice(self.g.hubs)
        tail = rng.choice(["-[:KNOWS]-(f:Person)-[:CREATED]->(g:Post)-[:HAS_TAG]->(x:Tag)",
                           "-[:KNOWS]-(f:Person)-[:LIKES]->(g:Post)<-[:REPLY_OF]-(x:Post)",
                           "-[:KNOWS]-(f)-[:LIVES_IN]->(g:City)<-[:LIVES_IN]-(x:Person)"])
        keys = rng.choice(["g.id AS gid", "g.k AS gk", "g.id AS gid, g.k AS gk"])
        text = [f"MATCH (hub:Person {{id: ", Lit(h), f"}}){tail} RETURN {keys}, count(DISTINCT x) AS n"]
        return Query("hub", [Clause(text)])

    def hot_id(self):
        rng = self.rng
        label = rng.choice(["Person", "Post"])
        x = self.anchor_id(label)
        ret = rng.choice(["RETURN id(p) IS NOT NULL AS found", "RETURN count(p) AS n",
                          "RETURN p.k AS k", "RETURN p.id AS id, p.k AS k"])
        tail = self.maybe(0.3, f"-[:{'KNOWS' if label == 'Person' else 'HAS_TAG'}]->(q)")
        if tail:
            ret = "RETURN count(q) AS n"
        # The same anchor spelled as a WHERE equality, and the hop written
        # from its other end, drawn from a stream of their own so the
        # queries above stay those of the seed.
        form = self.idrng.choice(["map", "map", "where", "where_rev", "map_rev"])
        if tail and form != "map":
            rel = "KNOWS" if label == "Person" else "HAS_TAG"
            other = "Person" if label == "Person" else "Tag"
            if form == "where":
                text = [f"MATCH (p:{label}){tail} WHERE p.id = ", Lit(x), f" {ret}"]
            elif form == "where_rev":
                text = [f"MATCH (q:{other})<-[:{rel}]-(p:{label}) WHERE p.id = ", Lit(x), f" {ret}"]
            else:
                text = [f"MATCH (q:{other})<-[:{rel}]-(p:{label} {{id: ", Lit(x), f"}}) {ret}"]
            return Query("hot_id", [Clause(text)])
        if form == "where":
            return Query("hot_id", [Clause([f"MATCH (p:{label}) WHERE p.id = ", Lit(x), f" {ret}"])])
        return Query("hot_id", [Clause([f"MATCH (p:{label} {{id: ", Lit(x), f"}}){tail} {ret}"])])

    def ic9(self):
        rng = self.rng
        a = rng.choice(self.g.hubs + [self.anchor_id("Person")] * 2)
        hop = rng.choice(["1..2", "1..3", "1..2"])
        w = rng.choice(["f.k <> 99 AND m.created <= 700", "m.created <= 400", "f.id <> 1 AND m.created < 900"])
        k = rng.choice([3, 5, 20])
        if rng.random() < 0.5:
            text = [f"MATCH (p:Person {{id: ", Lit(a), f"}})-[:KNOWS*{hop}]-(f:Person)-[:CREATED]->(m) "
                    f"WHERE {w} RETURN DISTINCT f.id AS fid, m.id AS mid, m.created AS cd "
                    f"ORDER BY cd DESC, mid ASC, fid ASC LIMIT {k}"]
        else:
            text = [f"MATCH (s:Person)-[:KNOWS*1..{rng.choice([2, 3])}]->(d:Person)-[:LIVES_IN]->(e:City) "
                    f"WHERE s.k = ", Lit(rng.randrange(10)), f" RETURN DISTINCT e.id AS id ORDER BY id LIMIT {k}"]
        q = Query("ic9", [Clause(text)])
        q.ordered = True
        return q

    def pcomp(self):
        rng = self.rng
        s_ = self.anchor_id("Person")
        e = self.anchor_id("Post")
        body = rng.choice(["(s)-[:KNOWS]->(:Person)-[:LIKES]->(e)", "(s)-[:LIKES]->(e)",
                           "(s)-[:KNOWS]->(:Person)-[:CREATED]->(e)", "(s)-[:KNOWS]-(:Person)-[:LIKES]->(e)",
                           "(s)-[:LIKES]->(:Post)-[:REPLY_OF]->(e)"])
        text = ["MATCH (s:Person {id: ", Lit(s_), "}), (e:Post {id: ", Lit(e), "}) "
                f"RETURN size([{body} | 1]) AS n"]
        if rng.random() < 0.4:
            text = ["MATCH (s:Person {id: ", Lit(s_), "}) MATCH (e:Post) WHERE e.k = ",
                    Lit(rng.randrange(10)), f" RETURN e.id AS eid, size([{body} | 1]) AS n"]
        return Query("pcomp", [Clause(text)])

    def reverse(self):
        rng = self.rng
        tag = rng.choice(self.g.tag_names)
        shape = rng.choice([
            ("MATCH (f:Person)-[:CREATED]->(m:Post)-[:HAS_TAG]->(t:Tag {name: ", "}) "
             "RETURN f.id AS fid, m.id AS mid ORDER BY fid, mid"),
            ("MATCH (f:Person)-[:LIKES]->(m:Post)-[:HAS_TAG]->(t:Tag {name: ", "}) "
             "RETURN f.id AS fid, count(m) AS n ORDER BY fid"),
        ])
        q = Query("reverse", [Clause([shape[0], Lit(tag), shape[1]])])
        q.ordered = True
        return q

    def closure2(self):
        rng = self.rng
        shape = rng.choice([
            "MATCH (p:Person)-[:LIKES]->(m:Post)<-[:CREATED]-(p)",
            "MATCH (p:Person {id: %d})-[:KNOWS]->(q:Person)-[:LIKES]->(m:Post)<-[:CREATED]-(p)"
            % self.anchor_id("Person"),
            "MATCH (p:Person)-[:CREATED]->(m:Post)<-[:REPLY_OF]-(r:Post)<-[:LIKES]-(p)",
        ])
        ret = rng.choice([" RETURN p.id AS pid, m.id AS mid ORDER BY pid, mid",
                          " RETURN count(*) AS n", " RETURN p.k AS k, count(DISTINCT m) AS n ORDER BY k"])
        q = Query("closure2", [Clause([shape + ret])])
        q.ordered = "ORDER BY" in ret
        return q

    # -- write families: each returns a write Query (its RETURN, if any,
    # names no created id)
    def w_create(self):
        rng = self.rng
        label = rng.choice(["Person", "Post", "Tag"])
        props = [("id", Lit(self.fresh())), ("k", Lit(rng.randrange(10)))]
        if label == "Person":
            props.append(("name", Lit(rng.choice(NAMES))))
        labels = [label] + ([EXTRA_LABEL[label]] if label in EXTRA_LABEL and rng.random() < 0.2 else [])
        node = NodeP("n", labels, props).render(Ctx(False))
        return Query("w_create", [Clause([f"CREATE {node} RETURN n.k AS k"])], write=True)

    def w_create_edge(self):
        rng = self.rng
        t, s, d = rng.choice(RELS)
        props = " {w: %d}" % rng.randrange(10) if "w" in EDGE_PROPS[t] else ""
        return Query("w_create_edge", [Clause([
            f"MATCH (a:{s} {{id: ", Lit(self.anchor_id(s)), f"}}), (b:{d} {{id: ",
            Lit(self.anchor_id(d)), f"}}) CREATE (a)-[:{t}{props}]->(b) RETURN count(*) AS n"])],
            write=True)

    def w_set(self):
        rng = self.rng
        scope = {}
        path = self.chain_path("a", "Person", rng.randrange(0, 3), scope, anchor_p=0.6)
        where = self.some_preds(scope, 1)
        target = rng.choice([v for v, (k, _) in scope.items() if k == "node"])
        sets = rng.choice([f"{target}.k = coalesce({target}.k, 0) + 1",
                           f"{target}.name = 'set'", f"{target} += {{f: 1.25, b: false}}",
                           f"{target}:Admin", f"{target}.tags = [1, 2]", f"{target}.created = 5"])
        rels = [v for v, (k, _) in scope.items() if k == "rel"]
        if rels and rng.random() < 0.4:
            sets = f"{rng.choice(rels)}.w = 0"
        return Query("w_set", [Match([path], where), Clause([f"SET {sets} RETURN count(*) AS n"])],
                     write=True)

    def w_set_rows(self):
        """SET over many rows, a value per row (the batch: one UPDATE, or
        store versions for built nodes)."""
        rng = self.rng
        ids = [self.anchor_id("Person") for _ in range(rng.randrange(2, 8))]
        key = rng.choice(["name", "k", "f", "nick"])
        val = rng.choice(["'r' + toString(i)", "i % 7", "CASE WHEN i % 2 = 0 THEN null ELSE i END",
                          "[i, 1]", "toFloat(i) / 4"])
        return Query("w_set_rows", [Clause(["UNWIND ", Lit(ids), " AS i MATCH (p:Person {id: i}) "
                                            f"SET p.{key} = {val} RETURN count(*) AS n"])],
                     write=True)

    def w_remove(self):
        rng = self.rng
        a = self.anchor_id("Person")
        what = rng.choice(["a.name", "a.f", "a:Admin", "a.k"])
        return Query("w_remove", [Clause(["MATCH (a:Person) WHERE a.id = ", Lit(a), " OR a.k = ",
                                          Lit(rng.randrange(10)), f" REMOVE {what} RETURN count(a) AS n"])],
                     write=True)

    def w_delete_edge(self):
        rng = self.rng
        a = self.anchor_id("Person")
        t = rng.choice(["KNOWS", "LIKES"])
        cond = rng.choice(["r.w < 3", "r.w IS NULL", "true"])
        return Query("w_delete_edge", [Clause([f"MATCH (a:Person {{id: ", Lit(a),
                                               f"}})-[r:{t}]->(b) WHERE {cond} DELETE r RETURN count(*) AS n"])],
                     write=True)

    def w_detach(self):
        label = self.rng.choice(["Post", "Person"])
        return Query("w_detach", [Clause([f"MATCH (p:{label} {{id: ", Lit(self.anchor_id(label)),
                                          "}) DETACH DELETE p"])], write=True)

    def w_merge_set_rows(self):
        """A load: UNWIND rows MERGE on a constrained key, SET from the row
        (the batch operator where every key names one tag or none, a key no
        tag holds creating its tag; a quarter of them a creating load, every
        key new and every value one the create folds)."""
        rng = self.rng
        rows = []
        if rng.random() < 0.25:
            for _ in range(rng.randrange(2, 9)):
                i = rows[-1]["i"] if rows and rng.random() < 0.15 else self.fresh()
                rows.append({"i": i, "v": rng.choice(["s" + str(rng.randrange(9)),
                                                      rng.randrange(9), 2.5, True])})
            return Query("w_merge_set_rows", [Clause(["UNWIND ", Lit(rows), " AS r MERGE "
                                                      "(t:Tag {id: r.i}) SET t.k = r.v"])],
                         write=True)
        for _ in range(rng.randrange(2, 9)):
            r = rng.random()
            if r < 0.75:
                i = rng.choice(self.g.ids["Tag"])
            elif r < 0.85 and rows:
                i = rng.choice(rows)["i"]                 # a key repeated
            elif r < 0.93:
                i = self.fresh()                          # no tag: created
            else:
                i = str(rng.choice(self.g.ids["Tag"]))    # a string: not the integer's tag
            rows.append({"i": i, "v": rng.choice(["s" + str(rng.randrange(9)), rng.randrange(9),
                                                  None, [1, 2], 2.5, True])})
        tail = rng.choice(["", "", " RETURN count(*) AS n"])
        return Query("w_merge_set_rows", [Clause(["UNWIND ", Lit(rows), " AS r MERGE (t:Tag {id: r.i}) "
                                                  f"SET t.k = r.v{tail}"])], write=True)

    def w_merge_path_rows(self):
        """A load of paths: UNWIND rows MERGE (a)-[r]->(b), every element new
        to the statement, over keys drawn from a few values, so a row repeats
        an earlier row's path, shares one end with it, or names it reversed,
        and a later statement matches what this one created.  The rows that
        create are written together at the defaults and each in its turn at
        the fallback, an integer against its float and a relationship
        property among them.  Two forms keep the row-at-a-time path at both:
        an undirected relationship (a reversed row matches) and an action.
        Node and relationship ids are drawn in another order by the two, so
        none is returned."""
        rng = self.rng
        rows = []
        for _ in range(rng.randrange(2, 12)):
            if rows and rng.random() < 0.25:
                prev = rng.choice(rows)
                x, y = rng.choice([(prev["x"], prev["y"]), (prev["y"], prev["x"]),
                                   (prev["x"], rng.randrange(6))])
            else:
                x, y = rng.randrange(6), rng.randrange(6)
            if rng.random() < 0.1:
                x = float(x)
            rows.append({"x": x, "y": y, "w": rng.randrange(3)})
        form = rng.random()
        if form < 0.5:
            pat = "(a:FpHub {k: r.x})-[e:FP_LINK]->(b:FpSpoke {k: r.y})"
        elif form < 0.65:
            pat = "(a:FpHub {k: r.x})-[e:FP_LINK {w: r.w}]->(b:FpSpoke {k: r.y})"
        elif form < 0.8:
            pat = "(a:FpHub {k: r.x})-[e:FP_BOTH]-(b:FpHub {k: r.y})"
        elif form < 0.9:
            pat = "(a:FpHub {k: r.x})<-[e:FP_BACK]-(b:FpSpoke {k: r.y})-[:FP_ON]->(c:FpEnd {k: r.w})"
        else:
            pat = "(a:FpHub {k: r.x})-[e:FP_LINK]->(b:FpSpoke {k: r.y}) ON CREATE SET e.made = r.w"
        tail = rng.choice([" RETURN a.k AS a, b.k AS b, type(e) AS t",
                           " RETURN count(*) AS n", ""])
        return Query("w_merge_path_rows", [Clause(["UNWIND ", Lit(rows), f" AS r MERGE {pat}{tail}"])],
                     write=True)

    def w_merge(self):
        rng = self.rng
        if rng.random() < 0.5:
            return Query("w_merge", [Clause(["MERGE (t:Tag {name: ", Lit(f"t{rng.randrange(120)}"),
                                             "}) ON CREATE SET t.id = ", Lit(self.fresh()),
                                             " RETURN t.name AS name"])], write=True)
        return Query("w_merge", [Clause(["MATCH (a:Person {id: ", Lit(self.anchor_id("Person")),
                                         "}), (b:Person {id: ", Lit(self.anchor_id("Person")),
                                         "}) MERGE (a)-[r:KNOWS]->(b) RETURN count(r) AS n"])],
                     write=True)

    def w_foreach(self):
        rng = self.rng
        a = self.anchor_id("Person")
        if rng.random() < 0.5:
            base = self.fresh()
            self.new_id += 3
            return Query("w_foreach", [Clause([
                "MATCH (a:Person {id: ", Lit(a), "}) WITH a, ", Lit([base, base + 1, base + 2]),
                " AS xs FOREACH (x IN xs | CREATE (a)-[:CREATED]->(:Post {id: x, k: 1}))"])], write=True)
        if rng.random() < 0.5:
            return Query("w_foreach", [Clause([
                "MATCH (a:Person {id: ", Lit(a), "})-[r:KNOWS]->(f) ",
                "FOREACH (k IN keys(r) | SET f.seen = k)"])], write=True)
        return Query("w_foreach", [Clause([
            "MATCH (a:Person {id: ", Lit(a), "})-[:KNOWS]->(f) WITH a, collect(f) AS fs ",
            "FOREACH (f IN fs | SET f.b = true, f.k = 7)"])], write=True)

    def w_post(self):
        """A person creates a post with two tags."""
        rng = self.rng
        a = self.anchor_id("Person")
        n1 = self.popular_tag()
        n2 = rng.choice([t for t in self.g.tag_names if t != n1])
        return Query("w_post", [Clause([
            "MATCH (a:Person {id: ", Lit(a), "}), (t1:Tag {name: ", Lit(n1), "}), (t2:Tag {name: ",
            Lit(n2), "}) CREATE (a)-[:CREATED]->(p:Post {id: ", Lit(self.fresh()), ", k: ",
            Lit(rng.randrange(10)), ", created: ", Lit(rng.randrange(1000, 1100)),
            "})-[:HAS_TAG]->(t1), (p)-[:HAS_TAG]->(t2), (p)-[:HAS_CREATOR]->(a) RETURN count(*) AS n"])],
            write=True)

    def w_varlen_set(self):
        rng = self.rng
        a = self.anchor_id("Person")
        return Query("w_varlen_set", [Clause([
            "MATCH (a:Person {id: ", Lit(a), "})-[:KNOWS*1..2]->(f:Person) WHERE f.k ",
            rng.choice(["<", ">"]), " ", Lit(rng.randrange(10)),
            " SET f.k = 0 RETURN count(DISTINCT f) AS n"])], write=True)

    # -- the stream
    def read(self) -> Query:
        self._vn = 0
        return self.pick(self.reads)()

    def write(self) -> Query:
        self._vn = 0
        return self.pick(self.writes)()

    def membership(self) -> Query:
        """x IN list as `=` against each element, at lengths on both sides
        of the sorted-key memo's 16, and float literals against stored
        floats -- drawn from a generator of their own (mrng), after the
        rest of the stream.  Literal lists mix integers, floats holding
        integers, numeric strings, booleans, nulls, maps and nested lists,
        and know their answer (q.expect, cy_in); property lists mix stored
        values, their integer or float twins, near misses a part in 10^7
        away, strings and nulls; the float comparisons meet stored floats
        exactly."""
        self._vn = 0
        m = self.mrng
        size = m.choice([3, 15, 16, 40])
        persons = [p for _, labels, p in self.g.nodes if "Person" in labels]
        shape = m.choice(["literal", "literal", "property", "property", "float", "contains"])
        if shape == "literal":
            pool = [0, 1, 2, 3, 1.0, 2.0, 2.5, -0.5, "1", "2.0", True, False, None,
                    {"a": 1}, {"a": 1.0}, {"a": None}, {"a": 1, "b": 2},
                    [1], [1.0], [None], [1, [2]], [1.0, [2.0]]]
            b = [m.choice(pool) for _ in range(min(size, 8))]
            b += [100 + i for i in range(size - len(b))]
            m.shuffle(b)
            a = [m.choice(pool) for _ in range(6)] + [m.choice(b)]
            q = Query("membership", [Clause(["WITH ", Lit(a), " AS a, ", Lit(b), " AS b "
                                             "UNWIND range(0, size(a) - 1) AS i "
                                             "RETURN i, a[i] IN b AS m"])])
            q.ordered = False
            q.expect = [json.dumps({"i": i, "m": cy_in(x, b)}, sort_keys=True)
                        for i, x in enumerate(a)]
            return q
        if shape == "property":
            key = m.choice(["k", "born", "f"])
            have = sorted({p[key] for p in persons
                           if isinstance(p.get(key), (int, float)) and not isinstance(p.get(key), bool)})
            vals = []
            for v in m.sample(have, min(len(have), 4)):
                if isinstance(v, float):
                    vals += [v, round(v + 1e-7, 9)]
                else:
                    vals += [v, float(v), str(v)]
            if m.random() < 0.3:
                vals.append(None)
            vals = vals[:size]
            vals += [m.choice([10_000 + i, 10_000.5 + i]) for i in range(size - len(vals))]
            m.shuffle(vals)
            pred = [f"a.{key} IN ", Lit(vals)]
            if m.random() < 0.25:
                pred = ["NOT (", *pred, ")"]
            ret = m.choice([" RETURN count(*) AS n", " RETURN a.id AS id"])
            q = Query("membership", [Clause(["MATCH (a:Person) WHERE ", *pred, ret])])
            q.ordered = False
            return q
        if shape == "float":
            have = sorted({p["f"] for p in persons if isinstance(p.get("f"), float)})
            v = m.choice(have)
            near = round(v + m.choice([1e-7, -1e-7]), 9)
            form = m.choice(["=", "<>", ">=", "<=", "inline", "in"])
            if form == "inline":
                head = ["MATCH (a:Person {f: ", Lit(v), "})"]
            elif form == "in":
                head = ["MATCH (a:Person) WHERE a.f IN ", Lit([near, v] if m.random() < 0.5 else [near])]
            else:
                head = [f"MATCH (a:Person) WHERE a.f {form} ", Lit(m.choice([v, near]))]
            q = Query("membership", [Clause([*head, " RETURN count(*) AS n"])])
            q.ordered = False
            return q
        # a value in a list property: integers and their float twins
        t = m.randrange(20)
        q = Query("membership", [Clause(["MATCH (a:Person) WHERE ", Lit(m.choice([t, float(t)])),
                                         " IN a.tags RETURN count(*) AS n"])])
        q.ordered = False
        return q

    def vector_read(self) -> Query:
        """A vector-search shape, drawn after every other statement of the
        seed, so adding them leaves the rest of the stream the same."""
        self._vn = 0
        return self.vector()

    def policy_read(self) -> Query:
        """A whole-graph read a row policy changes the answer of: a count
        by label, by type or over everything, grouped or under a predicate,
        or PageRank's top k.  Drawn after every other statement of the
        seed, so adding them leaves the rest of the stream the same."""
        self._vn = 0
        rng = self.rng
        if rng.random() < 0.25:
            # by its SQL call: a restricted session's Cypher CALL refuses it
            # (docs/security/multi-tenant.md, the restricted session); q.sql
            # marks a statement the harness runs as written
            k = rng.choice([3, 5, 10])
            if rng.random() < 0.5:
                text = ("SELECT json_build_object('n', node_id, 's', pagerank_score)::text "
                        f"FROM pdb_pagerank(0.85, 20, {k})")
            else:
                text = ("SELECT json_build_object('n', node_id, 's', score)::text FROM "
                        f"(SELECT * FROM pdb_pagerank_stream(0.85, 20) ORDER BY score DESC, "
                        f"node_id LIMIT {k}) t")
            q = Query("policy_pagerank", [Clause([text])])
            q.ordered = False
            q.sql = True
            return q
        label = rng.choice(["Person", "Post", "Tag", "City", "Capital"])
        t = rng.choice([r[0] for r in RELS])
        if rng.random() < 0.2:
            # the count of a typed hop between labelled nodes, from either
            # end: under a policy the store counts the relationships whose
            # two ends the caller reads
            ht, hs, hd = rng.choice(RELS)
            form = rng.choice([
                f"MATCH (a:{hs})-[:{ht}]->(b:{hd}) RETURN count(*) AS n",
                f"MATCH (b:{hd})<-[:{ht}]-(a:{hs}) RETURN count(*) AS n",
                f"MATCH (a:{hs})-[r:{ht}]->(b:{hd}) RETURN count(r) AS n",
            ])
            q = Query("policy_count", [Clause([form])])
            q.ordered = False
            return q
        form = rng.choice([
            f"MATCH (n:{label}) RETURN count(n) AS n",
            f"MATCH (n:{label}) RETURN count(*) AS n",
            "MATCH (n) RETURN count(n) AS n",
            f"MATCH ()-[r:{t}]->() RETURN count(r) AS n",
            "MATCH ()-[r]->() RETURN count(r) AS n",
            "MATCH (n) RETURN labels(n) AS l, count(*) AS n",
            "MATCH ()-[r]->() RETURN type(r) AS t, count(*) AS n",
            f"MATCH (n:{label}) WHERE n.id % 2 = 0 RETURN count(n) AS n",
            f"MATCH (a)-[:{t}]->(b) RETURN count(DISTINCT b) AS n",
        ])
        q = Query("policy_count", [Clause([form])])
        q.ordered = False
        return q

    def edge_write(self) -> Query:
        """A write that adds edges and new posts only, writing no
        registered column, so the tiers that read the store through pending
        edges still answer."""
        self._vn = 0
        return self.pick([(self.w_post, 3), (self.w_create_edge, 2)])()


# ---------------------------------------------------------------------------
# Deletes by a map naming an id.  A statement can carry any id in a map, so a
# caller can name a node its row policies hide.  Such a delete must answer
# exactly what it answers for an id that does not exist, and change nothing:
# no node, and no relationship of the hidden node's.  The harness runs each
# form as a policy role, in a transaction it rolls back, once for a node the
# policy hides and once for ABSENT_ID, and compares the two answers.
# ---------------------------------------------------------------------------

ABSENT_ID = 999_999_999
FORGED_DELETE_FORMS = [
    "WITH {{_id: {id}}} AS m DELETE m",
    "WITH {{_id: {id}}} AS m DETACH DELETE m",
    "UNWIND [{{_id: {id}}}] AS m DETACH DELETE m",
    "WITH {{_id: {id}}} AS m DETACH DELETE m WITH 1 AS x MATCH (n) RETURN count(n) AS n",
]


def forged_delete(form: int, node_id: int) -> Query:
    """A delete of the map {_id: node_id} by the form'th entry of
    FORGED_DELETE_FORMS."""
    q = Query("forged_delete", [Clause([FORGED_DELETE_FORMS[form].format(id=node_id)])],
              write=True)
    q.ordered = False
    return q


# ---------------------------------------------------------------------------
# Node policies.  A hand-written row policy on pdb_nodes, drawn from a small
# grammar over built-in pieces: label overlaps, tenant comparisons through
# current_setting(..., true), CASE, OR, AND and COALESCE, an uncorrelated
# sub-select, and a lazy arm that raises if it is evaluated (a setting read
# without missing_ok) behind a guard no row takes.  The store's row filter
# must answer under each exactly as the SQL form does, or decline.
# ---------------------------------------------------------------------------

POLICY_TENANT = "current_setting('plexaridb.tenant_id', true)"
POLICY_RAISES = "current_setting('fastpath.unset') = 'x'"


def _policy_atom(rng):
    labels = rng.sample(["Person", "Post", "Tag", "City", "Capital"], rng.randrange(1, 4))
    arr = "ARRAY[" + ", ".join(sql_text(l) for l in labels) + "]"
    return rng.choice([
        f"node_labels && {arr}",
        f"properties->>'tenant_id' = {POLICY_TENANT}",
        "coalesce(properties->>'tenant_id', '') <> 'T2'",
        f"(properties->>'tenant_id') IS NOT DISTINCT FROM {POLICY_TENANT}",
        "node_type <> 'City'",
        f"node_type = ANY ({arr})",
    ])


def _policy_expr(rng, depth):
    if depth <= 0 or rng.random() < 0.3:
        return _policy_atom(rng)
    a, b = _policy_expr(rng, depth - 1), _policy_expr(rng, depth - 1)
    form = rng.choice(["and", "or", "case", "coalesce", "not"])
    if form == "and":
        return f"({a}) AND ({b})"
    if form == "or":
        return f"({a}) OR ({b})"
    if form == "case":
        return f"CASE WHEN {_policy_atom(rng)} THEN {a} ELSE {b} END"
    if form == "coalesce":
        return f"coalesce({a}, {b})"
    return f"NOT coalesce({a}, false)"


def _policy_lazy(rng, inner):
    """inner behind a guard no row fails, the other arm one that raises."""
    guard = rng.choice([
        f"{POLICY_TENANT} IS NOT NULL",          # the setting: true in the session
        "node_id > 0",                           # a column: true on every row
        "node_id IS NOT NULL",
    ])
    if rng.random() < 0.5:
        return f"CASE WHEN {guard} THEN {inner} ELSE {POLICY_RAISES} END"
    return f"CASE WHEN NOT ({guard}) THEN {POLICY_RAISES} ELSE {inner} END"


# The membership table and the functions the membership shapes read; the
# differential creates them beside the policies (fastpath_diff.py,
# POLICY_MEMBERSHIP_SQL): the role's rows name labels it may read, another
# member's row names one it may not.
POLICY_MEMBERS = "public.fastpath_memberships"
POLICY_MEMBERSHIP_SHAPES = [
    f"node_type IN (SELECT label FROM {POLICY_MEMBERS} WHERE member = current_user)",
    f"EXISTS (SELECT 1 FROM {POLICY_MEMBERS} m "
    f"WHERE m.label = pdb_nodes.node_type AND m.member = current_user)",
    f"node_type NOT IN (SELECT label FROM {POLICY_MEMBERS} WHERE member <> current_user)",
    f"node_id % 7 = 0 OR EXISTS (SELECT 1 FROM {POLICY_MEMBERS} m "
    f"WHERE pdb_nodes.node_type = m.label AND m.member = current_user)",
    "node_type <> public.fastpath_hidden_label()",
    "(properties->>'tenant_id') = public.fastpath_tenant()",
]


def policy_shapes(seed: int, n: int) -> list[tuple[str, str]]:
    """n node policies for the seed, as (kind, USING expression): a lazy
    arm guarded by a column, an uncorrelated sub-select, a lazy arm guarded
    by the session's setting, the membership shapes deployments write (a
    sub-select over a membership table by IN, NOT IN and a correlated
    EXISTS, and tenant functions the planner inlines), then drawn ones, a
    third of them lazy."""
    rng = random.Random(f"policies:{seed}")
    out = [("lazy", f"CASE WHEN node_id > 0 THEN {_policy_expr(rng, 1)} ELSE {POLICY_RAISES} END"),
           ("subselect", f"node_type IN (SELECT unnest(ARRAY['Person', 'Post', 'Tag'])) "
                         f"OR ({_policy_expr(rng, 1)})"),
           ("lazy", f"CASE WHEN {POLICY_TENANT} IS NULL THEN {POLICY_RAISES} "
                    f"ELSE {_policy_expr(rng, 1)} END")]
    out += [("membership", e) for e in POLICY_MEMBERSHIP_SHAPES]
    while len(out) < n:
        e = _policy_expr(rng, 2)
        if rng.random() < 0.33:
            out.append(("lazy", _policy_lazy(rng, e)))
        else:
            out.append(("drawn", e))
    return out[:n]
