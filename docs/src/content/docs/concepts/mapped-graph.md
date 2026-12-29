---
title: Mapped Graph
description: Register the PostgreSQL tables you already have as a graph in one command, as a copy refreshed on your schedule or in topology mode, which reads every value from your tables.
sidebar:
  order: 4
---

Mapped Graph lets Cypher run over tables you already have, without migrating them. Your schema and your rows stay as they are, and your application keeps writing them through its normal SQL.

Registration turns each table into a node label and each foreign key into a relationship type. The same engine then queries them as it does native graph data, %%code.algorithmsApprox%% [graph algorithms](/reference/core/) included.

A graph is one of two kinds, by where its data lives. A **native** graph holds data written into PlexariDB: Cypher `CREATE` and `MERGE`, a bulk load, or an [import](/reference/io/) from Neo4j, CSV or JSON. A **mapped** graph holds data that is already in your PostgreSQL tables. [Which graph to use](/concepts/graph-model/#which-graph-to-use) compares a native graph with the two ways to register.

There are two ways to register:

- **A copy** (`pdb_mapped_graph_create`, `pdb_mapped_graph_auto_register`): the rows' values are copied too. The copy is point-in-time. Refresh it in one of three ways ([Freshness](#freshness)):
  - `pdb_mapped_graph_refresh()`: a full re-sync.
  - `pdb_mapped_graph_refresh_incremental()`: only the changes the triggers tracked.
  - Let it refresh itself.
- **Topology mode** (`pdb_mapped_graph_create_topology`): only the connections and each row's key are stored. Every value is read from your table, current at the next statement. Connections still follow a refresh. See [Topology mode](/concepts/topology-mode/).

Within one statement, graph, vector and relational reads share one MVCC snapshot. A registered graph shows its source as of the last refresh. The exception is topology mode's values, which are read from your table.

The regress suites `plexaridb_mapped_graph`, `plexaridb_mapped_graph_incremental` and `plexaridb_topology_join` test this page's behavior.


## End to end, verified

Given an ordinary schema with a foreign key:

```sql
CREATE SCHEMA app;
CREATE TABLE app.customers (
  customer_id bigint PRIMARY KEY,
  name        text NOT NULL
);
CREATE TABLE app.orders (
  order_id    bigint PRIMARY KEY,
  customer_id bigint NOT NULL REFERENCES app.customers(customer_id),
  total       numeric
);

INSERT INTO app.customers VALUES (1, 'Ada'), (2, 'Grace');
INSERT INTO app.orders VALUES (10, 1, 19.99), (11, 1, 42.00), (12, 2, 8.50);
```

one call discovers every table and FK in the listed schemas — including cross-schema FKs — via `pg_constraint`, and registers them:

```sql
SELECT pdb_mapped_graph_auto_register('crm', ARRAY['app']);
-- (2,1,5,3)   — 2 tables, 1 FK, 5 nodes, 3 edges
```

Registration maps the schema like this:

| Relational | Graph |
|---|---|
| Table | Node label: the table name, capitalized (`Customers`, `Orders`) |
| Column | JSONB property |
| Foreign key | Edge type: the constraint name, uppercased (`ORDERS_CUSTOMER_ID_FKEY`), pointing from the referencing row to the referenced row |

Then you query it like any other graph, scoped by the [multi-graph GUC](/concepts/graph-model/):

```sql
BEGIN;
SET LOCAL plexaridb.current_graph = 'crm';
SELECT * FROM pdb_cypher(
  'MATCH (c:Customers)<-[:ORDERS_CUSTOMER_ID_FKEY]-(o:Orders)
   RETURN c.name AS customer, count(o) AS order_count ORDER BY customer'
);
--  {"customer": "Ada", "order_count": 2}
--  {"customer": "Grace", "order_count": 1}
COMMIT;
```

The graph store builds behind the registration as it does behind any write: a background worker, the janitor, runs the build. After a large registration, run `SELECT pdb_graph_store_build();` to build it at once.

Cypher's other reads work over a registered graph too: variable-length patterns (`-[:TYPE*1..3]->`), the algorithms, and access over Bolt from Neo4j drivers. [Topology mode's limits](/concepts/topology-mode/#limits) list what differs there.

## What registration handles

- **Composite keys.** Multi-column primary and foreign keys are first-class; node identity survives delete-and-reinsert of the same key.
- **Key types.** A key column is an integer, `numeric`, `text`, `varchar`, `uuid` or enum
  column, or a domain over one; any other type is refused at registration. A change reaches
  its node by the key's text, and the change triggers, the WAL apply worker and the sync spell
  a `timestamp`, `date`, `timestamptz`, float, `char(n)` or `boolean` differently, so a deleted
  row could keep its node. The regress test `plexaridb_mapped_graph` checks that every
  admitted type is spelled alike under changed `DateStyle`, `TimeZone` and
  `extra_float_digits`; TAP test `060_wal_apply_drain.pl` checks the worker's keys against the
  sync's.
  `pdb_mapped_graph_auto_register()` skips such a table, and one whose key its replica identity
  does not cover, with a `WARNING` naming the table and the reason; it skips the foreign keys
  from or to it, registers the rest, and lists the skipped tables in `skipped_tables`.
- **Views.** Any relation `pg_class` knows about — tables, views, materialized views, partitioned tables — can be a node source.
- **Cross-schema FKs.** A ticket in `support` referencing an agent in `hr` becomes an edge automatically; a multi-schema question is one Cypher query, no federation layer.
- **Renames.** A registered table is held by its OID, not its name. After `ALTER TABLE ... RENAME`, or a renamed schema:
  - The table keeps syncing in every refresh. It is still listed under the name it was registered with.
  - A new table under the old name is never read. Registering it in the same graph is refused.
  - Swapping two tables by renaming them leaves the graph on the original one.

  The regress test `plexaridb_mapped_graph` renames a source, puts another table under its old name, and runs each refresh.
- **Dropped sources.** A graph whose source was dropped refuses to refresh. Drop the graph with `pdb_mapped_graph_drop()` and register it again. The automatic refresh warns of such a graph and goes on with your other graphs.
- **Temporary tables** cannot be a source: a refresh in another session could not read them.

## Who a refresh reads as

A registered graph has an owner: the role that first registered into it. Every
refresh reads the graph's sources as that owner, whoever starts it: your call, a
superuser's, the automatic refresh, or the WAL apply worker. It runs as a
security-restricted operation, the way `REFRESH MATERIALIZED VIEW` reads as the
view's owner. A view's function, a row-security policy or a cast that a source's
owner wrote runs with the graph owner's privileges, never with those of a superuser
who did not choose to read it.

- Registering into an existing graph, refreshing it, installing or removing its
  triggers, and dropping it need the owner's privileges: the owner, a role that is a
  member of it, or a superuser. Any other role is refused with `42501`.
- `pdb_mapped_refresh_pending()` refreshes the graphs you own and leaves the others,
  with a notice that counts them.
- A graph whose owner role was dropped refuses to refresh with `55000` until a
  superuser names a new owner. `REASSIGN OWNED` does not move a graph.

  <!-- example: not-runnable needs a dropped role -->
  ```sql
  SELECT pdb_mapped_graph_set_owner('crm', 'app_owner');
  ```
- When a refresh fails in the background, the janitor and the WAL apply worker report
  it to the server log and go on with the other graphs. They retry the failed graph
  after a back-off that doubles up to an hour (`failures` and `retry_after` in
  `pdb_mapped_refresh_state`). A refresh that succeeds, or a new owner, resets it.
- The change log takes writes only from its triggers and from a refresh. A role
  granted the table cannot add a change or remove one, so
  `pdb_mapped_change_log_prune()` is a job for the extension's owner.
- A role other than a superuser needs these grants to register, and the owner's
  refreshes use the same ones:
  - `USAGE` on the `plexaridb` schema and on its sequences;
  - `SELECT`, `INSERT`, `UPDATE` and `DELETE` on its tables;
  - `EXECUTE` on its functions;
  - `SELECT` on the source.

  Leave `pdb_mapped_graph_owner` ungranted: only a superuser changes a graph's owner.
  Grant no more than these on the tables: not `TRIGGER`, and not `TRUNCATE`.
- The grant on the tables does not let one registering role change another graph's registrations.
  A role changes the registrations of a graph only with the rights of that graph's
  owner, and it renames or deletes such a graph in `pdb_graphs` only with them too.
  A registration it writes must carry the graph's own name, a source the role may
  read, and that source's own anchor. A graph that has registrations and no owner
  takes a new one only from a superuser's `pdb_mapped_graph_set_owner`.
  This holds the registrations and the graph's row, not everything of the graph:
  the same grants still let a registering role write another graph's nodes and
  its sync bookkeeping. Give them only to roles you trust with every mapped
  graph in the database.
- A Cypher `CREATE` or `DELETE` on a topology graph checks the rights of the role
  that runs it and writes the source as the table's owner, then brings the graph in step as the graph's owner, as a refresh
  does. If the owner can no longer read the source, the statement is refused.

Three reads do not switch to the owner:

- A registration reads its source as the role that calls it. Only the owner, or a
  role with the owner's privileges, can register into the graph.
- A superuser who registers a view owned by another role becomes the graph's owner,
  so the view's code runs as that superuser at every refresh, as it would for the
  superuser's own `SELECT`.
- A topology graph reads its values when a query runs, as the querying role, the
  same as querying the table.

The regress test `plexaridb_mapped_graph` registers a view as a role with only
these grants. A superuser refreshes it, the view's function records that it ran as
the owner, and the test checks each refusal. `test/tap/t/033_mapped_auto_refresh.pl`
runs the janitor over two graphs, one of whose owners was dropped.

## Writing to a registered graph

The rules differ between a copy and topology mode.

A copy is for reading your tables, not a writable view of them. Write to the source
tables; the copy follows at the next refresh. A topology graph takes property writes,
`CREATE` and `DELETE` in Cypher and sends them to the source row: see
[Writing through Cypher](/concepts/topology-mode/#writing-through-cypher).

In a copy, writes to rows the registration owns are refused: `SET`, `REMOVE` and `DELETE` in Cypher, `apoc.*`
procedures that write, and SQL `INSERT`, `UPDATE` and `DELETE` on `pdb_nodes` and
`pdb_edges` all raise an error that names the source table:

```
ERROR:  cannot modify node 1: it is synced from app.customers
        by mapped graph "crm"
HINT:   Write to the source table instead; the change appears in the
        graph after pdb_mapped_graph_refresh().
```

A write there would land in the graph, never reach your table, and be undone by the
next refresh, so it is refused rather than lost.

A topology graph holds no nodes or relationships of its own. In a copy's graph, what you
create yourself stays writable:

- **Nodes you create** in a copy's graph are yours: refresh does not touch them,
  and `SET` and `DELETE` work on them.
- **Relationships of your own types** are yours too. The types registration generates
  (`ORDERS_CUSTOMER_ID_FKEY`, named after the foreign key) are refused; create
  `:FLAGGED_BY` or `:SIMILAR_TO` and it is writable and survives refresh. A type you
  create with a generated name is treated as the registration's.

The guard protects you from losing writes by mistake; it is not a security boundary.
It is a row trigger that `TRUNCATE` does not fire, and the registration exempts its own
writes through a session setting any session can set. The regress suite
`plexaridb_mapped_write_guard` tests it.

## Freshness

A copying registration is **point-in-time**. It copies rows into the graph store, so a later `UPDATE` or `INSERT` on a source table is invisible to Cypher until you re-sync, property reads included. [Topology mode](#topology-mode-your-table-keeps-the-values) is the exception for values. You choose the staleness: <!-- pdb-claims-ok: denies the claim -->

| Mode | Staleness | Write overhead | Works on |
|---|---|---|---|
| Manual refresh (`pdb_mapped_graph_refresh`) | as of the last refresh you ran | zero | any install |
| Trigger-based incremental (`_auto_register_incremental` / `_install_triggers` + `_refresh_incremental`) | as of the last incremental refresh | small per-write trigger cost | any install |
| Automatic (`plexaridb.mapped_auto_refresh = on`, on top of the triggers) | about a janitor interval after commit; a read straight after a commit can precede it | the same | any install with the library preloaded |
| Logical replication (`pdb_logical` output plugin + `pdb_wal_apply` worker) | sub-second (~30 ms p50 at the default idle interval) | zero source-side overhead | `wal_level=logical` and the library preloaded |

More on each mode:

- The [freshness](/operations/freshness/) page has each mode's staleness contract,
  measured latencies and platform constraints.
- The [WAL-apply](/operations/wal-apply/) page has the logical-replication mode's
  setup and failure modes.

A role that writes a registered table needs no grant on the extension's schema. The
incremental triggers write the change log as the log's owner, not as the writing role.
The regress test `plexaridb_mapped_graph` writes a registered table as a role granted
only that table.

A new order reaches the copy at the next refresh:

```sql
INSERT INTO app.orders VALUES (13, 2, 75.00);   -- an ordinary application write

BEGIN;
SET LOCAL plexaridb.current_graph = 'crm';
SELECT * FROM pdb_cypher('MATCH (o:Orders) RETURN count(o) AS orders');
-- {"orders": 3}
COMMIT;

SELECT pdb_mapped_graph_refresh('crm');

BEGIN;
SET LOCAL plexaridb.current_graph = 'crm';
SELECT * FROM pdb_cypher('MATCH (o:Orders) RETURN count(o) AS orders');
-- {"orders": 4}
COMMIT;
```


## Topology mode: your table keeps the values

A copying registration holds a second copy of your rows. A registration in
[topology mode](/concepts/topology-mode/) keeps only the connections and the map to
each row's key; every value a query reads comes from your table, current at the next
statement, with no refresh.

<a id="topology-mode-limits"></a>Its limits, and how a table of connections registers
as relationships, are on that page.

## API surface

<!-- example: not-runnable signatures -->
```sql
-- Register
pdb_mapped_graph_create_topology(graph, schema.table, id_columns[], label, property_columns[])
pdb_mapped_graph_auto_register(graph, schemas[])
pdb_mapped_graph_auto_register_incremental(graph, schemas[])  -- + change triggers
pdb_mapped_graph_create(graph, source, id_columns[], label_expr, property_columns[])
pdb_mapped_graph_add_relation(graph, source, fk_columns[], target, edge_type)
pdb_mapped_graph_add_join_table(graph, source, from_columns[], from_target,
                                  to_columns[], to_target, edge_type [, other_columns_stay])

-- Refresh
pdb_mapped_graph_refresh(graph)               -- full resync
pdb_mapped_graph_refresh_incremental(graph)   -- only the changes since the last one

-- Operate
pdb_mapped_graph_install_triggers(graph) / _uninstall_triggers(graph)
pdb_mapped_graph_list()
pdb_mapped_graph_drop(graph)
pdb_mapped_graph_set_owner(graph, role)  -- superuser: a graph's new owner
pdb_mapped_refresh_pending()             -- every graph you own with changes
pdb_mapped_change_log_prune(keep_days)
```

`pdb_mapped_graph_list()` reports table, node, and edge counts per registered graph.

## When to use it — and when not to

Use Mapped Graph when the data already lives in Postgres and must stay there: graph queries on a warehouse without ETL, a fraud-ring or recommendation feature without a second database, GraphRAG over operational rows without a sync pipeline, or a compliance environment where copying data out is a non-starter.

Don't use it when:

- The graph *is* your data model from day one. Write directly to a native graph, described in [Graph data model](/concepts/graph-model/) instead.
- Every write must show in the graph at once. A registered graph answers as of its last refresh, topology mode's values excepted. Such a workload belongs in a native graph, or in topology mode if values are what change.

## Next

- [Topology mode](/concepts/topology-mode/) — registration that reads every value from your tables
- [Use cases](/use-cases/overview/) — complete examples built on registered tables
- [Neo4j migration](/getting-started/neo4j-migration/) — when you're coming from the other direction
