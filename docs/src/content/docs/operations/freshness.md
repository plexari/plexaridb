---
title: "Mapped Graph freshness"
description: "The three ways a Mapped Graph catches up with its source tables, what each costs your writes, and what a refresh guarantees."
sidebar:
  order: 4
---

A [Mapped Graph](/concepts/mapped-graph/) copies rows from your tables into the
graph when you register them, so a later change to a table reaches the graph only when
the graph catches up. There are three ways to catch up, chosen per graph:

| Mode | How the graph catches up | How stale it can be | Cost to your writes |
|---|---|---|---|
| 1. Manual refresh | you call `pdb_mapped_graph_refresh()` | since your last call | none |
| 2. Triggers | triggers log each change; you, or the janitor, apply the log | since the last apply | a trigger on each write statement |
| 3. WAL-apply | a background worker reads changes from logical decoding and applies them | tens of milliseconds | none on the write; the server decodes the WAL |

A [topology-mode](/concepts/topology-mode/) registration is different. The store keeps
only its connections, and a query reads each value from your table, so a changed value
is current at the next statement. Its connections (new rows, changed foreign keys)
catch up in the same three ways.

## Mode 1: manual refresh

<!-- example: not-runnable a template: my_table is your table -->
```sql
SELECT pdb_mapped_graph_create('my_graph', 'my_table', ARRAY['id']);
-- ... your application changes my_table ...
SELECT pdb_mapped_graph_refresh('my_graph');
```

- **How stale:** the graph answers as of your last `pdb_mapped_graph_refresh()`.
- **Cost to writes:** none; nothing watches the tables.
- **Cost of a refresh:** it reads every registered row.
- **Use it for:** analytics that can be minutes or hours behind, nightly loads,
  exploration.

## Mode 2: triggers

<!-- example: not-runnable a template: my_graph is your graph -->
```sql
-- Once: register every table and foreign key in the schemas, and install the change triggers.
SELECT pdb_mapped_graph_auto_register_incremental('my_graph', ARRAY['public']);

-- Then, on a schedule:
SELECT pdb_mapped_graph_refresh_incremental('my_graph');
```

- **How stale:** the graph answers as of the last `pdb_mapped_graph_refresh_incremental()`.
  A job calling it every few seconds keeps the graph that close.
- **Without a scheduled job:** with `plexaridb.mapped_auto_refresh = on` (off by
  default), a commit that changed a registered table wakes the janitor, which runs the
  refresh about one janitor interval later. A read straight after the commit can come
  before it, so this bounds how far the graph falls behind, not what a given read sees
  (`test/tap/t/033_mapped_auto_refresh.pl`).
