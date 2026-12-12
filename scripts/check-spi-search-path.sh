#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-spi-search-path.sh — a search_path the engine sets from C keeps
# pg_catalog ahead of public, never names public in a background worker,
# and never re-paths a function whose SQL declaration pins one.
#
# THE CLASS
#
# Names in SQL resolve through search_path, and an object in a schema
# another role can write wins the lookup when that schema comes first.
# `public` is such a schema (its CREATE belongs to the database owner on
# PostgreSQL 15 and later, to every user on 14).  So:
#   - a background worker connected as the bootstrap superuser that sets
#     `plexaridb, public, pg_catalog` and then runs `count(*)` runs a
#     planted public.count(*) aggregate as superuser;
#   - a helper such as pdb_ensure_schema_path() that sets
#     `<schema>, public, pg_catalog`, called inside a function declared
#     `SET search_path = plexaridb, pg_catalog, pg_temp`, undoes that pin
#     for the rest of the call (a store build the janitor runs as
#     superuser, or every pdb_cypher query).
#
# WHAT IT FLAGS
#
#   1. A string literal under src/ that sets search_path (`search_path =`
#      or `search_path TO`) listing public ahead of pg_catalog, or public
#      without pg_catalog.
#   2. Such a literal naming public at all in a background worker's
#      source (a .c that calls BackgroundWorkerInitializeConnection).
#   3. A pdb_ensure_schema_path() call in a C function whose SQL
#      declaration (sql/extension, sql/modules; not the generated bundle)
#      pins search_path -- the function itself, or any function of the same
#      file that reaches it through a chain of helpers.
#   4. A switch to another role (SetUserIdAndSecContext to anything but the
#      saved user) without pdb_owner_search_path_pin() before it and
#      pdb_owner_search_path_restore() after: SQL run as that role (the
#      table owner) would resolve names through the caller's search_path,
#      where a schema the caller can write may come ahead of pg_catalog,
#      and a planted pg_current_xact_id() would run as the owner at a node
#      writer's commit.  The pin is taken unconditionally in the block of the
#      switch, and the restore sits in PG_FINALLY where the function has a
#      PG_TRY.  The pin itself must set "pg_catalog, pg_temp" with changeVal
#      true at a new GUC nest level, and the restore must call
#      AtEOXact_GUC.  The other switch mechanisms it knows --
#      SetCurrentRoleId, SetSessionAuthorization, SetSessionUserId,
#      set_config_by_name, set_config_option or SetConfigOption of "role"
#      or "session_authorization", and in a string literal (adjacent
#      literals joined) SET [LOCAL] ROLE, SESSION AUTHORIZATION or
#      set_config('role' | 'session_authorization'), or a macro holding any
#      of these -- are refused but for the literals SWITCH_OK names, by
#      file and literal, with why.  src/ and enterprise/src are read.
#
# KNOWN LIMITS: a pin applied by ALTER FUNCTION ... SET search_path (the
# tree has none), a chain of calls that crosses into another .c file, and a
# literal split over lines or assembled from pieces are not seen.
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0

# --- 1 and 2: the literals ------------------------------------------------
workers=$(grep -rl 'BackgroundWorkerInitializeConnection' src --include='*.c' || true)
while IFS= read -r hit; do
    [ -z "$hit" ] && continue
    file=${hit%%:*}
    list=$(printf '%s\n' "$hit" | sed -E 's/.*search_path[[:space:]]*(=|TO)[[:space:]]*([^"]*)".*/\2/')
    pos_pub=-1; pos_cat=-1; i=0
    IFS=',' read -ra parts <<< "$list"
    for p in "${parts[@]}"; do
        p=$(printf '%s' "$p" | tr -d '[:space:]')
        [ "$p" = "public" ] && pos_pub=$i
        [ "$p" = "pg_catalog" ] && pos_cat=$i
        i=$((i + 1))
    done
    if [ "$pos_pub" -ge 0 ] && { [ "$pos_cat" -lt 0 ] || [ "$pos_pub" -lt "$pos_cat" ]; }; then
        echo "public ahead of pg_catalog: $hit"
        fail=1
    elif [ "$pos_pub" -ge 0 ] && printf '%s\n' "$workers" | grep -cx "$file" >/dev/null; then
        echo "public in a background worker's search_path: $hit"
        fail=1
    fi
done < <(grep -rnE '"[^"]*search_path[[:space:]]*(=|TO)[^"]*"' src --include='*.c' || true)

# --- 3: re-pathing a pinned function ---------------------------------------
sql_files=$(find sql/extension sql/modules -name '*.sql' -not -path '*/versions/*' | sort)

