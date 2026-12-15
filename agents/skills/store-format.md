# Graph store

Read this before changing the graph store (its file format, the delta and
journal, builds, the janitor, or the access methods over it), under
`src/engine/`.

## The area

The store holds the graph's nodes and edges as files under
`$PGDATA/pdb_csr` (or `plexaridb.store_directory`), and is the only copy of
the edge topology.  `docs/src/content/docs/contributing/glossary.md` defines
base, delta, view, touched node, journal, build, pin, delta slot and store
mode; read it first.

- `src/engine/csr/graph_store.c` - the base file, the delta, views, builds
- `src/engine/csr/graph_journal.c` - the journal and the blob log
- `src/engine/csr/graph_store_segment.c` - fold segments
- `src/engine/csr/csr_janitor.c` - the janitor, which rebuilds in the
  background
- `src/engine/tam/graph_tam.c` - the table access method `pdb_graph_am`
- `src/engine/tam/graph_index_am.c` - the index access method
  `pdb_graph_idx`

A store reader is a security path: walk `docs/security/playbook.md` for it
before committing.

## Procedure

1. Build, install and restart (`AGENTS.md`, Dev workflow).
2. Keep the dev database in store mode.  With `plexaridb.csr_wal_enabled`
   off, every write through `pdb_graph_am` refuses ("INSERT requires store
   mode"), and `ALTER SYSTEM` keeps that across restarts.  Change a setting
   with `SET` in your session; when writes refuse oddly, run
   `SHOW plexaridb.csr_wal_enabled` first.
3. After a format change, stores already on disk were written by an older
   build.  Rebuild them (`SELECT pdb_graph_store_build()`) or use a fresh
   database before trusting what they read.
4. Add the tests (below) in the same change, then run the suites under
   Verify and the gate.

## Rules that bite

### The file format

**Every optional section is declared by a header flag, and a new flag
comes with a new `GRAPH_STORE_VERSION`.**  Otherwise a reader cannot tell a
file written before the section existed from one built without it, and a
block it skips shifts every later section.  Nothing errors: the counts are
wrong, and a build from that base makes them permanent.  Readers gate on
the effective `gs.flags`, never on `header->flags`.  The version history
is the comment beside `GRAPH_STORE_VERSION` in `graph_store.c`; extend it.

**The reader refuses bytes it cannot account for.**  A file whose declared
sections leave more than `GS_LAYOUT_SLACK` (the writer's alignment padding)
unaccounted is refused.  Keep that check passing for every new section.

**The reader maps older formats.**  It maps every version from
`GRAPH_STORE_VERSION_MIN` to the current one (`GS_VERSION_MAPPED`): a
database is upgraded over the format it runs, and an engine that refused
that base could not rebuild from it either.  `test/fixtures/store_v*` are
bases of older formats with their journals;
`test/tap/t/019_store_format_compat.pl` maps each, rebuilds it into the
current format and reads it back across a crash.

**Lay a section's arrays out from the count you will write.**  Arrays laid
out for one count and filled for another read every record from the wrong
offset; the build refuses to publish when the written count differs.

**Take a figure from what the build wrote, not from what it collected.**
A build compacts the base with the delta, and its collected rows still hold
deleted and superseded edges.  Compute counts and tallies over the written
arrays, and compare them in a regress test with the table they summarize
(`test/sql/plexaridb_count_store.sql` does this).

### The delta

**The two delta readers apply the same matching rules.**  The owner path
(`gs_rows_apply`: scans, a node's rows) and the by-id state machine
(`gs_view_edge_state`: `graph_store_view_row_by_edge_id`, liveness probes,
lock rechecks) both read the delta.  A rule added to one only makes an edge
gone to scans and live to the probe.

**`graph_store_view_touches_edge` is not an existence test.**  It assumes
the caller holds the edge's base entry, and answers false for an edge only
the delta holds.  "Is this edge live" asks
`graph_store_view_row_by_edge_id` first, then
`graph_store_edge_index_lookup` and `!graph_store_view_touches_edge`, as
`graph_tam.c` does.

**Edge identity is held across committers.**  An insert checks with
`graph_store_edge_id_held()`, and publish checks again under the slot lock.
A new commit-time check reads from a baseline taken under that lock
(`test/isolation/specs/edge_identity_concurrent.spec`).

**Touched sets are supersets.**  The touched nodes a view names can include
nodes whose change the reader does not see; a consumer filters by the value
it is looking for, never trusts membership as a match.

**Statement triggers fire for no-op DML.**  An AFTER ... FOR EACH STATEMENT
trigger runs whether or not a row matched, so "something changed" is read
from its transition tables, as the `pdb_store_node_epoch_*` triggers in
`sql/extension/002_core_crud.sql` do.  Queries over a transition table
follow `scripts/check-transition-table-ctes.sh`.

### Builds

**A build in store mode always publishes a base, even an empty one.**  The
base header holds the journal position; with no base, replay starts at the
journal's first entry and loads changes long since undone.  Only a heap
topology, where the store is a cache, unlinks instead.

**A rebuild carries untouched runs.**  With `plexaridb.csr_build_carry_runs`
on, the runs of nodes the delta's edge changes do not touch are copied from
the old base, their neighbor indices remapped through `new_of_old`.  Every
source of a node the old base holds must map it there, or its run is
rebuilt empty.  Prove parity against a build with the setting off; the
`build_*` figures in `pdb_graph_store_info()` belong to the backend that
built.

**Per-record work allocates in a context reset per record.**  A helper
called once per node in a build, or per row in a scan, leaks across the
whole build otherwise: use the build's scratch contexts (`gs_assemble_cxt`)
or the access method's per-row context (`pdb_tam_row_enter`).  Measure
`VmHWM` in `/proc/self/status` before and after two builds of many nodes.

**Tests build through `public.test_store_build()`.**  The janitor may be
building already, and a direct `pdb_graph_store_build()` is then skipped
(`scripts/check-bare-store-builds.sh`); a TAP test that builds turns the
janitor off (`scripts/check-tap-janitor.sh`).

### Caches, publishing and invalidation

**A backend cache keyed by a store address carries a store stamp.**  A
store dropped and created again restarts its logs at the first address.
Reads go through `gs_store_blob_read`, which stamps with the slot's build
time (`scripts/check-blob-read-stamped.sh`,
`scripts/check-store-cache-stamps.sh`).  Isolation sessions outlive a
setup's re-created store, so the isolation suite is what finds this.

**Buffer-against-base decisions are made under the slot lock.**  Reproduce
a publish window with `plexaridb.debug_store_pause`
(`test/tap/t/038_store_publish_window.pl`).

**Over a heap topology, any edge UPDATE stales `pdb_graph_idx`.**  The
index serves row positions captured at the build, and a non-HOT UPDATE of
any `pdb_edges` column moves the row.  `graph_store_note_heap_update()`
counts such statements; a new staleness signal must call
`gs_delta_transition_inval` when it flips, or a cached plan keeps choosing
the index and fails.

### Databases, standbys and upgrades

**Delta slots are per database.**  The server reserves
`plexaridb.delta_max_dbs`; a database holds one until it is dropped or the
server restarts.  "delta slot pool exhausted" in test output means a
restart of `plexaridb-dev`, not a code failure.  A drop hook only arms the
drop, which runs at COMMIT (`scripts/check-delta-slot-rebind.sh`,
`test/tap/t/022_dropped_db_slot.pl`).

**A standby's delta comes from its journal.**  Redo appends to the journal
only, so a standby's readers source the delta there, and the view key
includes the replay position.  Change nothing here without
`test/tap/t/018_store_recovery.pl` and `013_streaming_replica.pl`.

**`pg_upgrade` carries relation files only.**  `scripts/pg_upgrade_plexaridb.sh`
runs it and carries the store directory too
(`test/tap/t/046_pg_upgrade_store.pl`; `bash scripts/ci/upgrade-matrix.sh`
across versions).  A database that lost its store refuses rather than
reading empty (`scripts/check-store-missing.sh`), and no extension table
may hold a column type `pg_upgrade` refuses
(`scripts/check-upgradable-columns.sh`).

**The store's neighbor list is undirected.**  A graph view's
`get_neighbors` returns both directions; a directed algorithm uses
`get_directed_neighbors` (`src/include/graphview.h`).

## Verify

```bash
./test/run_regress.sh plexaridb_graph_store plexaridb_graph_tam_skeleton \
    plexaridb_count_store plexaridb_delta_overflow
./scripts/ci/isolation.sh            # store_*, tam_*, delta_* specs among them
bash scripts/ci/tap.sh               # recovery, replica, format and upgrade tests
./docker-dev.sh check                # the gate
```

A format, recovery or upgrade change also runs
`bash scripts/ci/upgrade-matrix.sh`, and `bash scripts/ci/build-matrix.sh`
for the assertion build.

## Further reading

- `docs/src/content/docs/operations/graph-store.md` - rebuilds, pins, errors
- `docs/src/content/docs/operations/upgrades.md` - the upgrade procedure
- `docs/src/content/docs/contributing/glossary.md` - the store's words
