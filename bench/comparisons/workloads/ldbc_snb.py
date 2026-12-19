# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
LDBC Social Network Benchmark (SNB) Workloads for PlexariDB

Implements the LDBC Social Network Benchmark Interactive workload,
the industry standard for graph database performance comparison.

Scale factors (synthetic generator: Persons = 1000 × SF, KNOWS ≈ 8.3K × SF,
nodes ≈ 11K × SF; all edges grow faster than SF, since forum memberships
grow with both the Persons and the forums):
  SF0.1: 100 persons,     ~0.8K KNOWS,    ~1.1K total nodes (~4.7K edges)
  SF1:   1,000 persons,   ~8.3K KNOWS,    ~11K  total nodes (~59K edges)
  SF10:  10,000 persons,  ~84K KNOWS,     ~111K total nodes (~1.7M edges)
  SF100: 100,000 persons, ~836K KNOWS,    ~1.1M total nodes

LDBCBase implements 7 of the 14 LDBC Interactive Complex (IC) queries
(LDBCRealBase, for loaded LDBC data, adds the other seven and the seven
short reads):
  IC1:  Friends with given first name (BFS 1-3 hops + filter)
  IC2:  Recent messages from friends (1-hop + sort)
  IC3:  Friends in specific countries (2-hop + country filter)
  IC5:  Forum posts by friends-of-friends (3-hop aggregation)
  IC6:  Tag co-occurrence (2-hop + aggregation)
  IC11: Friends at company in country (2-hop + filter)
  IC13: Shortest path between persons (shortestPath)
"""

import contextlib
import os
import random
import math
import json
from typing import List, Tuple, Dict, Any
from .base import GraphWorkload, BenchmarkContext

# Realistic name pools
FIRST_NAMES = [
    "Alice",
    "Bob",
    "Charlie",
    "Diana",
    "Eve",
    "Frank",
    "Grace",
    "Henry",
    "Iris",
    "Jack",
    "Kate",
    "Leo",
    "Mary",
    "Nick",
    "Olivia",
    "Paul",
    "Quinn",
    "Rose",
    "Sam",
    "Tina",
    "Uma",
    "Victor",
    "Wendy",
    "Xavier",
    "Yuki",
    "Zoe",
    "Adam",
    "Beth",
    "Carl",
    "Donna",
    "Eric",
    "Fiona",
    "George",
    "Helen",
    "Ivan",
    "Julia",
    "Kevin",
    "Laura",
    "Mike",
    "Nancy",
    "Oscar",
    "Pam",
    "Ray",
    "Susan",
    "Tom",
    "Ursula",
    "Walt",
    "Xena",
]

LAST_NAMES = [
    "Smith",
    "Johnson",
    "Williams",
    "Brown",
    "Jones",
    "Garcia",
    "Miller",
    "Davis",
    "Rodriguez",
    "Martinez",
    "Hernandez",
    "Lopez",
    "Gonzalez",
    "Wilson",
    "Anderson",
    "Thomas",
    "Taylor",
    "Moore",
    "Jackson",
    "Martin",
    "Lee",
    "Perez",
    "Thompson",
    "White",
    "Harris",
    "Sanchez",
    "Clark",
    "Ramirez",
    "Lewis",
    "Robinson",
    "Walker",
    "Young",
    "Allen",
    "King",
]

COUNTRIES = [
    "United_States",
    "Germany",
    "France",
    "United_Kingdom",
    "Japan",
    "Brazil",
    "India",
    "China",
    "Australia",
    "Canada",
    "Italy",
    "Spain",
    "South_Korea",
    "Mexico",
    "Netherlands",
    "Sweden",
    "Switzerland",
    "Poland",
    "Turkey",
    "Argentina",
]

COMPANIES = [
    "TechCorp",
    "DataSystems",
    "CloudNet",
    "WebInnovate",
    "AppFactory",
    "CyberSafe",
    "NetStream",
    "CodeBase",
    "DigiMedia",
    "InfoGlobal",
    "SmartLogic",
    "ByteWorks",
    "QuantumSoft",
    "NeuroTech",
    "GreenEnergy",
]

TAGS = [
    "databases",
    "graph_theory",
    "machine_learning",
    "web_development",
    "cloud_computing",
    "cybersecurity",
    "data_science",
    "blockchain",
    "artificial_intelligence",
    "devops",
    "mobile_apps",
    "gaming",
    "networking",
    "operating_systems",
    "programming_languages",
    "algorithms",
    "distributed_systems",
    "computer_vision",
    "robotics",
    "quantum_computing",
]

FORUM_TITLES = [
    "Tech Discussion",
    "Science Forum",
    "Music Lovers",
    "Book Club",
    "Sports Talk",
    "Movie Reviews",
    "Travel Stories",
    "Cooking Tips",
    "Photography",
    "Art Gallery",
    "Gaming Hub",
    "Fitness Zone",
    "Finance Talk",
    "Career Advice",
    "DIY Projects",
]


class LDBCDataGenerator:
    """Generates LDBC-like social network data programmatically."""

    def __init__(self, scale_factor, vendor_name, seed=42):
        self.sf = scale_factor
        self.vendor = vendor_name
        self.rng = random.Random(seed)

        # Scale based on factor
        self.n_persons = int(1000 * scale_factor)
        self.n_knows = int(22000 * scale_factor)
        self.n_posts = int(8000 * scale_factor)
        self.n_comments = int(2000 * scale_factor)
        self.n_forums = max(10, int(100 * scale_factor))
        self.n_companies = min(len(COMPANIES), max(5, int(15 * scale_factor)))
        self.n_tags = min(len(TAGS), max(5, int(20 * scale_factor)))

        # Node ID ranges (non-overlapping)
        self.person_start = 1
        self.person_end = self.person_start + self.n_persons
        self.company_start = self.person_end
        self.company_end = self.company_start + self.n_companies
        self.country_start = self.company_end
        self.country_end = self.country_start + len(COUNTRIES)
        self.tag_start = self.country_end
        self.tag_end = self.tag_start + self.n_tags
        self.forum_start = self.tag_end
        self.forum_end = self.forum_start + self.n_forums
        self.post_start = self.forum_end
        self.post_end = self.post_start + self.n_posts
        self.comment_start = self.post_end
        self.comment_end = self.comment_start + self.n_comments

    def _pdb_node(self, node_id, label, props):
        # Mirror the Neo4j loader, which stores `id` as a property on every
        # node (see _neo4j_node: "CREATE (n:Label {id: $id, ...})").  PG's
        # native arm uses the node_id column directly, but the Bolt arm
        # routes Cypher through our engine — and `RETURN n.id` is a property
        # lookup, not a node-identity lookup.  Without this, all friend.id /
        # msg.id / forum.id projections come back NULL on the Bolt arm,
        # breaking DISTINCT + ORDER BY and producing fewer rows than Neo4j.
        props_with_id = {"id": node_id, **props}
        return (
            "SELECT pdb_create_node($node_id, $node_type, $properties::jsonb)",
            {"node_id": node_id, "node_type": label, "properties": props_with_id},
        )

    def _neo4j_node(self, node_id, label, props):
        prop_str = ", ".join(f"{k}: ${k}" for k in props)
        return (f"CREATE (n:{label} {{id: $id, {prop_str}}})", {"id": node_id, **props})

    def _pdb_edge(self, src, dst, label, props=None):
        if props is None:
            props = {}
        return (
            "SELECT pdb_create_edge($from_node::bigint, $to_node::bigint, $edge_type, $properties::jsonb)",
            {"from_node": src, "to_node": dst, "edge_type": label, "properties": props},
        )

    def _neo4j_edge(self, src, dst, label, props=None):
        if props is None:
            props = {}
        prop_str = ""
        if props:
            prop_str = " {" + ", ".join(f"{k}: ${k}" for k in props) + "}"
        return (
            f"MATCH (a {{id: $from_id}}), (b {{id: $to_id}}) CREATE (a)-[:{label}{prop_str}]->(b)",
            {"from_id": src, "to_id": dst, **props},
        )

    def _node(self, node_id, label, props):
        if self.vendor == "plexaridb":
            return self._pdb_node(node_id, label, props)
        else:
            # neo4j and plexaridb-bolt both use Cypher
            return self._neo4j_node(node_id, label, props)

    def _edge(self, src, dst, label, props=None):
        if self.vendor == "plexaridb":
            return self._pdb_edge(src, dst, label, props)
        else:
            return self._neo4j_edge(src, dst, label, props)

    def iter_nodes(self):
        """Yield (query, params) for every node. Streamed so the larger
        scale factors don't hold every node's tuple in memory at once.

        Note: any cross-references the edge phase needs from the node phase
        are recomputed deterministically from self.rng / config rather than
        cached, so we can yield-and-forget without maintaining maps.
        """
        # Countries
        for i, name in enumerate(COUNTRIES):
            yield self._node(self.country_start + i, "Country", {"name": name})

        # Companies
        for i in range(self.n_companies):
            nid = self.company_start + i
            name = COMPANIES[i % len(COMPANIES)]
            country_idx = self._companies_meta[i]
            yield self._node(
                nid, "Company", {"name": name, "country": COUNTRIES[country_idx]}
            )

        # Tags
        for i in range(self.n_tags):
            yield self._node(self.tag_start + i, "Tag", {"name": TAGS[i % len(TAGS)]})

        # Forums
        for i in range(self.n_forums):
            title = FORUM_TITLES[i % len(FORUM_TITLES)]
            yield self._node(
                self.forum_start + i,
                "Forum",
                {"title": title, "creationDate": self._forums_meta[i]},
            )

        # Persons
        for i in range(self.n_persons):
            nid = self.person_start + i
            meta = self._persons_meta[i]
            yield self._node(
                nid,
                "Person",
                {
                    "firstName": FIRST_NAMES[meta["fn"]],
                    "lastName": LAST_NAMES[meta["ln"]],
                    "birthday": meta["bday"],
                    "gender": "male" if meta["gen"] else "female",
                    "creationDate": meta["cd"],
                },
            )

        # Posts
        for i in range(self.n_posts):
            yield self._node(
                self.post_start + i,
                "Post",
                {
                    "creationDate": self._posts_meta[i]["cd"],
                    "length": self._posts_meta[i]["len"],
                },
            )

        # Comments
        for i in range(self.n_comments):
            yield self._node(
                self.comment_start + i,
                "Comment",
                {
                    "creationDate": self._comments_meta[i]["cd"],
                    "length": self._comments_meta[i]["len"],
                },
            )

    def iter_edges(self):
        """Yield (query, params) for every edge. Streamed."""
        # Company → Country IS_LOCATED_IN
        for i in range(self.n_companies):
            yield self._edge(
                self.company_start + i,
                self.country_start + self._companies_meta[i],
                "IS_LOCATED_IN",
            )

        # Person → Country IS_LOCATED_IN, optional Person → Company WORKS_AT
        for i in range(self.n_persons):
            nid = self.person_start + i
            meta = self._persons_meta[i]
            yield self._edge(nid, self.country_start + meta["ctry"], "IS_LOCATED_IN")
            if meta.get("co_idx") is not None:
                yield self._edge(
                    nid,
                    self.company_start + meta["co_idx"],
                    "WORKS_AT",
                    {"workFrom": meta["co_from"]},
                )

        # KNOWS relationships (precomputed during _build_meta to keep the
        # generator deterministic across iter_nodes / iter_edges calls).
        for src, dst, cd in self._knows_edges:
            yield self._edge(src, dst, "KNOWS", {"creationDate": cd})

        # Post-related edges
        for i in range(self.n_posts):
            pid = self.post_start + i
            meta = self._posts_meta[i]
            # HAS_CREATOR
            yield self._edge(pid, self.person_start + meta["creator"], "HAS_CREATOR")
            # HAS_TAG (1-3)
            for tag_idx in meta["tags"]:
                yield self._edge(pid, self.tag_start + tag_idx, "HAS_TAG")
            # CONTAINER_OF: forum -> post
            yield self._edge(self.forum_start + meta["forum"], pid, "CONTAINER_OF")

        # Comment edges
        for i in range(self.n_comments):
            cid = self.comment_start + i
            meta = self._comments_meta[i]
            yield self._edge(cid, self.person_start + meta["creator"], "HAS_CREATOR")
            yield self._edge(cid, self.post_start + meta["target"], "REPLY_OF")

        # Forum memberships
        for f in range(self.n_forums):
            fid = self.forum_start + f
            for pid in self._forum_members[f]:
                yield self._edge(fid, pid, "HAS_MEMBER")

    def _build_meta(self):
        """Pre-roll all randomized metadata once so iter_nodes and iter_edges
        produce identical, consistent records on each call. Stores compact
        per-entity dicts (~30-80 bytes each) instead of materialized
        (query_string, params_dict) tuples (~600+ bytes each), keeping the
        upfront memory bounded enough to stream SF100+ cleanly.
        """
        rng = self.rng
        # Companies
        self._companies_meta = [
            rng.randint(0, len(COUNTRIES) - 1) for _ in range(self.n_companies)
        ]
        # Forums
        self._forums_meta = [
            1262304000 + rng.randint(0, 315360000) for _ in range(self.n_forums)
        ]
        # Persons
        self._persons_meta = []
        for _ in range(self.n_persons):
            meta = {
                "fn": rng.randint(0, len(FIRST_NAMES) - 1),
                "ln": rng.randint(0, len(LAST_NAMES) - 1),
                "bday": 19500101 + rng.randint(0, 500000),
                "gen": rng.random() < 0.5,
                "ctry": rng.randint(0, len(COUNTRIES) - 1),
                "cd": 1262304000 + rng.randint(0, 315360000),
            }
            if rng.random() < 0.6:
                meta["co_idx"] = rng.randint(0, self.n_companies - 1)
                meta["co_from"] = 2000 + rng.randint(0, 20)
            else:
                meta["co_idx"] = None
            self._persons_meta.append(meta)

        # KNOWS — preferential attachment, dedup
        self._knows_edges = []
        seen = set()
        attempts = 0
        max_attempts = self.n_knows * 3
        while len(self._knows_edges) < self.n_knows and attempts < max_attempts:
            attempts += 1
            a = self.person_start + int(rng.paretovariate(1.5) % self.n_persons)
            b = self.person_start + rng.randint(0, self.n_persons - 1)
            if a == b or a >= self.person_end or b >= self.person_end:
                continue
            key = (min(a, b), max(a, b))
            if key in seen:
                continue
            seen.add(key)
            self._knows_edges.append((a, b, 1262304000 + rng.randint(0, 315360000)))
        # Free the dedup set; the edges list is the persistent state.
        del seen

        # Posts — store (creator_offset, creationDate, length, [tag_indices], forum_offset)
        self._posts_meta = []
        for _ in range(self.n_posts):
            n_tags = rng.randint(1, min(3, self.n_tags))
            self._posts_meta.append(
                {
                    "creator": rng.randint(0, self.n_persons - 1),
                    "cd": 1262304000 + rng.randint(0, 315360000),
                    "len": rng.randint(10, 500),
                    "tags": [rng.randint(0, self.n_tags - 1) for _ in range(n_tags)],
                    "forum": rng.randint(0, self.n_forums - 1),
                }
            )

        # Comments
        self._comments_meta = []
        for _ in range(self.n_comments):
            self._comments_meta.append(
                {
                    "creator": rng.randint(0, self.n_persons - 1),
                    "cd": 1262304000 + rng.randint(0, 315360000),
                    "len": rng.randint(5, 200),
                    "target": rng.randint(0, self.n_posts - 1),
                }
            )

        # Forum memberships
        self._forum_members = []
        for _ in range(self.n_forums):
            n_members = rng.randint(
                max(1, self.n_persons // 20), max(2, self.n_persons // 5)
            )
            self._forum_members.append(
                rng.sample(
                    range(self.person_start, self.person_end),
                    min(n_members, self.n_persons),
                )
            )

    def edge_count(self):
        """Exact edge count for the spinner / progress bar."""
        n = self.n_companies  # company -> country
        n += self.n_persons  # person -> country
        n += sum(1 for m in self._persons_meta if m.get("co_idx") is not None)
        n += len(self._knows_edges)
        for m in self._posts_meta:
            n += 2 + len(m["tags"])  # HAS_CREATOR + tags + CONTAINER_OF
        n += self.n_comments * 2  # HAS_CREATOR + REPLY_OF
        n += sum(len(m) for m in self._forum_members)
        return n

    def node_count(self):
        return (
            len(COUNTRIES)
            + self.n_companies
            + self.n_tags
            + self.n_forums
            + self.n_persons
            + self.n_posts
            + self.n_comments
        )

    def generate_all(self):
        """Backwards-compat: materialize everything. Avoid at the larger
        scale factors — use iter_nodes/iter_edges instead."""
        if not hasattr(self, "_persons_meta"):
            self._build_meta()
        return list(self.iter_nodes()), list(self.iter_edges())


class _StreamedDataset:
    """Iterable with a known length and a non-empty bool. Lets the bench
    orchestrator's len()/truthiness/for-loop work on a streamed source so
    the workload doesn't have to materialize millions of tuples up front."""

    __slots__ = ("_factory", "_count")

    def __init__(self, factory, count):
        # factory: zero-arg callable returning a fresh iterator. We re-call it
        # if anyone iterates twice (some bench paths do); the underlying data
        # is deterministic so both passes produce the same sequence.
        self._factory = factory
        self._count = count

    def __iter__(self):
        return self._factory()

    def __len__(self):
        return self._count

    def __bool__(self):
        return self._count > 0


