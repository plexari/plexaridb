---
title: "Use cases"
description: "Workloads that read graph, vector and relational data from your existing tables in one query, under one snapshot."
sidebar:
  order: 0
---
Each page here is a complete, runnable example of one workload: run its blocks in
order in an empty database. Every result a page shows is checked against PlexariDB on
each test run of the docs. They share one pattern:

1. **Your existing tables become a graph.** They are registered in
   [topology mode](/concepts/topology-mode/). Each table becomes a label named after
   it (`public.memories` becomes `Memories`). A foreign key or a table of connections
   becomes a relationship. Every value is read from your table. Nothing is migrated,
   and your application keeps writing the tables. The pages register into
   the `default` graph, where traversals take the graph store's fast paths.
2. **One Cypher statement does the whole retrieval.** It walks the graph, compares
   embeddings with `cosineSimilarity`, and calls ordinary SQL against any other table
   through `pdb_sql(...)`, such as an ACL, a risk table or stock levels.
3. **One snapshot covers all of it.** The walk, the values and every `pdb_sql` table
   are read under the statement's snapshot, so a write that commits while the query
   runs is seen by all of it or by none of it.

   Changes reach a query in two ways. Values and the `pdb_sql` tables are read fresh
   by every statement. A new connection (a new row, a new foreign key value) reaches
   the graph at the next refresh. Each page shows both.

## The pages

- [**AI agent memory**](/use-cases/ai-agent-memory/): recall memories by similarity
  and derivation, with a tenant ACL applied to every memory the walk reaches.
- [**Customer 360 and fraud rings**](/use-cases/customer-360-fraud-ring/): walk shared
  devices from flagged accounts, compare behavior, read the live risk table.
- [**Code intelligence**](/use-cases/code-intelligence/): the callers of a function
  within three hops, in repositories that are not archived, that look like the code
  you are replacing.
- [**Recommendation augmentation**](/use-cases/recommendation-augmentation/): add
  co-purchase structure and live stock and ownership filters to a recommender's
  candidates.

## Why one snapshot

The usual architecture for these workloads keeps the graph, the vectors and the
relational data in separate systems, each copied from the others on its own schedule,
and merges the answers in application code. Each system answers from its own moment,
so a revoke or a sold-out item can be in one answer and not another. PlexariDB runs
inside PostgreSQL, whose transactions already cover every table, so a graph query reads
the same snapshot as the SQL around it. [Snapshot
consistency](/concepts/snapshot-consistency/) explains the mechanism and where it is
tested.

## Runnable demos

Two scripts in the repository's `examples/` directory race a writer session against a
reader, which a single page of examples cannot show, and check the result:

- `examples/single_snapshot_acl_demo.sh`: a revoke that commits while a reader's
  transaction is open does not reach that reader's graph walk or its ACL check.
- `examples/stitched_vs_snapshot_demo.sh`: what a stack with separate graph and vector
  stores gets wrong under a concurrent revoke, after the usual mitigations.
