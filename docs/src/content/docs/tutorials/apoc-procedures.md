---
title: "Tutorial: APOC Procedures"
description: Use the built-in APOC-compatible library for collections, text, maps, type introspection, path expansion, and conditional execution.
---

PlexariDB ships a built-in subset of Neo4j's APOC library. Every function is callable two ways:

- **From SQL**: `apoc_<namespace>_<function>(...)` — e.g. `apoc_coll_union(...)`
- **From Cypher**: `apoc.<namespace>.<function>(...)` as a function, or `CALL apoc.<ns>.<fn>(...) YIELD ...` for table-returning procedures

Names match in any case from Cypher: `apoc.path.subgraphNodes` and `apoc.path.subgraphnodes` are one procedure. `SHOW FUNCTIONS` and `SHOW PROCEDURES` list every APOC name this install has.

## Collection Operations

Set operations on JSONB arrays:

```sql
SELECT apoc_coll_union('[1, 2, 3]'::jsonb, '[3, 4, 5]'::jsonb)        AS union,
       apoc_coll_intersection('[1, 2, 3]'::jsonb, '[2, 3, 4]'::jsonb) AS intersection,
       apoc_coll_subtract('[1, 2, 3]'::jsonb, '[2, 3]'::jsonb)        AS subtract,
       apoc_coll_contains('[1, 2, 3]'::jsonb, '2'::jsonb)             AS contains;
```

```
      union      | intersection | subtract | contains
-----------------+--------------+----------+----------
 [1, 2, 3, 4, 5] | [2, 3]       | [1]      | t
(1 row)
```

Aggregation, dedup, ordering:

```sql
SELECT apoc_coll_sum('[1, 2, 3, 4]'::jsonb)          AS sum,
       apoc_coll_min('[3, 1, 4, 1, 5]'::jsonb)       AS min,
       apoc_coll_max('[3, 1, 4, 1, 5]'::jsonb)       AS max,
       apoc_coll_toset('[1, 2, 2, 3, 3, 3]'::jsonb)  AS toset,
       apoc_coll_reverse('[1, 2, 3]'::jsonb)         AS reverse;
```

```
 sum | min | max |   toset   |  reverse
-----+-----+-----+-----------+-----------
  10 | 1   | 5   | [1, 2, 3] | [3, 2, 1]
(1 row)
```

```sql
SELECT apoc_coll_sorttext('["cherry", "apple", "banana"]'::jsonb) AS sorted;
-- ["apple", "banana", "cherry"]

SELECT apoc_coll_frequencies('["a","b","a","a"]'::jsonb) AS freq;
-- [{"item": "a", "count": 3}, {"item": "b", "count": 1}]
```

Flatten nested arrays — one level by default, deeper with an explicit depth:

```sql
SELECT apoc_coll_flatten('[[1, 2], [3, [4, 5]]]'::jsonb)    AS one_level,
       apoc_coll_flatten('[[1, 2], [3, [4, 5]]]'::jsonb, 2) AS two_levels;
```

```
     one_level     |   two_levels
-------------------+-----------------
 [1, 2, 3, [4, 5]] | [1, 2, 3, 4, 5]
(1 row)
```

## Text Processing

```sql
SELECT apoc_text_join('["hello", "world"]'::jsonb, ' ')          AS join,
       apoc_text_replace('hello world', 'world', 'PlexariDB')    AS replace;
```

```
    join     |     replace
-------------+-----------------
 hello world | hello PlexariDB
(1 row)
```

`apoc.text.capitalize` uppercases the first letter only and leaves the rest as written, as APOC does; `apoc.text.capitalizeAll` does each word. The SQL functions `apoc_text_capitalize` and `apoc_text_capitalizeall` answer the same (`plexaridb_apoc` compares the two forms).

```sql
SELECT apoc_text_camelcase('hello world test')          AS camel,
       apoc_text_snakecase('helloWorldTest')            AS snake,
       apoc_text_slug('Hello, World & Friends!')        AS slug;
```

```
     camel      |      snake       |         slug
----------------+------------------+----------------------
 helloWorldTest | hello-world-test | Hello-World-Friends-
(1 row)
```

Both functions match Neo4j APOC:

- `apoc_text_snakecase` separates words with dashes, not underscores.
- `apoc_text_slug` preserves case and replaces every run of non-word characters with the delimiter, including a trailing run.

## Map Operations

```sql
SELECT apoc_map_merge('{"a": 1}'::jsonb, '{"a": 2, "b": 3}'::jsonb)                 AS merge,
       apoc_map_removekeys('{"a": 1, "b": 2, "c": 3}'::jsonb, '["a", "c"]'::jsonb)  AS removed,
       apoc_map_setkey('{"a": 1}'::jsonb, 'b', '2'::jsonb)                          AS setkey;
```

```
      merge       | removed  |      setkey
------------------+----------+------------------
 {"a": 2, "b": 3} | {"b": 2} | {"a": 1, "b": 2}
(1 row)
```

Build maps from pairs or parallel lists:

```sql
SELECT apoc_map_frompairs('[["name", "Alice"], ["age", 30]]'::jsonb) AS from_pairs,
       apoc_map_fromlists('["a", "b", "c"]'::jsonb, '[1, 2, 3]'::jsonb) AS zipped;
```

```
          from_pairs          |          zipped
------------------------------+--------------------------
 {"age": 30, "name": "Alice"} | {"a": 1, "b": 2, "c": 3}
(1 row)
```

