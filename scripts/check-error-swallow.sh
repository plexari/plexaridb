#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-error-swallow.sh -- no catch swallows a privilege refusal or a
# cancel.
#
# THE CLASS
#
# CALL { } IN TRANSACTIONS ... ON ERROR CONTINUE (and BREAK) catches the
# errors a batch raises and goes on.  A catch that also swallows a
# privilege refusal (42501) turns an audited access-control error into a
# silent null row, a cheap, repeatable probe of what the scope hides, that
# never reaches the server's log.  A scope guard that raises XX000 cannot
# be told from an ordinary internal error, so it would be swallowed the
# same way.  ON ERROR FAIL, which wraps the error as 40000, would lose
# the refusal's SQLSTATE.  A cancel or a statement timeout (57014)
# swallowed inside a batch is never raised again, so the loop runs to its
# end and cannot be cancelled.  The loops of apoc.periodic.iterate and
# apoc.periodic.commit catch errors the same way.
#
# THE RULE
#
# 1. One classifier, pdb_error_never_swallowed() in
#    src/include/pdb_error_codes.h, names the SQLSTATEs no catch
#    swallows: ERRCODE_INSUFFICIENT_PRIVILEGE and ERRCODE_QUERY_CANCELED,
#    and nothing else.
# 2. Every PG_CATCH under src/query and src/engine that flushes the error
#    (FlushErrorState) copies it first and, before it can go on, re-throws
#    what the classifier names:
#    pdb_error_never_swallowed(<copy>->sqlerrcode) ... ReThrowError(<copy>).
#    The exceptions are listed in WORKER_LOOPS with their reason: a
#    background worker's job, whose catch reports the error to the log
#    and retries next cycle -- a cancel stops the job, not the worker --
#    and which no statement runs.  The one exception that runs a graph
#    owner's code, pdb_mapped_refresh_isolated, gives its own reason.
# 3. No catch spells either SQLSTATE itself: the list lives only in the
#    classifier.
#    A catch listed in DECLINES, with its reason, declines: it hands the
#    work to another path that runs it again as the same user and
#    decides.  Such a catch consults
#    pdb_error_never_declined() instead, which names exactly 57014, the
#    class 40 (ERRCODE_TO_CATEGORY), 55P03 and 53200, and re-throws what
#    that names.  It spells none of those itself either.
# 4. The scope guards raise 42501: scope_refuse_if_active,
#    cypher_scope_assert_declined_at and func_scope_context.
# 5. In exec_call_subquery the classifier is consulted before the ON
#    ERROR FAIL wrap (ERRCODE_TRANSACTION_ROLLBACK), so a listed code
#    surfaces as itself in every mode.
# 6. The SQL tree: in every PL/pgSQL function or procedure body under
#    sql/extension (the versions bundle included) and sql/modules, every
#    EXCEPTION block with a broad handler -- OTHERS, the classes
#    syntax_error_or_access_rule_violation, operator_intervention and
#    transaction_rollback, or a SQLSTATE '42...', '57...' or '40...' --
#    starts with exactly
#      WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
#    (the classifier's two codes, plus the rollback class, whose 40001 and
#    40P01 are a caller's retry signal), and no later handler of the block
#    names any of them.  Bodies are parsed: comments, strings, dollar
#    quotes, single-quoted bodies, nested blocks and CASE.  Out of scope,
#    by name: sql/migrations/ and scripts/ci/lib.sh (not functions a role
#    calls), and install-time DO blocks.  The regress test plexaridb_cypher_call_intx holds the
#    installed functions (pg_proc.prosrc) to the same line.
# 7. No PG_CATCH under enterprise/src flushes the error (FlushErrorState):
#    the enterprise functions have no worker loop, and a function that must
#    turn bad input into NULL checks it without raising instead.
# Pass a repository root to check another tree (scripts/check-rule-teeth.sh
# does, on a mutated copy).
set -euo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re
import subprocess
import sys

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


line = lambda t, pos: t.count("\n", 0, pos) + 1

# 1. the classifier
H = "src/include/pdb_error_codes.h"
ht = strip(open(H).read())
m = re.search(r"pdb_error_never_swallowed\s*\(\s*int\s+sqlerrcode\s*\)\s*\{(.*?)\n\}", ht, re.S)
if not m:
    bad.append(f"{H}: pdb_error_never_swallowed(int sqlerrcode) not found")
