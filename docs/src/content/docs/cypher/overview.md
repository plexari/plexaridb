---
title: Cypher Overview
description: How PlexariDB's Cypher engine is invoked from SQL, how parameters work, and exactly which Cypher features are supported today.
---

PlexariDB's Cypher engine is written in C and runs inside PostgreSQL. A Cypher query runs under the same MVCC snapshot as the SQL transaction around it, so graph reads and writes are transactional with your relational data. The same engine serves the [Bolt protocol](/protocols/bolt/), which Neo4j drivers connect to.

The engine implements openCypher and passes %%tck.pass%% of the %%tck.total%% scenarios of the openCypher TCK, the language's conformance suite. It covers much of the Neo4j 5 dialect but not all of it; the [support matrix](#support-matrix) below says what is and is not covered.

This page covers the SQL entry point, parameters, and the support matrix. For the language itself, see [Querying](/cypher/querying/), [Writing Data](/cypher/writing/), and [Functions](/cypher/functions/). The examples run on the sample graph that [Querying](/cypher/querying/#sample-data) creates.
<!-- examples: after cypher/querying.md -->

## Calling Cypher from SQL

One function runs everything:

<!-- example: signature -->
```sql
pdb_cypher(query text, params jsonb DEFAULT NULL) RETURNS SETOF jsonb
```

Each result row is a JSONB object whose keys are the `RETURN` aliases:

```sql
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name, p.age AS age ORDER BY age DESC LIMIT 2');
-- {"age": 41, "name": "Carol"}
-- {"age": 38, "name": "Eve"}
```

The alias becomes the JSON key. Without one, the key is the expression's text, as Neo4j names its columns: `RETURN count(*)` gives `{"count(*)": 6}`, which is awkward to read back in SQL, so alias what you return.

### Composing with SQL

Because results are `SETOF jsonb`, standard JSONB operators turn Cypher output into typed columns you can join, filter, and aggregate with plain SQL:

```sql
SELECT r->>'name' AS name, (r->>'age')::int AS age
FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name, p.age AS age') AS r
WHERE (r->>'age')::int > 30;
```

This works in CTEs, lateral joins, views, and anywhere else a set-returning function is legal. The reverse direction also exists: `pdb_sql()` runs SQL inside a Cypher query; see [Snapshot consistency](/concepts/snapshot-consistency/#the-mechanism-pdb_sql).

### Returned graph entities

Whole nodes and relationships serialize as JSONB maps with metadata keys alongside properties:

```sql
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b) RETURN r');
```

```json
{"r": {"_id": 19, "_end": 13, "_type": "KNOWS", "since": 2019, "_start": 12}}
```

| Key | On | Meaning |
|---|---|---|
| `_id` | nodes, relationships | Internal 64-bit ID |
| `_labels` | nodes | Label array |
| `_type` | relationships | Relationship type |
| `_start`, `_end` | relationships | Endpoint node IDs |

That is the SQL form. Over [Bolt](/protocols/bolt/), PlexariDB returns Bolt's node and relationship structures, so Neo4j drivers get their usual `Node` and `Relationship` objects.

### Write statements return mutation stats

A write query with no `RETURN` clause yields one stats row, counted as
Neo4j counts its summary: a created node adds its labels and the properties
it was given, and `SET n = {...}` counts each key it writes and each one it
drops:

```sql
SELECT * FROM pdb_cypher('CREATE (:Person {name: "Frank"})');
-- {"nodes_created": 1, "nodes_deleted": 0, "labels_added": 1, "labels_removed": 0, "properties_set": 1, "relationships_created": 0, "relationships_deleted": 0, "_mutation_stats": true}
```

A write that changes nothing (a `MERGE` that matches, a `DELETE` or `SET`
that finds no row) still yields the row, every counter zero, as Neo4j
reports its summary:

```sql
SELECT * FROM pdb_cypher('MERGE (:Person {name: "Frank"})');
-- {"nodes_created": 0, "nodes_deleted": 0, "labels_added": 0, "labels_removed": 0, "properties_set": 0, "relationships_created": 0, "relationships_deleted": 0, "_mutation_stats": true}
```

## Parameterized queries

Pass a JSONB map as the second argument and reference entries with `$name`:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (p:Person) WHERE p.age >= $min RETURN p.name AS name ORDER BY name',
  '{"min": 38}'::jsonb
);
-- {"name": "Carol"}
-- {"name": "Eve"}
```

Parameters can be any JSON value — scalars, lists, maps:

```sql
SELECT * FROM pdb_cypher(
  'UNWIND $names AS name MATCH (p:Person {name: name}) RETURN p.name AS name, p.age AS age ORDER BY name',
  '{"names": ["Alice", "Eve"]}'::jsonb
);
-- {"age": 34, "name": "Alice"}
-- {"age": 38, "name": "Eve"}
```

JSON has one kind of number, so a JSON parameter is a Cypher Float when its
text has a fraction digit and an Integer when it has none: `2.0` and
`100000000000000000000.0` are floats, `2`, `1e20` and `1E3` are integers
(PostgreSQL's `jsonb` keeps no fraction digit through an exponent).  Write
a float parameter with a fraction digit.  Bolt drivers send typed values,
and a Float arrives as a Float at any magnitude.

Use parameters for every dynamic value. Building the query text from values invites injection, and a parameterized query reuses its plan: each session caches up to `plexaridb.cypher_plan_cache_size` (default 32) plans, keyed by the query text, so `$id` with different values is planned once.

`jsonb_build_object()` is convenient when calling from application SQL:

```sql
SELECT * FROM pdb_cypher('MATCH (p:Person {name: $n}) RETURN p.age AS age',
                         jsonb_build_object('n', 'Alice'));
```

## Inspecting queries

```sql
-- Validate syntax without executing: returns 'OK' or the parse error
SELECT pdb_cypher_parse_check('MATCH (n RETURN n');
-- Expected RPAREN but found RETURN at line 1, column 10

-- Show the logical plan
SELECT pdb_cypher_explain('MATCH (p:Person)-[:KNOWS]->(f) RETURN f.name AS name');
```

```
ProduceResults
  Project(name)
    Expand(-> :KNOWS [literal-structural] [est-rows=3])
      ScanNodes(p:Person [skip-props] [est-rows=6])
```

The estimates are the planner's, from the sample graph's statistics.

`pdb_cypher_lex()` and `pdb_cypher_parse()` expose the token stream and AST for deeper debugging.

## Configuration

| GUC | Default | Purpose |
|---|---|---|
| `plexaridb.current_graph` | `default` | Active graph for multi-graph isolation; all Cypher runs against it |
| `plexaridb.cypher_max_expansion_depth` | `50` | Hop cap for `*` var-length patterns and shortestPath BFS |
| `plexaridb.cypher_plan_cache_size` | `32` | Cached plans per session; `0` disables |

```sql
SET plexaridb.cypher_max_expansion_depth = 100;
```

## Support matrix

Everything listed as supported below is exercised by the pg_regress suite (%%tests.regressSuites%% test files) on PostgreSQL 16, and the main regress schedule runs on PostgreSQL %%tests.pgRange%%.

### Clauses

| Clause | Status | Notes |
|---|---|---|
| `MATCH` | Supported | Multi-pattern, label disjunction `(n:A\|B)`, property maps, anonymous nodes/rels |
| `OPTIONAL MATCH` | Supported | NULL-fills unmatched variables |
| `WHERE` | Supported | Full predicate set incl. `EXISTS {}` / `COUNT {}` subqueries, `=~` regex |
| `RETURN` / `WITH` | Supported | `DISTINCT`, `ORDER BY`, `SKIP`, `LIMIT`, `WHERE` after `WITH` |
| `UNWIND` | Supported | Lists, parameters, nested expressions |
| `CREATE` | Supported | Nodes, relationships, full paths, multiple labels |
| `MERGE` | Supported | `ON CREATE SET` / `ON MATCH SET`, node and relationship merge |
| `SET` | Supported | Properties, `+=` map merge, `=` map replace, labels (additive) |
| `REMOVE` | Supported | Properties and labels |
| `DELETE` / `DETACH DELETE` | Supported | `DELETE` errors on connected nodes, as in Neo4j |
| `FOREACH` | Supported | Update clauses over list elements |
| `UNION` / `UNION ALL` | Supported | An `ORDER BY` belongs to the last branch's `RETURN`, as the openCypher grammar has it; to sort the combined result, wrap the union in `CALL { ... } RETURN ... ORDER BY` |
| `CALL proc(...) YIELD` | Supported | All `pdb_*` SQL functions (%%code.publicFunctions%% public) plus `db.*` / `dbms.*` introspection stubs |
| `CALL { ... }` subquery | Supported | Correlated via `WITH`, incl. `IN TRANSACTIONS [OF n ROWS]` batching |
| `LOAD CSV [WITH HEADERS]`, `LOAD JSONL` | Supported | `file:///` paths only, read on the server; needs `pg_read_server_files` (a superuser has it), as `COPY FROM` a file does. A URL is not fetched |
| `SHOW FUNCTIONS / PROCEDURES / INDEXES / CONSTRAINTS / SETTINGS / DATABASES / TRANSACTIONS` | Supported | With `YIELD ... WHERE ... RETURN ...` and Neo4j's columns. `SHOW USERS`, `ROLES` and `PRIVILEGES` are not: users and privileges are PostgreSQL's |
| `CREATE/DROP CONSTRAINT` | Partial | Nodes and relationships: `IS NOT NULL`, `IS :: <type>`. Nodes only: `IS UNIQUE`, `IS NODE KEY`. Checked on every write, from Cypher, SQL or Bolt; dropped by name. Relationship uniqueness is refused |
| `CREATE INDEX` / `DROP INDEX` | Partial | On one node property, used from the next store build, which the janitor runs after the statement commits.  `POINT`, composite and relationship indexes are refused |
| `CREATE/DROP DATABASE` | Supported | Creates or drops a named graph in the current PostgreSQL database, which `plexaridb.current_graph` selects |

### Expressions and patterns

| Feature | Status | Notes |
|---|---|---|
| Variable-length paths `*`, `*n`, `*n..m`, `*..m` | Supported | TRAIL semantics — see [Querying](/cypher/querying/#trail-semantics-relationship-uniqueness) |
| Named paths `p = (...)` | Supported | `length()`, `nodes()`, `relationships()` |
| `shortestPath()` / `allShortestPaths()` | Supported | Also the GQL forms `ANY SHORTEST`, `ALL SHORTEST` and `SHORTEST k` |
| List / pattern comprehensions | Supported | `[x IN l WHERE p \| e]`, `[(n)-[:T]->(m) \| m.x]` |
| `reduce()`, `any/all/none/single` | Supported | |
| Map projections `n { .a, .b, k: expr }` | Supported | |
| `CASE` (simple and searched) | Supported | Lazy evaluation |
| Temporal types | Supported | `date`, `datetime`, `localdatetime`, `time`, `localtime`, `duration` + `.truncate`, `.between`, arithmetic |
| Spatial `point()` | Supported | Cartesian and WGS-84, `point.distance`, `point.withinBBox` |
| Quantified relationships `-[:T]->{1,2}`, `-[:T]->+` | Supported | The same as `*1..2` and `*1..` |
| Quantified path patterns | Partial | Only `(()-[:T]->()){1,2}`: one relationship between anonymous nodes, with no `WHERE`. A pattern that names its nodes, has two relationships or a `WHERE` inside is a parse error that says how to rewrite it |

### Known divergences from Neo4j

Where PlexariDB differs today, on purpose or as a known gap:

- **Result encoding.** Over SQL, everything is JSONB. Temporal values come back as component maps (`{"day": 10, "year": 2026, "month": 6}`), not ISO-8601 strings. Use `toString()` when you need string form.
- **Quantified path patterns** are accepted only in the one-relationship form above.
- **Administration commands** other than those in the table above and `TERMINATE TRANSACTIONS` are not accepted.

[Known issues](/reference/known-issues/) lists others, with a workaround where one exists.

If migrating from Neo4j, start with the [migration guide](/getting-started/neo4j-migration/).

## Next steps

- [Querying](/cypher/querying/) — MATCH, WHERE, paths, TRAIL semantics, aggregation
- [Writing Data](/cypher/writing/) — CREATE, MERGE, SET, DELETE, label semantics
- [Functions](/cypher/functions/) — scalar, list, string, temporal, APOC surface
- [Graph data model](/concepts/graph-model/) — how nodes and edges are stored
