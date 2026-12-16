---
title: Snapshot Consistency
description: Why graph traversal, vector search, full-text match, and relational filters in one PlexariDB statement all see the same MVCC snapshot — and why stitched architectures cannot.
sidebar:
  order: 3
---

A single PlexariDB statement can mix a Cypher traversal, a vector similarity search, a full-text match, and an ordinary relational filter — and all of them execute under **one MVCC snapshot, in one query plan, with one visibility check**. A row was either committed before your snapshot or it wasn't; every part of the query agrees.

This is the property the [in-process architecture](/concepts/architecture/) exists to provide. It comes from running inside PostgreSQL, not from anything added on top: a separate graph database synced to a separate vector store next to Postgres has three snapshots and no way to share one.

## The mechanism: `pdb_sql()`

`pdb_sql(<sql-text>)` lets a Cypher query call into SQL. It is deliberately narrow, not a general escape hatch. It is recognized only:

- as the right side of an `IN` or `NOT IN`,
- testing a matched node's id (`id(n) IN pdb_sql(...)`) or a property (`n.email IN pdb_sql(...)`),
- on a node a `MATCH` scans, or on the far end of a single hop.

Anywhere else (a `RETURN`, the far end of a variable-length path) the query fails with an error that says how to rewrite it.

In a restricted session, the text is checked before it runs. A session is restricted when it has any of:

- a tenant login under row security;
- a scoping setting, such as `tenant_id` or the allowed labels;
- `plexaridb.allowed_operations` without every write.

There, the text may read what the session may: its own tables named with their schema, full-text search, and a pgvector distance with pgvector's schema named. It is refused if it could:

- write;
- switch the identity;
- read a setting, a catalog or another session;
- read the graph's own tables, which no row security confines there.

The regress suite `plexaridb_tenant_isolation` tests what is admitted and what is refused.

<!-- example: not-runnable clause fragments -->
```cypher
WHERE id(n) IN pdb_sql("SELECT user_id FROM blocked_users")
WHERE NOT (id(n) IN pdb_sql("SELECT user_id FROM allowlist"))
WHERE id(b) IN pdb_sql("SELECT node_id FROM pdb_ann_search(ARRAY[0.1, 0.9]::real[], 100)")
```

The planner does not execute these as callouts. It **inlines** the SQL into the graph scan itself:

- **Source pushdown** — when the predicate tests the start variable of a `MATCH`, the SQL becomes `AND node_id IN (<sql>)` inside the node scan. `EXPLAIN` shows `[id-in-sql]` on the scan, with no `Filter` above it.
- **Destination pushdown** — when it tests the destination of an expansion, the SQL is inlined into the neighbor-fetch. `EXPLAIN` shows `[dst-id-in-sql]`.
- **Negation** — `NOT (id(n) IN pdb_sql(...))` emits `NOT IN`, so "everyone except the block list" still pushes down.

Verified end to end, on two people, a block list in a table of your own, and an
embedding for each person:

```sql
CREATE SCHEMA app;
SELECT * FROM pdb_cypher('CREATE (:Person {name: "Ada"}), (:Person {name: "Grace"})');
CREATE TABLE app.blocked (node_id bigint PRIMARY KEY);
INSERT INTO app.blocked SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Grace';
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT node_id, CASE properties->>'name' WHEN 'Ada' THEN ARRAY[0.1, 0.9, 0.05, 0.0]
                                       ELSE ARRAY[0.2, 0.8, 0.1, 0.0] END::real[]
FROM pdb_nodes;
```

```sql
SELECT * FROM pdb_cypher(
  'MATCH (p:Person)
   WHERE NOT (id(p) IN pdb_sql(''SELECT node_id FROM app.blocked''))
   RETURN p.name AS allowed_name'
);
-- {"allowed_name": "Ada"}

SELECT * FROM pdb_cypher_explain(
  'MATCH (p:Person)
   WHERE id(p) IN pdb_sql(''SELECT node_id FROM app.blocked'')
   RETURN p.name AS who'
);
--  ProduceResults
--    Project(who)
--      ScanNodes(p:Person [id-in-sql] [est-rows=2])
```

Multiple `pdb_sql` predicates AND-chain, so one query can compose a relational filter, an ANN result, a full-text hit, and an ACL check. The generated artifact is a single PostgreSQL query: the Postgres planner sees the `IN`/`NOT IN` subqueries, orders them by selectivity, and executes everything under the snapshot of the enclosing statement.

<!-- example: not-runnable a template over your own tables and a query vector -->
```cypher
MATCH (a:User)-[:OWNS]->(b:Transaction)
WHERE id(a) IN pdb_sql("SELECT user_id FROM risk_scores WHERE score > 0.9")
  AND id(b) IN pdb_sql("SELECT node_id FROM pdb_ann_search(ARRAY[0.1, 0.9]::real[], 100)")
  AND NOT (id(b) IN pdb_sql("SELECT txn_id FROM dismissed_alerts"))
RETURN a.name, b.amount
```

### Vector search mid-traversal

