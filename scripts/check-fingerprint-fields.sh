#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-fingerprint-fields.sh — the plan cache's structural fingerprint
# covers every field that is a plan input.
#
# THE CLASS
#
# With literal normalization on, the plan cache keys a statement by a
# structural fingerprint of its AST (fp_node, cypher_query.c).  A field
# the fingerprint omits lets two different statements share one cached
# plan, and the second answers with the first's semantics for the rest
# of the session.  Examples: -[:T LIMIT 3]-> after -[:T LIMIT 2]-> would
# sample 2; *2.. after *2 would count exactly two hops; a GQL inline WHERE
# (a:L WHERE a.k >= 1), or (a:L) with none, after (a:L WHERE a.k = 0)
# would give the first statement's count.
#
# Every node type can carry such a field: OPTIONAL CALL against CALL, one
# label alternative against another (n:A|B against n:A|C),
# allShortestPaths against shortestPath, ALL SHORTEST against ANY
# SHORTEST, and LOAD CSV's NULL string all change the plan.
#
# A capped table loses inputs the same way.  The fingerprint names a
# statement's variables from a fixed table; past its end every further
# name would read alike (two statements that swap two of them would share
# one plan), and a cache hit would rename only the names the table held
# (a renamed variable past it would keep the first statement's name as its
# column).
#
# So does statement text written into the fingerprint unquoted.  A
# backtick-quoted name or a string holding the fingerprint's own
# punctuation would read as structure: n.`a.b` would key as n.a.b, a label
# `A:B` as the labels A and B, and an alias or a string could spell out
# the RETURN items after it.  The second statement would then answer with
# the first's plan, or return rows where on its own it fails (an unknown
# function, procedure or graph).
#
# Node kinds and fields slipped past an earlier form of this rule, which
# read only the cases that declared a variable of the node's type: an
# integer literal too large for 64 bits keyed as the same number written
# as a float, so after `RETURN 9223372036854775808.0` the statement
# `RETURN 9223372036854775808` returned the float instead of raising
# IntegerOverflow; a type cast had no case at all; and a case that set
# opaque under an `if` went unread entirely.
#
# WHAT IT FLAGS
#
#   1. A CypherNodeTag (cypher_ast.h) with no case in fp_node, or a default
#      arm that does not make the statement opaque (a statement fp_node
#      cannot describe shares a plan only with its own text).
#   2. A field fp_node's case does not read (`->field` or `.field`) for any
#      struct the node kind is built with (MAKE_AST in src/query) or cast
#      to in the case, the base node's fields included -- unless the case
#      makes the statement opaque unconditionally, or the field is listed
#      below with the reason it is no plan input.  A struct held inside a
#      node by value or as an array (the MATCH clause's hints) counts the
#      same way.  A case that hands its node to a helper over a
#      FingerprintCtx (fp_query, kept out of fp_node so its locals do not
#      enlarge the recursive frame) is read together with that helper.
#   3. A listed field no case leaves unread, so the list cannot outlive the
#      code it describes.
#
#   4. A (struct, field) the analyzer declares a variable from
#      (bind_variable or bind_variable_shadowing, directly or through a
#      local assigned from fields) that fp_node's case for that struct
#      never passes to fp_intern or fp_declare.
#   5. A fixed text the parser writes into an identifier's name
#      (`->name = pstrdup("*")`) that fp_node's identifier case does not
#      match before it numbers the name.
#   6. A name fp_node numbers directly (fp_intern) at a place that can
#      refer to a variable an alias declared: only the fresh bindings
#      listed in FRESH_BINDERS may; every other name goes through fp_ref.
#
# Items 4 and 5 close a gap items 1 to 3 cannot see: there every field was
# read, but how it was read lost the statement.  A RETURN or WITH item's
# alias and a CALL's YIELD names were written only verbatim, so the
# variable they declare got no number and a later reference took the
# next free one: `WITH 1 AS a, 2 AS b RETURN a` and `... RETURN b` keyed
# alike, and the second answered 1.  count(*) is an identifier named `*`,
# which was numbered like a variable, so after a YIELD count(*) keyed as
# count(v).  Item 6: a pattern that names an alias's variable, `MATCH (a)`
# after `WITH x AS a, y AS b`, numbered it as a fresh variable, so it keyed
# as `MATCH (b)`.
#
# Reading a field is the rule's proxy for describing it; whether what the
# case writes tells two plans apart is the regress tests' (plexaridb_plan_cache
# runs pairs of statements in one session).
#
# A capped table in the fingerprint's context (a fixed-size array in
# FingerprintCtx) whose overflow does not mark the statement opaque: every
# `if` in a function over a FingerprintCtx that compares against the
# table's bound must set `opaque = true` on its overflow branch (the then
# branch of >=, > or ==; the else branch of < or <=), and each bound needs
# such a guard.
#
# Text written to the fingerprint other than through fp_quote, the one
# helper that quotes it: in a function over a FingerprintCtx (fp_quote
# aside), every argument of a write to the context's buf -- each %s or %c
# of an appendStringInfo, the text of an appendStringInfoString or
# appendStringInfoChar -- must be a constant or an fp_intern() name; no
# other writer (appendBinaryStringInfo, any helper) may take the buf; the
# buf may appear only as a write's buffer or set by assignment (an alias
# would write past the check), never outside such a function (a macro
# would), and never in a positional conversion (%1$s).  fp_quote must
# still compare against both ' and \, the two characters it escapes.
#
# KNOWN LIMITS: a StringInfo already taken from the buf (one passed down
# as a parameter) is seen only where it is taken.  fp_quote's escaping is
# held only by its two comparisons and by the regress tests that run pairs
# of statements in one session; it is not proved.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

