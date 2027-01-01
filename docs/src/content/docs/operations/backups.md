---
title: Backups, PITR & replication
description: Standard PostgreSQL backup tooling works unmodified. What extension state lives where, projection files, the graph store's journal, and the post-restore checklist.
sidebar:
  order: 2
---

PlexariDB keeps its data in PostgreSQL. The graph's tables (`pdb_nodes`,
`pdb_edges_topology` and `pdb_edge_payload`) use an access method whose rows
live in the graph store, a directory of files under the data directory
(`$PGDATA/pdb_csr`). The store's writes go through the WAL stream, and a
backup that copies the data directory copies the store with it. **A
PostgreSQL physical backup needs no change for PlexariDB.** A load by
the benchmark loader is the exception, because the WAL does not carry what
its store build takes in ([Known Issues](/reference/known-issues/#a-graph-loaded-by-the-benchmark-loader-is-not-on-a-standby-or-in-an-older-backup)):
take a new base backup after it. In 0.3.2 and earlier the same held for a load through
[`pdb_nodes_staging`](/reference/known-issues/#loading-through-pdb_nodes_staging-in-032-and-earlier). The test
suite takes backups two ways. With `pg_basebackup`, in the replication
and recovery tests. And with pgBackRest: a full backup, an incremental
one after the store is rebuilt, a restore in place (`--delta`) to a named
restore point through archived WAL, and a restore of the full backup
alone (`test/tap/t/080_pgbackrest_restore.pl`). WAL-G, Barman and the
backup paths of the CloudNativePG and Crunchy PGO operators copy the
same directory and WAL, and none of them is tested with PlexariDB.
`pg_dump` carries the extension and the graph's nodes, relationships and
named graphs, not yet everything the graph holds: see
[logical backups](#logical-backups-pg_dump).

There is no proprietary PlexariDB backup orchestrator, deliberately: shipping
one would duplicate the PostgreSQL tooling you already run and add a
component to operate for no benefit. Use the tooling you already have. What
this page adds is the map of which extension state lives where, so your
restores are complete and
your post-restore steps are known in advance.

## What a PostgreSQL backup captures

Everything durable, automatically:

- **Graph data** — `pdb_nodes`, `pdb_edge_payload` and the topology table
  `pdb_edges_topology` (the `pdb_edges` view reads these two), and
  everything created via Cypher or SQL.
- **The graph store** — `$PGDATA/pdb_csr`, or the directory
  `plexaridb.store_directory` names: the only copy of the graph's nodes and
  relationships, since the three tables' rows live there. A physical backup copies it with
  the data directory; see
  [the store's journal and recovery](#the-graph-stores-journal-and-recovery).
- **Indexes** — B-tree, GiST, GIN, and HNSW vector indexes (rebuilt from WAL
  like any index).
- **Catalog/auxiliary tables** — the graph registry (`pdb_graphs`,
  `pdb_node_graphs`), the scope table `pdb_edge_scope`, the counts
  (`pdb_label_counts`, `pdb_edge_type_counts`) and the edge-type catalog
  `pdb_edge_types`; maintained by triggers and restored as regular rows.
- **Mapped Graph state** — registrations and the change log
  (`pdb_mapped_change_log`).
- **Audit log** — `pdb_audit_log`.

## What a backup may leave out

### Projection files

Each [projection](/concepts/projections/) is one `.bin` file in the
directory `plexaridb.projection_dir` names. The default is
`plexaridb_projections` under the data directory, so a physical backup
copies the files. A projection is frozen when it is built, and a restored
one holds what it held at backup time. After a restart the files are
re-adopted on first use. Operational consequences:

- If you point `plexaridb.projection_dir` outside the data directory, your
  backup tool does not copy it. That loses nothing durable: a projection is
  derived from the graph, and `pdb_projection_create` rebuilds it.
- A streaming standby receives no projection built after its base backup.
  Build the projections a promoted node needs as part of failover, and
  never copy the files between nodes.
- `pdb_projection_reclaim_orphaned_slots()` frees registry slots whose files
  have disappeared.

### Superseded store versions held for parallel workers

A transaction that may run a parallel plan keeps the graph store version it
first read open for its workers. When a build replaces that version, the old
file is hard-linked in `pdb_csr/` under a `pgsql_tmp_pdb_*` name until the
transaction ends. Base backups (`pg_basebackup` and the tools built on it)
skip every `pgsql_tmp` name, so they never copy these links. A crash or
restart can leave links behind. They are removed when the database's store
is first used afterwards, and the server log counts them ("removed N
superseded graph store version link(s)").

### Shared-memory and cached algorithm state

Cached algorithm results are gone after any restart, restore, or failover,
and are recomputed on demand by re-running the algorithm. The graph store is
not cached state: its files are the topology, a restart maps them again, and
a restored or promoted node replays its journal (see
[the store's journal and recovery](#the-graph-stores-journal-and-recovery)).

## WAL considerations

- **Nothing extension-specific is required for physical backup/PITR.**
  PlexariDB writes ordinary heap and index WAL records, and the graph store
  adds records of its own (a custom resource manager, PostgreSQL 15 and
  later) that a standby's redo appends to its journal. `wal_level = replica`
  is sufficient for pgBackRest/WAL-G/streaming replication.
- **`wal_level = logical` is required only if you use the WAL-apply pipeline**
  (the trigger-free Mapped Graph capture path). That pipeline creates a
  logical replication slot, one per database, named
  `pdb_apply_<dbname>` by default (`plexaridb.wal_apply_slot_name` sets the prefix).
- **Replication slots are not part of a base backup**, and PITR does not
  restore them. After a restore, the WAL-apply background worker recreates
  its slot idempotently on first iteration — but any source-table changes
  between the restore target and "now" were never captured. Run a full
  refresh of each mapped graph after PITR (step 4 below).
- **Slot retention is the usual hazard**: if the WAL-apply worker is wedged,
  `confirmed_flush_lsn` stops advancing and WAL accumulates without bound.
  Monitor `pdb_wal_apply_status()` (`slot_lag_bytes`) and
  `pdb_wal_apply_health_check()`, and alert before the disk fills. The same
  risk applies to a restored cluster where you re-enable
  `plexaridb.wal_apply_enabled` but the worker cannot connect.

## pgBackRest

No PlexariDB-specific configuration:

```ini
# /etc/pgbackrest.conf
[global]
repo1-path=/var/lib/pgbackrest
repo1-retention-full=4
repo1-cipher-type=aes-256-cbc
repo1-cipher-pass=<long random string>

[plexaridb-prod]
pg1-path=/var/lib/postgresql/16/main
pg1-port=5432
```

```bash
sudo -u postgres pgbackrest --stanza=plexaridb-prod stanza-create
sudo -u postgres pgbackrest --stanza=plexaridb-prod --type=full backup
sudo -u postgres pgbackrest --stanza=plexaridb-prod --type=incr backup

# Point-in-time restore
sudo -u postgres pgbackrest --stanza=plexaridb-prod \
    --type=time --target='2026-06-01 14:23:00+00' restore
```

Then run the [post-restore checklist](#post-restore-checklist).

## WAL-G

```bash
# postgresql.conf
archive_mode = on
archive_command = 'wal-g wal-push %p'
restore_command = 'wal-g wal-fetch %f %p'

# Environment for the postgres user
WALG_S3_PREFIX=s3://my-bucket/plexaridb-prod
AWS_REGION=us-east-1
WALG_COMPRESSION_METHOD=brotli
WALG_DELTA_MAX_STEPS=6

# Full backup (cron)
wal-g backup-push /var/lib/postgresql/16/main

# Restore to latest
wal-g backup-fetch /var/lib/postgresql/16/main LATEST
```

## Operator-managed backups (CloudNativePG, Crunchy PGO)

Both operators handle backups at the cluster level; PlexariDB tables ride
along like any other table. The prerequisite is the one from
[Deployment](/operations/deployment/): the extension must be built into the
PostgreSQL image the operator runs. Neither operator is tested with
PlexariDB; the example shows the shape of the configuration. A
CloudNativePG example:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: plexaridb-prod
spec:
  instances: 3
  imageName: ghcr.io/yourorg/postgres-plexaridb:16   # extension baked in
  postgresql:
    shared_preload_libraries:
      - plexaridb
  bootstrap:
    initdb:
      postInitTemplateSQL:
        - CREATE EXTENSION plexaridb;
  backup:
    barmanObjectStore:
      destinationPath: s3://my-bucket/plexaridb-prod
      s3Credentials:
        accessKeyId:
          name: aws-creds
          key: ACCESS_KEY_ID
        secretAccessKey:
          name: aws-creds
          key: SECRET_ACCESS_KEY
    retentionPolicy: "30d"
```

(Managed cloud services like RDS/Aurora would back PlexariDB data up the same
way — but they cannot run the extension in the first place; see
[Managed PostgreSQL](/operations/deployment/#managed-postgresql-rds-aurora-cloud-sql-azure).)

## Logical backups (pg_dump)

`pg_dump`/`pg_restore` follow the standard extension semantics: the dump
records `CREATE EXTENSION plexaridb` rather than the extension's internals, so
the target cluster must have the **same or newer** extension version
installed before restore. Your own tables dump as usual.

`pg_dump` skips the data of an extension's tables unless the extension
marks them, so the graph travels through one marked table,
`plexaridb.pdb_graph_dump`.  Reading it streams the graph from the dump's
snapshot; writing it, which is what a restore does, writes the graph back.
Plain, custom and directory dumps, `pg_restore -j`, and plain dumps of
`--inserts` statements all restore it, and a materialized view over Cypher
refreshes on the restored graph.  `test/tap/t/074_graph_dump_roundtrip.pl`
compares each restore with its source: every node and relationship row
with its graph and default-graph membership, the named graphs and their
memberships, the relationships' named-graph rows, the departure marker,
the property graphs, the relationship types and their ids, the label
counts, each graph's Cypher counts, PageRank, BFS, the triangle count and
such a view.

- **What it carries**: the named graphs with their ids; the SQL/PGQ
  property graphs (`pdb_property_graphs`); every relationship type, with
  the role each is charged to; every node (labels, properties as they are,
  `tenant_id` and owner properties included, timestamps, its home graph,
  whether it is in the default graph) and its named-graph memberships; and
  every relationship (ids, properties, weights, its home graph).  The id
  sequences, the graph ids' included, are set past every restored id.
- **Derived, then compared**: a relationship's named-graph rows and
  whether it is in the default graph follow from its ends.  The restore's
  own triggers derive them, and the restore is refused unless what they
  derived equals what the dump carried, both ways; so is a node whose
  graph or default-graph membership is not the dump's, and a departure
  marker (the default graph marked as one some row has left) that is not
  the source's.  The counts, the full-text documents and the store are
  rebuilt from the rows; run `SELECT plexaridb.pdb_graph_store_build()`
  after the restore if the janitor is off.
- **Registered graphs travel, and come back unverified.**  A graph
  registered over your own tables (`pdb_mapped_graph_create`, topology
  mode) is carried with its registration: its owner by role name, each
  source, anchor view and key type by schema and name, its node map, and
  the changes no refresh had applied yet, which are not replayed: the
  first refresh reads each logged key's row from the table as it is then.
  The restore resolves each name in its own schema, never through the
  search path, and refuses a source in a system schema or the extension's,
  a relation of another kind than the dump's, a table that belongs to an
  extension, and an anchor view over anything but the source's columns
  the graph reads (`test/sql/plexaridb_graph_dump.sql`).  Create the roles
  first (`pg_dumpall --roles-only`): a missing owner refuses the restore,
  and so does a source table the restore left out (`-t`, `-n`,
  `--exclude-table`), named.
  Until a superuser runs
  `SELECT * FROM plexaridb.pdb_mapped_graph_verify('mygraph')` nothing
  syncs the graph, no worker refreshes it and no topology value is read;
  a copying graph's rows read as restored, so a materialized view over
  them refreshes at the end of `pg_restore`, and one over a topology
  graph's values does not.  The verify checks each source, anchor and key
  type again, the owner's privileges and the row-security conditions a
  registration holds, and compares each source's keys with the node map
  both ways; it reports every mismatch and changes nothing, or marks the
  graph verified (`test/tap/t/074_graph_dump_roundtrip.pl`).  It lists
  each source's registered name beside the table it now reads, so a
  source renamed since the dump, or a name the dump chose, is in plain
  view.  Every sync runs as the owner the dump names, so an owner that is
  a superuser or bypasses row security is reported until you accept it
  with `p_privileged_owner => true`.  The verify does not compare labels,
  relationship endpoints, which node each key maps to (only that the keys
  match), or a copying graph's values: run `pdb_mapped_graph_refresh` to
  rebuild all of those from the tables.  When the WAL apply worker
  follows the database, its replication slot does not
  travel, so the verify asks for `pdb_mapped_graph_verify('mygraph',
  true)`, which rebuilds the graph from its tables.  A data-only restore
  into a database whose change-log triggers are enabled logs each
  restored source row again; the refresh reads them by key, so the extra
  entries change nothing.  Session graphs are never carried.
- **Settings and privileges of the database itself do not travel** when you
  restore into a database you created: what was set with `ALTER DATABASE ... SET`
  or `ALTER ROLE ... IN DATABASE ... SET`, and `GRANT` and `REVOKE ... ON
  DATABASE`.  Give them to the new database before anyone connects to it: a
  role that only such a setting confines, `plexaridb.allowed_labels` for
  example, is not confined in the new database until you set it there.  In
  `psql`, `\drds` lists the settings and `\l` the privileges.
- **The extension's other tables** each have a decision, recorded in
  `sql/dump_manifest.toml`, and `test/tap/t/075_dump_manifest_roundtrip.pl`
  restores every carried table in each dump format and compares it with
  its source.
  - **Carried**: what you registered or configured and nothing else
    depends on at load time.  That is user-defined Cypher functions and
    procedures, declared constraints, the full-text index registry, the
    store's column and index registries, Cypher view definitions, type
    schemas, annotations, snapshots, id generators, algorithm limits and
    error codes you added or changed, expiry policies, rate limits and
    disconnect hooks.  Sequences travel with their tables, so ids go on
    where they stopped.
  - **Derived again after the restore**: the full-text documents
    (`SELECT plexaridb.pdb_node_fulltext_rebuild()`) and the uniqueness
    keys (`SELECT plexaridb.pdb_graph_constraints_validate()`).  Run both
    once the restore ends.  A restored uniqueness constraint refuses a
    duplicate from the start, whichever of the graph and the constraint
    the restore loads first, unless the restore ran with triggers off
    (`--disable-triggers`, or `session_replication_role = replica`): then
    a constraint that keeps its keys in `pdb_node_unique_keys` holds fully
    only from that call on.  Until the call, no lookup uses the keys in
    that table, except after a data-only restore with `--disable-triggers`
    into the database the dump came from, or a copy of it made with
    `CREATE DATABASE ... TEMPLATE`: the restored constraint can then still
    say its keys are whole, and a lookup that trusts it can miss a
    node.  After any restore with `--disable-triggers`, make the call
    before you use the graph.  If the source already held a duplicate, the
    restore fails on the graph when the constraint was loaded first.  When
    the graph was, the constraint is restored; if it keeps its keys in
    `pdb_node_unique_keys`, as every constraint on more than one property
    does, a warning names it, and it accepts a new node that repeats a
    value of a node loaded before it.  Remove the duplicates and make the
    call: it raises on the first one left, and builds the keys once there
    is none.
    Immutability rules travel but the triggers that enforce them do not:
    run `SELECT plexaridb.pdb_enable_immutable_checks()` if the source had
    them enabled.  The same goes for auditing a table with
    `pdb_enable_audit()`: call it again for each audited graph table.
  - **Refused**: rows a dump cannot yet restore in a working state.  These
    are node embeddings with the vector index registry and the automatic
    embedding setting, external ids of nodes, and graph hooks.
    While one of these tables holds rows, `pg_dump` stops with an error
    that names the table.  To dump without them, pass the option the error
    gives, `--exclude-table-data=plexaridb.<table>`, once for each table;
    copy the rows with `COPY ... TO` first if you need them (checklist
    step 3).  A database that uses none of these dumps without the
    option.
  - **Left out**: caches, logs, session state and the identity of the
    database's store, which belong to the cluster they were made in.
- **Roles and grants do not travel.**  They belong to the cluster, not the
  database: create the roles the graph's grants, policies and
  relationship-type charges name before you restore.  A charge to a role
  the new cluster lacks is dropped, with a warning.
- **Dump and restore as a superuser.**  Reading `pdb_graph_dump` streams the
  whole graph past row security, grants and property masks, so it refuses
  every other role, one granted `pg_read_all_data` included; a role that
  is not a superuser dumps with
  `--exclude-table-data=plexaridb.pdb_graph_dump`, and the dump then
  carries no graph.  Writing it needs a superuser too, and the end row
  applies only rows that the same login wrote: restore one dump into a
  database at a time.
- **Restore into a new database.**  The restore refuses a database whose
  graph already holds a node, a relationship, a named graph, a membership,
  a property graph or a registered graph, and it checks the stream first:
  one header row, the kinds in order, an end row whose counts match, every
  graph, node, type and relationship a row names present, no graph taking
  the default graph's id or name.  Anything else refuses the restore with
  nothing written.  The restore clears the session's scope settings
  (`plexaridb.tenant_id` and the others) for its own writes, so a tenant
  set on the restoring session changes nothing; `CREATE EXTENSION` itself
  refuses under a tenant, so restore from a session without one.
- **A plain dump run without a single transaction** commits each row on
  its own, and the graph is written when the end row arrives.  A restore
  that stops before it leaves the rows aside and writes nothing; restoring
  the dump again from its start replaces them, and the janitor removes rows
  nothing has added to for a day.
- **A database copied with `CREATE DATABASE ... TEMPLATE`** has no graph
  store of its own.  Its dump fails with `the graph store of database
  "..." is missing` when its counts say it holds a graph: dump the
  template instead.  A copy of a template whose graph was empty dumps its
  relationship types alone, with a warning that it carries no node.  The
  counts do not see nodes with no label and no relationship ([Known issues](/reference/known-issues/)), so a
  copy holding only such nodes dumps as empty.
- **A dump refuses between the installation of 0.4.0 and the extension's update** in a
  database where nodes wait in `pdb_nodes_staging`
  ([Updating PlexariDB](/operations/updating/#nodes-left-in-pdb_nodes_staging)).
- **A dump refuses inside a graph projection's restriction**, which would
  narrow it to the projection (`plexaridb_graph_dump`).  A `pg_dump` session
  is never in one.

### Row security in a dump

`pg_dump` writes no policy, no row-security switch and no trigger for an
extension's own tables.  A logical dump therefore does not carry the row
security that `pdb_enable_rls` and `pdb_enable_user_isolation` set up on
the graph's tables, nor any policy you wrote on them yourself.  Privileges
granted on the graph's tables do travel, `pdb_grant_tenant_access`'s among
them.

What the dump does carry is `plexaridb.pdb_rls_record`, the table in which
those two calls record what they set up: their arguments, and the names of
the policies and triggers they left.  A restored database whose catalog
lacks anything its record names is **locked**: every read and write of the
graph, through SQL, Cypher, Bolt or any graph function, is refused to every
role but a superuser, roles with `BYPASSRLS`
included, with the error `row security recorded for this database is not
in force`.  To lift it, as a superuser:

```sql
SELECT * FROM plexaridb.pdb_rls_reapply();
```

It runs the recorded calls again with their recorded arguments and returns
what is still missing; no row means the graph is open to its policies
again.  Then recreate any policy of your own on the graph's tables: those
were never recorded, so the lock does not wait for them.
`plexaridb.pdb_rls_record_unmet()` lists what the record names and the
catalog lacks.  `test/tap/t/072_rls_record_restore.pl` restores plain,
custom and directory dumps and checks each step against the source's
catalog and a tenant's answers.

- **Restoring a confined database needs a superuser**, to run
  `pdb_rls_reapply()`.
- **A dump needs read access to `pdb_rls_record`**, which the extension
  grants to no role: dump as a superuser or as the extension's owner.
- **A restore that leaves out the record's data carries no lock.**
  `--schema-only`, `-n` or `-t` that omit `plexaridb.pdb_rls_record`, or
  `--exclude-table-data` naming it, restore a database with an empty
  record and no confinement.  After such a restore, run the source's
  `pdb_enable_rls` and `pdb_enable_user_isolation` calls again before any
  tenant connects.
- **In an emergency**, `pdb_rls_record_forget('rls')`,
  `pdb_rls_record_forget('user_isolation')` and
  `pdb_rls_record_forget_all()` (superuser only, written to the server log)
  drop a record, which lifts its lock and leaves the graph open to whatever
  its grants admit.
- **A subscription owned by a non-superuser stalls on a locked
  subscriber.**  Logical replication's apply worker writes as the
  subscription's owner (PostgreSQL 16 and later, or as each table's owner),
  so on a subscriber restored from a dump its writes to the graph are
  refused, and the subscription retries until a superuser runs
  `pdb_rls_reapply()` there.

Physical backups (`pg_basebackup`, pgBackRest, WAL-G) copy the catalogs,
policies included, and are not affected.

### Disconnect hooks and rate limits in a dump

The disconnect hooks (`pdb_on_disconnect`, `pdb_on_session_disconnect`) and
the rate limits (`pdb_set_rate_limit`) are kept in tables of the extension
that are marked for `pg_dump`, which therefore writes their rows.  Each row names its role by
identifier.  A live role's row is written as the role's name and restored by
name.  A dropped role's row is written as a bare number, which the target
cluster may have given to another role.

- **A disconnect hook runs only in the cluster where it was registered.**
  Each hook carries that cluster's system identifier.  A hook restored into
  another cluster, or carried by `pg_upgrade` (which gives the new cluster an
  identifier of its own), runs for no one, and is removed when the next Bolt
  session ends.  Register hooks again after a move or an upgrade.  A restore
  into the same cluster keeps them.
- **A rate limit applies after a restore or an upgrade**: a limit is a
  restriction, so it is kept.  A dropped role's limit or logged queries
  could bind to whichever role holds its number in the target, which costs
  that role queries and grants it nothing.  Run `pdb_rate_log_cleanup()`
  before a dump; it removes the rows of dropped roles.

`test/tap/t/070_disconnect_hooks_restore.pl` is the proving test.

### Federated sources and their credentials in a dump

A federated source (`pdb_federated_connect`) is a foreign server,
`pdb_fed_<name>`, on the foreign-data wrapper `plexaridb_federated`, and
its credential is a user mapping, as with `postgres_fdw`.  No PlexariDB table
holds either.

- **`pg_dump` writes the servers and user mappings like any others**, the
  mapping's password included, in plain text.  Only the mapped role and a
  superuser read it in the live database (`pg_user_mappings`), but anyone
  who reads the dump reads it.  Keep dumps where you keep passwords.
- **`DROP EXTENSION plexaridb` needs `CASCADE` while any source exists**:
  the servers depend on the wrapper.  Disconnect the sources first
  (`pdb_federated_disconnect`) to keep a drop from taking them silently.
- **The server's owner can change its URL**, and a role presenting its
  credential then sends it to the new address.  That is the same trust
  `postgres_fdw` asks: grant USAGE on a server only to roles that trust its
  owner.
- **`pdb_federated_connect`'s text reaches the statement log** when
  statement logging is on, password included.  Register a credential with
  `CREATE USER MAPPING FOR CURRENT_USER SERVER pdb_fed_<name> OPTIONS (user
  '...', password '...')` from a client that binds it as a parameter, or with
  statement logging off for the call.

`test/sql/plexaridb_federated.sql` is the proving test.

### The audit log and its chain in a dump

The audit log (`pdb_audit_log`, its partitions and its id sequence) belongs
to no extension, so `pg_dump` writes it as ordinary tables, partitions made
at run time included.  The enterprise extension's chain state goes with it:
the per-shard heads, the shard count, the seals and the reset record.  The
restore runs `CREATE EXTENSION plexaridb_enterprise` before the dump
creates the log, so it warns that the audit log does not exist; in a
restore that warning is expected.  The dump then loads the rows with the
hashes they had, and creates the chain trigger after them.  The restored
chain verifies, and the next audit row links to the tip the source had.
`test/tap/t/071_enterprise_audit_restore.pl` restores such a dump with
`ON_ERROR_STOP` and checks each of these.

Run the restore as a superuser: it writes the extension's own tables, and
creating the chain trigger needs the right to run its function.

A `--data-only` restore into a database whose chain is already attached is
not supported.  The target already holds head rows, so copying the
source's heads fails on their key.  Unless triggers are disabled, the chain
trigger also links every copied row into the target's chain.  Restore
into an empty database instead.

An emergency-access marker that was open in the source is still open in
the restored database, and `pdb_break_glass_report()` lists it.  The
marker records its opener by role identifier.  A restore into another
cluster gives roles new identifiers, so there the opener can no longer
close the marker.  After such a restore, have an administrator review
each open marker and close it with `pdb_break_glass_close()`.

### SIEM endpoints in a dump

With the enterprise extension, `pg_dump` writes the registered SIEM
endpoints, each one's delivery cursor and the delivery log.  They hold no
key: the forwarding worker keeps each endpoint's key outside the database.
They do hold the endpoint URLs as written, so a token placed in a URL's path
is in the dump in plain text, and the delivery log holds the error text each
sink answered with, which can quote parts of an audit event.

The dump does not write which endpoints the database forwards to.  So after
a restore every endpoint is there and none is forwarded to: **audit
forwarding stays stopped until an administrator confirms each endpoint**
with `pdb_siem_confirm_endpoint(name, url, cursor)`, choosing to resume at
the endpoint's cursor (`'keep'`) or to start at the end of the restored audit
log (`'now'`).  This keeps a restored copy of production from sending its
audit events to production's SIEM.  The same holds in a database copied with
`CREATE DATABASE ... TEMPLATE`.  A physical backup is different: restored, it
is the same database as far as PostgreSQL can tell, and its endpoints keep
forwarding.  An in-place `pg_upgrade` is expected to keep them confirmed
as well, since it carries the tables' files and the database's identifier;
no test covers that yet, so read `pdb_siem_status()` after an upgrade.  A
logical-replication subscriber's endpoints are unconfirmed unless
`pdb_siem_confirmed` is itself published: do not publish it, nor the other
SIEM tables.
`test/tap/t/078_enterprise_siem_restore.pl` restores such a dump, in the
plain format and with `pg_restore -j`, and checks what arrives, that nothing
is forwarded before a confirmation, and what each choice then sends.

### The audit chain's trigger after a restore

With the enterprise extension, `pdb_audit_chain_trg` hashes each audit row
and is enabled always, so it also fires in a session whose
`session_replication_role` is `replica`.  A restore with `--disable-triggers`
ends with `ALTER TABLE ... ENABLE TRIGGER ALL`, which leaves it enabled for
ordinary sessions only.  `pdb_audit_verify()` then reports `unguarded`, and a
seal or a chain reset is refused, until you run this as a superuser.  The
first statement creates the audit log where there is none and changes
nothing where the restore brought it:

<!-- example: needs extension plexaridb_enterprise -->
```sql
SELECT plexaridb.pdb_audit_log_create();
SELECT plexaridb.pdb_audit_integrity_attach();
```

## Streaming replication

No special configuration, but make the standbys again after a load by the benchmark loader,
whose store build the WAL does not carry
([Known Issues](/reference/known-issues/#a-graph-loaded-by-the-benchmark-loader-is-not-on-a-standby-or-in-an-older-backup)). Physical streaming replication, logical
replication, and `synchronous_commit` settings behave exactly as documented
for PostgreSQL. Extension-specific notes:

- Install the same `plexaridb.so` (and any other extension library you load) on
  every replica — a promoted replica without the binary cannot serve graph
  queries, and with preload configured it will not start at all.
- Projection files do not replicate. A promoted standby has the
  projections its base backup copied, as they stood then; rebuild the ones
  your workload reads (`pdb_projection_create`) as part of failover.
- Read-only replicas can serve read-only Cypher (`pdb_cypher` MATCH/RETURN)
  like any read-only SQL.

## The graph store's journal and recovery

The graph store (`$PGDATA/pdb_csr`, or `plexaridb.store_directory`) is
the only copy of the graph's nodes and relationships: the graph's tables are
access-method tables over the store's files.
A backup that leaves the directory out loses the graph. Its recovery
runs in tandem with PostgreSQL's:

- Every node and edge write is appended at commit to the store's journal
  (`plexaridb_graph_store_<db>_<graph>.delta`, rolled into retained
  segments `.delta.<seq>` past `plexaridb.csr_journal_segment_mb`,
  default 64). Each entry carries the committing transaction id, the
  position of its WAL record and a checksum. Only the primary decides
  when the journal rolls, and it writes a WAL record of each roll;
  recovery and standbys roll where those records say, whatever their own
  `csr_journal_segment_mb`, so a journal position names the same entry
  on a primary, its standbys and a restored backup
  (`test/tap/t/083_journal_roll_replay.pl`).  A `TRUNCATE`'s roll is
  marked as one in its record, and a standby or a recovery that replays
  it empties its store as the `TRUNCATE` emptied the primary's (the same
  test).
- A store base file names the journal position it was built from.
  A build never truncates the journal: the new base records the position it
  consumed up to, and the entries before it become history that only an
  older base backup needs. A minor fold (`plexaridb.segmented_store`) frees
  no journal: the entries it took are kept until the next build.
- A base backup copies the base and the journal as ordinary files. On
  the restored server, the first use of the store replays the journal
  entries after the base's position **under the recovered commit log**:
  entries of transactions the recovery never saw commit are skipped,
  and entries from beyond the recovered timeline (after a point-in-time
  recovery target) are cut from the file. No rebuild happens; the
  topology is exactly the one the recovery target admits.
- A streaming standby receives the same entries through the extension's
  WAL records: redo appends them to the
  standby's own journal, and the standby's reads see the primary's
  writes after the backup.

Two settings size the history, the way `wal_keep_size` sizes WAL:

| Setting | Default | Meaning |
|---|---|---|
| `plexaridb.csr_journal_segment_mb` | 64 | the active journal rolls into a retained segment past this size |
| `plexaridb.csr_journal_keep_mb` | 1024 | retained history kept below the live base's position; older segments are deleted oldest-first once the total exceeds it |

A standby's redo writes the journal entries and the property bytes they
name without a flush per record. It flushes both at a cadence instead:

| Setting | Default | Meaning |
|---|---|---|
| `plexaridb.csr_redo_flush_records` | 10000 | journal entries redo writes between flushes |
| `plexaridb.csr_redo_flush_ms` | 1000 | the longest interval between flushes |

Redo also flushes when a restartpoint begins, before a journal segment
rolls, at the end of recovery and at a clean shutdown. A timer bounds the
last writes before an idle spell too: nothing redo writes stays unflushed
longer than `csr_redo_flush_ms`, whether or not more writes follow.

- **The side file.** Before its first unflushed write, redo records in a
  side file (`.delta.flushed`) the position it wrote from.
- **The check at restart.** After a crash, the restart reads back the
  bytes of every entry written since that position, at most one flush
  interval's worth. The journal is cut at the first entry whose bytes did
  not reach the disk.
- **When the WAL can refill the cut.** If the recovery starts before
  the cut, the WAL refills it.
- **When it cannot.** If the recovery starts past the cut, the journal
  is marked broken and the store refuses to answer, naming the reason:
  lost bytes are never served. A standby's journal is its only copy of
  the changes since its base, so the remedy there is to re-seed the
  standby from a fresh base backup.
- **After an operating-system crash.** The same holds when an
  operating-system crash may have lost entries past the file's surviving
  end. The kernel's boot id, recorded with the position, tells that case
  from a crash of PostgreSQL alone, which loses nothing. With the flush
  cadence above, it takes an operating-system crash within about a flush
  interval of a write that a restartpoint had already passed.

On the primary, every flush of the journal records how far it reached
in a second side file (`.delta.durable`). That record means three things
are on disk up to it:

- the journal;
- the property bytes its entries name;
- the WAL up to its last entry.

Every start of the server cuts each journal back to that point before
anything reads the store, whether or not recovery has WAL to replay.
Recovery then appends, from the WAL, everything committed above it. So
an entry that reached the disk ahead of its transaction's WAL never
survives a restart: that transaction was lost in the crash, and recovery
may reuse its id. Each journal segment's
header also records the last WAL position the segment before it holds,
so a crash at a segment's first entry does not make recovery append the
segment before it again. `test/tap/t/035_store_durable_point.pl` is the
proving test.

A commit does not wait for those flushes. It waits only for the WAL
flush `synchronous_commit` asks for. A background worker, the store
flusher (`plexaridb store flusher` in `pg_stat_activity`), flushes the
journal behind it, and before any checkpoint completes: it holds
PostgreSQL's checkpoint delay flags, so recovery always starts below
every entry it has not flushed, and redo refills them. Until the
flusher has flushed a database's store once, and whenever it is not
running, each commit flushes the journal itself. A commit that starts a new
segment then holds checkpoints off until its flush is done (`test/tap/t/088_journal_roll_checkpoint.pl`).

| Setting | Default | Meaning |
|---|---|---|
| `plexaridb.csr_journal_flush_ms` | 1000 | the longest interval between the flusher's flushes; it also flushes before every checkpoint |
| `plexaridb.csr_journal_flush_at_commit` | off | on (superuser): every commit flushes the journal and its property bytes itself, before its commit record |
| `plexaridb.csr_group_publish` | on | commits that reach the store together are written by one of them; off: every commit writes its own changes |
| `plexaridb.csr_group_publish_delay` | 0 | microseconds (superuser) the first of those commits waits for others before it writes |

`test/tap/t/036_store_flusher.pl` is the proving test. A stopped flusher
holds every checkpoint and no commit. Commits it never flushed survive a
crash after which the store's files are put back as they stood at its last
flush, which stands in for a lost page cache. A clean stop keeps them.
So `synchronous_commit = off` carries the same risk for graph writes as for
tables: a crash can lose the last commits, and the graph and the tables
still agree on which.

With group publish on, one commit can write another's changes. Such a
commit is as durable as one that wrote its own, and stands or falls by
its own outcome, on the primary and on a standby.
`test/tap/t/042_store_group_publish.pl` tests three cases:

- it fails the commit that wrote for another, and keeps the other's;
- it crashes after a commit that inserted no WAL itself;
- it crashes between a group's records and the commit of one of its
  members, whose transaction id recovery must not give to anyone else.

Size `csr_journal_keep_mb` to cover the interval between base backups:
a backup older than the retained history cannot be brought forward
(the store rebuilds from the heap while there is one, and refuses once
the store is authoritative). The usable window is also bounded by the
commit log: an entry whose transaction id has been frozen out of clog
cannot be judged, so a very old backup has the same horizon WAL-based
recovery has.

While a base backup is running the store deletes none of its journal
files, whatever `csr_journal_keep_mb` says. A backup tool lists the
directory first and copies the files later, and a file it listed has to
be there when the copy reaches it. The server counts a backup as running
from `pg_backup_start()` until that session calls `pg_backup_stop()` or
ends, which covers pgBackRest, Barman and scripts built on those
functions, and for as long as a walsender serves `pg_basebackup`. A tool
that copies a running server's files without either interface is not
seen; a file-system snapshot taken at one instant does not need to be.

| Setting | Default | Meaning |
|---|---|---|
| `plexaridb.backup_hold_max_mb` | -1 | the most journal a running backup may keep past `csr_journal_keep_mb`; -1 keeps whatever it takes. Past the cap the files are pruned and the server log warns that the backups then running must not be relied on; a backup that begins afterwards is held for as any other |

A session that calls `pg_backup_start()` and stays connected without
stopping the backup keeps the journal for as long as it is connected,
and so does one whose `pg_backup_start()` failed.

`test/tap/t/082_backup_hold.pl` takes a backup by hand with two store
rebuilds between its listing and its copy, at a retention of zero, and
restores it; it also covers the session that ends without stopping, the
walsender and the cap.

There is no cap by default because a capped hold can turn a slow backup
into one whose store refuses to open after the restore, and the backup
tool still reports success: only a warning, in the server log and to the
session whose write passed the cap, says so. Without a cap the cost is
disk: the journal grows for as long as the backup runs. The first time a
backup keeps files past `csr_journal_keep_mb`, the server log says so,
with how many megabytes it keeps then. Set a cap where running out of
disk would cost more than taking the backup again.

`pg_rewind --source-server` is one of the tools the server does not see.
It copies each file of the running source a megabyte at a time and opens
the file again for each piece. If the source publishes a build of its
store between two pieces, the copy of the base is the old build's
beginning and the new one's end. A base names its build at both ends, so
the rewound server refuses such a copy instead of answering from it:

```text
ERROR:  graph store base "..." is unreadable: its beginning and its end are from two different builds
```

A copy of a base that grew between the pieces is cut at the old size. The
server refuses it too, and the error gives another reason: `truncated: it
does not end in a trailer`.

- **To avoid it**, rewind from a source that is shut down
  (`--source-pgdata`): it publishes nothing. With `--source-server`, no build
  may run on the source until `pg_rewind` is done. These run one:
  - the janitor (`plexaridb.csr_janitor_enabled`);
  - the WAL-apply worker (`plexaridb.wal_apply_auto_rebuild_csr`, and
    `plexaridb.wal_apply_auto_refresh` through the mapped graphs it
    refreshes);
  - registering a mapped graph's tables, or syncing or refreshing the graph;
  - `pdb_graph_bulk_load()`, unless `rebuild_csr` is false;
  - `pdb_graph_store_build()` and `pdb_graph_store_rebuild()`.

  Turn the three settings off and reload, and do not run the rest. Then wait
  for a janitor or WAL-apply pass already running to finish: one pass can
  run several builds, and it may not see the new settings until it ends.
- **To check it**, start the rewound server and run
  `SELECT count(*) FROM plexaridb.pdb_nodes` in each database that holds a
  graph. The file is checked when a session first reads it, not by
  `pg_rewind`.
- **To repair it**, discard the rewound data directory and take a new base
  backup of the source with `pg_basebackup`. No rebuild on the rewound
  server can help: a build reads the base it replaces, and refuses it too.

Fold segments (`plexaridb.segmented_store`, off by default) and projection
files name their build at both ends too, and a torn one leaves the graph
readable:

- A fold segment copied in two parts, or one that was written over another
  base than the copy holds, is not read. Its changes are in the base already
  or come from the journal, and the next build removes it.
- A projection copied in two parts is not found, and is not listed. Create
  it again with `pdb_projection_create`.

The server log names the file and the reason in each case.
`test/tap/t/085_torn_segment_projection.pl` is the proving test.

`test/tap/t/084_store_torn_base.pl` is the proving test for the base: it
copies one with the calls `pg_rewind` makes, builds between two of them, and
starts a server over the copy.

If `plexaridb.store_directory` points outside the data directory, your
backup tool does not copy it: include that directory in the backup, or
leave the store under `$PGDATA`.

`test/tap/t/018_store_recovery.pl` is the proving test: a restored base
backup, a point-in-time recovery to a restore point, and a streaming
standby each carry the store without a rebuild (the base file's
checksum is unchanged on every recovered node).

## Post-restore checklist

Run as superuser on the restored database:

<!-- example: not-runnable a template: it names your projections and graphs -->
```sql
-- 1. Extension versions match what the application expects.
SELECT extname, extversion FROM pg_extension WHERE extname LIKE 'plexaridb%';

-- 2. The graph store needs no rebuild: its first use replays the
--    journal (see above). Projections hold what they held at backup time;
--    rebuild each one your workload needs current, with the name and
--    config it was built with:
SELECT name, node_count, edge_count FROM pdb_projection_list();
SELECT pdb_projection_create('my_projection', '{}'::jsonb);

-- 3. If the tables the dump does not carry yet were copied with COPY
--    (see "Logical backups" above), or the whole graph was copied that
--    way rather than dumped: pdb_edges is a view, so copy pdb_edges_topology and
--    pdb_edge_payload, and copy pdb_edge_types BEFORE them (the topology
--    rows' edge_type_id values are ids into that catalog, assigned per
--    database). pdb_edge_types names the role each type is charged to
--    against the edge-type quota (registered_role), which the copy writes
--    by name: create those roles first, or leave the column out of the
--    copy and the types are charged to no one. Then recount, since the
--    copy fires the count triggers on top of the copied counts:
SELECT pdb_count_store_rebuild();

-- 4. If you use the WAL-apply pipeline: the replication slot did not
--    survive the restore; the worker recreates it, but events between the
--    restore point and now were never captured. Backfill each graph:
SELECT pdb_mapped_graph_refresh('mygraph');
SELECT * FROM pdb_wal_apply_health_check();

-- 5. If the source used row security and the restore was logical:
--    the graph is locked until its row security is applied again (see
--    "Row security in a dump" above).  As a superuser, re-apply it, then
--    recreate any policy of your own on the graph's tables:
SELECT * FROM plexaridb.pdb_rls_reapply();

-- 6. If the source forwarded audit events to a SIEM (enterprise) and the
--    restore was logical: no endpoint is forwarded to until it is
--    confirmed (see "SIEM endpoints in a dump" above).  Read each url,
--    then confirm the ones this database should forward to:
SELECT endpoint_name, url, confirmed FROM plexaridb.pdb_siem_list_endpoints();
SELECT plexaridb.pdb_siem_confirm_endpoint('my_endpoint', 'https://siem.example.com/intake', 'keep');
```

## See also

- [Deployment](/operations/deployment/) — preload requirements, HA operators
- [Major-version upgrades](/operations/upgrades/) — `pg_upgrade` and the graph store's directory
- [Projections](/concepts/projections/) — what the `.bin` files contain
- [Architecture](/concepts/architecture/) — how the tables and the graph
  store answer under one MVCC snapshot