- **Cost to writes:** the trigger fires once per statement and writes one row per
  changed row to `pdb_mapped_change_log`. Measured at %%freshness.mode2_us_per_row%% µs
  per row, %%freshness.mode2_overhead_pct%%% fewer rows per second than without it (see
  [the measurements](#the-measurements)).
- **Cost of a refresh:** the rows changed since the last one. Changed rows are read by
  key and only what differs is written, so untouched rows and relationships keep their
  ids. Past 100,000 changed rows of one table, the refresh syncs the whole table, which
  is cheaper at that size. A change in a transaction still open during a refresh is
  applied by a later one (`test/isolation/specs/mapped_refresh_open_txn.spec`). With
  nothing logged, a refresh does nothing.
- **Use it for:** analytics over live application data that can be seconds behind.
  Where the trigger's cost on your writes matters, use Mode 3.

## Mode 3: WAL-apply

A logical decoding output plugin (`pdb_logical`) and a background worker read your
tables' changes from the WAL and apply them, so nothing runs on the write itself.
Setup, monitoring and failure modes are on the [WAL-apply](/operations/wal-apply/)
page; **read its WAL-retention section before you turn this on in production.** A
replication slot whose consumer stops keeps WAL without limit on a default install
(`max_slot_wal_keep_size = -1`), which can fill the disk and stop the server.

- **How stale:** from a committed `INSERT` to the row in `pdb_nodes`, a median of
  %%freshness.mode3_p50%% ms, p95 %%freshness.mode3_p95%% ms and p99
  %%freshness.mode3_p99%% ms at the default settings (see
  [the measurements](#the-measurements)). The worker applies each batch in the same
  transaction that drains it (`plexaridb.wal_apply_auto_refresh`, on by default).
- **`plexaridb.wal_apply_idle_interval_ms` (100 by default)** is how long the worker
  sleeps when it finds nothing to apply. Lowering it tightened the slowest 1% in the
  measurement but did not lower the median.
- **Cost to writes:** none on the statement. The server decodes the WAL and the worker
  applies the changes, which costs CPU and I/O on the same server.
- **Cost of a refresh:** the rows changed, as in Mode 2.
- **Use it for:** graphs that must follow your tables within a fraction of a second, and
  heavy write loads where Mode 2's trigger costs too much.

Mode 3 needs, on the server:

1. `wal_level = logical`.
2. `plexaridb.wal_apply_enabled = on` (off by default) and a restart: the worker is
   registered when the server starts.
3. Where the server has the `output_plugin_libraries` setting, `pdb_logical` named in
   it. Check:

   ```sql
   SELECT count(*) FROM pg_settings WHERE name = 'output_plugin_libraries';
   ```

   `1` means the setting exists and must name `pdb_logical`, or creating the slot fails
   with `library "pdb_logical" may not be used as an output plugin`:

   ```
   output_plugin_libraries = 'pgoutput, test_decoding, pdb_logical'
   ```

   and a reload. `0` means the server predates the setting, and no change is needed.

   The setting arrived in the same release on every branch: 14.24, 15.19, 16.15, 17.11
   and 18.6. The major version alone does not tell you, so ask the server.

   The setting is an allowlist of the libraries a replication connection may load.
   Adding a name widens what a role with `REPLICATION` can load, so review it against
   your threat model.

Every install path creates the `pdb_logical.so` alias the plugin is loaded by
(`test/tap/t/015_logical_plugin.pl`).

## The measurements

Both figures come from runs on a shared developer workstation on
%%freshness.mode3_date%%, before the graph store held the graph's rows, and have not
been taken again since. Treat them as an order of magnitude, and measure your own write
path before you rely on one.

- **Mode 2: %%freshness.mode2_us_per_row%% µs per row, %%freshness.mode2_overhead_pct%%% fewer rows per second.**
  %%freshness.mode2_runs%% runs of 10,000 inserts into a table with a composite key.
  Harness `bench/micro/bench_trigger_overhead.sh`; record
  [%%freshness.mode2_record%%](https://github.com/plexari/plexaridb/blob/main/bench/comparisons/freshness_mode2_2026-08-16.json).
- **Mode 3: median %%freshness.mode3_p50%% ms, p95 %%freshness.mode3_p95%% ms, p99 %%freshness.mode3_p99%% ms.**
  200 inserts in a row at the default idle interval; three runs of 50 gave medians of
  %%freshness.mode3_p50_n50%% ms. Harness `bench/micro/bench_wal_apply_latency.sh`; record
  [%%freshness.mode3_record%%](https://github.com/plexari/plexaridb/blob/main/bench/comparisons/freshness_mode3_2026-08-16.json).

The harness polls every 5 ms, so a difference under 5 ms does not show. The 200-insert
run at a 10 ms idle interval had one sample of 1.3 seconds, kept in the record.

## What a refresh guarantees

- A refresh that returns has applied every change committed before it started: no
  change is half applied or dropped.
- Within a transaction, every query of the graph sees one snapshot, as with any table.
- A write to a copied row fails rather than being lost (next section).

What it does not:

- A replica follows its primary, so a graph read from one is behind by the replica's
  lag as well.
- The guard on copied rows stops mistakes, not a caller set on writing
  ([below](#it-is-not-a-security-boundary)).

A registered graph lives in the [graph store](/operations/graph-store/) like any other,
so there is nothing separate to materialize: `pdb_graph_store_build()` builds it with
the rest.

## Writes to copied rows are refused

Registration copies rows in, so a write to the copy would never reach your table, and
the next refresh would undo it. PlexariDB refuses it instead. Cypher `SET`, `REMOVE`
and `DELETE` refuse in the engine; `apoc.*` procedures that write, and SQL against
`pdb_nodes` and `pdb_edges`, refuse through triggers on those tables:

```
ERROR:  cannot modify node 1: it is synced from app.customers
        by mapped graph "crm"
HINT:   Write to the source table instead; the change appears in the
        graph after pdb_mapped_graph_refresh().
```

Write to the source table and refresh instead. The refusal covers only what was
copied:

- **Nodes, row by row.** Writes to a node copied from a table are refused. A node you
  create yourself inside a registered graph is not copied from a table, refresh leaves
  it alone, and you can write it.
- **Relationships, by type.** Registration reserves the relationship types it makes
  from your foreign keys (named after the constraint, in upper case). Refresh rebuilds
  them, and writes to them are refused. A relationship you create with a reserved
  type's name is refused too. Any other type is yours to write, and refresh leaves it
  alone.

A topology graph is different. Cypher writes a node's properties to its source row, and
creates and deletes its rows, with the graph following in the same transaction
([Topology mode](/concepts/topology-mode/)).

### It is not a security boundary

- The sync lets its own writes through with a session setting,
  `plexaridb.mapped_sync_in_progress`, that **any session can set**.
- `TRUNCATE` fires no row triggers, so it empties `pdb_nodes` and `pdb_edges` without
  being refused, and a rollback does not bring them back
  ([Known Issues](/reference/known-issues/#data-loss) says what to do first). After one that
  committed, run `pdb_mapped_graph_refresh()` for each mapped graph: that brings back what
  comes from your tables, not relationships you created yourself or graphs that are not mapped.

To keep roles from writing the graph's tables, grant and revoke privileges on them.
