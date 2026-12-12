#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-blob-read-stamped.sh — the store reads blob records only through
# gs_store_blob_read(), which stamps the backend's record cache.
#
# THE CLASS
#
# The blob reader (graph_journal.c) caches records by their address, per
# backend, and an address is unique only within one store incarnation: a
# store dropped and created again (a topology table dropped, as a DROP
# EXTENSION or an isolation spec's setup does) restarts its logs at the
# first sequence number and offset.  A read that skips the stamp serves a
# backend the old store's record for the new store's entry, silently: a
# node read returns another node's properties.  gs_store_blob_read() stamps
# every read with the slot's build time, which a drop moves before it
# unlinks the logs.
#
# WHAT IT FLAGS
#
#   A call to gs_blob_read( anywhere under src/ but in its definition
#   (graph_journal.c) and inside gs_store_blob_read (graph_store.c).
#   A constant stamp (gs_blob_cache_stamp(0) and the like): a stamp that
#   does not come from the store's identity never changes, so it never
#   empties the cache.  The wrapper's slot-less read has no store
#   identity to stamp with, so it reads around the cache.
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

bad=$(grep -rn 'gs_blob_read(' src --include='*.c' \
        | grep -v '^src/engine/csr/graph_journal.c:' \
        | grep -v 'return gs_blob_read(MyDatabaseId, PDB_STORE_ALL_EDGES_GID, seq, offset, bytes_out, len_out);' \
        | grep -v 'ok = gs_blob_read(MyDatabaseId, PDB_STORE_ALL_EDGES_GID, seq, offset, bytes_out, len_out);' \
        || true)
if [ -n "$bad" ]; then
    echo "check-blob-read-stamped: gs_blob_read() called outside gs_store_blob_read() -- read through the wrapper, which stamps the record cache:"
    echo "$bad"
    exit 1
fi
const=$(grep -rnE 'gs_blob_cache_stamp\([[:space:]]*(\(uint64\)[[:space:]]*)?[0-9]' src --include='*.c' || true)
if [ -n "$const" ]; then
    echo "check-blob-read-stamped: a constant blob-cache stamp -- stamp with the store's identity, or read around the cache:"
    echo "$const"
    exit 1
fi
if [ "$(grep -c 'return gs_blob_read(MyDatabaseId, PDB_STORE_ALL_EDGES_GID, seq, offset, bytes_out, len_out);' src/engine/csr/graph_store.c)" != "1" ]; then
    echo "check-blob-read-stamped: gs_store_blob_read() not found in graph_store.c (moved or renamed? update this check)"
    exit 1
fi
echo "check-blob-read-stamped: every store blob read goes through gs_store_blob_read()"
