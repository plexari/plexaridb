---
title: "AI agent memory"
description: "Recall an agent's memories by similarity and derivation, filtered by a tenant ACL, in one query."
sidebar:
  order: 1
---

**The problem.** An agent's memory is text with an embedding (for recall by
similarity), links between memories (one derived from another), and a tenant (who may
see it). Split across a vector store, a graph database and an application ACL table,
every recall crosses all three, and the ACL check usually runs last: the ranking has
already looked at memories the user may not see, and a revoke that lands between the
steps reaches one store and not the others.

**This page** keeps memories and the ACL in Postgres tables, registers the memories as
a graph in [topology mode](/concepts/topology-mode/), and recalls them in one Cypher
statement that walks derivations, scores similarity and applies the ACL, under one
snapshot.

## Your tables

```sql
CREATE TABLE public.memories (
    id              bigint PRIMARY KEY,
    text            text NOT NULL,
    embedding       real[],                  -- 4 numbers for the example; 384-1536 in practice
    tenant          text NOT NULL,
    derived_from_id bigint REFERENCES public.memories (id)
);
CREATE TABLE public.memory_acl (            -- which tenant may see which memory
    tenant    text NOT NULL,
    memory_id bigint NOT NULL REFERENCES public.memories (id),
    PRIMARY KEY (tenant, memory_id)
);

INSERT INTO public.memories VALUES
    (1, 'user prefers dark mode',          ARRAY[0.9, 0.1, 0.0, 0.0],  'T1', NULL),
    (2, 'user dislikes notifications',     ARRAY[0.8, 0.2, 0.0, 0.0],  'T1', 1),
    (3, 'user works in marketing',         ARRAY[0.0, 0.0, 1.0, 0.0],  'T1', NULL),
    (4, 'competitor product roadmap leak', ARRAY[0.95, 0.05, 0.0, 0.0], 'T2', NULL),
    (5, 'user wants a quieter inbox',      ARRAY[0.85, 0.15, 0.0, 0.0], 'T1', 4);
INSERT INTO public.memory_acl VALUES
    ('T1', 1), ('T1', 2), ('T1', 3), ('T1', 5),
    ('T2', 4);
```

Memory 5 belongs to T1 but was derived from memory 4, which only T2 may see.

## Register the memories as a graph

`derived_from_id` is a foreign key from the table to itself, so it becomes the
`DERIVED_FROM` relationship:

```sql
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.memories',
       ARRAY['id'], NULL, ARRAY['id', 'text', 'embedding', 'tenant']);
SELECT pdb_mapped_graph_add_relation('default', 'public.memories',
       ARRAY['derived_from_id'], 'public.memories', 'DERIVED_FROM');
SELECT pdb_graph_store_build();
```

The arguments of `pdb_mapped_graph_create_topology` are the graph, the table, its key
columns, the label (`NULL` names it after the table: `Memories`), and the columns a
query can read. `pdb_graph_store_build()` builds the graph store now, rather than
waiting for the janitor.

The embedding here is a `real[]` column. A pgvector `vector` column works the same way:
a registered graph reads it as a list of floats.

## The query

T1 asks what the agent knows that is close to the query embedding
`[0.9, 0.1, 0.0, 0.0]`: memories T1 may see, and the memories they were derived from,
within two steps, that T1 may also see. `*0..2` takes the memory itself and up to two
derivation steps back, and the ACL is applied to both ends, `m` and `source`:

```sql
SELECT * FROM pdb_cypher('
  MATCH (m:Memories)
  WHERE m.id IN pdb_sql("SELECT memory_id FROM public.memory_acl WHERE tenant = ''T1''")
  MATCH (source:Memories)
  WHERE source.id IN pdb_sql("SELECT memory_id FROM public.memory_acl WHERE tenant = ''T1''")
  MATCH (m)-[:DERIVED_FROM*0..2]->(source)
  WHERE cosineSimilarity(source.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.5
  RETURN DISTINCT source.text AS text
  ORDER BY text
');
-- {"text": "user dislikes notifications"}
-- {"text": "user prefers dark mode"}
-- {"text": "user wants a quieter inbox"}
```

Memory 4 is the closest match of all, and memory 5 leads to it, but T1 may not see it,
so neither the walk nor the ranking reaches it: the ACL filters the nodes the walk
starts from and the nodes it reaches, inside the statement, rather than after it.

## A revoke reaches the next query

The ACL is an ordinary table that `pdb_sql` reads under the statement's snapshot, and a
topology graph reads every value from its table, so a revoke and an edited memory take
effect at once, with no refresh:

```sql
DELETE FROM public.memory_acl WHERE tenant = 'T1' AND memory_id = 2;
UPDATE public.memories SET text = 'user prefers a dark theme' WHERE id = 1;

SELECT * FROM pdb_cypher('
  MATCH (m:Memories)
  WHERE m.id IN pdb_sql("SELECT memory_id FROM public.memory_acl WHERE tenant = ''T1''")
  MATCH (source:Memories)
  WHERE source.id IN pdb_sql("SELECT memory_id FROM public.memory_acl WHERE tenant = ''T1''")
  MATCH (m)-[:DERIVED_FROM*0..2]->(source)
  WHERE cosineSimilarity(source.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.5
  RETURN DISTINCT source.text AS text
  ORDER BY text
');
-- {"text": "user prefers a dark theme"}
-- {"text": "user wants a quieter inbox"}
```

Within one statement, the walk, the values and the ACL come from one snapshot, so a
revoke that commits while the query runs is seen by all of it or none of it. The
runnable demo `examples/single_snapshot_acl_demo.sh` in the repository races a revoke
against an open reader and checks exactly that; [Snapshot
consistency](/concepts/snapshot-consistency/) explains the guarantee.

A **new memory or a new derivation link** written to the table with SQL reaches the
graph at the next `pdb_mapped_graph_refresh('default')`, or through the automatic
mode in [Freshness](/operations/freshness/). The reason: the graph holds which memory
derives from which, and reads everything else from the table.

## Writing memories through Cypher

The agent can also write its memories in Cypher. On a topology graph, `CREATE`, `SET`
and `DELETE` write the row in `public.memories`, in the agent's transaction. The graph
follows in the same transaction, with no refresh:

```sql
SELECT * FROM pdb_cypher('
  CREATE (m:Memories {id: 6, text: ''user mutes Slack after 6pm'',
                      embedding: [0.85, 0.15, 0.0, 0.0], tenant: ''T1''})
  RETURN m.text AS text
');
-- {"text": "user mutes Slack after 6pm"}
```

The row is in the table at once: `SELECT text FROM public.memories WHERE id = 6`
returns it, and a rollback would have removed both.

What the `CREATE` can and cannot set:

- **The map's keys are the columns the registration listed.**
- **`derived_from_id` is not one.** The graph holds it as the `DERIVED_FROM`
  relationship, and Cypher does not write relationships here. Set it in the table with
  SQL; the link reaches the graph at the next refresh.
- **The ACL is separate.** The new memory needs its row in `public.memory_acl` before a
  recall for T1 returns it.

## Adopting it

Your memory table stays where it is, and the agent keeps writing it, in SQL or in
Cypher. Registration adds the graph beside it.

- Row security on the table applies to the graph as it does to the table.
- Cypher writes to a table under row security are refused.

The [topology mode page](/concepts/topology-mode/) lists the limits.