AST = "src/query/cypher/cypher_ast.h"
QUERY = "src/query/cypher/cypher_query.c"
# A runtime cache: a field the evaluator fills while the plan runs.
# scripts/check-var-table-stamps.sh finds these by this prefix and holds
# each to a declared key, so keep the prefix on every such entry.
_RUNTIME = "a runtime evaluation cache: "
# Fields fp_node does not read, each with the reason it is no plan input.
# Keyed by (struct, field), or (node kind, field) for a field that only
# one of the kinds sharing a struct leaves unread.
NOT_PLANNED = {
    ("CypherAstNode", "line"): "the source position names where an error "
        "stands; it does not choose an operator",
    ("CypherAstNode", "column"): "the source position, as line",
    ("CypherAstNode", "inferred_type"): "written by the analyzer from the "
        "node's own fields and those of its children, which are described",
    ("CypherAstNode", "tag"): "the node kind: each case writes its own mark",
    ("CypherAstReturn", "star_hidden"): "the analyzer's list of names out "
        "of scope at RETURN *, computed from the clauses before it, which "
        "are described",
    ("CypherAstReturn", "star_hidden_count"): "the length of star_hidden",
    ("CypherAstReturn", "star_hidden_set"): "marks star_hidden computed",
    ("CYP_AST_FINISH", "distinct"): "FINISH: the parser sets only is_finish, "
        "which the case's mark stands for, and leaves every other field empty",
    ("CYP_AST_FINISH", "return_star"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "is_finish"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "items"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "order_by"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "sort_items"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "skip_expr"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "limit_expr"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "where"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "star_hidden"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "star_hidden_count"): "FINISH, as distinct",
    ("CYP_AST_FINISH", "star_hidden_set"): "FINISH, as distinct",
    ("CypherAstNodePattern", "bound_before"): "the analyzer's note that a "
        "CREATE or MERGE variable was bound by an earlier clause; the "
        "earlier clauses and the variable's number are described",
    ("CypherAstIdent", "slot_cache_stamp"): _RUNTIME + "the evaluator's memo of the "
        "variable's slot, filled while the plan runs",
    ("CypherAstIdent", "slot_cache"): _RUNTIME + "the evaluator's memo, as "
        "slot_cache_stamp",
    ("CypherAstLiteralInt", "cached_jsonb"): _RUNTIME + "the evaluator's memo of the "
        "literal's value, built from value",
    ("CypherAstLiteralInt", "jsonb_built"): _RUNTIME + "marks cached_jsonb built",
    ("CypherAstLiteralFloat", "cached_jsonb"): _RUNTIME + "the evaluator's memo, as for "
        "an integer literal",
    ("CypherAstLiteralFloat", "jsonb_built"): _RUNTIME + "marks cached_jsonb built",
    ("CypherAstLiteralString", "cached_jsonb"): _RUNTIME + "the evaluator's memo, as "
        "for an integer literal",
    ("CypherAstLiteralString", "jsonb_built"): _RUNTIME + "marks cached_jsonb built",
    ("CypherAstLiteralBool", "cached_jsonb"): _RUNTIME + "the evaluator's memo, as for "
        "an integer literal",
    ("CypherAstLiteralBool", "jsonb_built"): _RUNTIME + "marks cached_jsonb built",
    ("CypherAstBinaryOp", "left_invariant"): _RUNTIME + "the evaluator's memo of an "
        "operand that reads no row, classified while the plan runs",
    ("CypherAstBinaryOp", "right_invariant"): _RUNTIME + "the evaluator's memo, as "
        "left_invariant",
    ("CypherAstBinaryOp", "inv_classified"): _RUNTIME + "marks the operands classified",
    ("CypherAstBinaryOp", "left_inv_gen"): _RUNTIME + "the scan generation the memo "
        "belongs to",
    ("CypherAstBinaryOp", "right_inv_gen"): _RUNTIME + "as left_inv_gen",
    ("CypherAstBinaryOp", "left_inv_cache"): _RUNTIME + "the memoized operand value",
    ("CypherAstBinaryOp", "right_inv_cache"): _RUNTIME + "as left_inv_cache",
    ("CypherAstFuncCall", "direct_resolved"): _RUNTIME + "marks direct_fn looked up",
    ("CypherAstFuncCall", "direct_fn"): _RUNTIME + "the evaluator's memo of the "
        "function func_name names, which is described",
    ("CypherAstPatternComp", "scope_names"): "the analyzer's record of the "
        "names in scope around the comprehension, used to check its body "
        "when it is planned; the clauses binding them are described",
    ("CypherAstPatternComp", "scope_name_count"): "the length of scope_names",
    ("CypherAstPatternComp", "scope_recorded"): "marks scope_names recorded",
    ("CypherAstExistsSubquery", "scope_names"): "the analyzer's record of the "
        "names in scope around the subquery, as for a pattern comprehension",
    ("CypherAstExistsSubquery", "scope_name_count"): "the length of "
        "scope_names",
    ("CypherAstExistsSubquery", "scope_recorded"): "marks scope_names "
        "recorded",
    ("CypherAstCollectSubquery", "scope_names"): "the analyzer's record of "
        "the names in scope around the subquery, as for a pattern "
        "comprehension",
    ("CypherAstCollectSubquery", "scope_name_count"): "the length of "
        "scope_names",
    ("CypherAstCollectSubquery", "scope_recorded"): "marks scope_names "
        "recorded",
}


