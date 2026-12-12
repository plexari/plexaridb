#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-role-keys.sh -- tables name a role by identifier, not by its name.
#
# THE CLASS
#
# A table that records "this role may read that label", "this role must
# not see that property" or "this role may run so many queries" under the
# role's name follows the name, not the role.  ALTER ROLE ... RENAME moves
# the role away from its rows: its grants, masks and limits stop applying,
# so a renamed role reads unmasked or runs unlimited.  A new role created
# under a dropped role's name picks the rows up and inherits the dropped
# role's grants.  A regrole column follows the role through a rename, and
# pg_dump writes it as the role's name, so a restore reads it back by name
# instead of by a number the new cluster gives another role.
#
# A row whose role was dropped matches nothing, since every read resolves
# the role by identifier, but it stays in the table until it is swept.
# Were the sweep to ask anything but whether the role exists, a role could
# get its own masks swept: dropping what it owns is something a role may
# do to itself.  And pg_dump writes an extension's table only when it is
# marked, so an unmarked table restores empty; marked without a filter, a
# dropped role's row restores as a bare number naming another role.
#
# THE RULES
#
# 1. In the extension's SQL (sql/extension, sql/modules) and the
#    enterprise extension's (enterprise/sql), a table column that names a
#    role is REGROLE, whether CREATE TABLE or ALTER TABLE ... ADD COLUMN
#    declares it.  A column names a role when its name says so (role,
#    user, grantee, grantor, member, principal, actor, owner,
#    registered_by or created_by in it) or when its default is
#    current_user, session_user or current_role.  A listed exemption
#    gives its reason; one matching no column fails.
# 2. A sweep function (_pdb_..._rows_sweep, one definition each) deletes
#    from every table with a REGROLE column, and its condition is the
#    role's existence alone, on that table's REGROLE column:
#      <alias>.<col>::oid <> 0
#      AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = <alias>.<col>::oid)
#    (pg_roles may be written pg_catalog.pg_roles).  Each extension's
#    sweeps delete from its own tables only: the core's are swept by core
#    code, never by the enterprise extension's, which a core install does
#    not have.  A table has one REGROLE column.  A table listed in RELEASE,
#    whose rows outlive their role, is swept by releasing the role instead:
#      UPDATE <table> <alias> SET <col> = NULL WHERE <the same condition>
# 3. Every table with a REGROLE column that an extension script creates
#    (sql/extension, enterprise/sql) is marked with
#    pg_extension_config_dump, under a filter that keeps the rows of
#    existing roles (and of 0, PUBLIC or every role) and nothing else, and
#    so is the sequence of each of its serial columns.  The tables of
#    sql/modules are ordinary tables, which pg_dump writes whole.  A
#    table listed in NO_DUMP, with its reason, is left unmarked.
# 4. A table with a REGROLE column and a column of code (a TEXT, VARCHAR
#    or JSON column named query, sql, statement, body, command, script,
#    cypher or code, with an optional prefix and an optional _text suffix,
#    as query_text) holds code that runs as that role, so a row bound to
#    the wrong role runs code with that role's rights.  Such a table:
#    - refuses the identifier 0 (PUBLIC), which is no role to run as:
#      CHECK (<col>::oid <> 0) on the column;
#    - stamps each row with its cluster's system identifier
#      (cluster_stamp BIGINT NOT NULL DEFAULT _pdb_cluster_stamp()), so a
#      row restored from another cluster, where a dropped role's bare
#      number may name another role, runs for no one.  A function that
#      reads the table and runs a row's code (EXECUTE <record>.<field>)
#      compares cluster_stamp in each of its reads, and a function that is called
#      somewhere (PERFORM) deletes the rows whose stamp is not
#      _pdb_cluster_stamp();
#    - has an AFTER INSERT OR UPDATE OR DELETE row trigger whose function
#      reads both NEW.<col> and OLD.<col>, so a role granted write access
#      writes only its own rows, checked on the row as stored, past any
#      BEFORE trigger; and a BEFORE TRUNCATE statement trigger, since
#      TRUNCATE fires no row trigger.
#
# Comments are left out of what is read.  In a tree without enterprise/
# (the Apache 2.0 core alone) the core's files are checked by themselves.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import os
import re
import sys

HAVE_ENT = os.path.isdir("enterprise/sql")
CORE_EXT = sorted(glob.glob("sql/extension/*.sql"))
CORE_MOD = sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
ENT = sorted(glob.glob("enterprise/sql/*.sql")) if HAVE_ENT else []