def _is_cypher_vendor(vendor_name):
    """Check if vendor uses Cypher queries (Neo4j or PlexariDB via Bolt)."""
    return (
        "neo4j" in vendor_name
        or vendor_name == "plexaridb-bolt"
        or vendor_name == "memgraph"
    )


def _is_native_plexaridb(vendor_name):
    """Check if vendor is native PlexariDB (SQL via psycopg2)."""
    return vendor_name == "plexaridb"


# The store columns and indexes an LDBC graph carries
# (bench/ldbc_registrations.sql): the one list bench/load_ldbc.sh declares
# in its build transaction.  A registered property is read from its store
# column, not the node's JSONB; both setup paths register them before the
# build, so a graph loaded elsewhere gets them too.
REGISTRATIONS_FILE = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "..", "ldbc_registrations.sql"
)


def _read_registrations(path=REGISTRATIONS_FILE):
    """The file's statements, comments dropped, without the semicolon."""
    stmts = []
    with open(path) as f:
        for line in f:
            line = line.split("--", 1)[0].strip()
            if line:
                stmts.append(line.rstrip(";").strip())
    return tuple(stmts)


HOT_PROPERTY_REGISTRATIONS = _read_registrations()

# The node columns a loaded real-LDBC store must carry, clean, for the
# guarded build to skip: the four node registrations above.
REQUIRED_HOT_COLUMNS = (
    ("creationDate", "Post"),
    ("creationDate", "Comment"),
    ("id", "Person"),
    ("id", "Forum"),
)


def _guarded_store_build():
    """Build the store unless a loaded, non-stale one already carries the
    registered columns.

    Real LDBC data is loaded once and never mutated by the bench, so a
    loaded, non-stale store is the store: at the largest scale factors a
    build stages billions of edges for most of an hour, and six
    iterations rebuilding it would be hours of measuring nothing.  A store built before the registrations
    existed lacks the columns the arms read, so it is rebuilt once.
    """
    pairs = ", ".join(f"('{k}', '{t}')" for k, t in REQUIRED_HOT_COLUMNS)
    return (
        "SELECT pdb_graph_store_build() "
        "WHERE NOT EXISTS (SELECT 1 FROM pdb_graph_store_health() h "
        "WHERE h.loaded AND NOT h.stale "
        "AND (SELECT count(*) FROM pdb_store_hot_prop_report() r "
        f"WHERE r.clean AND (r.prop_key, r.node_type) IN ({pairs})) "
        f"= {len(REQUIRED_HOT_COLUMNS)})"
    )


def _friends_of_cte(person_id):
    """A materialized CTE `friends(ids)` holding the person's KNOWS
    neighbors in both directions as one bigint[], read from the CSR."""
    return f"""
                WITH friends AS MATERIALIZED (
                    SELECT COALESCE(array_agg(fid), '{{}}'::bigint[]) AS ids FROM (
                        SELECT to_node AS fid
                        FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 0)
                        UNION
                        SELECT from_node
                        FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 1)
                    ) f
                )"""


def _build_ic6_prepared(is_real_ldbc):
    """Return the (sql, params) tuple for the ic6_prepared PREPARE.

    Two shapes, both friends-first: the seed Person's friends' Posts are
    found before the seed tag filters them, because starting from the
    tag would expand more Posts than the friends author.

    Real LDBC (real_sf*) — every hop from the store's CSR (compressed
    sparse row) adjacency through pdb_csr_expand.  The
    HAS_CREATOR.from_node BETWEEN [1e14, 2e14) gate uses the loader's
    Post id namespace (bench/load_ldbc.sh) to pick Posts with no per-row
    node_type lookup.

    Synthetic — joins over pdb_edges.  Synthetic node ids carry no type
    namespace, so Posts are picked by a join to pdb_nodes on
    node_type = 'Post'.
    """
    if is_real_ldbc:
        # Every hop from the CSR (pdb_csr_expand): the friends, their
        # Posts (HAS_CREATOR incoming, the Post namespace gate as the
        # label proxy), the Posts carrying the seed tag (HAS_TAG out,
        # filtered to the tag id), and the co-occurring tags counted by
        # id; names are read for the few hundred survivors and the
        # final grouping is by name, so two tags sharing a name merge
        # into one row.  Every anchor array is COALESCEd to
        # empty: a seed with no friends must answer no rows, not an
        # error from a NULL anchor.
        sql = """
            PREPARE ic6_prepared (BIGINT, TEXT, TEXT) AS
            WITH tag_id AS MATERIALIZED (
                SELECT node_id FROM pdb_nodes
                WHERE node_labels @> ARRAY['Tag']::text[] AND properties->>'name' = $2
                LIMIT 1
            ),
            friends AS MATERIALIZED (
                SELECT COALESCE(array_agg(fid), '{}'::bigint[]) AS ids FROM (
                    SELECT to_node AS fid
                    FROM pdb_csr_expand(ARRAY[$1], 'KNOWS', 0)
                    UNION
                    SELECT from_node
                    FROM pdb_csr_expand(ARRAY[$1], 'KNOWS', 1)
                ) f
            ),
            friend_posts AS MATERIALIZED (
                SELECT COALESCE(array_agg(DISTINCT c.from_node), '{}'::bigint[]) AS ids
                FROM friends, pdb_csr_expand(friends.ids, 'HAS_CREATOR', 1) c
                WHERE c.from_node BETWEEN 100000000000000
                                      AND 200000000000000
            ),
            posts_with_tag AS MATERIALIZED (
                SELECT COALESCE(array_agg(ht.from_node), '{}'::bigint[]) AS ids
                FROM friend_posts fp, tag_id ti,
                     pdb_csr_expand(fp.ids, 'HAS_TAG', 0) ht
                WHERE ht.to_node = ti.node_id
            ),
            other_tags AS MATERIALIZED (
                SELECT ht2.to_node AS tag_id, COUNT(*) AS count
                FROM posts_with_tag pwt, tag_id ti,
                     pdb_csr_expand(pwt.ids, 'HAS_TAG', 0) ht2
                WHERE ht2.to_node <> ti.node_id
                GROUP BY ht2.to_node
            )
            SELECT other_tag.properties->>'name' AS tag_name,
                   SUM(ot.count)::bigint AS count
            FROM other_tags ot
            JOIN pdb_nodes other_tag ON other_tag.node_id = ot.tag_id
            GROUP BY other_tag.properties->>'name'
            ORDER BY count DESC, tag_name
            LIMIT 10
        """
    else:
        # Friends-first with a MATERIALIZED fence and per-post HAS_TAG
        # probes.  Starting from the seed Person's few friends gives a
        # small set of their messages; starting from the tag would
        # enumerate every post that carries it.  The fence matters too:
        # without MATERIALIZED on friend_posts the planner can hash every
        # HAS_TAG edge of the seed tag and probe that hash with the
        # friends' posts, which costs as much as starting from the tag.
        # With it, the planner sees friend_posts as a small relation and
        # picks a nested loop of one HAS_TAG index probe per post.
        #
        # Final shape: one CTE for tag_id, one MATERIALIZED CTE for
        # friend_posts, then the main SELECT keeps the Posts among them
        # (a join to pdb_nodes on node_type, since synthetic ids carry no
        # namespace) and joins them against HAS_TAG twice — once
        # filtered to the seed tag (the post must carry that tag), once
        # unfiltered (the post's other tags for the histogram).
        #
        # No DISTINCT on the final aggregate: the LDBC Cypher pattern
        # uses count(*), which counts every (friend → HAS_CREATOR →
        # post → HAS_TAG → tag) pattern instance.  Synthetic data has
        # duplicate HAS_TAG edges; deduplicating would diverge from
        # Neo4j and break the accuracy validator's exact comparison.
        sql = """
            PREPARE ic6_prepared (BIGINT, TEXT, TEXT) AS
            WITH tag_id AS MATERIALIZED (
                SELECT node_id FROM pdb_nodes
                WHERE node_labels @> ARRAY['Tag']::text[] AND properties->>'name' = $2
                LIMIT 1
            ),
            friend_posts AS MATERIALIZED (
                SELECT DISTINCT creator.from_node AS post_id
                FROM pdb_edges k
                JOIN pdb_edges creator
                  ON creator.to_node = CASE WHEN k.from_node = $1
                                            THEN k.to_node
                                            ELSE k.from_node END
                 AND creator.edge_type = 'HAS_CREATOR'
                WHERE k.edge_type = 'KNOWS'
                  AND (k.from_node = $1 OR k.to_node = $1)
            )
            SELECT other_tag.properties->>'name' AS tag_name,
                   COUNT(*) AS count
            FROM friend_posts fp
            -- Restrict to posts, as the Cypher side's (post:Post) does:
            -- without the join, any message with a HAS_CREATOR edge, a
            -- comment included, would count, and the two engines would not
            -- answer the same question.  The real-LDBC branch above
            -- restricts through the node-id namespace
            -- (`creator.from_node BETWEEN 1e14 AND 2e14`); the synthetic
            -- scales' ids carry no namespace, so this branch joins on
            -- node_type.  On data with comments the two versions can return
            -- entirely different rows, not just more of them.
            JOIN pdb_nodes post_node
              ON post_node.node_id = fp.post_id
             AND post_node.node_type = 'Post'
            JOIN pdb_edges ht_seed
              ON ht_seed.from_node = fp.post_id
             AND ht_seed.edge_type = 'HAS_TAG'
             AND ht_seed.to_node = (SELECT node_id FROM tag_id)
            JOIN pdb_edges ht2
              ON ht2.from_node = fp.post_id
             AND ht2.edge_type = 'HAS_TAG'
             AND ht2.to_node <> ht_seed.to_node
            JOIN pdb_nodes other_tag ON other_tag.node_id = ht2.to_node
            GROUP BY other_tag.properties->>'name'
            ORDER BY count DESC, tag_name
            LIMIT 10
        """
    return (sql, {})