## Type Introspection

```sql
SELECT apoc_meta_type('"hello"'::jsonb)  AS s,
       apoc_meta_type('42'::jsonb)       AS i,
       apoc_meta_type('3.14'::jsonb)     AS f,
       apoc_meta_type('true'::jsonb)     AS b,
       apoc_meta_type('null'::jsonb)     AS n,
       apoc_meta_type('[1, 2]'::jsonb)   AS l,
       apoc_meta_type('{"a": 1}'::jsonb) AS m;
```

```
   s    |    i    |   f   |    b    |  n   |  l   |  m
--------+---------+-------+---------+------+------+-----
 STRING | INTEGER | FLOAT | BOOLEAN | NULL | LIST | MAP
(1 row)
```

## Graph Path Expansion

These procedures need a graph. Create a small one:

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (959001, 'TutApocPerson',  ARRAY['TutApocPerson'],  '{"name": "Alice"}'),
  (959002, 'TutApocPerson',  ARRAY['TutApocPerson'],  '{"name": "Bob"}'),
  (959003, 'TutApocPerson',  ARRAY['TutApocPerson'],  '{"name": "Charlie"}'),
  (959004, 'TutApocCompany', ARRAY['TutApocCompany'], '{"name": "ACME"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (959501, 959001, 959002, 'TUTAPOC_KNOWS'),
  (959502, 959002, 959003, 'TUTAPOC_KNOWS'),
  (959503, 959001, 959004, 'TUTAPOC_WORKS_AT');
```

Expand from Alice, any relationship, 1-2 hops:

```sql
SELECT node_id FROM apoc_path_expand(959001, '', '', 1, 2) ORDER BY node_id;
```

```
 node_id
---------
  959002
  959003
  959004
(3 rows)
```

Restrict to one relationship type. With no prefix the expansion follows relationships both ways; `'>TUTAPOC_KNOWS'` follows them outgoing only and `'<TUTAPOC_KNOWS'` incoming only:

```sql
SELECT node_id FROM apoc_path_expand(959001, 'TUTAPOC_KNOWS', '', 1, 2) ORDER BY node_id;
```

```
 node_id
---------
  959002
  959003
(2 rows)
```

The config-object variant takes the same options Neo4j style:

```sql
SELECT node_id FROM apoc_path_expandconfig(959001, '{"relationshipFilter": "TUTAPOC_KNOWS", "maxLevel": 2}'::jsonb)
ORDER BY node_id;
```

```
 node_id
---------
  959002
  959003
(2 rows)
```

`subgraphnodes` returns reachable node IDs, and works from Cypher with `CALL ... YIELD`:

```sql
SELECT * FROM pdb_cypher('CALL apoc.path.subgraphnodes(959001, {maxLevel: 2}) YIELD node_id RETURN node_id ORDER BY node_id');
```

```
     pdb_cypher
---------------------
 {"node_id": 959002}
 {"node_id": 959003}
 {"node_id": 959004}
(3 rows)
```

APOC functions also work inline in Cypher expressions:

```sql
SELECT * FROM pdb_cypher('RETURN apoc.text.join(["graph", "db"], "-") AS joined');
```

```
       pdb_cypher
------------------------
 {"joined": "graph-db"}
(1 row)
```

## Conditional Execution

The procedures in this section and the next run SQL text their caller
supplies, so the extension withholds them from PUBLIC: the extension's
owner calls them, or a role the owner grants them to (see the
[multi-tenant guide](https://github.com/plexari/plexaridb/blob/main/docs/security/multi-tenant.md) in the repository, step 2).

`apoc.do.when` runs one of two SQL queries based on a boolean, from SQL or as `CALL apoc.do.when(...) YIELD value` from Cypher:

```sql
SELECT value FROM apoc_do_when(true, 'SELECT 42 AS result', 'SELECT 0 AS result');
```

```
     value
----------------
 {"result": 42}
(1 row)
```

`apoc.do.case` evaluates condition queries in order and executes the query paired with the first one that returns a row:

```sql
SELECT value FROM apoc_do_case(
    '[["SELECT 1 WHERE false", "SELECT ''never'' AS result"],
      ["SELECT 1 WHERE true",  "SELECT ''matched'' AS result"]]'::jsonb,
    'SELECT ''fallback'' AS result');
```

```
         value
-----------------------
 {"result": "matched"}
(1 row)
```

## Batch Processing

`apoc.periodic.iterate` runs an outer query, then processes the rows in batches. Always scope the outer query — never iterate the whole table:

```sql
SELECT * FROM apoc_periodic_iterate(
    'SELECT node_id FROM pdb_nodes WHERE node_id BETWEEN 959001 AND 959004',
    'SELECT 1',
    '{"batchSize": 2}'::jsonb);
```

```
 batches | total | errors | errormessages
---------+-------+--------+---------------
       2 |     4 |      0 | []
(1 row)
```

## Cleanup

```sql
DELETE FROM pdb_edges WHERE edge_type IN ('TUTAPOC_KNOWS', 'TUTAPOC_WORKS_AT');
DELETE FROM pdb_nodes WHERE node_type IN ('TutApocPerson', 'TutApocCompany');
```

```
DELETE 3
DELETE 4
```

## Next Steps

- [Cypher Functions](/cypher/functions/) — the native function library (often no APOC needed)
- [Cypher Querying](/cypher/querying/) — CALL/YIELD syntax
- [Core Function Reference](/reference/core/) — full SQL function catalog
