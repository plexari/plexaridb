#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-dump-manifest.sh -- every table of the extension has a decision
# about pg_dump.
#
# THE CLASS
#
# pg_dump skips the rows of an extension's table unless the table is
# marked with pg_extension_config_dump.  A table added to the install
# script therefore loses its rows in every dump from the day it lands,
# and nothing fails: the dump succeeds, the restore succeeds, and the
# rows are gone.
#
# THE RULE
#
# sql/dump_manifest.toml holds one entry for each table the install
# script creates, with a class and a reason.  This check fails when:
#
#   1. a table the install script creates at its top level has no entry,
#      or an entry names no such table;
#   2. an entry is malformed: an unknown class, no reason, a field its
#      class does not take;
#   3. sql/generated/dump_marks.sql is not what tools/build_dump_marks.sh
#      generates from the manifest;
#   4. a source file calls pg_extension_config_dump for a table whose
#      entry does not say inline = true, or the reverse;
#   5. (with a running server) in a fresh install, the extension's tables
#      are not exactly the manifest's, the marked tables and sequences
#      are not exactly those the manifest marks, a marked table's
#      condition selects a row the install script inserted (a restore
#      would insert it twice), a sequence that a marked table's column
#      draws from is not marked with it (a restore would issue ids again),
#      or a marked table has a foreign key to another marked table (a
#      parallel pg_restore loads them in no order).
#
# Items 1 to 4 need no database.  Item 5 is skipped, and says so, when the
# development container is not running.
#
# The enterprise extension has tables of its own, and the same holds for
# them: enterprise/sql/dump_manifest.toml classes each table its install
# script creates, and every item above is checked for it too.  It marks
# its tables in their source files, so its marked entries all say
# inline = true and item 3 does not apply.  A tree without enterprise/
# (the public one) has only the core manifest to check, and item 5 is
# skipped for the enterprise extension where it is not installed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 -I - "$ROOT" <<'PY' || exit 1
import glob, os, re, subprocess, sys, tomllib

root = sys.argv[1]
os.chdir(root)
fail = []

CLASSES = {"carrier", "mark", "refuse", "rebuilt", "leave-out"}
FIELDS = {
    "carrier":   {"filter", "inline"},
    "mark":      {"filter", "sequences", "inline", "after_restore"},
    "refuse":    {"when"},
    "rebuilt":   set(),
    "leave-out": set(),
}

def check(manifest, sources, generated):
    """Items 1 to 4 for one extension: its manifest, the files of its
    install script, and whether its marks are generated from the manifest."""
    with open(manifest, "rb") as f:
        entries = tomllib.load(f).get("table", [])
    # 1. the tables the install script creates at its top level
    created = {}
    inline_marks = {}
    for path in sources:
        with open(path, encoding="utf-8") as f:
            for n, line in enumerate(f, 1):
                m = re.match(r"CREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:plexaridb\.)?(\w+)", line)
                if m:
                    created.setdefault(m.group(1), "%s:%d" % (path, n))
                m = re.search(r"pg_extension_config_dump\(\s*'(?:plexaridb\.)?(\w+)'", line)
                if m and not line.lstrip().startswith("--"):
                    inline_marks.setdefault(m.group(1), "%s:%d" % (path, n))

    names = [e.get("name", "") for e in entries]
    for name in sorted(set(n for n in names if names.count(n) > 1)):
        fail.append("%s has more than one entry" % name)
    by_name = {e.get("name", ""): e for e in entries}
    for name, where in sorted(created.items()):
        if name not in by_name:
            fail.append("%s (%s) has no entry in %s: pg_dump would drop its rows unasked"
                        % (name, where, manifest))
    for name in sorted(by_name):
        if name not in created:
            fail.append("the entry %s names no table the install script creates" % name)

    # 2. each entry
    for e in entries:
        name, cls = e.get("name", "?"), e.get("class")
        if cls not in CLASSES:
            fail.append("%s: class %r is not one of %s" % (name, cls, ", ".join(sorted(CLASSES))))
            continue
        if len(e.get("reason", "").strip()) < 20:
            fail.append("%s: no reason, or one too short to help the person reading a backup" % name)
        for field in sorted(set(e) - {"name", "class", "reason"} - FIELDS[cls]):
            fail.append("%s: class %s takes no field %r" % (name, cls, field))

    # 3. the generated marks
    if generated:
        want = subprocess.run(["bash", "tools/build_dump_marks.sh", "--stdout"],
                              capture_output=True, text=True)
        have = open("sql/generated/dump_marks.sql", encoding="utf-8").read() \
            if os.path.exists("sql/generated/dump_marks.sql") else ""
        if want.returncode != 0:
            fail.append("tools/build_dump_marks.sh failed: " + want.stderr.strip())
        elif want.stdout != have:
            fail.append("sql/generated/dump_marks.sql is not what the manifest generates: "
                        "run tools/build_dump_marks.sh and commit the result")

    else:
        # Nothing is generated from this manifest, so a marked table
        # with no mark in its source file would be marked by no one.
        for e in entries:
            if e.get("class") in ("mark", "refuse", "carrier") and not e.get("inline"):
                fail.append("%s: %s generates no marks, so a marked table says inline = true "
                            "and is marked in its source file" % (e.get("name", "?"), manifest))

    # 4. marks written by hand (a sequence is marked with its table and
    # is named in that table's entry)
    listed_sequences = {q for e in entries for q in e.get("sequences", [])}
    for name, where in sorted(inline_marks.items()):
        if name in listed_sequences:
            continue
        if not by_name.get(name, {}).get("inline"):
            fail.append("%s is marked by hand at %s but its entry does not say inline = true" % (name, where))
    for e in entries:
        if e.get("inline") and e["name"] not in inline_marks:
            fail.append("%s says inline = true but no source file marks it" % e["name"])


