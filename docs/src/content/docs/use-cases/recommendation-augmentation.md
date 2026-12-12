---
title: "Recommendation augmentation"
description: "Add co-purchase structure and live stock and ownership filters to an existing recommender's candidates, in one query."
sidebar:
  order: 4
---

**The problem.** Your recommender already returns candidates. They ignore structure a
graph would show (what is bought together with what the user already bought), and the
filters that matter at the last moment (in stock in the user's region, not already
owned) are applied against caches that lag the tables behind them: the item that sold
out four seconds ago, or the one the user bought ten seconds ago, still shows.

**This page** keeps the recommender where it is and adds one query. Your user, item and
purchase tables are registered as a graph in [topology mode](/concepts/topology-mode/),
and one Cypher statement takes the model's candidates, keeps those co-purchased with
something the user bought, drops what is out of stock or already owned, and checks
similarity, under one snapshot.

## Your tables

```sql
CREATE TABLE public.users (
    id     bigint PRIMARY KEY,
    region text NOT NULL
);
CREATE TABLE public.items (
    id        bigint PRIMARY KEY,
    title     text NOT NULL,
    brand     text NOT NULL,
    embedding real[]                          -- text/image embedding
);
CREATE TABLE public.purchases (              -- user bought item
    user_id   bigint NOT NULL REFERENCES public.users (id),
    item_id   bigint NOT NULL REFERENCES public.items (id),
    bought_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, item_id)
);
CREATE TABLE public.co_purchased (           -- item bought together with item
    item_a bigint NOT NULL REFERENCES public.items (id),
    item_b bigint NOT NULL REFERENCES public.items (id),
    score  real NOT NULL,
    PRIMARY KEY (item_a, item_b)
);
CREATE TABLE public.regional_stock (         -- kept by the warehouse system
    item_id   bigint NOT NULL REFERENCES public.items (id),
    region    text NOT NULL,
    available boolean NOT NULL,
    PRIMARY KEY (item_id, region)
);

INSERT INTO public.users VALUES (1, 'US-WEST');
INSERT INTO public.items VALUES
    (101, 'Trail Runner v3',   'Acme',   ARRAY[0.9, 0.1, 0.0, 0.0]),
    (102, 'Hydration Vest',    'Acme',   ARRAY[0.85, 0.15, 0.0, 0.0]),
    (103, 'Headlamp 500lm',    'Brillo', ARRAY[0.88, 0.12, 0.0, 0.0]),
    (104, 'Compression Socks', 'Acme',   ARRAY[0.0, 0.0, 1.0, 0.0]),
    (105, 'Energy Bar',        'Acme',   ARRAY[0.87, 0.13, 0.0, 0.0]);
INSERT INTO public.purchases (user_id, item_id) VALUES (1, 101);
INSERT INTO public.co_purchased VALUES
    (101, 102, 0.9), (101, 103, 0.7), (101, 104, 0.4), (101, 105, 0.8);
INSERT INTO public.regional_stock VALUES
    (102, 'US-WEST', true), (103, 'US-WEST', true),
    (104, 'US-WEST', true), (105, 'US-WEST', false);
```

## Register them as a graph

`purchases` and `co_purchased`, whose rows each connect two rows, become the
`PURCHASED` and `CO_PURCHASED_WITH` relationships. Their other columns stay in the
tables:

```sql
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.users',
       ARRAY['id'], NULL, ARRAY['id', 'region']);
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.items',
       ARRAY['id'], NULL, ARRAY['id', 'title', 'brand', 'embedding']);
SELECT pdb_mapped_graph_add_join_table('default', 'public.purchases',
       ARRAY['user_id'], 'public.users', ARRAY['item_id'], 'public.items',
       'PURCHASED', p_other_columns_stay => true);
SELECT pdb_mapped_graph_add_join_table('default', 'public.co_purchased',
       ARRAY['item_a'], 'public.items', ARRAY['item_b'], 'public.items',
       'CO_PURCHASED_WITH', p_other_columns_stay => true);
SELECT pdb_graph_store_build();
```

## The query

The model returned items 102 to 105 for user 1, passed in as the `$candidates`
parameter. Keep those co-purchased with something the user bought, in stock in the
user's region, not already owned, and close to the session's embedding
`[0.9, 0.1, 0.0, 0.0]`:

```sql
SELECT * FROM pdb_cypher('
  MATCH (candidate:Items)
  WHERE candidate.id IN $candidates
    AND candidate.id IN pdb_sql("
    SELECT item_id FROM public.regional_stock
     WHERE region = ''US-WEST'' AND available
       AND item_id NOT IN (SELECT item_id FROM public.purchases WHERE user_id = 1)")
  MATCH (:Users {id: 1})-[:PURCHASED]->(:Items)-[:CO_PURCHASED_WITH]->(candidate)
  WHERE cosineSimilarity(candidate.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.5
  RETURN DISTINCT candidate.title AS title, candidate.brand AS brand
  ORDER BY title
', '{"candidates": [102, 103, 104, 105]}');
-- {"brand": "Brillo", "title": "Headlamp 500lm"}
-- {"brand": "Acme", "title": "Hydration Vest"}
```

The socks are not similar enough, and the energy bar is out of stock in US-WEST.

## What is live, and what waits for a refresh

The stock and purchase filters are SQL that `pdb_sql` runs under the statement's
snapshot, so the headlamp selling out and the user buying the vest reach the next query
at once:

```sql
UPDATE public.regional_stock SET available = false WHERE item_id = 103;
INSERT INTO public.purchases (user_id, item_id) VALUES (1, 102);

SELECT * FROM pdb_cypher('
  MATCH (candidate:Items)
  WHERE candidate.id IN $candidates
    AND candidate.id IN pdb_sql("
    SELECT item_id FROM public.regional_stock
     WHERE region = ''US-WEST'' AND available
       AND item_id NOT IN (SELECT item_id FROM public.purchases WHERE user_id = 1)")
  MATCH (:Users {id: 1})-[:PURCHASED]->(:Items)-[:CO_PURCHASED_WITH]->(candidate)
  WHERE cosineSimilarity(candidate.embedding, [0.9, 0.1, 0.0, 0.0]) > 0.5
  RETURN count(DISTINCT candidate) AS candidates
', '{"candidates": [102, 103, 104, 105]}');
-- {"candidates": 0}
```

The headlamp is out of stock now, and the vest is owned.

The new purchase is excluded by the `purchases` table straight away. The `PURCHASED`
relationship it adds is a different matter: it reaches the graph only at the next
`pdb_mapped_graph_refresh('default')`, or through the automatic mode in
[Freshness](/operations/freshness/). The same holds for a new co-purchase pair. The
graph holds which rows connect, and reads every value from the tables.

Within one statement, all of it comes from one snapshot; [Snapshot
consistency](/concepts/snapshot-consistency/) explains the guarantee.

## Adopting it

The recommender, its tables and the warehouse system stay as they are; the query adds
structure and the last-moment filters to the candidates the model already returns.

- Row security on your tables applies to the graph as it does to the tables.
- Cypher can set a node's properties and create or delete its row.
- `MERGE` and relationship writes are refused.

The [topology mode page](/concepts/topology-mode/) lists its limits.