pinned_in() {   # $1 = C symbol; prints the SQL files that declare it pinned
    local sym=$1
    # shellcheck disable=SC2086
    awk -v S="'$sym'" '
        /CREATE (OR REPLACE )?FUNCTION/ { blk = ""; inb = 1 }
        inb { blk = blk "\n" $0 }
        inb && /;[[:space:]]*$/ {
            if (index(blk, S) && blk ~ /SET[[:space:]]+search_path/) print FILENAME
            inb = 0
        }' $sql_files | sort -u
}

callers_of() {  # $1 = file, $2 = function; the file's functions that call it
    awk -v T="$2" '
        /^[A-Za-z_][A-Za-z0-9_]*\(/ { cur = $0; sub(/\(.*/, "", cur) }
        /^[[:space:]]*(\*|\/\*|\/\/)/ { next }      # comments name functions too
        cur != T && $0 ~ ("(^|[^A-Za-z0-9_])" T "\\(") { print cur }' "$1" | sort -u
}

for f in $(grep -rl 'pdb_ensure_schema_path();' src --include='*.c' || true); do
    # enclosing function of each call, then every function of the same file
    # that reaches it through a chain of static helpers (a fixpoint)
    callers=$(awk '
        /^[A-Za-z_][A-Za-z0-9_]*\(/ { fn = $0; sub(/\(.*/, "", fn) }
        /pdb_ensure_schema_path\(\);/ { print fn }' "$f" | sort -u)
    for fn in $callers; do
        cands=" $fn "
        frontier="$fn"
        while [ -n "$frontier" ]; do
            next_frontier=""
            for g in $frontier; do
                for c in $(callers_of "$f" "$g"); do
                    case "$cands" in *" $c "*) ;; *) cands="$cands$c "; next_frontier="$next_frontier $c" ;; esac
                done
            done
            frontier=$next_frontier
        done
        for s in $cands; do
            where=$(pinned_in "$s")
            if [ -n "$where" ]; then
                echo "pdb_ensure_schema_path() in $f:$fn re-paths $s, pinned in: $(echo $where)"
                fail=1
            fi
        done
    done
done

# --- 4: SQL run as another role resolves names in pg_catalog, pg_temp ----
python3 - <<'PY' || fail=1
import re, subprocess, sys

def strip_c(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)

def functions(t):
    out = {}
    for m in re.finditer(r"^(?=[A-Za-z_])(?:static\s+)?(?:inline\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        if m.group(1) in ("if", "for", "while", "switch", "return"):
            continue
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    out.setdefault(m.group(1), t[i:j + 1])
                    break
    return out

def block_start(body, pos):
    """Index of the '{' of the innermost block holding pos."""
    d = 0
    for i in range(pos - 1, -1, -1):
        if body[i] == "}":
            d += 1
        elif body[i] == "{":
            if d == 0:
                return i
            d -= 1
    return -1

def stmt_prefix(body, pos):
    i = max(body.rfind(";", 0, pos), body.rfind("{", 0, pos), body.rfind("}", 0, pos))
    return body[i + 1:pos]

# Another way to change who SQL runs as, outside the pinned switch: none is
# allowed but those listed, with why.
OTHER_SWITCH = re.compile(r"\b(SetCurrentRoleId|SetSessionAuthorization|SetSessionUserId)\s*\(|"
                          r"\bset_config_by_name\b|"
                          r'\b(?:set_config_option|SetConfigOption)\s*\(\s*"(role|session_authorization)"')
# A literal that is a whole role-switching statement (a message that merely
# mentions SET ROLE is not one), or that calls set_config of the role.
SQL_SWITCH = re.compile(r'"\s*(?:RE)?SET\s+(?:LOCAL\s+|SESSION\s+)?(?:ROLE|SESSION\s+AUTHORIZATION)'
                        r'(?:\s+(?:%[sIL]|[A-Za-z_]\w*|\'[^\'"]*\'|TO\s+\S+|=\s*\S+))?\s*;?\s*"|'
                        r"set_config\s*\(\s*'(?:role|session_authorization)'", re.I)
# The role-switching SQL allowed, by file and literal, with why.
SWITCH_OK = {
}
bad = []
files = subprocess.run(["git", "ls-files", "src/*.c", "src/*.h", "enterprise/src/*.c",
                        "enterprise/src/*.h"],
                       capture_output=True, text=True).stdout.split()
pin = restore = None
for p in files:
    raw = open(p, encoding="utf-8", errors="replace").read()
    # adjacent string literals are one literal to the compiler
    src = re.sub(r'"\s*\n?\s*"', "", strip_c(raw))
    for m in re.finditer(r"^#\s*define\s+(\w+)(?:\([^)]*\))?[ \t]*((?:.*\\\n)*.*)$", src, re.M):
        if re.search(r"\bSetUserIdAndSecContext\s*\(", m.group(2)) or \
                OTHER_SWITCH.search(m.group(2)) or SQL_SWITCH.search(m.group(2)):
            bad.append(f"{p}: macro {m.group(1)} switches identity: switch where this rule sees it")
    for m in OTHER_SWITCH.finditer(src):
        bad.append(f"{p}:{src.count(chr(10), 0, m.start()) + 1}: {m.group(0).strip()} changes the "
                   "role SQL runs as outside the pinned switch (SetUserIdAndSecContext under "
                   "pdb_owner_search_path_pin)")
    for m in SQL_SWITCH.finditer(src):
        lit = re.search(r'"(?:\\.|[^"\\\n])*"', src[m.start():])
        if lit and (p, lit.group(0)) in SWITCH_OK:
            continue
        bad.append(f"{p}:{src.count(chr(10), 0, m.start()) + 1}: SQL that switches role "
                   f"({m.group(0).strip()[:40]}): switch with SetUserIdAndSecContext under the pin")
    if not p.endswith(".c"):
        continue
    fs = functions(src)
    pin = fs.get("pdb_owner_search_path_pin", pin)
    restore = fs.get("pdb_owner_search_path_restore", restore)
    for fn, body in fs.items():
        for m in re.finditer(r"\bSetUserIdAndSecContext\s*\(\s*([^,]+),", body):
            arg = m.group(1).strip()
            if arg in ("save_userid", "saved_userid", "save_uid"):
                continue                # the restore
            sw = m.start()
            pins = [x.start() for x in re.finditer(r"\bpdb_owner_search_path_pin\s*\(\s*\)", body[:sw])]
            if not pins:
                bad.append(f"{p}: {fn} switches to {arg} without pdb_owner_search_path_pin() before it")
                continue
            pp = pins[-1]
            if block_start(body, pp) != block_start(body, sw) or \
                    re.search(r"\b(if|else|for|while|switch|case)\b|\?", stmt_prefix(body, pp)):
                bad.append(f"{p}: {fn} takes pdb_owner_search_path_pin() in a branch, not "
                           "unconditionally in the block of its switch")
            rest = body[sw:]
            rs = re.search(r"\bpdb_owner_search_path_restore\s*\(", rest)
            if rs is None:
                bad.append(f"{p}: {fn} switches to {arg} without pdb_owner_search_path_restore() after it")
                continue
            if "PG_TRY()" in body:
                fin = body.find("PG_FINALLY()")
                end = body.find("PG_END_TRY()", fin)
                at = sw + rs.start()
                if fin < 0 or not (fin < at < end):
                    bad.append(f"{p}: {fn} restores the search_path pin outside PG_FINALLY: an "
                               "error leaves the owner's path pinned for the caller")
for (fp, lit), why in SWITCH_OK.items():
    try:
        joined = re.sub(r'"\s*\n?\s*"', "", strip_c(open(fp, encoding="utf-8").read()))
    except OSError:
        joined = ""
    if lit not in joined:
        bad.append(f"SWITCH_OK lists {lit} in {fp}, which is gone: remove the entry")
if pin is None or not re.search(r'set_config_option\s*\(\s*"search_path"\s*,\s*"pg_catalog, pg_temp"'
                                r'\s*,[^,]+,[^,]+,\s*GUC_ACTION_SAVE\s*,\s*true\s*,', pin) \
        or "NewGUCNestLevel()" not in pin:
    bad.append("pdb_owner_search_path_pin does not set search_path to \"pg_catalog, pg_temp\" "
               "(GUC_ACTION_SAVE, changeVal true) at a new GUC nest level")
if restore is None or not re.search(r"\bAtEOXact_GUC\s*\(\s*false\s*,\s*nest\s*\)", restore):
    bad.append("pdb_owner_search_path_restore does not call AtEOXact_GUC(false, nest)")
for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY

if [ "$fail" -ne 0 ]; then
    echo
    echo "check-spi-search-path: keep pg_catalog ahead of public, keep public out of"
    echo "background workers' paths, and let a pinned function keep its pin (see the header)."
    exit 1
fi
echo "check-spi-search-path: every search_path the engine sets keeps pg_catalog first; no pinned function is re-pathed"