sources = sorted(glob.glob("sql/extension/[0-9]*.sql"))
for sub in ("core", "utilities", "extensions", "advanced"):
    sources += sorted(glob.glob("sql/modules/%s/*.sql" % sub))
check("sql/dump_manifest.toml", sources, True)
if os.path.isdir("enterprise/sql"):
    check("enterprise/sql/dump_manifest.toml", sorted(glob.glob("enterprise/sql/[0-9]*.sql")), False)

if fail:
    print("check-dump-manifest: FAILED")
    for line in fail:
        print("  " + line)
    sys.exit(1)
PY

# 5. against a fresh install
. "$ROOT/scripts/pdb-env.sh"
CONTAINER="$PDB_CONTAINER"
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -cx "$CONTAINER" >/dev/null; then
    echo "check-dump-manifest: OK (static); container '$CONTAINER' not running -- the fresh-install comparison SKIPPED"
    exit 0
fi
DB="pdb_dump_manifest_$$"
q() { docker exec -i "$CONTAINER" psql -U postgres -X -q -At -v ON_ERROR_STOP=1 "$@"; }
trap 'q -d postgres -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1' EXIT
q -d postgres -c "CREATE DATABASE $DB" >/dev/null || { echo "check-dump-manifest: FAILED -- could not create $DB"; exit 1; }
if ! err=$(q -d "$DB" -c "CREATE EXTENSION plexaridb" 2>&1); then
    echo "check-dump-manifest: FAILED -- CREATE EXTENSION plexaridb: $err"; exit 1
fi

