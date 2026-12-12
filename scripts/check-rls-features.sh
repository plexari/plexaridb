#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-rls-features.sh -- switching one row-security feature off never
# leaves another's policies unenforced, and user isolation admits no write
# to a row that is not the user's.
#
# Two features install policies on the graph tables: pdb_enable_rls
# (labels, relationship types, tenant, operations) and
# pdb_enable_user_isolation.  It holds only while:
#   1. nothing turns row security on or off, or forces it, on pdb_nodes,
#      pdb_edges_topology or pdb_edge_payload but _pdb_rls_settle, which
#      decides each table by whether any policy remains on it
#      (pdb_rls_policies_remain), and every table is named literally;
#   2. the tables whose policy follows a node or a relationship are never
#      switched off: they are switched on once, at install
#      (001_schema.sql), and forced or unforced only by _pdb_rls_settle;
#   3. each feature's enable and disable function takes the settle lock as
#      its first statement (after an argument refusal) and calls
#      _pdb_rls_settle() before it returns;
#   4. each feature creates and drops only its own policy names -- user
#      isolation's all carry "_user_", pdb_enable_rls's none -- and its
#      disable drops every name its enable creates;
#   5. user isolation's write policies admit no unowned row: the only
#      "creator_id' IS NULL" arms are in its select policies;
#   6. pdb_enable_user_isolation refuses add_trigger := false before it
#      changes anything, and attaches the node creator guard, the
#      relationship guards and the relationship stamp (check-tenant-stamp.sh
#      holds the guards' shapes);
#   7. the two relationship tables' policies cannot recurse: the payload's
#      follow the topology (an EXISTS as the invoker, for SELECT, UPDATE and
#      DELETE), so no policy on the topology reads the payload -- user
#      isolation's read the creator through pdb_edge_creator_admits and
#      _owns -- and pdb_enable_rls refuses to run over one that does;
#   8. those helpers take an edge id and return a boolean, STABLE, PARALLEL
#      SAFE and not SECURITY DEFINER, and answer only about the session's
#      user: each tests plexaridb.current_user_id first, reads the payload
#      through the store (pdb_tam_edge_props_by_id), never through SPI, and
#      reads no other setting;
#   9. no write is a silent no-op: pdb_enable_rls's base admits every
#      command (FOR ALL), and user isolation's update policies on nodes,
#      relationships and their properties filter nothing (USING (true)),
#      with no delete policy on them -- the creator guards refuse a row the
#      user does not own, with an error;
#  10. every follower table, the full-text documents included, is forced
#      and unforced with its parent in the settle step;
#  11. every read rule binds the writes: each restrictive SELECT policy
#      pdb_enable_rls creates has an UPDATE (USING and WITH CHECK) and a
#      DELETE policy on the same table from the same rule -- a SELECT
#      policy alone binds an UPDATE or DELETE only when the statement reads
#      a column, so a bare DELETE would reach the rows it hides;
#  12. every read rule on the relationship properties has an INSERT twin:
#      properties may be inserted for a relationship the rule shows, or for
#      an id that names none apart from this transaction's own writes
#      (pdb_edge_committed: STABLE, STRICT, PARALLEL RESTRICTED, the
#      store's own owner lookup); the creator helpers likewise raise unless
#      pdb_edge_payload is the store's table;
#  13. a row's identity never changes in the store: pdb_tam_tuple_update
#      refuses a new node_id, a payload row's new edge_id and a
#      relationship's new edge_id, for every role -- two live rows under one
#      id would let the properties follow the wrong relationship;
#  14. the role backstop matches its prefix as a prefix (starts_with), not
#      as a LIKE pattern, in which _ and % are wildcards;
#  15. no statement on a store table (pdb_nodes, pdb_edges_topology,
#      pdb_edge_payload) takes ON CONFLICT: the access method has no
#      speculative insertion, so it raises on every write; user isolation's
#      relationship stamp is an INSERT ... WHERE NOT EXISTS, run as the
#      invoker, statement-level;
#  16. the enterprise grant feature (enterprise/sql/150_rls.sql, under the
#      Business Source License) is a
#      third feature on the same tables: rule 1 reads enterprise/ too; its
#      enable, disable and repair functions refuse a non-admin first, then
#      take the settle lock and call _pdb_rls_settle() before they return;
#      its policies are its own -- the base pdb_graph_grant_base and the
#      pdb_node_acl_ / pdb_edge_acl_ rules, each named literally, which no
#      core feature's name shares -- created together by
#      _pdb_graph_acl_create (base and every rule, no handler that could
#      leave a base without its rules) after _pdb_graph_acl_drop, which the
#      disable and the repair use too; every rule is AS RESTRICTIVE and
#      reads the caller's grants only through pdb_my_label_grants and
#      pdb_my_relationship_grants (security_barrier views joining pg_roles,
#      membership by USAGE, never MEMBER); each command's rules test that
#      command's grant (the payload's too); the owner arm reads relowner,
#      never a literal role; and the grant and revoke functions change no
#      policy (they never call the repair);
#  17. no feature's permissive policy can narrow: on pdb_nodes,
#      pdb_edges_topology and pdb_edge_payload every policy any feature
#      creates (sql/, enterprise/) is AS RESTRICTIVE or exactly
#      AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true) -- PostgreSQL ORs
#      permissive policies, so a restriction written as one would be
#      widened by another feature's base;
# This script reads enterprise/ and copies none of it.  Pass a repository
# root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
fail = []

