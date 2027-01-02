# Changelog

All notable changes to PlexariDB are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Each entry under Added, Changed and Fixed names the test that proves it.

## [Unreleased]

## [0.4.2] - 2027-01-02

This release fixes three faults that could make PlexariDB return wrong or
incomplete answers, usually without an error: queries over relationships after
a rebuild of the graph store, a standby after a rebuild on its primary, and
damage in the store's journal that was read as the journal's end.  Update soon,
standbys too.

Before you restart PostgreSQL for the update, follow
[Before an update from 0.4.1 or earlier](https://docs.plexari.com/plexaridb/operations/updating/#before-an-update-from-041-or-earlier):
switch off the rebuilds that start by themselves, stop the writes, and make a
dump.  If the journal of a graph is damaged, earlier versions do not say so.
The running server can still hold all of the graph, but a rebuild or a restart
loses what comes after the damage, and after the restart this release refuses to
read the graph.  A journal that 0.4.0 or earlier went on writing after a
half-written entry counts as damaged too.

From 0.4.0 or earlier, if the server came back from a power cut or an operating
system crash and has not been restarted since, follow the steps in Known Issues
for that instead.

The steps to update are to install the new files, restart PostgreSQL and run
`ALTER EXTENSION plexaridb UPDATE` in each database.  A standby needs the new
files and a restart too, before its primary, and takes the `ALTER EXTENSION`
from it.  If the primary's graph is refused, a standby can still hold all of it:
do not make the standbys again from such a primary.
The step from 0.4.1 needs no rebuild of the graph store for right answers.  Some
queries can be slower until `pdb_graph_store_build()` has run once in the
database, on a standby too, so run it at a quiet time.  From an older version,
first read the entries of the releases in between, with their **Breaking** lines.

The update does not undo what a statement changed or deleted because of a wrong
answer.  [Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/)
says which queries were affected, and what to do on earlier versions.

### Fixed

- **Damage inside the graph store's journal was read as its end.**  If a disk
  fault changed part of the journal, the graph was read up to that place and
  returned without an error, and the next rebuild, or the recovery after a
  crash, lost the changes after it for good.  Reads and rebuilds now stop with
  an error, also when a journal file is missing or lost its end, and so do
  writes when the lost part is the journal's end.  Two losses
  on a standby are still not noticed; "A damaged journal" in the graph store's
  documentation names them.  After a crash, the recovery can repair the damage when the write-ahead log it replays
  holds every lost change.  A journal that 0.4.0 or earlier went on writing
  after a half-written entry holds such damage already, and is refused from now
  on, unless the store was rebuilt since: that rebuild lost the changes after
  the entry, and nothing shows it.
  - **Test:** `test/tap/t/097_damaged_journal.pl`.
- **A standby could answer from old totals and labels after the primary rebuilt
  its graph store.**  A count of a label, such as
  `MATCH (n:Person) RETURN count(n)`, returned the number from when the
  standby's copy of the store was made, without an error.  Some counts and
  rankings over relationships used nodes' old labels.  It lasted until a node
  was added, deleted or relabelled.  A standby promoted in that state, and a
  server restored from a base backup to a point after the rebuild, went on
  doing so, also after a restart.
  - **Test:** `test/tap/t/091_standby_reads_changes.pl`.
- **Queries over relationships could answer wrongly after a rebuild of the
  graph store.**  A count by label, such as
  `MATCH (a:Person)-[:KNOWS]->(b) RETURN count(*)`, could include relationships
  whose nodes do not have the label, and a query over two or more relationships
  that filters on a registered property could miss rows, without an error.  A
  statement that deletes or changes nodes by such a result could reach the
  wrong ones.  It could come from a rebuild after nodes were deleted, after a
  node's `node_type` changed, or after SQL added a node with a lower id, and it
  stayed after a restart.  An updated server answers correctly from its first
  start.  Some of these queries can be slower until its graph store is rebuilt;
  a standby needs a rebuild of its own, or a new base backup, for that.
  - **Test:** `test/tap/t/098_endpoint_types_rebuilt.pl`.

## [0.4.1] - 2027-01-01

This release fixes a loss of confirmed changes in 0.4.0 and earlier, after a
power cut or an operating system crash during the first write to a database's
graph.  Update as soon as you can.

If the server came back from such a stop and has not been restarted since,
some changes may be readable now and be lost at the next restart, which the
update needs, or at the next rebuild of the graph store.  Before you restart,
follow the steps in
[Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/):
switch off the rebuilds that start by themselves, make a dump with `pg_dump`,
and restore it into a new database after the update.

The steps to update are to install the new files, restart PostgreSQL and run
`ALTER EXTENSION plexaridb UPDATE` in each database.  A standby needs the new
files and a restart too, and takes the `ALTER EXTENSION` from its primary.
The step from 0.4.0 needs no rebuild of the graph store.  From an older
version, first read the entries of the releases in between, with their
**Breaking** lines.

### Fixed

- **A power cut during the first write to a database's graph could lose later
  changes.**  If a power cut, or an operating system crash, left only part of
  that write on the disk, changes confirmed after the server came back could
  be lost at the next restart or rebuild of the graph store, without an
  error.  Changes that other sessions committed while the first write was
  still being saved could be lost at the power cut itself, if the journal had
  begun a new file by then.
  - **Test:** `test/tap/t/096_new_journal_crash.pl`.

## [0.4.0] - 2027-01-01

This release removes `pdb_nodes_staging`, a table that a bulk loader could
write its nodes to.  Loads through it could lose relationships, and never
reached a standby.  A database whose loads did not use that table needs no
preparation: `pdb_graph_bulk_load` never did.

Before you install the new files, look whether nodes still wait there, in each
database:
`SELECT count(*) FROM plexaridb.pdb_nodes_staging`.  An update stops, and
changes nothing, in a database where the table holds rows.
[Updating PlexariDB](https://docs.plexari.com/plexaridb/operations/updating/)
says how to move them.  Leave them there until the new files are installed: a
rebuild with the old files takes them in, but no standby gets them.

The steps to update are to install the new files, restart PostgreSQL and run
`ALTER EXTENSION plexaridb UPDATE` in each database.  A standby needs the new
files and a restart too, and takes the `ALTER EXTENSION` from its primary.
The step from 0.3.2 needs no rebuild of the graph store.  From an older
version, first read the entries of the releases in between, with their
**Breaking** lines: 0.3.2, for one, asks for a rebuild where Cypher misses or
misnames relationships of a type.

If a load ever went through `pdb_nodes_staging`, also one that finished long
ago, your standbys and older base backups can lack its nodes, and the update
does not change that.  Take a new base backup, make the standbys again from
it, and do not promote an older one.
[Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/) has
the details.

### Removed

- **The table `pdb_nodes_staging`.**  A rebuild of the graph store
  moved its rows into the graph, but a standby never got them, and neither did
  a restore from an older backup.  Write nodes to `pdb_nodes`, or call
  `pdb_graph_bulk_load`, which never used the table.  Until
  `ALTER EXTENSION plexaridb UPDATE` has run in a database that still has rows
  there, this release refuses to rebuild its graph store, or to dump,
  restore or `TRUNCATE` its graph, so that nothing is lost.
  - **Breaking:** a loader that writes to `pdb_nodes_staging` must write to
    `pdb_nodes`; rows still in the table must be moved before the update.
    The trigger function `pdb_tenant_refuse_statement`, which only this table
    used, goes with it.
  - **Test:** `test/tap/t/095_update_waiting_nodes.pl`.

### Fixed

- **The benchmark loader could go on after a step had failed.**  With
  `LDBC_PARALLEL` above 1, `bench/load_ldbc.sh` did not notice a file that
  failed to load, or loaded in part.  When its temporary file could not be
  written or read, it could leave out a block of relationships, or save some
  without their properties, and go on.  It also went on when the old graph
  could not be removed.  In these cases it now stops with an error.
  - **Test:** `test/test_bench_harness.py`.
- **A load with `LDBC_HEAP_LOAD=0` did not reach a standby.**  The benchmark
  loader now writes the nodes to `pdb_nodes`, which a standby gets.  The default
  load still does not reach a standby or an older base backup: take a new base
  backup after it.
  - **Test:** `test/test_bench_harness.py`.

## [0.3.2] - 2026-12-31

This release fixes two ways to lose or misread relationships, and a graph that
could not be opened after a crash.  A rebuild of the graph store could drop
relationships loaded for nodes that still waited in `pdb_nodes_staging`; a load
with `pdb_graph_bulk_load` is not concerned.  Relationships of a newly added
type could be missing from Cypher's answers, or appear under another name.
A crash at the first write to a graph could make the graph unusable.

The steps to update are to install the new files, restart PostgreSQL and run
`ALTER EXTENSION plexaridb UPDATE` in each database.  A standby needs the new
files and a restart too, and takes the `ALTER EXTENSION` from its primary.
[Updating PlexariDB](https://docs.plexari.com/plexaridb/operations/updating/)
has the steps in full.  The graph store needs no rebuild, unless Cypher already
misses or misnames relationships of a type: then run
`SELECT plexaridb.pdb_graph_store_build()` once, as a statement of its own.
A standby has its own copy of the store, which that rebuild does not change.
If a standby still misses or misnames a type, run it there too, unless the
primary has taken in nodes from `pdb_nodes_staging` since the standby was made:
then make the standby again from a new base backup.

The update does not bring back relationships that a load already lost.
[Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/) says
how to repair them; read it before you load or delete anything.

### Fixed

- **A rebuild could lose relationships of bulk-loaded nodes.**  Nodes loaded
  into `pdb_nodes_staging` wait there while a rebuild cannot take them in: on a
  standby, in a read-only session, or beside an older transaction.  Such a
  rebuild dropped the relationships already loaded for them, for good.  They
  now wait with their nodes, and so do their properties.  A standby
  still loses them once the primary has taken the nodes in, and relationships
  must still be loaded after their nodes.
  [Known Issues](docs/src/content/docs/reference/known-issues.md) has both, and
  the steps that bring lost relationships back.
  - **Test:** `test/tap/t/095_waiting_nodes_relationships.pl` in the source of
    0.3.2; it went with the table.
- **A rolled-back rebuild could leave bulk-loaded nodes in the graph.**  This
  concerned only nodes waiting in `pdb_nodes_staging`, the table the benchmark
  loader fills.  When the rebuild ran in a transaction that was then rolled
  back, the nodes stayed in the graph, and one with the id of an existing node
  had replaced it.  A rebuild inside a transaction block is now
  refused while nodes wait, also one that `pdb_graph_bulk_load` or the refresh
  of a mapped graph runs: run `SELECT pdb_graph_store_build()` as a statement
  of its own to take them in.  Some ways to interrupt a rebuild outside one,
  such as a crash after the new store is in place, can still do this;
  [Updating PlexariDB](docs/src/content/docs/operations/updating.md) says what
  to do then.
  - **Test:** `test/sql/plexaridb_graph_tam_skeleton.sql` in the source of
    0.3.2; the case went with the table.
- **A crash at the first write to a graph could leave the graph unusable.**
  The server could stop between making the first file of the graph's journal
  and writing its header.  After that every read and write of the graph was
  refused, `pdb_graph_store_build()` failed too, and a restart did not help.
  The file now appears only once it is complete, and a server left in this
  state recovers at its first start with this version.  No committed change
  was in such a file.
  - **Test:** `test/tap/t/093_unfinished_journal_file.pl`.
- **Cypher could miss the relationships of a new type.**  When adding a type
  was rolled back while another role added one, it left a gap in the type
  numbers.  After a rebuild of the graph store the next new type took the free
  number, and until another rebuild `MATCH` with that type could find nothing
  and `type(r)` could be empty.  The relationships were saved, and SQL showed them.
  - **Test:** `test/tap/t/094_freed_type_number.pl`.
- **Cypher could show a new type's relationships under another name.**  When
  one transaction added a relationship type and rebuilt the graph store, and
  was then rolled back, the type's name stayed in the store.  The next new type
  took its number, and until another rebuild `type(r)` gave the old name and
  `MATCH` with the new one could find nothing.  A new type no longer takes a
  number that the store has under another name.  A standby made while such a
  name was in the store can still show it, until a rebuild on the standby.
  - **Test:** `test/tap/t/094_freed_type_number.pl`.
- **The server log no longer promises that a failed background rebuild runs
  again.**  It runs again when something next calls for one, and the message
  says how to run it yourself.
  - **Test:** `test/tap/t/044_janitor_builds_index.pl`, for the janitor's
    message.  The WAL apply worker's has no test.
- **The container image's readiness checks use the user and database that
  `POSTGRES_USER` and `POSTGRES_DB` name.**  With `PLEXARIDB_BOLT=open`, each
  start logged `role "root" does not exist`.  With another `POSTGRES_USER`
  than `postgres`, the health check logged `role "postgres" does not exist`
  every 30 seconds.  The messages did no harm.  The health check does not read
  `POSTGRES_USER_FILE` or `POSTGRES_DB_FILE`, so with names given that way it
  can still log that a role or a database does not exist.
  - **Test:** `scripts/ci/runtime-image-check.sh`.

## [0.3.1] - 2026-12-30

This release fixes wrong answers with no error.  Some graph queries could leave
out changes that were already committed, on a primary, on a hot standby and on
a standby that was promoted.  A `TRUNCATE` of the graph's nodes while the graph
store was being rebuilt could be undone.

The steps to update are to install the new files, restart PostgreSQL and run
`ALTER EXTENSION plexaridb UPDATE` in each database; the graph store needs no
rebuild.  A standby needs the new files and a restart too, and takes the
`ALTER EXTENSION` from its primary.
[Updating PlexariDB](https://docs.plexari.com/plexaridb/operations/updating/)
has the steps in full.  The update does not remove a graph that already came
back after a `TRUNCATE`: see
[Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/)
for that, and do not repeat the `TRUNCATE` before you have read it.

### Fixed

- **A read could miss changes that were already committed.**  There was no
  error, and a write that found its rows this way was decided without the ones
  it missed: a `SET` or `DELETE` skipped them.  The missed changes themselves were safe.  It happened:
  - in a transaction that had already read the graph, when another session
    committed changes and the graph store was then rebuilt, which also happens
    in the background.  Several Cypher queries answered without those changes
    until the transaction ended;
  - for a moment while a rebuild finished;
  - in a session's reads after its own commit, while other transactions were
    open: they could leave out what it had just committed.
  - **Test:** `test/tap/t/038_store_publish_window.pl`.
- **A hot standby, and the server it became, could miss replicated changes.**
  On a standby, several Cypher queries answered without the changes made since
  the standby's copy of the graph store was built.  After a promotion, a
  database that had been read on the standby answered graph queries, in SQL
  and in Cypher, without the changes replicated since its first read there,
  until the store was rebuilt or the server restarted.  The changes were in
  the store's files throughout, but a write made on the promoted server in
  that time may have been decided without them.
  - **Test:** `test/tap/t/091_standby_reads_changes.pl`.
- **A Cypher query could stop with "graph adjacency is incomplete"** after a
  rebuild beside a long-running transaction, when more changes were waiting
  than `plexaridb.delta_capacity` holds.  Such a query now reads them from the store's files.
  - **Test:** `test/tap/t/038_store_publish_window.pl`.
- **A `TRUNCATE` of `pdb_nodes` during a rebuild of the graph store could be
  undone.**  The `TRUNCATE` succeeded, and that rebuild, or the next one, then
  put back the graph from before it.  Such a rebuild now fails with a
  serialization error and publishes nothing.  Run your own again.  A background
  rebuild that fails this way logs it, and may not run again until something
  else calls for a rebuild: if you had just declared an index, run
  `pdb_graph_store_build()` yourself.
  - **Test:** `test/tap/t/092_truncate_beside_build.pl`.
- **The container image's trial Bolt server starts with more settings.**  With
  `PLEXARIDB_BOLT=open` it did not see a user or a database given with
  `POSTGRES_USER_FILE` or `POSTGRES_DB_FILE`, a port given as a server
  argument, or a name with a space, and the container stopped, served another
  database, or ran without the Bolt server.
  - **Test:** `scripts/ci/runtime-image-check.sh`.
- **The Bolt server's metrics name the database for every form of connection
  string.**  The `database` label was `unknown` for a URI and wrong for a
  quoted name with a space, so a dashboard that selects on it may need a change.
  - **Test:** the unit tests in `bolt/src/metrics.rs`.

## [0.3.0] - 2026-12-28

This release fixes two ways to lose the graph.  A rolled-back `TRUNCATE` of
the graph's tables left the graph empty with no error; such a `TRUNCATE` is
now refused.  With the store flusher not running, a crash at one particular
moment could leave the graph unreadable.  The WAL apply worker, which is off
by default, no longer loses changes in the cases listed below, and no longer
holds up a shutdown.  Dropping a mapped graph takes its triggers with it.
There is also a container image, to try PlexariDB without building it.

Read the line marked **Breaking** before you update.  The steps are to install
the new files, restart PostgreSQL and run `ALTER EXTENSION plexaridb UPDATE`
in each database; the graph store needs no rebuild.  The update does not bring
back a graph that was already lost: see
[Known Issues](https://docs.plexari.com/plexaridb/reference/known-issues/).
[Updating PlexariDB](https://docs.plexari.com/plexaridb/operations/updating/)
has the steps in full.

### Added

- **A container image with each release.**  `ghcr.io/plexari/plexaridb` holds
  PostgreSQL 16, PlexariDB, pgvector and the Bolt server, for amd64 (with
  AVX2) and arm64, so trying PlexariDB needs no build.  The Bolt server that
  accepts any credentials starts only with `PLEXARIDB_BOLT=open`.
  - **Test:** `scripts/ci/runtime-image-check.sh`,
    `test/readme/check_readme.py --image`.

### Changed

- **`TRUNCATE` of the graph's tables is refused where a rollback could follow
  it.**  In a transaction block, a function or beside other statements in one
  message, a rollback left the graph empty with no error.
  - **Breaking:** run such a `TRUNCATE` on its own.  Known Issues says what to
    use where it must be able to roll back.
  - **Test:** `test/sql/plexaridb_store_subxact_state.sql`.
- **The WAL decoder is quieter.**  `pdb_logical_decoder` writes its start and
  stop messages at `DEBUG1`; at `LOG`, each pass of the WAL apply worker added
  two lines to the server's log.
  - **Test:** `test/tap/t/090_wal_apply_registration.pl`.

### Fixed

- **Dropping a mapped or topology graph takes its change triggers with it.**
  `pdb_mapped_graph_drop()` left them on your tables.  After a drop of the
  `default` graph's registration every write to its tables then failed; for a
  named graph each write raised a warning.  Triggers on a table another role
  owns stay, with a warning that says how to drop them, and no longer refuse a
  write, unless the table was renamed and registered again since, or another
  registered table has its old name.
  - **Test:** `test/sql/plexaridb_topology_default.sql`,
    `test/sql/plexaridb_mapped_graph_incremental.sql`.
- **A crash no longer leaves a gap in the graph's journal.**  With the store
  flusher not running, a checkpoint could pass the start of a new journal
  segment before that segment was recorded as durable.  A crash after the next
  segment had started then lost the one in the middle, and the graph could not
  be read.  The commit that starts a segment now holds checkpoints off until it
  is flushed.
  - **Test:** `test/tap/t/088_journal_roll_checkpoint.pl`.
- **The WAL apply worker stops when the server does.**  It could wait without
  end for the rest of a WAL record flushed in part, and a fast shutdown then
  never finished.
  - **Test:** `test/tap/t/089_wal_apply_worker_stops.pl`.
- **The WAL apply worker loses no change when it fails.**  It moved its
  replication slot before the change log rows were committed, so an error
  between the two dropped those changes, and the graph missed them until a full
  refresh.  It now moves the slot after the commit.  With
  `plexaridb.wal_apply_auto_refresh` on, it also refreshes when it starts the
  graphs whose logged changes an earlier run left unapplied.
  - **Test:** `test/tap/t/089_wal_apply_worker_stops.pl`,
    `test/tap/t/090_wal_apply_registration.pl`.
- **The WAL apply worker waits for a table to be registered.**
  With a graph already in the database, a change committed to a further table
  while its registration was running could stay out of the graph until a full
  refresh.  The worker now waits for the registration to end.  This holds at
  `READ COMMITTED`, PostgreSQL's default isolation level; in a `REPEATABLE READ`
  or `SERIALIZABLE` transaction a registration can still miss a change.
  - **Test:** `test/tap/t/090_wal_apply_registration.pl`.
- **The WAL apply worker waits for a commit to be visible.**  It could take a
  change from the WAL while its transaction still waited for a synchronous
  standby.  The refresh then read the old row, and the graph kept it until the
  row changed again or a full refresh.
  - **Test:** `test/tap/t/090_wal_apply_registration.pl`.
- **The installer runs only once it has arrived whole.**  Piped from `curl`, it
  ran line by line as it was downloaded, so a connection that broke off could
  leave an install half done, and a run that ended early, as `--update` does,
  could close with `curl: (23)` although it had succeeded.
  - **Test:** `test/tap/t/077_installer_update.pl`.
- **The installer's `--help` works piped from `curl`.**  It read the text from
  the script's file, and a piped script has none, so it printed an error.
  - **Test:** `test/tap/t/077_installer_update.pl`.

## [0.2.0] - 2026-12-27

Points now follow Neo4j's rules for coordinate systems, missing coordinates and
places off the globe, whether a query, GeoJSON or a Bolt driver makes them.
With pgvector 0.8 or later, vector and hybrid searches are no longer cut short
by an index's default settings; under a selective scope or row security they can
still return fewer rows than match.  `docker compose up` publishes its ports on
`127.0.0.1` only.

Some queries on points now give another answer or an error, and some points
stored with 0.1.0 have to be written again: read the lines marked **Breaking**
before you update.  The steps are to install the new files, restart PostgreSQL
and run `ALTER EXTENSION plexaridb UPDATE` in each database; the graph store
needs no rebuild.  [Updating PlexariDB](https://docs.plexari.com/plexaridb/operations/updating/)
has them in full.

### Changed

- **`docker compose up` publishes its ports on `127.0.0.1` only.**  They were
  published on every network interface, with a known superuser password and a
  Bolt server that takes any credentials.  `PDB_BIND_ADDRESS` names another
  address.  Docker Engine older than 28.0.0 still lets other machines on the
  same local network reach ports published there.
  - **Test:** `scripts/check-compose-loopback.sh`.
  - **Breaking:** a client on another machine can no longer connect.
    `PDB_BIND_ADDRESS=0.0.0.0` lets it, and everyone else who reaches the
    machine: set it on a network you trust only.

### Fixed

- **`point()` follows `crs` and `srid`.**  `point({x: 13.4, y: 52.5, crs:
  'wgs-84'})` made a Cartesian point without an error, so distances from it
  were measured in the plane and not in meters; `srid: 4326` had the same
  effect.  Such a point is now a WGS-84 one, equal to the one written with
  `longitude` and `latitude`.  As in Neo4j, a map with both `x`, `y` and
  `longitude`, `latitude` takes the first pair, `z` is a WGS-84 point's height
  too, and `.x`, `.y`, `.z` and `.crs` read every point.
  - **Test:** `plexaridb_geospatial`.
  - **Breaking:** `point()` refuses a `crs` or `srid` that is unknown, does not
    fit the coordinates, or comes with the other.  A point that 0.1.0 stored
    from `x`, `y` and `crs: 'wgs-84'` was stored as a Cartesian one: write it
    again.  One stored with `srid: 4326` is now measured in meters, but it
    keeps its `x` and `y`: it does not equal the point that `point()` makes
    now, and has no `latitude` or `longitude`.  Write it again too where it is
    compared or read by those names.
- **A point without a coordinate is null, and heights count.**  A null, missing
  or text coordinate was read as 0, so a node without a location was found
  near latitude 0, longitude 0.  `point.distance`, `point.withinDistance` and
  `point.withinBBox` left out `z` and `height`.  Points off the globe were
  kept as written.  These now follow Neo4j's rules; a distance on the globe
  still differs from Neo4j's by about 0.1%, from the radius each uses.
  - **Test:** `plexaridb_geospatial`.
  - **Breaking:** `point()` and the functions on points refuse a coordinate
    that is not a finite number, and `point()` a latitude past 90 or -90; it
    stores a longitude past 180 or -180 as the same meridian's within them.
    `fromGeoJSON` and `geo.centroid` make their points by the same rule, so
    `geo.centroid` refuses a GeoJSON polygon whose center is past a pole, as
    one in plain coordinates can be: GeoJSON is longitude and latitude.
    `fromGeoJSON` and `toGeoJSON` keep a height, the third number of a
    position, which they left out.  A point read from such a position has
    three dimensions, and its distance to a point without a height is null.
    `geo.centroid` does not use the corners' heights and gives a point without
    one.
    The distance between points of different systems is null, not an error.
    The `geo.*` functions and `fromGeoJSON` refuse a polygon or a position
    with a null or non-numeric part, which they skipped, and a number, a map
    or a GeoJSON geometry such as a `LineString` in place of a polygon, for
    which `geo.area` answered 0.  `geo.area` still answers 0 for a polygon of
    fewer than three points, an empty list among them.  A polygon's corners
    are taken as they are written: give one across the 180th meridian as maps
    (`{longitude: 190, latitude: 0}`) or GeoJSON, which keep the longitude, and
    not as `point()` values.  `geo.contains` finds a point in it by either
    longitude, 185 or -175.
- **A Bolt driver's point is the point that `point()` makes.**  A WGS-84
  point sent as a parameter was stored with the longitude and latitude it came
  with, so one at longitude 200 did not equal `point({longitude: 200, ...})`,
  which is at -160.
  - **Test:** `drivers/python/tests/test_driver.py`
    (`test_a_point_parameter_is_the_point_that_point_makes`).
  - **Breaking:** a point parameter with a latitude past 90 or -90 is refused.
    A point that a driver stored with a longitude past 180 or -180 does not
    equal the same point sent now: write it again.  A polygon built
    from such points as parameters can change without an error: a corner sent
    at longitude 190 is now at -170, so the `geo.*` functions read a different
    polygon.
    Send the corners of one across the 180th meridian as maps, which keep the
    longitude.
- **Rounding no longer moves the `geo.centroid` of a small polygon.**  The
  centroid of one the size of a building, far from 0, 0, could be well
  outside it.
  - **Test:** `plexaridb_geospatial`.
- **A library built over an older version's build reports its own version.**
  After an update of the source tree, `make` without `make clean` kept the last
  version's number in the library, and `pdb_version()` and
  `pdb_check_version()` answered with it.
  - **Test:** `scripts/check-version.sh`.
- **The installer refuses an x86-64 CPU without AVX2** before it replaces a
  file.  It warned and went on, and with the library preloaded PostgreSQL may
  not start on such a CPU.
  - **Test:** `test/tap/t/077_installer_update.pl`.
- **Vector and hybrid search are no longer cut short by the index.**  With an
  HNSW index and pgvector before 1.0, `pdb_vector_search`,
  `pdb_vector_search_scoped` and `pdb_ann_search` returned at most 40 rows and
  `pdb_hybrid_search` took at most 40 vector candidates, because pgvector ended
  the index scan at `hnsw.ef_search` rows; an IVFFlat index ended it after
  `ivfflat.probes` lists.  Nothing said that rows were missing.  A scope that
  few nodes pass, row security that hides most rows, a very large search with
  a small `work_mem`, and a lowered `ivfflat.max_probes` can still yield fewer
  rows than match.  pgvector before 0.8 cannot go on past the end of a scan,
  so there a search under a scope or row security, one after many deletions,
  one through an IVFFlat index, and one for more rows than `hnsw.ef_search`
  can be set to can still be cut short.  In 0.1.0 with pgvector 0.8 or later,
  `SET hnsw.iterative_scan = relaxed_order` avoids it for HNSW, within
  pgvector's limits on one scan (`hnsw.max_scan_tuples` and its memory), but
  the vector searches may then return rows out of order: sort them by
  `similarity`.  A database made with 0.1.0 keeps the old searches until
  `ALTER EXTENSION plexaridb UPDATE` runs in it.
  - **Test:** `test/sql/plexaridb_ann_search_api.sql`,
    `scripts/check-ann-reach.sh`, `test/tap/t/087_extension_update.pl`.

## [0.1.0] - 2026-12-24

The first public release: a PostgreSQL extension that adds Cypher and the Bolt
protocol and runs graph queries under the same MVCC snapshot as your SQL.
Open issues, with a workaround where one exists:
[Known issues](docs/src/content/docs/reference/known-issues.md).

### Added

- **Cypher inside Postgres, under your SQL's snapshot.**  `pdb_cypher()` runs
  openCypher over the graph tables in the calling transaction: a Cypher read
  sees what the same transaction's SQL sees, and nothing another session has
  not committed.
  - **Test:** `test/isolation/specs/cypher_mvcc.spec`.
- **The Bolt protocol.**  Neo4j's drivers connect to a Bolt server that runs
  beside Postgres and executes through the same engine.  The server is
  written in Rust (`make bolt`); every statement it sends is fixed text,
  with every client value bound.
  - **Test:** `drivers/python/tests/test_driver.py`, `scripts/check-bolt-sql-binding.sh`.
- **One install step.**  `CREATE EXTENSION plexaridb` installs the engine and
  its default modules; `scripts/load_runtime_modules.sh` loads the opt-in ones.
  - **Test:** `scripts/check-extension-inventory.sh` (what a fresh
    `CREATE EXTENSION` defines).
- **openCypher conformance**, measured against the openCypher TCK.
  - **Test:** `scripts/ci/tck-diff.sh` against `tck/baseline_pass.txt`; the
    dated report is `tck/reports/plexaridb_2026-11-21.json`.
- **Mapped graphs, in topology mode.**  A graph over your existing tables that
  reads their keys and joins without copying row values.  Cypher's writes go to the node's source
  row in your transaction: `SET` and `REMOVE` update it, `CREATE` inserts one and
  `DELETE` deletes one, and the graph follows a create or delete before the
  statement goes on.  They run as the table's owner and are checked against both
  the writer's and a definer's grants.  Relabelling nodes, `MERGE` and
  relationship writes are refused (write the tables).  Row security on a node's
  source table hides what it hides from the graph too: for a role a policy restricts,
  a hidden row's node is not counted or matched, and its relationships are gone.
  Cypher writes to a table under row security are refused; a restricted role
  not granted a source sees none of its nodes.  A query that joins one graph's
  membership does not read the source tables of other graphs that share its
  labels; [topology mode](docs/src/content/docs/concepts/topology-mode.md#the-default-graph-or-a-named-one)
  lists the reads that do.
  - **Test:** `plexaridb_topology_default`, `plexaridb_topology_join`,
    `plexaridb_topology_key`, `plexaridb_topology_writes`,
    `plexaridb_topology_rls`, `test/isolation/specs/topology_write_conflict.spec`,
    `test/isolation/specs/topology_rls.spec`.
- **Hybrid search.**  `pdb_hybrid_search` combines graph, vector and full-text
  retrieval in one query; Cypher calls SQL with `pdb_sql(...)`.
  - **Test:** `plexaridb_hybrid_search`, `plexaridb_cypher_id_in_sql`.
- **Graph algorithms**, checked against NetworkX reference answers.
  - **Test:** `plexaridb_algo_accuracy`.
- **Tenant isolation by row security.**  `pdb_enable_rls()` puts PostgreSQL row
  policies on the graph tables.  For a role its policies restrict, label
  counts, many walk shapes and many whole-graph algorithms are answered from
  the graph store over only the nodes and relationships the policies admit,
  with the answers of their SQL forms.
  - **Test:** `plexaridb_tenant_isolation`, `plexaridb_rls_store`,
    `plexaridb_rls_store_walks`, `plexaridb_rls_store_algorithms`.
- **A crash-safe graph store.**  Nodes and relationships live in store files journaled
  through PostgreSQL's WAL and recovered with it.
  - **Test:** `test/tap/t/018_store_recovery.pl`, `plexaridb_csr_wal`.
- **Neo4j import** from the CSV that APOC's `apoc.export.csv` writes.
  - **Test:** `drivers/python/tests/test_neo4j_csv_import.py`.
- **PostgreSQL 15 to 18.**
  - **Test:** `scripts/ci/compile-matrix.sh` (every C file against each
    version's headers) and `scripts/ci/build-matrix.sh`.
- **A quick start that works on a fresh volume**: `docker compose up`, and the
  README's examples run as written.
  - **Test:** `test/readme/check_readme.py`.
- **Documentation whose examples run.**  The SQL and Cypher examples in the
  guides run on a fresh install, in order, except those marked as a signature, as not runnable
  as written or as needing roles or another extension, and the JSON result
  rows they show are compared; the API reference documents every public
  function an install defines and classes the internal ones by rule; the site carries `llms.txt` and a Markdown copy of each
  page for AI agents.
  - **Test:** `test/docs/check_examples.py`, `scripts/check-reference-coverage.sh`,
    `scripts/ci/docs.sh`.
- **Write counters in Neo4j's form.**  A created node reports its labels in
  `labels_added` and its properties in `properties_set`, a created relationship
  its properties; `SET n += map` and `SET n = map` count each key they write and
  each one they remove; `MERGE ... ON CREATE` / `ON MATCH` actions count as
  their clauses do.  A label counts where the node gains or loses it.
  - **Test:** `plexaridb_cypher_mutation_stats`, every write form with the
    batched create paths on and off.
- **`CREATE DATABASE name IF NOT EXISTS`**, as in Neo4j 5, reports an existing
  database instead of failing; without the clause an existing name fails with
  "database already exists".
  - **Test:** `plexaridb_cypher_database`.
- **`pdb_semantic_expand` returns each row's `path`**, the node ids from the
  seed, and an expansion reaching more nodes than its visited table holds stops
  admitting new ones rather than running on.
  - **Test:** `plexaridb_semantic_expand` (section 7).

### Benchmarks

A self-run LDBC SNB-derived workload at SF100 against Neo4j 5.26 Community on
one host.  The record is
`bench/comparisons/ldbc_real_sf100_comparison.json`; the per-query tables, the losses and the conditions are on the
[benchmarks page](docs/src/content/docs/performance/benchmarks.md).  These are
not official LDBC Benchmark Results.

### Known limits

- The pre-built packages need the PostgreSQL minor release they were compiled
  against or a later one (15.20, 16.16, 17.12 and 18.7 at the time of writing;
  the installer checks it), glibc 2.34 or later (so not Alpine), and the OpenMP runtime
  (`libgomp1` on Debian and Ubuntu, `libgomp` on RHEL).  A build from source
  runs on the server it is built for.
- Managed Postgres services run only the extensions on their approved lists,
  so they cannot run PlexariDB today; it runs on self-managed Postgres.
  The Kubernetes manifests and Helm chart are not deployed by any test,
  and no PostgreSQL operator is tested.
- The Neo4j comparison's figures are superuser reads.  Under row security the reads the
  graph store does not answer take the row path.
- Backups, high availability and point-in-time recovery stay with Postgres's
  own tools.
