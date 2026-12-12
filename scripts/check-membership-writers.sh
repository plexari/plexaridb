#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-membership-writers.sh -- a write that removes a row from the
# default graph is chosen by the writers' catalog question, never by a
# reader's.
#
# THE CLASS
#
# The readers' single-graph answer (pdb_use_junction_fastpath,
# pdb_scope_elidable, pdb_single_default_graph, pdb_ctx_default_graph) says
# whether a read may leave the membership filter out.  It answers no
# whenever an invalidation reached its cache, a full cache reset included,
# which any backend takes when other databases' DDL fills the shared
# invalidation queue.  For a read the no is safe: it filters.  A delete that
# reads it as "a named graph exists" removes the row's default membership
# (in_default = false) instead of deleting the row, and the departure that
# records (pdb_default_graph_departed) turns the single-graph path off for
# every session of the database.
#
# THE RULE (src/)
#
# A C function whose text writes "in_default = false" calls neither one of
# the readers' predicates nor a function of src/ that returns one's answer
# (a wrapper, through any number of wrappers: a return expression calling
# a predicate or a wrapper).  It asks pdb_default_graph_alone_for_write(),
# which re-reads the catalog after an invalidation instead of answering
# no.  Calls that only read -- an expression's evaluation, a scope clause
# rendered into a read -- are the readers' own business and pass.
#
# And a function that registers a row's departure
# (pdb_departure_register) also settles it, by a call of
# pdb_departure_settle with the same relation and id (a registration's
# third argument says whether the row leaves the default graph): the
# departure trigger skips a registered row, so a registration nothing
# settles would leave a row outside the default graph with no marker, and
# readers would take it for a default-graph member.  A departure nobody
# registers is recorded by the trigger, so only the pairing is held here.
# Each of those calls, and pdb_departure_forget, passes the operation's own
# token, set in the same function from pdb_departure_owner(), so that a
# removal nested in another of the same row leaves the enclosing one's
# entry to it.
# The pairing is read from the text, not the control flow: a path that
# leaves the function between the two calls without an error passes this
# check, and the regress cases that delete held rows catch it.
#
# THE RULE (the guards)
#
# Taking a row out of the default graph records the marker that turns the
# store's tiers off for every reader of the database, so a session that
# row security or a scope confines may do it only by deleting the row, or
# while a named graph holds it.  The guards that hold this are pinned
# here, and the regress cases in plexaridb_membership_bit exercise each:
#
#   - pdb_default_graph_departed (the bit's UPDATE),
#     pdb_departure_settle (a registered departure) and
#     pdb_departure_settle_many (a statement's registered departures)
#     refuse through departure_refuse;
#   - pdb_nodes and pdb_edges_topology each carry a BEFORE INSERT and a
#     BEFORE UPDATE OF graph_id trigger running pdb_graph_write_guard (a
#     graph_id naming no graph, a restricted session's change of it, and a
#     relationship inserted outside the default graph);
#   - pdb_node_graphs and pdb_edge_scope each carry an AFTER DELETE
#     statement trigger with its old rows running
#     pdb_membership_removal_guard (the last membership deleted by hand);
#   - _pdb_membership_remove, which the delete functions call, runs as its
#     caller: no definition of it is SECURITY DEFINER, so the guards judge
#     the session that asked;
#   - _pdb_edge_scope_rows writes the named graphs' scope rows before it
#     turns a new relationship's bit off, so the departure trigger finds
#     the holder;
#   - no departure decision (departure_caller_restricted,
#     pdb_departure_settle, departure_refuse) is reached from a SECURITY
#     DEFINER function: neither from a C function declared so in sql/,
#     through any number of C calls, nor from a SQL body declared so that
#     calls a C-backed function reaching one.  Under a definer the
#     decision would judge the function's owner, not the writing session:
#     a superuser owner passes every tenant, and an owner that row security
#     confines refuses every caller.  The scope trigger's flip registers
#     its departures in the statement that turns the bit off
#     (_pdb_scope_flip_register), and its invoker frame
#     (pdb_edge_scope_settle) settles them, all at once
#     (pdb_departure_settle_many);
#   - every SECURITY DEFINER SQL body that writes pdb_nodes or
#     pdb_edges_topology is listed in DEFINER_WRITERS with why its
#     departures are judged as the writing session.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

READERS = ("pdb_use_junction_fastpath", "pdb_scope_elidable",
           "pdb_single_default_graph", "pdb_ctx_default_graph")
