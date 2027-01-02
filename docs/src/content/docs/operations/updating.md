---
title: Updating PlexariDB
description: Moving a server to a newer PlexariDB release, new files, one restart, then ALTER EXTENSION in each database, and what the installer checks along the way.
sidebar:
  order: 7
---

Updating to a newer PlexariDB release takes three steps: install the new files, restart
PostgreSQL once, and run `ALTER EXTENSION plexaridb UPDATE` in each database that has the
extension. The installer does the first and the third. The restart is yours to schedule.

For a new major version of PostgreSQL itself, see
[Major-version upgrades](/operations/upgrades/).

## The steps

1. **Take a backup you have restored before.** See
   [Backups, PITR & replication](/operations/backups/). When you update from 0.3.2 or earlier,
   also check in each database that
   [no nodes are left in `pdb_nodes_staging`](#nodes-left-in-pdb_nodes_staging). When you update
   from 0.4.0 or earlier, and the server has not been restarted since it came back from a power cut
   or an operating system crash, [make a dump first](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes):
   the restart can lose changes that are readable now. In
   every other update from 0.4.1 or earlier, follow steps 1 to 4 of
   [this section](#before-an-update-from-041-or-earlier) before the restart, and its other steps with
   the update.
2. **Install the new files.**

   ```bash
   curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --version <new version>
   ```

   This replaces the library and the extension's scripts on disk. The running server keeps the
   library it loaded at startup, so nothing changes yet.
3. **Restart PostgreSQL.** `plexaridb` is in `shared_preload_libraries`, and a preloaded library
   is read once, when the server starts. The installer never restarts the server for you.
4. **Update the extension in every database.**

   ```bash
   curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --update
   ```

   For each database that has the extension, this runs `ALTER EXTENSION plexaridb UPDATE` and
   then `plexaridb.pdb_check_version()`. It prints one line per database and exits non-zero if
   any database was not updated. A database without the extension is left alone. It installs
   no files and restarts nothing.

**With standbys,** do steps 2 and 3 on each standby first, and then on the primary. Run step 4 on
the primary only, once the standbys have restarted: a standby is read-only, and takes the update from the primary.

**From 0.4.1 or earlier,** some queries over relationships can be slower after the update until
`plexaridb.pdb_graph_store_build()` has run once in the database. Their answers are right before that
too. Run it at a quiet time, and on each standby as well: a standby keeps its own copy of the store.

Between steps 3 and 4 the server runs the new library over a catalog that still records the old
version. Run step 4 straight after the restart.

## Before an update from 0.4.1 or earlier

These versions [do not report damage in the graph store's journal](/reference/known-issues/#in-041-and-earlier-damage-in-the-journal-is-not-reported).
The running server can still hold all of a damaged graph in memory. A rebuild or a restart loses what
comes after the damage, and a dump made later lacks it without an error. After the update, such a
graph is refused. So save it first.

If you update from 0.4.0 or earlier, and the server has not been restarted since it came back from a
power cut or an operating system crash, do not use these steps. Follow
[the ones for that case](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes) instead.

1. On the primary, as a superuser, switch off the rebuilds that start by themselves. This needs no
   restart. It does not stop a rebuild that is already running: wait until that has ended. If you
   have set either setting with `ALTER SYSTEM` before, note its value first.

   ```sql
   ALTER SYSTEM SET plexaridb.csr_janitor_enabled = off;
   ALTER SYSTEM SET plexaridb.wal_apply_auto_rebuild_csr = off;
   SELECT pg_reload_conf();
   ```

   From here to the update, do not run `pdb_graph_store_build()` or `pdb_graph_store_rebuild()`,
   even if a hint says so.
2. Stop everything that writes to the server, until the update is done.
3. Wait until the standbys have caught up. In each database that has a graph, note the figures, on
   the primary and on each standby. They should be alike, and what you expect. They do not show a lost
   change to a property.

   ```sql
   SELECT (SELECT count(*) FROM plexaridb.pdb_nodes) AS nodes,
          (SELECT count(*) FROM plexaridb.pdb_edges) AS relationships;
   ```

   If a figure is too low, changes may be lost already, and a dump of that server lacks them. Keep
   every older backup, and any standby that still has the right figures.
4. As a superuser, dump each of these databases with `pg_dump`.
   [Logical backups](/operations/backups/#logical-backups-pg_dump) says what a dump carries.
   In 0.3.2 and earlier, `pg_dump` stops if nodes wait in `pdb_nodes_staging`, and its hint asks for
   the build that you must not run.
   [Put those nodes aside](#waiting-nodes-and-the-dump-before-the-update) for the dump.
5. Update, the standbys first. After each restart, ask for the figures again.
6. If a graph is refused on the primary, with "its journal is damaged" or "the CSR journal is marked
   broken", do not make the standbys again from it. Either stop it, keep it stopped and keep its
   files, promote a standby that answers with the right figures, and run step 4 of the update there.
   Or restore the dump into a new database, as steps 6 and 7 of
   [this entry](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes)
   say. If a graph is refused only on a standby, make that standby again from the primary.
7. On the server that is now the primary, put the settings of step 1 back. If you noted a value, set
   it again instead.

   ```sql
   ALTER SYSTEM RESET plexaridb.csr_janitor_enabled;
   ALTER SYSTEM RESET plexaridb.wal_apply_auto_rebuild_csr;
   SELECT pg_reload_conf();
   ```

## With the container image

The image holds the new files, so steps 2 and 3 are a new container on the same data volume.
An image keeps to one major version of PostgreSQL. When you update from 0.3.2 or earlier, first
check for [nodes left in `pdb_nodes_staging`](#nodes-left-in-pdb_nodes_staging). When you update
from 0.4.0 or earlier, and the server has not been restarted since it came back from a power cut or
an operating system crash, [make a dump first](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes),
and write it to the host: a file left inside the container is deleted with it in step 2. In
every other update from 0.4.1 or earlier, follow steps 1 to 4 of
[this section](#before-an-update-from-041-or-earlier) before you stop the old container, and its
other steps with the update. Write those dumps to the host too.

1. Find the volume. A container started without `-v`, as in
   [Installation](/getting-started/installation/), keeps its data in a volume that Docker named,
   and a new container would start with an empty one. This prints each volume's name and where
   it is mounted:

   ```bash
   docker inspect -f '{{range .Mounts}}{{println .Name .Destination}}{{end}}' plexaridb
   ```

2. Stop the old container and remove it. Do not add `-v` to `docker rm`: it deletes a volume
   that Docker named. Until the new container uses it, `docker volume prune` deletes it too.

   ```bash
   docker stop -t 60 plexaridb
   docker rm plexaridb
   ```

3. Start the image of the new version with the options you used before, and the volume mounted
   at `/var/lib/postgresql/data`: `-v <volume name>:/var/lib/postgresql/data`.
4. Do step 4 by hand, in each database. The container does not update the extension by itself.

## Doing step 4 by hand

In each database:

```sql
SELECT * FROM plexaridb.pdb_check_version();
ALTER EXTENSION plexaridb UPDATE;
SELECT match FROM plexaridb.pdb_check_version();
```

`pdb_check_version()` compares the version built into the loaded library with the version the
database's catalog records. It returns both, whether they match, and the statement that brings
the catalog up to date. After the update `match` is true.

## Nodes left in `pdb_nodes_staging`

In 0.3.2 and earlier, a bulk load could write its nodes to the table
`plexaridb.pdb_nodes_staging`, and the next `pdb_graph_store_build()` moved them into the
graph. The benchmark loader did so with `LDBC_HEAP_LOAD=0`; `pdb_graph_bulk_load` never did.
0.4.0 removes the table. A loader of your own that uses it has to write to
`plexaridb.pdb_nodes`, a few hundred thousand nodes to a transaction, or call
`pdb_graph_bulk_load`.

The update stops, and changes nothing, in a database where the table still holds rows. Until
the update has run, 0.4.0 also refuses to build the graph store there, and to dump, restore or
`TRUNCATE` the graph, so that nothing is lost. Look before you install the new files:

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
SELECT count(*) FROM plexaridb.pdb_nodes_staging;
```

If a load ever went through this table, your standbys and older base backups can lack its
nodes, also when the count is 0 now.
[Known Issues](/reference/known-issues/#loading-through-pdb_nodes_staging-in-032-and-earlier)
says what to do about them; the update does not change it.

If the count is not 0, stop the load. Install the new files and restart (steps 2 and 3), on the
primary and on every standby, then move the nodes into the graph with the statements below, and only then update the extension. Do not
move them with the old files: a build beside an older transaction could then lose the nodes'
relationships. This does not apply to a server whose changes you are
[saving after a power cut](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes):
there, do not move them at all, and
[save them to files](#waiting-nodes-on-a-server-you-are-saving-after-a-power-cut).

First look for ids that wait more than once, and delete the rows you do not want. The next
statements would fail on such an id, or keep one of its rows without saying which:

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
SELECT node_id, count(*) FROM plexaridb.pdb_nodes_staging
 GROUP BY node_id HAVING count(*) > 1;
```

A row whose `graph_id` names a graph that has been dropped stops the next statements with an
error. `SELECT * FROM plexaridb.pdb_nodes_staging WHERE graph_id NOT IN (SELECT graph_id FROM
plexaridb.pdb_graphs)` finds them all. Set their `graph_id` to 1, the default graph, or delete
them.

Then move the waiting nodes whose id is in the graph already, and those of named graphs. The
waiting row replaces the values of a node that is in the graph. The node stays in the graphs
it is in, and joins those its row names. Compare before you run this, and delete the waiting
rows that you do not want:

- The node in the graph can be the same one with later changes, or another one that was given
  the id since the load.
- If a build was interrupted after the load, a waiting row that is not in the graph can be a
  node deleted since. These statements and the ones after them would bring it back.
- A node that only an interrupted build put in the graph is not on the standbys, and is not yet
  a member of the named graph its row names. If you delete the row, add the node to that graph
  with `SELECT plexaridb.pdb_add_node_to_graph(node_id, 'graph name')`, and make the standbys
  again from a new base backup.

Deleting a waiting row does not delete the relationships that the load wrote for it. If the
graph has the same node, keep them. If the graph has another node with that id, or none, delete
the relationships that the load wrote, and only those: the other node can have its own.

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
BEGIN;
LOCK TABLE plexaridb.pdb_nodes_staging IN EXCLUSIVE MODE;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties, graph_id,
                                 created_at, updated_at)
SELECT node_id, node_type, node_labels, properties, graph_id, created_at, updated_at
  FROM plexaridb.pdb_nodes_staging s
 WHERE graph_id <> 1
   AND NOT EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = s.node_id);
UPDATE plexaridb.pdb_nodes n
   SET node_type = s.node_type, node_labels = s.node_labels, properties = s.properties,
       graph_id = s.graph_id, created_at = s.created_at, updated_at = s.updated_at
  FROM plexaridb.pdb_nodes_staging s
 WHERE s.node_id = n.node_id;
SELECT count(plexaridb.pdb_add_node_to_graph_id(s.node_id, g.graph_id))
  FROM plexaridb.pdb_nodes_staging s
  JOIN plexaridb.pdb_nodes n ON n.node_id = s.node_id
  JOIN plexaridb.pdb_graphs g ON (g.graph_id = s.graph_id AND g.graph_id <> 1)
                              OR (g.graph_id = 1 AND s.in_default AND NOT n.in_default);
DELETE FROM plexaridb.pdb_nodes_staging s
 USING plexaridb.pdb_nodes n
 WHERE n.node_id = s.node_id;
COMMIT;
```

A transaction holds the nodes it writes in memory until it commits. If more than a few hundred
thousand are concerned, add the same range of `node_id` to the four statements after the
`LOCK`, and repeat the transaction for each range. The statement that puts the nodes into
their graphs reads all relationships again for each node of a named graph, so many such nodes
take long.

Then the others. Run this until it reports `INSERT 0 0`:

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
WITH waiting AS (
    DELETE FROM plexaridb.pdb_nodes_staging
     WHERE node_id IN (SELECT node_id FROM plexaridb.pdb_nodes_staging
                        WHERE graph_id = 1
                        ORDER BY node_id LIMIT 100000)
    RETURNING *
)
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties, graph_id,
                                 created_at, updated_at)
SELECT node_id, node_type, node_labels, properties, graph_id, created_at, updated_at
  FROM waiting;
```

The column `vector_embedding` is left out because a build did not keep it either: embeddings
belong in `plexaridb.pdb_node_embeddings`.

Last, count the labels again and write the full-text entries anew:

```sql
SELECT * FROM plexaridb.pdb_count_store_rebuild();
```

Then update the extension. `test/tap/t/095_update_waiting_nodes.pl` runs the statements above.

### Waiting nodes on a server you are saving after a power cut

This is for the
[power cut problem of 0.4.0 and earlier](/reference/known-issues/#in-040-and-earlier-a-power-cut-during-a-graphs-first-write-can-lose-later-changes)
only. On such a server, a build or a large move into the graph can lose the changes you are saving.
So save the waiting nodes to files, and put them into the new database.

As a superuser, with everything that writes stopped, save the nodes and all relationships. A dump
leaves out, with no error, the relationships of nodes that are not in the graph. `COPY` writes on
the server, as the user PostgreSQL runs as, and every user of the machine can read the files. So
choose a directory that only PostgreSQL's user can enter (`chmod 700`), and that is still there
after the update. If the database sets `plexaridb.tenant_id`, run
`SET plexaridb.tenant_id = ''` in your session first: the table refuses changes under a tenant.

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
COPY plexaridb.pdb_nodes_staging
  (node_id, node_type, node_labels, properties, graph_id, created_at, updated_at, in_default)
  TO '/path/waiting_nodes';
COPY (SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id
        FROM plexaridb.pdb_edges) TO '/path/relationships';
```

Check that both files are there, and that the first `COPY` reported as many rows as the table
holds. Then empty the table, so that `pg_dump` runs, and go on with the dump:

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
DELETE FROM plexaridb.pdb_nodes_staging;
```

After the restore, in the new database, load the nodes into a table of the same name:

<!-- example: not-runnable it reads the files saved above -->
```sql
CREATE TABLE plexaridb.pdb_nodes_staging (
    node_id bigint, node_type text, node_labels text[], properties jsonb, graph_id integer,
    created_at timestamp, updated_at timestamp, in_default boolean);
COPY plexaridb.pdb_nodes_staging FROM '/path/waiting_nodes';
```

Move them into the graph there with the statements of the section above, from the look for ids
that wait more than once to the statement you repeat until it reports `INSERT 0 0`. Then load the
relationships that the dump left out:

<!-- example: not-runnable it reads the files saved above -->
```sql
DROP TABLE plexaridb.pdb_nodes_staging;
SELECT plexaridb.pdb_graph_store_build();
CREATE TABLE plexaridb.saved_relationships (
    edge_id bigint, from_node bigint, to_node bigint, edge_type text, properties jsonb,
    weight real, graph_id integer);
COPY plexaridb.saved_relationships FROM '/path/relationships';
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight,
                                 graph_id)
SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id
  FROM plexaridb.saved_relationships s
 WHERE NOT EXISTS (SELECT 1 FROM plexaridb.pdb_edges e WHERE e.edge_id = s.edge_id)
   AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = s.from_node)
   AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n WHERE n.node_id = s.to_node);
DROP TABLE plexaridb.saved_relationships;
SELECT plexaridb.pdb_graph_store_build();
SELECT * FROM plexaridb.pdb_count_store_rebuild();
```

`pdb_graph_store_build()` is safe in the new database. Delete both files once you have checked it.

### Waiting nodes and the dump before the update

With everything that writes stopped, and as a superuser, save the waiting nodes and all
relationships to files and empty the table. `COPY` writes on the server, as the user PostgreSQL runs
as, so choose a directory that
only that user can enter. If the database sets `plexaridb.tenant_id`, run
`SET plexaridb.tenant_id = ''` in your session first.

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
COPY plexaridb.pdb_nodes_staging
  (node_id, node_type, node_labels, properties, graph_id, created_at, updated_at, in_default)
  TO '/path/waiting_nodes';
COPY (SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id
        FROM plexaridb.pdb_edges) TO '/path/relationships';
```

If both files are there, and the first `COPY` reported as many rows as the table holds, run
`DELETE FROM plexaridb.pdb_nodes_staging;` and make the dump. Keep both files with the dump, outside
a container: the dump lacks these nodes and their relationships. If the graph is refused after the
update and you restore the dump, load both files into the new database as
[the section before this one](#waiting-nodes-on-a-server-you-are-saving-after-a-power-cut) says, from "After the
restore" on.

Then load the nodes back, and go on with [the update](#nodes-left-in-pdb_nodes_staging):

<!-- example: error "plexaridb.pdb_nodes_staging" does not exist -->
```sql
COPY plexaridb.pdb_nodes_staging
  (node_id, node_type, node_labels, properties, graph_id, created_at, updated_at, in_default)
  FROM '/path/waiting_nodes';
```

## What the installer checks

- **The download.** The installer downloads from the GitHub release you name with `--version`,
  or from the latest one. It downloads the release's checksum file with the tarball and
  installs the tarball only when its SHA-256 is in that file. A mismatch, or a checksum file
  that does not name the tarball, stops the install before any file is unpacked. For a tarball
  you downloaded yourself, pass the checksum file too:
  `--package <tarball> --checksums <SHA256SUMS file>`. Without `--checksums` a local tarball is
  installed unverified, and the installer says so. Add `--check` to verify without installing.
- **The server.** A package is compiled against the newest minor releases of PostgreSQL, and
  needs that minor or a later one: a library built for 16.16 does not load in 16.15, and a
  preloaded library that does not load keeps PostgreSQL from starting. The installer compares
  the two, and looks for the system libraries the package needs (`libgomp`, the OpenMP
  runtime, is one a small system can lack; it is the only one checked where `/tmp` is mounted
  `noexec`). The packages need glibc 2.34 or later, so they do not run on Alpine. If a check fails it says what to do and
  stops before it replaces a file.
- **The restart.** `--update` compares the version of the library the server is running with
  the version of the installed files. If they differ, the server has not been restarted since
  the install: `--update` says so and changes nothing.
- **Each database.** A database whose update fails is named with the version it is left at.
  The installer goes on to the other databases and exits non-zero at the end.

`test/tap/t/077_installer_update.pl` checks the checksum cases, which release the installer
downloads from (with a stand-in for `curl`), the refusal of an older server or a missing
library (with stand-ins for `pg_config` and `ldd`), and `--update` over databases with and without the
extension, including one that cannot be updated. `test/tap/t/087_extension_update.pl` installs the
previous release's SQL, runs `ALTER EXTENSION plexaridb UPDATE`, and compares every object of the
extension with a fresh install's. Before a release is published,
`scripts/ci/release-install-test.sh` installs each of its packages on the official PostgreSQL
image and on Rocky Linux 9, restarts the server and runs a query.

## What a release carries

A release that changes the extension's SQL ships an upgrade script from the release before it,
and `ALTER EXTENSION plexaridb UPDATE` follows the scripts from the version a database is at.
A release that changes only the library ships an empty one, so the catalog's version still
matches the library's. A pre-release (`0.2.0-rc.1`) has no script to the release that follows
it, so do not try one on a database you mean to keep. There are no downgrade scripts: to go back, restore the backup from
step 1.

The optional change-capture module is not part of the extension. If you loaded it, load it
again after the update:

```bash
PDB_OPTIONAL_MODULES=cdc "$(pg_config --sharedir)"/plexaridb/scripts/load_runtime_modules.sh local <database>
```

In the container image, with `PDB_PGUSER` naming the superuser if it is not `postgres`:

```bash
docker exec -e PDB_OPTIONAL_MODULES=cdc plexaridb \
  /opt/plexaridb/scripts/load_runtime_modules.sh local <database> /opt/plexaridb/sql/modules
```
