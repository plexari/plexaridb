#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-dump-carrier.sh -- the dump carrier keeps the checks that make a
# restore trustworthy.
#
# THE CLASS
#
# pg_dump carries the graph through pdb_graph_dump (graph_dump.c): a read
# streams it, a write restores it.  A restore writes rows a file supplied,
# so what it may write rests on a few checks, each one line that a change
# could drop without any test noticing at once:
#   - a relationship's named-graph rows (the edge scope) and its
#     default-graph bit are never written from the stream; the restore's
#     triggers derive them, and the restore is refused unless what they
#     derived equals what the stream carried, both ways;
#   - a graph registered over the database's own tables travels with its
#     registration, whose source, anchor and key types are names the
#     restore resolves; a crafted name could point a sync, or a topology
#     graph's writes, at a table nobody registered, so one function
#     resolves them, each whole in its schema, and checks what it found;
#   - a restored registration is unverified, and nothing syncs it, wakes a
#     worker for it, or reads or writes its sources until
#     pdb_mapped_graph_verify has checked it: the restore could not read
#     the sources or judge the owner's grants;
#   - the restore's writes of a registered graph's rows pass the mapped
#     write guards with plexaridb.mapped_sync_in_progress on, which must
#     not outlive those writes, and the user's graph hooks stay quiet;
#   - an error raised under the apply is raised again with the control
#     characters of its message, detail and hint escaped: PostgreSQL's
#     conversions quote a bad value of the stream as it came, and one
#     holding a newline would forge a line of the server log;
#   - a dump refuses while a database not yet updated holds nodes in
#     pdb_nodes_staging, a table that releases before 0.4.0 had;
#   - only a superuser reads or writes the carrier, at every scan and fetch,
#     at every write and again at the end row;
#   - a dump and a restore run with every setting that confines a session
#     (a tenant, a user, a label or predicate restriction, a graph) or
#     turns off a trigger a restore relies on set back, so neither a dump
#     narrowed to a tenant nor a restore whose derived rows were skipped
#     comes out of a session's leftovers;
#   - a restore writes only into a database whose graph holds nothing: no
#     row of any table the stream fills, and no registration.
#
# THE RULE
#
# In src/engine/storage/graph_dump.c, unless named otherwise:
# 1. gd_apply_stream runs gd_check(gd_after_check, ...) after
#    gd_write_graph_rows() and the node maps' write, and before it empties
#    the park.
# 2. gd_after_check compares pdb_edge_scope, pdb_node_graphs and
#    pdb_mapped_node_map with the carried rows both ways (EXCEPT in each
#    direction), and the restored default-graph bits of the nodes and of
#    the relationships with the carried ones.
# 3. gd_scan_begin calls graph_store_refuse_waiting_nodes(), and the scan
#    calls it again before it stores the end row; gd_apply_stream calls it
#    before it writes anything.
# 4. gd_scan_begin and gd_fetch call gd_require_reader(); gd_write_rows and
#    gd_apply_stream call gd_require_restorer().
# 5. gd_scope_settings names every plexaridb setting whose name says it
#    confines a session or skips a trigger (tenant, acl_, allowed_,
#    user_id, current_graph, skip_count_store, bulk_edge_insert,
#    sync_in_progress), as src/runtime/guc/plexaridb_guc.c defines them,
#    and gd_pin_path sets each one.
# 6. gd_target_check asks for a row in each table a restore fills and each
#    registration table, and gd_apply_stream runs it before its first write.
# 7. gd_apply_stream calls gd_resolve_registration() before
#    gd_write_graph_rows(); gd_resolve_registration looks names up with
#    get_relname_relid, writes each mapping unverified and checks it with
#    gd_registration_problem; no other function of the file looks a
#    relation, a schema or a type up by name (get_relname_relid,
#    get_namespace_oid, TYPENAMENSP, RangeVarGetRelid, to_regclass,
#    to_regtype), but gd_rel_is_own for the extension's own table.
# 8. plexaridb.mapped_sync_in_progress is set on in this file only by
#    gd_write_graph_rows, at a nesting level of its own (NewGUCNestLevel)
#    that PG_FINALLY undoes (AtEOXact_GUC).
# 9. An unverified registration fails closed: in mapped_graph_owner.c,
#    as_owner_run calls require_verified for every action but the
#    verify's, _pdb_mapped_claim_owner calls it, and the workers' loop
#    (pdb_mapped_refresh_isolated) skips a graph with an unverified
#    mapping; in tam_external.c, ext_source_run, ext_run_as_owner and
#    ext_value_keys call ext_require_verified; in the SQL,
#    _pdb_mapped_build_if_behind calls _pdb_mapped_require_verified,
#    each change-log trigger notes a pending change only when
#    _pdb_mapped_verified says so, and only pdb_mapped_graph_verify
#    sets a mapping verified.
# 10. gd_apply sets gd_applying around the apply and back in PG_FINALLY,
#    and the hooks' dispatch (sql/modules/advanced/hooks.sql) returns
#    while _pdb_graph_dump_applying() says so.
#
# check-rule-teeth.sh shows this check failing on each of these.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