else:
    codes = set(re.findall(r"ERRCODE_[A-Z_]+", m.group(1)))
    if codes != {"ERRCODE_INSUFFICIENT_PRIVILEGE", "ERRCODE_QUERY_CANCELED"}:
        bad.append(f"{H}: pdb_error_never_swallowed names {sorted(codes)}; it must name "
                   "exactly ERRCODE_INSUFFICIENT_PRIVILEGE and ERRCODE_QUERY_CANCELED")

# Background workers' jobs: (file, function) -> why the catch may go on.
WORKER_LOOPS = {
    ("src/engine/csr/csr_janitor.c", "pdb_csr_janitor_run_rebuild"):
        "the janitor's rebuild job: reported (EmitErrorReport), retried next cycle",
    ("src/engine/csr/csr_janitor.c", "pdb_csr_janitor_run_fold"):
        "the janitor's fold job: reported (EmitErrorReport), retried next cycle",
    ("src/engine/csr/csr_janitor.c", "pdb_csr_janitor_run_reclaim"):
        "the janitor's reclaim job: reported (EmitErrorReport), retried next cycle",
    ("src/engine/csr/csr_janitor.c", "janitor_launcher_reclaim_projections"):
        "the janitor launcher's projection reclaim: reported (EmitErrorReport), retried next cycle",
    ("src/engine/csr/csr_janitor.c", "pdb_csr_janitor_run_compact"):
        "the janitor's count store compaction: reported (EmitErrorReport), retried next cycle",
    ("src/engine/csr/csr_janitor.c", "pdb_csr_janitor_run_index_build"):
        "the janitor's check for a declared index not yet built: reported (EmitErrorReport), retried at the next declaration",
    ("src/engine/wal/pdb_wal_apply_worker.c", "pdb_wal_apply_worker_main"):
        "the WAL apply worker's rebuild job: reported (EmitErrorReport), retried next cycle",
    ("src/engine/storage/mapped_graph_owner.c", "pdb_mapped_refresh_isolated"):
        "the janitor's and the WAL apply worker's refresh of one graph, run as that graph's "
        "owner: its failure, a 42501 included, is reported (EmitErrorReport) and backs that "
        "graph off, and the other graphs go on; a cancel is re-thrown before the report",
}
# Catches that decline: (file, function) -> the path that decides instead.
DECLINES = {
    ("src/query/cypher/cypher_visibility.c", "vis_sublink_value"):
        "a sub-select of a row policy under a lazy operand, run while the store's row "
        "filter is built: an error declines the build, and the SQL form runs the policy "
        "as the same user and raises where PostgreSQL reaches it",
    ("src/query/cypher/cypher_visibility.c", "vis_inline_quals"):
        "a row policy's functions inlined and its constants folded, as the SQL form's "
        "planner does, while the store's row filter is built: an error declines the "
        "build, and the SQL form plans the same quals and raises where PostgreSQL does",
    ("src/query/cypher/cypher_visibility.c", "vis_judge_built_rows"):
        "a row policy judged once for many nodes (a label count's, a node group's): an "
        "error declines the count or the group, and the SQL form runs the policy as the "
        "same user and raises where PostgreSQL reaches it",
}
dm = re.search(r"pdb_error_never_declined\s*\(\s*int\s+sqlerrcode\s*\)\s*\{(.*?)\n\}", ht, re.S)
if not dm:
    bad.append(f"{H}: pdb_error_never_declined(int sqlerrcode) not found")
else:
    codes = set(re.findall(r"ERRCODE_[A-Z_]+", dm.group(1)))
    want = {"ERRCODE_QUERY_CANCELED", "ERRCODE_TO_CATEGORY", "ERRCODE_TRANSACTION_ROLLBACK",
            "ERRCODE_LOCK_NOT_AVAILABLE", "ERRCODE_OUT_OF_MEMORY"}
    if codes != want or not re.search(r"ERRCODE_TO_CATEGORY\s*\(\s*sqlerrcode\s*\)\s*==\s*ERRCODE_TRANSACTION_ROLLBACK", dm.group(1)):
        bad.append(f"{H}: pdb_error_never_declined names {sorted(codes)}; it must name exactly "
                   "57014, the class 40 by ERRCODE_TO_CATEGORY, 55P03 and 53200")
