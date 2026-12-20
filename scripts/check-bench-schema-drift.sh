#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-bench-schema-drift.sh — the benchmark database runs the engine this
# tree builds.  ADVISORY: reports, never fails the gate.
#
# WHY THIS EXISTS
#
# A benchmark database can run an OLDER extension than the repository
# builds -- missing, say, an edge-type registry or a planner support
# function -- while both it and a fresh install report
# pg_extension.extversion = '1.0'.  There is only one version and it is
# updated in place, so extversion cannot distinguish them.
#
# That matters because a published number must cite the build that
# produced it.  A traversal function without its row-estimate support
# function, for example, is planned with its flat prorows estimate, so any
# traversal timing taken there measures the planner's fallback, not the
# engine this tree builds -- and the results file would not mention it.
#
# THE DRIFT HAS FOUR SOURCES, and a check comparing only some of them
# reports clean while the others are stale:
#
#     extension bundle  ->  closed by re-running plexaridb--0.1.0.sql
#     module SQL        ->  closed by scripts/load_runtime_modules.sh with
#                           PDB_RELOAD_DEFAULT_MODULES=1
#     the .so itself    ->  closed ONLY by rebuilding the image
#     the indexes       ->  closed by matching sql/indexes.toml
#
# The shared library cannot be fixed by loading SQL: a C function such as
# a support function is missing from an older plexaridb.so, and CREATE
# FUNCTION ... AS MODULE_PATHNAME fails outright when the symbol is absent,
# while every C function already in the database keeps resolving through
# the older binary.
#
# check-extension-inventory.sh measures a FRESH install.  It cannot see
# a benchmark database that drifted.
#
# ADVISORY BY DESIGN.  A stale benchmark database is not a reason to fail a
# commit -- the container is often not running at all.  It is a reason to
# refuse to PUBLISH numbers from it.
#
# Usage:  bash scripts/check-bench-schema-drift.sh [container] [database]

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONTAINER="${1:-${PDB_BENCH_CONTAINER:-plexaridb-bench}}"
DB="${2:-${PDB_BENCH_DATABASE:-plexaridb}}"
. "$ROOT/scripts/pdb-env.sh"
REF_CONTAINER="$PDB_CONTAINER"

say()  { printf '  %s\n' "$1"; }
warn() { printf '  \033[0;33mDRIFT\033[0m %s\n' "$1"; }
ok()   { printf '  \033[0;32mok\033[0m    %s\n' "$1"; }

if ! command -v docker >/dev/null 2>&1; then
    echo "check-bench-schema-drift: docker unavailable -- SKIPPED"; exit 0
fi
if ! docker ps --format '{{.Names}}' | grep -cx "$CONTAINER" >/dev/null; then
    echo "check-bench-schema-drift: '$CONTAINER' not running -- SKIPPED"
    echo "  (start it before publishing any numbers measured from it)"
    exit 0
fi

# --- what the benchmark database actually has -------------------------------
# A neutral search_path: the inventory prints types schema-qualified, and the
# bench database sets search_path = plexaridb,public, which would not.
bench_funcs="$(docker exec -e PGOPTIONS=-csearch_path=pg_catalog "$CONTAINER" psql -U postgres -d "$DB" -tAc \
    "SELECT CASE WHEN n.nspname = 'plexaridb' THEN '' ELSE n.nspname||'.' END
            ||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')'
     FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname IN ('plexaridb', 'plexaridb_auth') ORDER BY 1;" 2>/dev/null)"

if [ -z "$bench_funcs" ]; then
    echo "check-bench-schema-drift: no plexaridb schema in $CONTAINER/$DB -- SKIPPED"
    exit 0
fi

# --- source 1: the extension bundle -----------------------------------------
#
# sql/generated/extension_functions.txt is the tracked inventory of a fresh
# CREATE EXTENSION, maintained by check-extension-inventory.sh.  It names a
# function outside the plexaridb schema with its schema, as the query above
# does.
MISSING_EXT=0
if [ -f sql/generated/extension_functions.txt ]; then
    MISSING_EXT="$(LC_ALL=C comm -23 <(LC_ALL=C sort -u sql/generated/extension_functions.txt) \
                            <(printf '%s\n' "$bench_funcs" | LC_ALL=C sort -u) | wc -l)"
fi

# --- source 2: the module SQL -----------------------------------------------
#
# Compared by name only, against the files under sql/modules/ themselves.
# The default modules are part of the install script, and a benchmark
# database is refreshed from them by a reload
# (PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh); the
# optional modules are loaded on request (PDB_OPTIONAL_MODULES).  Reading
# the files finds a function either load would create and the database
# lacks.  An optional module counts only where the database holds at least
# one of its functions: a database that never loaded it, as a fresh install
# has not, lacks nothing.
MOD_TMP="$(mktemp)"; BENCH_NAMES="$(mktemp)"
trap 'rm -f "$MOD_TMP" "$BENCH_NAMES"' EXIT