# (table, column) -> why it may hold a role's name, or something that only
# looks like one.  The enterprise entries are expected only where
# enterprise/ is.
EXEMPT_CORE = {
    ("pdb_audit_log", "changed_by"):
        "an audit record: the name the writer had when it wrote, kept as history",
    ("pdb_graph_types", "created_by"):
        "a record of who created the type, kept as history; it decides nothing",
    ("pdb_user_functions", "created_by"):
        "a record of who registered the function, kept as history; it decides nothing",
    ("pdb_sensitive_properties", "added_by"):
        "a record of who listed the property, kept as history; it decides nothing",
    ("pdb_rls_record", "enforce_role_backstop"):
        "a switch pdb_enable_rls was called with, not a role",
    ("pdb_rls_record", "tenant_role_prefix"):
        "the name prefix pdb_enable_rls was called with, kept to call it again; it names no one role",
    ("pdb_sessions", "user_agent"):
        "a client's software name, not a role",
    ("pdb_mapped_graph_owner", "owner_oid"):
        "the owner held by identifier already (an oid the C reader reads as one); the table is not dumped",
    ("_pdb_graph_dump_park", "parked_by"):
        "the login a restore's rows arrived under, compared with SESSION_USER at the end row; "
        "the rows last until that end row or the janitor's sweep, and a role renamed meanwhile "
        "only refuses that restore",
    ("pdb_mapped_graph_owner", "owner_name"):
        "the owner's name beside its identifier, for messages; the identifier decides",
}

# Tables whose rows outlive their role: the sweep releases the role
# (UPDATE ... SET <col> = NULL) under the existence predicate, instead of
# deleting the row.
RELEASE = {
    "pdb_edge_types":
        "a relationship type's id is never reused, so the type stays and only its charge "
        "against the edge-type quota is released",
}
# Extension-script tables with a REGROLE column that pg_dump is not to
# write: graph data, which the backups page restores by COPY with the rest
# of the graph.
NO_DUMP = {
    "pdb_edge_types":
        "the relationship-type catalog is graph data: pg_dump carries it through pdb_graph_dump, "
        "which restores it before the relationships that refer to its ids",
}
EXEMPT_ENT = {
    ("pdb_audit_reset_log", "reset_by"):
        "an audit record: the name the caller had at the reset, kept as history",
    ("pdb_license_state", "installed_by"):
        "a record of who installed the license, kept as history; it decides nothing",
}

TABLE = re.compile(r"CREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:\w+\.)?(\w+)\s*\((.*?)\)\s*"
                   r"(?:PARTITION\s+BY\s+[^;]*)?;", re.S | re.I)
ROLEISH = re.compile(r"(role|user|grantee|grantor|member|principal|actor|owner|registered_by|created_by)", re.I)
ADD_COLUMN = re.compile(r"ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?(?:\w+\.)?(\w+)\s+(.*?);", re.S | re.I)
IDENTITY_DEFAULT = re.compile(r"\bDEFAULT\s+(current_user|session_user|current_role)\b", re.I)


def strip(text):
    return re.sub(r"--[^\n]*", "", text)


def flat(x):
    return re.sub(r"\s+", " ", x).strip()


