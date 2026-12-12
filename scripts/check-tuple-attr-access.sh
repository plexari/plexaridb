#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-tuple-attr-access.sh — a heap tuple's attribute is read through
# heap_getattr, never fastgetattr.
#
# THE CLASS
#
# A column added by ALTER TABLE ... ADD COLUMN after a table was loaded
# is not in its older tuples: each carries the attribute count of its
# own write, and the column's value for it is the "missing" value the
# catalog records (pg_attribute.attmissingval).  heap_getattr checks the
# tuple's own count and returns that value; fastgetattr does not check
# it and walks the tuple's bytes as if the column were there, returning
# whatever follows the tuple on the page as the column's datum.  No
# error, no NULL: a boolean reads as the parity of a stray byte.
#
# A store build that reads such a column (in_default, say, added to a
# loaded node table) with fastgetattr publishes a membership bitmap of
# page garbage: nodes read as outside the default graph while the table
# says they are in it.  Tests whose tables are created whole never see
# it, so this check holds the rule instead.
#
# WHAT IT FLAGS
#
# Any fastgetattr( in the tracked C sources.  heap_getattr is the same
# call for a tuple that has the attribute and the catalog's missing
# value for one that does not; there is no case that wants the unchecked
# form on a tuple read from a relation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

bad="$(git ls-files 'src/**/*.c' 'src/**/*.h' | xargs grep -n '\bfastgetattr(' 2>/dev/null || true)"
if [ -n "$bad" ]; then
    echo "check-tuple-attr-access: fastgetattr reads past a tuple that lacks the column (a column added after the load); use heap_getattr:" >&2
    echo "$bad" >&2
    exit 1
fi
echo "check-tuple-attr-access: OK (no fastgetattr in the tracked sources)"
