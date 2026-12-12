---
title: "Code intelligence"
description: "Find the callers of a function across your symbol tables, filtered by live repository metadata and embedding similarity, in one query."
sidebar:
  order: 3
---

**The problem.** A code-intelligence platform answers questions on three axes at once:
the call graph, semantic similarity, and repository metadata (owner, license, archived
or not). Kept in a graph database, a vector store and Postgres, each is fed by its own
pipeline and lags by its own amount, and every "callers of X that look like Y in live
repositories" question stitches the three.

**This page** keeps the symbol index, the call table and the repository metadata in
Postgres, registers the symbols and calls as a graph in
[topology mode](/concepts/topology-mode/), and answers that question in one Cypher
statement under one snapshot.

## Your tables

```sql
CREATE TABLE public.repos (
    id         bigint PRIMARY KEY,
    name       text NOT NULL,
    owner_team text NOT NULL,
    archived   boolean NOT NULL DEFAULT false
);
CREATE TABLE public.symbols (
    id        bigint PRIMARY KEY,
    name      text NOT NULL,
    location  text NOT NULL,                 -- where it is defined
    repo_id   bigint NOT NULL REFERENCES public.repos (id),
    embedding real[]                          -- semantic embedding of the symbol
);
CREATE TABLE public.symbol_calls (          -- who calls whom
    caller_id bigint NOT NULL REFERENCES public.symbols (id),
    callee_id bigint NOT NULL REFERENCES public.symbols (id),
    call_site text,                         -- e.g. 'src/auth.py:91'
    PRIMARY KEY (caller_id, callee_id)
);

INSERT INTO public.repos VALUES
    (1, 'monorepo-core',     'platform', false),
    (2, 'monorepo-payments', 'payments', false),
    (3, 'legacy',            'platform', true);
INSERT INTO public.symbols VALUES
    (1, 'verify_token',     'src/auth.py:42',     1, ARRAY[0.9, 0.1, 0.0, 0.0]),
    (2, 'check_signature',  'src/auth.py:88',     1, ARRAY[0.85, 0.15, 0.0, 0.0]),
    (3, 'authorize_charge', 'src/payments.py:12', 2, ARRAY[0.88, 0.12, 0.0, 0.0]),
    (4, 'legacy_login',     'src/old.py:5',       3, ARRAY[0.87, 0.13, 0.0, 0.0]),
    (5, 'render_invoice',   'src/render.py:200',  2, ARRAY[0.0, 0.0, 1.0, 0.0]),
    (6, 'refund_charge',    'src/payments.py:80', 2, ARRAY[0.86, 0.14, 0.0, 0.0]);
INSERT INTO public.symbol_calls VALUES
    (2, 1, 'src/auth.py:91'),
    (3, 1, 'src/payments.py:18'),
    (4, 1, 'src/old.py:9'),
    (5, 3, 'src/render.py:210'),
    (6, 3, 'src/payments.py:84');
```

## Register them as a graph

Each symbol becomes a `Symbols` node, and `symbol_calls`, whose rows each connect a
caller to a callee, becomes the `CALLS` relationship. Its `call_site` column stays in
the table (`p_other_columns_stay` says that is understood):

```sql
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.symbols',
       ARRAY['id'], NULL, ARRAY['id', 'name', 'location', 'repo_id', 'embedding']);
SELECT pdb_mapped_graph_add_join_table('default', 'public.symbol_calls',
       ARRAY['caller_id'], 'public.symbols', ARRAY['callee_id'], 'public.symbols',
       'CALLS', p_other_columns_stay => true);
SELECT pdb_graph_store_build();
```

## The query

`verify_token` is being deprecated. Every caller within three hops, in a repository
that is not archived, that looks like authentication code (close to the embedding
`[0.9, 0.1, 0.0, 0.0]`):

```sql
SELECT * FROM pdb_cypher('
  MATCH (caller:Symbols)
  WHERE caller.repo_id IN pdb_sql("SELECT id FROM public.repos WHERE NOT archived")
  MATCH (caller)-[:CALLS*1..3]->(:Symbols {name: "verify_token"})
  WHERE cosineSimilarity(caller.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.8
  RETURN DISTINCT caller.name AS caller, caller.location AS location
  ORDER BY caller
');
-- {"caller": "authorize_charge", "location": "src/payments.py:12"}
-- {"caller": "check_signature", "location": "src/auth.py:88"}
-- {"caller": "refund_charge", "location": "src/payments.py:80"}
```

`legacy_login` calls `verify_token` but lives in an archived repository;
`render_invoice` reaches it in two hops but does not look like authentication code.

## What is live, and what waits for a refresh

The repository table is read by `pdb_sql`, and a topology graph reads every symbol's
values from its table, so archiving a repository and re-embedding a symbol reach the
next query with no refresh:

```sql
UPDATE public.repos SET archived = true WHERE id = 2;
UPDATE public.symbols SET embedding = ARRAY[0.0, 1.0, 0.0, 0.0] WHERE id = 2;

SELECT * FROM pdb_cypher('
  MATCH (caller:Symbols)
  WHERE caller.repo_id IN pdb_sql("SELECT id FROM public.repos WHERE NOT archived")
  MATCH (caller)-[:CALLS*1..3]->(:Symbols {name: "verify_token"})
  WHERE cosineSimilarity(caller.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.8
  RETURN count(DISTINCT caller) AS callers
');
-- {"callers": 0}
```

`authorize_charge` and `refund_charge` are in the repository just archived, and
`check_signature` no longer looks like authentication code.

A **new symbol or a new call** reaches the graph at the next
`pdb_mapped_graph_refresh('default')`, or through the automatic mode in
[Freshness](/operations/freshness/). The reason: the graph holds who calls whom and
reads everything else from the tables. A refresh applies every change committed before
it started, so a file's symbols and calls, written in one transaction, arrive together.

Within one statement, the walk, the values and the repository table come from one
snapshot; [Snapshot consistency](/concepts/snapshot-consistency/) explains the
guarantee.

## Adopting it

Your symbol index stays where it is, and the indexer keeps writing it.

- Row security on your tables applies to the graph as it does to the tables.
- Cypher can set a node's properties and create or delete its row.
- `MERGE` and relationship writes are refused.

The [topology mode page](/concepts/topology-mode/) lists its limits.
