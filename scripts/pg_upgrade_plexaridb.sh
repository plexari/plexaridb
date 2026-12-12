#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# pg_upgrade_plexaridb.sh -- pg_upgrade for a cluster that holds a graph.
#
# The graph's rows live in the graph store's directory ($PGDATA/pdb_csr, or
# plexaridb.store_directory), not in relation files, and pg_upgrade carries
# relation files only.  This runs pg_upgrade with the arguments given, then
# carries the store directory into the new data directory the way the
# transfer mode carries the relation files: copied (--copy, the default),
# hard-linked (--link) or cloned (--clone).  Run it where you would run
# pg_upgrade, with the same arguments, before the new cluster's first start.
#
#   pg_upgrade_plexaridb.sh -b OLD_BINDIR -B NEW_BINDIR -d OLD_PGDATA -D NEW_PGDATA [pg_upgrade options]
#
# A store directory outside the old data directory (plexaridb.store_directory
# set to an absolute path) is left where it is: the new cluster's setting
# must name it, and the script checks that it does.  With --check, only
# pg_upgrade's checks run.  docs/src/content/docs/operations/upgrades.md
# describes the procedure, and test/tap/t/046_pg_upgrade_store.pl runs this
# script.
set -euo pipefail

old_data= new_data= new_bin= mode=copy check=0
args=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--old-datadir) old_data=$2; shift ;;
        --old-datadir=*) old_data=${1#*=} ;;
        -D|--new-datadir) new_data=$2; shift ;;
        --new-datadir=*) new_data=${1#*=} ;;
        -B|--new-bindir) new_bin=$2; shift ;;
        --new-bindir=*) new_bin=${1#*=} ;;
        -k|--link) mode=link ;;
        --clone) mode=clone ;;
        --copy) mode=copy ;;
        --copy-file-range|--swap)
            echo "pg_upgrade_plexaridb: $1 is not supported; use --copy, --link or --clone" >&2
            exit 2 ;;
        -c|--check) check=1 ;;
    esac
    shift
done
old_data=${old_data:-${PGDATAOLD:-}}
new_data=${new_data:-${PGDATANEW:-}}
new_bin=${new_bin:-${PGBINNEW:-}}
if [ -z "$old_data" ] || [ -z "$new_data" ]; then
    echo "pg_upgrade_plexaridb: name the old and new data directories (-d, -D)" >&2
    exit 2
fi

# The store directory a cluster's configuration names, as the server reads
# it: the last setting in postgresql.conf, then postgresql.auto.conf.
store_setting() {
    local d=$1 v=
    for f in "$d/postgresql.conf" "$d/postgresql.auto.conf"; do
        [ -f "$f" ] || continue
        local line
        line=$(grep -E "^[[:space:]]*plexaridb\.store_directory[[:space:]]*=" "$f" | tail -1 || true)
        [ -n "$line" ] && v=$(printf '%s' "${line#*=}" | sed -E "s/^[[:space:]]*'?//; s/'?[[:space:]]*(#.*)?$//")
    done
    printf '%s' "$v"
}
old_store=$(store_setting "$old_data")
new_store=$(store_setting "$new_data")
case "$old_store" in
    ''|pdb_csr) old_store="$old_data/pdb_csr" ;;
    /*) ;;
    *) old_store="$old_data/$old_store" ;;
esac
if [ ! -d "$old_store" ]; then
    echo "pg_upgrade_plexaridb: the old cluster has no store directory at $old_store" >&2
    exit 1
fi

"${new_bin:+$new_bin/}pg_upgrade" "${args[@]}"
[ "$check" = 1 ] && exit 0

case "$(store_setting "$old_data")" in
    /*)
        if [ "$new_store" != "$(store_setting "$old_data")" ]; then
            echo "pg_upgrade_plexaridb: the old cluster's store is $old_store, outside its data" >&2
            echo "directory; set plexaridb.store_directory to it in the new cluster's" >&2
            echo "configuration before its first start." >&2
            exit 1
        fi
        echo "pg_upgrade_plexaridb: the store stays at $old_store, which both clusters name"
        exit 0 ;;
esac

target="$new_data/pdb_csr"
case "$new_store" in
    ''|pdb_csr) ;;
    /*) echo "pg_upgrade_plexaridb: the new cluster names a store directory outside its data directory ($new_store); copy $old_store there yourself" >&2; exit 1 ;;
    *) target="$new_data/$new_store" ;;
esac
rm -rf "$target"
case "$mode" in
    link)  cp -al "$old_store" "$target" ;;
    clone) cp -a --reflink=always "$old_store" "$target" ;;
    copy)  cp -a "$old_store" "$target" ;;
esac
echo "pg_upgrade_plexaridb: the graph store carried to $target ($mode)"