def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()

def files(prefixes, exts):
    out = subprocess.run(["git", "-C", root, "ls-files", "--"] + prefixes,
                         capture_output=True, text=True).stdout.split()
    if not out:   # a teeth copy without .git
        for p in prefixes:
            for d, _, fs in os.walk(os.path.join(root, p)):
                for f in fs:
                    out.append(os.path.relpath(os.path.join(d, f), root))
    return sorted(f for f in out if f.endswith(exts)
                  and "/versions/" not in f and "/generated/" not in f)

def strip_sql_comments(text):
    """Comments blanked, offsets kept."""
    return re.sub(r"--[^\n]*", lambda m: " " * len(m.group(0)), text)

def sql_function(text, name):
    """(start, body) of the plpgsql function `name`'s $$ body, or None."""
    m = re.search(r"CREATE OR REPLACE FUNCTION " + re.escape(name) + r"\(.*?AS \$\$(.*?)\$\$",
                  text, flags=re.S)
    return (m.start(1), m.group(1)) if m else None

MAIN = ("pdb_nodes", "pdb_edges_topology", "pdb_edge_payload")
FOLLOWERS = ("pdb_node_embeddings", "pdb_node_graphs", "pdb_edge_scope",
             "pdb_node_fulltext")
SCHEMA = "sql/extension/001_schema.sql"
# where each follower is switched on
HOMES = {t: (SCHEMA,) for t in FOLLOWERS}
FUNCS = "sql/extension/010_sql_functions.sql"
funcs = read(FUNCS)
settle = sql_function(funcs, "_pdb_rls_settle")
if settle is None:
    fail.append(f"{FUNCS}: no _pdb_rls_settle()")
    settle = (-1, "")
settle_span = (settle[0], settle[0] + len(settle[1]))

# 1, 2. row security switched only in the settle step, tables named literally
toggle = re.compile(r"ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?(\S+)\s+"
                    r"(ENABLE|DISABLE|FORCE|NO\s+FORCE)\s+ROW\s+LEVEL\s+SECURITY", re.I)
for rel in files(["sql", "src", "enterprise"], (".sql", ".c")):
    text = read(rel)
    code = strip_sql_comments(text) if rel.endswith(".sql") else text
    for m in toggle.finditer(code):
        table = m.group(1).strip("\"'").split(".")[-1]
        action = " ".join(m.group(2).upper().split())
        lineno = code.count("\n", 0, m.start()) + 1
        in_settle = rel == FUNCS and settle_span[0] <= m.start() < settle_span[1]
        if not re.fullmatch(r"\w+", table):
            fail.append(f"{rel}:{lineno}: ALTER TABLE {m.group(1)} {action} ROW LEVEL SECURITY: "
                        "name the table literally, so this check can hold it")
        elif table in MAIN and not in_settle:
            fail.append(f"{rel}:{lineno}: {action} ROW LEVEL SECURITY on {table} outside "
                        "_pdb_rls_settle; a feature that switches it itself can leave another "
                        "feature's policies unenforced")
        elif table in FOLLOWERS:
            if action == "DISABLE":
                fail.append(f"{rel}:{lineno}: {table} switched off; its policy follows a node "
                            "or a relationship and stays on")
            elif action == "ENABLE" and rel not in HOMES[table]:
                fail.append(f"{rel}:{lineno}: {table} is switched on at install, in "
                            f"{' or '.join(HOMES[table])}")
            elif action in ("FORCE", "NO FORCE") and not in_settle:
                fail.append(f"{rel}:{lineno}: {action} on {table} outside _pdb_rls_settle; it is "
                            "forced with its node or relationship table")
b = settle[1]
for t in MAIN:
    if not re.search(r"pdb_rls_policies_remain\('" + t + r"'::regclass\)", b):
        fail.append(f"{FUNCS}: _pdb_rls_settle must decide {t} by pdb_rls_policies_remain")
if not re.search(r"^\s*LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload "
                 r"IN SHARE ROW EXCLUSIVE MODE;", b, flags=re.M):
    fail.append(f"{FUNCS}: _pdb_rls_settle must take the settle lock")

# 3, 4. each feature: the lock first, the settle last, its own names only
LOCK = "LOCK TABLE pdb_nodes, pdb_edges_topology, pdb_edge_payload IN SHARE ROW EXCLUSIVE MODE;"
FEATURES = {
    "rls": ("pdb_enable_rls", "pdb_disable_rls"),
    "user": ("pdb_enable_user_isolation", "pdb_disable_user_isolation"),
}
def policy_names(body):
    """Policy names a body creates and drops: literal names, and a
    'prefix_' || cmd loop over the commands it lists."""
    created, dropped = set(), set()
    flat = " ".join(strip_sql_comments(body).split())
    for verb, bucket in (("CREATE POLICY", created), ("DROP POLICY IF EXISTS", dropped)):
        for m in re.finditer(verb + r" (pdb_\w+)", flat):
            bucket.add(m.group(1))
    for m in re.finditer(r"FOREACH cmd IN ARRAY ARRAY\[([^\]]*)\] LOOP (.*?) END LOOP;", flat):
        cmds = re.findall(r"'(\w+)'", m.group(1))
        for stmt in re.finditer(r"EXECUTE format\('(CREATE POLICY|DROP POLICY IF EXISTS) %I"
                                r"[^;]*?'(pdb_\w+_)' \|\| cmd", m.group(2)):
            bucket = created if stmt.group(1) == "CREATE POLICY" else dropped
            bucket.update(stmt.group(2) + c for c in cmds)
    return created, dropped