# Compare BARE NAMES on both sides.  Signatures differ harmlessly (default
# arguments, type aliases), and an overload is not drift -- a missing name is.
# Blank single-quoted strings and $$-quoted bodies before matching.  Several
# modules EMBED "CREATE OR REPLACE FUNCTION" inside documentation examples and
# format() templates (my_algo, pdb_udf_%I, the schema-constraint validators
# built at runtime).  A naive match reports those as missing functions that no
# install path ever creates.
printf '%s\n' "$bench_funcs" | sed 's/(.*//' | tr 'A-Z' 'a-z' | LC_ALL=C sort -u > "$BENCH_NAMES"
python3 - "$MOD_TMP" "$BENCH_NAMES" <<'PYEOF'
import re, sys, glob
names = set()
present = set(open(sys.argv[2], encoding='utf-8').read().split())
pat = re.compile(r'^\s*CREATE\s+OR\s+REPLACE\s+FUNCTION\s+([a-z_][a-z0-9_]*)',
                 re.I | re.M)
for f in glob.glob('sql/modules/**/*.sql', recursive=True):
    src = open(f, encoding='utf-8', errors='replace').read()
    src = re.sub(r'\$\$.*?\$\$', '', src, flags=re.S)   # $$-quoted bodies
    src = re.sub(r"'[^'\n]*'", "''", src)                 # single-quoted strings
    found = {m.lower() for m in pat.findall(src)}
    if f.startswith('sql/modules/optional/') and not (found & present):
        continue                                          # never loaded here
    names.update(found)
open(sys.argv[1], 'w').write('\n'.join(sorted(names)) + '\n')
PYEOF
LC_ALL=C sort -u -o "$MOD_TMP" "$MOD_TMP"

MOD_MISSING="$(LC_ALL=C comm -23 "$MOD_TMP" "$BENCH_NAMES")"
MOD_MISSING_N="$(printf '%s' "$MOD_MISSING" | grep -c . || true)"

echo "check-bench-schema-drift: $CONTAINER/$DB"
say "extension version reported: $(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc \
      "SELECT extversion FROM pg_extension WHERE extname='plexaridb';" 2>/dev/null)"

DRIFTED=0
if [ "$MISSING_EXT" -gt 0 ]; then
    warn "$MISSING_EXT extension function(s) in this tree are MISSING from the benchmark database"
    LC_ALL=C comm -23 <(LC_ALL=C sort -u sql/generated/extension_functions.txt) \
             <(printf '%s\n' "$bench_funcs" | LC_ALL=C sort -u) | sed -n '1,8s/^/          /p'
    DRIFTED=1
else
    ok "extension bundle matches the tracked inventory"
fi

if [ "$MOD_MISSING_N" -gt 0 ]; then
    warn "$MOD_MISSING_N module function(s) missing -- run PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh (PDB_OPTIONAL_MODULES=<name> for an optional module)"
    printf '%s\n' "$MOD_MISSING" | sed -n '1,8s/^/          /p'
    DRIFTED=1
else
    ok "module functions present"
fi

# --- source 3: the shared library ------------------------------------------
#
# The benchmark image records the hash of the C sources it was built from
# beside the library (scripts/source-digest.sh); where that record exists it
# is compared with this tree's hash, which says whether the image's library
# was built from these sources whatever the files' dates are (a library
# replaced inside the container keeps the image's record).  A container whose
# library was built in place has no record, and is compared by time: a .so
# older than the newest C source cannot contain it.  That comparison reports
# a current library as old in a fresh checkout, whose files are dated now.
SO_DIGEST="$(docker exec "$CONTAINER" sh -c \
    'cat "$(pg_config --pkglibdir)/plexaridb.sources.sha256" 2>/dev/null' 2>/dev/null | tr -d '[:space:]')"
TREE_DIGEST="$(bash scripts/source-digest.sh 2>/dev/null)"
NEWEST_C="$(find src -name '*.c' -newer /dev/null -printf '%T@\n' 2>/dev/null \
            | sort -rn | sed -n 1p | cut -d. -f1)"
SO_MTIME="$(docker exec "$CONTAINER" sh -c \
    'stat -c %Y "$(pg_config --pkglibdir)/plexaridb.so" 2>/dev/null' 2>/dev/null)"

