---
title: "Known Issues"
description: "Slower paths, wrong or changed results, refusals and limits known in this release, with a workaround where one exists."
sidebar:
  order: 0
draft: false
---

PlexariDB is a preview. Each issue below reproduces against the current
code; where a statement is shown, it is the smallest one that shows it. Fixes land in the [changelog](https://github.com/plexari/plexaridb/blob/main/CHANGELOG.md);
a report that one of these is fixed, or wrong, is welcome as an issue.

The entries under [Trust and shared resources](#trust-and-shared-resources)
say where one role, tenant or client can affect others. Report any other
security problem privately: the
[security policy](https://github.com/plexari/plexaridb/blob/main/SECURITY.md)
says how to report one.

## Slower paths

These give the right answer, and take a slower path to it.

### Under row security, some reads and most algorithms read through SQL

The graph store holds every row, so under a row-security policy it answers only the reads
where it can run the role's policies on what it uses. These are:

- one hop, with a relationship type or without, `MATCH (a)-[:KNOWS]->(b)` or
  `MATCH (a)-[r]->(b:Person)`;
- a chain of hops, `(a)-[:KNOWS]->()-[:KNOWS]->(c)`, in either direction (a forward
  chain with its `ORDER BY ... LIMIT` too);
- a variable-length path, `(a)-[:KNOWS*1..3]->(c)` or `[*1..2]` (bounded or not, any
  type or one), returning its paths or its relationship lists too;
- a count or `DISTINCT` over any of these;
- a count of a whole label, `MATCH (n:Person) RETURN count(n)`, where the node policies
  are the label and tenant rules `pdb_enable_rls` writes, a membership test on the
  tenant, or the enterprise grant policies for a label whose nodes carry it alone;
- a count of every relationship of one type between two labels,
  `MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN count(*)`, where the store proves both
  labels from the type, the node policies are ones a label count is answered under, and
  nothing has been written since the store was built (`plexaridb_rls_store_walks`);
- `pdb_pagerank`, the connected components (`pdb_connected_components`,
  `pdb_component_count`, `pdb_component_sizes`), label propagation
  (`pdb_label_propagation_communities`), and betweenness and closeness centrality
  (`pdb_betweenness_centrality`, sampled too, and `pdb_closeness_centrality`), and the
  triangle and clustering measures (`pdb_node_triangle_count`, `pdb_triangle_count_typed`,
  `pdb_clustering_coefficient`, `pdb_global_clustering_coefficient`), and the cores in
  both directions (`pdb_k_core`, `pdb_core_numbers`), over the nodes and relationships the
  role's policies admit;
- the other whole-graph algorithms that read the graph store when no policy applies -- the
  community, centrality, metric, embedding, network and structure measures
  `plexaridb_rls_store_algorithms` lists and compares, where each answers as its SQL form
  does for that role and for an unrestricted caller alike.

They return the rows the SQL form returns, also for a role reached by `SET ROLE` (so a
Bolt tenant's session), and relationships written since the store was built are judged
like the rest (`plexaridb_rls_store`, `plexaridb_rls_store_walks`, the isolation spec
`rls_store_edge_overlay`). Everything else under a policy, even `USING (true)`, takes the
SQL form:

- the graph algorithms other than those above (those with no store path for any
  caller, the pair and neighbourhood measures, and traversals from one start);
- a label count under any other node policy (under the enterprise grant policies, a
  label that shares a node with another label), or once a node has been written since
  the store was built;
- a chain split at a meeting point, or a closed chain;
- any statement that writes;
- every read on a standby (TAP `013_streaming_replica`).

Hops then run as joins over the tables, and an algorithm builds its adjacency from them,
which on a large graph costs far more time and memory. Some policies also send the reads
above to the SQL form: an edge policy other than the generated one, and a node policy with
a sub-select or a function that isn't safe to run here. A membership test written as
`IN (SELECT ...)`, `NOT IN` or a correlated `EXISTS`, and a tenant function written in
`LANGUAGE sql STABLE`, are answered from the store. The full list is in
[Row security and the graph store](https://github.com/plexari/plexaridb/blob/main/docs/security/multi-tenant.md#row-security-and-the-graph-store).
`plexaridb.store_row_filter` (on by default) is the off switch for answering them from the
store.

Under a policy with a real condition, PostgreSQL also keeps the label test behind the
policy, as `@>` is not marked leakproof. A label count then reads the whole table, not the
label index.

A superuser and a role with `BYPASSRLS` keep the store. So does the tables' owner, unless row
security is forced on it, as `pdb_enable_rls` does. **Workaround:** give `BYPASSRLS` to a role that need not be confined, such as a reporting role.

### Topology mode reads each value from your table

Topology mode (`pdb_mapped_graph_create_topology()`) keeps values in the source table, so a
query that reads a value also reads that table. A filter reads every row of the label unless
it is an equality on the key or on a column the source indexes, under the conditions in
[Lookups by key](/concepts/topology-mode/#lookups-by-key); a range, a pattern
or an unindexed column reads them all. A query that reads no value
does not pay this. Its map from nodes to source keys, which a copying registration keeps too,
can be larger than the source tables. The [topology mode limits](/concepts/topology-mode/#limits)
list the rest. **Workaround:** register with `pdb_mapped_graph_create()` where read speed
matters more than avoiding a second copy.

## Errors and refusals

Most of these fail with an error. An entry says so where an answer can be wrong, or a
value arrives changed, without one.

### A database copied by `CREATE DATABASE ... TEMPLATE` has no graph

A database's graph rows live in the graph store's directory for that database, not in its
relation files, so `CREATE DATABASE new TEMPLATE old` copies the graph's tables without their
rows. The copy's first graph read or write fails with `the graph store of database "..." is
missing` (`test/tap/t/047_store_missing.pl`, `test/tap/t/063_store_lost_first_write.pl`). One
case is not caught: when the template's graph is only nodes with no label and no relationship,
the copy reads an empty graph without an error, because those nodes are in none of the counts
the check reads (`test/tap/t/063_store_lost_first_write.pl`). A major-version upgrade with
`pg_upgrade` has the same cause and its own step ([Major-version upgrades](/operations/upgrades/)). A copy of a database
that holds no graph is not affected: its first read gives it an empty store, as `CREATE EXTENSION`
gives a new database (`test/tap/t/037_store_first_base.pl`).

**Workaround:** dump the template rather than the copy, and restore it into the new database
([Backups](/operations/backups/#logical-backups-pg_dump)).  A `pg_dump` of the copy fails with
the same error (`test/tap/t/074_graph_dump_roundtrip.pl`); `pdb_graph_store_build()` cannot
help, since the copy holds no rows to build from.

### `TRUNCATE` of the graph's tables runs only on its own

`TRUNCATE plexaridb.pdb_nodes` empties the graph store at once, and you cannot undo it. So it
is refused where a rollback could follow it: in a transaction block, beside other statements in
one message, and in a function, a procedure, a `DO` block or another table's trigger
(`test/sql/plexaridb_store_subxact_state.sql`). Versions up to 0.2.0 do not refuse it, and a
rollback there leaves the graph empty with no error. On its own it runs. If it is then cancelled or
fails partway, or the server stops, the graph can be left empty.

**Workaround:** what to use instead, where it can be rolled back, depends on the graph:

- **A graph fed from your own tables** ([mapped](/concepts/mapped-graph/) or
  [topology](/concepts/topology-mode/)): remove the graph, and register the tables again if you
  want it back. Your tables keep their rows. A named graph goes with everything in it, what you
  added yourself included; `default` stays, and loses only the nodes that came from your tables
  and the relationships that touch them. Run both, in this order and in one transaction, and
  write to no other mapped graph in it. The first returns how many sources it went through,
  views and foreign tables among them: if that is fewer than the graph has, not counting tables
  you have since dropped, one kept its triggers, so roll back and try again.

  ```sql
  SELECT pdb_mapped_graph_uninstall_triggers('my_graph');
  SELECT pdb_mapped_graph_drop('my_graph');
  ```

  In 0.2.0 and earlier, a graph with change triggers that is dropped without the first step
  leaves them on your tables. Writes to a table of the `default` graph then fail until you drop
  the triggers named `_pdb_vchange_...` from it; for any other graph they raise a warning. From
  0.3.0 the drop takes them with the graph (`test/sql/plexaridb_topology_default.sql`),
  except on a table another role owns: those stay, and each write to that table raises a warning
  until its owner drops them.

  **Do not empty a topology graph with Cypher's `DELETE`: it deletes the rows of your tables.**
  A mapped graph refuses to delete its synced nodes.
- **Any other graph:** `MATCH (n) DETACH DELETE n` in Cypher, in each graph you want to empty.
  It empties the session's current graph, so look at `SHOW plexaridb.current_graph` first
  (empty means `default`), and be sure that graph is not one fed from your tables.

**If a rolled-back `TRUNCATE` has already emptied the graph** in 0.2.0 or earlier, what to do
depends on the graph. For a graph fed from your own tables, run `TRUNCATE plexaridb.pdb_nodes
CASCADE` once more, on its own so that it commits, then `pdb_mapped_graph_refresh('my_graph')`
for each such graph. The first step also deletes any node written to any graph since. It fails
while a table of yours has a foreign key to one of the graph's tables: drop that key first.
Without the `TRUNCATE`, the refresh can fail on a uniqueness constraint. Relationships you
created yourself do not come back.

For any other graph, restore a base backup from before it to a separate server, with a recovery
target. Replaying all the WAL empties the graph again, and so does a `recovery_target_time`
just before the `TRUNCATE`, because PostgreSQL stops only at the next commit or rollback.
Choose a time before the last transaction that committed ahead of the `TRUNCATE`, or a
`recovery_target_lsn` from before it, and check that the graph has its nodes. Later writes are
not in that copy.

### Relationships loaded before their nodes can be lost

The foreign keys normally refuse a relationship whose nodes are not in the graph. A loader that
turns them off (`session_replication_role = replica`, or `DISABLE TRIGGER ALL`) has to load the
nodes first. If a build of the graph store, such as the janitor's, runs when the relationships
are committed and their nodes are not, the relationships are lost, and building again does not
bring them back. See [Bringing lost relationships back](#bringing-lost-relationships-back).

### Loading through `pdb_nodes_staging` in 0.3.2 and earlier

0.4.0 removes this table, and an update stops while it holds rows:
[Nodes left in `pdb_nodes_staging`](/operations/updating/#nodes-left-in-pdb_nodes_staging) says
how to move them. `pdb_graph_bulk_load` never used it; the benchmark loader did when it ran with
`LDBC_HEAP_LOAD=0`. Where a load went through it:

- **A streaming standby never got the nodes, and neither does a restore from an older
  backup.** The write-ahead log carried the rows of the table, but not their move into the
  primary's store. A standby, or a server recovered from a base backup taken before the
  primary's build, is without the nodes, and a node the load replaced has its old values there.
  A build on such a server then loses the relationships of the missing nodes. The update does
  not change this. **Workaround:** take a new base backup and make the standbys again from it.
  Do not promote an older standby, and restore from an older backup only to a moment before the
  load.
- **An interrupted build could leave a node in the graph and in the table.** Its label count,
  full-text entry and named-graph membership may then be missing. The page above says what to
  compare before you move the rows, and how to repair these afterwards.
- **In 0.3.1 and earlier, a build on a standby, in a read-only session, or beside a transaction
  older than the load** could lose the relationships of the waiting nodes.

### Bringing lost relationships back

This is for the two sections above. Work on the primary, once the nodes are in the graph.
Stop everything else that writes relationships until you are done. A lost relationship frees
its id, and one created since can have taken it. So first look up the ids of your load in
`plexaridb.pdb_edges`, and compare `from_node`, `to_node` and `edge_type` with your data.

- **Every row that is there matches your data:** in one transaction, delete the load's
  relationships by id and insert them all again. Include the ones you still see: one of them
  can be left on one node's side only, and inserting it again is refused until it is deleted.
  This undoes later changes to the properties of those relationships, so save them first.
- **A row differs:** another relationship has probably taken that id. Do not delete it. The
  next build can refuse with "identifies two different edges", as part of the lost one can
  still be in the store. Make the graph again in a new database: load your data there, the
  nodes before their relationships, and copy over what was written to this graph since. Keep
  this database until you have checked the new one.

### A graph loaded by the benchmark loader is not on a standby or in an older backup

`bench/load_ldbc.sh` empties the graph and loads it through ordinary tables, then builds the
store from them. The write-ahead log does not carry that store. A standby, or a server
recovered from a base backup taken before the load finished, has no graph afterwards.
**Workaround:** once the load has finished, take a new base backup and make the standbys again
from it. With
`LDBC_HEAP_LOAD=0`, for small datasets, the loader of versions after 0.3.2 writes the graph's
tables directly, and both get the graph.

### A lost base file hides part of the graph

The graph store's base is the file in `pdb_csr` whose name ends in `.bin`. If that file is deleted or
lost while the server runs, new sessions can see only the changes since the last rebuild, without an
error, and a dump lacks the rest. After a restart the graph can be whole again, but if it was emptied
with `TRUNCATE` and the store rebuilt before, old nodes can come back and newer ones can be missing.
**Workaround:** never delete a file in `pdb_csr`. If one was lost, do not trust a dump made since.
Keep the files that are left, and restore the database from a backup or switch to a standby.

### A sorted query can stop with an error after nodes get another type

After nodes got another `node_type`, by an SQL `UPDATE` or by Cypher such as
`SET n:New REMOVE n:Old`, and the store was rebuilt, a query over one relationship that has a `LIMIT`
and is sorted by a property registered with `pdb_store_register_hot_property()` can stop with
`pdb_csr_topk: "..." is not a registered clean column for node type "..."`. **Workaround:** run
`SELECT pdb_count_store_rebuild();` after such a change, on the primary.

### In 0.4.1 and earlier, a standby can answer from old totals

This is fixed in 0.4.2 (`test/tap/t/091_standby_reads_changes.pl`). After a
rebuild of the graph store on the primary, by `pdb_graph_store_build()` or the background janitor, a
standby can take the totals and labels in its own, older copy of the store for current ones. A count
of a label, such as `MATCH (n:Person) RETURN count(n)`, then returns an old number. Counts and
rankings over relationships that name a label, such as `COUNT { (a)-->(:Person) }` or
`MATCH (a:Person)-[:KNOWS*1..3]->(b:Person) RETURN count(DISTINCT b)`, can use nodes' old labels.
There is no error. It lasts until a node is added, deleted or relabelled, and can begin again with
the next rebuild. A standby promoted in that state keeps it, also after a restart. The same can
happen on a server restored from a base backup to a point after a rebuild.

**Workaround:** no setting avoids it in every query. Run such queries on the primary, or run
`pdb_graph_store_build()` on the standby after each rebuild on the primary, those of the janitor
included. After you promote a standby or restore a server, run `pdb_graph_store_build()` once in
each database that has a graph. In these versions, a rebuild can itself cause the wrong answers that
the next entry describes, so first set `plexaridb.csr_build_carry_runs` to `off` on that server, as
shown there. A rebuild can also
[lose changes when the journal is damaged](#in-041-and-earlier-damage-in-the-journal-is-not-reported), so make a dump
before it, or on a standby, look whether it has as many nodes and relationships as the primary.

### In 0.4.1 and earlier, a rebuild can make queries over relationships wrong

This is fixed in 0.4.2 (`test/tap/t/098_endpoint_types_rebuilt.pl`). The graph
store records which node types each relationship type connects, and some queries use that record to
skip work. A rebuild, by `pdb_graph_store_build()` or the background janitor, could copy the record
from before, although it was no longer right. Then, usually without an error:

- a count or a ranking over relationships, such as
  `MATCH (a:Person)-[:KNOWS]->(b) RETURN count(*)`, can include relationships whose nodes do not
  have the label;
- a query over two or more relationships that filters on a property registered with
  `pdb_store_register_hot_property()` can miss rows.

A restart does not help. It can happen at a rebuild after

- nodes were deleted, also nodes that have nothing to do with the relationships. The store numbers
  the labels in the order in which it meets them, by node id, and a deleted node can change that
  order;
- an SQL statement added a node with a lower id than others, which can change the order too; or
- nodes that have relationships got another `node_type`, by an SQL `UPDATE`, or by Cypher that adds
  a label and then removes the first one (`SET n:New REMOVE n:Old`).

The rebuild itself changes no nodes or relationships. But a statement that deletes or changes nodes
by such a result, such as `MATCH (a:Person)-[:KNOWS]->(b) WITH a, count(b) AS c WHERE c > 8 DETACH
DELETE a`, can reach the wrong nodes or miss some. Neither the workaround nor an update undoes that.

**Workaround:** make a dump first, because in these versions a rebuild can also
[lose changes when the journal is damaged](#in-041-and-earlier-damage-in-the-journal-is-not-reported).
Then turn off the copying, for the whole server, and rebuild the store once in each
database that has a graph. This corrects the record, and later rebuilds keep it right while the
setting is off. They take longer on a large graph.

```sql
ALTER SYSTEM SET plexaridb.csr_build_carry_runs = off;
SELECT pg_reload_conf();
```

Then, in a new session in each database:

```sql
SELECT pdb_graph_store_build();
```

If it says that another build is in progress and this one was skipped, run it again when that build
has ended.

`ALTER SYSTEM` does not reach a standby: put the setting in the standby's own configuration, reload
it, and run the rebuild there too.

### In 0.4.1 and earlier, damage in the journal is not reported

This is fixed in 0.4.2 (`test/tap/t/097_damaged_journal.pl`). If a disk fault changes or loses part
of the graph store's journal, these versions take the damaged place for the journal's end. After a
restart, the graph is read up to that place, without an error, and the next rebuild loses the later
changes for good.

**Workaround:** none in these versions. A server that was neither restarted nor rebuilt its store
since the damage can still hold all of the graph in memory. Before you update, save it as
[the update guide](/operations/updating/#before-an-update-from-041-or-earlier) says. Later versions
refuse to read a graph whose journal is damaged, and
[A damaged journal](/operations/graph-store/#a-damaged-journal) says what to do then.

### In 0.4.0 and earlier, a power cut during a graph's first write can lose later changes

This is fixed in 0.4.1 (`test/tap/t/096_new_journal_crash.pl`). Each database keeps one journal of
its graph's changes, which the first write to the graph begins. If the power fails, or the
operating system crashes, during that first write, confirmed changes can be lost in two ways, with
no error:

- **Later.** Only part of that first write reached the disk. After the server comes back, new
  changes are saved and can be read, and then disappear at the next restart or the next rebuild of
  the graph store.
- **At once.** Other sessions committed changes while the first write was still being saved, and the
  journal had begun a new file by then. A file holds 64 MB, unless
  `plexaridb.csr_journal_segment_mb` says otherwise.

**Workaround:** [update PlexariDB](/operations/updating/). If the server came back from such a stop
and has not been restarted since, save what can still be read first. Do not restart PostgreSQL, do
not run `pdb_graph_store_build()` or `pdb_graph_store_rebuild()`, and do not switch to a standby
until you have the dump.

1. As a superuser, switch off the rebuilds that start by themselves. This needs no restart. It does
   not stop a rebuild that is already running. If you have set either setting with `ALTER SYSTEM`
   before, note its value first.

   ```sql
   ALTER SYSTEM SET plexaridb.csr_janitor_enabled = off;
   ALTER SYSTEM SET plexaridb.wal_apply_auto_rebuild_csr = off;
   SELECT pg_reload_conf();
   ```

2. Stop everything that writes to the server, and keep it stopped until the last step.
3. In each database that has a graph, look for the table `plexaridb.pdb_nodes_staging`, which 0.3.2
   and earlier have. If it holds rows, `pg_dump` stops, and its hint says to run
   `pdb_graph_store_build()`. Do not follow that hint, and do not move the nodes into the graph:
   either can lose the changes that you are saving.
   [Save the waiting nodes to files](/operations/updating/#waiting-nodes-on-a-server-you-are-saving-after-a-power-cut)
   instead.
4. As a superuser, dump each database that has a graph with `pg_dump`. If it stops and names a table
   it cannot dump, save that table's rows with `COPY ... TO`, in a directory that only PostgreSQL's
   user can enter, and dump with the option the error gives. For node embeddings name the columns, since vector search adds one that the new database
   lacks: `COPY plexaridb.pdb_node_embeddings (nid, embedding) TO ...`. In a container, write
   these files to the host: what is left inside is deleted with the container.
   [Logical backups](/operations/backups/#logical-backups-pg_dump) says what a dump carries and what
   to do after a restore.
5. Update as usual.
6. Create a new database for each dump, and at once run `REVOKE CONNECT ON DATABASE <name> FROM
   PUBLIC`, so that nobody uses it yet. Restore the dump into it, and load what you saved with
   `COPY`. If you use vector search, run `pdb_vector_setup` there and create the vector indexes again.
   Do all this even if the old database looks right: a lost change to a property, or a lost delete,
   does not show in the number of nodes.
7. Give the new database the old one's settings and privileges. A restore into a database that you
   created does not bring what was set with `ALTER DATABASE ... SET`,
   `ALTER ROLE ... IN DATABASE ... SET`, or `GRANT` and `REVOKE ... ON DATABASE`. A role that only
   such a setting confines, `plexaridb.allowed_labels` for example, is not confined in the new
   database until you set it there. In `psql`, `\drds` lists the settings and `\l` the privileges.
   Allow connections last, and then use the new database.
8. Put the settings of step 1 back, and make the standbys again from this server.

   ```sql
   ALTER SYSTEM RESET plexaridb.csr_janitor_enabled;
   ALTER SYSTEM RESET plexaridb.wal_apply_auto_rebuild_csr;
   SELECT pg_reload_conf();
   ```

   If you noted a value in step 1, set it again instead.

What was already gone is not in such a dump. Take it from an earlier backup, or load it again.

### In 0.3.0 and earlier, a rebuild can bring back a truncated graph

This is fixed in 0.3.1 (`test/tap/t/092_truncate_beside_build.pl`). If `TRUNCATE
plexaridb.pdb_nodes` runs while the graph store is being rebuilt, by `pdb_graph_store_build()`,
`pdb_graph_store_rebuild()` or a background worker, it succeeds, but that rebuild or the next one can put back the graph
from before it, with no error.

**Workaround:** [update PlexariDB](/operations/updating/). Until then, run no
`pdb_graph_store_build()` or `pdb_graph_store_rebuild()` beside a `TRUNCATE`. The background
janitor and the WAL apply worker can still start a rebuild at that moment, so count the graph's nodes after the next rebuild.

**If a graph has already come back,** the update does not remove it. What to do depends on what
was written since the `TRUNCATE`:

- **Nothing you need:** run `TRUNCATE plexaridb.pdb_nodes CASCADE` again, on its own. It empties
  every graph in the database, what was written since included, and cannot be undone. It fails
  while a table of yours has a foreign key to one of the graph's tables: drop that key first. Then
  run `pdb_mapped_graph_refresh('my_graph')` for each graph fed from your own tables.
- **Something you want to keep:** do not repeat the `TRUNCATE`. Delete the old nodes with Cypher,
  in each graph that has them, but not in a graph fed from your tables: `DELETE` there can delete
  your rows. Remove such a graph and register its tables again, as described
  [above](#truncate-of-the-graphs-tables-runs-only-on-its-own). What you added yourself to a named
  graph goes with it.

### In 0.2.0 and earlier, a crash can leave the graph unreadable

This is fixed in 0.3.0 (`test/tap/t/088_journal_roll_checkpoint.pl`). While
the background worker `plexaridb store flusher` is not running, a crash can lose a segment of
the graph's journal if the journal starts two new segments, and a checkpoint starts between
them and completes, before one commit has finished its flush. Reads then fail with the warning
`CSR journal segment ... is missing`, and `pdb_graph_store_build()` fails too. We have seen it
only in a test that forced that order.

**Workaround:** [update PlexariDB](/operations/updating/). If it has happened, stop the server
and copy the whole data directory somewhere safe before anything else, with what its links
point to (`pg_wal` and tablespaces can be elsewhere) and the store's directory if
`plexaridb.store_directory` moves it. Then restore a base backup taken before the crash that
includes the store, and replay the archived WAL and the newer WAL files from the `pg_wal` you
saved ([Backups](/operations/backups/)). Writes whose WAL is in neither place are lost, in
ordinary tables too.

### Two writers of new relationship types under REPEATABLE READ or SERIALIZABLE

Node and relationship writers at `REPEATABLE READ` or `SERIALIZABLE` both
commit on labels and types that already exist. Two that each create the
first relationship of a new type:
- of the *same* type cannot both register it: the second fails with
  `could not serialize access` (SQLSTATE 40001);
- of two different types both commit at `REPEATABLE READ`; at
  `SERIALIZABLE` one can fail with 40001 when the two names fall on one
  page of the type catalog's index, which each reads and the other writes.

**Workaround:** retry on 40001, as any `REPEATABLE READ` or `SERIALIZABLE`
transaction must.

### Algorithms that build a matrix of nodes by nodes

An algorithm that holds a nodes-by-nodes matrix stops at PostgreSQL's 1 GB allocation limit,
at about 32,000 nodes for an array of bytes, with `invalid memory alloc request size`. It is
kept on purpose: past it the matrix would outgrow most machines before any work is done.
Whole-graph algorithms that grow in step with the graph, PageRank among them, have no such
limit. **Workaround:** run the algorithm on a named graph of the part you need.

### Two sessions swapping unique values

Two transactions that each take a key the other holds deadlock, and PostgreSQL aborts
one with `40P01`. Drivers retry it as a transient error.

### What a Bolt parameter cannot carry

The server does not accept these as parameters: a statement sending one fails with
`Neo.ClientError.Statement.TypeError`, and nothing is written:

- bytes;
- `NaN` and the infinities (parameters reach the engine as JSON, which has no such
  number). **Workaround:** compute it in the query: `0.0 / 0.0`, `1.0 / 0`, `-1.0 / 0`;
- a datetime in a named time zone. **Workaround:** send it with its offset, or send
  the text and convert it in the query, `datetime($text)`.

A datetime in a named zone returned by a query reaches the driver as a map of its
fields, since the server does not resolve zone names, and `-0.0` arrives as `0.0`.

### A property cannot hold NaN or an infinity

Neo4j stores `NaN`, `Infinity` and `-Infinity` as property values. PlexariDB computes,
compares and returns them, but a write that would store one is refused with
`Neo.ClientError.Statement.TypeError`, naming the property: the properties are JSONB, and
its text form, the one `pg_dump` writes, has no such number, so a stored one could not be
restored. **Workaround:** store null, or a sentinel your application reads back.

### A map shaped exactly like a temporal value

The engine holds temporal and spatial values as maps and recognises them by their
fields, so a map of exactly those fields reaches a driver as that type: `RETURN
{year: 2026, month: 11, day: 1}`, or `properties(n)` on a node with exactly those
properties, arrives as a `Date`. A node's own properties always arrive as a map.

### Label counters when two sessions change one node

At `READ COMMITTED`, `labels_added` and `labels_removed` are counted from the labels the
statement saw when it started. When two transactions set the same label on one node at
the same time, the second waits, changes nothing and still reports `labels_added: 1`; one
that waits for the opposite change can report 0. The node's labels are right.

### Cypher forms not yet accepted

- Neo4j administration commands beyond `SHOW DATABASES / INDEXES /
  CONSTRAINTS / PROCEDURES / FUNCTIONS / TRANSACTIONS / SETTINGS`,
  `CREATE DATABASE`, `DROP DATABASE` and `TERMINATE TRANSACTIONS`:
  `SHOW USERS`, `SHOW ROLES`, `SHOW PRIVILEGES`, `SHOW RANGE INDEXES`, and
  similar. Users, roles and privileges are
  PostgreSQL's; manage them in SQL. Every `SHOW` above takes
  `YIELD ... WHERE ... RETURN ...` with Neo4j's columns. Without `YIELD` some answer in a
  form of PlexariDB's own.
- `TERMINATE TRANSACTIONS ... YIELD ...`: `TERMINATE TRANSACTIONS` answers
  Neo4j's columns but takes no `YIELD`, `WHERE` or `RETURN` after it.

### What a restricted session may `CALL` from Cypher

A session confined by row security or a role switch (a tenant login, `SET
ROLE`) may `CALL`:
- the built-in catalog procedures (`db.labels()`, `db.relationshipTypes()`
  and the other `db.*` and `dbms.*` the engine answers itself);
- the nested-Cypher entry points (`apoc.cypher.run` and its siblings,
  `pdb.cypher`, `pdb.graph_table`, `apoc.case`), which run
  their Cypher under the same confinement;
- APOC functions computed from their arguments alone;
- with no engine scope setting in force, eight graph readers that read as
  the caller and answer what the same SQL call answers:
  `pdb.betweenness_centrality`, `pdb.closeness_centrality`,
  `pdb.clustering_coefficient`, `pdb.connected_components`,
  `pdb.global_clustering_coefficient`, `pdb.node_triangle_count`,
  `pdb.triangle_count` and `pdb.triangle_count_typed`. The role needs
  `SELECT` on `pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload`
  (row security then filters what it reads). `plexaridb_tenant_isolation`
  and TAP 028 compare each with its SQL call for two tenants.

Every other procedure is refused with "not available in a restricted
session", among them:
- any graph reader while an engine scope setting (`plexaridb.allowed_labels`,
  `plexaridb.tenant_id`, an ACL predicate, ...) is in force: the readers
  read through SQL, which those settings do not reach;
- `apoc.periodic.iterate` and `apoc.periodic.commit`, by design: they run
  their arguments as SQL text;
- a procedure declared with `CREATE PROCEDURE`, which answers as a name
  nobody declared: its rows were stored with the declaration, outside any
  scope.

**Workaround:** call the SQL function, which row security confines the
same way.

### A parallel plan while another session's store build publishes

A transaction reads the store version it first scanned until it ends, and
its parallel workers read the same version: a build that supersedes it
keeps it openable for them under a `pgsql_tmp_` link until the transaction
ends. A worker still refuses with `serialization_failure` (40001) when no
link was kept for it:

- the transaction pinned its version while it could not run a parallel plan
  (`max_parallel_workers_per_gather` or `max_parallel_workers` at 0) and
  raised the setting later;
- 8 transactions in the database already hold distinct superseded
  versions (`pin_overflows` in `pdb_graph_store_info()` counts these);
- the link could not be made (the server logs why).

While a transaction holds an old version, journal pruning keeps the
segments that version needs. It keeps them past `plexaridb.csr_journal_keep_mb`
if it must, up to `plexaridb.csr_pin_journal_max_mb` more, and logs this
with the transaction's pid. Past that cap the oldest claim is dropped:
- That transaction's parallel reads after a later build refuse (40001):
  their workers find no link.
- Its own reads keep answering correctly while the journal they need is
  intact. Once that journal is pruned they refuse with 72000 ("snapshot too
  old").

It fails closed and never answers from another base
(`029_store_fold_horizon`). An idle transaction holds
its version until it ends, so set `idle_in_transaction_session_timeout` and
alert on `pinned_versions` in `pdb_graph_store_info()`; `pinned_pids` there
names the backends that hold them.  ANALYZE and autovacuum hold none
(`055_store_pin_autovacuum`).

**Workaround:** retry the transaction, or `SET max_parallel_workers_per_gather
= 0` where the janitor or another session builds while the graph is read in
parallel.

A transaction plans its graph reads serially once it has uncommitted store
writes. A parallel plan cached before the writes still runs, and ships them
to its workers, which must read them as the leader does; past
`plexaridb.parallel_ship_max_kb` (256 MB by default, superuser-only) it is
refused with `program_limit_exceeded` (54000). **Workaround:** `SET max_parallel_workers_per_gather = 0` for that
transaction, or commit the writes before the parallel read.

## Trust and shared resources

These say what a role, a tenant or a client can learn about others, hold up
or use up.

### A unique key spans its graph, whoever may read the nodes

Under row security, several tenants' nodes can share a graph, and a uniqueness
constraint spans the graph as it does a Neo4j database. So a tenant writing a key
another tenant holds gets the refusal, and learns that the key exists, though not
which node has it: the error carries no id and no value. Blocking on another
tenant's open transaction shows the same thing. **Workaround:** put the tenant in the
key, `REQUIRE (n.tenant, n.email) IS UNIQUE`, or give each tenant its own graph.

### A writer can hold up other writers' `MERGE`

A `MERGE` takes a lock per pattern key, in one of 256 stripes per graph,
until its transaction ends. Under `plexaridb.tenant_id` each tenant has
stripes of its own, so one tenant does not hold up another's `MERGE`
(`merge_tenant_stripes`). Three cases still share stripes:
- a session with no `plexaridb.tenant_id` (an administrator, or a tenant
  confined by row security alone) matches every tenant's nodes, so its
  `MERGE` waits for any tenant's `MERGE` of the stripe, and holds up every
  tenant's;
- while such a `MERGE` waits for a stripe, tenants' later `MERGE`s of that
  stripe wait behind it;
- sessions confined only by row security, with no `plexaridb.tenant_id`,
  share one set of stripes.

A role that may write nodes (INSERT and UPDATE on `pdb_nodes`) can take
many keys' locks -- through `pdb_merge_lock_node()` or ordinary `MERGE`s --
and keep its transaction open. A role that cannot write is refused the
lock. A tenant's bulk `MERGE` holds up to two locks per stripe, so size
`max_locks_per_transaction` for it.

**Mitigation:** set `plexaridb.tenant_id` for tenant sessions, and
`idle_in_transaction_session_timeout` and `lock_timeout` on tenant and
administrative roles that log in to PostgreSQL directly (`ALTER ROLE ... SET
...`), so a held transaction ends and a waiting `MERGE` gives up. Not on a
role the Bolt server switches to: it refuses the logon of a role that stores
any setting but the scope settings ([Bolt](/protocols/bolt/)); set
`lock_timeout` on the server's own login role instead. The Bolt server ends a
transaction left idle for 60 seconds itself.

### Relationship types are one shared registry

Relationship-type ids come from one registry shared by every tenant and
graph, with room for 32,767 types, and an id is never released. Each new
type is charged to its registrant -- the tenant under
`plexaridb.tenant_id`, otherwise the role -- and `plexaridb.edge_type_quota`
(1,024 by default, superuser-only) caps what one registrant may register
(a superuser, and the owner of `pdb_edge_types`, only while
`plexaridb.tenant_id` is set), so one tenant cannot fill the registry (`plexaridb_edge_type_registry`,
`edge_type_quota`). A type already registered, by anyone, costs nothing.
What remains:
- registrants together can still fill it: 32 at the default quota;
- a registrant at its quota stays there, since types are never released,
  until an administrator raises the quota for its role (for a role that Bolt
  switches to, on the login role or the database instead);
- a pool that sets `plexaridb.tenant_id` for some sessions and not others
  gives one actor two quotas;
- a transaction that registers a type and stays open holds up the other
  registrations of its own tenant or role, and any session registering one
  of the same new names, or one that shares its first 63 bytes (no one
  else: `edge_type_registry_lock`, TAP `094_freed_type_number`);
- every tenant reads every type's name, though not its count: the names
  belong to the database, like table names.  Keep confidential
  information out of relationship types, or give such tenants separate
  databases (the multi-tenant guide's "What every tenant sees";
  `plexaridb_tenant_isolation`).

**Mitigation:** set `idle_in_transaction_session_timeout` and
`lock_timeout` on tenant roles;
raise or lower the quota per role with `ALTER ROLE ... SET
plexaridb.edge_type_quota`; watch each registrant's count with
`SELECT registered_tenant, registered_role, count(*) FROM plexaridb.pdb_edge_types GROUP BY 1, 2`
(as the owner). Store none of these settings on a role the Bolt server
switches to, whose logon it would refuse: set `lock_timeout` and the quota on
the server's own login role or on the database. The Bolt server sets the
idle-in-transaction timeout to 60 seconds itself.

### A large Bolt result is held in memory whole

The Bolt server reads all of a statement's rows into memory before it
compares their size with `--max-result-bytes` (256 MB by default). A result
over the limit is refused, but only after the server has held it. Results a
client leaves open are kept too, up to nine on a connection, until
the client has sent nothing for `--cursor-ttl` (120 seconds by default; 0 keeps them), and nothing adds
them up across connections. One client that may run Cypher can therefore use the memory
every connection shares.

**Mitigation:** run the Bolt server in a container or service of its own, with
a memory limit and a restart policy; the Compose file runs it inside
PostgreSQL's container, where a limit covers both. A restart drops every Bolt
connection. Put a `LIMIT` on queries that can return many rows.

### Registering roles share the mapped graphs' bookkeeping

A mapped graph's registrations are written only with its owner's rights. Its
node map (`pdb_mapped_node_map`), its refresh state
(`pdb_mapped_refresh_state`) and its nodes are not held to the owner: a role
with the grants to register a graph can write those of another role's graph,
and make its next refresh wrong ([Mapped graphs](/concepts/mapped-graph/)).
Some of the extension's trigger functions written in C, those that maintain
the label counts among them, do not check which table they are attached to, so
a role that may execute them may be able to make those counts wrong.

**Mitigation:** give the registration grants only to roles you trust with
every mapped graph in the database, and never grant `TRIGGER` on the
extension's tables.
