---
title: Querying with Cypher
description: Pattern matching, filtering, variable-length paths, TRAIL semantics, aggregation, and query pipelines in PlexariDB Cypher.
---

This page covers the read side of Cypher in PlexariDB. Every example runs on each test run of the docs, in order, and the results shown as comments are checked. All queries run through `pdb_cypher()` — see the [overview](/cypher/overview/) for the SQL calling convention; the Cypher text is identical over [Bolt](/protocols/bolt/).

## Sample data

The examples below assume this graph, five people and a company. Run it once in an empty database:

```sql
SELECT * FROM pdb_cypher('
  CREATE (:Person {id: 1, name: "Alice", age: 34, role: "engineer", email: "alice@example.com"}),
         (:Person {id: 2, name: "Bob",   age: 29, role: "designer"}),
         (:Person {id: 3, name: "Carol", age: 41, role: "manager", email: "carol@example.com"}),
         (:Person {id: 4, name: "Dave",  age: 25, role: "engineer"}),
         (:Person {id: 5, name: "Eve",   age: 38, role: "architect"}),
         (:Company {name: "Acme"})');

SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"})   CREATE (a)-[:KNOWS {since: 2019}]->(b)');
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"}), (c:Person {name: "Carol"}) CREATE (a)-[:KNOWS {since: 2021}]->(c)');
SELECT * FROM pdb_cypher('MATCH (b:Person {name: "Bob"}),   (d:Person {name: "Dave"})  CREATE (b)-[:KNOWS {since: 2022}]->(d)');
SELECT * FROM pdb_cypher('MATCH (c:Person {name: "Carol"}), (d:Person {name: "Dave"})  CREATE (c)-[:KNOWS {since: 2020}]->(d)');
SELECT * FROM pdb_cypher('MATCH (d:Person {name: "Dave"}),  (e:Person {name: "Eve"})   CREATE (d)-[:KNOWS {since: 2023}]->(e)');
SELECT * FROM pdb_cypher('MATCH (c:Person {name: "Carol"}), (p:Person) WHERE p.name IN ["Alice", "Bob"] CREATE (c)-[:MANAGES]->(p)');
SELECT * FROM pdb_cypher('MATCH (p:Person), (co:Company {name: "Acme"}) WHERE p.name IN ["Alice", "Bob"] CREATE (p)-[:WORKS_AT]->(co)');
```

## MATCH

Nodes are `()`, relationships are `-[]->`. Filter inline with labels and property maps:

```cypher
MATCH (p:Person {role: "engineer"}) RETURN p.name AS name ORDER BY name
// {"name": "Alice"}
// {"name": "Dave"}
```

Relationship patterns, in all three directions:

```cypher
// Outgoing
MATCH (a:Person)-[:KNOWS]->(b:Person)
RETURN a.name AS who, b.name AS knows ORDER BY who, knows
// {"who": "Alice", "knows": "Bob"}
// {"who": "Alice", "knows": "Carol"}
// {"who": "Bob",   "knows": "Dave"}
// {"who": "Carol", "knows": "Dave"}
// {"who": "Dave",  "knows": "Eve"}

// Incoming
MATCH (a:Person)<-[:KNOWS]-(b:Person) WHERE a.name = "Dave"
RETURN b.name AS knows_dave ORDER BY knows_dave
// {"knows_dave": "Bob"}
// {"knows_dave": "Carol"}

// Undirected
MATCH (a:Person {name: "Bob"})-[:KNOWS]-(b:Person)
RETURN b.name AS connected ORDER BY connected
// {"connected": "Alice"}
// {"connected": "Dave"}
```

Bind the relationship to a variable to read its type and properties, and use `|` for type alternatives:

```cypher
MATCH (c:Person {name: "Carol"})-[r:KNOWS|MANAGES]->(p:Person)
RETURN type(r) AS rel, p.name AS name ORDER BY rel, name
// {"rel": "KNOWS",   "name": "Dave"}
// {"rel": "MANAGES", "name": "Alice"}
// {"rel": "MANAGES", "name": "Bob"}
```

Label disjunction on nodes works too: `MATCH (n:Person|Company)` matches both labels.

