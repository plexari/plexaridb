#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-procedure-call-rows.sh — a procedure CALL in a query answers for
# every input row, with that row's arguments.
#
# THE CLASS
#
# exec_call answers a CALL through one of three paths: the built-in
# introspection procedures (db.labels() and the rest), the user procedures
# in pdb_user_procedures, and SQL functions.  Each path must run its child
# plan first and answer once per input row.  A path that answers before it
# reads its input makes UNWIND [1, 2] AS x CALL db.labels() YIELD label
# answer each label once with x null, and makes a COLLECT body that opens
# with CALL lose its imports.  A path that evaluates the arguments only
# for a call with no input pairs every input row with every body row
# whatever its arguments, and passes the input rows through when a
# procedure with outputs answers nothing.  The checks on a call must read
# the row's values too, not the statement's text: an argument type
# checked only on literals lets a value of the wrong type from a row be
# dropped silently, and the YIELD that a procedure with outputs needs in
# a query applies to user procedures as well as the built-ins.
#
# WHAT IT FLAGS (in exec_call, src/query/cypher/cypher_exec.c)
#
#   1. A row added to the result (cypher_rs_add_row) that is not preceded,
#      in a scope enclosing it, by the run of the child plan
#      (cypher_exec_plan(call->base.child, ...)): a path that answers
#      before it reads its input.
#   2. A result row made fresh (cypher_row_init) outside a no-input guard
#      (a condition with child_rs == NULL as a conjunct, or the else of
#      one starting child_rs != NULL), or copied (cypher_row_copy) from
#      anything but an input row.
#   3. Procedure arguments (call->arg_exprs) evaluated on a fresh row
#      outside a no-input guard, or on a row that is neither fresh nor an
#      input row; and a path that evaluates them on a fresh row without
#      also evaluating them on the input row.
#   4. A user procedure's argument value not coerced to its declared type
#      (user_proc_coerce_arg) right after it is evaluated or read from the
#      parameters; and a coercion that reads the expression (ast_expr, a
#      literal tag) instead of the value, raises no TypeError, or does not
#      truncate a float for INTEGER.
#   5. The YIELD requirement for user procedures missing: plan_call not
#      recording whether the CALL stands alone (in_query, from the
#      standalone check), exec_call not calling user_proc_require_yield
#      for an in-query CALL without YIELD before it reads its input, or
#      that function not refusing a procedure with declared outputs.
#   6. A user procedure's result row carrying more than its declared
#      outputs: a whole body row (the argument keys it holds for matching
#      included) answered as a value, or a standalone row built from
#      anything but the catalog's declared outputs (yield_names).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

EC = "src/query/cypher/cypher_exec.c"

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

def strip(src):
    """Comments and literals blanked, offsets kept."""
    src = re.sub(r"/\*.*?\*/", blank, src, flags=re.S)
    src = re.sub(r"//[^\n]*", blank, src)
    src = re.sub(r'"(?:\\.|[^"\\\n])*"', blank, src)
    return re.sub(r"'(?:\\.|[^'\\\n])'", blank, src)

text = strip(open(EC, encoding="utf-8").read())
m = re.search(r"^exec_call\s*\(\s*CypherPlanCall\s*\*\s*call\s*,[^)]*\)\s*\{",
              text, re.M)
if m is None:
    print(f"check-procedure-call-rows: {EC}: exec_call is missing")
    sys.exit(1)
start = m.end() - 1
line0 = text.count("\n", 0, start) + 1

# blocks: (open, close) offsets of every brace pair in the function
blocks, stack, i = [], [], start
while i < len(text):
    if text[i] == "{":
        stack.append(i)
    elif text[i] == "}":
        o = stack.pop()
        blocks.append((o, i))
        if not stack:
            break
    i += 1
fn_open, fn_close = start, i
body = text[:fn_close]

def line(pos):
    return text.count("\n", 0, pos) + 1

def enclosing(pos):
    """Blocks around pos, innermost first."""
    return sorted([b for b in blocks if b[0] < pos < b[1]],
                  key=lambda b: b[0], reverse=True)