class LDBCBase(GraphWorkload):
    """Base class for LDBC SNB workloads."""

    SCALE_FACTOR = 0.1

    def __init__(self, benchmark_context: BenchmarkContext):
        gen = LDBCDataGenerator(self.SCALE_FACTOR, benchmark_context.vendor_name)
        total_nodes = gen.comment_end
        total_edges = gen.n_knows + gen.n_posts * 4 + gen.n_comments * 2 + gen.n_persons
        super().__init__(
            benchmark_context, node_count=total_nodes, edge_count=total_edges
        )
        self._generator = gen

    def _seed_person_id(self):
        """The Person ID used as the starting point for IC1/2/3/5/6/11/13.

        Synthetic workloads pick a Person 1% into the generator's range so
        the seed has a representative friend-count.  The generator's KNOWS
        edges follow a Pareto degree distribution; the first ~1% of IDs
        are "celebrity" hubs with near-fully-connected friend lists (the
        Pareto sampler picks low offsets most often by construction).
        Seeding from that head fans the 2-hop friend → forum-membership
        queries (ic2, ic5) out to ~all forum-membership edges in the
        graph, which is not a real-LDBC-shaped workload.  Real-LDBC
        workloads override this to pick from actual data.
        """
        # 1% offset is enough to clear the celebrity head at all scales
        # (SF0.1 → offset 1, SF1 → 10, SF10 → 100, SF100 → 1000);
        # `max(2, ...)` preserves "not person_start itself" at tiny scales.
        offset = max(2, self._generator.n_persons // 100)
        return self._generator.person_start + offset

    def _seed_ic6_person_id(self):
        """The Person ID for IC6 specifically.

        IC6 needs a seed whose friends authored POSTS carrying the seed tag.
        That is a stricter condition than the other queries impose, and a seed
        satisfying it at one scale does not necessarily satisfy it at another
        -- a seed checked only at a smaller scale can return no rows at a
        larger one.

        Defaults to the shared seed, which every scale that has not been
        checked uses.  A scale overrides this ONLY with a seed it has
        verified returns rows at that scale.
        """
        return self._seed_person_id()

    def _seed_person_id_2(self):
        """Second seed Person, used by IC13 (shortest path between two persons).

        Synthetic workloads use the midpoint of the Person range. Real-LDBC
        workloads override.
        """
        return self._generator.person_start + self._generator.n_persons // 2

    # -----------------------------------------------------------------
    # Parameter sets.  A workload with a parameter file (see
    # bench/comparisons/ldbc_params.py) runs every seeded query once
    # per set; the base class has one implicit set -- its constants --
    # so a runner written against parameter_sets()/activate() drives
    # every workload the same way.
    # -----------------------------------------------------------------

    def parameter_sets(self, query_name):
        """The parameter sets a query runs over: [None] means "the
        workload's fixed seed", the single-set shape every workload
        without a parameter file keeps."""
        return [None]

    @contextlib.contextmanager
    def activate(self, param_set):
        """Make ``param_set`` the seed source for the duration."""
        yield

    def dataset_generator(self):
        # Build the deterministic randomized metadata once (cheap dicts) and
        # then expose nodes-then-edges as a streamed iterable. Bench runners
        # iterate, batch by 50K, and flush — they never need the whole list
        # in memory. A materialized list holds every node and edge as Python
        # objects at once, which does not fit at the larger scale factors.
        gen = self._generator
        if not hasattr(gen, "_persons_meta"):
            gen._build_meta()
        total = gen.node_count() + gen.edge_count()

        def _stream():
            yield from gen.iter_nodes()
            yield from gen.iter_edges()

        return _StreamedDataset(_stream, total)

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        if "neo4j" in self.benchmark_context.vendor_name:
            return [
                ("CREATE INDEX person_id IF NOT EXISTS FOR (p:Person) ON (p.id)", {}),
                (
                    "CREATE INDEX person_first IF NOT EXISTS FOR (p:Person) ON (p.firstName)",
                    {},
                ),
                ("CREATE INDEX post_id IF NOT EXISTS FOR (p:Post) ON (p.id)", {}),
                ("CREATE INDEX company_id IF NOT EXISTS FOR (c:Company) ON (c.id)", {}),
                ("CREATE INDEX country_id IF NOT EXISTS FOR (c:Country) ON (c.id)", {}),
                ("CREATE INDEX tag_id IF NOT EXISTS FOR (t:Tag) ON (t.id)", {}),
            ]
        elif self.benchmark_context.vendor_name == "memgraph":
            return [
                ("CREATE INDEX ON :Person(id)", {}),
                ("CREATE INDEX ON :Person(firstName)", {}),
                ("CREATE INDEX ON :Post(id)", {}),
                ("CREATE INDEX ON :Company(id)", {}),
                ("CREATE INDEX ON :Country(id)", {}),
                ("CREATE INDEX ON :Tag(id)", {}),
                ("CREATE INDEX ON :Tag(name)", {}),
            ]
        return []

    def post_load_queries(self) -> List[Tuple[str, Dict[str, Any]]]:
        if "neo4j" in self.benchmark_context.vendor_name:
            return [
                # GDS projection for performance queries (Person + KNOWS, undirected)
                (
                    "CALL gds.graph.project('ldbcGraph', 'Person', {KNOWS: {orientation: 'UNDIRECTED'}})",
                    {},
                ),
            ]
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            # NOTE for plexaridb-bolt at the largest scale factors: a seed
            # Person can have more KNOWS edges than the default
            # plexaridb.cypher_supernode_degree_cap (10000).  ic2 in
            # particular needs to see all friends to pick the correct
            # top-20 messages; with the cap in effect, PG-Bolt samples
            # only the first 10,000 friends and the row content diverges
            # from Neo4j.  The Bolt protocol doesn't accept `SET <guc>`,
            # so the cap must be raised at the database level before the
            # bench runs:
            #
            #     ALTER DATABASE plexaridb SET
            #         plexaridb.cypher_supernode_degree_cap = 0;
            #
            # This applies to all new Bolt sessions.  Production keeps
            # the default 10,000 as a defense-in-depth limit; the bench is
            # exempt for accuracy parity with Neo4j.
            setup = [
                # Prewarm graph data into PostgreSQL shared buffers
                ("CALL pdb.prewarm() YIELD result RETURN result", {}),
            ]
            if self.benchmark_context.vendor_name == "plexaridb-bolt":
                # The Person+KNOWS projection the algorithm queries run on.
                # SQL, executed through the runner's setup side-channel:
                # a Bolt pass must build what it measures, not inherit it
                # from a native pass in the same engine lifetime.
                setup += [(stmt, {}) for stmt in HOT_PROPERTY_REGISTRATIONS]
                if isinstance(self, LDBCRealBase):
                    # The same guarded build as the native setup: a store
                    # without the registered columns is rebuilt once.
                    setup.append((_guarded_store_build(), {}))
                setup += [
                    (
                        "SELECT pdb_projection_drop('ldbc_persons_knows') "
                        "WHERE EXISTS (SELECT 1 FROM pdb_projection_list() "
                        "WHERE name = 'ldbc_persons_knows')",
                        {},
                    ),
                    (
                        "SELECT pdb_projection_create('ldbc_persons_knows', "
                        '\'{"node_types": "Person", "edge_types": "KNOWS"}\'::jsonb)',
                        {},
                    ),
                ]
            return setup
        elif _is_native_plexaridb(self.benchmark_context.vendor_name):
            return [
                # Force custom plans for the prepared ic6 statement below:
                # a generic plan for its 6-way join loses the seed-specific
                # selectivity after five executions.  Session-scoped GUC,
                # persists for the lifetime of the bench connection.
                (
                    "SET plan_cache_mode = force_custom_plan",
                    {},
                ),
                # Enable parallel Leiden local-move with 4 workers.  The
                # serial path is a single-threaded sweep over every node,
                # dominated by the heavy-degree seed person; the workers
                # split the local-move pass with atomic-OpenMP updates.
                # Default is 0 (serial = deterministic); the bench opts in
                # because it measures speed and Leiden is robust to ordering.
                (
                    "SET plexaridb.leiden_parallel_workers = 4",
                    {},
                ),
                # No edge-adjacency index is created here.  The covering
                # pair (from_node, edge_type) INCLUDE (to_node) and its
                # to-side twin are retired in sql/indexes.toml: the
                # CSR-backed pdb_graph_idx pair serves those lookups.  A
                # step that recreates them leaves the database carrying
                # retired indexes the planner prefers, and every number
                # then measures them.  The harness creates only registry
                # indexes and the BENCH_INDEXES declared below.
                # Functional index on (creationDate DESC) for Post/Comment nodes.
                # Lets ic2 do an index-scan-backwards LIMIT 20 instead of
                # sorting every message reachable from the friend set —
                # the sort key (properties->>'creationDate')::bigint can't be
                # served by any plain index, so we precompute the bigint.
                # ic1: filter Persons by firstName.  Without this index PG
                # scans every Person reachable from pdb_friends_within (tens
                # of thousands at the real scales) and applies the JSONB
                # filter per row.  With it the planner does the firstName
                # equality scan first (a few dozen rows) and hash-joins
                # them against the friend set.
                # Both are heap indexes: a store-backed pdb_nodes (the node
                # table on the graph access method) takes no index but its
                # own, and there the typed column (creationDate on Post and
                # Comment) and the value-sorted pairs (Person.firstName)
                # serve the same lookups from the store.  A heap pdb_nodes
                # still gets both.
                (
                    "DO $$ BEGIN "
                    "IF (SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam "
                    "WHERE c.oid = 'pdb_nodes'::regclass) = 'heap' THEN "
                    "EXECUTE 'CREATE INDEX IF NOT EXISTS idx_pdb_nodes_msg_creationdate "
                    "ON pdb_nodes (((properties->>''creationDate'')::bigint) DESC) "
                    "WHERE node_type IN (''Post'', ''Comment'')'; "
                    "EXECUTE 'CREATE INDEX IF NOT EXISTS idx_pdb_nodes_person_firstname "
                    "ON pdb_nodes ((properties->>''firstName'')) "
                    "WHERE node_type = ''Person'''; "
                    "END IF; END $$",
                    {},
                ),
                ("ANALYZE pdb_nodes", {}),
                ("ANALYZE pdb_edges_topology", {}),
                ("ANALYZE pdb_edge_payload", {}),
                ("SELECT pdb_prewarm()", {}),
                # Build the in-memory CSR graph store. This is the apples-to-apples
                # equivalent of Neo4j's gds.graph.project — both materialize the
                # row store into an in-memory adjacency representation that the
                # graph algorithms can consume without hitting SQL.
                # Real LDBC data is loaded once and never mutated by the
                # bench, so a loaded, non-stale store is the store: build it
                # on the first iteration only.  At the largest scale
                # factors a build stages billions of edges for most of an
                # hour; six iterations (native + Bolt) rebuilding it would
                # be hours of measuring nothing.
                # Synthetic scales reload the data every iteration and keep
                # the unconditional build.
                # The registered property columns the store-side arms read:
                # the message creationDate for ic2's top-k (native
                # pdb_csr_topk, Cypher's bounded chain), Person.id for the
                # {id: N} anchor probe, WORKS_AT.workFrom for ic11's sort
                # key.  Registered BEFORE the build, on both setup paths;
                # captured at the build.  Neo4j's equivalent is the property
                # index its loader creates.
                *[(stmt, {}) for stmt in HOT_PROPERTY_REGISTRATIONS],
                (
                    _guarded_store_build()
                    if isinstance(self, LDBCRealBase)
                    else "SELECT pdb_graph_store_build()",
                    {},
                ),
                # Build a Person+KNOWS projection so the performance queries
                # (PageRank, community detection) run against the same scope
                # as Neo4j's `ldbcGraph` (Person + KNOWS, undirected). Without
                # this PG runs the algorithm over the full graph (every node
                # type) while Neo4j runs it over the Person nodes alone — a
                # scope mismatch that drowns the actual algorithm comparison.
                (
                    "SELECT pdb_projection_drop('ldbc_persons_knows') "
                    "WHERE EXISTS (SELECT 1 FROM pdb_projection_list() "
                    "WHERE name = 'ldbc_persons_knows')",
                    {},
                ),
                (
                    "SELECT pdb_projection_create('ldbc_persons_knows', "
                    '\'{"node_types": "Person", "edge_types": "KNOWS"}\'::jsonb)',
                    {},
                ),
                # Pre-prepare ic6 (see _build_ic6_prepared for its shapes):
                #   1. The seed tag's node_id is resolved ONCE in a CTE
                #      rather than by joining pdb_nodes per row to filter
                #      by tag name.
                #   2. On real LDBC, HAS_CREATOR.from_node is constrained
                #      to the Post namespace [1e14, 2e14) — Posts are
                #      namespaced by bench/load_ldbc.sh — so PG skips a
                #      per-row `node_type='Post'` lookup.
                #
                # The PREPARE is session-scoped; the bench reuses one
                # connection across all queries so EXECUTE finds it.  The
                # third argument at the EXECUTE call site
                # (ic6_prepared(p, t, t)) is unused by both shapes; the
                # PREPARE declares it so that call site's three arguments
                # match.
                #
                # The [1e14, 2e14) namespace gate is a real-LDBC-only
                # optimization (bench/load_ldbc.sh namespaces Posts there).
                # Synthetic workloads place Posts in small contiguous
                # integer IDs, so the synthetic shape joins pdb_nodes on
                # `node_type='Post'` instead — slower, but it finds the
                # Posts rather than an empty set.
                _build_ic6_prepared(isinstance(self, LDBCRealBase)),
            ]
        return []

    # ===================================================================
    # LDBC IC1: Friends with given first name (BFS 1-3 hops + filter)
    # ===================================================================
    def benchmark__interactive__ic1_friends_by_name(self):
        """IC1: Given a Person, find friends up to 3 hops with a given first name."""
        person_id = self._seed_person_id()
        target_name = "Alice"
        v = self.benchmark_context.vendor_name

        if _is_native_plexaridb(v):
            # Cypher does undirected `-[:KNOWS*1..3]-`. pdb_friends_within
            # walks bidirectional KNOWS in the CSR.
            # Neo4j's `[:KNOWS*1..3]` cycles back through the start node
            # if it's reachable in 2 or 4 hops; pdb_friends_within
            # excludes the start node — strict-DROP-IN parity requires
            # the start node UNIONed back in if it matches the filter.
            #
            # Critical optimization: select Persons by firstName FIRST
            # and hash-join against the friend set.  The name lookup is
            # the store's value-sorted pairs over Person.firstName
            # (pdb_store_node_lookup, registered in
            # HOT_PROPERTY_REGISTRATIONS) -- the node table is on the
            # graph access method, which carries no B-tree over the JSONB.
            # Without a name-first lookup, PG scans every row
            # pdb_friends_within returns (tens of thousands at the real
            # scales) and applies the JSONB firstName filter per row.  The
            # JSONB equality stays as the check.
            return (
                f"""
                WITH friend_set AS MATERIALIZED (
                    SELECT node_id FROM pdb_friends_within({person_id}, 3, 'KNOWS')
                    UNION SELECT {person_id}
                )
                SELECT DISTINCT n.node_id, n.properties->>'firstName' AS first_name,
                       n.properties->>'lastName' AS last_name
                FROM pdb_nodes n
                JOIN friend_set fs ON fs.node_id = n.node_id
                WHERE n.node_id IN (SELECT pdb_store_node_lookup('Person', 'firstName', '{target_name}'))
                  AND n.node_type = 'Person'
                  AND n.properties->>'firstName' = '{target_name}'
                ORDER BY n.node_id
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS*1..3]-(friend:Person)
                WHERE friend.firstName = '{target_name}'
                RETURN DISTINCT friend.id, friend.firstName, friend.lastName
                ORDER BY friend.id
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC2: Recent messages from friends (1-hop + sort)
    # ===================================================================
    def benchmark__interactive__ic2_recent_messages(self):
        """IC2: Given a Person, find most recent Posts/Comments by their friends."""
        person_id = self._seed_person_id()

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # Friends from the CSR, then the 20 newest of their messages
            # from the store's registered creationDate column
            # (pdb_csr_topk: a bounded heap over the column, no heap row
            # read for the losers), then the 20 survivors' rows.  Walking
            # the creationDate index backwards and testing each message
            # for a KNOWS edge to the seed costs one probe per message
            # newer than the answer, and a friends-first join that reads
            # the sort key from each message's heap row costs one heap
            # fetch per friend message; the bounded heap avoids both.
            return (
                _friends_of_cte(person_id)
                + f""",
                top AS MATERIALIZED (
                    SELECT t.dst_node AS message_id, t.src_node AS friend_id,
                           t.key_value AS creation_date
                    FROM friends,
                         pdb_csr_topk(friends.ids, 'HAS_CREATOR', 1,
                                      'creationDate', 20, true) t
                )
                SELECT p.node_id AS message_id,
                       (p.properties->>'creationDate')::bigint AS creation_date,
                       p.properties->>'length' AS msg_length,
                       top.friend_id,
                       n.properties->>'firstName' AS friend_name
                FROM top
                JOIN pdb_nodes p ON p.node_id = top.message_id
                JOIN pdb_nodes n ON n.node_id = top.friend_id
                ORDER BY (p.properties->>'creationDate')::bigint DESC
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            v = self.benchmark_context.vendor_name
            if v == "plexaridb-bolt":
                # HAS_CREATOR only comes from Post/Comment, no labels filter needed
                return (
                    f"""
                    MATCH (p:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)<-[:HAS_CREATOR]-(msg)
                    RETURN msg.id AS messageId, msg.creationDate AS creationDate,
                           friend.id AS friendId, friend.firstName AS friendName
                    ORDER BY msg.creationDate DESC
                    LIMIT 20
                """,
                    {},
                )
            else:
                return (
                    f"""
                    MATCH (p:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)<-[:HAS_CREATOR]-(msg)
                    WHERE msg:Post OR msg:Comment
                    RETURN msg.id AS messageId, msg.creationDate AS creationDate,
                           friend.id AS friendId, friend.firstName AS friendName
                    ORDER BY msg.creationDate DESC
                    LIMIT 20
                """,
                    {},
                )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC3: Friends in specific countries (2-hop + country filter)
    # ===================================================================
    def benchmark__interactive__ic3_friends_in_countries(self):
        """IC3: Given a Person, find friends (1-2 hops) located in specific countries."""
        person_id = self._seed_person_id()
        country1 = "Germany"
        country2 = "France"

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # pdb_friends_within walks bidirectional KNOWS in the CSR
            # instead of a recursive CTE bitmap-OR scan.
            # Country IDs are pre-resolved into an
            # int8[] so the planner uses idx_pdb_edges_to_type_covering
            # instead of unmarshalling JSONB per row.
            return (
                f"""
                SELECT DISTINCT f.node_id AS friend_id,
                       n.properties->>'firstName' AS first_name,
                       c.properties->>'name' AS country
                FROM pdb_friends_within({person_id}, 2, 'KNOWS') f
                JOIN pdb_edges loc ON loc.from_node = f.node_id
                    AND loc.edge_type = 'IS_LOCATED_IN'
                    AND loc.to_node = ANY((
                        SELECT array_agg(node_id) FROM (
                            SELECT node_id FROM pdb_nodes
                            WHERE node_labels @> ARRAY['Country']::text[]
                              AND properties->>'name' IN ('{country1}', '{country2}')
                            UNION ALL
                            SELECT node_id FROM pdb_nodes
                            WHERE node_labels @> ARRAY['Place']::text[]
                              AND properties->>'name' IN ('{country1}', '{country2}')
                        ) cp
                    )::bigint[])
                JOIN pdb_nodes c ON c.node_id = loc.to_node
                JOIN pdb_nodes n ON n.node_id = f.node_id
                ORDER BY friend_id
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS*1..2]-(friend:Person)
                      -[:IS_LOCATED_IN]->(country:Country)
                WHERE country.name IN ['{country1}', '{country2}']
                RETURN DISTINCT friend.id, friend.firstName, country.name
                ORDER BY friend.id
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC5: Forum posts by friends-of-friends (3-hop aggregation)
    # ===================================================================
    def benchmark__interactive__ic5_forum_activity(self):
        """IC5: Given a Person, find Forums that their friends are members of, count posts."""
        person_id = self._seed_person_id()

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # Two shape choices:
            #   1. Constrain HAS_MEMBER.from_node to the LDBC Forum
            #      namespace [3e14, 4e14) so no Forum-type lookup
            #      against pdb_nodes runs per membership edge.
            #   2. Defer the title pdb_nodes JOIN until AFTER LIMIT 20 —
            #      only the top 20 Forums' titles are read.
            #
            # The [3e14, 4e14) namespace gate is the LDBC datagen's
            # Forum ID range — only valid on real_sf*.  Synthetic
            # workloads place Forums in small contiguous integer IDs
            # so the gate falls back to a node-type lookup there
            # (slower but correct).  Without this branch, ic5 returns 0 rows on
            # synthetic and the head-to-head looks like a phantom win.
            is_real = isinstance(self, LDBCRealBase)
            if is_real:
                forum_gate = (
                    "WHERE m.from_node BETWEEN 300000000000000\n"
                    "                                         AND 400000000000000"
                )
            else:
                forum_gate = (
                    "WHERE EXISTS (SELECT 1 FROM pdb_nodes fn\n"
                    "                                  WHERE fn.node_id = m.from_node\n"
                    "                                    AND fn.node_type = 'Forum')"
                )
            # Friends and their forums from the CSR, the post count per
            # forum from pdb_csr_degree (a run-length read of each forum's
            # CONTAINER_OF sub-range; 0 for a forum without posts), the
            # 20 titles after the LIMIT.  No step probes pdb_edges once
            # per forum, which would cost an index probe for every
            # candidate forum.
            return (
                _friends_of_cte(person_id)
                + f""",
                forums AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT m.from_node), '{{}}'::bigint[]) AS ids
                    FROM friends, pdb_csr_expand(friends.ids, 'HAS_MEMBER', 1) m
                    {forum_gate}
                ),
                counts AS MATERIALIZED (
                    SELECT d.node_id AS forum_id, d.degree AS post_count
                    FROM forums, pdb_csr_degree(forums.ids, 'CONTAINER_OF', 0) d
                ),
                top_forums AS (
                    SELECT forum_id, post_count FROM counts
                    ORDER BY post_count DESC, forum_id
                    LIMIT 20
                )
                SELECT tf.forum_id, n.properties->>'title' AS title,
                       tf.post_count
                FROM top_forums tf
                JOIN pdb_nodes n ON n.node_id = tf.forum_id
                ORDER BY tf.post_count DESC, tf.forum_id
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)
                      <-[:HAS_MEMBER]-(forum:Forum)-[:CONTAINER_OF]->(post:Post)
                RETURN forum.id AS forumId, forum.title AS title,
                       count(DISTINCT post) AS postCount
                ORDER BY postCount DESC, forumId
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC6: Tag co-occurrence (2-hop + aggregation)
    # ===================================================================
    def benchmark__interactive__ic6_tag_cooccurrence(self):
        """IC6: Given a Person and a Tag, find other Tags that co-occur on friends' posts."""
        person_id = self._seed_ic6_person_id()
        tag_name = "databases"

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # Use the prepared statement created in post_load_queries —
            # planning the six-way join costs far more than running it,
            # and Neo4j caches Cypher plans, so this is the fair compare.
            return (
                f"EXECUTE ic6_prepared({person_id}, '{tag_name}', '{tag_name}')",
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)
                      <-[:HAS_CREATOR]-(post:Post)-[:HAS_TAG]->(tag:Tag {{name: '{tag_name}'}})
                WITH post
                MATCH (post)-[:HAS_TAG]->(otherTag:Tag)
                WHERE otherTag.name <> '{tag_name}'
                RETURN otherTag.name AS tagName, count(*) AS count
                ORDER BY count DESC, tagName
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC11: Friends working at company in country (2-hop + filter)
    # ===================================================================
    def benchmark__interactive__ic11_friends_at_company(self):
        """IC11: Given a Person, find friends (1-2 hops) who work at a company in a given country."""
        person_id = self._seed_person_id()
        country = "Germany"

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # See ic3 for the same friends fastpath rationale.
            return (
                f"""
                SELECT DISTINCT
                       (w.properties->>'workFrom')::int AS work_from_int,
                       f.node_id AS friend_id,
                       n.properties->>'firstName' AS first_name,
                       comp.properties->>'name' AS company_name,
                       w.properties->>'workFrom' AS work_from
                FROM pdb_friends_within({person_id}, 2, 'KNOWS') f
                JOIN pdb_edges w ON w.from_node = f.node_id AND w.edge_type = 'WORKS_AT'
                    AND w.to_node = ANY((
                        SELECT array_agg(node_id) FROM (
                            SELECT node_id FROM pdb_nodes
                            WHERE node_labels @> ARRAY['Company']::text[]
                              AND properties->>'country' = '{country}'
                            UNION ALL
                            SELECT node_id FROM pdb_nodes
                            WHERE node_labels @> ARRAY['Organisation']::text[]
                              AND properties->>'country' = '{country}'
                        ) co
                    )::bigint[])
                JOIN pdb_nodes comp ON comp.node_id = w.to_node
                JOIN pdb_nodes n ON n.node_id = f.node_id
                ORDER BY work_from_int, friend_id, company_name
                LIMIT 10
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS*1..2]-(friend:Person)
                      -[w:WORKS_AT]->(company:Company)
                WHERE company.country = '{country}'
                RETURN DISTINCT friend.id, friend.firstName,
                       company.name, w.workFrom
                ORDER BY w.workFrom, friend.id, company.name
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # LDBC IC13: Shortest path between two persons
    # ===================================================================
    def benchmark__interactive__ic13_shortest_path(self):
        """IC13: Find the shortest path between two Persons via KNOWS relationships."""
        person1 = self._seed_person_id()
        person2 = self._seed_person_id_2()

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # pdb_find_shortest_path(start, target, edge_type) takes
            # BIGINT ids, which the namespaced LDBC ids (above 2^31) need,
            # and walks KNOWS edges only.
            #
            # WHERE path IS NOT NULL matches Neo4j's shortestPath shape:
            # Neo4j returns 0 rows when no path exists; the int64
            # pdb_find_shortest_path returns NULL in that case.
            return (
                f"""
                SELECT array_length(path, 1) - 1 AS path_length, path AS path_nodes
                FROM (SELECT pdb_find_shortest_path({person1}::bigint,
                                                    {person2}::bigint,
                                                    'KNOWS') AS path) t
                WHERE path IS NOT NULL
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            v = self.benchmark_context.vendor_name
            if v == "plexaridb-bolt":
                # Use CALL/YIELD for shortest path
                return (
                    f"""
                    CALL pdb.find_shortest_path({person1}, {person2}, 'KNOWS')
                    YIELD path
                    RETURN size(path) - 1 AS pathLength, path AS pathNodes
                """,
                    {},
                )
            elif v == "memgraph":
                return (
                    f"""
                    MATCH p = (p1:Person {{id: {person1}}})-[:KNOWS *BFS]-(p2:Person {{id: {person2}}})
                    RETURN size(relationships(p)) AS pathLength,
                           [n IN nodes(p) | n.id] AS pathNodes
                    LIMIT 1
                """,
                    {},
                )
            else:
                return (
                    f"""
                    MATCH path = shortestPath(
                        (p1:Person {{id: {person1}}})-[:KNOWS*]-(p2:Person {{id: {person2}}})
                    )
                    RETURN length(path) AS pathLength,
                           [n IN nodes(path) | n.id] AS pathNodes
                """,
                    {},
                )
        else:
            raise NotImplementedError()

    # ===================================================================
    # Aggregate performance queries
    # ===================================================================
    def benchmark__performance__pagerank_social(self):
        """PageRank on the LDBC social network graph."""
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # Run on the Person+KNOWS projection so the scope matches
            # Neo4j's ldbcGraph. pdb_pagerank() walks the full graph,
            # every node type, which is a larger problem than the one GDS
            # solves; pdb_mem_project_pagerank runs on the projected
            # Person subgraph.
            return (
                "SELECT COUNT(*) FROM pdb_mem_project_pagerank("
                "'ldbc_persons_knows', 0.85, 20, 0.000001)",
                {},
            )
        elif v == "plexaridb-bolt":
            # Same scope as the native-SQL path: Person+KNOWS projection.
            # pdb.X.Y in Cypher dispatches to pdb_X_Y as a SQL function.
            return (
                "CALL pdb.mem_project_pagerank('ldbc_persons_knows', "
                "0.85, 20, 0.000001) "
                "YIELD node_id, score RETURN count(*) AS cnt",
                {},
            )
        elif v == "memgraph":
            return ("CALL pagerank.get() YIELD node, rank RETURN count(*) AS cnt", {})
        elif "neo4j" in v:
            return (
                "CALL gds.pageRank.stream('ldbcGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__performance__community_detection(self):
        """Community detection on the LDBC social network graph."""
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # pdb_leiden_communities is overloaded: PG dispatches to the
            # projection-name overload (text first arg) here.  Same name
            # users would call from Cypher: CALL pdb.leiden_communities(...).
            # Mirrors gds.leiden.stream('ldbcGraph') pattern.
            return (
                "SELECT COUNT(DISTINCT community_id) "
                "FROM pdb_leiden_communities('ldbc_persons_knows', "
                "1.0::real, 0.01::real, 10)",
                {},
            )
        elif v == "plexaridb-bolt":
            # Same pattern as gds.leiden.stream('ldbcGraph').  PG resolves
            # pdb_leiden_communities to the (text, real, real, int)
            # overload by argument type -- the form that walks the mmap'd
            # CSR directly, which the BIGINT[] form does not.
            return (
                "CALL pdb.leiden_communities('ldbc_persons_knows', "
                "1.0, 0.01, 10) "
                "YIELD node_id, community_id "
                "RETURN count(DISTINCT community_id) AS cnt",
                {},
            )
        elif v == "memgraph":
            return (
                "CALL community_detection.get() YIELD node, community_id RETURN count(DISTINCT community_id) AS cnt",
                {},
            )
        elif "neo4j" in v:
            return (
                "CALL gds.leiden.stream('ldbcGraph') YIELD nodeId, communityId RETURN count(DISTINCT communityId)",
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__performance__triangle_count(self):
        """Triangle counting in the LDBC social network (KNOWS edges only).

        Uses the projection-scoped fast path so the algorithm operates on
        the already-filtered Person+KNOWS subgraph —
        same scope Neo4j's gds.triangleCount.stats sees.  pdb_triangle_count_typed
        over the whole graph store walks every edge of every type to filter
        by type, a scan many times the size of the KNOWS subgraph."""
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                """
                SELECT pdb_mem_project_triangle_count('ldbc_persons_knows') AS total_triangles
            """,
                {},
            )
        elif v == "plexaridb-bolt":
            return (
                """
                CALL pdb.mem_project_triangle_count('ldbc_persons_knows') YIELD result
                RETURN result AS total_triangles
            """,
                {},
            )
        elif v == "memgraph":
            # Memgraph doesn't have built-in triangle count, use Cypher pattern
            return (
                """
                MATCH (a)-[:KNOWS]-(b)-[:KNOWS]-(c)-[:KNOWS]-(a)
                WHERE id(a) < id(b) AND id(b) < id(c)
                RETURN count(*) AS total_triangles
            """,
                {},
            )
        elif "neo4j" in v:
            return (
                "CALL gds.triangleCount.stats('ldbcGraph') YIELD globalTriangleCount RETURN globalTriangleCount",
                {},
            )
        else:
            raise NotImplementedError()


# ===================================================================
# Concrete workload classes at different scale factors
# ===================================================================


class LDBCSf01(LDBCBase):
    """LDBC SNB Interactive at Scale Factor 0.1 (100 persons, ~4.7K edges)"""

    NAME = "ldbc_sf01"
    SCALE_FACTOR = 0.1


class LDBCSf1(LDBCBase):
    """LDBC SNB Interactive at Scale Factor 1 (1,000 persons, ~59K edges)"""

    NAME = "ldbc_sf1"
    SCALE_FACTOR = 1.0


class LDBCSf10(LDBCBase):
    """LDBC SNB Interactive at Scale Factor 10 (10,000 persons, ~1.7M edges)"""

    NAME = "ldbc_sf10"
    SCALE_FACTOR = 10.0


class LDBCSf100(LDBCBase):
    """LDBC SNB Interactive at Scale Factor 100 (100,000 persons)"""

    NAME = "ldbc_sf100"
    SCALE_FACTOR = 100.0


class LDBCSnb(LDBCSf1):
    """LDBC SNB default alias — runs Scale Factor 1"""

    NAME = "ldbc_snb"


# ===================================================================
# Real LDBC SNB — data loaded from official LDBC CSV dumps
# ===================================================================
#
# The bench's synthetic workloads (LDBCSf1/Sf10/Sf100) generate data in
# Python before loading. That's the right model up to ~SF10; at SF100 it
# already strains memory; for real LDBC datasets (which are denser and
# larger per scale factor than our synthetic generator) it doesn't fit.
#
# Real workloads work differently:
#   1. Data is pre-loaded externally via bench/load_ldbc.sh (PG) and
#      bench/load_ldbc_neo4j.sh (Neo4j) — both scripts read the same
#      data/ldbc/<sf>/ CSV dump and produce identical graphs.
#   2. dataset_generator() returns an empty stream, so the bench
#      orchestrator's load phase is a no-op.
#   3. The bench MUST be run with --skip-load (or via run_ldbc.sh which
#      detects real_* scales and adds the flag).
#   4. Per-query parameters that reference specific Person IDs (e.g.
#      ic1's seed person) get resolved against the actual data on first
#      use — the synthetic generator's `person_start + 1` is meaningless
#      for real data where IDs come from LDBC's generator.


# Bench-only accelerators the harness creates on the PlexariDB side, each
# with the Neo4j index it mirrors (post_load creates those too) and its
# reason.  Every other index the post-load issues must be one the engine's
# registry (sql/indexes.toml) lists; the harness test pins both.
BENCH_INDEXES = {
    "idx_pdb_nodes_msg_creationdate": (
        "ic2's ORDER BY creationDate DESC LIMIT 20 over Post/Comment; the "
        "bigint sort key is an expression no registry index serves. Mirrors "
        "Neo4j's message creationDate index."),
    "idx_pdb_nodes_person_firstname": (
        "ic1's firstName equality over Person; mirrors Neo4j's "
        "person_first index."),
}


def _quote_literal(text):
    """A tag name inside a single-quoted SQL or Cypher literal: both
    dialects double the quote."""
    return str(text).replace("'", "''")


def _params_dir():
    return os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "params")


def _load_parameter_file(workload_name):
    """(path, sets) for the workload's parameter file, or (None, None).

    ``LDBC_PARAMS`` names a file explicitly (``LDBC_PARAMS=none`` forces
    the single fixed seed); otherwise ``params/<workload>.json`` is used
    when it exists.  Sets are validated for the keys the seed methods
    read so a stale file fails here, not in a benchmark table.
    """
    env = os.getenv("LDBC_PARAMS")
    if env is not None and env.strip().lower() in ("", "none", "0", "off"):
        return None, None
    path = env or os.path.join(_params_dir(), f"{workload_name}.json")
    if not os.path.exists(path):
        return None, None
    with open(path) as f:
        doc = json.load(f)
    sets = doc.get("sets") or []
    required = ("label", "person_id", "knows_degree", "ic6_tag", "ic13_target",
                "ic4_start_date", "ic4_end_date", "ic9_max_date", "ic10_month",
                "ic12_tag_class", "message_id", "message_kind")
    for st in sets:
        missing = [k for k in required if k not in st]
        if missing:
            raise ValueError(f"{path}: parameter set {st.get('label', '?')} lacks {missing}")
    if not sets:
        raise ValueError(f"{path}: no parameter sets")
    return path, sets


class LDBCRealBase(LDBCBase):
    """Real LDBC SNB — same query surface as LDBCBase, no in-process load.

    Subclasses set EXPECTED_PERSONS so the validator can sanity-check
    that the externally-loaded data matches the requested scale.
    """

    EXPECTED_PERSONS = 0  # subclass override

    # Parameter-set state; class defaults so an instance built without
    # __init__ (the harness tests) answers the fixed seed.
    _active_set = None
    _parameter_sets = None
    parameter_file = None

    def __init__(self, benchmark_context: BenchmarkContext):
        # Skip LDBCBase.__init__ — it builds the synthetic generator we
        # don't need. Just init GraphWorkload directly with rough size
        # estimates (used only for spinner labels).
        GraphWorkload.__init__(
            self,
            benchmark_context,
            node_count=self.EXPECTED_PERSONS * 460,  # nodes per Person, real LDBC
            edge_count=self.EXPECTED_PERSONS * 2700,  # edges per Person, real LDBC
        )
        self._generator = (
            None  # no-op; queries that reference it must use _seed_person_id
        )
        self._cached_seed_person_id = None
        self._active_set = None
        self.parameter_file, self._parameter_sets = _load_parameter_file(self.NAME)

    def dataset_generator(self):
        """No-op: real LDBC data is loaded externally before the bench runs."""
        return _StreamedDataset(lambda: iter([]), 0)

    # LDBC datagen assigns Person IDs from a sparse range (real SF10 spans
    # 65 .. 35 trillion). The IDs below are confirmed present in real LDBC
    # SF10 — they're stable picks for the seed-Person queries (IC1/2/3/5/6/11)
    # and the source/target pair for IC13 (shortest path).
    SEED_PERSON_ID = 933  # Mahinda Perera
    SEED_PERSON_ID_2 = 1129  # Carmen Lepland

    def _seed_person_id(self):
        if self._active_set is not None:
            return self._active_set["person_id"]
        return self.SEED_PERSON_ID

    def _seed_person_id_2(self):
        if self._active_set is not None:
            return self._active_set["ic13_target"]
        return self.SEED_PERSON_ID_2

    def _seed_ic6_tag(self):
        if self._active_set is not None:
            return self._active_set["ic6_tag"]
        return self.SEED_TAG_NAME

    # Every seeded query is an interactive one; the three algorithms
    # take no Person and run once per iteration.
    def parameter_sets(self, query_name):
        if self._parameter_sets and query_name.startswith("interactive."):
            return list(self._parameter_sets)
        return [None]

    @contextlib.contextmanager
    def activate(self, param_set):
        previous = self._active_set
        self._active_set = param_set
        try:
            yield
        finally:
            self._active_set = previous

    # -----------------------------------------------------------------
    # Real-LDBC schema differences from the synthetic workload:
    #
    #   * Synthetic uses dedicated :Country and :Company labels with
    #     denormalized "country" property on Org and direct
    #     Person -[:IS_LOCATED_IN]-> Country edges.
    #   * Real LDBC datagen produces a flat :Place label (with type
    #     in ('city','country','continent')) and a flat :Organisation
    #     label (with type in ('company','university')). Geography is
    #     normalized: Person -[:IS_LOCATED_IN]-> city -[:IS_PART_OF]->
    #     country, and Org -[:IS_LOCATED_IN]-> country directly.
    #   * Tags are DBpedia URIs (e.g. "Humayun"), not English topics
    #     like "databases" — so the synthetic ic6 tag returns 0 rows.
    #
    # The synthetic ic3 / ic6 / ic11 produce 0 rows on real LDBC and
    # let Neo4j short-circuit on missing labels (it doesn't have to
    # evaluate the IN predicates).  These overrides walk the real-LDBC
    # schema so both engines do meaningful work and we measure real
    # query performance, not "label doesn't exist, return 0".
    # -----------------------------------------------------------------

    SEED_TAG_NAME = "Humayun"  # popular tag for seed person 933's friends
    SEED_COUNTRY_1 = "Germany"
    SEED_COUNTRY_2 = "France"

    def benchmark__interactive__ic3_friends_in_countries(self):
        person_id = self._seed_person_id()
        c1, c2 = self.SEED_COUNTRY_1, self.SEED_COUNTRY_2

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # 2-hop geography: friend -> city -> IS_PART_OF -> country,
            # every hop from the CSR: the friends (pdb_friends_within),
            # their cities (pdb_csr_expand IS_LOCATED_IN over the friend
            # array), the cities' countries (IS_PART_OF over the distinct
            # cities), each a materialized CTE so the planner joins small
            # sets it has seen instead of the estimates it cannot make
            # (pdb_friends_within's row estimate can be three orders of
            # magnitude above the rows it returns).  Heap rows are read for
            # the survivors only, not for every Person of the target
            # cities.
            return (
                f"""
                WITH countries AS MATERIALIZED (
                    SELECT node_id, properties->>'name' AS name FROM pdb_nodes
                    WHERE node_labels @> ARRAY['Place']::text[]
                      AND properties->>'type' = 'country'
                      AND properties->>'name' IN ('{c1}', '{c2}')
                ),
                friends AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids
                    FROM pdb_friends_within({person_id}, 2, 'KNOWS')
                ),
                located AS MATERIALIZED (
                    SELECT l.from_node AS friend_id, l.to_node AS city_id
                    FROM friends, pdb_csr_expand(friends.ids, 'IS_LOCATED_IN', 0) l
                ),
                cities AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT city_id), '{{}}'::bigint[]) AS ids FROM located
                ),
                in_country AS MATERIALIZED (
                    SELECT p.from_node AS city_id, co.name AS country
                    FROM cities, pdb_csr_expand(cities.ids, 'IS_PART_OF', 0) p
                    JOIN countries co ON co.node_id = p.to_node
                )
                SELECT DISTINCT l.friend_id,
                       n.properties->>'firstName' AS first_name,
                       ic.country
                FROM located l
                JOIN in_country ic ON ic.city_id = l.city_id
                JOIN pdb_nodes n ON n.node_id = l.friend_id
                ORDER BY l.friend_id
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            # Use the canonical openCypher form. An anchor-first rewrite
            # (MATCH country FIRST, WITH country, MATCH friend, then
            # MATCH (p)-[:KNOWS*1..2]-(friend)) would be far cheaper on
            # this Cypher engine, but the engine does not constrain a
            # variable bound in an earlier MATCH when a later MATCH names
            # it again (friend is re-bound to any 2-hop neighbor instead
            # of the expected one row).  The canonical form keeps the
            # answer correct, though it makes PG-Bolt slow on this query.
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS*1..2]-(friend:Person)
                      -[:IS_LOCATED_IN]->(city:Place)
                      -[:IS_PART_OF]->(country:Place)
                WHERE country.type = 'country'
                  AND country.name IN ['{c1}', '{c2}']
                RETURN DISTINCT friend.id, friend.firstName, country.name
                ORDER BY friend.id
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__ic6_tag_cooccurrence(self):
        # The IC6-specific seed, not the shared one: a scale overrides
        # _seed_ic6_person_id() only with a seed it has verified returns
        # rows.  Calling _seed_person_id() here would leave a scale's
        # verified IC6 seed unused on the real LDBC path, and the query
        # would time an empty result.
        person_id = self._seed_ic6_person_id()
        tag_name = _quote_literal(self._seed_ic6_tag())

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # Reuse the prepared statement from post_load_queries — it
            # parameterizes both the person and tag name, so changing
            # the tag name here is just a different EXECUTE bind.
            return (
                f"EXECUTE ic6_prepared({person_id}, '{tag_name}', '{tag_name}')",
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)
                      <-[:HAS_CREATOR]-(post:Post)-[:HAS_TAG]->(tag:Tag {{name: '{tag_name}'}})
                WITH post
                MATCH (post)-[:HAS_TAG]->(otherTag:Tag)
                WHERE otherTag.name <> '{tag_name}'
                RETURN otherTag.name AS tagName, count(*) AS count
                ORDER BY count DESC, tagName
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__ic11_friends_at_company(self):
        person_id = self._seed_person_id()
        country = self.SEED_COUNTRY_1

        if _is_native_plexaridb(self.benchmark_context.vendor_name):
            # Same geography normalization as ic3, every hop from the
            # CSR.  The company set is resolved company-first: every
            # company's IS_LOCATED_IN edges filtered to the country (an
            # expand from a few thousand anchors), not a scan of the
            # country's incoming IS_LOCATED_IN entries, which carry every
            # Post and Comment located there.  Friends' WORKS_AT edges
            # come from pdb_csr_expand over the friend array and are
            # filtered to that set; the survivors' edge rows are read by
            # edge_id for workFrom, and their nodes for the names.
            #
            # ORDER BY carries company_name as the final tiebreaker.
            # workFrom+friend_id alone is not a total order (one Person
            # can join two companies in the same year), so a LIMIT 10 over
            # it truncates mid-tie-group and PG and Neo4j can each return
            # a different, equally correct 10th row.
            return (
                f"""
                WITH country AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids FROM pdb_nodes
                    WHERE node_labels @> ARRAY['Place']::text[]
                      AND properties->>'type' = 'country'
                      AND properties->>'name' = '{country}'
                ),
                companies AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids FROM pdb_nodes
                    WHERE node_labels @> ARRAY['Organisation']::text[]
                      AND properties->>'type' = 'company'
                ),
                local_companies AS MATERIALIZED (
                    SELECT COALESCE(array_agg(loc.from_node), '{{}}'::bigint[]) AS ids
                    FROM companies, country,
                         pdb_csr_expand(companies.ids, 'IS_LOCATED_IN', 0) loc
                    WHERE loc.to_node = ANY(country.ids)
                ),
                friends AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids
                    FROM pdb_friends_within({person_id}, 2, 'KNOWS')
                ),
                works AS MATERIALIZED (
                    SELECT w.from_node AS friend_id, w.to_node AS company_id,
                           w.edge_id
                    FROM friends, local_companies lc,
                         pdb_csr_expand(friends.ids, 'WORKS_AT', 0) w
                    WHERE w.to_node = ANY(lc.ids)
                )
                SELECT DISTINCT
                       (e.properties->>'workFrom')::int AS work_from_int,
                       wk.friend_id,
                       n.properties->>'firstName' AS first_name,
                       comp.properties->>'name' AS company_name,
                       e.properties->>'workFrom' AS work_from
                FROM works wk
                JOIN pdb_edges e ON e.edge_id = wk.edge_id
                JOIN pdb_nodes comp ON comp.node_id = wk.company_id
                JOIN pdb_nodes n ON n.node_id = wk.friend_id
                ORDER BY work_from_int, wk.friend_id, company_name
                LIMIT 10
            """,
                {},
            )
        elif _is_cypher_vendor(self.benchmark_context.vendor_name):
            return (
                f"""
                MATCH (p:Person {{id: {person_id}}})-[:KNOWS*1..2]-(friend:Person)
                      -[w:WORKS_AT]->(company:Organisation)
                      -[:IS_LOCATED_IN]->(country:Place)
                WHERE company.type = 'company'
                  AND country.type = 'country'
                  AND country.name = '{country}'
                RETURN DISTINCT friend.id, friend.firstName,
                       company.name, w.workFrom
                ORDER BY w.workFrom, friend.id, company.name
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()


