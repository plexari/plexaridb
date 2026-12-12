#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-int64-via-float8.sh -- an integer is never read through a double.
#
# THE CLASS
#
# Reading a node or relationship id, or an integer argument, as (int64)
# cypher_jsonb_to_float8(...) loses precision: a double holds every
# integer only up to 2^53, so an id past it reads as its neighbour.  A SET
# on one node would then write the next, and id() would answer the wrong
# id.
#
# THE RULE
#
# No C source under src/ casts cypher_jsonb_to_float8 or
# cypher_numeric_to_float8 to an integer type, on one line or across two;
# cypher_jsonb_to_int64 and cypher_numeric_to_int64 read an integral value
# exactly.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

bad=$(git ls-files 'src/*.c' 'src/*.h' | xargs perl -0777 -ne '
    while (/\((?:int64|int32|long|uint64)\)\s*cypher_(?:jsonb|numeric)_to_float8\s*\(/g) {
        my $line = 1 + (substr($_, 0, pos($_)) =~ tr/\n//);
        print "$ARGV:$line\n";
    }' || true)

if [ -n "$bad" ]; then
    echo "check-int64-via-float8: an integer read through a double (use cypher_jsonb_to_int64 / cypher_numeric_to_int64):"
    echo "$bad"
    exit 1
fi
echo "check-int64-via-float8: OK"