def stmt_start(pos):
    """Start of the statement or header text ending at pos."""
    j = pos - 1
    while j > fn_open and text[j] not in ";{}":
        j -= 1
    return j + 1

def header(open_pos):
    s = stmt_start(open_pos)
    return s, " ".join(text[s:open_pos].split())

def cond_of(h):
    hm = re.match(r"^(?:else\s+)?(?:if|while|for)\s*\((.*)\)$", h)
    return hm.group(1) if hm else None

def conjuncts(c):
    c = re.sub(r"\(\s*child_rs\s*==\s*NULL\s*\|\|\s*child_rs->row_count\s*==\s*0\s*\)",
               "child_rs == NULL", c)
    c = re.sub(r"\s+", " ", c).strip()
    while c.startswith("(") and c.endswith(")"):
        depth, ok = 0, True
        for k, ch in enumerate(c):
            depth += ch == "("
            depth -= ch == ")"
            if depth == 0 and k < len(c) - 1:
                ok = False
                break
        if not ok:
            break
        c = c[1:-1].strip()
    parts, depth, cur = [], 0, ""
    k = 0
    while k < len(c):
        ch = c[k]
        depth += ch == "("
        depth -= ch == ")"
        if depth == 0 and c.startswith("&&", k):
            parts.append(cur.strip())
            cur, k = "", k + 2
            continue
        cur += ch
        k += 1
    parts.append(cur.strip())
    return parts

def no_input_if(c):
    return c is not None and any(re.fullmatch(r"child_rs\s*==\s*NULL", p)
                                 for p in conjuncts(c))

def input_if(c):
    return c is not None and re.match(r"\(?\s*child_rs\s*!=\s*NULL", c) is not None

def prev_if_cond(else_pos):
    """The condition of the if an else at else_pos belongs to."""
    j = else_pos - 1
    while j > fn_open and text[j].isspace():
        j -= 1
    if text[j] == "}":
        b = [b for b in blocks if b[1] == j]
        if not b:
            return None
        return cond_of(header(b[0][0])[1])
    if text[j] == ";":
        s = stmt_start(j)
        hm = re.match(r"\s*(?:else\s+)?if\s*\(", text[s:j])
        if hm is None:
            return None
        k, depth = s + hm.end() - 1, 0
        while k < j:
            depth += text[k] == "("
            depth -= text[k] == ")"
            if depth == 0:
                return text[s + hm.end():k]
            k += 1
    return None

def guard_kind(h, h_pos):
    """'none' for a no-input guard, 'input' for an input guard, else None."""
    c = cond_of(h)
    if no_input_if(c):
        return "none"
    if input_if(c):
        return "input"
    if re.match(r"^else\b", h):
        pc = prev_if_cond(h_pos + len(re.match(r"\s*", text[h_pos:]).group(0)))
        if input_if(pc):
            return "none"
        if no_input_if(pc):
            return "input"
    return None

def headers_around(pos):
    """Headers governing pos, innermost first: a brace-less if/else prefix
    of its own statement, then each enclosing block's header."""
    out = []
    s = stmt_start(pos)
    prefix = " ".join(text[s:pos].split())
    if re.match(r"^(?:else|if\s*\()", prefix):
        hm = re.match(r"^((?:else\s+)?(?:if\s*\(.*\))?)", prefix)
        out.append((hm.group(1).strip() or "else", s))
    for o, c in enclosing(pos):
        if o == fn_open:
            break
        hs, h = header(o)
        out.append((h, hs))
    return out

def under_no_input(pos):
    return any(guard_kind(h, hp) == "none" for h, hp in headers_around(pos))

bad = []

# input rows: pointers into child_rs and copies of them
alias = set()
for am in re.finditer(r"CypherExecRow\s*\*\s*(\w+)\s*=\s*&\s*child_rs->rows\[", body[fn_open:]):
    alias.add(am.group(1))
