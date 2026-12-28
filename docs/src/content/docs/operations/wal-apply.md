---
title: "WAL-apply"
description: "Setting up, monitoring and recovering the logical-replication freshness mode."
sidebar:
  order: 5
---
WAL-apply, Mode 3 of [Mapped Graph freshness](/operations/freshness/), applies your
tables' changes to the graph from PostgreSQL's logical decoding, so nothing runs on the
write itself. [Freshness](/operations/freshness/#mode-3-wal-apply) gives its latency and
the measurement behind it; this page is about running it.

> **Read the WAL-retention section before enabling this in production.** A
> logical replication slot whose consumer stops retains WAL **indefinitely**
> on a default install. That is the one failure mode here that can take a
> server down, and it is not specific to PlexariDB — it is how Postgres
> replication slots work.

---

## Requirements

| Requirement | Why | Checked by |
|---|---|---|
| `wal_level = logical` | logical decoding is off at `replica` | `SHOW wal_level` |
| `shared_preload_libraries = plexaridb` | the worker is a background worker registered at postmaster start | already required by the extension |
| `plexaridb.wal_apply_enabled = on` | **default is off** | `pdb_wal_apply_health_check()` |
| a spare replication slot | one per configured database | `max_replication_slots` |

Where the server has `output_plugin_libraries`, it must also name `pdb_logical`
([Freshness](/operations/freshness/#mode-3-wal-apply) says how to check).

## Setup

```ini
# postgresql.conf (all three need a restart)
wal_level = logical
plexaridb.wal_apply_enabled = on
plexaridb.wal_apply_database = 'mydb'     # default 'postgres'
```

```sql
-- after restart, confirm the pipeline came up
SELECT * FROM pdb_wal_apply_health_check();
```

Expected on a healthy install:

```
 check_name      | status | detail
-----------------+--------+---------------------------------------
 enabled         | ok     | plexaridb.wal_apply_enabled = on
 worker_running  | ok     | pdb_wal_apply pid=153
 slot_exists     | ok     | slot "pdb_apply_mydb" present
 slot_lag        | ok     | 0 bytes WAL bytes pending consume
 recent_activity | ok     | 0 rows in last minute, last event ...
```

The worker creates its own slot on startup, named
`<plexaridb.wal_apply_slot_name>_<database>` (default `pdb_apply_mydb`). You
do not create it by hand.

`plexaridb.wal_apply_database` accepts a comma-separated list; one worker and
one slot are registered per database.

To see the name a session's monitoring will resolve:

```sql
SELECT _pdb_wal_apply_slot_name();   -- pdb_apply_<current database>
```

## Settings

| GUC | Default | Range | Reload | What it does |
|---|---|---|---|---|
| `wal_apply_enabled` | `off` | — | **restart** | master switch |
| `wal_apply_database` | `postgres` | — | **restart** | which DB(s) the worker attaches to |
| `wal_apply_slot_name` | `pdb_apply` | — | **restart** | slot-name prefix |
| `wal_apply_idle_interval_ms` | `100` | 10–60000 | SIGHUP | sleep between empty drains |
| `wal_apply_interval_ms` | `1000` | 50–60000 | SIGHUP | upper bound on idle sleep |
| `wal_apply_auto_refresh` | `on` | — | SIGHUP | refresh each graph once its logged changes are committed |
| `wal_apply_auto_rebuild_csr` | `on` | — | SIGHUP | rebuild the graph store when its delta fills |

**`wal_apply_idle_interval_ms`** is how long the worker sleeps after finding
nothing to apply. In the [measurement](/operations/freshness/#the-measurements),
lowering it tightened the slowest 1% of changes but did not lower the median.

**Turning `wal_apply_auto_refresh` off** stops the pipeline at
`pdb_mapped_change_log`; you then own calling
`pdb_mapped_graph_refresh_incremental()` on your own schedule. Rows are not
lost, they are just not applied until you apply them.

---

## WAL retention: the failure mode that matters

A logical replication slot guarantees the WAL its consumer has not yet
confirmed will be kept. **If the consumer stops and the slot remains, WAL
accumulates until something intervenes.**

On a default install nothing intervenes:

```sql
SHOW max_slot_wal_keep_size;   -- -1  == unlimited retention
```

`-1` is the PostgreSQL default (13+). It means "never drop WAL a slot still
needs", so `pg_wal/` grows until the filesystem fills — at which point the
server stops accepting writes. This is not hypothetical and it is not
PlexariDB-specific; it is the standard hazard of any replication slot.

While the worker runs it moves the slot past changes no graph needs, also in a
database with no graph registered (`test/tap/t/090_wal_apply_registration.pl`).
Three ways the consumer stops while the slot lives:

1. `plexaridb.wal_apply_enabled` set to `off` and the server restarted —
   the worker exits, the slot stays.
2. The worker crash-loops (see *Troubleshooting*).
3. `plexaridb.wal_apply_database` is changed to a different database — the
   old database's slot is orphaned and nothing consumes it again.

**Case 3 is the easiest to do by accident and the least obvious.**

A running worker holds the slot too while it waits for a transaction that
registers a table and has not ended, or for a commit that is not yet visible
([what it waits for](#the-slot-exists-but-nothing-is-flowing)). Then
`slot_lag_bytes` grows while `worker_running` is true.

### What to do about it

Pick one, deliberately:

- **Bound the retention** (recommended for production):
  ```sql
  ALTER SYSTEM SET max_slot_wal_keep_size = '10GB';
  SELECT pg_reload_conf();
  ```
  A slot that falls further behind than this is **invalidated** — it stops
  retaining WAL and the server stays up. The cost is that the slot's
  consumer can no longer resume: changes in the gap are lost to Mode 3 and a
  **full refresh** (`pdb_mapped_graph_refresh()`) is needed to reconcile.
  That is the right trade for most deployments — a stale graph beats a full
  disk.

- **Drop the slot when you disable the worker**, if you leave retention
  unlimited:
  ```sql
  SELECT pg_drop_replication_slot('pdb_apply_mydb');
  ```

- **Alert on it.** `slot_lag_bytes` from `pdb_wal_apply_status()` is the
  signal; `pdb_wal_apply_health_check()` already grades it (warn at 100 MB,
  fail at 1 GB).

---

## Monitoring

Three functions ship with the extension:

```sql
SELECT * FROM pdb_wal_apply_health_check();   -- graded: ok / warn / fail
SELECT * FROM pdb_wal_apply_status();         -- raw one-row summary
SELECT * FROM pdb_wal_apply_recent_events();  -- sliding window of activity
```

`pdb_wal_apply_status()` returns `enabled`, `worker_running`, `worker_pid`,
`slot_name`, `slot_exists`, `slot_active`, `slot_restart_lsn`,
`slot_confirmed_lsn`, **`slot_lag_bytes`**, `changelog_pending`,
`changelog_recent_1m`, and `last_event_at`.

The alert condition worth wiring up, in the function's own words: *non-zero
`slot_lag_bytes` growing while `worker_running` is false*. That is a stopped
consumer with a live slot — the disk-filling case above. Alert on
`slot_lag_bytes` alone as well, at a higher bound: it also grows while a
running worker has to wait.

If you would rather alert straight off the catalog than through the wrapper:

```sql
SELECT slot_name, active,
       pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained_bytes
  FROM pg_replication_slots
 WHERE plugin = 'pdb_logical';
```

`active = false` with `retained_bytes` climbing is the condition that fills
the disk.

`pdb_wal_apply_health_check()` grades five checks and is the right probe for
a monitoring system: `enabled`, `worker_running`, `slot_exists`, `slot_lag`,
`recent_activity`. Note `recent_activity` warns on silence, and silence is
ambiguous — a wedged worker and a genuinely idle system look the same. Treat
it as a prompt to look, not as an incident.

---

## Troubleshooting

### `could not access file "pdb_logical": No such file or directory`

The output-plugin library is missing. Postgres resolves an output-plugin
*name* to a library *file* of that name, and `pdb_logical.so` is installed as
an alias beside `plexaridb.so`.

Every install path creates it. If yours did not:

```bash
ln -s plexaridb.so "$(pg_config --pkglibdir)/pdb_logical.so"
```

Then restart. `test/tap/t/015_logical_plugin.pl` holds the install paths to
creating it.

### The worker is not running

`pdb_wal_apply_health_check()` says `worker_running | fail`. In order:

1. `SHOW plexaridb.wal_apply_enabled` — if `off`, set it and **restart**.
   It takes effect only at server start (`PGC_POSTMASTER`); a reload will not do.
2. `SHOW wal_level` — must be `logical`; also needs a restart.
3. Check the Postgres log. The worker logs
   `pdb_wal_apply_worker: started (db=... slot=... interval=...)` on success
   and exits with a reason on failure. A crash-loop reappears every ~5s.
4. Confirm `plexaridb.wal_apply_database` names a database that **exists**
   and has the extension installed. The worker cannot create it.

### The slot exists but nothing is flowing

- `slot_active = false` with `worker_running = true` usually means the worker
  is attached to a *different* database's slot. Check
  `plexaridb.wal_apply_database` against `pg_replication_slots.database`.
- Changes to a table that is not part of a registered mapped graph are
  not applied. The decoder emits every change; the consumer joins against
  `pdb_mapped_graph_mappings` and discards the rest. If your table is not
  registered, ignoring its changes is the intended behavior.
- The worker waits while a table or relationship is being registered in a
  transaction that has not ended, and while a commit it has read is not yet
  visible, as when it waits for a synchronous standby. It keeps the changes in
  the slot and applies them once the wait is over
  (`test/tap/t/090_wal_apply_registration.pl`). Every graph in the database
  waits meanwhile, and the slot retains WAL. So end such a transaction
  promptly, and likewise one that drops a graph or a table a graph reads, or
  runs `ALTER TABLE` on a table a topology graph reads.
- Register tables at the default isolation level, `READ COMMITTED`. Under
  `REPEATABLE READ` or `SERIALIZABLE` the registration reads the table as it
  was when its transaction began, and a change committed between then and the
  registration can be missed until a full refresh.

### Recovering after the slot was dropped

The worker recreates a missing slot on its next iteration. **Changes
committed while no slot existed are not recoverable through Mode 3** — a
slot only retains WAL from the moment it is created. Reconcile with a full
refresh:

<!-- example: not-runnable a template: my_graph is your registered graph -->
```sql
SELECT pdb_mapped_graph_refresh('my_graph');
```

The same applies after a slot is invalidated by `max_slot_wal_keep_size`.

### Falling behind under sustained load

`changelog_pending` growing steadily means the consumer is slower than the
producer. `pdb_mapped_graph_refresh_incremental()` is O(rows changed), so
the usual cause is a write rate above what one worker can apply. Lowering
`wal_apply_idle_interval_ms` does not help: it is the sleep when there is
nothing to apply. The graph catches up when the write rate drops below
what the worker applies.

---

## What is not yet tested

- **A changed slot-name prefix.** `plexaridb.wal_apply_slot_name` is read at
  server start, and no test starts a server with it set. The per-database
  suffix is tested (`test/tap/t/016_wal_apply_monitoring.pl`).
- **Several databases at once.** `wal_apply_database` takes a list and starts
  a worker for each; the latency measurement covers one database.
- **Failover.** No test promotes a standby with a live slot. PostgreSQL 17
  added failover slots; on 15 and 16 a logical slot does not survive
  promotion. Plan on the worker creating a new slot and on a full refresh
  after a failover, and try it on your version before relying on it.