decline_seen = set()
worker_seen = set()
files = [f for f in subprocess.run(["git", "ls-files", "src/query", "src/engine"],
                                   capture_output=True, text=True, check=True).stdout.split()
         if f.endswith(".c")]
catches = 0
for f in files:
    t = strip(open(f).read())
    fs = functions(t)
    for m in re.finditer(r"PG_CATCH\s*\(\s*\)\s*;", t):
        end = t.find("PG_END_TRY", m.end())
        body = t[m.end():end]
        if "FlushErrorState" not in body:
            continue
        catches += 1
        name = next((n for n, s, e in fs if s <= m.start() < e), "?")
        where = f"{f}:{line(t, m.start())} ({name})"
        if (f, name) in WORKER_LOOPS:
            worker_seen.add((f, name))
            if "EmitErrorReport" not in body:
                bad.append(f"{where}: listed as a worker's job but does not report the error")
            continue
        copy = re.search(r"(\w+)\s*=\s*CopyErrorData\s*\(\s*\)", body)
        flush = body.find("FlushErrorState")
        if not copy or copy.start() > flush:
            bad.append(f"{where}: flushes the error without copying it first, so it cannot "
                       "tell a privilege refusal or a cancel from what it may swallow")
            continue
        v = copy.group(1)
        if (f, name) in DECLINES:
            decline_seen.add((f, name))
            chk = re.search(r"pdb_error_never_declined\s*\(\s*" + v + r"\s*->\s*sqlerrcode\s*\)", body)
            if not chk or not re.search(r"ReThrowError\s*\(\s*" + v + r"\s*\)", body[chk.end():chk.end() + 200]):
                bad.append(f"{where}: declines without re-throwing what "
                           "pdb_error_never_declined names")
            for code in ("ERRCODE_QUERY_CANCELED", "ERRCODE_INSUFFICIENT_PRIVILEGE",
                         "ERRCODE_TRANSACTION_ROLLBACK", "ERRCODE_LOCK_NOT_AVAILABLE",
                         "ERRCODE_OUT_OF_MEMORY", "ERRCODE_T_R_"):
                if code in body:
                    bad.append(f"{where}: spells {code} itself; consult pdb_error_never_declined")
            continue
        chk = re.search(r"pdb_error_never_swallowed\s*\(\s*" + v + r"\s*->\s*sqlerrcode\s*\)", body)
        if not chk or not re.search(r"ReThrowError\s*\(\s*" + v + r"\s*\)", body[chk.end():chk.end() + 200]):
            bad.append(f"{where}: swallows an error without re-throwing what "
                       "pdb_error_never_swallowed names")
        # 3. the list is the classifier's alone
        for code in ("ERRCODE_QUERY_CANCELED", "ERRCODE_INSUFFICIENT_PRIVILEGE"):
            if code in body:
                bad.append(f"{where}: spells {code} itself; consult pdb_error_never_swallowed")

for k in sorted(set(DECLINES) - decline_seen):
    bad.append(f"DECLINES lists {k[0]}:{k[1]}, which has no flushing catch (stale entry)")
for k in sorted(set(WORKER_LOOPS) - worker_seen):
    bad.append(f"WORKER_LOOPS lists {k[0]}:{k[1]}, which has no flushing catch (stale entry)")
for f, name in sorted(worker_seen):
    if re.search(r"PG_FUNCTION_INFO_V1\s*\(\s*" + name + r"\s*\)", open(f).read()):
        bad.append(f"{f}: {name} is listed as a worker's job but is SQL-callable")
if catches < 7:
    bad.append(f"expected the CALL IN TRANSACTIONS, apoc.periodic and helper catches "
               f"({catches} flushing catches found)")

# 4. the scope guards raise 42501
GUARDS = {"src/query/cypher/cypher_exec_helpers.c": "scope_refuse_if_active",
          "src/query/cypher/cypher_exec.c": "cypher_scope_assert_declined_at",
          "src/query/cypher/cypher_func.c": "func_scope_context"}
for f, fn in GUARDS.items():
    t = strip(open(f).read())
    b = next((t[s:e] for n, s, e in functions(t) if n == fn), None)
    if b is None:
        bad.append(f"{f}: {fn} not found")
    elif "ERRCODE_INSUFFICIENT_PRIVILEGE" not in b or "ERRCODE_INTERNAL_ERROR" in b:
        bad.append(f"{f}: {fn} refuses with another SQLSTATE than 42501")