def is_input_expr(e):
    e = e.strip()
    return re.fullmatch(r"&\s*child_rs->rows\[[^\]]+\]", e) is not None or e in alias
changed = True
while changed:
    changed = False
    for cm in re.finditer(r"(?:CypherExecRow\s+)?(\w+)\s*=\s*cypher_row_copy\s*\(([^;]*)\)\s*;",
                          body[fn_open:]):
        if cm.group(1) not in alias and is_input_expr(cm.group(2)):
            alias.add(cm.group(1))
            changed = True

def constructions(var, pos):
    """How var reaching pos was made: its declaration's block, then every
    init or copy into it between the declaration and pos."""
    decls = [d for d in re.finditer(r"CypherExecRow\s+%s\b" % re.escape(var), body)
             if fn_open < d.start() < pos and
             any(b[0] < d.start() and pos < b[1] for b in enclosing(d.start()))]
    if not decls:
        return []
    d = decls[-1].start()
    seg = body[d:pos]
    out = []
    for km in re.finditer(r"cypher_row_init\s*\(\s*&\s*%s\s*," % re.escape(var), seg):
        out.append(("init", d + km.start(), None))
    for km in re.finditer(r"\b%s\s*=\s*cypher_row_copy\s*\(([^;]*)\)\s*;" % re.escape(var), seg):
        out.append(("copy", d + km.start(), km.group(1)))
    return out

# 1. the input is read before any row is answered
runs = [rm.start() for rm in re.finditer(r"cypher_exec_plan\s*\(\s*call->base\.child\s*,", body)
        if rm.start() > fn_open]
def run_scope(pos):
    for o, c in enclosing(pos):
        h = header(o)[1]
        if re.fullmatch(r"if\s*\(\s*call->base\.child(?:\s*!=\s*NULL)?\s*\)", h):
            continue
        return (o, c)
    return (fn_open, fn_close)
adds = [am for am in re.finditer(r"cypher_rs_add_row\s*\(\s*rs\s*,\s*([^)]*)\)", body)
        if am.start() > fn_open]
if not runs:
    bad.append(f"{EC}:{line0}: exec_call never runs its child plan")
for am in adds:
    p = am.start()
    if not any(r < p and run_scope(r)[0] < p < run_scope(r)[1] for r in runs):
        bad.append(f"{EC}:{line(p)}: a CALL answers a row before it runs its "
                   f"child plan (cypher_exec_plan(call->base.child, ...)): the "
                   f"input rows are never read")

# 2. a result row is an input row, or fresh only without input
for am in adds:
    arg = am.group(1).strip()
    if is_input_expr(arg):
        continue
    vm = re.fullmatch(r"&\s*(\w+)", arg)
    if vm is None:
        bad.append(f"{EC}:{line(am.start())}: a CALL result row ({arg}) is "
                   f"neither an input row nor a row made in exec_call")
        continue
    var = vm.group(1)
    made = constructions(var, am.start())
    decl_copy = re.search(r"CypherExecRow\s+%s\s*=\s*cypher_row_copy\s*\(([^;]*)\)\s*;"
                          % re.escape(var), body[fn_open:am.start()])
    if not made and decl_copy is None:
        bad.append(f"{EC}:{line(am.start())}: cannot tell how the CALL result "
                   f"row {var} is made")
    for kind, p, src in made:
        if kind == "init" and not under_no_input(p):
            bad.append(f"{EC}:{line(p)}: a CALL result row is made fresh "
                       f"(cypher_row_init) where there may be input rows: it "
                       f"drops the input row's variables")
        if kind == "copy" and not is_input_expr(src):
            bad.append(f"{EC}:{line(p)}: a CALL result row copies {src.strip()}, "
                       f"not an input row")

# 3. arguments are read from the input row
def path_of(pos):
    encl = [b for b in enclosing(pos) if b[0] != fn_open]
    if not encl:
        return "tail"
    o, c = encl[-1]
    hs, h = header(o)
    if guard_kind(h, hs) is not None:
        return "tail"
    return o
