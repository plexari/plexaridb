---
title: Full-Text Search
description: Full-text search over chosen node and edge properties with PostgreSQL's tsvector and ts_rank, a GIN index for node searches, and keyword discovery of the graph schema with pdb_semantic_search.
sidebar:
  order: 3
---

PlexariDB's full-text search is PostgreSQL's full-text search — the
same `tsvector` / `tsquery` / `ts_rank` machinery, pointed at graph
node and edge properties. No external search engine, no sync pipeline,
and results read the same MVCC snapshot as the graph traversal that
consumes them.

These functions ship in the base extension; no module loading required.
The examples run on the three documents from [Vector search](/hybrid/vector-search/#storing-embeddings).
<!-- examples: after hybrid/vector-search.md -->

## pdb_fulltext_search_nodes

<!-- example: signature -->
```sql
pdb_fulltext_search_nodes(
    property_names TEXT[],
    query_text     TEXT,
    search_config  TEXT DEFAULT 'english'
) RETURNS TABLE(node_id BIGINT, node_type TEXT, properties JSONB, rank REAL)
```

Searches the listed JSONB properties of every node, concatenated into
one document per node. Matching uses `@@ plainto_tsquery(search_config,
query_text)` — stemming, stop words, and AND-of-terms semantics — and
results come back ranked by `ts_rank`, highest first.

Search the `body` property:

```sql
SELECT node_id, node_type, rank
FROM pdb_fulltext_search_nodes(ARRAY['body'], 'neural networks');
```

```text
 node_id | node_type |    rank
---------+-----------+------------
  953001 | Doc       | 0.09910322
  953003 | Doc       | 0.09524299
```

Both rows match: the query needs every word, not the phrase, and "Neural scoring of
transaction networks" holds both. Several properties form one document:

```sql
SELECT node_id, properties->>'name' AS name, rank
FROM pdb_fulltext_search_nodes(ARRAY['name','body'], 'graph storage');
```

```text
 node_id |     name      |    rank
---------+---------------+------------
  953002 | Graph Storage | 0.14571923
```

`search_config` is any installed text search configuration
(`SELECT cfgname FROM pg_ts_config`), e.g. `'simple'` to disable
stemming/stop words or `'german'` for language-specific rules.

## pdb_fulltext_search_edges

<!-- example: signature -->
```sql
pdb_fulltext_search_edges(
    property_names TEXT[],
    query_text     TEXT,
    search_config  TEXT DEFAULT 'english'
) RETURNS TABLE(edge_id BIGINT, from_node BIGINT, to_node BIGINT,
                edge_type TEXT, properties JSONB, rank REAL)
```

The same search over edge properties, for relationships that carry text (notes,
reasons for a change):

```sql
SELECT edge_id, edge_type, rank
FROM pdb_fulltext_search_edges(ARRAY['note'], 'neural scoring');
```

```text
 edge_id | edge_type |    rank
---------+-----------+------------
       1 | CITES     | 0.09910322
```

The returned `from_node` / `to_node` join directly against `pdb_nodes`
or feed a Cypher anchor.

## Indexing

Without an index, both search functions build their `to_tsvector`
expression inline, so every call is a sequential scan. That is fine up to
tens of thousands of nodes, not beyond.

`pdb_fulltext_create_index` registers a node index:

- It stores each node's document (the same `to_tsvector` over the listed
  properties) in `pdb_node_fulltext`.
- It builds a GIN over those documents, under the name you give.
- Nothing is built on `pdb_nodes` itself.
- Each document follows its node on insert, update and delete.

```sql
SELECT pdb_fulltext_create_index('nodes', 'doc_ft_idx', ARRAY['name','body']);

SELECT index_name, table_name FROM pdb_fulltext_list_indexes();
```

```text
 index_name |    table_name
------------+-------------------
 doc_ft_idx | pdb_node_fulltext
```

```sql
SELECT pdb_fulltext_drop_index('doc_ft_idx');
```

A search uses the index when it asks for the same properties, in the
same order (`ARRAY['name','body']` above), under the same text search
configuration. `pdb_fulltext_create_index` always registers `'english'`,
so it serves searches that use the default `search_config`. Any other
search runs unindexed, with the same results.

