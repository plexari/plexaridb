#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-specs.sh -- the specs tree is well formed, by its own grammar.
#
# THE CLASS
#
# The specs tree (requirements, blueprints, decisions, insights, work
# orders) names its pieces by id and links them to each other and to the
# code.  A reference to an id nobody declares, two files declaring one id,
# a link to a moved file or an order still open after its fix landed leaves
# the tree saying something untrue about the work, and nothing reading it
# notices.
# The check lives in the repository, so every contributor can run it.
#
# THE RULE
#
# scripts/check_specs.py (standard library only) checks the tree against
# specs/GRAMMAR.md: every id declared once and every reference resolved,
# front matter in the grammar's subset, enumerated fields in their sets,
# no cycle in work-order needs, every requirement prefix registered in
# specs/prefixes.toml, and no work order left open after a commit under its
# Work-Order trailer changed files outside specs/, unless the order says
# what remains (read from git; skipped where there is no history to read).
# Any finding fails.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The public repository is built without the specs tree.
if [ ! -d "$ROOT/specs" ]; then
    echo "check-specs: OK -- no specs/ tree here"
    exit 0
fi
exec python3 -I "$ROOT/scripts/check_specs.py" "$ROOT"