fresh_paths, input_paths = {}, set()
for em in re.finditer(r"cypher_eval_expr\s*\(\s*call->arg_exprs\[[^\]]*\]->ast_expr\s*,\s*([^,]*),",
                      body):
    p = em.start()
    if p < fn_open:
        continue
    r = em.group(1).strip()
    if is_input_expr(r) or (r.startswith("&") and r[1:].strip() in alias):
        input_paths.add(path_of(p))
        continue
    vm = re.fullmatch(r"&\s*(\w+)", r)
    made = constructions(vm.group(1), p) if vm else []
    inits = [q for kind, q, _ in made if kind == "init"]
    if vm is None or not inits or len(inits) != len(made):
        bad.append(f"{EC}:{line(p)}: procedure arguments are evaluated on {r}, "
                   f"neither an input row nor a fresh row")
        continue
    if not all(under_no_input(q) for q in inits) and not under_no_input(p):
        bad.append(f"{EC}:{line(p)}: procedure arguments are evaluated on a "
                   f"fresh row where there may be input rows: every input row "
                   f"would call with the same arguments")
        continue
    fresh_paths.setdefault(path_of(p), p)
for path, p in fresh_paths.items():
    if path not in input_paths:
        bad.append(f"{EC}:{line(p)}: this CALL path evaluates its arguments "
                   f"only for a call with no input; in a query each input row "
                   f"must call with its own arguments")

raw = open(EC, encoding="utf-8").read()

def function_span(src, name):
    """(start, open brace, close brace) of a function defined at column 0."""
    fm = re.search(r"^%s\s*\(" % re.escape(name), src, re.M)
    if fm is None:
        return None
    o = src.index("{", fm.end())
    depth, k = 0, o
    while k < len(src):
        depth += src[k] == "{"
        depth -= src[k] == "}"
        if depth == 0:
            break
        k += 1
    return (fm.start(), o, k)

# 4. a user procedure's arguments are coerced as values, on every call
co = function_span(text, "user_proc_coerce_arg")
if co is None:
    bad.append(f"{EC}: user_proc_coerce_arg is missing: a user procedure's "
               f"arguments are not coerced to their declared types")
else:
    cbody, craw = text[co[1]:co[2]], raw[co[1]:co[2]]
    if re.search(r"ast_expr|CYP_AST_", cbody):
        bad.append(f"{EC}:{line(co[0])}: user_proc_coerce_arg reads the "
                   f"argument's expression; it must judge the value")
    if "PDB.TypeError.InvalidArgumentType" not in craw or \
       not re.search(r"ereport\s*\(\s*ERROR", cbody):
        bad.append(f"{EC}:{line(co[0])}: user_proc_coerce_arg raises no "
                   f"TypeError (PDB.TypeError.InvalidArgumentType) for a "
                   f"value of the wrong type")
    if "numeric_trunc" not in cbody:
        bad.append(f"{EC}:{line(co[0])}: user_proc_coerce_arg does not "
                   f"truncate a float for an INTEGER argument")
up = re.search(r"\buser_proc_plan\b", body[fn_open:])
user_block = None
if up is not None:
    encl = [b for b in enclosing(fn_open + up.start()) if b[0] != fn_open]
    user_block = encl[-1] if encl else None
if user_block is None:
    bad.append(f"{EC}:{line0}: cannot find the user-procedure path in "
               f"exec_call (the block holding user_proc_plan)")