names = {}
for feature, (enable, disable) in FEATURES.items():
    sets = []
    for fn in (enable, disable):
        f = sql_function(funcs, fn)
        if f is None:
            fail.append(f"{FUNCS}: no {fn}() (renamed? update this list)")
            sets.append((set(), set()))
            continue
        body = strip_sql_comments(f[1])
        # an argument refusal may come first; then the lock
        rest = re.sub(r"^\s*IF add_trigger IS NOT TRUE THEN.*?END IF;", "",
                      body.split("BEGIN", 1)[-1], count=1, flags=re.S)
        first = next((x for x in re.split(r";\s*\n", rest) if x.strip()), "")
        if " ".join(first.split()) + ";" != LOCK:
            fail.append(f"{FUNCS}: {fn} must take the settle lock first ({LOCK})")
        tail = re.findall(r"PERFORM _pdb_rls_settle\(\);\s*RETURN\b", body)
        if len(tail) != 1:
            fail.append(f"{FUNCS}: {fn} must call PERFORM _pdb_rls_settle() just before it returns")
        sets.append(policy_names(f[1]))
    (created, _), (_, dropped) = sets
    names[feature] = created | sets[0][1] | dropped
    if not created:
        fail.append(f"{FUNCS}: {enable} creates no policy this check can name")
    for n in sorted(created - dropped):
        fail.append(f"{FUNCS}: {disable} does not drop {n}, which {enable} creates")
    for n in sorted(names[feature]):
        if (feature == "user") != ("_user_" in n):
            fail.append(f"{FUNCS}: {n} is named against its feature ({feature}): user "
                        "isolation's policies carry _user_, pdb_enable_rls's do not")

# 5. user isolation's write policies admit no unowned row
f = sql_function(funcs, "pdb_enable_user_isolation")
if f:
    body = strip_sql_comments(f[1])
    for m in re.finditer(r"creator_id'\s+IS\s+NULL", body):
        create = None
        for c in re.finditer(r"CREATE POLICY (\S+)", body[:m.start()]):
            create = c.group(1)
        if create not in ("pdb_node_user_select", "pdb_edge_user_select"):
            lineno = funcs.count("\n", 0, f[0] + m.start()) + 1
            fail.append(f"{FUNCS}:{lineno}: an IS NULL arm on creator_id in {create or '?'}; "
                        "only the select policies admit an unowned row (it is read-only to users)")

# 6. add_trigger := false is refused first; the creator guard is attached
    refusal = re.match(r"\s*IF add_trigger IS NOT TRUE THEN(.*?)END IF;",
                       body.split("BEGIN", 1)[-1], flags=re.S)
    if not (refusal and re.match(r"\s*RAISE EXCEPTION\b", refusal.group(1))):
        fail.append(f"{FUNCS}: pdb_enable_user_isolation must refuse add_trigger := false "
                    "(IF add_trigger IS NOT TRUE THEN RAISE ...) before anything else")
    for fn in ("pdb_node_creator_guard()", "pdb_payload_creator_guard()",
               "pdb_edge_creator_guard()", "_pdb_edge_creator_stamp()"):
        if "EXECUTE FUNCTION " + fn not in body:
            fail.append(f"{FUNCS}: pdb_enable_user_isolation must attach {fn}")
    if not re.search(r"CREATE TRIGGER ab_pdb_edge_user_stamp AFTER INSERT ON pdb_edges_topology "
                     r"REFERENCING NEW TABLE AS stamp_new FOR EACH STATEMENT "
                     r"EXECUTE FUNCTION _pdb_edge_creator_stamp\(\);", " ".join(body.split())):
        fail.append(f"{FUNCS}: the relationship stamp must be statement-level, AFTER INSERT on "
                    "pdb_edges_topology, with its transition table")

# 7. no recursion between the relationship tables' policies
def statements(body):
    return [x for x in re.split(r";\s*\n", strip_sql_comments(body)) if x.strip()]
for fn in ("pdb_enable_rls", "pdb_enable_user_isolation"):
    f = sql_function(funcs, fn)
    if f is None:
        continue
    for st in statements(f[1]):
        flat = " ".join(st.split())
        rule = re.search(r"\bendpoint_rule :=(.*)$", flat)
        if ((re.search(r"CREATE POLICY \S+ ON pdb_edges_topology\b", flat) and "pdb_edge_payload" in flat)
                or (rule and "pdb_edge_payload" in rule.group(1))):
            fail.append(f"{FUNCS}: {fn} gives a pdb_edges_topology policy a read of "
                        f"pdb_edge_payload ({flat[:80]}...); the payload's policies read the "
                        "topology, so the two would recurse")