# Inserted into LDBCRealBase: the seven complex reads LDBCBase does not
# define (ic4, 7, 8, 9, 10, 12, 14) and the seven short reads, so the
# comparison runs all fourteen complex reads and the short reads.  Every
# method follows the file's shape: one Cypher text for Neo4j and the Bolt
# path (the like-for-like comparison), a hand-written SQL shape over the
# CSR primitives for the native path, literals interpolated (the
# validator re-runs the same text with no parameters).  Deviations from
# the LDBC reference Cypher are named where they happen; each is applied
# to both Cypher engines alike.

    # -- parameters the new queries take (per set, see ldbc_params.py) --
    SEED_IC4_START_DATE = 1306886400000     # 2011-06-01
    SEED_IC4_END_DATE = 1309305600000       # 2011-06-29
    SEED_IC9_MAX_DATE = 1325376000000       # 2012-01-01
    SEED_IC10_MONTH = 6
    SEED_IC12_TAG_CLASS = "Person"
    SEED_MESSAGE = (0, "Post")              # the fixed seed has no message set

    POST_OFF = 100_000_000_000_000
    COMMENT_OFF = 200_000_000_000_000
    FORUM_OFF = 300_000_000_000_000
    PLACE_OFF = 400_000_000_000_000
    TAG_OFF = 600_000_000_000_000
    TAGCLASS_OFF = 700_000_000_000_000

    def _seed_ic4_window(self):
        if self._active_set is not None:
            return self._active_set["ic4_start_date"], self._active_set["ic4_end_date"]
        return self.SEED_IC4_START_DATE, self.SEED_IC4_END_DATE

    def _seed_ic9_max_date(self):
        if self._active_set is not None:
            return self._active_set["ic9_max_date"]
        return self.SEED_IC9_MAX_DATE

    def _seed_ic10_month(self):
        if self._active_set is not None:
            return self._active_set["ic10_month"]
        return self.SEED_IC10_MONTH

    def _seed_ic12_tag_class(self):
        if self._active_set is not None:
            return self._active_set["ic12_tag_class"]
        return self.SEED_IC12_TAG_CLASS

    def _seed_message(self):
        """(raw message id, 'Post' | 'Comment'): the short reads' anchor."""
        if self._active_set is not None:
            return self._active_set["message_id"], self._active_set["message_kind"]
        return self.SEED_MESSAGE

    def _message_node_id(self, raw, kind):
        return raw + (self.POST_OFF if kind == "Post" else self.COMMENT_OFF)

    # SQL fragments shared by the shapes below.
    @staticmethod
    def _sql_friends_both(person_id, name="friends"):
        """KNOWS neighbours in both directions as one array (the store keeps
        a KNOWS edge once; the walk reads both sides)."""
        return f"""
                {name} AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT fid), '{{}}'::bigint[]) AS ids FROM (
                        SELECT c.to_node AS fid FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 0) c
                        UNION ALL
                        SELECT c.from_node FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 1) c
                    ) f
                )"""

    # ===================================================================
    # IC4: new topics -- tags on friends' Posts first used in a window
    # ===================================================================
    def benchmark__interactive__ic4_new_topics(self):
        person_id = self._seed_person_id()
        start, end = self._seed_ic4_window()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # The tags on the friends' Posts inside the window, less every
            # tag one of those Posts carried before it.  Each Post's date is
            # read once, and only the Posts dated before the window's end are
            # expanded: a later Post counts on neither side.  NOT IN over the
            # earlier tags plans as one hashed lookup per candidate tag.
            return (
                f"""
                WITH {self._sql_friends_both(person_id).strip()},
                posts AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT c.from_node), '{{}}'::bigint[]) AS ids
                    FROM friends, pdb_csr_expand(friends.ids, 'HAS_CREATOR', 1) c
                    WHERE c.from_node BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1}
                ),
                dated AS MATERIALIZED (
                    SELECT COALESCE(array_agg(p.post) FILTER (WHERE p.cd >= {start} AND p.cd < {end}),
                                    '{{}}'::bigint[]) AS in_window,
                           COALESCE(array_agg(p.post) FILTER (WHERE p.cd < {start}),
                                    '{{}}'::bigint[]) AS before
                    FROM (
                        SELECT post, pdb_node_key_text(post, 'creationDate')::bigint AS cd
                        FROM posts, unnest(posts.ids) AS post
                    ) p
                ),
                new_tags AS (
                    SELECT ht.to_node AS tag, count(DISTINCT ht.from_node) AS post_count
                    FROM dated, pdb_csr_expand(dated.in_window, 'HAS_TAG', 0) ht
                    GROUP BY ht.to_node
                ),
                old_tags AS MATERIALIZED (
                    SELECT DISTINCT ht.to_node AS tag
                    FROM dated, pdb_csr_expand(dated.before, 'HAS_TAG', 0) ht
                )
                SELECT n.properties->>'name' AS tag_name, t.post_count
                FROM new_tags t JOIN pdb_nodes n ON n.node_id = t.tag
                WHERE t.tag NOT IN (SELECT tag FROM old_tags)
                ORDER BY t.post_count DESC, tag_name ASC
                LIMIT 10
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # The reference's chained comparison (start <= x < end) is
            # written as two comparisons; the same text on both engines.
            return (
                f"""
                MATCH (person:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person),
                      (friend)<-[:HAS_CREATOR]-(post:Post)-[:HAS_TAG]->(tag:Tag)
                WITH DISTINCT tag, post
                WITH tag,
                     CASE WHEN post.creationDate >= {start} AND post.creationDate < {end} THEN 1 ELSE 0 END AS valid,
                     CASE WHEN post.creationDate < {start} THEN 1 ELSE 0 END AS inValid
                WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount
                WHERE postCount > 0 AND inValidPostCount = 0
                RETURN tag.name AS tagName, postCount
                ORDER BY postCount DESC, tagName ASC
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC7: recent likers of a Person's messages
    # ===================================================================
    def benchmark__interactive__ic7_recent_likers(self):
        person_id = self._seed_person_id()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH msgs AS MATERIALIZED (
                    SELECT COALESCE(array_agg(c.from_node), '{{}}'::bigint[]) AS ids
                    FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'HAS_CREATOR', 1) c
                ),
                likes AS (
                    SELECT l.from_node AS liker, l.to_node AS msg,
                           (e.properties->>'creationDate')::bigint AS like_time
                    FROM msgs, pdb_csr_expand(msgs.ids, 'LIKES', 1) l
                    JOIN pdb_edges e ON e.edge_id = l.edge_id
                ),
                latest AS (
                    SELECT DISTINCT ON (liker) liker, msg, like_time
                    FROM likes
                    ORDER BY liker, like_time DESC, (msg % {self.POST_OFF}) ASC
                ),
                top AS (
                    SELECT * FROM latest ORDER BY like_time DESC, liker ASC LIMIT 20
                ),
                {self._sql_friends_both(person_id, "knows").strip()}
                SELECT t.liker AS person_id,
                       ln.properties->>'firstName' AS first_name,
                       ln.properties->>'lastName' AS last_name,
                       t.like_time AS like_creation_date,
                       t.msg % {self.POST_OFF} AS message_id,
                       coalesce(m.properties->>'content', m.properties->>'imageFile') AS message_content,
                       floor((t.like_time - (m.properties->>'creationDate')::bigint) / 60000.0)::bigint AS minutes_latency,
                       NOT (t.liker = ANY(knows.ids)) AS is_new
                FROM top t
                JOIN pdb_nodes ln ON ln.node_id = t.liker
                JOIN pdb_nodes m ON m.node_id = t.msg
                CROSS JOIN knows
                ORDER BY t.like_time DESC, t.liker ASC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # No Message supertype label on either engine: the message is
            # unlabelled, reached through HAS_CREATOR, as IC2 does.
            return (
                f"""
                MATCH (person:Person {{id: {person_id}}})<-[:HAS_CREATOR]-(message)<-[like:LIKES]-(liker:Person)
                WITH liker, message, like.creationDate AS likeTime, person
                ORDER BY likeTime DESC, toInteger(message.id) ASC
                WITH liker, head(collect({{msg: message, likeTime: likeTime}})) AS latestLike, person
                RETURN liker.id AS personId,
                       liker.firstName AS personFirstName,
                       liker.lastName AS personLastName,
                       latestLike.likeTime AS likeCreationDate,
                       latestLike.msg.id AS commentOrPostId,
                       coalesce(latestLike.msg.content, latestLike.msg.imageFile) AS commentOrPostContent,
                       toInteger(floor(toFloat(latestLike.likeTime - latestLike.msg.creationDate) / 1000.0) / 60.0) AS minutesLatency,
                       not((liker)-[:KNOWS]-(person)) AS isNew
                ORDER BY likeCreationDate DESC, toInteger(personId) ASC
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC8: recent replies to a Person's messages
    # ===================================================================
    def benchmark__interactive__ic8_recent_replies(self):
        person_id = self._seed_person_id()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # The 20 newest replies from the Comment creationDate column
            # (pdb_csr_topk: a bounded heap, k plus ties), re-sorted with
            # the reference's tie-break, then the 20 survivors' rows.
            return (
                f"""
                WITH msgs AS MATERIALIZED (
                    SELECT COALESCE(array_agg(c.from_node), '{{}}'::bigint[]) AS ids
                    FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'HAS_CREATOR', 1) c
                ),
                top AS MATERIALIZED (
                    SELECT t.dst_node AS comment_id, t.key_value AS cd
                    FROM msgs, pdb_csr_topk(msgs.ids, 'REPLY_OF', 1, 'creationDate', 20, true) t
                    ORDER BY t.key_value DESC, (t.dst_node % {self.POST_OFF}) ASC
                    LIMIT 20
                ),
                creators AS (
                    SELECT hc.from_node AS comment_id, hc.to_node AS person
                    FROM (SELECT COALESCE(array_agg(comment_id), '{{}}'::bigint[]) AS ids FROM top) t,
                         pdb_csr_expand(t.ids, 'HAS_CREATOR', 0) hc
                )
                SELECT cr.person AS person_id,
                       pn.properties->>'firstName' AS first_name,
                       pn.properties->>'lastName' AS last_name,
                       top.cd AS comment_creation_date,
                       top.comment_id % {self.POST_OFF} AS comment_id,
                       cn.properties->>'content' AS comment_content
                FROM top
                JOIN creators cr ON cr.comment_id = top.comment_id
                JOIN pdb_nodes pn ON pn.node_id = cr.person
                JOIN pdb_nodes cn ON cn.node_id = top.comment_id
                ORDER BY top.cd DESC, top.comment_id % {self.POST_OFF} ASC
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (start:Person {{id: {person_id}}})<-[:HAS_CREATOR]-(message)<-[:REPLY_OF]-(comment:Comment)-[:HAS_CREATOR]->(person:Person)
                RETURN person.id AS personId,
                       person.firstName AS personFirstName,
                       person.lastName AS personLastName,
                       comment.creationDate AS commentCreationDate,
                       comment.id AS commentId,
                       comment.content AS commentContent
                ORDER BY commentCreationDate DESC, commentId ASC
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC9: recent messages by friends within two hops
    # ===================================================================
    def benchmark__interactive__ic9_recent_messages_fof(self):
        person_id = self._seed_person_id()
        max_date = self._seed_ic9_max_date()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH friends AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids
                    FROM pdb_friends_within({person_id}, 2, 'KNOWS')
                ),
                -- the 20 newest messages of the two-hop circle strictly before
                -- the date, from the creationDate column through the top-k
                -- primitive with the date as its key bound (ties on the date
                -- included, so the ORDER BY below is exact); the previous
                -- shape read every message's key through a per-row function
                -- and sorted the 10.6 M survivors, 28 s on the median seed
                -- where this walk takes a second
                top AS (
                    SELECT t.dst_node AS msg, t.src_node AS friend, t.key_value AS cd
                    FROM friends,
                         pdb_csr_topk(friends.ids, 'HAS_CREATOR', 1, 'creationDate', 20, true, {max_date}) t
                    ORDER BY cd DESC, (t.dst_node % {self.POST_OFF}) ASC
                    LIMIT 20
                )
                SELECT t.friend AS person_id,
                       fn.properties->>'firstName' AS first_name,
                       fn.properties->>'lastName' AS last_name,
                       t.msg % {self.POST_OFF} AS message_id,
                       coalesce(m.properties->>'content', m.properties->>'imageFile') AS message_content,
                       t.cd AS message_creation_date
                FROM top t
                JOIN pdb_nodes fn ON fn.node_id = t.friend
                JOIN pdb_nodes m ON m.node_id = t.msg
                ORDER BY t.cd DESC, t.msg % {self.POST_OFF} ASC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (root:Person {{id: {person_id}}})-[:KNOWS*1..2]-(friend:Person)
                WHERE NOT friend = root
                WITH collect(DISTINCT friend) AS friends
                UNWIND friends AS friend
                MATCH (friend)<-[:HAS_CREATOR]-(message)
                WHERE message.creationDate < {max_date}
                RETURN friend.id AS personId,
                       friend.firstName AS personFirstName,
                       friend.lastName AS personLastName,
                       message.id AS commentOrPostId,
                       coalesce(message.content, message.imageFile) AS commentOrPostContent,
                       message.creationDate AS commentOrPostCreationDate
                ORDER BY commentOrPostCreationDate DESC, message.id ASC
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC10: friend recommendation -- friends of friends by birthday and
    # common tag interest
    # ===================================================================
    def benchmark__interactive__ic10_friend_recommendation(self):
        person_id = self._seed_person_id()
        month = self._seed_ic10_month()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH {self._sql_friends_both(person_id, "f1").strip()},
                f2 AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT fid), '{{}}'::bigint[]) AS ids FROM (
                        SELECT c.to_node AS fid FROM f1, pdb_csr_expand(f1.ids, 'KNOWS', 0) c
                        UNION ALL
                        SELECT c.from_node FROM f1, pdb_csr_expand(f1.ids, 'KNOWS', 1) c
                    ) x, f1
                    WHERE x.fid <> {person_id} AND NOT (x.fid = ANY(f1.ids))
                ),
                cand AS (
                    SELECT n.node_id AS friend,
                           n.properties->>'firstName' AS first_name,
                           n.properties->>'lastName' AS last_name,
                           n.properties->>'gender' AS gender,
                           (to_timestamp((n.properties->>'birthday')::bigint / 1000.0) AT TIME ZONE 'UTC') AS bday
                    FROM f2, pdb_nodes n
                    WHERE n.node_id = ANY(f2.ids)
                ),
                sel AS MATERIALIZED (
                    SELECT * FROM cand
                    WHERE (extract(month FROM bday) = {month} AND extract(day FROM bday) >= 21)
                       OR (extract(month FROM bday) = ({month} % 12) + 1 AND extract(day FROM bday) < 22)
                ),
                sel_ids AS (SELECT COALESCE(array_agg(friend), '{{}}'::bigint[]) AS ids FROM sel),
                interests AS MATERIALIZED (
                    SELECT COALESCE(array_agg(c.to_node), '{{}}'::bigint[]) AS ids
                    FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'HAS_INTEREST', 0) c
                ),
                posts AS MATERIALIZED (
                    SELECT p.to_node AS friend, p.from_node AS post
                    FROM sel_ids, pdb_csr_expand(sel_ids.ids, 'HAS_CREATOR', 1) p
                    WHERE p.from_node BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1}
                ),
                post_ids AS (
                    SELECT COALESCE(array_agg(post), '{{}}'::bigint[]) AS ids FROM posts
                ),
                -- the posts carrying one of the person's interests, from ONE
                -- expansion over every candidate post (an expansion per post
                -- inside a correlated subquery ran for minutes)
                common AS MATERIALIZED (
                    SELECT DISTINCT ht.from_node AS post
                    FROM post_ids, interests, pdb_csr_expand(post_ids.ids, 'HAS_TAG', 0) ht
                    WHERE ht.to_node = ANY(interests.ids)
                ),
                -- both MATERIALIZED: inlined, the planner ran each as a
                -- nested loop under the candidate rows (the SRF and its
                -- aggregate re-evaluated per candidate: 41 M node probes and
                -- 6,420 aggregates on the heaviest seed, 96% of 107 s)
                score AS MATERIALIZED (
                    SELECT ps.friend,
                           count(*) FILTER (WHERE c.post IS NOT NULL) - count(*) FILTER (WHERE c.post IS NULL) AS common_interest_score
                    FROM posts ps LEFT JOIN common c ON c.post = ps.post
                    GROUP BY ps.friend
                ),
                city AS MATERIALIZED (
                    SELECT l.from_node AS friend, cn.properties->>'name' AS city_name
                    FROM sel_ids, pdb_csr_expand(sel_ids.ids, 'IS_LOCATED_IN', 0) l
                    JOIN pdb_nodes cn ON cn.node_id = l.to_node
                )
                SELECT s.friend AS person_id, s.first_name, s.last_name,
                       COALESCE(sc.common_interest_score, 0) AS common_interest_score,
                       s.gender, c.city_name
                FROM sel s
                LEFT JOIN score sc ON sc.friend = s.friend
                LEFT JOIN city c ON c.friend = s.friend
                ORDER BY common_interest_score DESC, s.friend ASC
                LIMIT 10
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # `(city:Place)` for the reference's `:City`: cities are Places
            # here, and a Person's IS_LOCATED_IN reaches a city only.  Both
            # loaders keep birthday as a string (the CSV column), so the
            # epoch is read through toInteger on both engines.
            return (
                f"""
                MATCH (person:Person {{id: {person_id}}})-[:KNOWS*2..2]-(friend),
                      (friend)-[:IS_LOCATED_IN]->(city:Place)
                WHERE NOT friend = person AND NOT (friend)-[:KNOWS]-(person)
                WITH person, city, friend, datetime({{epochMillis: toInteger(friend.birthday)}}) AS birthday
                WHERE (birthday.month = {month} AND birthday.day >= 21)
                   OR (birthday.month = ({month} % 12) + 1 AND birthday.day < 22)
                WITH DISTINCT friend, city, person
                OPTIONAL MATCH (friend)<-[:HAS_CREATOR]-(post:Post)
                WITH friend, city, collect(post) AS posts, person
                WITH friend, city, size(posts) AS postCount,
                     size([p IN posts WHERE (p)-[:HAS_TAG]->()<-[:HAS_INTEREST]-(person)]) AS commonPostCount
                RETURN friend.id AS personId,
                       friend.firstName AS personFirstName,
                       friend.lastName AS personLastName,
                       commonPostCount - (postCount - commonPostCount) AS commonInterestScore,
                       friend.gender AS personGender,
                       city.name AS personCityName
                ORDER BY commonInterestScore DESC, personId ASC
                LIMIT 10
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC12: expert search -- friends' replies to Posts tagged under a
    # tag class
    # ===================================================================
    def benchmark__interactive__ic12_expert_search(self):
        person_id = self._seed_person_id()
        tag_class = _quote_literal(self._seed_ic12_tag_class())
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # The class closure (the named class and every subclass under
            # it) from one expansion of the tag classes' IS_SUBCLASS_OF
            # edges, walked in a recursive CTE over that small edge list;
            # then the tags typed under any of them.  The classes come
            # through the label index (a node_type predicate is a scan of
            # every node).
            return (
                f"""
                WITH RECURSIVE classes AS MATERIALIZED (
                    SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids
                    FROM pdb_nodes WHERE node_labels @> ARRAY['TagClass']
                ),
                sub_edges AS MATERIALIZED (
                    SELECT s.from_node AS child, s.to_node AS parent
                    FROM classes, pdb_csr_expand(classes.ids, 'IS_SUBCLASS_OF', 0) s
                ),
                base AS (
                    SELECT node_id FROM pdb_nodes
                    WHERE node_labels @> ARRAY['TagClass'] AND properties->>'name' = '{tag_class}'
                ),
                closure AS (
                    SELECT node_id FROM base
                    UNION
                    SELECT e.child FROM closure c JOIN sub_edges e ON e.parent = c.node_id
                ),
                tags AS MATERIALIZED (
                    SELECT COALESCE(array_agg(DISTINCT t.from_node), '{{}}'::bigint[]) AS ids
                    FROM (SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[]) AS ids FROM closure) cl,
                         pdb_csr_expand(cl.ids, 'HAS_TYPE', 1) t
                ),
                {self._sql_friends_both(person_id).strip()},
                -- per friend (LATERAL): their Comments, the Posts those reply
                -- to, the tags on those Posts that fall in the class; the
                -- joins stay inside one friend's few thousand rows, where a
                -- join between two whole expansions' outputs (no statistics
                -- on either side) ran as a nested loop for minutes.  The
                -- class test is an IN over the tags' rows, which plans as a
                -- hashed semi join: = ANY(tags.ids) scans the whole array for
                -- every row, and a broad class holds thousands of tags.
                per_friend AS (
                    SELECT f.friend, count(DISTINCT h.comment) AS reply_count,
                           COALESCE(array_agg(DISTINCT h.tag), '{{}}'::bigint[]) AS tag_ids
                    FROM friends, unnest(friends.ids) AS f(friend), tags,
                    LATERAL (
                        SELECT COALESCE(array_agg(c.from_node), '{{}}'::bigint[]) AS ids
                        FROM pdb_csr_expand(ARRAY[f.friend], 'HAS_CREATOR', 1) c
                        WHERE c.from_node BETWEEN {self.COMMENT_OFF} AND {self.FORUM_OFF - 1}
                    ) cm,
                    LATERAL (
                        SELECT COALESCE(array_agg(r.to_node), '{{}}'::bigint[]) AS post_ids,
                               COALESCE(array_agg(r.from_node), '{{}}'::bigint[]) AS comment_ids
                        FROM pdb_csr_expand(cm.ids, 'REPLY_OF', 0) r
                        WHERE r.to_node BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1}
                    ) rpa,
                    LATERAL (
                        SELECT u.comment, ht.to_node AS tag
                        FROM pdb_csr_expand(rpa.post_ids, 'HAS_TAG', 0) ht
                        JOIN unnest(rpa.post_ids, rpa.comment_ids) AS u(post, comment) ON u.post = ht.from_node
                        WHERE ht.to_node IN (SELECT tag FROM unnest(tags.ids) AS class_tag(tag))
                    ) h
                    GROUP BY f.friend
                )
                SELECT pf.friend AS person_id,
                       n.properties->>'firstName' AS first_name,
                       n.properties->>'lastName' AS last_name,
                       (SELECT COALESCE(array_agg(t.properties->>'name' ORDER BY t.properties->>'name'), '{{}}'::text[])
                          FROM pdb_nodes t WHERE t.node_id = ANY(pf.tag_ids)) AS tag_names,
                       pf.reply_count
                FROM per_friend pf JOIN pdb_nodes n ON n.node_id = pf.friend
                ORDER BY pf.reply_count DESC, pf.friend ASC
                LIMIT 20
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # The reference spelling: the second MATCH reuses the name
            # `tag` for a new variable after the WITH projected it away
            # (the same text on both engines).
            return (
                f"""
                MATCH (tag:Tag)-[:HAS_TYPE|IS_SUBCLASS_OF*0..]->(baseTagClass:TagClass)
                WHERE tag.name = '{tag_class}' OR baseTagClass.name = '{tag_class}'
                WITH collect(tag.id) AS tags
                MATCH (:Person {{id: {person_id}}})-[:KNOWS]-(friend:Person)<-[:HAS_CREATOR]-(comment:Comment)-[:REPLY_OF]->(:Post)-[:HAS_TAG]->(tag:Tag)
                WHERE tag.id IN tags
                RETURN friend.id AS personId,
                       friend.firstName AS personFirstName,
                       friend.lastName AS personLastName,
                       collect(DISTINCT tag.name) AS tagNames,
                       count(DISTINCT comment) AS replyCount
                ORDER BY replyCount DESC, toInteger(personId) ASC
                LIMIT 20
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # IC14: trusted connection paths -- every shortest KNOWS path, each
    # weighted by the replies between consecutive Persons
    # ===================================================================
    def benchmark__interactive__ic14_trusted_paths(self):
        person1 = self._seed_person_id()
        person2 = self._seed_person_id_2()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # Levels from six typed BFS reads (the k-th minus the (k-1)-th
            # is the set at distance k), the shortest-path DAG from the
            # KNOWS edges between consecutive levels, every path by a
            # recursive walk of that DAG from the target, and each edge's
            # weight from the replies between its two Persons.  The weights
            # are materialized: the final select reads them in a subquery
            # that runs once for every path, and a common table expression
            # read once is otherwise planned into that subquery, where
            # every path may compute every weight again.
            return (
                f"""
                WITH RECURSIVE within AS MATERIALIZED (
                    SELECT k, (SELECT COALESCE(array_agg(node_id), '{{}}'::bigint[])
                               FROM pdb_friends_within({person1}, k, 'KNOWS')) AS ids
                    FROM generate_series(1, 6) k
                ),
                lvl AS MATERIALIZED (
                    SELECT {person1}::bigint AS node, 0 AS d
                    UNION ALL
                    SELECT x.node, w.k FROM within w, unnest(w.ids) AS x(node)
                    WHERE w.k = 1
                    UNION ALL
                    SELECT x.node, w.k
                    FROM within w, unnest(w.ids) AS x(node)
                    WHERE w.k > 1 AND NOT EXISTS (
                        SELECT 1 FROM within p, unnest(p.ids) AS y(node)
                        WHERE p.k = w.k - 1 AND y.node = x.node)
                ),
                target AS (SELECT d FROM lvl WHERE node = {person2}::bigint),
                dag AS MATERIALIZED (
                    SELECT c.from_node AS u, c.to_node AS w, lu.d AS du
                    FROM (SELECT lvl.d, COALESCE(array_agg(node), '{{}}'::bigint[]) AS ids FROM lvl, target
                          WHERE lvl.d < target.d GROUP BY lvl.d) g,
                         pdb_csr_expand(g.ids, 'KNOWS', 0) c
                    JOIN lvl lu ON lu.node = c.from_node
                    JOIN lvl lw ON lw.node = c.to_node AND lw.d = lu.d + 1
                    UNION
                    SELECT c.to_node AS u, c.from_node AS w, lu.d
                    FROM (SELECT lvl.d, COALESCE(array_agg(node), '{{}}'::bigint[]) AS ids FROM lvl, target
                          WHERE lvl.d < target.d GROUP BY lvl.d) g,
                         pdb_csr_expand(g.ids, 'KNOWS', 1) c
                    JOIN lvl lu ON lu.node = c.to_node
                    JOIN lvl lw ON lw.node = c.from_node AND lw.d = lu.d + 1
                ),
                paths AS (
                    SELECT ARRAY[{person2}::bigint] AS nodes, target.d AS d FROM target
                    UNION ALL
                    SELECT e.u || p.nodes, p.d - 1
                    FROM paths p JOIN dag e ON e.w = p.nodes[1] AND e.du = p.d - 1
                    WHERE p.d > 0
                ),
                full_paths AS (SELECT nodes FROM paths WHERE d = 0),
                pairs AS (
                    SELECT DISTINCT LEAST(nodes[i], nodes[i + 1]) AS a, GREATEST(nodes[i], nodes[i + 1]) AS b
                    FROM full_paths, generate_series(1, array_length(nodes, 1) - 1) AS i
                ),
                pair_weight AS MATERIALIZED (
                    SELECT pr.a, pr.b, COALESCE(sum(rw.w), 0) AS w
                    FROM pairs pr
                    LEFT JOIN LATERAL (
                        SELECT CASE WHEN r.to_node BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1} THEN 1.0 ELSE 0.5 END AS w
                        FROM pdb_csr_expand(ARRAY[pr.a, pr.b], 'HAS_CREATOR', 1) cm
                        JOIN pdb_csr_expand(ARRAY[cm.from_node], 'REPLY_OF', 0) r ON true
                        JOIN pdb_csr_expand(ARRAY[r.to_node], 'HAS_CREATOR', 0) pc ON true
                        WHERE cm.from_node BETWEEN {self.COMMENT_OFF} AND {self.FORUM_OFF - 1}
                          AND pc.to_node = CASE WHEN cm.to_node = pr.a THEN pr.b ELSE pr.a END
                    ) rw ON true
                    GROUP BY pr.a, pr.b
                )
                SELECT fp.nodes AS person_ids_in_path,
                       (SELECT COALESCE(sum(pw.w), 0)
                          FROM generate_series(1, array_length(fp.nodes, 1) - 1) AS i
                          JOIN pair_weight pw ON pw.a = LEAST(fp.nodes[i], fp.nodes[i + 1])
                                             AND pw.b = GREATEST(fp.nodes[i], fp.nodes[i + 1])) AS path_weight
                FROM full_paths fp
                ORDER BY path_weight DESC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # The reference's weights are unanchored pattern comprehensions
            # keyed by startNode/endNode of each relationship; the same
            # weights anchored on the relationship's two ends (the shape
            # the engine evaluates; the same text on both engines).
            return (
                f"""
                MATCH path = allShortestPaths((person1:Person {{id: {person1}}})-[:KNOWS*0..]-(person2:Person {{id: {person2}}}))
                WITH path, [n IN nodes(path) | n.id] AS personIdsInPath
                UNWIND relationships(path) AS r
                WITH personIdsInPath, startNode(r) AS s, endNode(r) AS e
                WITH personIdsInPath,
                     size([(s)<-[:HAS_CREATOR]-(:Comment)-[:REPLY_OF]->(:Post)-[:HAS_CREATOR]->(e) | 1])
                   + size([(e)<-[:HAS_CREATOR]-(:Comment)-[:REPLY_OF]->(:Post)-[:HAS_CREATOR]->(s) | 1]) AS w1,
                     size([(s)<-[:HAS_CREATOR]-(:Comment)-[:REPLY_OF]->(:Comment)-[:HAS_CREATOR]->(e) | 1])
                   + size([(e)<-[:HAS_CREATOR]-(:Comment)-[:REPLY_OF]->(:Comment)-[:HAS_CREATOR]->(s) | 1]) AS w2
                WITH personIdsInPath, sum(w1) * 1.0 + sum(w2) * 0.5 AS pathWeight
                RETURN personIdsInPath, pathWeight
                ORDER BY pathWeight DESC
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # ===================================================================
    # The short reads
    # ===================================================================
    def benchmark__interactive__is1_person_profile(self):
        person_id = self._seed_person_id()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                SELECT n.properties->>'firstName' AS first_name,
                       n.properties->>'lastName' AS last_name,
                       (n.properties->>'birthday')::bigint AS birthday,
                       n.properties->>'locationIP' AS location_ip,
                       n.properties->>'browserUsed' AS browser_used,
                       (c.properties->>'id')::bigint AS city_id,
                       n.properties->>'gender' AS gender,
                       (n.properties->>'creationDate')::bigint AS creation_date
                FROM pdb_nodes n,
                     pdb_csr_expand(ARRAY[{person_id}::bigint], 'IS_LOCATED_IN', 0) l
                JOIN pdb_nodes c ON c.node_id = l.to_node
                WHERE n.node_id = {person_id}
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (n:Person {{id: {person_id}}})-[:IS_LOCATED_IN]->(p:Place)
                RETURN n.firstName AS firstName, n.lastName AS lastName, n.birthday AS birthday,
                       n.locationIP AS locationIP, n.browserUsed AS browserUsed, p.id AS cityId,
                       n.gender AS gender, n.creationDate AS creationDate
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__is2_person_recent_messages(self):
        person_id = self._seed_person_id()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            # The 10 newest messages from the creationDate column, each
            # walked up its REPLY_OF chain to the root Post (a Post is its
            # own root), then the root's creator.
            return (
                f"""
                WITH RECURSIVE top AS MATERIALIZED (
                    SELECT t.dst_node AS msg, t.key_value AS cd
                    FROM pdb_csr_topk(ARRAY[{person_id}::bigint], 'HAS_CREATOR', 1, 'creationDate', 10, true) t
                    ORDER BY t.key_value DESC, (t.dst_node % {self.POST_OFF}) ASC
                    LIMIT 10
                ),
                chain AS (
                    SELECT msg, msg AS cur FROM top
                    UNION ALL
                    SELECT ch.msg, r.to_node
                    FROM chain ch, pdb_csr_expand(ARRAY[ch.cur], 'REPLY_OF', 0) r
                    WHERE ch.cur >= {self.COMMENT_OFF}
                ),
                roots AS (
                    SELECT msg, cur AS post FROM chain WHERE cur BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1}
                ),
                authors AS (
                    SELECT hc.from_node AS post, hc.to_node AS person
                    FROM (SELECT COALESCE(array_agg(DISTINCT post), '{{}}'::bigint[]) AS ids FROM roots) p,
                         pdb_csr_expand(p.ids, 'HAS_CREATOR', 0) hc
                )
                SELECT top.msg % {self.POST_OFF} AS message_id,
                       coalesce(m.properties->>'imageFile', m.properties->>'content') AS message_content,
                       top.cd AS message_creation_date,
                       ro.post % {self.POST_OFF} AS post_id,
                       au.person AS person_id,
                       pn.properties->>'firstName' AS first_name,
                       pn.properties->>'lastName' AS last_name
                FROM top
                JOIN pdb_nodes m ON m.node_id = top.msg
                JOIN roots ro ON ro.msg = top.msg
                JOIN authors au ON au.post = ro.post
                JOIN pdb_nodes pn ON pn.node_id = au.person
                ORDER BY top.cd DESC, top.msg % {self.POST_OFF} ASC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (:Person {{id: {person_id}}})<-[:HAS_CREATOR]-(message)
                WITH message, message.id AS messageId, message.creationDate AS messageCreationDate
                ORDER BY messageCreationDate DESC, messageId ASC
                LIMIT 10
                MATCH (message)-[:REPLY_OF*0..]->(post:Post), (post)-[:HAS_CREATOR]->(person)
                RETURN messageId,
                       coalesce(message.imageFile, message.content) AS messageContent,
                       messageCreationDate,
                       post.id AS postId,
                       person.id AS personId,
                       person.firstName AS personFirstName,
                       person.lastName AS personLastName
                ORDER BY messageCreationDate DESC, messageId ASC
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__is3_person_friends(self):
        person_id = self._seed_person_id()
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH k AS (
                    SELECT c.to_node AS friend, c.edge_id FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 0) c
                    UNION ALL
                    SELECT c.from_node, c.edge_id FROM pdb_csr_expand(ARRAY[{person_id}::bigint], 'KNOWS', 1) c
                )
                SELECT k.friend AS person_id,
                       n.properties->>'firstName' AS first_name,
                       n.properties->>'lastName' AS last_name,
                       (e.properties->>'creationDate')::bigint AS friendship_creation_date
                FROM k
                JOIN pdb_edges e ON e.edge_id = k.edge_id
                JOIN pdb_nodes n ON n.node_id = k.friend
                ORDER BY friendship_creation_date DESC, k.friend ASC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (n:Person {{id: {person_id}}})-[r:KNOWS]-(friend)
                RETURN friend.id AS personId, friend.firstName AS firstName, friend.lastName AS lastName,
                       r.creationDate AS friendshipCreationDate
                ORDER BY friendshipCreationDate DESC, toInteger(personId) ASC
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__is4_message_content(self):
        raw, kind = self._seed_message()
        node_id = self._message_node_id(raw, kind)
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                SELECT (properties->>'creationDate')::bigint AS message_creation_date,
                       coalesce(properties->>'content', properties->>'imageFile') AS message_content
                FROM pdb_nodes WHERE node_id = {node_id}
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            # The anchor carries the message's own label: neither engine has
            # a Message supertype, and an unlabelled anchor is a scan.
            return (
                f"""
                MATCH (m:{kind} {{id: {raw}}})
                RETURN m.creationDate AS messageCreationDate,
                       coalesce(m.content, m.imageFile) AS messageContent
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__is5_message_creator(self):
        raw, kind = self._seed_message()
        node_id = self._message_node_id(raw, kind)
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                SELECT hc.to_node AS person_id,
                       n.properties->>'firstName' AS first_name,
                       n.properties->>'lastName' AS last_name
                FROM pdb_csr_expand(ARRAY[{node_id}::bigint], 'HAS_CREATOR', 0) hc
                JOIN pdb_nodes n ON n.node_id = hc.to_node
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (m:{kind} {{id: {raw}}})-[:HAS_CREATOR]->(p:Person)
                RETURN p.id AS personId, p.firstName AS firstName, p.lastName AS lastName
            """,
                {},
            )
        else:
            raise NotImplementedError()

    def benchmark__interactive__is6_message_forum(self):
        raw, kind = self._seed_message()
        node_id = self._message_node_id(raw, kind)
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH RECURSIVE chain AS (
                    SELECT {node_id}::bigint AS cur
                    UNION ALL
                    SELECT r.to_node FROM chain ch, pdb_csr_expand(ARRAY[ch.cur], 'REPLY_OF', 0) r
                    WHERE ch.cur >= {self.COMMENT_OFF}
                ),
                root AS (SELECT cur AS post FROM chain WHERE cur BETWEEN {self.POST_OFF} AND {self.COMMENT_OFF - 1}),
                forum AS (
                    SELECT co.from_node AS forum FROM root, pdb_csr_expand(ARRAY[root.post], 'CONTAINER_OF', 1) co
                ),
                moderator AS (
                    SELECT f.forum, hm.to_node AS person FROM forum f, pdb_csr_expand(ARRAY[f.forum], 'HAS_MODERATOR', 0) hm
                )
                SELECT (fn.properties->>'id')::bigint AS forum_id,
                       fn.properties->>'title' AS forum_title,
                       mo.person AS moderator_id,
                       pn.properties->>'firstName' AS moderator_first_name,
                       pn.properties->>'lastName' AS moderator_last_name
                FROM moderator mo
                JOIN pdb_nodes fn ON fn.node_id = mo.forum
                JOIN pdb_nodes pn ON pn.node_id = mo.person
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (m:{kind} {{id: {raw}}})-[:REPLY_OF*0..]->(p:Post)<-[:CONTAINER_OF]-(f:Forum)-[:HAS_MODERATOR]->(mod:Person)
                RETURN f.id AS forumId, f.title AS forumTitle, mod.id AS moderatorId,
                       mod.firstName AS moderatorFirstName, mod.lastName AS moderatorLastName
            """,
                {},
            )
        else:
            raise NotImplementedError()

    # IS7's reference spells the flag `CASE r WHEN null THEN false ELSE
    # true END`; on Neo4j 5 `r WHEN null` is an equality with null, never
    # true, so the reference answers true for every reply.  Both engines
    # get `CASE WHEN r IS NULL ...`, the intent, and the SQL shape's
    # membership test agrees with it.
    def benchmark__interactive__is7_message_replies(self):
        raw, kind = self._seed_message()
        node_id = self._message_node_id(raw, kind)
        v = self.benchmark_context.vendor_name
        if _is_native_plexaridb(v):
            return (
                f"""
                WITH author AS (
                    SELECT hc.to_node AS person FROM pdb_csr_expand(ARRAY[{node_id}::bigint], 'HAS_CREATOR', 0) hc
                ),
                author_knows AS (
                    SELECT COALESCE(array_agg(DISTINCT fid), '{{}}'::bigint[]) AS ids FROM (
                        SELECT c.to_node AS fid FROM author a, pdb_csr_expand(ARRAY[a.person], 'KNOWS', 0) c
                        UNION ALL
                        SELECT c.from_node FROM author a, pdb_csr_expand(ARRAY[a.person], 'KNOWS', 1) c
                    ) f
                ),
                replies AS (
                    SELECT r.from_node AS comment FROM pdb_csr_expand(ARRAY[{node_id}::bigint], 'REPLY_OF', 1) r
                ),
                reply_authors AS (
                    SELECT hc.from_node AS comment, hc.to_node AS person
                    FROM (SELECT COALESCE(array_agg(comment), '{{}}'::bigint[]) AS ids FROM replies) rp,
                         pdb_csr_expand(rp.ids, 'HAS_CREATOR', 0) hc
                )
                SELECT ra.comment % {self.POST_OFF} AS comment_id,
                       cn.properties->>'content' AS comment_content,
                       (cn.properties->>'creationDate')::bigint AS comment_creation_date,
                       ra.person AS reply_author_id,
                       pn.properties->>'firstName' AS reply_author_first_name,
                       pn.properties->>'lastName' AS reply_author_last_name,
                       (ra.person = ANY(ak.ids)) AS reply_author_knows_original_message_author
                FROM reply_authors ra
                JOIN pdb_nodes cn ON cn.node_id = ra.comment
                JOIN pdb_nodes pn ON pn.node_id = ra.person
                CROSS JOIN author_knows ak
                ORDER BY comment_creation_date DESC, ra.person ASC
            """,
                {},
            )
        elif _is_cypher_vendor(v):
            return (
                f"""
                MATCH (m:{kind} {{id: {raw}}})<-[:REPLY_OF]-(c:Comment)-[:HAS_CREATOR]->(p:Person)
                OPTIONAL MATCH (m)-[:HAS_CREATOR]->(a:Person)-[r:KNOWS]-(p)
                RETURN c.id AS commentId, c.content AS commentContent, c.creationDate AS commentCreationDate,
                       p.id AS replyAuthorId, p.firstName AS replyAuthorFirstName, p.lastName AS replyAuthorLastName,
                       CASE WHEN r IS NULL THEN false ELSE true END AS replyAuthorKnowsOriginalMessageAuthor
                ORDER BY commentCreationDate DESC, replyAuthorId
            """,
                {},
            )
        else:
            raise NotImplementedError()

class LDBCRealSf10(LDBCRealBase):
    """Real LDBC SNB Interactive at Scale Factor 10.

    Pre-load with:
        ./bench/load_ldbc.sh sf10        # PG side
        ./bench/load_ldbc_neo4j.sh sf10  # Neo4j side

    Then run the bench:
        ./bench/run_ldbc.sh real_sf10 1

    Counts (per LDBC's official datagen):
        Persons:        65,645
        Comments:       21.9M
        Posts:           7.4M
        Forums:         595K
        Total nodes:     30M
        Total edges:    175M  (HAS_TAG dominates at 36M)
    """

    NAME = "ldbc_real_sf10"
    SCALE_FACTOR = 10.0
    EXPECTED_PERSONS = 65645


class LDBCRealSf30(LDBCRealBase):
    """Real LDBC SNB Interactive at Scale Factor 30.

    Pre-load with:
        ./bench/load_ldbc.sh sf30        # PG side
        ./bench/load_ldbc_neo4j.sh sf30  # Neo4j side

    Then run the bench:
        ./bench/run_ldbc.sh real_sf30 1

    Counts (the official sf30 archive):
        Persons:        165,430
        Total nodes:    88.8M
        Total edges:    535.7M  (HAS_TAG dominates at ~112M)

    Seed Persons 933 / 1129 and the ic3/ic6 seed entities (tag "Humayun",
    countries Germany/France) are PRESENT in the sf30 dataset — the SF10
    picks carry over.

    PRESENCE IS NOT COVERAGE.  An entity that exists need not yield a
    NON-EMPTY result for the queries that consume it.  IC6 at SF30 returns
    no rows with the shared seed: the tag "Humayun" exists and many
    messages carry it, but every one Person 933's friends authored is a
    Comment, and IC6 restricts to Posts, so the answer really is empty.

    IC6 therefore has its own seed at this scale -- see SEED_IC6_PERSON_ID
    below.  Changing the SHARED seed would alter the IC1/2/3/5/11 timings
    too, which is why IC6 gets its own rather than the seed being replaced.
    """

    # IC6 needs a seed whose friends authored POSTS carrying the seed tag;
    # 933's friends authored only Comments (see the class docstring).
    #
    # Person 26388279090064 has tens of friends -- the same order as
    # 933's, so IC6 stays a representative measurement rather than
    # becoming a high-degree outlier -- and IC6 from it returns rows.  The
    # seed is chosen by executing IC6, not by checking that the entities
    # exist: presence of a tag is not coverage of a query.
    SEED_IC6_PERSON_ID = 26388279090064

    def _seed_ic6_person_id(self):
        if self._active_set is not None:
            return self._active_set["person_id"]
        return self.SEED_IC6_PERSON_ID

    NAME = "ldbc_real_sf30"
    SCALE_FACTOR = 30.0
    EXPECTED_PERSONS = 165430


class LDBCRealSf100(LDBCRealBase):
    """Real LDBC SNB Interactive at Scale Factor 100.

    Pre-load with:
        ./bench/load_ldbc.sh sf100        # PG side
        ./bench/load_ldbc_neo4j.sh sf100  # Neo4j side

    Then run the bench:
        ./bench/run_ldbc.sh real_sf100 1

    Counts (the official sf100 CsvBasic archive,
    social_network-sf100-CsvBasic-LongDateFormatter, as both loaders
    load it):
        Persons:        448,626
        Total nodes:    282.6M
        Total edges:    1.76B

    LDBC datagen assigns Person IDs from a scale-dependent sparse range,
    so a seed picked at another scale is not guaranteed present.  The
    seeds below are low-numbered Persons that datagen emits at every
    scale >= 10; verify with the loader's summary before trusting a run
    (see bench/load_ldbc.sh's post-load counts).
    """

    NAME = "ldbc_real_sf100"
    SCALE_FACTOR = 100.0
    # The Persons the CsvBasic archive loads into both engines; another
    # datagen release's sf100 has a different count, and the validator
    # warns "dataset size mismatch" against it.
    EXPECTED_PERSONS = 448626

    # The SF10 picks, checked present in the SF100 data.
    SEED_PERSON_ID = 933
    SEED_PERSON_ID_2 = 1129
    # The fixed seed's newest message with a reply (a Comment): the short
    # reads' anchor when no parameter file is in use.
    SEED_MESSAGE = (65970766517351, "Comment")

    # IC6 has its own seed at this scale, for the same reason SF30 has
    # one (see LDBCRealSf30): 933's friends author no Post tagged
    # "Humayun" in the SF100 data, so the shared seed answers no rows.
    #
    # Person 26388279483339 has a few dozen KNOWS edges, and many of
    # those friends authored Posts carrying the tag; the harness's own
    # ic6_prepared from it returns rows, where 933 returns none.
    SEED_IC6_PERSON_ID = 26388279483339

    def _seed_ic6_person_id(self):
        if self._active_set is not None:
            return self._active_set["person_id"]
        return self.SEED_IC6_PERSON_ID