SRC = "src/engine/storage/graph_dump.c"
code = open(SRC, encoding="utf-8").read()
bad = []


def body(name):
    """The text of a function definition: from its name at a line start to
    the closing brace at a line start."""
    m = re.search(r"^" + re.escape(name) + r"\(.*?^\}", code, re.M | re.S)
    if not m:
        bad.append(f"{SRC}: {name} is not defined")
        return ""
    return m.group(0)


def const(name):
    """The text of a string constant: from its declaration to the ';'."""
    m = re.search(r"static const char \*const " + re.escape(name) + r"\s*=(.*?);\n", code, re.S)
    if not m:
        bad.append(f"{SRC}: {name} is not defined")
        return ""
    return m.group(1)


# 1. the compare after the apply
apply_ = body("gd_apply_stream")
cmp_at = apply_.find("gd_check(gd_after_check")
ins_at = max(apply_.rfind("gd_write_graph_rows();"),
             apply_.rfind("INSERT INTO plexaridb.pdb_mapped_node_map"))
del_at = apply_.find("DELETE FROM plexaridb._pdb_graph_dump_park")
if cmp_at < 0:
    bad.append("gd_apply_stream does not compare the derived rows with the stream "
               "(gd_check(gd_after_check, ...))")
elif (apply_.find("gd_write_graph_rows();") < 0
      or apply_.find("INSERT INTO plexaridb.pdb_mapped_node_map") < 0
      or cmp_at < ins_at or (del_at >= 0 and cmp_at > del_at)):
    bad.append("gd_apply_stream compares the derived rows before its last write or after "
               "emptying the park")

# 2. what the compare covers
after = const("gd_after_check")
for table in ("pdb_edge_scope", "pdb_node_graphs", "pdb_mapped_node_map"):
    ways = len(re.findall(
        r"FROM plexaridb\." + table + r"\"\s*\"\s*EXCEPT|EXCEPT SELECT [a-z_, \"\s]+ FROM plexaridb\." + table,
        after))
    if ways < 2:
        bad.append(f"gd_after_check does not compare {table} with the stream both ways")
for table in ("pdb_nodes", "pdb_edges_topology"):
    if not re.search(r"JOIN plexaridb\." + table + r" r ON .*?r\.in_default IS DISTINCT FROM",
                     after, re.S):
        bad.append(f"gd_after_check does not compare the default-graph bits of {table}")

# 3. the staging refusal
begin = body("gd_scan_begin")
end_branch = re.search(r"if \(s->stage == GD_END\)\s*\{(.*?)gd_store_row\(", code, re.S)
end_calls = end_branch.group(1) if end_branch else ""
if "graph_store_refuse_waiting_nodes(" not in end_calls:
    bad.append("the end row is stored without graph_store_refuse_waiting_nodes() before it")
