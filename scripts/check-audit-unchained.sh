#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-audit-unchained.sh -- the audit chain's readers see the rows the
# chain trigger never saw.
#
# THE CLASS
#
# A row inserted into pdb_audit_log while pdb_audit_chain_trg does not fire
# (dropped, disabled on the table or one partition, or skipped by a session
# in replica mode) has no shard and no hash.  A verifier that reaches rows
# through an inner join to the chain heads on the shard never sees it, and
# reports an intact chain over a log that holds rows nothing checked.
#
# THE RULE (enterprise/sql/200_audit_integrity.sql, 400_audit_siem.sql,
# 420_audit_attach.sql)
#
#  1. No file under enterprise/sql joins pdb_audit_chain_head but with LEFT
#     JOIN.
#  2. pdb_audit_integrity_attach (420_audit_attach.sql) enables
#     pdb_audit_chain_trg always right after it creates or replaces it, so a
#     session in replica mode does not write past it.
#  3. pdb_audit_verify holds a row with no head against the lowest boundary
#     (COALESCE(h.genesis_id, v_min_genesis)) in every read, treats an
#     unchained row and a forked one as breaks, and reports 'unguarded'
#     when _pdb_audit_chain_guard_problem() is not NULL.
#  4. _pdb_audit_first_unchained_id applies the same unchained test.
#  5. _pdb_audit_chain_guard_problem checks every partition of the log
#     (pg_partition_tree), the trigger's function, that it has no WHEN
#     condition, and that it is enabled always.
#  6. pdb_audit_seal_export and pdb_audit_chain_reset raise when the guard
#     reports a problem; the seal raises on an unchained row too;
#     pdb_siem_pending_batch caps its batch before an unchained row; and
#     pdb_audit_check_and_alert writes its marker only while the guard is
#     clean.  Each helper's result is assigned and tested, not discarded.
#  7. pdb_audit_chain_trg_func refuses a row whose id is not the value this
#     session's sequence just drew (currval), before it reads a head: a
#     supplied id could place a chained row below a shard's boundary or a
#     SIEM cursor, where nothing reads it.
#
# The rule reads the text: code that holds the required statements in a
# branch that never runs passes it.  plexaridb_audit_integrity and
# plexaridb_audit_siem hold each case, and catch what the text cannot.
# Comments are stripped by "--" to the end of the line, which would also
# strip "--" inside a string literal; none of the functions read has one.
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, os, re, sys

if not os.path.isdir("enterprise/sql"):
    print("check-audit-unchained: no enterprise/sql in this tree; nothing to check")
    sys.exit(0)

FILES = ["enterprise/sql/200_audit_integrity.sql", "enterprise/sql/400_audit_siem.sql",
         "enterprise/sql/420_audit_attach.sql"]
text = {f: re.sub(r"--[^\n]*", "", open(f, encoding="utf-8").read()) for f in FILES}


def body(name):
    for f, t in text.items():
        m = re.search(r"CREATE OR REPLACE FUNCTION " + re.escape(name) + r"\(.*?AS \$\$(.*?)\$\$", t, re.S)
        if m:
            return f, m.group(1)
    return None, None


def squash(s):
    return re.sub(r"\s+", " ", s)


bad = []

for f in sorted(glob.glob("enterprise/sql/*.sql")):
    t = squash(re.sub(r"--[^\n]*", "", open(f, encoding="utf-8").read()))
    if re.search(r"(?<!LEFT )JOIN pdb_audit_chain_head", t):
        bad.append(f"{f}: an inner join to pdb_audit_chain_head drops a row with no shard: use LEFT JOIN")

f, a = body("pdb_audit_integrity_attach")
if a is None:
    bad.append("pdb_audit_integrity_attach is gone")
elif not re.search(r"CREATE OR REPLACE TRIGGER pdb_audit_chain_trg BEFORE INSERT ON pdb_audit_log FOR EACH ROW "
                   r"EXECUTE FUNCTION pdb_audit_chain_trg_func\(\); ALTER TABLE pdb_audit_log ENABLE ALWAYS "
                   r"TRIGGER pdb_audit_chain_trg;", squash(a)):
    bad.append(f"{f}: pdb_audit_integrity_attach must enable pdb_audit_chain_trg always "
               "right after it is created")

f, v = body("pdb_audit_verify")
if v is None:
    bad.append("pdb_audit_verify is gone")