WRITE = re.compile(r"in_default\s*=\s*false")
HEAD = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(")
CALL = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(")


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def functions(path):
    """Yields (name, first line, body) for each function defined at the
    file's top level: a line opening with the name and '(' and a body from
    the next column-0 '{' to its column-0 '}'."""
    lines = strip_comments(open(path, encoding="utf-8", errors="replace").read()).split("\n")
    i = 0
    while i < len(lines):
        m = HEAD.match(lines[i])
        if m:
            j = i
            while j < len(lines) and not lines[j].startswith("{") and not lines[j].rstrip().endswith(";"):
                j += 1
            if j < len(lines) and lines[j].startswith("{"):
                k = j + 1
                while k < len(lines) and not lines[k].startswith("}"):
                    k += 1
                yield m.group(1), i + 1, "\n".join(lines[j:k + 1])
                i = k + 1
                continue
        i += 1


# The header's inline predicate is a reader too.
defs = {}       # name -> list of (path, line, body)
for root, _, files in os.walk("src"):
    for f in files:
        if f.endswith((".c", ".h")):
            p = os.path.join(root, f)
            for name, line, body in functions(p):
                defs.setdefault(name, []).append((p, line, body))

RETURN = re.compile(r"\breturn\b([^;]*);", re.S)
reaches = set(READERS)
changed = True
while changed:
    changed = False
    for name, sites in defs.items():
        if name in reaches:
            continue
        if any(c in reaches for _, _, b in sites
               for r in RETURN.findall(b) for c in CALL.findall(r)):
            reaches.add(name)
            changed = True

findings = []
for name, sites in defs.items():
    for path, line, body in sites:
        if not WRITE.search(body):
            continue
        for c in sorted(set(CALL.findall(body))):
            if c in reaches and c != name:
                how = ("calls the reader's predicate %s" % c if c in READERS
                       else "calls %s, which returns a reader's answer" % c)
                findings.append("%s:%d: %s writes in_default = false and %s"
                                % (path, line, name, how))

def top_level_args(a):
    """The argument list a split at its top-level commas."""
    out, depth, cur = [], 0, ""
    for ch in a:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += ch
    out.append(cur)
    return out


def departure_args(body, fn):
    """The relation and id of every call of fn in body, whitespace removed:
    a registration's third argument (whether the row leaves the default
    graph) is not the settle's to repeat."""
    calls = re.findall(r"\b%s\s*\((.*?)\)\s*;" % fn, body, re.S)
    return {",".join(top_level_args(re.sub(r"\s+", "", a))[:2]) for a in calls}


# A registrar whose departures another function settles: the scope
# trigger's flip registers inside the owner's statements, and the frame
# that called them settles in the writer's context.  The settler must
# open the frame and settle.
SETTLED_BY = {"pdb_scope_flip_register": "pdb_edge_scope_settle"}
for reg, settler in SETTLED_BY.items():
    bodies = [b for _, _, b in defs.get(settler, [])]
    if not any(re.search(r"\bpdb_departure_settle(?:_many)?\s*\(", b) and
               re.search(r"\bscope_flip_frame\s*=\s*&", b) for b in bodies):
        findings.append("src/: %s's departures are settled by %s, which does not open the "
                        "frame and call pdb_departure_settle or pdb_departure_settle_many"
                        % (reg, settler))

for name, sites in defs.items():
    if name in ("pdb_departure_register", "pdb_departure_settle") or name in SETTLED_BY:
        continue
    for path, line, body in sites:
        settled = departure_args(body, "pdb_departure_settle")
        for args in sorted(departure_args(body, "pdb_departure_register") - settled):
            findings.append("%s:%d: %s registers a departure (pdb_departure_register(%s)) "
                            "and never settles it (pdb_departure_settle with the same "
                            "arguments)" % (path, line, name, args))

# Every register, settle and forget call passes the operation's own token:
# a variable the same function sets from pdb_departure_owner().  A shared
# or constant token would let a removal nested in another of the same row
# settle the enclosing one's entry (see the registry's comment).
OWNER_CALL = re.compile(r"\b(pdb_departure_(?:register|settle_many|settle|forget))\s*\((.*?)\)\s*;",
                        re.S)
for name, sites in defs.items():
    # A registrar another function settles takes the token of the frame
    # that function opened, and the settler is held to it here.
    if name in ("pdb_departure_register", "pdb_departure_settle", "pdb_departure_forget",
                "pdb_departure_settle_many") \
            or name in SETTLED_BY:
        continue
    for path, line, body in sites:
        for m in OWNER_CALL.finditer(body):
            args = top_level_args(re.sub(r"\s+", "", m.group(2)))
            want = 4 if m.group(1).endswith(("register", "settle_many")) else 3
            tok = args[-1] if len(args) == want else None
            if tok is None or not re.search(r"(?<![\w.>-])%s\s*=\s*pdb_departure_owner\s*\(\s*\)"
                                            % re.escape(tok), body):
                findings.append("%s:%d: %s calls %s with %s, not a token this function takes "
                                "from pdb_departure_owner()"
                                % (path, line, name, m.group(1), tok or "no owner"))


def body_of(name):
    return [(p, l, b) for p, l, b in defs.get(name, [])]


for fn in ("pdb_default_graph_departed", "pdb_departure_settle", "pdb_departure_settle_many"):
    sites = body_of(fn)
    if not sites:
        findings.append("src/: %s is not defined" % fn)
    for path, line, body in sites:
        if not re.search(r"\bdeparture_refuse\s*\(", body):
            findings.append("%s:%d: %s does not refuse a restricted session's departure "
                            "(departure_refuse)" % (path, line, fn))

sql = {}
for root, _, files in os.walk("sql/extension"):
    if os.path.basename(root) in ("versions", "upgrade"):
        continue
    for f in sorted(files):
        if f.endswith(".sql"):
            p = os.path.join(root, f)
            sql[p] = re.sub(r"--[^\n]*", "", open(p, encoding="utf-8").read())
alltext = "\n".join(sql.values())

TRIG = re.compile(r"CREATE\s+TRIGGER\s+\w+\s+(BEFORE|AFTER)\s+(.*?)\s+ON\s+(\w+)(.*?)"
                  r"EXECUTE\s+(?:FUNCTION|PROCEDURE)\s+(\w+)\s*\(", re.S | re.I)
trigs = [(m.group(1).upper(), re.sub(r"\s+", " ", m.group(2)).upper(), m.group(3),
          re.sub(r"\s+", " ", m.group(4)).upper(), m.group(5)) for m in TRIG.finditer(alltext)]


def has_trigger(when, event, table, fn, extra=""):
    return any(w == when and e == event and t == table and f == fn and extra in rest
               for w, e, t, rest, f in trigs)


for table in ("pdb_nodes", "pdb_edges_topology"):
    for event in ("INSERT", "UPDATE OF GRAPH_ID"):
        if not has_trigger("BEFORE", event, table, "pdb_graph_write_guard", "FOR EACH ROW"):
            findings.append("sql/extension: %s has no BEFORE %s row trigger running "
                            "pdb_graph_write_guard" % (table, event))
for table in ("pdb_node_graphs", "pdb_edge_scope"):
    if not has_trigger("AFTER", "DELETE", table, "pdb_membership_removal_guard",
                       "OLD TABLE AS GUARD_OLD FOR EACH STATEMENT"):
        findings.append("sql/extension: %s has no AFTER DELETE statement trigger with its "
                        "old rows running pdb_membership_removal_guard" % table)

for p, text in sql.items():
    for m in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?"
                         r"_pdb_membership_remove\s*\(.*?(?:\bAS\b|\bLANGUAGE\s+C\b[^;]*;)",
                         text, re.S | re.I):
        if re.search(r"SECURITY\s+DEFINER", m.group(0), re.I):
            findings.append("%s: _pdb_membership_remove is SECURITY DEFINER; the guards "
                            "would judge its owner, not the caller" % p)
    for m in re.finditer(r"ALTER\s+FUNCTION\s+(?:plexaridb\.)?_pdb_membership_remove\b[^;]*"
                         r"SECURITY\s+DEFINER", text, re.I):
        findings.append("%s: _pdb_membership_remove is made SECURITY DEFINER" % p)

m = re.search(r"FUNCTION\s+_pdb_edge_scope_rows\s*\(\).*?\$\$(.*?)\$\$", alltext, re.S)
if not m:
    findings.append("sql/extension: _pdb_edge_scope_rows is not defined")
else:
    body = m.group(1)
    ins = body.find("INSERT INTO pdb_edge_scope")
    flips = list(re.finditer(r"UPDATE\s+(?:ONLY\s+)?(?:\"?plexaridb\"?\.)?\"?pdb_edges_topology\"?\b",
                             body, re.I))
    if not flips:
        findings.append("sql/extension: _pdb_edge_scope_rows has no UPDATE of pdb_edges_topology "
                        "this check can read; its flip must register its departures")
    for flip in flips:
        if ins < 0 or flip.start() < ins:
            findings.append("sql/extension: _pdb_edge_scope_rows turns a relationship's bit off "
                            "before it writes the named graphs' scope rows")
        stmt_start = body.rfind(";", 0, flip.start()) + 1
        stmt_end = body.find(";", flip.end())
        stmt = re.sub(r"\s+", " ", body[stmt_start:stmt_end])
        if not re.search(r"RETURNING [^;]*\bin_default\b", stmt, re.I) or \
                not re.search(r"_pdb_scope_flip_register\s*\(\s*array_agg\s*\(\s*\w+\s*\)\s*"
                              r"FILTER\s*\(\s*WHERE\s+NOT\s+\w*\.?in_default\s*\)\s*\)",
                              stmt, re.I):
            findings.append("sql/extension: _pdb_edge_scope_rows turns a relationship's bit off "
                            "without registering its departure in the same statement "
                            "(_pdb_scope_flip_register over the rows RETURNING in_default false)")

DECIDE = {"departure_caller_restricted", "pdb_departure_settle", "departure_refuse"}
CSTR = re.compile(r'"(?:[^"\\\n]|\\.)*"')
callees = {name: {c for _, _, b in sites for c in CALL.findall(CSTR.sub('""', b)) if c != name}
           for name, sites in defs.items()}
decides = set(DECIDE)
changed = True
while changed:
    changed = False
    for name, cs in callees.items():
        if name not in decides and cs & decides:
            decides.add(name)
            changed = True

DEF_HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(", re.I)
sym_of = {}         # SQL name -> C symbol
definers = []       # (path, SQL name, C symbol or None, body)
for root in ("sql/extension", "sql/modules"):
    for dirpath, _, files in os.walk(root):
        if os.path.basename(dirpath) in ("versions", "upgrade"):
            continue
        for f in sorted(files):
            if not f.endswith(".sql"):
                continue
            p = os.path.join(dirpath, f)
            text = re.sub(r"--[^\n]*", "", open(p, encoding="utf-8").read())
            for m in DEF_HEAD.finditer(text):
                # The definition runs to its dollar-quoted body's close, or
                # to the first semicolon when no body opens before one.
                semi = text.find(";", m.end())
                dq = re.compile(r"\$(\w*)\$").search(text, m.end())
                if dq and (semi < 0 or dq.start() < semi):
                    close = text.find(dq.group(0), dq.end())
                    semi = text.find(";", close + len(dq.group(0)) if close >= 0 else dq.end())
                chunk = text[m.start():(semi if semi >= 0 else len(text))]
                cm = re.search(r"AS\s+'MODULE_PATHNAME'\s*,\s*'(\w+)'", chunk)
                sym = cm.group(1) if cm else None
                if sym:
                    sym_of[m.group(1).lower()] = sym
                if re.search(r"\bSECURITY\s+DEFINER\b", chunk, re.I):
                    definers.append((p, m.group(1).lower(), sym, chunk))
# A SECURITY DEFINER SQL body that writes the graph tables makes the
# departure trigger judge its owner, unless the rows it turns out of the
# default graph are registered and settled by an invoker frame.  Each such
# writer is listed with why that holds.
DEFINER_WRITERS = {
    "_pdb_edge_scope_rows": "its flip registers through _pdb_scope_flip_register; "
                            "the invoker frame _pdb_edge_scope_maintain settles",
}
GRAPH_WRITE = re.compile(r"\b(?:UPDATE\s+(?:ONLY\s+)?|INSERT\s+INTO\s+)(?:\"?plexaridb\"?\.)?"
                         r"\"?pdb_(?:nodes|edges_topology)\"?\b", re.I)
seen_writers = set()
for p, name, sym, chunk in definers:
    if sym is None and GRAPH_WRITE.search(re.sub(r"'(?:[^']|'')*'", "''", chunk)):
        if name in DEFINER_WRITERS:
            seen_writers.add(name)
        else:
            findings.append("%s: %s is SECURITY DEFINER and writes a graph table: the departure "
                            "trigger would judge its owner; list it in DEFINER_WRITERS with why "
                            "its departures are judged as the writing session" % (p, name))
for name in sorted(set(DEFINER_WRITERS) - seen_writers):
    findings.append("DEFINER_WRITERS lists %s, which no longer is a SECURITY DEFINER writer of "
                    "a graph table (stale entry)" % name)
for p, name, sym, chunk in definers:
    if sym is not None:
        if sym in decides:
            findings.append("%s: %s is SECURITY DEFINER and its C function %s reaches a "
                            "departure decision" % (p, name, sym))
        continue
    for c in sorted(set(x.lower() for x in CALL.findall(re.sub(r"'(?:[^']|'')*'", "''", chunk)))):
        if c != name and sym_of.get(c) in decides:
            findings.append("%s: %s is SECURITY DEFINER and calls %s, whose C function %s "
                            "reaches a departure decision" % (p, name, c, sym_of[c]))

if findings:
    for f in findings:
        print("check-membership-writers: " + f, file=sys.stderr)
    print("check-membership-writers: a write leaving the default graph asks "
          "pdb_default_graph_alone_for_write(), not a reader's answer, settles "
          "every departure it registers, and keeps the guards in place (see the header)",
          file=sys.stderr)
    sys.exit(1)
print("check-membership-writers: OK")
PY