f = sql_function(funcs, "pdb_enable_rls")
if f:
    body = " ".join(strip_sql_comments(f[1]).split())
    if not (re.search(r"p.polrelid = 'pdb_edges_topology'::regclass", body)
            and "LIKE '%pdb_edge_payload%'" in body and "RAISE EXCEPTION" in body):
        fail.append(f"{FUNCS}: pdb_enable_rls must refuse to install the payload's policies over "
                    "a pdb_edges_topology policy that reads pdb_edge_payload")
    m = re.search(r"follows_rule := '([^;]*?)';", body)
    if not m or "pdb_edges_topology" not in m.group(1):
        fail.append(f"{FUNCS}: pdb_enable_rls's follows_rule must be an EXISTS on pdb_edges_topology")
    for cmd in ("select", "update", "delete"):
        if not re.search(r"CREATE POLICY pdb_edge_payload_follows_" + cmd + r" ON pdb_edge_payload "
                         r"AS RESTRICTIVE (?:'\s*')?FOR " + cmd.upper() + r" USING \(%(?:1\$)?s\)[^;]*?follows_rule",
                         body):
            fail.append(f"{FUNCS}: pdb_enable_rls must create pdb_edge_payload_follows_{cmd} "
                        "from follows_rule")
    # 9. the base admits every command
    for table in ("pdb_nodes", "pdb_edges_topology", "pdb_edge_payload"):
        name = "pdb_node_default_policy" if table == "pdb_nodes" else "pdb_edge_default_policy"
        if not re.search(r"CREATE POLICY " + name + r" ON " + table +
                         r" AS PERMISSIVE FOR ALL USING \(true\) WITH CHECK \(true\)", body):
            fail.append(f"{FUNCS}: pdb_enable_rls's base on {table} must admit every command "
                        f"({name} AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true))")
f = sql_function(funcs, "pdb_enable_user_isolation")
if f:
    body = " ".join(strip_sql_comments(f[1]).split())
    if not re.search(r"CREATE POLICY pdb_edge_user_select ON pdb_edges_topology AS RESTRICTIVE "
                     r"FOR SELECT USING \(pdb_edge_creator_admits\(edge_id\)\)", body):
        fail.append(f"{FUNCS}: user isolation's pdb_edge_user_select must read the creator through "
                    "pdb_edge_creator_admits(edge_id)")
    if not re.search(r"CREATE POLICY pdb_edge_user_modify ON pdb_edges_topology AS RESTRICTIVE "
                     r"FOR UPDATE USING \(true\) WITH CHECK \(pdb_edge_creator_owns\(edge_id\)\)", body):
        fail.append(f"{FUNCS}: user isolation's pdb_edge_user_modify on pdb_edges_topology must filter "
                    "nothing and read the creator through pdb_edge_creator_owns(edge_id)")
    if not re.search(r"CREATE POLICY pdb_edge_user_modify ON pdb_edge_payload AS RESTRICTIVE '\s*'FOR "
                     r"UPDATE USING \(true\) WITH CHECK", body):
        fail.append(f"{FUNCS}: user isolation's pdb_edge_user_modify on pdb_edge_payload must filter "
                    "nothing (FOR UPDATE USING (true) WITH CHECK ...): the guard refuses another's")
    if re.search(r"CREATE POLICY pdb_edge_user_delete\b", body):
        fail.append(f"{FUNCS}: user isolation creates pdb_edge_user_delete; a delete it filters "
                    "matches nothing and reports success -- the relationship guards refuse instead")
    if not re.search(r"CREATE POLICY pdb_node_user_modify ON pdb_nodes AS RESTRICTIVE '\s*'FOR UPDATE "
                     r"USING \(true\) WITH CHECK", body):
        fail.append(f"{FUNCS}: user isolation's pdb_node_user_modify must filter nothing "
                    "(FOR UPDATE USING (true) WITH CHECK ...): the trigger refuses another's node")
    if re.search(r"CREATE POLICY pdb_node_user_delete\b", body):
        fail.append(f"{FUNCS}: user isolation creates pdb_node_user_delete; a delete it filters "
                    "matches nothing and reports success -- the trigger refuses instead")

# 15. no ON CONFLICT on a store table
STORE_TABLES = r"(?:plexaridb\.)?(?:pdb_nodes|pdb_edges_topology|pdb_edge_payload)\b"
for rel in files(["sql", "src"], (".sql", ".c")):
    text = (strip_sql_comments(read(rel)) if rel.endswith(".sql")
            else re.sub(r"/\*.*?\*/|//[^\n]*", " ", read(rel), flags=re.S))
    flat = " ".join(text.split())
    for m in re.finditer(r"INSERT INTO " + STORE_TABLES + r"[^;]*?ON CONFLICT", flat, re.I):
        stmt = m.group(0)
        if re.search(r"INSERT INTO \w+", stmt[len("INSERT INTO "):], re.I):
            continue        # a later INSERT into another table took the ON CONFLICT
        fail.append(f"{rel}: an INSERT into a store table with ON CONFLICT ({stmt[:90]}...); "
                    "the access method has no speculative insertion")
stamp = sql_function(funcs, "_pdb_edge_creator_stamp")
if stamp is None:
    fail.append(f"{FUNCS}: no _pdb_edge_creator_stamp()")
