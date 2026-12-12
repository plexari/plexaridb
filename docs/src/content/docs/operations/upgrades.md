---
title: Major-version upgrades
description: Upgrading PostgreSQL under PlexariDB with pg_upgrade, and the one step it needs, copying the graph store's directory.
sidebar:
  order: 6
---

Upgrading PostgreSQL to a new major version with `pg_upgrade` needs one extra step: copy the
graph store's directory before the new cluster's first start.

`pg_upgrade` carries a cluster's tables, but not the graph's rows. The graph's tables
(`pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload`) use an access method whose rows live
in the graph store, a directory of files under the data directory (`$PGDATA/pdb_csr`, or
`plexaridb.store_directory`). Their relation files hold no rows, and `pg_upgrade` copies relation
files. On its own, it leaves the new cluster without the graph: its first graph read fails until
the store's directory is copied (see below).

## The procedure

1. Install PlexariDB for the new PostgreSQL version, and add `plexaridb` to the new cluster's
   `shared_preload_libraries`, with the same `plexaridb.*` settings as the old cluster.
2. Initialize the new cluster with the same data-checksum setting as the old one. PostgreSQL 18's
   `initdb` turns checksums on by default; from an older cluster without them, pass
   `--no-data-checksums`.
3. Stop the old cluster, and run `pg_upgrade_plexaridb.sh` with the arguments you would give
   `pg_upgrade`. PlexariDB installs it beside `pg_upgrade` in the new version's bin directory:

   ```bash
   "$NEW_BINDIR/pg_upgrade_plexaridb.sh" -b "$OLD_BINDIR" -B "$NEW_BINDIR" \
       -d "$OLD_PGDATA" -D "$NEW_PGDATA" --link
   ```

   It runs `pg_upgrade`, then carries the store's directory into the new data directory the way
   the transfer mode carries the relation files: copied (`--copy`, the default), hard-linked
   (`--link`) or cloned (`--clone`). It refuses `pg_upgrade`'s other transfer modes,
   `--copy-file-range` and `--swap`. A store directory outside the data directory
   (`plexaridb.store_directory` set to an absolute path) stays where it is. The script checks
   that the new cluster's setting names the same directory.
4. Start the new cluster.

Without the script, copy the directory yourself after `pg_upgrade` and before the first start:
`rm -rf "$NEW_PGDATA/pdb_csr" && cp -a "$OLD_PGDATA/pdb_csr" "$NEW_PGDATA/pdb_csr"`.

If the store is left behind, the new cluster does not answer with an empty graph. Its first
graph read fails with `the graph store of database "..." is missing`, because the node counts,
which `pg_upgrade` does carry, say the database holds nodes. Stop the new cluster, copy the store
directory, and start it again. A `CREATE DATABASE ... TEMPLATE` copy of a database that holds a
graph fails the same way: the graph belongs to the template's store alone.
`test/tap/t/047_store_missing.pl` checks both, and that an empty or truncated graph still reads
empty.

The copied store fits the new cluster as it is: its files are named by database OID, its
journal records transaction ids, and its headers carry the database's store identity (the
`plexaridb.pdb_store_identity` row), and `pg_upgrade` keeps all three. A store directory shared
by the two clusters is safe for the same reason: the new cluster's databases have the old ones'
identities, so neither cluster takes the other's files for a stranger's
([the store identity](/operations/graph-store/#each-databases-store-has-its-own-identity);
`test/tap/t/066_store_identity.pl` upgrades with the directory shared).

## What it is checked against

`test/tap/t/046_pg_upgrade_store.pl` upgrades a cluster holding nodes, relationships with
properties, a uniqueness constraint, a built store and changes made since the build. It checks
that `pg_upgrade` alone carries no node. It then upgrades the cluster with the script, in copy
mode and in link mode. The upgraded cluster answers the same counts, property reads and five-hop
traversal as the old one. Its uniqueness constraint still refuses a taken value, and it writes,
restarts and rebuilds the store.

`scripts/ci/upgrade-matrix.sh` runs the test on each step up between supported versions: 15 to
16, 16 to 17 and 17 to 18. The local gate runs it within one version.

Disconnect hooks do not survive the upgrade: the new cluster has a system identifier of its
own, and a hook runs only in the cluster where it was registered. Register them again after
the upgrade. Rate limits carry over
([disconnect hooks and rate limits in a dump](/operations/backups/#disconnect-hooks-and-rate-limits-in-a-dump);
`test/tap/t/070_disconnect_hooks_restore.pl`).

## What pg_upgrade refuses

`pg_upgrade` refuses a cluster whose tables have a column of a `reg*` type it does not carry
(`regconfig`, `regproc` and the others whose OIDs it does not keep). PlexariDB's own tables have
none: `scripts/check-upgradable-columns.sh` holds the extension's SQL to it. A column you added
to your own tables is yours to check.