# fresh_install <extension> <manifest>: compare the installed extension
# with its manifest and print what differs.
fresh_install() {
local EXT="$1" MANIFEST="$2"
# The manifest as rows: name, class, whether the table is marked, the
# mark's condition ('' for none) and its sequences.
manifest_sql=$(python3 -I - "$ROOT/$MANIFEST" <<'PY'
import sys, tomllib
def lit(s):
    return "'" + s.replace("'", "''") + "'"
print("CREATE TEMP TABLE manifest (name text PRIMARY KEY, class text, marked boolean, cond text, seqs text);")
with open(sys.argv[1], "rb") as f:
    for e in tomllib.load(f).get("table", []):
        marked = e["class"] in ("mark", "refuse") or e.get("inline", False)
        print("INSERT INTO manifest VALUES (%s, %s, %s, %s, %s);" % (
            lit(e["name"]), lit(e["class"]), "true" if marked else "false",
            lit(e.get("filter", "") if e["class"] == "mark" else ""),
            lit(",".join(e.get("sequences", [])))))
PY
)
{ echo "$manifest_sql"; echo "SELECT set_config('pdbcheck.ext', '$EXT', false), set_config('pdbcheck.manifest', '$MANIFEST', false) \\gset ignored_"; cat <<'SQL'
CREATE TEMP TABLE member AS
  SELECT c.oid, c.relname::text AS name, c.relkind
    FROM pg_class c
    JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e'
    JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = current_setting('pdbcheck.ext')
   WHERE c.relkind IN ('r', 'p', 'S');
CREATE TEMP TABLE config AS
  SELECT c.relname::text AS name
    FROM pg_extension e, unnest(e.extconfig) AS x(oid) JOIN pg_class c ON c.oid = x.oid
   WHERE e.extname = current_setting('pdbcheck.ext');
SELECT 'the table ' || name || ' belongs to the extension and has no entry in ' || current_setting('pdbcheck.manifest')
  FROM member WHERE relkind IN ('r', 'p') AND name NOT IN (SELECT name FROM manifest)
UNION ALL
SELECT 'the entry ' || name || ' names no table of the installed extension'
  FROM manifest WHERE name NOT IN (SELECT name FROM member WHERE relkind IN ('r', 'p'))
UNION ALL
SELECT 'the manifest marks ' || name || ' but the installed extension does not'
  FROM manifest WHERE marked AND name NOT IN (SELECT name FROM config)
UNION ALL
SELECT 'the installed extension marks the table ' || c.name || ' but the manifest does not'
  FROM config c JOIN member m ON m.name = c.name AND m.relkind <> 'S'
 WHERE c.name NOT IN (SELECT name FROM manifest WHERE marked)
UNION ALL
SELECT 'the sequence ' || s.relname || ' feeds ' || m.name || '.' || a.attname
       || ', which is marked, but is not marked with it: a restore would issue its ids again'
  FROM manifest m
  JOIN pg_class t ON t.relname = m.name AND t.relnamespace = 'plexaridb'::regnamespace
  JOIN pg_depend d ON d.refclassid = 'pg_class'::regclass AND d.refobjid = t.oid
                  AND d.classid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
  JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
  JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = d.refobjsubid
 WHERE m.class = 'mark' AND s.relname::text NOT IN (SELECT name FROM config)
UNION ALL
SELECT 'the marked table ' || c.name || ' has a foreign key to the marked table ' || p.name
       || ': a parallel pg_restore loads marked tables in no order, so the key would refuse rows that arrive first'
  FROM pg_constraint k
  JOIN pg_class ct ON ct.oid = k.conrelid
  JOIN manifest c ON c.name = ct.relname::text AND c.class = 'mark'
  JOIN pg_class pt ON pt.oid = k.confrelid
  JOIN manifest p ON p.name = pt.relname::text AND p.class = 'mark'
 WHERE k.contype = 'f' AND k.conrelid <> k.confrelid
   AND ct.relnamespace = 'plexaridb'::regnamespace AND pt.relnamespace = 'plexaridb'::regnamespace
UNION ALL
SELECT 'the installed extension marks the sequence ' || c.name || ', which the manifest lists for no table'
  FROM config c JOIN member m ON m.name = c.name AND m.relkind = 'S'
 WHERE NOT EXISTS (SELECT 1 FROM manifest x WHERE c.name = ANY (string_to_array(x.seqs, ',')))
UNION ALL
SELECT 'the manifest lists the sequence ' || q.s || ' for ' || m.name || ', and the installed extension does not mark it'
  FROM manifest m, unnest(string_to_array(nullif(m.seqs, ''), ',')) AS q(s)
 WHERE q.s NOT IN (SELECT name FROM config);
DO $$
DECLARE r record; n bigint;
BEGIN
    FOR r IN SELECT name, cond FROM manifest WHERE class = 'mark' ORDER BY name LOOP
        EXECUTE format('SELECT count(*) FROM plexaridb.%I %s', r.name, r.cond) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'DUMPMANIFEST the condition of % selects % row(s) the install script inserted: a restore would insert them twice', r.name, n;
        END IF;
    END LOOP;
END $$;
SQL
} | q -d "$DB" 2>&1 | sed 's/^WARNING:  DUMPMANIFEST //'
}

report=$(fresh_install plexaridb sql/dump_manifest.toml)
if [ -n "$report" ]; then
    echo "check-dump-manifest: FAILED (fresh install)"
    echo "$report" | sed 's/^/  /'
    exit 1
fi
tables=$(grep -c '^\[\[table\]\]' sql/dump_manifest.toml)
enterprise_note=""
if [ -f enterprise/sql/dump_manifest.toml ]; then
    if [ "$(q -d "$DB" -c "SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'")" = 1 ]; then
        if ! err=$(q -d "$DB" -c "CREATE EXTENSION plexaridb_enterprise" 2>&1); then
            echo "check-dump-manifest: FAILED -- CREATE EXTENSION plexaridb_enterprise: $err"; exit 1
        fi
        report=$(fresh_install plexaridb_enterprise enterprise/sql/dump_manifest.toml)
        if [ -n "$report" ]; then
            echo "check-dump-manifest: FAILED (fresh install of plexaridb_enterprise)"
            echo "$report" | sed 's/^/  /'
            exit 1
        fi
        tables=$((tables + $(grep -c '^\[\[table\]\]' enterprise/sql/dump_manifest.toml)))
    else
        enterprise_note="; plexaridb_enterprise is not installed in '$CONTAINER' -- its fresh-install comparison SKIPPED"
    fi
fi
echo "check-dump-manifest: OK ($tables tables, each with a class; the fresh install agrees$enterprise_note)"