else:
    sb = " ".join(strip_sql_comments(stamp[1]).split())
    if not re.search(r"INSERT INTO pdb_edge_payload \(edge_id, properties\) SELECT .* FROM stamp_new n "
                     r"WHERE NOT EXISTS \(SELECT 1 FROM pdb_edge_payload p WHERE p.edge_id = n.edge_id\)",
                     sb) or "ON CONFLICT" in sb.upper():
        fail.append(f"{FUNCS}: _pdb_edge_creator_stamp must stamp only the new relationships with no "
                    "properties (INSERT ... WHERE NOT EXISTS), never ON CONFLICT")
    if re.search(r"CREATE OR REPLACE FUNCTION _pdb_edge_creator_stamp\(\)[^$]*SECURITY DEFINER", funcs):
        fail.append(f"{FUNCS}: _pdb_edge_creator_stamp runs as the invoker: the properties' policies "
                    "must hold the rows it writes")

# 8. the helpers
for fn in ("pdb_edge_creator_admits", "pdb_edge_creator_owns"):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + fn + r"\(edge_id BIGINT\)\s*RETURNS BOOLEAN\s*"
                  r"AS 'MODULE_PATHNAME', '" + fn + r"'\s*LANGUAGE C STABLE STRICT PARALLEL SAFE;",
                  funcs)
    if not m:
        fail.append(f"{FUNCS}: {fn} must be declared (edge_id BIGINT) RETURNS BOOLEAN, LANGUAGE C "
                    "STABLE STRICT PARALLEL SAFE (and never SECURITY DEFINER)")
GUARD = "src/engine/storage/tenant_guard.c"
guard = re.sub(r"/\*.*?\*/|//[^\n]*", lambda m: "\n" * m.group(0).count("\n"), read(GUARD), flags=re.S)
for fn in ("pdb_edge_creator_admits", "pdb_edge_creator_owns"):
    m = re.search(r"^" + fn + r"\(PG_FUNCTION_ARGS\)\s*\{(.*?)\n\}", guard, flags=re.S | re.M)
    if not m:
        fail.append(f"{GUARD}: no {fn}()")
        continue
    body = m.group(1)
    stmts = [l.strip() for l in body.splitlines() if l.strip()]
    first = next((x for x in stmts if not re.match(r"^(?:const\s+)?\w+\s+\**\w+;$", x)), "")
    # pdb_edge_creator_owns answers through pdb_edge_creator_is_user (the
    # membership guard shares it): the read rules apply to that body.
    if fn == "pdb_edge_creator_owns":
        h = re.search(r"^pdb_edge_creator_is_user\(int64 edge_id, const char \*fn\)\s*\{(.*?)\n\}",
                      guard, flags=re.S | re.M)
        if "pdb_edge_creator_is_user(" in body and h:
            body = body + "\n" + h.group(1)
    if first != "if (!pdb_user_active())":
        fail.append(f"{GUARD}: {fn} must test the session's user first (if (!pdb_user_active())); "
                    f"it begins '{first}'")
    if "pdb_tam_edge_props_by_id(" not in body or re.search(r"\bSPI_\w+\(", body):
        fail.append(f"{GUARD}: {fn} must read the payload through pdb_tam_edge_props_by_id, "
                    "never through SPI")
    if re.search(r"plexaridb_(?!current_user_id)\w+|GetConfigOption|current_setting", body):
        fail.append(f"{GUARD}: {fn} reads a setting other than the session's user")

# 11. every read rule binds the writes
f = sql_function(funcs, "pdb_enable_rls")
if f:
    body = " ".join(strip_sql_comments(f[1]).split())
    reads = re.findall(r"CREATE POLICY (\w+) ON (\w+) AS RESTRICTIVE (?:'\s*')?FOR SELECT "
                       r"USING \(%s\)', (\w+)\)", body)
    if not reads:
        fail.append(f"{FUNCS}: pdb_enable_rls creates no read rule this check can see")
    for name, table, var in reads:
        upd = re.search(r"CREATE POLICY \w+ ON " + table + r" AS RESTRICTIVE (?:'\s*')?FOR UPDATE "
                        r"USING \(%1\$s\) WITH CHECK \(%1\$s\)', " + var + r"\)", body)
        dele = re.search(r"CREATE POLICY \w+ ON " + table + r" AS RESTRICTIVE (?:'\s*')?FOR DELETE "
                         r"USING \(%s\)', " + var + r"\)", body)
        if not upd or not dele:
            fail.append(f"{FUNCS}: {name} on {table} reads by {var}, but no "
                        f"{'UPDATE' if not upd else 'DELETE'} policy on {table} holds the rows "
                        f"to {var}: a bare write reaches what the read hides")

