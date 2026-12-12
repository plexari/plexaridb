---
title: "Customer 360 and fraud rings"
description: "Walk shared devices over your existing customer tables, filtered by a live risk table and behavioral similarity, in one query."
sidebar:
  order: 2
---

**The problem.** A fraud team looks for rings: accounts that share a device with a
flagged account and behave like it. The share graph usually sits in a graph database,
the behavioral fingerprints in a vector store, and the risk flags in Postgres, each
copied from the others on its own schedule. A flag raised this morning is not in the
copy the graph query reads.

**This page** keeps all three in your Postgres tables. Your customer, device and
customer-device tables are registered as a graph in [topology mode](/concepts/topology-mode/),
which reads every value from your tables, and one Cypher statement walks the shared
devices, compares fingerprints, and reads the risk table, under one snapshot.

## Your tables

```sql
CREATE TABLE public.customers (
    id           bigint PRIMARY KEY,
    email        text NOT NULL,
    behavior_vec real[]                -- behavioral fingerprint
);
CREATE TABLE public.devices (
    id          bigint PRIMARY KEY,
    fingerprint text NOT NULL
);
CREATE TABLE public.customer_devices (   -- which customer used which device
    customer_id bigint NOT NULL REFERENCES public.customers (id),
    device_id   bigint NOT NULL REFERENCES public.devices (id),
    PRIMARY KEY (customer_id, device_id)
);
CREATE TABLE public.risk_flags (         -- what fraud already knows
    customer_id bigint PRIMARY KEY REFERENCES public.customers (id),
    flag        text NOT NULL,
    severity    int NOT NULL             -- 1..10
);

INSERT INTO public.customers VALUES
    (1, 'alice@example.com',  ARRAY[0.9, 0.1, 0.0, 0.0]),
    (2, 'bob@example.com',    ARRAY[0.85, 0.15, 0.0, 0.0]),
    (3, 'carol@example.com',  ARRAY[0.88, 0.12, 0.0, 0.0]),
    (4, 'dave@unrelated.com', ARRAY[0.0, 0.0, 1.0, 0.0]);
INSERT INTO public.devices VALUES
    (101, 'dev-shared-A'), (102, 'dev-bob-only'), (103, 'dev-dave-only');
INSERT INTO public.customer_devices VALUES
    (1, 101), (2, 101), (3, 101),   -- Alice, Bob and Carol share a device
    (2, 102), (4, 103);
INSERT INTO public.risk_flags VALUES (1, 'chargeback', 8);
```

## Register them as a graph

Each table becomes a label (`Customers`, `Devices`), and `customer_devices`, whose
rows each connect a customer to a device, becomes the `USES_DEVICE` relationship
itself:

```sql
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.customers',
       ARRAY['id'], NULL, ARRAY['id', 'email', 'behavior_vec']);
SELECT * FROM pdb_mapped_graph_create_topology('default', 'public.devices',
       ARRAY['id'], NULL, ARRAY['id', 'fingerprint']);
SELECT pdb_mapped_graph_add_join_table('default', 'public.customer_devices',
       ARRAY['customer_id'], 'public.customers',
       ARRAY['device_id'], 'public.devices', 'USES_DEVICE');
SELECT pdb_graph_store_build();
```

## The query

Everyone who shares a device with an account flagged at severity 5 or more, is not
flagged themselves, and behaves like the flagged account:

```sql
SELECT * FROM pdb_cypher('
  MATCH (flagged:Customers)
  WHERE flagged.id IN pdb_sql("SELECT customer_id FROM public.risk_flags WHERE severity >= 5")
  MATCH (suspect:Customers)
  WHERE NOT suspect.id IN pdb_sql("SELECT customer_id FROM public.risk_flags")
  MATCH (flagged)-[:USES_DEVICE]->(d:Devices)<-[:USES_DEVICE]-(suspect)
  WHERE cosineSimilarity(suspect.behavior_vec, flagged.behavior_vec) > 0.9
  RETURN suspect.email AS suspect, flagged.email AS flagged, d.fingerprint AS device
  ORDER BY suspect
');
-- {"device": "dev-shared-A", "flagged": "alice@example.com", "suspect": "bob@example.com"}
-- {"device": "dev-shared-A", "flagged": "alice@example.com", "suspect": "carol@example.com"}
```

- `pdb_sql(...)` runs ordinary SQL against `risk_flags` inside the Cypher statement,
  under the statement's snapshot. Each one filters a node scan, which is where it is
  allowed: [Snapshot consistency](/concepts/snapshot-consistency/#the-mechanism-pdb_sql) has the rules.
- `cosineSimilarity` compares the two accounts' `behavior_vec` columns, read from
  `customers`.

## What is live, and what waits for a refresh

A flag raised and a fingerprint updated reach the next query with no refresh: the risk
table is read by `pdb_sql`, and a topology graph reads every value from its table.
Bob is flagged for review, and Carol's fingerprint changes:

```sql
INSERT INTO public.risk_flags VALUES (2, 'manual_review', 3);
UPDATE public.customers SET behavior_vec = ARRAY[0.0, 1.0, 0.0, 0.0] WHERE id = 3;

SELECT * FROM pdb_cypher('
  MATCH (flagged:Customers)
  WHERE flagged.id IN pdb_sql("SELECT customer_id FROM public.risk_flags WHERE severity >= 5")
  MATCH (suspect:Customers)
  WHERE NOT suspect.id IN pdb_sql("SELECT customer_id FROM public.risk_flags")
  MATCH (flagged)-[:USES_DEVICE]->(d:Devices)<-[:USES_DEVICE]-(suspect)
  WHERE cosineSimilarity(suspect.behavior_vec, flagged.behavior_vec) > 0.9
  RETURN count(suspect) AS suspects
');
-- {"suspects": 0}
```

Bob is flagged now, and Carol no longer behaves like Alice.

A **new connection** is different. The graph holds which customer used which device,
and a new row in `customer_devices` reaches it at the next refresh, or through the
automatic mode in [Freshness](/operations/freshness/):

```sql
INSERT INTO public.customers VALUES (5, 'erin@example.com', ARRAY[0.9, 0.1, 0.0, 0.0]);
INSERT INTO public.customer_devices VALUES (5, 101);

SELECT * FROM pdb_cypher('
  MATCH (:Devices {fingerprint: "dev-shared-A"})<-[:USES_DEVICE]-(c:Customers)
  RETURN count(c) AS customers
');
-- {"customers": 3}

SELECT pdb_mapped_graph_refresh('default');

SELECT * FROM pdb_cypher('
  MATCH (:Devices {fingerprint: "dev-shared-A"})<-[:USES_DEVICE]-(c:Customers)
  RETURN count(c) AS customers
');
-- {"customers": 4}
```

The first count leaves out Erin: her row in `customer_devices` is not yet a
relationship. After the refresh it is.

Within one statement, everything it reads comes from one snapshot: the graph, the
values and every `pdb_sql` table. A flag that commits while the query runs is seen by
all of it or none of it. [Snapshot consistency](/concepts/snapshot-consistency/)
explains the guarantee.

## Adopting it

Registration needs no migration: your tables stay where they are, and the application
keeps writing them.

- Row security on your tables applies to the graph as it does to the tables.
- Cypher can set a node's properties and create or delete its row.
- `MERGE` and relationship writes are refused.

The [topology mode page](/concepts/topology-mode/) lists the other limits.
[Mapped Graph](/concepts/mapped-graph/) covers the mode that copies the values
instead.