## WHERE

The full predicate toolbox: comparisons, boolean logic, string operators, regex, list membership, NULL tests.

```cypher
MATCH (a:Person)-[r:KNOWS]->(b:Person) WHERE r.since >= 2021
RETURN a.name AS who, b.name AS met, r.since AS since ORDER BY since
// {"met": "Carol", "who": "Alice", "since": 2021}
// {"met": "Dave",  "who": "Bob",   "since": 2022}
// {"met": "Eve",   "who": "Dave",  "since": 2023}
```

```cypher
MATCH (p:Person) WHERE p.name STARTS WITH "A" OR p.name CONTAINS "v"
RETURN p.name AS name ORDER BY name
// {"name": "Alice"}
// {"name": "Dave"}
// {"name": "Eve"}

MATCH (p:Person) WHERE p.name =~ "[AB].*"
RETURN p.name AS name ORDER BY name
// {"name": "Alice"}
// {"name": "Bob"}

MATCH (p:Person) WHERE p.role IN ["engineer", "architect"] AND p.age < 35
RETURN p.name AS name ORDER BY name
// {"name": "Alice"}
// {"name": "Dave"}

MATCH (p:Person) WHERE p.email IS NOT NULL
RETURN p.name AS name ORDER BY name
// {"name": "Alice"}
// {"name": "Carol"}
```