else:
    ub_o, ub_c = user_block
    n_evals = 0
    for em in re.finditer(r"(?:Datum\s+)?(\w+)\s*=\s*cypher_eval_expr\s*\(\s*call->arg_exprs\[",
                          text[ub_o:ub_c]):
        n_evals += 1
        var = em.group(1)
        at = ub_o + em.end()
        rest = text[text.index(";", at) + 1:ub_c]
        use = re.search(r"\b%s\b" % re.escape(var), rest)
        if use is None or not re.match(r"%s\s*=\s*user_proc_coerce_arg\s*\(" % re.escape(var),
                                       rest[use.start():]):
            bad.append(f"{EC}:{line(ub_o + em.start())}: a user procedure's "
                       f"argument ({var}) is used before it is coerced to its "
                       f"declared type (user_proc_coerce_arg)")
    if n_evals < 2:
        bad.append(f"{EC}:{line(ub_o)}: the user-procedure path evaluates its "
                   f"arguments in {n_evals} place(s); expected the call with no "
                   f"input and each input row")
    if not re.search(r"implicit_arg_vals\[\w+\]\s*=\s*user_proc_coerce_arg\s*\(",
                     text[ub_o:ub_c]):
        bad.append(f"{EC}:{line(ub_o)}: arguments read from the parameters "
                   f"(implicit_arg_vals) are not coerced to their declared types")

# 5. a user procedure with outputs needs YIELD in a query
PL = "src/query/cypher/cypher_planner.c"
pl = strip(open(PL, encoding="utf-8").read())
pc = function_span(pl, "plan_call")
if pc is None or not re.search(r"call->in_query\s*=\s*in_query\s*;", pl[pc[1]:pc[2]]):
    bad.append(f"{PL}: plan_call does not record whether the CALL stands "
               f"alone (call->in_query)")
if not re.search(r"plan_call\s*\(\s*p\s*,\s*\(\s*CypherAstCall\s*\*\s*\)\s*clause\s*,\s*current\s*,"
                 r"\s*\(\s*CypherAstCall\s*\*\s*\)\s*clause\s*!=\s*standalone_call\s*\)", pl):
    bad.append(f"{PL}: the CALL clause is not planned with in_query taken "
               f"from the standalone check (clause != standalone_call)")
rq = re.search(r"if\s*\(\s*call->in_query\s*&&\s*call->yield_count\s*==\s*0[^;{]*\)\s*"
               r"user_proc_require_yield\s*\(\s*call\s*\)\s*;", body[fn_open:])
general_runs = [r for r in runs if run_scope(r) == (fn_open, fn_close)]
if rq is None:
    bad.append(f"{EC}:{line0}: exec_call does not call user_proc_require_yield "
               f"for an in-query CALL without YIELD")
else:
    rp = fn_open + rq.start()
    if [b for b in enclosing(rp) if b[0] != fn_open] or \
       any(r < rp for r in general_runs):
        bad.append(f"{EC}:{line(rp)}: user_proc_require_yield is not called at "
                   f"the top of exec_call before the input is read: the refusal "
                   f"would depend on the input's rows")
ry = function_span(text, "user_proc_require_yield")
if ry is None or "cardinality(yield_names)" not in raw[ry[1]:ry[2]] or \
   "naming results implicitly" not in raw[ry[1]:ry[2]] or \
   not re.search(r"ereport\s*\(\s*ERROR", text[ry[1]:ry[2]]):
    bad.append(f"{EC}: user_proc_require_yield does not refuse a procedure "
               f"whose catalog row declares outputs (cardinality(yield_names))")

# 6. a user procedure answers only its declared outputs
for m in re.finditer(r"\.values\s*\[[^\]]*\]\s*=\s*body_elems\s*\[", body[fn_open:]):
    bad.append(f"{EC}:{line(fn_open + m.start())}: a user procedure's whole body row "
               f"is answered as a value; answer its declared outputs only")
if "array_to_json(yield_names)" not in raw[fn_open:fn_close] or \
   not re.search(r"make_jsonb_map\s*\(\s*\(\s*const\s+char\s*\*\*\s*\)\s*declared_outputs\s*,",
                 body[fn_open:]):
    bad.append(f"{EC}:{line0}: a standalone user-procedure row is not built from the "
               f"catalog's declared outputs (yield_names -> declared_outputs -> "
               f"make_jsonb_map)")

if bad:
    print("check-procedure-call-rows: a procedure CALL could answer without "
          "its input rows, their arguments or its checks:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print(f"check-procedure-call-rows: OK ({len(adds)} result rows, {len(runs)} "
      f"child runs in exec_call)")
PY
