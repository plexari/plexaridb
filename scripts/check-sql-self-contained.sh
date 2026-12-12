#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-sql-self-contained.sh — every sql/extension/ file must be a
# complete SQL unit on its own, not a fragment that only parses once
# tools/build_extension_sql.sh concatenates it with its neighbours.
#
# WHY THIS EXISTS
#
# A file can end mid-function, for example
#
#     ELSIF m = 'euclidean' THEN        <- last line of the file
#
# with no body, no END IF, no END and no closing dollar-quote, while the
# rest of the function opens the next file, below that file's license
# banner, so the banner sits inside a PL/pgSQL body.
#
# Everything still passes.  The build only sees the concatenated
# artifact, CREATE EXTENSION only sees the artifact, and the suite only
# sees a working function.  Renumbering or reordering one file then
# breaks CREATE EXTENSION outright.
#
# The rule this enforces: when a build step concatenates
# sources, gate the INPUTS individually.  Whether the assembled artifact
# works is a different property from whether each input is well-formed,
# and only the second survives a reordering.
#
# WHAT IT CHECKS
#
# Dollar-quote balance per file.  That is the cheap, high-value half —
# it is exactly what an interrupted function body leaves behind, and it
# has no false positives on well-formed SQL.  It does NOT attempt full
# SQL parsing; a file can pass this and still be semantically wrong.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0

for f in sql/extension/[0-9]*.sql; do
    [ -e "$f" ] || continue
    report=$(python3 - "$f" <<'PY'
import re, sys

path = sys.argv[1]
src = open(path, encoding='utf-8', errors='replace').read()

# Walk dollar-quoted regions.  A tag opens a region and the SAME tag
# closes it; text inside is opaque (it may contain anything, including
# other files' banners, which is how this defect hid).
i, open_tag, open_line = 0, None, 0
tag_re = re.compile(r'\$[A-Za-z_][A-Za-z0-9_]*\$|\$\$')
while True:
    m = tag_re.search(src, i)
    if not m:
        break
    tag = m.group(0)
    if open_tag is None:
        open_tag, open_line = tag, src.count('\n', 0, m.start()) + 1
    elif tag == open_tag:
        open_tag = None
    i = m.end()

if open_tag is not None:
    print(f"unterminated {open_tag} opened at line {open_line}")
PY
)
    if [ -n "$report" ]; then
        echo "FAIL: $f — $report"
        echo "      The file does not stand alone.  If its remainder lives in"
        echo "      the next file, move it back: concatenation order is not a"
        echo "      language feature."
        fail=1
    fi
done

[ "$fail" -eq 0 ] && echo "OK: every sql/extension/ file closes its own dollar-quotes."
# ----------------------------------------------------------------------
# Second check: no pdb_* function may look itself up in the 'public'
# schema.
#
# The defect is silent: a catalog query that filters on
# `nspname = 'public'` returns zero rows, so the function reports
# "no algorithms", "no tables", "no tools" rather than failing.
#
# pdb_* functions live in the plexaridb schema.  Where a schema must be
# named, name 'plexaridb': the control file fixes it (relocatable = false).
#
# Genuine 'public' references are fine and common — Mapped Graph
# defaults source_schema to 'public' because user tables really do live
# there.  Only a lookup of pdb_* BY schema is the defect, which is what
# the pattern below targets.
bad=$(grep -rnE "(nspname|schemaname)[[:space:]]*=[[:space:]]*'public'" \
        sql/extension/[0-9]*.sql sql/modules/**/*.sql 2>/dev/null || true)

if [ -n "$bad" ]; then
    echo "FAIL: a catalog lookup is pinned to the 'public' schema:"
    echo "$bad" | sed 's/^/  /'
    echo "      pdb_* functions live in plexaridb, so this silently"
    echo "      returns zero rows.  Name 'plexaridb', the schema the"
    echo "      control file fixes."
    exit 1
fi
echo "OK: no catalog lookup is pinned to the 'public' schema."

exit "$fail"