if [ -n "$SO_DIGEST" ] && [ -n "$TREE_DIGEST" ]; then
    if [ "$SO_DIGEST" = "$TREE_DIGEST" ]; then
        ok "plexaridb.so was built from this tree's C sources"
    else
        warn "plexaridb.so was built from C sources that differ from this tree's"
        say  "          image:  $SO_DIGEST"
        say  "          tree:   $TREE_DIGEST"
        say  "          A SQL reload CANNOT fix this -- rebuild the image."
        DRIFTED=1
    fi
elif [ -n "$NEWEST_C" ] && [ -n "$SO_MTIME" ] && [ "$SO_MTIME" -lt "$NEWEST_C" ]; then
    warn "plexaridb.so is OLDER than the newest C source in this tree"
    say  "          .so built:  $(date -d "@$SO_MTIME" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    say  "          newest src: $(date -d "@$NEWEST_C" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    say  "          A SQL reload CANNOT fix this -- rebuild the image."
    DRIFTED=1
elif [ -n "$SO_MTIME" ]; then
    ok "plexaridb.so is at least as new as this tree's C sources"
fi

# --- source 4: the indexes -------------------------------------------------
#
# sql/indexes.toml is the registry: every index on the four core tables
# is listed there with its reason, and an index retired from it is meant
# to be gone.  A harness post-load step that recreates a retired index
# leaves the benchmark database carrying an index the planner can prefer
# over the CSR-backed ones, and every published number then measures it.
# An index present on the benchmark database that the registry does not
# list is drift of the same kind as a stale function: the numbers
# describe a schema this tree does not build.
# The harness declares its own accelerators (BENCH_INDEXES in the LDBC
# workload, each with a reason and the Neo4j index it mirrors); those are
# expected on a benchmark database and are listed, not reported.
BENCH_DECLARED="$(python3 - <<'PYEOF' 2>/dev/null
import re
src = open('bench/comparisons/workloads/ldbc_snb.py').read()
m = re.search(r'BENCH_INDEXES\s*=\s*\{(.*?)\n\}', src, re.S)
print('\n'.join(sorted(set(re.findall(r'^\s*"([a-z0-9_]+)":', m.group(1), re.M)))) if m else '')
PYEOF
)"
EXTRA_IDX="$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -tAc \
    "SELECT indexname FROM pg_indexes
     WHERE schemaname = 'plexaridb'
       AND tablename IN ('pdb_edges_topology','pdb_edge_payload','pdb_nodes','pdb_edge_scope','pdb_node_graphs')
       AND indexname NOT LIKE '%_pkey' ORDER BY 1;" 2>/dev/null \
    | LC_ALL=C sort -u \
    | LC_ALL=C comm -23 - <( { grep -oE '^name\s*=\s*"[^"]+"' sql/indexes.toml \
                                 | sed -E 's/.*"([^"]+)"/\1/'; printf '%s\n' "$BENCH_DECLARED"; } \
                               | grep . | LC_ALL=C sort -u))"
EXTRA_IDX_N="$(printf '%s' "$EXTRA_IDX" | grep -c . || true)"
if [ "$EXTRA_IDX_N" -gt 0 ]; then
    warn "$EXTRA_IDX_N index(es) on the core tables are NOT in sql/indexes.toml"
    printf '%s\n' "$EXTRA_IDX" | sed -n '1,8s/^/          /p'
    say  "          A registry-retired index still present is measured by every"
    say  "          number taken here; drop it (or register it with its reason)."
    DRIFTED=1
else
    ok "core-table indexes match sql/indexes.toml (+ the harness's declared accelerators)"
fi

echo ""
if [ "$DRIFTED" -eq 0 ]; then
    echo "OK — the benchmark database runs the engine this tree builds."
    exit 0
fi
cat <<'MSG'
ADVISORY — the benchmark database is NOT the engine this tree builds.
Numbers measured from it carry an unstated condition and must not be
published as though they came from this commit.

To close the drift, ALL FOUR sources are needed:
    1. docker exec <container> psql -U postgres -d <db> \
           -f /path/to/sql/extension/versions/plexaridb--0.1.0.sql
    2. PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh <container> <db>
       (add PDB_OPTIONAL_MODULES=<names> for the optional modules it uses)
    3. rebuild the image if the .so is stale -- a C function whose symbol
       is missing cannot be created at all, and no SQL reload will help.
    4. DROP INDEX any index the registry does not list (the retired
       covering pair above all), or register it in sql/indexes.toml.

Do NOT use DROP EXTENSION CASCADE: every core table is an extension
member (350 GB at SF30, pdb_edges alone is 252 GB) and CASCADE takes
them all.
MSG
exit 0
