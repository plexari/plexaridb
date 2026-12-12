---
title: For AI agents
description: What PlexariDB is, the calls that matter, and the mistakes that cost an agent a retry, on one page.
sidebar:
  order: 4
---

PlexariDB is a PostgreSQL extension. It adds Cypher, a Bolt server that Neo4j drivers
connect to unchanged, and graph algorithms as SQL functions, and it runs a graph query
under the same MVCC snapshot as the SQL, vector and full-text search around it. There is
no second database: the graph is stored in PostgreSQL tables (`pdb_nodes`, `pdb_edges`).

Every page of this site is also plain Markdown: add `.md` to its path. `/llms.txt` lists
them all.

## The calls that matter

**`pdb_cypher(query text, params jsonb)`** runs one Cypher statement and returns one
`jsonb` row per result row, keyed by the `RETURN` aliases:

```sql
SELECT * FROM pdb_cypher('CREATE (:Agent {name: "Ada"})-[:USES]->(:Tool {name: "psql"})');

SELECT * FROM pdb_cypher('MATCH (a:Agent)-[:USES]->(t:Tool) WHERE a.name = $who RETURN t.name AS tool',
                         '{"who": "Ada"}'::jsonb);
-- {"tool": "psql"}
```

A statement with no `RETURN` returns one row of mutation counts (`nodes_created`,
`relationships_created`, ...).

**Graph algorithms are set-returning SQL functions**, so they join, filter and aggregate
like tables. They read the graph store, where the graph is kept. The janitor rebuilds
the store shortly after writes commit; after a bulk load, build it at once:

```sql
SELECT pdb_graph_store_build();

SELECT n.properties->>'name' AS name
FROM pdb_pagerank() p JOIN pdb_nodes n ON n.node_id = p.node_id
ORDER BY p.pagerank_score DESC, name;
```

**`pdb_sql('<select>')` brings SQL into a Cypher filter**, under the same snapshot.

- It goes on the right side of an `IN` on a matched node: `id(n) IN pdb_sql(...)` or
  `n.prop IN pdb_sql(...)`.
- Anywhere else (a `RETURN`, a variable-length path's end) it is an error that says how
  to rewrite the query.
- Write the SQL text in a double-quoted Cypher string, so its own single quotes need no
  second escaping:

```sql
SELECT * FROM pdb_cypher('MATCH (t:Tool) WHERE id(t) IN pdb_sql("
    SELECT node_id FROM pdb_nodes WHERE properties->>''name'' = ''psql''")
  RETURN t.name AS tool');
-- {"tool": "psql"}
```

**`pdb_cypher_explain(query)`** shows the plan without running it.

**Your existing tables become a graph** in one of two modes:

- `pdb_mapped_graph_create` makes a copy, refreshed on demand. See
  [Mapped Graph](/concepts/mapped-graph/).
- `pdb_mapped_graph_create_topology` reads values from your table at each statement;
  a new row or foreign key joins at the next refresh. See
  [Topology mode](/concepts/topology-mode/).

**Over Bolt**, any Neo4j driver connects to port 7687 and sends the same Cypher; see
[Bolt](/protocols/bolt/).

The [API reference](/reference/core/) lists every function an install defines.

## Mistakes that cost a retry

- **The functions live in the `plexaridb` schema.** A database set up by
  `scripts/init_database.sh` puts it on the `search_path`; elsewhere, qualify the name
  (`plexaridb.pdb_cypher(...)`) or `SET search_path = plexaridb, public`.
- **A node with relationships needs `DETACH DELETE`.** Plain `DELETE` refuses it:

<!-- example: error DeleteConnectedNode -->
```cypher
MATCH (a:Agent {name: "Ada"}) DELETE a
```

- **A raw `INSERT INTO pdb_nodes` needs `node_labels`.** Cypher `MATCH` finds a node by
  its labels; a row with only `node_type` set is invisible to it. Prefer Cypher `CREATE`.
- **One statement per `pdb_cypher` call.** Two statements in one string are a syntax
  error.
- **A named graph is chosen by `plexaridb.current_graph`.** Unset, queries read the
  default graph. `SET plexaridb.current_graph = 'mygraph'` holds for the session, so run
  it in the session that runs the query (or `SET LOCAL` inside a transaction).
- **A copy is point-in-time.** A graph registered with `pdb_mapped_graph_create`
  does not see a later `UPDATE` to its source until `pdb_mapped_graph_refresh()`.
  A topology graph sees values at once. Cypher `SET`, `CREATE` and `DELETE` write its
  source rows; `MERGE` and relationship writes are refused
  ([Topology mode](/concepts/topology-mode/#writing-through-cypher)).
- **`CREATE CONSTRAINT` checks the rows already there.** It fails if existing nodes
  break it.
- **After a large load, build the graph store.** The algorithms and fast traversals
  read it. It holds ordinary writes until the janitor's next rebuild. A large load can
  exceed what it holds (`plexaridb.delta_capacity`); reads then take a slower path
  until `SELECT pdb_graph_store_build();`.

Clean up what this page created:

<!-- example: cleanup -->
```sql
SELECT * FROM pdb_cypher('MATCH (n) WHERE n:Agent OR n:Tool DETACH DELETE n');
```