# 12. the properties' read rules have insert twins; the probe's shape
f = sql_function(funcs, "pdb_enable_rls")
if f:
    body = " ".join(strip_sql_comments(f[1]).split())
    payload_reads = re.findall(r"CREATE POLICY (\w+) ON pdb_edge_payload AS RESTRICTIVE (?:'\s*')?FOR SELECT "
                               r"USING \(%s\)', (\w+)\)", body)
    if not payload_reads:
        fail.append(f"{FUNCS}: pdb_enable_rls creates no read rule on pdb_edge_payload this check can see")
    for name, var in payload_reads:
        if not re.search(r"CREATE POLICY \w+ ON pdb_edge_payload AS RESTRICTIVE (?:'\s*')?FOR INSERT "
                         r"WITH CHECK \(NOT pdb_edge_committed\(edge_id\) OR %s\)', " + var + r"\)", body):
            fail.append(f"{FUNCS}: {name} reads the properties by {var}, but no INSERT policy holds "
                        f"them to it (WITH CHECK (NOT pdb_edge_committed(edge_id) OR <{var}>)): "
                        "properties could be planted on a relationship the role cannot see")
if not re.search(r"CREATE OR REPLACE FUNCTION pdb_edge_committed\(edge_id BIGINT\)\s*RETURNS BOOLEAN\s*"
                 r"AS 'MODULE_PATHNAME', 'pdb_edge_committed'\s*LANGUAGE C STABLE STRICT PARALLEL RESTRICTED;",
                 funcs):
    fail.append(f"{FUNCS}: pdb_edge_committed must be declared (edge_id BIGINT) RETURNS BOOLEAN, "
                "LANGUAGE C STABLE STRICT PARALLEL RESTRICTED")
m = re.search(r"^pdb_edge_committed\(PG_FUNCTION_ARGS\)\s*\{(.*?)\n\}", guard, flags=re.S | re.M)
if not m or "graph_store_edge_committed(" not in m.group(1) or re.search(r"\bSPI_\w+\(", m.group(1)):
    fail.append(f"{GUARD}: pdb_edge_committed must answer by the store's own owner lookup "
                "(graph_store_edge_committed), never through SPI")
store = read("src/engine/csr/graph_store.c")
gc = re.search(r"^graph_store_edge_committed\(int64 edge_id\)\s*\{(.*?)\n\}", store, flags=re.S | re.M)
go = re.search(r"^gs_edge_owner\(const GsDeltaView \*v, int64 edge_id, int64 \*owner\)\s*\{(.*?)\n\}",
               store, flags=re.S | re.M)
if not gc or "graph_store_delta_view_open_committed(GetActiveSnapshot())" not in gc.group(1) \
        or "gs_edge_owner_unstaged(" not in gc.group(1):
    fail.append("src/engine/csr/graph_store.c: graph_store_edge_committed must run gs_edge_owner_unstaged "
                "over the committed view under the active snapshot")
if not go or "gs_edge_owner_unstaged(" not in go.group(1):
    fail.append("src/engine/csr/graph_store.c: gs_edge_owner (the payload write's lookup) must share "
                "gs_edge_owner_unstaged with the probe")
for fn in ("pdb_edge_creator_admits", "pdb_edge_creator_owns"):
    m = re.search(r"^" + fn + r"\(PG_FUNCTION_ARGS\)\s*\{(.*?)\n\}", guard, flags=re.S | re.M)
    fb = m.group(1) if m else ""
    if fn == "pdb_edge_creator_owns" and "pdb_edge_creator_is_user(" in fb:
        h = re.search(r"^pdb_edge_creator_is_user\(int64 edge_id, const char \*fn\)\s*\{(.*?)\n\}",
                      guard, flags=re.S | re.M)
        fb = h.group(1) if h else ""
    if m and 'store_table_require("pdb_edge_payload", PDB_TAM_KIND_PAYLOAD' not in fb:
        fail.append(f"{GUARD}: {fn} must raise unless pdb_edge_payload is the store's table "
                    "(store_table_require)")

# 13. a row's identity never changes in the store
tam = read("src/engine/tam/graph_tam.c")
tu = re.search(r"^pdb_tam_tuple_update\(.*?\n\}", tam, flags=re.S | re.M)
for test, msg in ((r"DatumGetInt64\(slot->tts_values\[0\]\) != nid", "a node's node_id cannot change"),
                  (r"new_id != pl_id", "a payload row's edge_id cannot change"),
                  (r"new_eid != old_eid", "a relationship's edge_id cannot change")):
    if not tu or not re.search(test + r"\)\s*ereport\(ERROR,", tu.group(0)) or msg not in tu.group(0):
        fail.append(f"src/engine/tam/graph_tam.c: pdb_tam_tuple_update must refuse an update that "
                    f"changes the row's identity ('{msg}')")

# 14. the backstop's prefix is a prefix
f = sql_function(funcs, "pdb_enable_rls")
if f:
    m = re.search(r"backstop_rule := format\((.*?)\);", " ".join(strip_sql_comments(f[1]).split()))
    if not m or "starts_with(current_user::text, %L)" not in m.group(1) or re.search(r"\bLIKE\b", m.group(1), re.I):
        fail.append(f"{FUNCS}: the role backstop must match its prefix with starts_with(current_user::text, "
                    "%L), not LIKE (the prefix's _ and % would be wildcards)")