`pdb_ann_search(query_vector, k)` returns the k nearest nodes by embedding similarity; feeding it through `pdb_sql` restricts a graph pattern to semantically similar nodes — same snapshot, same plan:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (p:Person)
   WHERE id(p) IN pdb_sql(''SELECT node_id FROM pdb_ann_search(ARRAY[0.1, 0.9, 0.05, 0.0]::real[], 10)'')
   RETURN p.name AS name ORDER BY name'
);
-- {"name": "Ada"}
-- {"name": "Grace"}
```

### Parameterized form

When the SQL text contains quoting of its own — or comes from application code — pass it as a Cypher parameter instead of escaping by hand. The planner defers resolution to execute time:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (p:Person) WHERE id(p) IN pdb_sql($fts) RETURN p.name AS name',
  jsonb_build_object(
    'fts',
    'SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY[''name''], ''Ada'', ''english'')'
  )
);
-- {"name": "Ada"}
```

This is the recommended way to bring full-text search into a traversal: `pdb_fulltext_search_nodes(property_names, query_text, search_config)` runs PostgreSQL FTS over node properties and yields ids the walk consumes. See [Full-text search](/hybrid/full-text/).

For ranked fusion of all three signals — text, vector, and graph — `pdb_hybrid_search` combines them with Reciprocal Rank Fusion in one plan, built on the same one-snapshot foundation. See [Hybrid search](/hybrid/hybrid-search/).

## What one snapshot eliminates

Stitched stacks (graph DB + Postgres, or graph DB + vector DB + Postgres) each have their own snapshot, and application code stitches together different points in time. The recurring failure modes:

1. **The deleted-but-visible row.** A `DELETE` committed in Postgres, but the graph DB's last sync was 200 ms ago. The traversal returns the user; the profile join returns nothing; the app crashes on a null — or silently renders the wrong profile against undead edges.
2. **The ACL leak through scoring.** A vector search returns the 10 most similar documents; the per-document permission check reads a cache that is 5 seconds stale. A document whose access was revoked 2 seconds ago appears in the result.
3. **The phantom edge.** An edge insert is visible to the graph side but not yet to the relational join on its endpoint. The row count matches neither timeline.
4. **The consistency-window hack.** The team's mitigation is `sleep(500)` after writes "so the graph catches up." It passes tests, fails under load, and degrades silently.

Under `pdb_sql`, none of these can occur within one statement. The Cypher walk and every embedded SQL predicate read from the same snapshot, because they *are* one query in one backend.

A reader is insulated from a concurrent writer's revoke, embedding swap, or edge delete for the duration of the statement. Under `REPEATABLE READ` it is insulated for the duration of the transaction, if you need multiple statements to agree with each other too.

### Why checking again and fetching more do not close the gap

A team running separate stores usually ships two repairs, and both work up to a point:

- **Checking each returned row again** against the graph store keeps revoked data out of the answer, but the page comes back short.
- **Fetching more candidates** than the page needs (`M*k` for a page of `k`), checking them and cutting back to `k` fills the page again.

A full page survives only while `M*k` is at least the number of candidates a concurrent writer invalidated, plus `k`. `M` cannot be chosen ahead of time, because it depends on how much another session revoked while the query was running. Below that line the page is short and still correctly ranked, so nothing looks wrong; well below it the page is empty. An aggregate has no row to check again at all. `examples/stitched_vs_snapshot_demo.sh` measures the whole curve in one run.

This covers graph data written natively and the values of a graph registered in [topology mode](/concepts/topology-mode/). A graph registered as a copy, and a topology graph's connections, answer as of the last refresh ([Mapped Graph](/concepts/mapped-graph/#freshness)).

## When the graph store is rebuilt

The graph tables keep their rows in the graph store, which the janitor rebuilds after
writes. A rebuild never changes what an open snapshot sees: a transaction keeps reading
its own snapshot while another session rebuilds, and a whole-graph algorithm reads the
same snapshot as the statement that calls it. [The graph store](/operations/graph-store/)
covers how builds respect snapshots, what a long transaction holds back, and the two
errors a client can be asked to retry.

## Compared with federation (FDW-style bridges)

Most graph databases can reach external data through foreign-data-wrapper-like bridges. The mechanism looks similar; the semantics are not:

| Property | `pdb_sql` | FDW-style federation |
|---|---|---|
| Same MVCC snapshot | Yes — one Postgres backend runs both sides | No — each system has its own transaction |
| In-flight write visibility | Both sides see identical committed state | Race window between systems |
| Planner-level fusion | Yes — `IN (<sql>)` lives inside one plan | Two plans joined by a federation layer |
| Predicate ordering | Postgres planner chooses by selectivity | Limited; depends on the driver |
| ACL inheritance | Postgres roles/RLS govern both halves | Each side has its own auth model |

There is also no cross-system round-trip cost: the "remote" data is a table in the same database.

## Where it's tested

The pushdown surface is covered by the pg_regress suites `plexaridb_cypher_id_in_sql` (EXPLAIN annotations, set equivalence, traversal composition, empty subqueries, escaping, destination form) and `plexaridb_cypher_hybrid_one_tree` (FTS + ANN + relational sources in a single plan).

## Next

- [Hybrid search](/hybrid/hybrid-search/) — RRF fusion of graph, vector, and text signals
- [Graph data model](/concepts/graph-model/) — the shared tables that make one snapshot possible
- [Use cases](/use-cases/overview/) — complete examples that combine a walk, similarity and `pdb_sql` tables
