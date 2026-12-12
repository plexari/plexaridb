#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-changelog-breaking.sh -- a change that breaks a user of the last
# release says so in the CHANGELOG.
#
# THE CLASS
#
# The release's number is worked out from the CHANGELOG (scripts/release.sh):
# a breaking entry raises the minor number before 1.0 and the major number
# after it.  An entry that removes or renames something a user calls, and
# does not say it breaks, gives a release a number that promises those users
# nothing changed for them, and gives them no line telling them what to
# change.  Whoever writes the change decides what goes in the entry; a
# removal is easy to describe as a cleanup.
#
# THE RULE
#
# sql/generated/released_surface.txt records the surface of the last
# release: its public SQL functions (identities), tables, views and types,
# the plexaridb.* settings and the version of the C interface between the
# extensions; enterprise/released_surface.txt records the enterprise
# extension's functions (by name), tables, views, types and settings
# (tools/public_surface.py).  Everything recorded there that the tree no
# longer offers is named, in backticks, by an entry of the CHANGELOG's
# Unreleased section that carries a "  - **Breaking:**" line.
#   - A function still offered under its name counts as offered when a
#     definition accepts every call the released one did: the released
#     input arguments first, with their names and types, every added one
#     with a default or VARIADIC.
#   - A setting may be named without its "plexaridb." prefix.
#   - A pattern names a family only with eight characters before its first
#     wildcard (`pdb_old_name_*`); `pdb_*` names nothing.
#   - The interface version is named by `PLEXARIDB_ABI_VERSION`.
#   - Every Unreleased entry sits under a "### " heading.
# Each file's version is the CHANGELOG's last release (release.sh writes
# them).  Without enterprise/ (the Apache-only tree) only the first file is
# read.
#
# Not covered, and left to the entry's author: what a function returns, the
# Cypher language and the Bolt protocol's behaviour, the store's file
# format, and a relation renamed by ALTER, whose CREATE text stays.
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
exec python3 -I "$root/tools/public_surface.py" check "$root"