if "graph_store_refuse_waiting_nodes(" not in begin:
    bad.append("gd_scan_begin does not call graph_store_refuse_waiting_nodes()")
apply = body("gd_apply_stream")
if not 0 <= apply.find("graph_store_refuse_waiting_nodes(") < apply.find("gd_exec("):
    bad.append("gd_apply_stream does not call graph_store_refuse_waiting_nodes() before it writes")

# 4. who may read and write
for fn, guard in (("gd_scan_begin", "gd_require_reader();"),
                  ("gd_fetch", "gd_require_reader();"),
                  ("gd_write_rows", "gd_require_restorer();"),
                  ("gd_apply_stream", "gd_require_restorer();")):
    if guard not in body(fn):
        bad.append(f"{fn} does not call {guard[:-1]}")

# 5. the settings set back for a dump and a restore
GUC_SRC = "src/runtime/guc/plexaridb_guc.c"
guc_code = open(GUC_SRC, encoding="utf-8").read()
CONFINING = re.compile(r"tenant|acl_|allowed_|user_id|current_graph|skip_count_store"
                       r"|bulk_edge_insert|sync_in_progress")
defined = set(re.findall(r'Define\w+Variable\(\s*"(plexaridb\.[a-z_]+)"', guc_code))
m = re.search(r"gd_scope_settings\[\]\[2\]\s*=\s*\{(.*?)\};", code, re.S)
listed = set(re.findall(r'\{"(plexaridb\.[a-z_]+)"', m.group(1))) if m else set()
if not m:
    bad.append("gd_scope_settings is not defined")
for name in sorted(n for n in defined if CONFINING.search(n)):
    if name not in listed:
        bad.append(f"gd_scope_settings does not set back {name} ({GUC_SRC} defines it)")
if not re.search(r"for \(i = 0; i < lengthof\(gd_scope_settings\); i\+\+\)\s*"
                 r"\(void\) set_config_option\(gd_scope_settings\[i\]\[0\]", body("gd_pin_path")):
    bad.append("gd_pin_path does not set every entry of gd_scope_settings")

# 6. the empty-target check
target = const("gd_target_check")
for table in ("pdb_nodes", "pdb_edges_topology", "pdb_node_graphs", "pdb_edge_scope",
              "pdb_graphs", "pdb_property_graphs", "pdb_mapped_graph_owner",
              "pdb_mapped_graph_mappings", "pdb_mapped_node_map", "pdb_mapped_change_log"):
    if not re.search(r"EXISTS \(SELECT 1 FROM plexaridb\." + table + r"\b", target):
        bad.append(f"gd_target_check does not refuse a target holding a row of {table}")
tgt_at = apply_.find("SPI_execute(gd_target_check")
first_write = apply_.find("INSERT INTO plexaridb.")
if tgt_at < 0 or (first_write >= 0 and tgt_at > first_write):
    bad.append("gd_apply_stream does not run gd_target_check before its first write")

# 7. the one resolver
res_at = apply_.find("gd_resolve_registration();")
wr_at = apply_.find("gd_write_graph_rows();")
if res_at < 0 or (wr_at >= 0 and res_at > wr_at):
    bad.append("gd_apply_stream does not resolve the registrations (gd_resolve_registration()) "
               "before it writes the graph's rows")
resolver = body("gd_resolve_registration")
if "get_relname_relid(" not in resolver:
    bad.append("gd_resolve_registration does not look its relations up with get_relname_relid")
if "gd_registration_problem(" not in resolver:
    bad.append("gd_resolve_registration does not check what it resolved (gd_registration_problem)")
if not re.search(r"\$4, \$5, false\"", resolver):
    bad.append("gd_resolve_registration does not write its mappings unverified")
LOOKUPS = re.compile(r"\b(get_relname_relid|get_namespace_oid|TYPENAMENSP|RangeVarGetRelid"
                     r"|to_regclass|to_regtype|regclass_in|typenameTypeId|LookupTypeName)\b")