Edge properties cannot be indexed: the edge payload is served by the
graph store, so `pdb_fulltext_create_index('edges', ...)` is refused and
`pdb_fulltext_search_edges` always scans.

A bulk load run with `plexaridb.skip_count_store = on` (a superuser's
setting) skips the documents along with the count store;
`pdb_count_store_rebuild()` writes them.

## Composing with Cypher

Full-text (FTS) results push down into a Cypher pattern through `pdb_sql` in a
`WHERE id(n) IN ...` predicate. The cleanest form passes the SQL text
as a parameter, which avoids a second level of quote escaping.

The example first adds an author, then finds the authors of documents that match the text:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (d:Doc {name: "Neural Nets Intro"}) CREATE (:Author {name: "Ada"})-[:AUTHORED]->(d)');

SELECT * FROM pdb_cypher(
  'MATCH (a:Author)-[:AUTHORED]->(d:Doc)
   WHERE id(d) IN pdb_sql($fts)
   RETURN a.name AS author, d.name AS doc',
  jsonb_build_object('fts',
    'SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY[''body''], ''neural networks'')')
);
-- {"author": "Ada", "doc": "Neural Nets Intro"}
```

One statement, one plan, one snapshot: the FTS match and the graph walk
cannot disagree about which rows exist. See
[snapshot consistency](/concepts/snapshot-consistency/) for the
pushdown rules, and [hybrid search](/hybrid/hybrid-search/) for fusing
text relevance with vector and graph signals instead of hard-filtering.

## pdb_semantic_search — schema discovery, not document search

<!-- example: signature -->
```sql
pdb_semantic_search(p_query TEXT)
RETURNS TABLE(match_type TEXT, match_name TEXT, relevance TEXT, description TEXT)
```

Despite the name, this is **not** embedding-based document retrieval
(that's [`pdb_semantic_expand`](/hybrid/vector-search/#semantic-graph-expansion)
on the vector side). `pdb_semantic_search` is keyword search over the
**graph schema**: node labels, edge types, property keys, semantic
annotations, and stored query examples. It exists so that an LLM — or a
developer — can discover which schema elements are relevant to a
natural-language question before writing a Cypher query.

```sql
SELECT * FROM pdb_semantic_search('doc');
```

```text
 match_type | match_name | relevance |        description
------------+------------+-----------+----------------------------
 node_label | Doc        | exact     | Node type with 3 instances
```

- `match_type` — `node_label`, `edge_type`, `property` (as
  `Label.property`), or `example`.
- `relevance` — `exact` (name equals the query), `partial` (substring
  match), or `annotation` (matched via a registered description).
- `description` — the registered semantic annotation if one exists,
  otherwise a generated summary with instance counts.

`pdb_annotate(entity_type, entity_name, description, property_name)` attaches a
description to a label, a relationship type or a property, and `pdb_semantic_search`
then matches on its words too:

```sql
SELECT pdb_annotate('node_label', 'Doc', 'A published document with a name and a body');
SELECT * FROM pdb_semantic_search('published');
--  node_label | Doc | annotation | A published document with a name and a body
```

`pdb_get_annotations()` lists them and `pdb_remove_annotation()` removes one.

A typical agent loop: `pdb_semantic_search('person')`
→ discover `Person`, `KNOWS`, `Person.name` → generate Cypher → run via
[`pdb_cypher`](/cypher/overview/).

## Choosing a function

| Function | Use when |
|----------|----------|
| `pdb_fulltext_search_nodes` | Ranked text search over node properties |
| `pdb_fulltext_search_edges` | Ranked text search over edge properties |
| `pdb_fulltext_create_index` / `_drop_index` / `_list_indexes` | GIN index lifecycle for the above |
| `pdb_semantic_search` | Keyword discovery of schema elements (LLM tooling) |
| [`pdb_hybrid_search`](/hybrid/hybrid-search/) | Fuse text relevance with vector + graph signals |

## See also

- [Hybrid search](/hybrid/hybrid-search/) — RRF fusion where text is
  one of three signals
- [Vector search](/hybrid/vector-search/) — embedding-based retrieval,
  including `pdb_semantic_expand`
- [Snapshot consistency](/concepts/snapshot-consistency/) — `pdb_sql`
  composition rules
- [Cypher overview](/cypher/overview/) — running Cypher over discovered
  schema