def columns(body):
    body = strip(body)
    depth, cur, out = 0, "", []
    for ch in body:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += ch
    out.append(cur)
    for c in out:
        c = c.strip()
        m = re.match(r"(\w+)\s+(\w+(?:\s+VARYING)?)", c, re.I)
        if not m or m.group(1).upper() in ("PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "CONSTRAINT", "EXCLUDE"):
            continue
        yield m.group(1), m.group(2), c


bad = []


def check_group(files, exempt, label):
    """Rules 1 to 3 over one group of files; returns its REGROLE tables."""
    seen = set()
    regrole = {}          # table -> its REGROLE column
    in_script = set()     # tables an extension script creates
    serials = {}          # table -> its serial columns
    decls = {}            # table -> {column: its declaration}
    corpus = ""
    for path in files:
        text = open(path, encoding="utf-8").read()
        corpus += strip(text)
        # Read with comments blanked (newlines kept, so line numbers hold): a
        # comment holding ");" would otherwise end a table's columns early.
        found = [(t.group(1), t.start(), t.group(2)) for t in TABLE.finditer(strip(text))]
        # Columns added later, one ADD COLUMN at a time, read the same way.
        for a in ADD_COLUMN.finditer(strip(text)):
            for c in re.finditer(r"ADD\s+(?:COLUMN\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(\w+\s+[^,]*)",
                                 a.group(2), re.I):
                found.append((a.group(1), a.start(), c.group(1)))
        for table, start, body in found:
            line = text.count("\n", 0, start) + 1
            for col, typ, decl in columns(body):
                decls.setdefault(table, {})[col] = (typ, flat(decl))
                if typ.upper() == "REGROLE":
                    if table in regrole and regrole[table] != col:
                        bad.append(f"{path}:{line}: {table} has two REGROLE columns ({regrole[table]}, "
                                   f"{col}); this check sweeps and filters one per table")
                    regrole[table] = col
                    if not path.startswith("sql/modules/"):
                        in_script.add(table)
                    continue
                if typ.upper() in ("SERIAL", "BIGSERIAL", "SMALLSERIAL"):
                    serials.setdefault(table, []).append(col)
                if not (ROLEISH.search(col) or IDENTITY_DEFAULT.search(decl)):
                    continue
                if (table, col) in exempt:
                    seen.add((table, col))
                    continue
                bad.append(f"{path}:{line}: {table}.{col} is {typ}: a role is named by REGROLE, so a "
                           "rename keeps its rows and a new role under an old name gets none")
    for key in sorted(set(exempt) - seen):
        bad.append(f"check-role-keys.sh: {label} exemption {key[0]}.{key[1]} matches no column")

    # Rule 2: the sweeps.
    swept = set()
    names = re.findall(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(_pdb_\w*rows_sweep)\s*\(", corpus, re.I)
    for name in sorted(set(names)):
        if names.count(name) > 1:
            bad.append(f"{label}: {name}() is defined {names.count(name)} times; only one is checked")
    for sm in re.finditer(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(_pdb_\w*rows_sweep)\s*\(\s*\).*?\$\$(.*?)\$\$",
                          corpus, re.S | re.I):
        fn, fbody = sm.group(1), sm.group(2)
        for d in re.finditer(r"DELETE\s+FROM\s+(\w+)\s+(\w+)\s+WHERE\s+(.*?);", fbody, re.S | re.I):
            table, alias, where = d.group(1), d.group(2), flat(d.group(3))
            swept.add(table)
            if table not in regrole:
                bad.append(f"{fn}: sweeps {table}, which is not a REGROLE table of its own "
                           f"extension ({label}); each extension sweeps its own tables")
                continue
            col = regrole[table]
            want = {f"{alias}.{col}::oid <> 0 AND NOT EXISTS "
                    f"(SELECT 1 FROM {cat}pg_roles r WHERE r.oid = {alias}.{col}::oid)"
                    for cat in ("", "pg_catalog.")}
            if where not in want:
                bad.append(f"{fn}: the sweep of {table} asks more than whether the role exists: {where}")
        for u in re.finditer(r"UPDATE\s+(\w+)\s+(\w+)\s+SET\s+(\w+)\s*=\s*NULL\s+WHERE\s+(.*?);",
                             fbody, re.S | re.I):
            table, alias, col, where = u.group(1), u.group(2), u.group(3), flat(u.group(4))
            swept.add(table)
            if table not in regrole or table not in RELEASE:
                bad.append(f"{fn}: releases roles in {table}, which is not a REGROLE table of its own "
                           f"extension ({label}) listed in RELEASE")
                continue
            if col != regrole[table]:
                bad.append(f"{fn}: releases {table}.{col}, not its REGROLE column {regrole[table]}")
            want = {f"{alias}.{regrole[table]}::oid <> 0 AND NOT EXISTS "
                    f"(SELECT 1 FROM {cat}pg_roles r WHERE r.oid = {alias}.{regrole[table]}::oid)"
                    for cat in ("", "pg_catalog.")}
            if where not in want:
                bad.append(f"{fn}: the release in {table} asks more than whether the role exists: {where}")
        if re.search(r"UPDATE\s+\w+\s+SET\b", fbody, re.I):
            bad.append(f"{fn}: an UPDATE without an alias, so its condition cannot be checked")
        if re.search(r"DELETE\s+FROM\s+\w+\s*(?:WHERE|;)", fbody, re.I):
            bad.append(f"{fn}: a DELETE without an alias, so its condition cannot be checked")
    for table in sorted(set(regrole) - swept):
        bad.append(f"{label}: {table} names roles by REGROLE and no _pdb_..._rows_sweep() of "
                   "its own extension sweeps it")

    # Rule 3: the dump marks.
    marks = {m.group(1): flat(m.group(2)) for m in re.finditer(
        r"pg_extension_config_dump\(\s*'(\w+)'\s*,\s*'((?:[^']|'')*)'\s*\)", corpus)}
    for table in sorted(in_script):
        col = regrole[table]
        if table in NO_DUMP:
            continue
        ok = {flat(f"WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = {col}::oid)"),
              flat(f"WHERE {col}::oid = 0 OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles r "
                   f"WHERE r.oid = {col}::oid)")}
        if table not in marks:
            bad.append(f"{table} names roles by REGROLE and is not marked with pg_extension_config_dump: "
                       "a pg_dump restores it empty")
        elif marks[table] not in ok:
            bad.append(f"{table}'s dump filter is not the existence filter: {marks[table] or '(none)'}")
        # A restored table whose sequence starts again at 1 refuses every
        # write after the restore: its identifiers collide.
        for scol in serials.get(table, []):
            seq = f"{table}_{scol}_seq"
            if seq not in marks:
                bad.append(f"{seq} is not marked with pg_extension_config_dump: a restore "
                           "starts it again at 1 and the next write collides")

    # Rule 4: tables of SQL that runs as a role.
    bodies = {m.group(1): m.group(3) for m in re.finditer(
        r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:\w+\.)?(\w+)\s*\(.*?\$(\w*)\$(.*?)\$\2\$", corpus, re.S | re.I)}
    for table in sorted(regrole):
        cols = decls.get(table, {})
        if not any(t.upper() in ("TEXT", "VARCHAR", "CHARACTER VARYING", "JSON", "JSONB")
                   and re.fullmatch(r"(\w+_)?(query|sql|statement|body|command|script|cypher|code)(_text)?",
                                    c, re.I)
                   for c, (t, _) in cols.items()):
            continue
        col = regrole[table]
        if not re.search(rf"CHECK \(\s*{col}::oid <> 0\s*\)", cols.get(col, ("", ""))[1], re.I):
            bad.append(f"{table} runs SQL as {col} and does not refuse 0: add "
                       f"CHECK ({col}::oid <> 0) to the column")
        if cols.get("cluster_stamp", ("", ""))[1].lower() != \
                "cluster_stamp bigint not null default _pdb_cluster_stamp()":
            bad.append(f"{table} runs SQL as {col} and its rows carry no cluster_stamp BIGINT NOT NULL "
                       "DEFAULT _pdb_cluster_stamp(): a row restored from another cluster runs")
        guarded = False
        for t in re.finditer(rf"CREATE\s+(?:OR\s+REPLACE\s+)?TRIGGER\s+\w+\s+AFTER\s+INSERT\s+OR\s+"
                             rf"UPDATE\s+OR\s+DELETE\s+ON\s+(?:\w+\.)?{table}\s+FOR\s+EACH\s+ROW\s+"
                             rf"EXECUTE\s+(?:FUNCTION|PROCEDURE)\s+(?:\w+\.)?(\w+)\s*\(", corpus, re.I):
            body = bodies.get(t.group(1), "")
            if f"NEW.{col}" in body and f"OLD.{col}" in body:
                guarded = True
        if not guarded:
            bad.append(f"{table} runs SQL as {col} and has no AFTER INSERT OR UPDATE OR DELETE row "
                       f"trigger reading NEW.{col} and OLD.{col}: a grantee writes another role's rows")
        if not re.search(rf"CREATE\s+(?:OR\s+REPLACE\s+)?TRIGGER\s+\w+\s+BEFORE\s+TRUNCATE\s+ON\s+"
                         rf"(?:\w+\.)?{table}\s+FOR\s+EACH\s+STATEMENT\s+EXECUTE\s+", corpus, re.I):
            bad.append(f"{table} runs SQL as {col} and has no BEFORE TRUNCATE trigger: a grantee "
                       "holding TRUNCATE removes every role's rows")
        for fn, body in bodies.items():
            reads = len(re.findall(rf"\bFROM\s+(?:\w+\.)?{table}\b", body, re.I))
            if reads and re.search(r"\bEXECUTE\s+\w+\.\w+", body, re.I) and \
                    len(re.findall(r"\.cluster_stamp\s*=", body)) < reads:
                bad.append(f"{fn}() runs the code in {table} and reads it {reads} times, not each "
                           "comparing its cluster_stamp: a row from another cluster runs")
        sweepers = [fn for fn, body in bodies.items()
                    if re.search(rf"DELETE\s+FROM\s+(?:\w+\.)?{table}\s+(\w+)\s+WHERE\s+\1\.cluster_stamp\s*<>\s*"
                                 r"_pdb_cluster_stamp\(\)", body, re.I)]
        if not any(re.search(rf"PERFORM\s+(?:\w+\.)?{fn}\s*\(", corpus, re.I) for fn in sweepers):
            bad.append(f"{table} runs SQL as {col} and no function that is called (PERFORM) deletes its "
                       "rows of another cluster's stamp")
    return regrole


core = check_group(CORE_EXT + CORE_MOD, EXEMPT_CORE, "core")
ent = check_group(ENT, EXEMPT_ENT, "enterprise") if HAVE_ENT else {}

if bad:
    print("check-role-keys: a table names a role by its name, or its rows outlive the role:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-role-keys: OK -- role columns are REGROLE; {len(core)} core and {len(ent)} "
      "enterprise tables swept by the role's existence"
      + ("" if HAVE_ENT else " (no enterprise/ in this tree)"))
PY