# 5. CALL IN TRANSACTIONS: the classifier before the FAIL wrap
X = "src/query/cypher/cypher_exec.c"
t = strip(open(X).read())
b = next((t[s:e] for n, s, e in functions(t) if n == "exec_call_subquery"), "")
c = b.find("pdb_error_never_swallowed(")
w = b.find("ERRCODE_TRANSACTION_ROLLBACK")
if c < 0 or w < 0 or c > w:
    bad.append(f"{X}: exec_call_subquery wraps a batch's error as 40000 before consulting "
               "pdb_error_never_swallowed")

# 7. The enterprise C flushes no error.  A catch that flushes without a
# subtransaction leaves the transaction as the failed call left it, with
# CurrentMemoryContext on ErrorContext; the enterprise functions run no
# worker loop and are mostly PARALLEL SAFE, where a subtransaction cannot
# start.  A function that must turn bad input into NULL there checks it
# without raising: an ErrorSaveContext, or validation before the call.
for f in subprocess.run(["git", "ls-files", "enterprise/src"],
                        capture_output=True, text=True, check=True).stdout.split():
    if not f.endswith(".c"):
        continue
    t = strip(open(f).read())
    for m in re.finditer(r"PG_CATCH\s*\(\s*\)\s*;", t):
        if "FlushErrorState" in t[m.end():t.find("PG_END_TRY", m.end())]:
            name = next((n for n, s, e in functions(t) if s <= m.start() < e), "?")
            bad.append(f"{f}:{line(t, m.start())} ({name}): flushes a caught error; check "
                       "the input without raising instead (ErrorSaveContext or validation first)")

# 6. the SQL tree

WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_$]*")


