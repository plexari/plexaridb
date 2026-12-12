#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-agg-hash-drop.sh — a tally frees its hash tables through
# agg_hash_drop(), which nulls the pointer.
#
# THE CLASS
#
# The aggregate tiers (the fast strategies an Aggregate tries before the
# general executor) build hash tables, walk the store, and can decline
# LATE: after the walk, when a node the delta changed shows that its run in
# the base was not the node's whole adjacency.  (These tiers run while edge
# changes are pending in the delta by carrying the view's set of nodes whose
# edges changed.)  The decline jumps to a label that frees the tables; the
# success path frees them too, just before the late check.  With a bare
# hash_destroy() the pointer keeps its value and the label frees the table
# again: the freed memory context header goes on the allocator's freelist
# twice and serves two later contexts at once, which ends in an abort at a
# later context reset or a segfault.  The friends-of-friends anti-join
# count and the friends-of-friends meet both have this shape.  Both paths
# are reachable only while a delta is pending, so a test that never leaves
# one pending never exercises them.
#
# WHAT IT FLAGS
#
#   A bare hash_destroy( in src/query/cypher/cypher_exec_agg.c outside
#   the agg_hash_drop macro's own definition.  The macro frees and nulls,
#   so a label reached after the cleanup frees nothing twice.
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

FILE=src/query/cypher/cypher_exec_agg.c
bad=$(grep -n 'hash_destroy(' "$FILE" | grep -v 'define agg_hash_drop' | grep -v '{ hash_destroy(h); (h) = NULL; }' || true)
if [ -n "$bad" ]; then
    echo "check-agg-hash-drop: bare hash_destroy() in $FILE -- use agg_hash_drop(), which nulls the pointer:"
    echo "$bad"
    exit 1
fi
echo "check-agg-hash-drop: every tally frees its hash tables through agg_hash_drop()"