def blank(text):
    """Comments, string and character literals and preprocessor lines
    replaced by spaces, newlines kept."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(c + re.sub(r"[^\n]", " ", text[i + 1:j - 1]) + c)
            i = j
        else:
            out.append(c)
            i += 1
    return re.sub(r"(?m)^[ \t]*#(?:[^\n]*\\\n)*[^\n]*",
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), "".join(out))



bad = []
hdr = blank(open("src/query/cypher/cypher_ast.h").read())
m = re.search(r"typedef enum(?:\s+CypherNodeTag)?\s*\{(.*?)\}\s*CypherNodeTag;", hdr, re.S)
if not m:
    print("check-fingerprint-fields: cypher_ast.h: no CypherNodeTag enum found")
    sys.exit(1)
tags = re.findall(r"\b(CYP_AST_[A-Z0-9_]+)\b", m.group(1))

# Struct fields: name -> [(type words, field name, held by value or array)].
structs = {}
for sm in re.finditer(r"(?:typedef\s+)?struct\s+(\w+)\s*\{(.*?)\}\s*(\w*)\s*;", hdr, re.S):
    fields = []
    for decl in sm.group(2).split(";"):
        decl = decl.strip()
        if not decl:
            continue
        parts = decl.split(",")
        head = re.findall(r"\**\s*[A-Za-z_]\w*", re.sub(r"\[[^\]]*\]", "", parts[0]))
        type_words = [w.strip(" *") for w in head[:-1]]
        for k, p in enumerate(parts):
            names = re.findall(r"[A-Za-z_]\w*", re.sub(r"\[[^\]]*\]", "", p))
            if names:
                fields.append((type_words, names[-1]))
    structs[sm.group(3) or sm.group(1)] = fields
node_structs = {s for s, f in structs.items() if f and f[0] == (["CypherAstNode"], "base")}
node_structs.add("CypherAstNode")
held_kinds = {}
for s in node_structs:
    held_kinds[s] = [(t[-1], f) for t, f in structs.get(s, [])
                     if t and t[-1] in structs and t[-1] not in node_structs
                     and t[-1] != "CypherAstList"]

# The struct each node kind is built with.
built = {}
for f in sorted(glob.glob("src/query/**/*.[ch]", recursive=True)):
    for mm in re.finditer(r"\bMAKE_AST\s*\(\s*(\w+)\s*,\s*(CYP_AST_\w+)",
                          blank(open(f, errors="replace").read())):
        built.setdefault(mm.group(2), set()).add(mm.group(1))

src = blank(open("src/query/cypher/cypher_query.c").read())
fm = re.search(r"^fp_node\s*\([^)]*\)\s*\{", src, re.M)
if not fm:
    print("check-fingerprint-fields: cypher_query.c: no fp_node")
    sys.exit(1)
i, depth = fm.end(), 1
while i < len(src) and depth:
    depth += {"{": 1, "}": -1}.get(src[i], 0)
    i += 1
body = src[fm.end():i - 1]
sw = re.search(r"\bswitch\s*\(\s*node\s*->\s*tag\s*\)\s*\{", body)
if not sw:
    print("check-fingerprint-fields: fp_node: no switch on node->tag")
    sys.exit(1)

# The case labels at the switch's own depth, and the text each label runs:
# a label followed directly by another shares the next one's text.
labels, k, depth = [], sw.end(), 1
while k < len(body) and depth:
    c = body[k]
    if c == "{":
        depth += 1
    elif c == "}":
        depth -= 1
    elif depth == 1:
        lm = re.match(r"(?:case\s+(CYP_AST_\w+)|default)\s*:", body[k:])
        if lm and re.match(r"[\s;{}:]", body[k - 1]):
            labels.append((lm.group(1) or "default", k, k + lm.end()))
            k += lm.end()
            continue
    k += 1
switch_end = k - 1
arms = {}
for n, (name, start, end) in enumerate(labels):
    stop = labels[n + 1][1] if n + 1 < len(labels) else switch_end
    arms[name] = body[end:stop]
for n in range(len(labels) - 2, -1, -1):
    if arms[labels[n][0]].strip() == "":
        arms[labels[n][0]] = arms[labels[n + 1][0]]

# A case may hand its node to a helper kept out of fp_node (so that the
# helper's locals do not enlarge fp_node's recursive stack frame).  A helper
# over a FingerprintCtx that takes a node struct other than a list counts
# as part of every case that calls it.
fp_helpers = {}
for hm in re.finditer(r"^(fp_\w+)\s*\(\s*FingerprintCtx\s*\*\s*\w+\s*,\s*(?:const\s+)?"
                      r"(CypherAst\w+)\s*\*[^)]*\)\s*\{", src, re.M):
    if hm.group(1) == "fp_node" or hm.group(2) in ("CypherAstList", "CypherAstNode"):
        continue
    j, d = hm.end(), 1
    while j < len(src) and d:
        d += {"{": 1, "}": -1}.get(src[j], 0)
        j += 1
    fp_helpers[hm.group(1)] = (hm.group(2), src[hm.end():j - 1])
for name in list(arms):
    for helper, (kind, hbody) in fp_helpers.items():
        if re.search(r"\b%s\s*\(" % helper, arms[name]):
            arms[name] += "\n(%s *) node;\n" % kind + hbody


def opaque_always(text):
    # fp->opaque = true as a statement of the case itself, not under an if.
    for om in re.finditer(r"\bfp\s*->\s*opaque\s*=\s*true\s*;", text):
        before = text[:om.start()].rstrip()
        if before == "" or before[-1] in ";{}:":
            if before.count("{") - before.count("}") <= 1:
                return True
    return False


if "default" not in arms or not opaque_always(arms["default"]):
    bad.append("fp_node: the default arm must make the statement opaque")

used = set()
for t in tags:
    if t not in arms:
        bad.append(f"fp_node: no case for {t} (describe its fields, or make the "
                   "statement opaque)")
        continue
    text = arms[t]
    if opaque_always(text):
        continue
    kinds = set(built.get(t, set()))
    kinds |= set(re.findall(r"\(\s*(\w+)\s*\*\s*\)\s*node\b", text))
    kinds.add("CypherAstNode")
    for s in sorted(kinds):
        if s not in structs:
            bad.append(f"fp_node: {t} is built as {s}, which cypher_ast.h does not declare")
            continue
        checks = [(s, f) for _, f in structs[s]
                  if not (s != "CypherAstNode" and f == "base")]
        for held, holder in held_kinds.get(s, []):
            checks += [(held, f) for _, f in structs[held]]
        for owner, f in checks:
            if re.search(r"(?:->|\.)\s*%s\b" % re.escape(f), text):
                continue
            for key in ((t, f), (owner, f)):
                if key in NOT_PLANNED:
                    used.add(key)
                    break
            else:
                bad.append(f"fp_node: case {t} does not read {owner}.{f} (describe it "
                           "in the fingerprint, or list it in NOT_PLANNED with why it "
                           "cannot change the plan)")

for key in NOT_PLANNED:
    if key not in used:
        bad.append(f"check-fingerprint-fields: NOT_PLANNED names {key[0]}.{key[1]}, which "
                   "no node kind holds")


q = open(QUERY, encoding="utf-8").read()

# ---- capped tables: overflow marks the statement opaque ----


def skip_literal(text, i):
    """Index just past the string or character literal opening at text[i]."""
    j = i + 1
    while j < len(text) and text[j] != text[i] and text[j] != "\n":
        j += 2 if text[j] == "\\" else 1
    return j + 1


def balanced(text, i, open_ch, close_ch):
    """Index just past the bracket that closes the one at text[i]."""
    depth = 0
    while i < len(text):
        if text[i] in "\"'":
            i = skip_literal(text, i)
            continue
        if text[i] == open_ch:
            depth += 1
        elif text[i] == close_ch:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def strip_comments(src):
    """src with each comment blanked, keeping every offset and newline."""
    out, i = [], 0
    while i < len(src):
        if src[i] in "\"'":
            j = skip_literal(src, i)
            out.append(src[i:j])
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = len(src) if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = len(src) if j < 0 else j
            out.append(" " * (j - i))
        else:
            j = i + 1
            out.append(src[i])
        i = j
    return "".join(out)


def statement(text, i):
    """The statement starting at or after text[i]: (its text, its end)."""
    while text[i].isspace():
        i += 1
    if text[i] == "{":
        end = balanced(text, i, "{", "}")
    elif text.startswith("if", i) and not (text[i + 2].isalnum() or text[i + 2] == "_"):
        cond_end = balanced(text, text.index("(", i), "(", ")")
        _, end = statement(text, cond_end)
        tail = re.match(r"\s*else\b", text[end:])
        if tail:
            _, end = statement(text, end + tail.end())
    else:
        end = i
        while text[end] != ";":
            end = skip_literal(text, end) if text[end] in "\"'" else end + 1
        end += 1
    return text[i:end], end


# strip comments so a guard or a write named in prose is not read as code
qc = strip_comments(q)

ctx = re.search(r"typedef struct FingerprintCtx\s*\{(.*?)\}\s*FingerprintCtx\s*;",
                qc, re.S)
if not ctx:
    print(f"check-fingerprint-fields: no FingerprintCtx in {QUERY}; the "
          "capped-table rule has nothing to read -- update this check")
    sys.exit(1)
bounds = {}                         # bound -> the fields it caps
for decl in ctx.group(1).split(";"):
    m = re.search(r"([A-Za-z_]\w*)\s*\[\s*([A-Za-z_]\w*|\d+)\s*\]\s*$", decl.strip())
    if m:
        bounds.setdefault(m.group(2), []).append(m.group(1))



def top_functions(src):
    """(name, parameters, body, body offset) of each function at file level."""
    out, i, head = [], 0, 0
    while i < len(src):
        if src[i] in "\"'":
            i = skip_literal(src, i)
            continue
        if src[i] == "{":
            end = balanced(src, i, "{", "}")
            m = re.search(r"(\w+)\s*\(([^()]*(?:\([^()]*\)[^()]*)*)\)\s*$",
                          src[head:i])
            if m and not src[head:m.start()].rstrip().endswith("="):
                out.append((m.group(1), m.group(2), src[i:end], i))
            i = head = end
            continue
        if src[i] in ";}" or (src[i] == "\n" and src[head:i].lstrip().startswith("#")):
            head = i + 1
        i += 1
    return out


# every function that takes or declares a FingerprintCtx, with the names it
# gives one
funcs, ctx_names = [], {}
for name, params, body, start in top_functions(qc):
    names = set(re.findall(r"\bFingerprintCtx\s*\*?\s*(\w+)", params + body))
    if names:
        funcs.append((name, body, start))
        ctx_names[name] = names

guarded = set()
for name, fbody, _ in funcs:
    for m in re.finditer(r"\bif\s*\(", fbody):
        cond_end = balanced(fbody, m.end() - 1, "(", ")")
        cond = fbody[m.end():cond_end - 1]
        for bound in bounds:
            b = re.escape(bound)
            over = re.search(r"(>=|>|==)\s*%s\b|\b%s\s*(<=|<|==)" % (b, b), cond)
            under = re.search(r"(<=|<)\s*%s\b|\b%s\s*(>=|>)" % (b, b), cond)
            if not over and not under:
                continue
            guarded.add(bound)
            then_text, then_end = statement(fbody, cond_end)
            if over:
                branch = then_text
            else:
                tail = re.match(r"\s*else\b", fbody[then_end:])
                branch = statement(fbody, then_end + tail.end())[0] if tail else ""
            if not re.search(r"\bopaque\s*=\s*true\b", branch):
                bad.append(f"{QUERY}: {name}() meets the end of the "
                           f"{'/'.join(bounds[bound])} table ({bound}) without "
                           f"marking the statement opaque: past it, names "
                           f"read alike")
for bound, fields in bounds.items():
    if bound not in guarded:
        bad.append(f"{QUERY}: the {'/'.join(fields)} table ({bound}) has no "
                   f"overflow guard in a function over a FingerprintCtx")

# ---- statement text goes in only through the quoting helper ----

HELPER = "fp_quote"
WRITERS = ("appendStringInfo", "appendStringInfoString", "appendStringInfoChar")
STR_LIT = r'(?:"(?:[^"\\]|\\.)*"\s*)+'
CHR_LIT = r"'(?:[^'\\]|\\.)+'"
CONV = re.compile(r"%(\d+\$)?[-+ #0]*(\*|\d+)?(?:\.(\*|\d+))?"
                  r"(?:hh|h|ll|l|j|z|t|L)?([a-zA-Z%])")


def top_level(text):
    """(index, char) of each character outside literals and brackets."""
    depth, i = 0, 0
    while i < len(text):
        ch = text[i]
        if ch in "\"'":
            i = skip_literal(text, i)
            continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif depth == 0:
            yield i, ch
        i += 1


def split_args(text):
    cuts = [i for i, ch in top_level(text) if ch == ","]
    edges = [-1] + cuts + [len(text)]
    return [text[a + 1:b].strip() for a, b in zip(edges, edges[1:])]


def constant(expr, lit):
    """A literal, a conditional of literals, or an fp_intern() name."""
    e = expr.strip()
    while e.startswith("(") and balanced(e, 0, "(", ")") == len(e):
        e = e[1:-1].strip()
    if re.fullmatch(lit, e):
        return True
    call = re.match(r"fp_intern\s*\(", e)
    if call and balanced(e, call.end() - 1, "(", ")") == len(e):
        return True
    marks = [(i, ch) for i, ch in top_level(e) if ch in "?:"]
    if not marks or marks[0][1] != "?":
        return False
    depth = 0
    for i, ch in marks:
        depth += 1 if ch == "?" else -1
        if depth == 0:
            return (constant(e[marks[0][0] + 1:i], lit)
                    and constant(e[i + 1:], lit))
    return False


def check_write(where, writer, rest):
    """The arguments after the buffer of one write to the fingerprint."""
    if writer not in WRITERS:
        bad.append(f"{where}: {writer}() writes to the fingerprint -- "
                   f"only {HELPER}() writes statement text")
    elif writer == "appendStringInfo":
        fmt = rest[0] if rest else ""
        if not re.fullmatch(STR_LIT, fmt):
            bad.append(f"{where}: appendStringInfo with a format that is "
                       f"not a literal")
            return
        pieces = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', fmt))
        vals = rest[1:]
        for c in CONV.finditer(pieces):
            if c.group(1):
                bad.append(f"{where}: a positional conversion "
                           f"({c.group(0)}) -- this check cannot pair it")
                return
            if c.group(4) == "%":
                continue
            for star in (c.group(2), c.group(3)):
                if star == "*":
                    vals = vals[1:]
            val, vals = (vals[0] if vals else ""), vals[1:]
            if c.group(4) in "sc" and not constant(
                    val, STR_LIT if c.group(4) == "s" else CHR_LIT):
                bad.append(f"{where}: writes `{val}` bare with %{c.group(4)} "
                           f"-- statement text goes through {HELPER}()")
    else:
        lit = STR_LIT if writer == "appendStringInfoString" else CHR_LIT
        if not constant(rest[0] if rest else "", lit):
            bad.append(f"{where}: writes `{rest[0] if rest else ''}` bare "
                       f"-- statement text goes through {HELPER}()")


helper = [body for name, body, _ in funcs if name == HELPER]
if not helper:
    bad.append(f"{QUERY}: no {HELPER}() over a FingerprintCtx; the text rule "
               f"has no helper to hold writers to -- update this check")
elif not (re.search(r"==\s*'\\''", helper[0])
          and re.search(r"==\s*'\\\\'", helper[0])):
    bad.append(f"{QUERY}: {HELPER}() no longer compares against both ' and \\ "
               f"-- the text it writes must escape both")

spans = []
for name, fbody, start in funcs:
    spans.append((start, start + len(fbody)))
    if name == HELPER:
        continue
    ref = re.compile(r"\b(?:%s)\s*(?:->|\.)\s*buf\b"
                     % "|".join(map(re.escape, sorted(ctx_names[name]))))
    for r in ref.finditer(fbody):
        line = qc.count("\n", 0, start + r.start()) + 1
        where = f"{QUERY}:{line}: {name}()"
        if re.match(r"\s*=(?!=)", fbody[r.end():]):
            continue                    # the buffer set, not written
        call = re.search(r"\b(\w+)\s*\(\s*$", fbody[:r.start()])
        if not call:
            bad.append(f"{where}: takes `{r.group(0)}` other than as the "
                       f"buffer of a write -- an alias or a raw write would "
                       f"pass this check")
            continue
        args_end = balanced(fbody, call.end() - 1, "(", ")")
        check_write(where, call.group(1),
                    split_args(fbody[call.end():args_end - 1])[1:])

all_names = set().union(*ctx_names.values()) if ctx_names else set()
if all_names:
    ref = re.compile(r"\b(?:%s)\s*(?:->|\.)\s*buf\b"
                     % "|".join(map(re.escape, sorted(all_names))))
    for r in ref.finditer(qc):
        if not any(a <= r.start() < b for a, b in spans):
            line = qc.count("\n", 0, r.start()) + 1
            bad.append(f"{QUERY}:{line}: `{r.group(0)}` outside a function "
                       f"over a FingerprintCtx (a macro?) -- writes there "
                       f"pass this check")

# ---- A name that declares a variable is numbered where it is declared ----
# The analyzer declares a statement's variables through bind_variable and
# bind_variable_shadowing.  Each (struct, field) whose text it passes there
# -- directly, or through a local assigned from fields -- must reach
# fp_intern (numbered) or fp_declare (named, for an alias written
# verbatim) in the fingerprint's case for that struct.  Written only
# verbatim (fp_quote), the variable is unknown to the walk, a later
# reference takes the next free number whichever name it is, and two
# statements reading different variables key alike.
ANALYZE = "src/query/cypher/cypher_analyze.c"
char_fields = {(st, f) for st, fl in structs.items() for t, f in fl if "char" in t}
an = strip_comments(open(ANALYZE).read())
declared = set()
decl_re = re.compile(r"\b(Cypher\w+)\s*\*\s*(\w+)\s*[=;,)]")
for fname, params, fbody, _ in top_functions(an):
    types = {}
    for dm in decl_re.finditer(params + "," + fbody):
        types.setdefault(dm.group(2), set()).add(dm.group(1))

    def pairs(expr):
        out = set()
        for cm in re.finditer(r"\(\s*\(\s*(Cypher\w+)\s*\*\s*\)[^()]*\)\s*->\s*(\w+)", expr):
            out.add((cm.group(1), cm.group(2)))
        for vm in re.finditer(r"\b(\w+)\s*->\s*(\w+)", expr):
            for st in types.get(vm.group(1), ()):
                out.add((st, vm.group(2)))
        return {pr for pr in out if pr in char_fields}

    for bm in re.finditer(r"\bbind_variable(?:_shadowing)?\s*\(\s*\w+\s*,", fbody):
        arg_end = fbody.find(",", bm.end())
        arg = fbody[bm.end():arg_end].strip()
        if re.fullmatch(r"\w+", arg):
            for am in re.finditer(r"\b%s\s*=(?!=)\s*([^;]+);" % re.escape(arg), fbody):
                declared |= pairs(am.group(1))
        else:
            declared |= pairs(arg)

qsrc = strip_comments(q)
fq = re.search(r"^fp_node\s*\([^)]*\)\s*\{", qsrc, re.M)
fq_body = qsrc[fq.end():]   # the case offsets count from fp_node's opening brace
interned = set()
for n, (name, start, end) in enumerate(labels):
    stop = labels[n + 1][1] if n + 1 < len(labels) else switch_end
    arm = fq_body[end:stop]
    types = {}
    for dm in decl_re.finditer(arm):
        types.setdefault(dm.group(2), set()).add(dm.group(1))
    for im in re.finditer(r"\bfp_(?:intern|declare|ref)\s*\(", arm):
        a_end = balanced(arm, im.end() - 1, "(", ")")
        for vm in re.finditer(r"\b(\w+)\s*->\s*(\w+)", arm[im.end():a_end]):
            for st in types.get(vm.group(1), ()):
                interned.add((st, vm.group(2)))
for st, f in sorted(declared - interned):
    bad.append(f"{ANALYZE}: {st}.{f} declares a variable (bind_variable) but "
               f"fp_node neither numbers it (fp_intern) nor declares it "
               f"(fp_declare): a later reference to it would take the next "
               f"free number")

# ---- A name that may refer to a declared variable goes through fp_ref ----
# A node or relationship pattern, a label write or an identifier can name
# a variable an alias or a YIELD declared; fp_ref writes such a name by
# its text and numbers any other.  fp_node may number a name directly
# (fp_intern) only where the name is always a fresh binding, listed here:
# numbered at a place that can refer, `MATCH (a)` and `MATCH (b)` after
# `WITH x AS a, y AS b` would key alike.
FRESH_BINDERS = {
    ("CypherAstUnwind", "alias"), ("CypherAstLoadCsv", "alias"),
    ("CypherAstLoadJsonl", "alias"), ("CypherAstForeach", "variable"),
    ("CypherAstPatternPath", "variable"), ("CypherAstListComp", "variable"),
    ("CypherAstQuantifiedExpr", "variable"), ("CypherAstReduce", "accumulator"),
    ("CypherAstReduce", "variable"), ("CypherAstAllReduce", "accumulator"),
    ("CypherAstAllReduce", "variable"), ("CypherAstCallSubquery", "status_var"),
}
for n, (name, start, end) in enumerate(labels):
    stop = labels[n + 1][1] if n + 1 < len(labels) else switch_end
    arm = fq_body[end:stop]
    types = {}
    for dm in decl_re.finditer(arm):
        types.setdefault(dm.group(2), set()).add(dm.group(1))
    for im in re.finditer(r"\bfp_intern\s*\(", arm):
        a_end = balanced(arm, im.end() - 1, "(", ")")
        for vm in re.finditer(r"\b(\w+)\s*->\s*(\w+)", arm[im.end():a_end]):
            for st in types.get(vm.group(1), ()):
                if (st, vm.group(2)) not in FRESH_BINDERS:
                    bad.append(f"{QUERY}: case {name} numbers {st}.{vm.group(2)} "
                               f"with fp_intern, but the name can refer to a "
                               f"variable an alias declared: write it with fp_ref")

# ---- A sentinel name is no variable ----
# The parser writes fixed text into an identifier's name for a token that
# names no variable (count(*) is an identifier named "*").  fp_node's
# identifier case must match each such text before numbering the name, or
# the sentinel keys as the next variable (count(*) as count(v)).
PARSER = "src/query/cypher/cypher_parser.c"
ps = strip_comments(open(PARSER).read())
ident_vars = set(re.findall(r"\bCypherAstIdent\s*\*\s*(\w+)", ps))
ident_arm = ""
for n, (name, start, end) in enumerate(labels):
    if name == "CYP_AST_IDENT":
        stop = labels[n + 1][1] if n + 1 < len(labels) else switch_end
        ident_arm = fq_body[end:stop]
before_intern = re.split(r"\bfp_(?:intern|ref)\b", ident_arm)[0]
for sm in re.finditer(r"\b(\w+)\s*->\s*name\s*=\s*pstrdup\s*\(\s*(\"(?:[^\"\\]|\\.)*\")\s*\)", ps):
    if sm.group(1) in ident_vars and sm.group(2) not in before_intern:
        line = ps.count("\n", 0, sm.start()) + 1
        bad.append(f"{PARSER}:{line}: an identifier named {sm.group(2)} is a "
                   f"sentinel, and fp_node's identifier case numbers it as a "
                   f"variable")

if bad:
    print("check-fingerprint-fields: a plan input the plan cache key loses "
          "(two statements would share a plan):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-fingerprint-fields: OK -- the fingerprint has a case for "
      "every node kind and reads every plan-input field of each, every "
      "capped table in its "
      "context marks the statement opaque on overflow, and statement text "
      f"goes in only through {HELPER}()")
PY
