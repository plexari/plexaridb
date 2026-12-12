#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-insert-labels.sh -- a shipped writer that inserts a node names
# its labels.
#
# THE CLASS
#
# MATCH (n:Label) reads node_labels and nothing else; node_type is not a
# label.  An INSERT INTO pdb_nodes that leaves node_labels to its default
# ('{}') stores a node no label scan finds: Cypher answers as if the node
# were not there, with no error.
#
# THE RULE
#
# Every INSERT INTO pdb_nodes (...) in the shipped SQL and C names
# node_labels in its column list.  A copy of whole rows (INSERT INTO
# pdb_nodes SELECT * ...) carries them and has no column list to check.
# Tests are not shipped writers and may insert unlabelled rows on purpose.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

hits=$(git ls-files 'src/*.c' 'sql/*.sql' 'enterprise/*.c' 'enterprise/*.sql' |
       grep -v '^sql/extension/versions/' |
       xargs grep -nP 'INSERT INTO (plexaridb\.)?pdb_nodes\s*\((?![^)]*node_labels)' || true)
if [ -n "$hits" ]; then
    echo "check-node-insert-labels: FAIL -- name node_labels in the column list (see the header):"
    echo "$hits"
    exit 1
fi
echo "check-node-insert-labels: OK"