def scan(text, i, mode):
    """Skip a comment/string at i; return end offset or None."""
    if text.startswith("--", i):
        j = text.find("\n", i)
        return len(text) if j < 0 else j
    if text.startswith("/*", i):
        depth, j = 1, i + 2
        while j < len(text) and depth:
            if text.startswith("/*", j):
                depth, j = depth + 1, j + 2
            elif text.startswith("*/", j):
                depth, j = depth - 1, j + 2
            else:
                j += 1
        return j
    c = text[i]
    if c == "'":
        esc = i > 0 and text[i - 1] in "eE" and not (i > 1 and (text[i - 2].isalnum() or text[i - 2] == "_"))
        j = i + 1
        while j < len(text):
            if esc and text[j] == "\\":
                j += 2
                continue
            if text[j] == "'":
                if text.startswith("''", j):
                    j += 2
                    continue
                return j + 1
            j += 1
        return len(text)
    if c == '"':
        j = text.find('"', i + 1)
        return len(text) if j < 0 else j + 1
    if c == "$":
        m = re.match(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$", text[i:])
        if m and not (i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")):
            tag = m.group(0)
            j = text.find(tag, i + len(tag))
            return len(text) if j < 0 else j + len(tag)
    return None


def tokens(text):
    """Yield (kind, start, end): kind 'w' word, 's' string/quoted, 'p' punct."""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
            continue
        e = scan(text, i, None)
        if e is not None:
            if not (text.startswith("--", i) or text.startswith("/*", i)):
                yield ("s", i, e)
            i = e
            continue
        m = WORD.match(text, i)
        if m:
            yield ("w", i, m.end())
            i = m.end()
            continue
        yield ("p", i, i + 1)
        i += 1


def function_bodies(text):
    """(name, body_text, body_offset, quote) for each plpgsql CREATE FUNCTION/PROCEDURE."""
    toks = list(tokens(text))
    out = []
    k = 0
    while k < len(toks):
        kind, s, e = toks[k]
        if kind == "w" and text[s:e].upper() == "CREATE":
            # statement extent: up to the next top-level ';'
            j = k + 1
            words = []
            while j < len(toks) and not (toks[j][0] == "p" and text[toks[j][1]] == ";"):
                words.append(toks[j])
                j += 1
            ws = [text[a:b].upper() for kd, a, b in words if kd == "w"]
            if ("FUNCTION" in ws[:4] or "PROCEDURE" in ws[:4]) and ws[:1] != ["TRIGGER"]:
                fi = next(x for x, w in enumerate(words) if w[0] == "w" and text[w[1]:w[2]].upper() in ("FUNCTION", "PROCEDURE"))
                name_tok = words[fi + 1]
                name = text[name_tok[1]:name_tok[2]]
                # dotted names
                q = fi + 2
                while q + 1 < len(words) and text[words[q][1]:words[q][2]] == ".":
                    name += "." + text[words[q + 1][1]:words[q + 1][2]]
                    q += 2
                lang = None
                body = None
                for x, (kd, a, b) in enumerate(words):
                    if kd == "w" and text[a:b].upper() == "LANGUAGE" and x + 1 < len(words):
                        lang = text[words[x + 1][1]:words[x + 1][2]].strip("'\"").lower()
                    if kd == "w" and text[a:b].upper() == "AS" and x + 1 < len(words) and words[x + 1][0] == "s" and body is None:
                        bs, be = words[x + 1][1], words[x + 1][2]
                        lit = text[bs:be]
                        if lit.startswith("$"):
                            tag = re.match(r"\$[A-Za-z0-9_]*\$", lit).group(0)
                            body = (lit[len(tag):-len(tag)], bs + len(tag), "$")
                        elif lit.startswith("'"):
                            body = (lit[1:-1].replace("''", "'"), bs + 1, "'")
                if lang == "plpgsql" and body:
                    out.append((name, body[0], body[1], body[2]))
            k = j + 1
            continue
        k += 1
    return out


def sections(body):
    """EXCEPTION sections of a plpgsql body: list of dicts with offsets in body."""
    toks = [(kd, s, e, body[s:e].upper()) for kd, s, e in tokens(body)]
    stack = []          # 'B' block, 'C' case
    open_secs = {}      # depth -> section dict
    out = []
    prev = None
    skip = -1
    for idx, (kd, s, e, w) in enumerate(toks):
        nxt = toks[idx + 1][3] if idx + 1 < len(toks) else ""
        if idx == skip:
            prev = (kd, w)
            continue
        if kd != "w":
            prev = (kd, w)
            continue
        if w == "BEGIN":
            stack.append("B")
        elif w == "CASE":
            # a CASE statement closes with END CASE, an expression with END
            stmt = (not stack or stack[-1] != "C") and prev is not None and \
                prev[1] in (";", "THEN", "ELSE", "LOOP", "BEGIN")
            stack.append("S" if stmt else "C")
        elif w == "END":
            top = stack[-1] if stack else None
            if top == "C":
                stack.pop()
            elif nxt in ("IF", "LOOP"):
                skip = idx + 1
            elif nxt == "CASE" or top != "B":
                skip = idx + 1 if nxt == "CASE" else skip
                if stack:
                    stack.pop()
            else:
                d = len(stack)
                stack.pop()
                if d in open_secs:
                    sec = open_secs.pop(d)
                    sec["end"] = s
                    out.append(sec)
        elif w == "EXCEPTION" and not (prev and prev[1] == "RAISE") and stack and stack[-1] == "B":
            open_secs[len(stack)] = {"start": s, "handlers": []}
        elif w == "WHEN" and len(stack) in open_secs and stack[-1] == "B":
            # handler-level WHEN: conditions up to THEN
            conds, j = [], idx + 1
            cur = []
            while j < len(toks) and toks[j][3] != "THEN":
                t = toks[j]
                if t[0] == "w" and t[3] == "OR":
                    conds.append(" ".join(cur)); cur = []
                else:
                    cur.append(body[t[1]:t[2]])
                j += 1
            conds.append(" ".join(cur))
            then_end = toks[j][2] if j < len(toks) else len(body)
            open_secs[len(stack)]["handlers"].append({"when": s, "conds": conds, "then_end": then_end})
        prev = (kd, w)
    # handler bodies: from then_end to next handler / section end
    for sec in out:
        hs = sec["handlers"]
        for i, h in enumerate(hs):
            stop = hs[i + 1]["when"] if i + 1 < len(hs) else sec["end"]
            h["body"] = body[h["then_end"]:stop]
    return out, not stack and not open_secs


GUARD_CONDS = ["insufficient_privilege", "query_canceled", "transaction_rollback"]
GUARDED_NAMES = {"insufficient_privilege", "query_canceled", "transaction_rollback",
                 "serialization_failure", "deadlock_detected",
                 "transaction_integrity_constraint_violation", "statement_completion_unknown"}
BROAD_NAMES = {"others", "syntax_error_or_access_rule_violation", "operator_intervention",
               "transaction_rollback"} | GUARDED_NAMES


def cond_names(c):
    c = " ".join(c.split()).lower()
    m = re.fullmatch(r"sqlstate\s+'([0-9a-z]{5})'", c)
    return ("sqlstate", m.group(1).upper()) if m else ("name", c)


def is_broad(c):
    kind, v = cond_names(c)
    if kind == "sqlstate":
        return v[:2] in ("42", "57", "40")
    return v in BROAD_NAMES


def names_guarded(c):
    kind, v = cond_names(c)
    if kind == "sqlstate":
        return v == "42501" or v[:2] == "40" or v == "57014"
    return v in GUARDED_NAMES


def is_guard(h):
    return ([cond_names(c) for c in h["conds"]] == [("name", g) for g in GUARD_CONDS]
            and " ".join(re.sub(r"--[^\n]*|/\*.*?\*/", " ", h["body"], flags=re.S).split()).upper()
            == "RAISE;")


SQL_EXCLUDED = {
    "sql/migrations/": "one-shot migrations the operator runs, not functions a role calls",
    "scripts/ci/lib.sh": "the CI harness's SQL",
}
CLASSIFIER_SQL_NAMES = {"ERRCODE_INSUFFICIENT_PRIVILEGE": "insufficient_privilege",
                        "ERRCODE_QUERY_CANCELED": "query_canceled"}
cm = re.search(r"pdb_error_never_swallowed\s*\(\s*int\s+sqlerrcode\s*\)\s*\{(.*?)\n\}", ht, re.S)
classifier = set(re.findall(r"ERRCODE_[A-Z_]+", cm.group(1))) if cm else set()
if (not classifier <= set(CLASSIFIER_SQL_NAMES)
        or GUARD_CONDS != [CLASSIFIER_SQL_NAMES[c] for c in sorted(classifier, key=list(CLASSIFIER_SQL_NAMES).index)]
                          + ["transaction_rollback"]):
    bad.append("the SQL re-raise line must name the classifier's codes, then transaction_rollback "
               f"(it names {GUARD_CONDS}; the classifier {sorted(classifier)})")
sql_files = [f for f in subprocess.run(["git", "ls-files", "sql/extension", "sql/modules"],
                                       capture_output=True, text=True, check=True).stdout.split()
             if f.endswith(".sql") and "/generated/" not in f]
for f in sql_files:
    for ex in SQL_EXCLUDED:
        if f.startswith(ex):
            bad.append(f"{f}: under {ex}, which this rule excludes; move it or the exclusion")
n_funcs = n_guarded = n_bundle = 0
for f in sql_files:
    t = open(f, encoding="utf-8", errors="replace").read()
    for name, body, off, q in function_bodies(t):
        n_funcs += 1
        secs, ok = sections(body)
        where = f"{f}: {name}"
        if not ok:
            bad.append(f"{where}: its body does not parse into balanced blocks; this rule cannot read it")
        for sec in secs:
            hs = sec["handlers"]
            if not any(is_broad(c) for h in hs for c in h["conds"]):
                continue
            if not hs or not is_guard(hs[0]):
                first = (" OR ".join(hs[0]["conds"]) + " THEN " + " ".join(hs[0]["body"].split())[:40]) if hs else "?"
                bad.append(f"{where}: an EXCEPTION block with a broad handler starts with WHEN {first}; "
                           "it must start with WHEN insufficient_privilege OR query_canceled OR "
                           "transaction_rollback THEN RAISE;")
                continue
            n_guarded += 1
            n_bundle += "/versions/" in f
            for h in hs[1:]:
                for c in h["conds"]:
                    if names_guarded(c):
                        bad.append(f"{where}: a handler after the re-raise line names {c.strip()}, "
                                   "which no handler may catch")
if len(sql_files) < 20 or n_funcs < 1000 or n_guarded < 100 or n_bundle < 20:
    bad.append(f"the SQL tree looks empty to this rule ({len(sql_files)} files, {n_funcs} PL/pgSQL "
               f"bodies, {n_guarded} guarded blocks, {n_bundle} in the versions bundle): a parser or "
               "a glob broke")

if bad:
    print("check-error-swallow: a privilege refusal or a cancel can be swallowed:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-error-swallow: OK ({catches} flushing catches re-throw what "
      f"pdb_error_never_swallowed names; {n_guarded} SQL handler blocks re-raise first)")
PY