# 16. the enterprise grant feature settles like the core features
ENT = "enterprise/sql/150_rls.sql"
RBAC = "enterprise/sql/100_rbac.sql"
ENT_BASE = "pdb_graph_grant_base"
ENT_FAMILIES = ("pdb_node_acl_", "pdb_edge_acl_")
ENT_RULES = {"pdb_node_acl_select", "pdb_node_acl_insert", "pdb_node_acl_update", "pdb_node_acl_delete",
             "pdb_edge_acl_select", "pdb_edge_acl_insert", "pdb_edge_acl_update", "pdb_edge_acl_delete",
             "pdb_edge_acl_select_payload", "pdb_edge_acl_update_payload", "pdb_edge_acl_delete_payload",
             "pdb_edge_acl_endpoint_select", "pdb_edge_acl_endpoint_insert",
             "pdb_edge_acl_endpoint_update", "pdb_edge_acl_endpoint_delete"}
if os.path.isdir(os.path.join(root, "enterprise")):
    ent = read(ENT) if os.path.exists(os.path.join(root, ENT)) else ""
    ent = re.sub(r"/\*.*?\*/", lambda m: " " * len(m.group(0)), ent, flags=re.S)
    ent_code = strip_sql_comments(ent)
    flat_ent = " ".join(ent_code.split())
    for fn in ("pdb_enable_graph_rls", "pdb_disable_graph_rls", "pdb_refresh_rls_policies"):
        f = sql_function(ent, fn)
        if f is None:
            fail.append(f"{ENT}: no {fn}() (renamed or moved? update this list)")
            continue
        body = strip_sql_comments(f[1])
        stmts = [" ".join(x.split()) for x in re.split(r";\s*\n", body.split("BEGIN", 1)[-1])
                 if x.strip()]
        if stmts[:2] != ["PERFORM pdb_check_grant_admin()", LOCK[:-1]]:
            fail.append(f"{ENT}: {fn} must refuse a non-admin (PERFORM pdb_check_grant_admin();) "
                        f"and then take the settle lock ({LOCK}) before anything else")
        if len(re.findall(r"PERFORM _pdb_rls_settle\(\);\s*RETURN;\s*END;\s*$", body)) != 1:
            fail.append(f"{ENT}: {fn} must end PERFORM _pdb_rls_settle(); RETURN;")
        flat = " ".join(body.split())
        if fn != "pdb_enable_graph_rls" and "PERFORM _pdb_graph_acl_drop();" not in flat:
            fail.append(f"{ENT}: {fn} must drop the family through _pdb_graph_acl_drop")
        if fn == "pdb_enable_graph_rls" and not re.search(
                r"PERFORM _pdb_graph_acl_drop\(\); PERFORM _pdb_graph_acl_create\(\);", flat):
            fail.append(f"{ENT}: pdb_enable_graph_rls must drop the family, then create it "
                        "(_pdb_graph_acl_drop; _pdb_graph_acl_create)")
    # every policy is its own, named literally
    if re.search(r"CREATE POLICY %I", flat_ent):
        fail.append(f"{ENT}: a policy named through %I; name every policy literally so this check can hold it")
    created = re.findall(r"CREATE POLICY (\w+) ON (\w+)", flat_ent)
    names_made = {n for n, _ in created}
    for n, t in created:
        if n != ENT_BASE and n not in ENT_RULES:
            fail.append(f"{ENT}: CREATE POLICY {n} is not one of the feature's own names "
                        f"({ENT_BASE} or the rules {', '.join(sorted(ENT_RULES))})")
    if sorted(t for n, t in created if n == ENT_BASE) != ["pdb_edge_payload", "pdb_edges_topology", "pdb_nodes"] \
            or not ENT_RULES <= names_made:
        fail.append(f"{ENT}: the family must be {ENT_BASE} on the three tables and every rule "
                    f"({', '.join(sorted(ENT_RULES - names_made)) or 'base'} missing)")
    # created together, nothing swallowed; every rule restrictive; the base admits every row
    c = sql_function(ent, "_pdb_graph_acl_create")
    cb = " ".join(strip_sql_comments(c[1]).split()) if c else ""
    if not c:
        fail.append(f"{ENT}: no _pdb_graph_acl_create()")
    if re.search(r"\bEXCEPTION\s+WHEN\b", cb, re.I):
        fail.append(f"{ENT}: _pdb_graph_acl_create catches an error; a base created without its "
                    "rules would admit every row")
    for n in ENT_RULES | {ENT_BASE}:
        if n not in cb:
            fail.append(f"{ENT}: _pdb_graph_acl_create does not create {n}")
    flat_dq = re.sub(r"'\s*'", "", flat_ent)
    seen_bases = 0
    for m in re.finditer(r"CREATE POLICY (\w+) ON (\w+) ?(AS \w+)", flat_dq):
        if m.group(1) == ENT_BASE:
            seen_bases += 1
            if not flat_dq[m.start():].startswith(
                    f"CREATE POLICY {ENT_BASE} ON {m.group(2)} AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true)"):
                fail.append(f"{ENT}: {ENT_BASE} on {m.group(2)} must be AS PERMISSIVE FOR ALL USING (true) "
                            "WITH CHECK (true)")
        elif m.group(3) != "AS RESTRICTIVE":
            fail.append(f"{ENT}: {m.group(1)} on {m.group(2)} is not AS RESTRICTIVE; a permissive rule "
                        "is widened by another feature's base")
    if seen_bases != 3:
        fail.append(f"{ENT}: expected {ENT_BASE} created on three tables, saw {seen_bases}")
    # the grants are read only through the per-role views, by USAGE, per command
    if re.search(r"pdb_(?:label|relationship)_grants\b", cb):
        fail.append(f"{ENT}: _pdb_graph_acl_create reads a grant table; the rules read the caller's "
                    "grants only through pdb_my_label_grants / pdb_my_relationship_grants")
    for view in ("pdb_my_label_grants", "pdb_my_relationship_grants"):
        m = re.search(r"CREATE OR REPLACE VIEW " + view + r" WITH \(security_barrier\) AS (.*?);", flat_ent)
        if not m or "JOIN pg_roles r ON r.oid = g.role_id::oid" not in m.group(1) \
                or "pg_has_role(current_user, r.oid, 'USAGE')" not in m.group(1):
            fail.append(f"{ENT}: {view} must be a security_barrier view joining pg_roles and testing "
                        "pg_has_role(current_user, r.oid, 'USAGE')")
        if view not in cb:
            fail.append(f"{ENT}: _pdb_graph_acl_create does not read {view}")
    if re.search(r"'MEMBER'", flat_ent):
        fail.append(f"{ENT}: a membership test by MEMBER; a grant counts through USAGE (a NOINHERIT "
                    "membership does not)")
    if re.search(r"'postgres'|\bTO postgres\b", flat_ent):
        fail.append(f"{ENT}: names the role postgres; the owner arm reads relowner of pdb_nodes")
    if "(SELECT pg_has_role(current_user, relowner, ''USAGE'') FROM pg_class WHERE oid = ''plexaridb.pdb_nodes''::regclass)" not in cb:
        fail.append(f"{ENT}: the rules' owner arm must read relowner of pdb_nodes")
    if not (re.search(r"v_labels := format\( 'ARRAY\(SELECT label FROM plexaridb\.pdb_my_label_grants "
                      r"WHERE privilege IN \(%L, ''ALL''\)\)', upper\(v_cmd\)\);", cb)
            and re.search(r"v_types := format\( 'ARRAY\(SELECT type_id FROM plexaridb\.pdb_my_relationship_grants ' "
                          r"'WHERE privilege IN \(%L, ''ALL''\) AND type_id IS NOT NULL\)', upper\(v_cmd\)\);", cb)
            and re.search(r"v_payload_rule := format\([^;]*v_types, v_owner\);", cb)
            and re.search(r"v_edge_rule := format\([^;]*v_types, v_owner\);", cb)
            and re.search(r"v_node_rule := format\([^;]*v_labels, v_owner\);", cb)):
        fail.append(f"{ENT}: each command's rules (the payload's included) must test that command's "
                    "grant: v_labels / v_types built from upper(v_cmd), every rule from them")
    # grants change no policy
    rb = strip_sql_comments(read(RBAC)) if os.path.exists(os.path.join(root, RBAC)) else ""
    for fn in ("pdb_grant_label", "pdb_revoke_label", "pdb_grant_relationship", "pdb_revoke_relationship"):
        f = sql_function(rb, fn)
        if f is None:
            fail.append(f"{RBAC}: no {fn}()")
        elif re.search(r"pdb_refresh_rls_policies|_pdb_graph_acl_|CREATE POLICY|DROP POLICY", f[1]):
            fail.append(f"{RBAC}: {fn} changes the grant policies; a grant takes effect through the "
                        "rules' views, with no policy change and no table lock")
    # no core feature shares a name with it
    for feature, ns in names.items():
        for n in sorted(ns):
            if n == ENT_BASE or n.startswith(ENT_FAMILIES):
                fail.append(f"{FUNCS}: {n} ({feature}) shares a name with the enterprise grant "
                            "feature's policies; each feature drops only its own")