for m in re.finditer(r"^([A-Za-z_]\w*)\(.*?^\}", code, re.M | re.S):
    name = m.group(1)
    if name == "gd_resolve_registration":
        continue
    text = m.group(0)
    if name == "gd_rel_is_own":
        text = text.replace('get_relname_relid("pdb_graph_dump", nsp)', "")
    hit = LOOKUPS.search(text)
    if hit:
        bad.append(f"{name} looks a name up ({hit.group(1)}); only gd_resolve_registration "
                   "resolves the names a stream carries")

# 8. the sync flag
for m in re.finditer(r'set_config_option\("plexaridb\.mapped_sync_in_progress",\s*"on"', code):
    owner = None
    for f in re.finditer(r"^([A-Za-z_]\w*)\(.*?^\}", code, re.M | re.S):
        if f.start() <= m.start() < f.end():
            owner = f.group(1)
    if owner != "gd_write_graph_rows":
        bad.append(f"{owner or 'code outside a function'} sets plexaridb.mapped_sync_in_progress "
                   "on; only gd_write_graph_rows may, for its writes")
writer = body("gd_write_graph_rows")
if not re.search(r"int\s+nest\s*=\s*NewGUCNestLevel\(\);.*PG_TRY\(\).*set_config_option\("
                 r"\"plexaridb\.mapped_sync_in_progress\",\s*\"on\".*PG_FINALLY\(\);\s*\{\s*"
                 r"AtEOXact_GUC\(false, nest\);", writer, re.S):
    bad.append("gd_write_graph_rows does not hold the sync flag to a nesting level of its own "
               "that PG_FINALLY undoes")

# 9. an unverified registration fails closed
def c_body(path, name):
    src = open(path, encoding="utf-8").read()
    m = re.search(r"^" + re.escape(name) + r"\(.*?^\}", src, re.M | re.S)
    if not m:
        bad.append(f"{path}: {name} is not defined")
        return ""
    return m.group(0)


OWNER = "src/engine/storage/mapped_graph_owner.c"
if not re.search(r'if \(strcmp\(action, "verify"\) != 0\)\s*require_verified\(graph_id\);',
                 c_body(OWNER, "as_owner_run")):
    bad.append(f"{OWNER}: as_owner_run does not refuse an unverified graph")
if "require_verified(gid);" not in c_body(OWNER, "_pdb_mapped_claim_owner"):
    bad.append(f"{OWNER}: _pdb_mapped_claim_owner registers into an unverified graph")
if "NOT uv.verified" not in c_body(OWNER, "pdb_mapped_refresh_isolated"):
    bad.append(f"{OWNER}: pdb_mapped_refresh_isolated tries an unverified graph")
EXT = "src/engine/tam/tam_external.c"
for fn in ("ext_source_run", "ext_run_as_owner", "ext_value_keys"):
    if "ext_require_verified(m);" not in c_body(EXT, fn):
        bad.append(f"{EXT}: {fn} reaches a source of an unverified graph")