Missing properties evaluate to `null` (they don't error), so `IS NOT NULL` is the idiomatic existence check.

### Pattern predicates: EXISTS and COUNT

`EXISTS { ... }` tests whether a pattern matches; `COUNT { ... }` counts matches. Both work as expressions:

```cypher
MATCH (p:Person) WHERE EXISTS { (p)-[:MANAGES]->() }
RETURN p.name AS manager
// {"manager": "Carol"}

MATCH (p:Person) WHERE NOT EXISTS { (p)<-[:MANAGES]-() }
RETURN p.name AS unmanaged ORDER BY unmanaged
// {"unmanaged": "Carol"}
// {"unmanaged": "Dave"}
// {"unmanaged": "Eve"}

MATCH (p:Person)
RETURN p.name AS name, COUNT { (p)-[:KNOWS]->() } AS knows_count ORDER BY name
// {"name": "Alice", "knows_count": 2}
// {"name": "Bob",   "knows_count": 1}
// {"name": "Carol", "knows_count": 1}
// {"name": "Dave",  "knows_count": 1}
// {"name": "Eve",   "knows_count": 0}
```

## OPTIONAL MATCH

Keeps the row and binds `null` when the pattern doesn't match — Cypher's left outer join:

```cypher
MATCH (p:Person)
OPTIONAL MATCH (p)-[:WORKS_AT]->(c:Company)
RETURN p.name AS name, c.name AS employer ORDER BY name
// {"name": "Alice", "employer": "Acme"}
// {"name": "Bob",   "employer": "Acme"}
// {"name": "Carol", "employer": null}
// {"name": "Dave",  "employer": null}
// {"name": "Eve",   "employer": null}
```

## Variable-length paths

`*min..max` expands a relationship over a hop range. Bounds are optional: `*` means any depth up to `plexaridb.cypher_max_expansion_depth` (default 50).

```cypher
// 1 to 2 hops out
MATCH (a:Person {name: "Alice"})-[:KNOWS*1..2]->(p:Person)
RETURN DISTINCT p.name AS reachable ORDER BY reachable
// {"reachable": "Bob"}
// {"reachable": "Carol"}
// {"reachable": "Dave"}

// Any depth
MATCH (a:Person {name: "Alice"})-[:KNOWS*]->(p:Person)
RETURN DISTINCT p.name AS reachable ORDER BY reachable
// {"reachable": "Bob"}
// {"reachable": "Carol"}
// {"reachable": "Dave"}
// {"reachable": "Eve"}

// Exactly 2 hops: one row per path, so Dave appears twice
// (Alice->Bob->Dave and Alice->Carol->Dave)
MATCH (a:Person {name: "Alice"})-[:KNOWS*2..2]->(p:Person)
RETURN p.name AS fof
// {"fof": "Dave"}
// {"fof": "Dave"}
```

Use `DISTINCT` when you want reachable nodes rather than paths.

## Named paths

Bind the whole path with `p = ...`, then take it apart with `length()` (relationship count), `nodes()`, and `relationships()`:

```cypher
MATCH p = (a:Person {name: "Alice"})-[:KNOWS*3..3]->(e)
RETURN [n IN nodes(p) | n.name] AS route ORDER BY route
// {"route": ["Alice", "Bob",   "Dave", "Eve"]}
// {"route": ["Alice", "Carol", "Dave", "Eve"]}
```

```cypher
MATCH p = (a:Person {name: "Alice"})-[r:KNOWS]->(b)
RETURN length(p) AS len, [x IN relationships(p) | x.since] AS years ORDER BY years
// {"len": 1, "years": [2019]}
// {"len": 1, "years": [2021]}
```

### Shortest paths

```cypher
MATCH p = shortestPath((a:Person {name: "Alice"})-[:KNOWS*]->(e:Person {name: "Eve"}))
RETURN length(p) AS hops, [n IN nodes(p) | n.name] AS route
// {"hops": 3, "route": ["Alice", "Bob", "Dave", "Eve"]}
```

Two 3-hop paths tie here, and `shortestPath()` returns one of them. `allShortestPaths()` returns every tied path:

```cypher
MATCH p = allShortestPaths((a:Person {name: "Alice"})-[:KNOWS*]->(e:Person {name: "Eve"}))
RETURN [n IN nodes(p) | n.name] AS route ORDER BY route
// {"route": ["Alice", "Bob", "Dave", "Eve"]}
// {"route": ["Alice", "Carol", "Dave", "Eve"]}
```

The GQL forms do the same: `MATCH ANY SHORTEST p = ...` returns one path, `ALL SHORTEST` every tied path, and `SHORTEST 2` up to two.

## TRAIL semantics (relationship uniqueness)

PlexariDB matches paths under **TRAIL** semantics, the same rule Neo4j applies: within one matched path, **each relationship is used at most once; nodes may repeat**. This is enforced across the whole pattern — fixed-length segments, var-length segments, and named paths share one uniqueness scope.

A graph with two parallel edges makes the rule visible:

```sql
SELECT * FROM pdb_cypher('
  CREATE (h:Hub {name: "hub"}), (s:Spoke {name: "spoke"}),
         (h)-[:LINK {id: 1}]->(s), (h)-[:LINK {id: 2}]->(s)');
```

Nodes may repeat — a 2-hop undirected trail walks out on one edge and back on the other, revisiting `hub`:

```cypher
MATCH p = (h:Hub)-[:LINK*2..2]-(n)
RETURN [x IN relationships(p) | x.id] AS edge_ids ORDER BY edge_ids
// {"edge_ids": [1, 2]}
// {"edge_ids": [2, 1]}
```

Relationships may not — a 3-hop trail would have to reuse one of the two edges, so it yields nothing:

```cypher
MATCH (h:Hub)-[:LINK*3..3]-(n) RETURN count(*) AS trails
// {"trails": 0}
```

Uniqueness spans pattern elements: a relationship bound in a fixed segment is excluded from a sibling var-length segment in the same `MATCH`, so each row's variable-length step is forced onto the other edge:

```cypher
MATCH (h:Hub)-[r:LINK]->(:Spoke)-[:LINK*1..1]-(n)
RETURN r.id AS first_edge, n.name AS landed_on ORDER BY first_edge
// {"first_edge": 1, "landed_on": "hub"}
// {"first_edge": 2, "landed_on": "hub"}
```

Row counts for these shapes are pinned against Neo4j 5 in the regression suite, including the openCypher TCK cases where every valid trail revisits a node. The same row counts hold whether or not the path variable is captured — the first example returns two rows with or without `p =`.

## ORDER BY, SKIP, LIMIT

Applied after projection, in that order. You can sort by any expression, not just returned columns:

```cypher
MATCH (p:Person)
RETURN p.name AS name, p.age AS age ORDER BY age DESC LIMIT 2
// {"age": 41, "name": "Carol"}
// {"age": 38, "name": "Eve"}

MATCH (p:Person)
RETURN p.name AS name ORDER BY p.age DESC SKIP 1 LIMIT 2
// {"name": "Eve"}
// {"name": "Alice"}
```

`ORDER BY ... LIMIT` is plan-aware: the engine pushes top-k sorting and limits into the scan where possible (check with `pdb_cypher_explain()`).

## Aggregation

Aggregates work in `RETURN` and `WITH`. Non-aggregated expressions form the implicit grouping key — there is no `GROUP BY`:

```cypher
MATCH (p:Person)-[:KNOWS]->(f:Person)
RETURN p.name AS name, count(f) AS direct_contacts
ORDER BY direct_contacts DESC, name
// {"name": "Alice", "direct_contacts": 2}
// {"name": "Bob",   "direct_contacts": 1}
// {"name": "Carol", "direct_contacts": 1}
// {"name": "Dave",  "direct_contacts": 1}
```

```cypher
MATCH (p:Person)-[:KNOWS]->(f:Person)
RETURN p.name AS name, collect(f.name) AS contacts ORDER BY name
// {"name": "Alice", "contacts": ["Bob", "Carol"]}
// {"name": "Bob",   "contacts": ["Dave"]}
// ...

MATCH (p:Person)
RETURN count(*) AS people, avg(p.age) AS avg_age, min(p.age) AS youngest, max(p.age) AS oldest
// {"people": 5, "avg_age": 33.4, "youngest": 25, "oldest": 41}

MATCH (p:Person) RETURN count(DISTINCT p.role) AS distinct_roles
// {"distinct_roles": 4}
```

Available aggregates: `count`, `sum`, `avg`, `min`, `max`, `collect` — all with `DISTINCT`. `collect()` order is not guaranteed; don't depend on element order.

## WITH: query pipelines

`WITH` projects intermediate results into a fresh scope — it's how you filter on aggregates, paginate mid-query, or chain otherwise-independent matches:

```cypher
// Filter on an aggregate (Cypher's HAVING)
MATCH (p:Person)-[:KNOWS]->(f:Person)
WITH p, count(f) AS contacts
WHERE contacts > 1
RETURN p.name AS name, contacts
// {"name": "Alice", "contacts": 2}
```

```cypher
// Top-k then expand: the second MATCH only runs for surviving rows
MATCH (p:Person)
WITH p ORDER BY p.age DESC LIMIT 3
MATCH (p)-[:KNOWS]->(f)
RETURN p.name AS senior, f.name AS knows ORDER BY senior, knows
// {"senior": "Alice", "knows": "Bob"}
// {"senior": "Alice", "knows": "Carol"}
// {"senior": "Carol", "knows": "Dave"}
```

Only variables listed in `WITH` survive into the next stage — everything else goes out of scope.

A statement may not end with `WITH`. As in Neo4j, it ends with a `RETURN`, a `FINISH`
(which runs the statement and returns no row), an update clause, a unit `CALL { }` or a
procedure call without `YIELD`. A statement that ends with `WITH` fails before it runs:

<!-- example: error Query cannot conclude with WITH -->
```cypher
MATCH (p:Person) WITH p.name AS name
// ERROR: SyntaxError: Query cannot conclude with WITH (must be a RETURN clause, …)
```

### UNWIND

`UNWIND` turns a list into rows; combined with parameters it's the standard batch-lookup idiom:

```cypher
UNWIND [1, 2, 3] AS x RETURN x, x * x AS squared
// {"x": 1, "squared": 1}
// {"x": 2, "squared": 4}
// {"x": 3, "squared": 9}
```

```sql
SELECT * FROM pdb_cypher(
  'UNWIND $names AS name MATCH (p:Person {name: name}) RETURN p.name AS name, p.age AS age ORDER BY name',
  '{"names": ["Alice", "Eve"]}'::jsonb);
-- {"age": 34, "name": "Alice"}
-- {"age": 38, "name": "Eve"}
```

## Next steps

- [Writing Data](/cypher/writing/) — CREATE, MERGE, SET, DELETE
- [Functions](/cypher/functions/) — everything callable in expressions
- [Social network tutorial](/tutorials/social-network/) — these patterns on a bigger graph