# 17. no permissive policy narrows
for rel in files(["sql", "src", "enterprise"], (".sql", ".c")):
    code = strip_sql_comments(read(rel)) if rel.endswith(".sql") else read(rel)
    flat = re.sub(r"'\s*'", "", " ".join(code.split()))
    for m in re.finditer(r"CREATE POLICY (\S+) ON (?:plexaridb\.)?(pdb_nodes|pdb_edges_topology|pdb_edge_payload)\b"
                         r"(?=(.{0,80}))", flat):
        tail = m.group(3).lstrip()
        if tail.startswith("AS RESTRICTIVE"):
            continue
        if not tail.startswith("AS PERMISSIVE FOR ALL USING (true) WITH CHECK (true)"):
            fail.append(f"{rel}: CREATE POLICY {m.group(1)} ON {m.group(2)} is permissive and narrows "
                        f"({tail[:50]}...); another feature's base would widen it: make it AS RESTRICTIVE")

# 10. every follower forced with its parent in the settle step
for table in FOLLOWERS:
    for action in ("FORCE", "NO FORCE"):
        if not re.search(r"ALTER TABLE " + table + r" " + action + r" ROW LEVEL SECURITY;", settle[1]):
            fail.append(f"{FUNCS}: _pdb_rls_settle must {action} {table} with its parent table")

if fail:
    print("check-rls-features: a row-security feature can switch another off, or admit an "
          "unowned write:")
    for x in fail:
        print("  " + x)
    sys.exit(1)
print("check-rls-features: each row-security feature keeps to its own policies, and row "
      "security is settled in one place")
PY