else:
    vs = squash(v)
    reads = vs.count("FROM pdb_audit_log a")
    scoped = vs.count("a.id > COALESCE(h.genesis_id, v_min_genesis)")
    if reads == 0 or scoped != reads:
        bad.append(f"{f}: pdb_audit_verify has {reads} read(s) of pdb_audit_log a but {scoped} hold a row "
                   "with no head against the lowest boundary (COALESCE(h.genesis_id, v_min_genesis))")
    if "a.head_shard IS NULL OR a.row_hash IS NULL OR sha256(" not in vs:
        bad.append(f"{f}: pdb_audit_verify does not treat an unchained row "
                   "(a.head_shard IS NULL OR a.row_hash IS NULL) as a break")
    if "OR a.siblings > 1 OR a.prev_id = a.head_last )" not in vs:
        bad.append(f"{f}: pdb_audit_verify does not treat a forked row "
                   "(a.siblings > 1 OR a.prev_id = a.head_last) as a break")
    if not re.search(r"IF _pdb_audit_chain_guard_problem\(\) IS NOT NULL THEN RETURN QUERY SELECT false,[^;]*'unguarded'", vs):
        bad.append(f"{f}: pdb_audit_verify does not report 'unguarded' when the chain trigger is not in force")

f, u = body("_pdb_audit_first_unchained_id")
if u is None:
    bad.append("_pdb_audit_first_unchained_id is gone")
else:
    us = squash(u)
    if ("LEFT JOIN pdb_audit_chain_head h" not in us or "h.shard_id IS NULL OR a.row_hash IS NULL" not in us
            or "COALESCE(h.genesis_id," not in us):
        bad.append(f"{f}: _pdb_audit_first_unchained_id must outer-join the heads, hold a row with no head "
                   "against the lowest boundary, and test h.shard_id IS NULL OR a.row_hash IS NULL")

f, g = body("_pdb_audit_chain_guard_problem")
if g is None:
    bad.append("_pdb_audit_chain_guard_problem is gone")
else:
    gs = squash(g)
    for need, why in (("pg_partition_tree(", "every partition of the log"),
                      ("t.tgfoid = 'pdb_audit_chain_trg_func()'::regprocedure", "the trigger's function"),
                      ("t.tgqual IS NULL", "that the trigger has no WHEN condition"),
                      ("IF v_trg.tgenabled <> 'A' THEN RETURN", "that the trigger is enabled always")):
        if need not in gs:
            bad.append(f"{f}: _pdb_audit_chain_guard_problem does not check {why} ({need})")

f, t = body("pdb_audit_chain_trg_func")
if t is None:
    bad.append("pdb_audit_chain_trg_func is gone")
else:
    ts = squash(t)
    m = re.search(r"v_drawn := currval\('plexaridb\.pdb_audit_log_id_seq'\); "
                  r"EXCEPTION WHEN object_not_in_prerequisite_state THEN v_drawn := NULL; END; "
                  r"IF NEW\.id IS NULL OR v_drawn IS NULL OR NEW\.id <> v_drawn THEN RAISE EXCEPTION", ts)
    if not m or ts.find("FROM pdb_audit_chain_head") < m.end():
        bad.append(f"{f}: pdb_audit_chain_trg_func must refuse an id that is not the session's currval "
                   "(catching only a session with none, and refusing a NULL) before it reads a head")

GUARD_RAISE = r"v_problem := _pdb_audit_chain_guard_problem\(\); IF v_problem IS NOT NULL THEN RAISE EXCEPTION"
checks = {
    "pdb_audit_seal_export": [
        (GUARD_RAISE, "raise when the chain trigger is not in force"),
        (r"v_unchained := _pdb_audit_first_unchained_id\(NULL, NULL\); IF v_unchained IS NOT NULL THEN RAISE EXCEPTION",
         "raise on a row written outside the chain")],
    "pdb_audit_chain_reset": [
        (GUARD_RAISE, "raise when the chain trigger is not in force")],
    "pdb_siem_pending_batch": [
        (r"v_problem := _pdb_audit_chain_guard_problem\(\); IF v_problem IS NOT NULL THEN RAISE WARNING",
         "warn when the chain trigger is not in force"),
        (r"v_unchained := _pdb_audit_first_unchained_id\(v_lo, v_hi\); IF v_unchained IS NOT NULL THEN "
         r"SELECT MAX\(a\.id\) INTO v_hi FROM pdb_audit_log a WHERE a\.id >= v_lo AND a\.id < v_unchained;",
         "stop its batch before a row written outside the chain")],
    "pdb_audit_check_and_alert": [
        (r"IF _pdb_audit_chain_guard_problem\(\) IS NULL THEN INSERT INTO pdb_audit_log",
         "write its marker only while the chain trigger is in force")],
}
for name, needs in checks.items():
    f, b = body(name)
    if b is None:
        bad.append(f"{name} is gone")
        continue
    bs = squash(b)
    for rx, why in needs:
        if not re.search(rx, bs):
            bad.append(f"{f}: {name} does not {why}")

if bad:
    print("check-audit-unchained: a reader of the audit chain can miss rows the trigger never saw:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-audit-unchained: ok")
PY
