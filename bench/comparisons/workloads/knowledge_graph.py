# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Knowledge Graph Workloads

Benchmarks that matter for real knowledge graph use cases:
- Pattern matching (complex multi-hop Cypher)
- Write throughput (bulk ingestion)
- Mixed read/write (realistic concurrent access)
- Graph RAG retrieval (vector + graph traversal)

These go beyond academic benchmarks to test what production
knowledge graph applications actually do.
"""

import random
import json
from typing import List, Tuple, Dict, Any
from .base import Workload, GraphWorkload, BenchmarkContext


# ---------------------------------------------------------------------------
# Pattern Matching Workload
# ---------------------------------------------------------------------------


class PatternMatchSmall(Workload):
    """Complex Cypher pattern matching on a small knowledge graph.

    Tests multi-hop traversals, optional matches, aggregations,
    and property filters -- the bread and butter of knowledge graph queries.
    """

    NAME = "pattern_match_small"

    def __init__(self, ctx: BenchmarkContext):
        super().__init__(ctx)
        self.n_people = 500
        self.n_companies = 50
        self.n_projects = 200
        random.seed(42)

    def dataset_generator(self) -> List[Tuple[str, Dict]]:
        queries = []
        vendor = self.benchmark_context.vendor_name

        # People
        for i in range(1, self.n_people + 1):
            name = f"Person_{i}"
            age = 22 + (i % 45)
            city = ["NYC", "SF", "London", "Berlin", "Tokyo"][i % 5]
            props_obj = {"name": name, "age": age, "city": city}
            if self.benchmark_context.uses_sql:
                # Runner pattern-matches "pdb_create_node" in SQL text and
                # pulls node_id/node_type/properties from params dict.
                queries.append(
                    ("SELECT pdb_create_node($node_id, $node_type, $properties)",
                     {"node_id": i, "node_type": "Person", "properties": props_obj})
                )
            else:
                queries.append(
                    (
                        f"CREATE (n:Person {{id: {i}, name: '{name}', age: {age}, city: '{city}'}})",
                        {},
                    )
                )

        # Companies
        for i in range(1, self.n_companies + 1):
            cid = self.n_people + i
            cname = f"Company_{i}"
            industry = ["Tech", "Finance", "Health", "Energy", "Media"][i % 5]
            props_obj = {"name": cname, "industry": industry}
            if self.benchmark_context.uses_sql:
                queries.append(
                    ("SELECT pdb_create_node($node_id, $node_type, $properties)",
                     {"node_id": cid, "node_type": "Company", "properties": props_obj})
                )
            else:
                queries.append(
                    (
                        f"CREATE (n:Company {{id: {cid}, name: '{cname}', industry: '{industry}'}})",
                        {},
                    )
                )

        # Projects
        for i in range(1, self.n_projects + 1):
            pid = self.n_people + self.n_companies + i
            pname = f"Project_{i}"
            status = ["active", "completed", "planning"][i % 3]
            props_obj = {"name": pname, "status": status}
            if self.benchmark_context.uses_sql:
                queries.append(
                    ("SELECT pdb_create_node($node_id, $node_type, $properties)",
                     {"node_id": pid, "node_type": "Project", "properties": props_obj})
                )
            else:
                queries.append(
                    (
                        f"CREATE (n:Project {{id: {pid}, name: '{pname}', status: '{status}'}})",
                        {},
                    )
                )

        # KNOWS edges (social network)
        for i in range(1, self.n_people + 1):
            n_friends = random.randint(2, 8)
            for _ in range(n_friends):
                friend = random.randint(1, self.n_people)
                if friend != i:
                    if self.benchmark_context.uses_sql:
                        queries.append(
                            ("SELECT pdb_create_edge($from_node, $to_node, $edge_type, $properties)",
                             {"from_node": i, "to_node": friend,
                              "edge_type": "KNOWS", "properties": {}})
                        )
                    else:
                        queries.append(
                            (
                                f"MATCH (a:Person {{id: {i}}}), (b:Person {{id: {friend}}}) CREATE (a)-[:KNOWS]->(b)",
                                {},
                            )
                        )

        # WORKS_AT edges
        for i in range(1, self.n_people + 1):
            cid = self.n_people + (i % self.n_companies) + 1
            since = 2010 + (i % 14)
            eprops_obj = {"since": since}
            if self.benchmark_context.uses_sql:
                queries.append(
                    ("SELECT pdb_create_edge($from_node, $to_node, $edge_type, $properties)",
                     {"from_node": i, "to_node": cid,
                      "edge_type": "WORKS_AT", "properties": eprops_obj})
                )
            else:
                queries.append(
                    (
                        f"MATCH (a:Person {{id: {i}}}), (b:Company {{id: {cid}}}) "
                        f"CREATE (a)-[:WORKS_AT {{since: {since}}}]->(b)",
                        {},
                    )
                )

        # CONTRIBUTES_TO edges
        for i in range(1, self.n_people + 1):
            if random.random() < 0.6:
                pid = (
                    self.n_people
                    + self.n_companies
                    + random.randint(1, self.n_projects)
                )
                role = ["lead", "contributor", "reviewer"][i % 3]
                eprops_obj = {"role": role}
                if self.benchmark_context.uses_sql:
                    queries.append(
                        ("SELECT pdb_create_edge($from_node, $to_node, $edge_type, $properties)",
                         {"from_node": i, "to_node": pid,
                          "edge_type": "CONTRIBUTES_TO", "properties": eprops_obj})
                    )
                else:
                    queries.append(
                        (
                            f"MATCH (a:Person {{id: {i}}}), (b:Project {{id: {pid}}}) "
                            f"CREATE (a)-[:CONTRIBUTES_TO {{role: '{role}'}}]->(b)",
                            {},
                        )
                    )

        return queries

    def indexes_generator(self) -> List[Tuple[str, Dict]]:
        vendor = self.benchmark_context.vendor_name
        if "neo4j" in vendor or "memgraph" in vendor:
            return [
                ("CREATE INDEX IF NOT EXISTS FOR (n:Person) ON (n.id)", {}),
                ("CREATE INDEX IF NOT EXISTS FOR (n:Company) ON (n.id)", {}),
                ("CREATE INDEX IF NOT EXISTS FOR (n:Project) ON (n.id)", {}),
                ("CREATE INDEX IF NOT EXISTS FOR (n:Person) ON (n.name)", {}),
                ("CREATE INDEX IF NOT EXISTS FOR (n:Person) ON (n.city)", {}),
                ("CREATE INDEX IF NOT EXISTS FOR (n:Company) ON (n.industry)", {}),
            ]
        return []

    def post_load_queries(self) -> List[Tuple[str, Dict]]:
        """Setup that runs AFTER data load, before benchmark queries.
        For PlexariDB this is the CSR build — analogous to Neo4j's
        gds.graph.project (excluded from per-query timing for both
        vendors). Without it, a fresh backend's Cypher queries run on the
        SQL path.

        SQL native uses SELECT; Bolt path needs CALL syntax — both
        invoke the same C function under the hood. """
        vendor = self.benchmark_context.vendor_name
        if vendor == "plexaridb":
            return [("SELECT pdb_graph_store_build()", {})]
        if vendor == "plexaridb-bolt":
            return [("CALL pdb_graph_store_build()", {})]
        return []

    # --- Benchmark queries ---
    #
    # PlexariDB requires Cypher to be wrapped in pdb_cypher('...').  Neo4j
    # accepts raw Cypher directly.  _cypher() returns the right shape.
    def _cypher(self, cy: str) -> Tuple[str, Dict]:
        if self.benchmark_context.uses_sql:
            # Single-quote escape: Cypher uses '...', pdb_cypher's outer SQL
            # also uses '...', so double the inner single quotes.
            escaped = cy.replace("'", "''")
            return (f"SELECT pdb_cypher('{escaped}')", {})
        return (cy, {})

    def benchmark__pattern__friends_of_friends(self) -> Tuple[str, Dict]:
        """2-hop friend traversal with dedup"""
        return self._cypher(
            "MATCH (a:Person {name: 'Person_1'})-[:KNOWS]->(b)-[:KNOWS]->(c) "
            "WHERE a <> c RETURN DISTINCT c.name AS fof LIMIT 20"
        )

    def benchmark__pattern__coworkers_same_project(self) -> Tuple[str, Dict]:
        """Find people who work at the same company AND contribute to the same project"""
        return self._cypher(
            "MATCH (a:Person)-[:WORKS_AT]->(c:Company)<-[:WORKS_AT]-(b:Person), "
            "(a)-[:CONTRIBUTES_TO]->(p:Project)<-[:CONTRIBUTES_TO]-(b) "
            "WHERE a <> b RETURN a.name, b.name, c.name AS company, p.name AS project LIMIT 20"
        )

    def benchmark__pattern__triangle_count(self) -> Tuple[str, Dict]:
        """Count social triangles (A knows B, B knows C, C knows A)"""
        return self._cypher(
            "MATCH (a:Person)-[:KNOWS]->(b:Person)-[:KNOWS]->(c:Person)-[:KNOWS]->(a) "
            "WHERE id(a) < id(b) AND id(b) < id(c) "
            "RETURN count(*) AS triangles"
        )

    def benchmark__pattern__optional_enrichment(self) -> Tuple[str, Dict]:
        """OPTIONAL MATCH for enriching results with missing data"""
        return self._cypher(
            "MATCH (p:Person)-[:WORKS_AT]->(c:Company {industry: 'Tech'}) "
            "OPTIONAL MATCH (p)-[:CONTRIBUTES_TO]->(proj:Project) "
            "RETURN p.name, c.name AS company, collect(proj.name) AS projects LIMIT 20"
        )

    def benchmark__pattern__multi_hop_aggregation(self) -> Tuple[str, Dict]:
        """3-hop traversal with aggregation"""
        return self._cypher(
            "MATCH (a:Person {city: 'NYC'})-[:KNOWS*1..3]->(b:Person) "
            "RETURN b.city AS city, count(DISTINCT b) AS reach ORDER BY reach DESC LIMIT 10"
        )

    def benchmark__pattern__path_with_property_filter(self) -> Tuple[str, Dict]:
        """Variable-length path with property filters on edges"""
        return self._cypher(
            "MATCH (a:Person {name: 'Person_1'})-[:WORKS_AT]->(c:Company)"
            "<-[:WORKS_AT]-(colleague)-[:KNOWS*1..2]->(fof) "
            "WHERE fof.age > 30 "
            "RETURN DISTINCT fof.name, fof.city LIMIT 20"
        )


class PatternMatchMedium(PatternMatchSmall):
    NAME = "pattern_match_medium"

    def __init__(self, ctx: BenchmarkContext):
        super().__init__(ctx)
        self.n_people = 5000
        self.n_companies = 500
        self.n_projects = 2000


# ---------------------------------------------------------------------------
# Write Throughput Workload
# ---------------------------------------------------------------------------


class WriteThroughputSmall(Workload):
    """Bulk write performance -- how fast can the database ingest nodes and edges?

    Tests single-row inserts, batch creates, and MERGE (upsert) performance.
    Critical for ETL pipelines and real-time knowledge graph updates.
    """

    NAME = "write_throughput_small"

    def __init__(self, ctx: BenchmarkContext):
        super().__init__(ctx)
        self.batch_size = 1000

    def dataset_generator(self) -> List[Tuple[str, Dict]]:
        return []  # Benchmarks create their own data

    def indexes_generator(self) -> List[Tuple[str, Dict]]:
        return []

    def benchmark__write__single_node_creates(self) -> Tuple[str, Dict]:
        """Create 1000 nodes one at a time"""
        vendor = self.benchmark_context.vendor_name
        if self.benchmark_context.uses_sql:
            return (
                "DO $$ BEGIN "
                "FOR i IN 1..1000 LOOP "
                "PERFORM pdb_create_node(nextval('pdb_node_id_seq')::bigint, "
                "'WriteBench', ('{\"idx\": ' || i || '}')::jsonb); "
                "END LOOP; END; $$",
                {},
            )
        return ("UNWIND range(1, 1000) AS i CREATE (n:WriteBench {idx: i})", {})

    def benchmark__write__batch_node_creates(self) -> Tuple[str, Dict]:
        """Create 1000 nodes in a single batch"""
        vendor = self.benchmark_context.vendor_name
        if self.benchmark_context.uses_sql:
            return (
                "INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) "
                "SELECT nextval('pdb_node_id_seq'), 'BatchBench', "
                "jsonb_build_object('idx', g), ARRAY['BatchBench'] "
                "FROM generate_series(1, 1000) g",
                {},
            )
        return ("UNWIND range(1, 1000) AS i CREATE (n:BatchBench {idx: i})", {})

    def benchmark__write__merge_upsert(self) -> Tuple[str, Dict]:
        """MERGE 500 nodes (mix of create and update)"""
        vendor = self.benchmark_context.vendor_name
        if self.benchmark_context.uses_sql:
            return (
                "DO $$ BEGIN "
                "FOR i IN 1..500 LOOP "
                "PERFORM pdb_cypher('MERGE (n:MergeBench {idx: ' || i || '}) "
                "SET n.updated = true'); "
                "END LOOP; END; $$",
                {},
            )
        return (
            "UNWIND range(1, 500) AS i "
            "MERGE (n:MergeBench {idx: i}) SET n.updated = true",
            {},
        )

    def benchmark__write__edge_creation(self) -> Tuple[str, Dict]:
        """Create 1000 edges between existing nodes.

        The SQL arm uses a single batched INSERT that mirrors Neo4j's
        single-statement UNWIND CREATE — both engines do the work in one
        query rather than 1000 round-trips, so the bench measures engine
        throughput on a bulk write rather than per-call function overhead.
        """
        vendor = self.benchmark_context.vendor_name
        if self.benchmark_context.uses_sql:
            return (
                "WITH "
                "  pool AS (SELECT node_id, "
                "                  row_number() OVER (ORDER BY node_id) - 1 AS r "
                "           FROM pdb_nodes LIMIT 100), "
                "  src AS (SELECT g, p.node_id AS from_node "
                "          FROM generate_series(0, 999) g "
                "          JOIN pool p ON p.r = g % 100), "
                "  dst AS (SELECT g, p.node_id AS to_node "
                "          FROM generate_series(0, 999) g "
                "          JOIN pool p ON p.r = (g + 7) % 100) "
                "INSERT INTO pdb_edges (edge_id, from_node, to_node, "
                "                       edge_type, properties, graph_id) "
                "SELECT nextval('pdb_edge_id_seq'), s.from_node, d.to_node, "
                "       'BENCH_EDGE', '{}'::jsonb, 1 "
                "FROM src s JOIN dst d ON d.g = s.g",
                {},
            )
        return (
            "MATCH (a:WriteBench), (b:WriteBench) "
            "WHERE a.idx <> b.idx "
            "WITH a, b LIMIT 1000 "
            "CREATE (a)-[:BENCH_EDGE]->(b)",
            {},
        )


# ---------------------------------------------------------------------------
# Mixed Read/Write Workload
# ---------------------------------------------------------------------------


class MixedWorkloadSmall(PatternMatchSmall):
    """Mixed read/write workload simulating a realistic application.

    70% reads (traversals, lookups) / 30% writes (creates, updates).
    Tests how the database handles concurrent read and write patterns.
    """

    NAME = "mixed_workload_small"

    def benchmark__mixed__read_heavy_traversal(self) -> Tuple[str, Dict]:
        """Read: 2-hop traversal (typical query)"""
        return self._cypher(
            "MATCH (p:Person {name: 'Person_42'})-[:KNOWS]->(f)-[:WORKS_AT]->(c) "
            "RETURN f.name, c.name LIMIT 10"
        )

    def benchmark__mixed__read_aggregation(self) -> Tuple[str, Dict]:
        """Read: Company employee count"""
        return self._cypher(
            "MATCH (p:Person)-[:WORKS_AT]->(c:Company) "
            "RETURN c.name, count(p) AS employees ORDER BY employees DESC LIMIT 10"
        )

    def benchmark__mixed__write_new_entity(self) -> Tuple[str, Dict]:
        """Write: Add a new entity with relationships"""
        return self._cypher(
            "CREATE (n:Person {name: 'NewHire', age: 28, city: 'SF'}) "
            "WITH n "
            "MATCH (c:Company {name: 'Company_1'}) "
            "CREATE (n)-[:WORKS_AT {since: 2026}]->(c) "
            "RETURN n.name"
        )

    def benchmark__mixed__write_update_properties(self) -> Tuple[str, Dict]:
        """Write: Bulk property update"""
        return self._cypher(
            "MATCH (p:Person) WHERE p.city = 'NYC' "
            "SET p.region = 'East Coast' "
            "RETURN count(p) AS updated"
        )

    def benchmark__mixed__read_exists_check(self) -> Tuple[str, Dict]:
        """Read: Existence check with WHERE EXISTS"""
        return self._cypher(
            "MATCH (p:Person) "
            "WHERE EXISTS { MATCH (p)-[:CONTRIBUTES_TO]->(:Project {status: 'active'}) } "
            "RETURN p.name, p.city LIMIT 20"
        )

    def benchmark__mixed__read_collect_pattern(self) -> Tuple[str, Dict]:
        """Read: Collect with nested pattern"""
        return self._cypher(
            "MATCH (c:Company)<-[:WORKS_AT]-(p:Person) "
            "WITH c, collect(p.name) AS employees, count(p) AS cnt "
            "WHERE cnt > 5 "
            "RETURN c.name, cnt, employees[0..3] AS sample LIMIT 10"
        )