sql = {}
for path in ("sql/extension/012_mapped_graph.sql", "sql/extension/016_mapped_graph_incremental.sql",
             "sql/extension/030_graph_dump.sql"):
    src = open(path, encoding="utf-8").read()
    # A function written in C has no body here; left in, its definition
    # would be read as far as the next function's body.
    src = re.sub(r"CREATE OR REPLACE FUNCTION[^;$]*?AS\s+'MODULE_PATHNAME'[^;]*;", "", src)
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION (\w+)\(.*?\$\$(.*?)\$\$", src, re.S):
        sql[m.group(1)] = m.group(2)
if "_pdb_mapped_require_verified(" not in sql.get("_pdb_mapped_build_if_behind", ""):
    bad.append("_pdb_mapped_build_if_behind does not refuse an unverified graph")
for trig in ("_pdb_vchange_stmt_insert_rows", "_pdb_vchange_stmt_update_rows", "_pdb_vchange_stmt_delete_rows"):
    if not re.search(r"IF _pdb_mapped_verified\(v_graph_id\) THEN\s+PERFORM _pdb_mapped_note_pending\(\);",
                     sql.get(trig, "")):
        bad.append(f"{trig} wakes a worker for an unverified graph")
for name, text in sql.items():
    if re.search(r"SET\s+verified\s*=\s*true", text) and name != "pdb_mapped_graph_verify":
        bad.append(f"{name} marks a mapping verified; only pdb_mapped_graph_verify may")
if not re.search(r"SET\s+verified\s*=\s*true", sql.get("pdb_mapped_graph_verify", "")):
    bad.append("pdb_mapped_graph_verify does not mark the graph verified")

# 10. the user's hooks stay quiet for the apply
if not re.search(r"gd_applying = true;\s*PG_TRY\(\);.*PG_FINALLY\(\);\s*\{\s*gd_applying = was;",
                 body("gd_apply"), re.S):
    bad.append("gd_apply does not hold gd_applying for the apply and set it back in PG_FINALLY")

# 11. an error of the apply is raised again with its control characters
# escaped: the conversions and the tables' checks quote a stream's value raw
callers = [m.group(1) for m in re.finditer(r"^(\w+)\([^;{]*\)\n\{", code, re.M)
           if m.group(1) != "gd_apply_stream" and "gd_apply_stream(" in body(m.group(1))]
if callers != ["gd_apply_escaped"]:
    bad.append(f"gd_apply_stream is called by {callers or 'nobody'}; only gd_apply_escaped, "
               "which escapes its errors, may call it")
if "gd_apply_escaped(end_body);" not in body("gd_apply"):
    bad.append("gd_apply does not run the apply through gd_apply_escaped")
esc = body("gd_apply_escaped")
if not re.search(r"PG_CATCH\(\);.*CopyErrorData\(\);.*ReThrowError\(", esc, re.S):
    bad.append("gd_apply_escaped does not catch the apply's error and raise it again")
for field in ("message", "detail", "hint", "detail_log"):
    if f"err->{field} = gd_text(err->{field});" not in esc:
        bad.append(f"gd_apply_escaped raises the apply's error with its {field} unescaped")
# a message of this file below ERROR is not caught, so a text read from a
# query (the stream's values among them) goes into one through gd_text or
# gd_name, never as it came
for m in re.finditer(r"\b(?:ereport|elog)\s*\((?:[^;\"]|\"(?:[^\"\\\\]|\\\\.)*\")*;", code, re.S):
    for raw in re.finditer(r"(?:TextDatumGetCString|SPI_getvalue)\(", m.group(0)):
        before = m.group(0)[:raw.start()].rstrip()
        if not before.endswith(("gd_text(", "gd_name(")):
            line = code.count("\n", 0, m.start()) + 1
            bad.append(f"{SRC}:{line}: a message quotes a text read from a query without gd_text or gd_name")
if not re.search(r"c < 0x20 \|\| c == 0x7f", body("gd_text")):
    bad.append("gd_text does not escape every control character")
hooks = open("sql/modules/advanced/hooks.sql", encoding="utf-8").read()
disp = re.search(r"FUNCTION _pdb_dispatch_hooks\(.*?\$\$(.*?)\$\$", hooks, re.S)
if not disp or not re.search(r"IF _pdb_graph_dump_applying\(\) THEN\s+RETURN;", disp.group(1)):
    bad.append("_pdb_dispatch_hooks runs the user's hooks for a restore's writes")

if bad:
    print("check-dump-carrier: the dump carrier lost a check a restore rests on:", file=sys.stderr)
    for b in bad:
        print("  " + b, file=sys.stderr)
    sys.exit(1)
print("check-dump-carrier: OK (the compare after the apply, the staging refusal, the reader "
      "and restorer checks, the settings set back, the empty target, the one resolver, the "
      "sync flag, unverified registrations closed, the hooks quiet)")
PY
