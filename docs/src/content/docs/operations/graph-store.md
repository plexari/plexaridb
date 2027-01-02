---
title: "The graph store"
description: "How the graph store behind pdb_nodes and the edge tables is rebuilt, why a rebuild never changes an open snapshot's answer, what a long transaction holds back, and the errors to retry."
sidebar:
  order: 3
---

`pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload` keep their rows in the graph
store, PlexariDB's own storage beside the database. The store has two parts:

- a base file, whose rows every snapshot sees;
- a delta and journal of the changes since the base was built, which each reader's snapshot judges row by row.

The janitor, a background worker, rebuilds the store after writes, and
`SELECT pdb_graph_store_build();` rebuilds it at once. The delta holds
`plexaridb.delta_capacity` changes (one million by default); past that, graph reads take
a slower path until the next rebuild. [Tuning](/performance/tuning/#keep-the-graph-store-built)
lists the janitor's and the delta's settings.

## Rebuilds keep every snapshot's answer

`pdb_graph_store_build()` and the janitor's rebuilds move changes from the delta into a new base. A change moves only when every snapshot sees it the same way:

- its transaction has committed;
- every other session of the database took its snapshot after that commit.

The building session's own snapshots must see the change too. This matters when a function reads the graph and then builds:

- The statement that called the function holds a snapshot older than the build's. That snapshot is judged by its xmin, which a transaction running in any database can hold down.
- Changes the session committed in its own earlier transactions pass anyway under `READ COMMITTED`, because every snapshot it holds was taken after them.
- Another session's change that committed after the calling statement began stays in the delta. A build in a statement of its own moves it (the isolation spec `store_fold_own_writes`).

So a transaction keeps reading its own snapshot when another session rebuilds the store. This holds for each of these:

- the first graph read of a `REPEATABLE READ` transaction;
- a `READ COMMITTED` cursor, or a statement whose snapshot was taken before the rebuild;
- an imported snapshot;
- a hot standby.

A rolled-back or still-prepared transaction never reaches a base. These cases are tested by:

- the isolation specs `store_rebuild_snapshot` and `store_fold_prepared`;
- the TAP test `029_store_fold_horizon`.

## Algorithms on a graph taking writes

Whole-graph algorithms read the same snapshot as their statement. These are PageRank, betweenness, closeness, connected components and the other algorithms that walk the whole graph. They read:

- the base, for every node no pending change touches;
- the node's adjacency as the table scan reads it, under the caller's snapshot, for a node a pending change may touch.

So an algorithm sees its own transaction's writes and no write its snapshot cannot see. One write does not send it to its slower SQL path. That SQL path still answers:

- under row security;
- on a hot standby;
- in a session reading a base published after its snapshot was taken;
- after the delta overflowed;
- when a pending relationship has a type the base has not seen.

`plexaridb.snapshot_graph = off` sends these algorithms to the SQL path after any write, and `pdb_snapshot_graph_builds()` counts how often a backend read this way. The isolation spec `store_snapshot_gate` tests these cases.

## Long transactions

A long transaction delays compaction, as it delays vacuum. Changes it might not see stay in the delta, and the next rebuild after it ends takes them in. `pdb_graph_store_info()` reports what the last build in the session held back:

- `build_fold_held`: how many changes;
- `build_fold_held_xid`: the transaction that wrote the first of them;
- `build_fold_horizon`: the bound set by the other sessions' snapshots.

The server log names the same figures.

A build that does nothing says why in a NOTICE:

- when another build of the store is in progress, and this one was skipped;
- when it held back every change, and the base has no node yet.

Either way, `pdb_graph_store_build()` returns false, which on its own reads like an empty graph.

## Each database's store has its own identity

The store's files are named by the database's OID, and PostgreSQL gives a dropped
database's OID out again. A dropped database's files can outlive it: a crash between the
`DROP DATABASE` and their removal leaves them, a standby never removes them, and a restore
can bring them back. So each database's store carries a random identity of its own, kept in
the `plexaridb.pdb_store_identity` row and written into the header of every base and
journal file the store creates. A database copied from a template gets a new identity at
the first use of its store; `pg_upgrade`, base backups and replication keep it.

A store reads only the files of its own identity. When a database finds files of another
identity under its OID, it reads none of them, and on a primary it removes them; it first
writes a WAL record naming its identity, and a standby replaying the record removes the
same files, so a promoted standby never serves them either. Every file also records the LSN
of the identity record it was made under, and replaying a record removes only files made
under an earlier one. So no replay removes a file of the store's current identity, at any
point of a crash recovery or a standby's replay, even when the extension was dropped and
created again in between. An identity written by a transaction that has not committed
removes nothing, so a rolled-back `DROP EXTENSION` and `CREATE EXTENSION` leaves the
graph as it was. `test/tap/t/066_store_identity.pl` checks each case.

Files whose database no longer exists are not removed by anything: the janitor's launcher
logs each such OID once, and `pdb_graph_store_health()` lists them in `orphan_store_dbs` (to
roles with `pg_monitor`). Remove them by hand once you know the database is gone for good.

A transaction that uses the store holds the identity row's table until it ends, so a
`DROP EXTENSION` in another session waits for it.

## A damaged journal

This is how 0.4.2 and later behave. Before you update from an earlier version, read
[the update guide](/operations/updating/#before-an-update-from-041-or-earlier).

The changes since the last base are in the store's journal, and each has a checksum. When a disk
fault changes or loses part of it, the graph is not read up to that place and returned as if it
were whole. Every read of the graph that needs the journal stops with `XX001` (data_corrupted),
"the graph cannot be read: its journal is damaged", and names the file and the entry.
`pdb_graph_store_build()` and the janitor's rebuild refuse too, because a new base made from the
rest would lose the later changes for good. A file that is missing or lost its end is reported the
same way. A read, the background flush or a recovery that finds damage can also record it beside the
journal. From then on a read that needs the journal stops with `55000`
(object_not_in_prerequisite_state), "the CSR journal is marked broken", and the reason, and a build
stops with `55000` too. A monitor should look for both codes. Copy the files of `pdb_csr` before you restart
the server: a recovery can cut a damaged end off.

- **If the server was not restarted since**, the changes can still be in its memory, and reads
  then still work. A build reports the damage. When the journal lost its end or its newest file, or
  is marked broken, a change to the graph is refused too ("the graph cannot be changed: its journal is damaged"),
  because anything added after the loss would hide it. Take a dump with `pg_dump` before you restart.
- **Otherwise**, keep the files, check the disk, and restore the database from a backup or switch
  to a standby. A standby has its own copy of the journal. If the damage is on a standby, make the
  standby again from a new base backup.

After a crash, the recovery writes lost entries again when the write-ahead log it replays holds all
of them. Otherwise it logs the damage, and the graph is refused. The graph can also be refused when
the repair itself was interrupted, or when a whole journal file was lost. An unfinished entry at the
journal's very end is what a crash leaves of a change that was never confirmed. It is dropped, and is
no damage.

A `TRUNCATE` of `pdb_nodes` empties the graph, and the damage ends with it, except when the newest
journal file is gone: then it is refused, because a standby that has the file would pass over it.
`DROP EXTENSION` removes the graph and its files in every case. A standby that lost journal files reads the graph again after the primary runs `TRUNCATE` on
`pdb_nodes`, because nothing it lost is needed any more.

Two losses on a standby are not noticed, and it then returns part of the graph without an error:

- The standby crashes before it has flushed its last writes (`plexaridb.csr_redo_flush_ms`, one
  second by default), and its journal then loses more than those writes.
- The standby has replayed a `TRUNCATE` and no rebuild since, loses every journal file, and the next
  change that reaches it from the primary is a rebuild.

The server finds a damaged entry when it reads the place, not before. A lost end or a lost newest
file is also found by the next change or build, by the first background flush after a server start,
and by a recovery. `test/tap/t/097_damaged_journal.pl`
changes entries, a header and file lengths and removes files by hand, on a primary, on restored
backups (file lengths only) and on a standby (no header). It does not test read errors from the
disk itself, or the janitor's rebuild.

## Errors to retry

These errors can reach a client, and a retry is the answer to each. Retry on the code, not on the
message: the store raises `40001` in other cases too, such as a `TRUNCATE` of the graph by another
session in the middle of your transaction.

- **`40001` (serialization_failure), "a parallel worker mapped a different graph store base than its leader".** The parallel workers of a scan must read the base their leader reads. A transaction that read the graph before another session's rebuild stays on the older base. The rebuild keeps that base openable for its workers under a `pgsql_tmp_` link until the transaction ends. The scan refuses only when no link was kept, which happens when:
  - the transaction could not run a parallel plan when it first read the graph; or
  - 8 transactions in the database already hold older bases.

  The cases are listed in [known issues](/reference/known-issues/).
- **`40001`, "the graph store was emptied while this build ran, by a TRUNCATE or a drop".** `pdb_graph_store_build()` read the graph before it was emptied, so it published nothing. Build again to take in what was written since. A build by the background janitor that fails this way is logged, and may not run again until something else calls for a rebuild. If you had just declared a node index, run the build yourself.
- **`72000`, "graph store snapshot too old".** A transaction that has read the graph keeps its base. It extends the base from the journal, and retention (`plexaridb.csr_journal_keep_mb`) has pruned the part it needs. Raise the setting for longer transactions. (A transaction that may run a parallel plan holds the journal its base needs until it ends, past the setting if it must.)
