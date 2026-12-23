#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-c-sql-interpolation.sh -- every %s the C code formats into SQL text
# is quoted, or built only from quoted and fixed text, or is listed below
# with the reason it is safe.
#
# THE CLASS
#
# The engine builds SQL with appendStringInfo, psprintf and snprintf and
# runs it through SPI.  A %s whose value is a name or a value that reached
# the engine from a query, a parameter, a catalog row or a setting, and
# went in without quote_identifier or quote_literal_cstr, lets that text
# rewrite the statement.  A grep for such calls (the old `make audit`
# section) sees one line at a time, skips any line that mentions a quoting
# function, and stops at twenty, so it cannot say that none is left.
#
# THE RULE
#
# In every tracked C file under src/ and enterprise/src/, each %s of a
# format that holds SQL (an SQL keyword in the format text, macros of
# string literals expanded, every branch of a ?: format) has an argument
# the analysis proves safe, or the site is on ALLOW with its reason.  Safe
# means, recursively:
#   - a string literal, NULL, a number, a char literal, or a ?: of safe
#     branches; an element of an array initialized with literals only;
#   - a call of a quoting function (QUOTERS), of a function of the tree
#     every return of which is safe, of psprintf with a safe format, of
#     pstrdup of a safe value, or a number printed by numeric_out and the
#     like;
#   - a local variable every assignment of which is safe (a parameter:
#     and every call of the function passes a safe argument; a char array
#     never assigned: every function it is handed to writes it safely);
#     a variable checked by a validator (VALIDATORS);
#   - the text of a StringInfo every append to which is safe, through the
#     functions it is handed to and the pointers that hold its address (a
#     parameter's: and every caller's buffer);
#   - a struct field every assignment of which, anywhere in the tree, is
#     safe (fields are told apart by name only);
#   - one of the trusted sources (TRUSTED), each the input of a feature
#     whose contract is to run SQL its user wrote, with the check it
#     passes.
# The analysis reads functions flow-insensitively and to a fixpoint over
# the whole tree.  It does not follow function pointers (a function whose
# name is taken has callers it cannot see: its parameters are not safe)
# and does not know what a value means: a site safe because of a
# condition (a kind flag that selects which values reach it) is listed.
#
# ALLOW, QUOTERS, FIXED_NAMES, VALIDATORS and TRUSTED only shrink: an
# entry nothing uses any more fails as stale.
#
# The finding names the file, the line, the function and the argument;
# C_SQL_EXPLAIN=1 adds the chain of assignments and calls behind it.
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys, collections, os

def strip_c(src):
    tok = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|/\*.*?\*/|//[^\n]*', re.S)
    def keep(m):
        t = m.group(0)
        if t.startswith("/*"):
            return "\n" * t.count("\n")
        return "" if t.startswith("//") else t
    return tok.sub(keep, src)

def close_at(s, i, op="(", cl=")"):
    d, j = 0, i
    while j < len(s):
        c = s[j]
        if c in "\"'":
            q = c; j += 1
            while j < len(s) and s[j] != q:
                j += 2 if s[j] == "\\" else 1
        elif c == op: d += 1
        elif c == cl:
            d -= 1
            if d == 0: return j
        j += 1
    return len(s)

def split_top(s, sep=","):
    out, d, cur, j = [], 0, 0, 0
    while j < len(s):
        c = s[j]
        if c in "\"'":
            q = c; j += 1
            while j < len(s) and s[j] != q:
                j += 2 if s[j] == "\\" else 1
        elif c in "([{": d += 1
        elif c in ")]}": d -= 1
        elif c == sep and d == 0:
            out.append(s[cur:j]); cur = j + 1
        j += 1
    out.append(s[cur:])
    return [x.strip() for x in out] if any(x.strip() for x in out) else []

def args_of(s, open_at):
    return split_top(s[open_at + 1:close_at(s, open_at)])

def stmt_end(s, i):
    d, j = 0, i
    while j < len(s):
        c = s[j]
        if c in "\"'":
            q = c; j += 1
            while j < len(s) and s[j] != q:
                j += 2 if s[j] == "\\" else 1
        elif c in "([{": d += 1
        elif c in ")]}":
            d -= 1
            if d < 0: return j
        elif c == ";" and d == 0: return j
        j += 1
    return j

FUNC = re.compile(r"^(?:static\s+)?(?:inline\s+)?(?:pg_noinline\s+)?[A-Za-z_][\w\s\*]*?[\s\*]([a-z_][a-z0-9_]*)\s*\(([^;{}]*?)\)\s*\{", re.M | re.S | re.I)

class Fn:
    pass

def parse(files):
    fns = []
    for f in files:
        src = strip_c(open(f, errors="replace").read())
        for m in FUNC.finditer(src):
            if m.group(1) in ("if", "while", "for", "switch", "return", "sizeof"):
                continue
            ob = m.end() - 1
            cb = close_at(src, ob, "{", "}")
            fn = Fn()
            fn.file, fn.name = f, m.group(1)
            fn.line = src.count("\n", 0, m.start(1)) + 1
            fn.static = bool(re.match(r"\s*static\b", m.group(0)))
            fn.body = src[ob + 1:cb]
            fn.boff = ob + 1
            fn.src = src
            ps = []
            for p in split_top(m.group(2)):
                mm = re.search(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*$", p)
                ps.append((mm.group(1) if mm and p not in ("void",) else None, p))
            fn.params = ps
            fns.append(fn)
    return fns

QUOTERS = {}   # filled from the table below
APPENDS = {"appendStringInfo", "appendStringInfoString", "appendStringInfoChar",
           "appendStringInfoSpaces", "appendBinaryStringInfo", "appendStringInfoCharMacro"}
BUF_NEUTRAL = {"initStringInfo", "resetStringInfo", "pfree", "enlargeStringInfo",
               "destroyStringInfo", "SPI_execute", "SPI_exec", "SPI_prepare", "SPI_execute_with_args",
               "SPI_prepare_cursor", "SPI_execute_extended", "SPI_cursor_open_with_args", "elog",
               "ereport", "errmsg", "errdetail", "errhint", "pstrdup", "strlen", "strcmp", "strstr",
               "strncmp", "memcpy", "pg_strcasecmp", "SPI_prepare_params", "SPI_cursor_parse_open",
               "makeStringInfo", "Assert", "pnstrdup", "cstring_to_text", "cstring_to_text_with_len"}
READERS = {"strlen", "strcmp", "strncmp", "pg_strcasecmp", "pg_strncasecmp", "strchr", "strrchr",
           "strstr", "psprintf", "pstrdup", "pnstrdup", "elog", "ereport", "errmsg", "errdetail",
           "errhint", "quote_identifier", "quote_literal_cstr", "pfree", "Assert", "sizeof",
           "cstring_to_text", "CStringGetTextDatum", "CStringGetDatum", "hash_search",
           "hash_bytes", "atoi", "strtol", "namestrcpy"}
SPEC = re.compile(r"%(?:%|[-+ #0]*(\*|\d+)?(?:\.(\*|\d+))?(?:hh|h|ll|l|z|j|t|L)?([diouxXeEfgGcspn]))")
FMTMAC = {"INT64_FORMAT": "%ld", "UINT64_FORMAT": "%lu"}
LITSEQ = re.compile(r'\s*(?:"(?:\\.|[^"\\])*"\s*)+')
SQLKW = re.compile(r"\b(SELECT|INSERT|UPDATE|DELETE|FROM|WHERE|JOIN|CREATE|DROP|ALTER|TRUNCATE|"
                   r"VALUES|RETURNING|ORDER BY|GROUP BY|LIMIT|AND|OR|NOT|EXISTS|UNION|WITH|SET|"
                   r"CALL|EXECUTE|GRANT|REVOKE|COPY|LOCK|ANY|IN|AS|ON|IS|NULL|CASE|WHEN|THEN|ELSE|"
                   r"END|LATERAL|COALESCE|OPERATOR|ARRAY|CAST)\b")

def fmt_text(e):
    out = ""
    e = expand(e)
    while e.strip().startswith("(") and close_at(e.strip(), 0) == len(e.strip()) - 1:
        e = e.strip()[1:-1]
    for tok in re.finditer(r'"(?:\\.|[^"\\])*"|[A-Za-z_]\w*|\S', e.strip()):
        s = tok.group(0)
        if s.startswith('"'):
            out += s[1:-1]
        elif s in FMTMAC:
            out += FMTMAC[s]
        else:
            return None
    return out

def fmt_choices(e):
    """The format strings e can be: one, or each branch of a ?: of them."""
    e = expand(e).strip()
    while e.startswith("(") and close_at(e, 0) == len(e) - 1:
        e = e[1:-1].strip()
    q = ternary(e)
    if q:
        a, b = fmt_choices(q[1]), fmt_choices(q[2])
        return a + b if a and b else []
    f = fmt_text(e)
    return [f] if f is not None else []

def fmt_slots(fmt, args):
    """(conversion, argument) for each conversion of fmt."""
    out, ai = [], 0
    for s in SPEC.finditer(fmt):
        if s.group(0) == "%%":
            continue
        if s.group(1) == "*": ai += 1
        if s.group(2) == "*": ai += 1
        out.append((s.group(3), args[ai] if ai < len(args) else None))
        ai += 1
    return out

MACROS = {}

def load_macros(paths):
    for f in paths:
        src = strip_c(open(f, errors="replace").read()).replace("\\\n", " ")
        for m in re.finditer(r"^[ \t]*#[ \t]*define[ \t]+([A-Za-z_]\w*)(\([^)]*\))?[ \t]*(.*)$", src, re.M):
            params = [x.strip() for x in m.group(2)[1:-1].split(",")] if m.group(2) else None
            MACROS.setdefault(m.group(1), []).append((params, m.group(3).strip()))

def expand(e, depth=0):
    if depth > 4:
        return e
    out, i = [], 0
    for m in re.finditer(r"(?<![\w.>\"])([A-Z_][A-Z0-9_]*)\b", e):
        name = m.group(1)
        defs = MACROS.get(name)
        if not defs or len({d[1] for d in defs}) != 1:
            continue
        params, body = defs[0]
        if params is None:
            if not body:
                continue
            out.append(e[i:m.start()]); out.append("(" + body + ")"); i = m.end()
        else:
            j = m.end()
            while j < len(e) and e[j].isspace():
                j += 1
            if j >= len(e) or e[j] != "(":
                continue
            if m.start() < i:
                continue
            a = args_of(e, j)
            b = body
            for pn, av in zip(params, a):
                b = re.sub(r"(?<!\w)%s(?!\w)" % re.escape(pn), lambda _m, av=av: "(" + av + ")", b)
            out.append(e[i:m.start()]); out.append("(" + b + ")"); i = close_at(e, j) + 1
    out.append(e[i:])
    r = "".join(out)
    while True:
        r2 = re.sub(r'(?<![\w)\]\s])(\s*)\(\s*((?:"(?:\\.|[^"\\])*"\s*)+)\)', r"\1\2", r)
        if r2 == r:
            break
        r = r2
    return r if r == e else expand(r, depth + 1)

class Index:
    def __init__(self, fns):
        self.fns = fns
        self.by_name = collections.defaultdict(list)
        for F in fns:
            self.by_name[F.name].append(F)
        names = set(self.by_name)
        callre = re.compile(r"(?<![\w.>])([A-Za-z_]\w*)\s*\(")
        self.callers = collections.defaultdict(list)    # F -> [(G, args)]
        self.addr_taken = set()
        for G in fns:
            G.blank = re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', lambda m: m.group(0)[0] + " " * (len(m.group(0)) - 2) + m.group(0)[-1], G.body)
            G.assigns = collections.defaultdict(list)
            for m in re.finditer(r"(?<![\w.>\]])([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*=(?!=)", G.blank):
                j = stmt_end(G.body, m.end())
                parts = split_top(G.body[m.end():j])
                G.assigns[m.group(1)].append(parts[0] if parts else "")
            G.amp = set(re.findall(r"(?<![&\w)\]\s])\s*(?<!&)&(?!&)\s*([A-Za-z_]\w*)\b(?!\s*(?:\.|->|\[))", G.blank))
            G.sinfo, G.sinfo_ptr = set(), set()
            for m in re.finditer(r"\bStringInfo(Data)?\s+(?=[\*A-Za-z_])", G.blank):
                j = stmt_end(G.body, m.end())
                for d in split_top(G.body[m.end():j]):
                    dm = re.match(r"\s*(\*?)\s*([A-Za-z_]\w*)", d)
                    if dm:
                        G.sinfo.add(dm.group(2))
                        if not m.group(1) or dm.group(1):
                            G.sinfo_ptr.add(dm.group(2))
            for k, (pn, pt) in enumerate(G.params):
                if pn and re.search(r"\bStringInfo(?:Data)?\b", pt):
                    G.sinfo.add(pn); G.sinfo_ptr.add(pn)
            G.field_rhs = [G.body[m.end():stmt_end(G.body, m.end())]
                           for m in re.finditer(r"(?:->|\.)\s*[A-Za-z_]\w*\s*(?:\[[^\]]*\])?\s*=(?!=)", G.blank)]
            G.pidx = {pn: k for k, (pn, pt) in enumerate(G.params) if pn}
            G.calls = []
            for m in callre.finditer(G.blank):
                n = m.group(1)
                if n in ("if", "while", "for", "switch", "return", "sizeof"):
                    continue
                a = args_of(G.body, m.end() - 1)
                defs = MACROS.get(n)
                if defs and defs[0][0] is not None and len({d[1] for d in defs}) == 1:
                    # a function-like macro: the calls its expansion makes
                    text = expand(G.body[m.start():close_at(G.body, m.end() - 1) + 1])
                    for im in callre.finditer(text):
                        if im.group(1) not in MACROS:
                            G.calls.append((im.group(1), args_of(text, im.end() - 1), m.start()))
                    continue
                G.calls.append((n, a, m.start()))
            G.returns = [G.body[m.end():stmt_end(G.body, m.end())].strip()
                         for m in re.finditer(r"\breturn\b", G.blank)]
        for G in fns:
            for n, a, pos in G.calls:
                for F in self.resolve(n, G):
                    self.callers[F].append((G, a))
            # a function named other than in a call: its callers are unknown
            for m in re.finditer(r"(?<![\w.>])([A-Za-z_]\w*)\b(?!\s*\()", G.blank):
                if m.group(1) in names:
                    for F in self.resolve(m.group(1), G):
                        self.addr_taken.add(F)
        self.field_assigns = collections.defaultdict(list)   # field -> [(G, rhs)]
        self.field_elems = collections.defaultdict(list)     # field[i] -> [(G, rhs)]
        for G in fns:
            for m in re.finditer(r"(?:->|\.)\s*([A-Za-z_]\w*)\s*(\[[^\]]*\])?\s*=(?!=)", G.blank):
                j = stmt_end(G.body, m.end())
                parts = split_top(G.body[m.end():j])
                rhs = parts[0] if parts else ""
                if m.group(2):
                    self.field_elems[m.group(1)].append((G, rhs))
                else:
                    self.field_assigns[m.group(1)].append((G, rhs))
            for n, a, pos in G.calls:
                if n in ("strlcpy", "strncpy", "strcpy", "memcpy", "snprintf") and a:
                    fm = re.search(r"(?:->|\.)\s*([A-Za-z_]\w*)\s*$", a[0])
                    if fm:
                        rhs = ("psprintf(" + ", ".join(a[2:]) + ")") if n == "snprintf" else (a[1] if len(a) > 1 else "")
                        self.field_assigns[fm.group(1)].append((G, rhs))
                    vm = re.fullmatch(r"([A-Za-z_]\w*)", a[0].strip())
                    if vm:
                        rhs = ("psprintf(" + ", ".join(a[2:]) + ")") if n == "snprintf" else (a[1] if len(a) > 1 else "")
                        G.assigns[vm.group(1)].append(rhs)

    def resolve(self, name, G):
        c = self.by_name.get(name, [])
        same = [F for F in c if F.file == G.file]
        return same or [F for F in c if not F.static]

def no_calls(e):
    """e with every call's argument list taken out (an argument handed to
    a call is the call's, not an alias of the value assigned)."""
    out, i = [], 0
    for m in re.finditer(r"[A-Za-z_]\w*\s*\(", e):
        if m.start() < i:
            continue
        out.append(e[i:m.end()])
        i = close_at(e, m.end() - 1)
    out.append(e[i:])
    return "".join(out)

def ternary(e):
    """(condition, then, else) of a top-level ?: expression, or None."""
    d, j, qpos = 0, 0, None
    nest = 0
    while j < len(e):
        c = e[j]
        if c in "\"'":
            q = c; j += 1
            while j < len(e) and e[j] != q:
                j += 2 if e[j] == "\\" else 1
        elif c in "([{": d += 1
        elif c in ")]}": d -= 1
        elif d == 0 and c == "?":
            if qpos is None:
                qpos = j
            else:
                nest += 1
        elif d == 0 and c == ":" and qpos is not None:
            if nest == 0:
                return e[:qpos], e[qpos + 1:j], e[j + 1:]
            nest -= 1
        j += 1
    return None

class Ana:
    def __init__(self, idx, extra_quoters=(), fixed=()):
        self.idx = idx
        self.quoters = set(QUOTERS) | set(extra_quoters)
        self.fixed = set(fixed)
        self.ret = collections.defaultdict(lambda: True)
        self.pin = collections.defaultdict(lambda: True)     # (F,k) callers pass safe text
        self.bw = collections.defaultdict(lambda: True)      # (F,k) F writes param buffer safely
        self.bin = collections.defaultdict(lambda: True)     # (F,k) callers pass safe buffers
        self.fld = collections.defaultdict(lambda: True)     # field name: every assignment safe
        self.fel = collections.defaultdict(lambda: True)     # field name: every element safe
        self.validators = set()
        self.trusted_calls, self.trusted_fields, self.trusted_globals = set(), set(), set()
        self.used = set()
        self.outw = collections.defaultdict(lambda: True)    # (F,k) F writes its char* param safely

    def reset_memo(self):
        self.vm, self.bm, self.literal_arrays, self.inits = {}, {}, {}, {}

    def safe(self, e, F, why=None):
        if e is None:
            return False
        e = expand(e.strip())
        while True:
            m = re.match(r"\(\s*(?:const\s+)?(?:unsigned\s+)?[A-Za-z_]\w*(?:\s*\*)*\s*\)\s*(?=\S)", e)
            if m and not re.match(r"\(\s*[A-Za-z_]\w*\s*\)\s*$", e):
                e = e[m.end():].strip(); continue
            if e.startswith("(") and close_at(e, 0) == len(e) - 1:
                e = e[1:-1].strip(); continue
            break
        if not e:
            return False
        if LITSEQ.fullmatch(e) or e == "NULL" or re.fullmatch(r"-?\d+|'(?:\\.|[^'\\])'", e):
            return True
        cm = split_top(e, ",")
        if len(cm) > 1:
            last = cm[-1].strip()
            while last.startswith("(") and close_at(last, 0) == len(last) - 1:
                last = last[1:-1].strip()
            for piece in cm[:-1]:
                pm = re.fullmatch(r"\(?\s*snprintf\s*(\(.*\))\s*\)?", piece.strip(), re.S)
                if not pm:
                    return False
                pa = args_of(piece.strip().lstrip("(").strip(), piece.strip().lstrip("(").strip().index("("))
                if not pa or pa[0].strip("() ") != last or not self.fmt_safe(pa, 2, F):
                    return False
            return True
        q = ternary(e)
        if q:
            return self.safe(q[1], F) and self.safe(q[2], F)
        if re.fullmatch(r"DatumGetCString\s*\(\s*DirectFunctionCall1\s*\(\s*(?:numeric_out|int8out|int4out|int2out|float8out|float4out|boolout|oidout)\s*,.*\)\s*\)", e, re.S):
            return True
        m = re.fullmatch(r"([A-Za-z_]\w*)\s*(\(.*\))", e, re.S)
        if m and close_at(e, m.start(2)) == len(e) - 1:
            n = m.group(1)
            a = args_of(e, m.start(2))
            if n in self.quoters or n in self.fixed:
                return True
            if n in self.trusted_calls:
                self.used.add(n)
                return True
            if n == "psprintf":
                return self.fmt_safe(a, 0, F)
            if n in ("pstrdup", "pnstrdup"):
                return bool(a) and self.safe(a[0], F)
            cands = self.idx.resolve(n, F)
            return bool(cands) and all(self.ret[C] for C in cands)
        m = re.fullmatch(r"([A-Za-z_]\w*)\s*(?:\.|->)\s*data(?:\s*\+\s*(?:[^\"?:]+|strlen\s*\(\s*\"[^\"]*\"\s*\)))?", e, re.S)
        if m:
            return self.buf_safe(F, m.group(1))
        m = re.fullmatch(r"([A-Za-z_]\w*)\s*\[[^\[\]]*\]", e)
        if m and self.literal_array(F, m.group(1)):
            return True
        m = re.fullmatch(r"[A-Za-z_][\w\s\.\->\[\]]*(?:->|\.)\s*([A-Za-z_]\w*)\s*\[[^\[\]]*\]", e)
        if m and m.group(1) in self.trusted_fields:
            self.used.add(m.group(1))
            return True
        if m and (m.group(1) in self.idx.field_elems or m.group(1) in self.idx.field_assigns):
            return self.fel[m.group(1)]
        m = re.fullmatch(r"[A-Za-z_][\w\s\.\->\[\]]*(?:->|\.)\s*([A-Za-z_]\w*)", e)
        if m and m.group(1) in self.trusted_fields:
            self.used.add(m.group(1))
            return True
        if m and m.group(1) != "data" and m.group(1) in self.idx.field_assigns:
            return self.fld[m.group(1)]
        if re.fullmatch(r"[A-Za-z_]\w*", e):
            return self.var_safe(F, e)
        return False

    def fmt_safe(self, a, i, F):
        if len(a) <= i:
            return False
        fmts = fmt_choices(a[i])
        if not fmts:
            return False
        return all(c != "s" or self.safe(x, F) for fmt in fmts for c, x in fmt_slots(fmt, a[i + 1:]))

    def var_safe(self, F, v):
        key = (id(F), v)
        if key in self.vm:
            return self.vm[key]
        self.vm[key] = True
        ok = True
        if any(re.search(r"\b%s\s*\(\s*%s\s*[,)]" % (vf, re.escape(v)), F.body) for vf in self.validators):
            ok = True
        elif v in F.sinfo or v in F.amp:
            ok = False
        elif v in self.trusted_globals and v not in F.assigns and v not in F.pidx:
            self.used.add(v)
            ok = True
        elif v not in F.assigns and v not in F.pidx:
            ok = self.filled_safely(F, v)
        else:
            ok = all(self.safe(r, F) for r in F.assigns.get(v, []))
            if ok and v in F.pidx:
                ok = self.pin[(F, F.pidx[v])]
        self.vm[key] = ok
        return ok

    def literal_array(self, F, v):
        """An array declared with an initializer of string literals only,
        in the function or at file scope, and assigned nowhere else.  The
        answer is the same each time it is asked (a function's text and
        assignments are fixed once parsed), so it is worked out once."""
        key = (id(F), v)
        if key not in self.literal_arrays:
            self.literal_arrays[key] = self.literal_array_uncached(F, v)
        return self.literal_arrays[key]

    def array_inits(self, text):
        """Where each array initializer in a text opens: name -> the offset
        just past its brace, in order.  The lookahead finds a match at
        every word start, overlapping ones included."""
        got = self.inits.get(id(text))
        if got is None or got[0] is not text:
            found = {}
            for m in re.finditer(r"\b(?=((\w+)\s*\[[^\]]*\]\s*=\s*\{))", text):
                found.setdefault(m.group(2), []).append(m.start() + len(m.group(1)))
            got = (text, found)
            self.inits[id(text)] = got
        return got[1]

    def literal_array_uncached(self, F, v):
        for text in (F.blank, F.src):
            for end in self.array_inits(text).get(v, ())[:1]:
                body = (F.body if text is F.blank else F.src)[end:close_at(text, end - 1, "{", "}")]
                if all(LITSEQ.fullmatch(x) for x in split_top(body) if x):
                    others = [r for r in F.assigns.get(v, []) if not r.strip().startswith("{")]
                    return not others
                return False
        return False

    def filled_safely(self, F, v):
        """A char array never assigned: written only by the callees it is
        passed to, each of which writes its parameter safely."""
        passed = False
        for n, a, pos in F.calls:
            ks = [k for k, x in enumerate(a) if x.strip() == v]
            if not ks or n in READERS:
                continue
            if n in APPENDS and ks != [0]:
                continue
            cands = self.idx.resolve(n, F)
            if not cands:
                return False
            for C in cands:
                for k in ks:
                    if not self.outw[(C, k)]:
                        return False
            passed = True
        return passed

    def filled_safely_param(self, F, pn):
        for n, a, pos in F.calls:
            ks = [k for k, x in enumerate(a) if x.strip() == pn]
            if not ks or n in READERS or n in ("snprintf", "strlcpy", "strncpy", "strcpy") and ks == [0]:
                continue
            if n in APPENDS and ks != [0]:
                continue
            cands = self.idx.resolve(n, F)
            if not cands:
                return False
            if not all(self.outw[(C, k)] for C in cands for k in ks):
                return False
        return True

    def buf_writes(self, F, b, seen=None):
        seen = seen or set()
        seen.add(b)
        amp = re.compile(r"&\s*%s\b(?!\s*(?:\.|->))" % re.escape(b))
        # the buffer reached through another name: a pointer assigned its
        # address writes it too; a field holding its address is unknown
        for v, rhss in F.assigns.items():
            if any(amp.search(no_calls(r)) for r in rhss) and v not in seen:
                if v not in F.sinfo or not self.buf_writes(F, v, seen):
                    return False
        if any(amp.search(no_calls(r)) for r in F.field_rhs):
            return False
        for n, a, pos in F.calls:
            if not a:
                continue
            refs = [k for k, x in enumerate(a) if re.fullmatch(r"&?\s*%s" % re.escape(b), x)]
            if not refs:
                continue
            if n in APPENDS and refs == [0]:
                if n == "appendStringInfo":
                    if not self.fmt_safe(a, 1, F): return False
                elif n in ("appendStringInfoString", "appendBinaryStringInfo"):
                    if not self.safe(a[1] if len(a) > 1 else None, F): return False
                continue
            if n in BUF_NEUTRAL:
                continue
            cands = self.idx.resolve(n, F)
            if not cands:
                return False
            for C in cands:
                for k in refs:
                    if not self.bw[(C, k)]:
                        return False
        return True

    def buf_safe(self, F, b):
        key = (id(F), b)
        if key in self.bm:
            return self.bm[key]
        self.bm[key] = True
        ok = b in F.sinfo and self.buf_writes(F, b)
        if ok and b in F.pidx:
            ok = self.bin[(F, F.pidx[b])]
        if ok and b in F.sinfo_ptr and b not in F.pidx:
            ok = all(re.fullmatch(r"makeStringInfo\s*\(\s*\)|NULL", r.strip()) for r in F.assigns.get(b, []))
        self.bm[key] = ok
        return ok

    def run(self):
        while True:
            self.reset_memo()
            changed = False
            for F in self.idx.fns:
                r = all(self.safe(x, F) for x in F.returns if x)
                if r != self.ret[F]:
                    self.ret[F] = r; changed = True
                for k, (pn, pt) in enumerate(F.params):
                    if not pn:
                        continue
                    if pn in F.sinfo:
                        w = self.buf_writes(F, pn)
                        if w != self.bw[(F, k)]:
                            self.bw[(F, k)] = w; changed = True
                        i = F not in self.idx.addr_taken and all(
                            k < len(a) and self.buf_safe(G, re.sub(r"^&\s*", "", a[k]))
                            if re.fullmatch(r"&?\s*[A-Za-z_]\w*", a[k] if k < len(a) else "") else False
                            for G, a in self.idx.callers[F])
                        if i != self.bin[(F, k)]:
                            self.bin[(F, k)] = i; changed = True
                    elif re.search(r"\bchar\s*\*", pt):
                        i = F not in self.idx.addr_taken and all(
                            k < len(a) and self.safe(a[k], G) for G, a in self.idx.callers[F])
                        if i != self.pin[(F, k)]:
                            self.pin[(F, k)] = i; changed = True
                        o = all(self.safe(r, F) for r in F.assigns.get(pn, [])) and \
                            (pn not in F.assigns or True) and self.filled_safely_param(F, pn)
                        if o != self.outw[(F, k)]:
                            self.outw[(F, k)] = o; changed = True
            for fld in set(self.idx.field_elems) | set(self.idx.field_assigns):
                r = all(self.safe(rhs, G) for G, rhs in self.idx.field_elems.get(fld, [])) and all(
                    re.match(r"\s*(?:\(\s*[\w\s\*]+\)\s*)?(?:palloc\w*|repalloc\w*|NULL\b)", rhs)
                    or re.fullmatch(r"\s*[A-Za-z_]\w*\s*", rhs) and self.literal_array(G, rhs.strip())
                    for G, rhs in self.idx.field_assigns.get(fld, []))
                if r != self.fel[fld]:
                    self.fel[fld] = r; changed = True
            for fld, lst in self.idx.field_assigns.items():
                r = all(self.safe(rhs, G) for G, rhs in lst)
                if r != self.fld[fld]:
                    self.fld[fld] = r; changed = True
            if not changed:
                break
        self.reset_memo()

    def findings(self):
        out = []
        for F in self.idx.fns:
            for n, a, pos in F.calls:
                k = {"appendStringInfo": 1, "psprintf": 0, "snprintf": 2}.get(n)
                if k is None or len(a) <= k:
                    continue
                fmts = [f for f in fmt_choices(a[k]) if SQLKW.search(f)]
                for c, x in [cx for f in fmts for cx in fmt_slots(f, a[k + 1:])]:
                    if c == "s" and not self.safe(x, F):
                        line = F.src.count("\n", 0, F.boff + pos) + 1
                        out.append((F.file, line, F.name, re.sub(r"\s+", " ", x or "?")))
        return out


# --------------------------------------------------------------------------
# What the analysis takes on trust, each with its reason.
# --------------------------------------------------------------------------

# PostgreSQL's functions whose result is quoted for SQL.  A function of the
# tree is not listed: the analysis proves it from its returns.
QUOTERS = {
    "quote_identifier": "an identifier, double-quoted when it needs it",
    "quote_literal_cstr": "a string literal, quotes and backslashes escaped",
    "quote_qualified_identifier": "schema.name, each part through quote_identifier",
    "format_type_be": "a type name as SQL writes it, each name part quoted",
    "format_type_be_qualified": "the same, schema-qualified",
}

# Functions returning a name that is not quoted but cannot be chosen: the
# value is fixed by the server or the extension, never by a session.
FIXED_NAMES = {
    "lc_schema": "the extension's schema from pg_extension; plexaridb.control "
                 "sets relocatable = false and schema = plexaridb, so it is "
                 "always plexaridb (label_counts.c)",
}

# Validators: after validator(x), x holds only the characters named.
VALIDATORS = {
    "validate_subgraph_name": "letters, digits and underscore, 1-43 characters (subgraph.c)",
    "validate_mapped_action": "one of five fixed action names (mapped_graph_owner.c)",
}

# Inputs of features whose contract is to run SQL their user wrote, and
# the check each passes before it is placed into the engine's SQL.
TRUSTED_CALLS = {
    "cypher_raw_sql_text": "the text of a pdb_sql(...) marker: cypher_sql_text_checked "
                           "admits one SELECT, under the scoped policy in a restricted "
                           "session (check-function-policy.sh places it in parentheses)",
}
TRUSTED_FIELDS = {
    "acl_node_predicate": "plexaridb.acl_node_predicate (PGC_SUSET: a superuser's "
                          "setting), checked by scope_check_predicate, and the tenant "
                          "predicate built with quote_literal_cstr",
    "acl_edge_predicate": "plexaridb.acl_edge_predicate (PGC_SUSET), checked by "
                          "scope_check_predicate",
}
TRUSTED_GLOBALS = {
    "plexaridb_acl_node_predicate": "the PGC_SUSET setting behind acl_node_predicate",
    "plexaridb_acl_edge_predicate": "the PGC_SUSET setting behind acl_edge_predicate",
}

# Sites the analysis cannot prove, each read: (file, function, argument).
SCOPE = ("the session's scope clause (cypher_scope_clause and its callees): column names "
         "from quote_identifier (scope_rel_columns) and the PGC_SUSET acl predicates; the "
         "analysis cannot tell scope_rel_columns' cols field from other structs' cols")
EXACT = ("kind 'b' is passed only with \"true\" or \"false\" (every caller of "
         "append_exact_cmp_sql and append_exact_prop_cmp_sql, and subq_scalar_of_value / "
         "subq_operand_scalar); kinds 's' and 'n' go through quote_literal_cstr")
PRINTER = "a printout of the tree for pdb_cypher_parse's rows, never run as SQL"
MESSAGE = "the text of an error message, never run as SQL"
ALLOW = {
    ("src/engine/algorithms/apoc/apoc_do.c", "exec_query_to_json_strs", "query_str"):
        "apoc.do.when / apoc.do.case run their caller's SQL by contract; they are "
        "withheld from PUBLIC (check-sql-text-runners.sh, SQL_TEXT)",
    ("src/engine/storage/acl_traversal.c", "acl_probe_plan", "clause"): SCOPE,
    ("src/engine/storage/acl_traversal.c", "pdb_acl_accessible_nodes", "edge_clause"): SCOPE,
    ("src/engine/storage/acl_traversal.c", "pdb_acl_accessible_nodes", "node_clause"): SCOPE,
    ("src/engine/storage/mapped_graph_register.c", "drop_secondary_indexes", "names[i]"):
        "indexrelid::regclass::text, which regclassout quotes (and qualifies when the "
        "index is not on the search path)",
    ("src/query/cypher/cypher_exec.c", "cypher_check_allowed_operations",
     "call_shown_name((const CypherPlanCall *) denied)"): MESSAGE,
    ("src/query/cypher/cypher_exec.c", "scan_anti_join_audit", "scan_sql"): SCOPE,
    ("src/query/cypher/cypher_exec_agg.c", "try_aggregate_pushdown", "node_join"): SCOPE,
    ("src/query/cypher/cypher_exec_helpers.c", "append_pushed_where_leaf", "term"):
        "the comparison this function has just written into the same buffer, every "
        "value in it quoted as it was written, taken back out to be wrapped",
    ("src/query/cypher/cypher_exec_helpers.c", "append_exact_cmp_sql", "qv"): EXACT,
    ("src/query/cypher/cypher_exec_helpers.c", "append_exact_cmp_sql", "valtxt"): EXACT,
    ("src/query/cypher/cypher_exec_helpers.c", "append_exact_eq_sql", "value_sql"): EXACT,
    ("src/query/cypher/cypher_exec_helpers.c", "scope_append_row_predicate", "c->cols[i]"):
        "scope_rel_columns fills cols with quote_identifier(attname); the analysis "
        "joins it with other structs' cols fields",
    ("src/query/cypher/cypher_exec_traverse.c", "build_split_closure_sql", "bwd.data"): SCOPE,
    ("src/query/cypher/cypher_exec_traverse.c", "build_split_closure_sql", "fwd.data"): SCOPE,
    ("src/query/cypher/cypher_exec_traverse.c", "try_multihop_collapse", "last_dst_col"):
        "a char[32] written by snprintf(\"e%d.%s\") with a fixed column; the analysis "
        "joins it with an int of the same name in another block",
    ("src/query/cypher/cypher_expr.c", "cypher_eval_expr", "from_clause.data"): SCOPE,
    ("src/query/cypher/cypher_expr.c", "cypher_eval_expr", "where_clause.data"): SCOPE,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "lc->alias"): PRINTER,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "lc->null_string"): PRINTER,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "lj->alias"): PRINTER,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "m->graph_name"): PRINTER,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "ri->alias"): PRINTER,
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print", "u->alias"): PRINTER,
    ("src/query/cypher/cypher_planner.c", "ast_expr_append", "uop->type_name"):
        "Cypher text of an expression, for result column names and matching "
        "(cypher_ast_expr_to_text), never run as SQL",
    ("src/query/cypher/cypher_planner.c", "check_set_target_not_path", "var_name"): MESSAGE,
    ("src/query/cypher/cypher_planner.c", "plan_print_walk", "uw->alias"):
        "a printout of the plan for the plan-inspection output, never run as SQL",
    ("src/query/cypher/cypher_planner.c", "plan_set", "sl->variable"): MESSAGE,
    ("src/query/cypher/cypher_sql_text.c", "classify_function", "name"): MESSAGE,
    ("src/query/cypher/cypher_sql_text.c", "unqualified_walker", "name"): MESSAGE,
}


def explain(an, idx, e, F, depth=0, seen=None):
    """The first unproven step behind e, for C_SQL_EXPLAIN."""
    seen = seen if seen is not None else set()
    if depth > 12 or an.safe(e, F):
        return ""
    e2 = (e or "").strip()
    while e2.startswith("(") and close_at(e2, 0) == len(e2) - 1:
        e2 = e2[1:-1].strip()
    if re.fullmatch(r"[A-Za-z_]\w*", e2):
        if (id(F), e2) in seen:
            return f"{F.name}: {e2} (cycle)"
        seen.add((id(F), e2))
        for r in F.assigns.get(e2, []):
            if not an.safe(r, F):
                return f"{F.name}: {e2} = {r.strip()[:50]!r} <- " + explain(an, idx, r, F, depth + 1, seen)
        if e2 in F.pidx:
            k = F.pidx[e2]
            if F in idx.addr_taken:
                return f"{F.name}: its address is taken, callers unknown"
            for G, a in idx.callers[F]:
                if k < len(a) and not an.safe(a[k], G):
                    return f"{F.name}({e2}) <- {G.name}: {a[k][:40]!r} <- " + \
                        explain(an, idx, a[k], G, depth + 1, seen)
        return f"{F.name}: {e2} is not assigned here (a global, or written elsewhere)"
    m = re.fullmatch(r"([A-Za-z_]\w*)\s*(?:\.|->)\s*data.*", e2, re.S)
    if m:
        return f"{F.name}: the buffer {m.group(1)}"
    m = re.fullmatch(r"[A-Za-z_][\w\s.\->\[\]]*(?:->|\.)\s*([A-Za-z_]\w*)", e2)
    if m:
        for G, r in idx.field_assigns.get(m.group(1), []):
            if not an.safe(r, G):
                return f"the field {m.group(1)} = {r.strip()[:40]!r} in {G.name}"
        return f"the field {m.group(1)}"
    m = re.match(r"([A-Za-z_]\w*)\s*\(", e2)
    if m:
        return f"a call of {m.group(1)}"
    return f"{e2[:40]!r}"


tracked = subprocess.run(["git", "ls-files", "src", "enterprise/src"], capture_output=True,
                         text=True, check=True).stdout.split()
load_macros([f for f in tracked if f.endswith((".c", ".h"))])
idx = Index(parse([f for f in tracked if f.endswith(".c")]))
an = Ana(idx, extra_quoters=QUOTERS, fixed=FIXED_NAMES)
an.validators = set(VALIDATORS)
an.trusted_calls = set(TRUSTED_CALLS)
an.trusted_fields = set(TRUSTED_FIELDS)
an.trusted_globals = set(TRUSTED_GLOBALS)
an.run()
found = an.findings()

bad, allowed = [], set()
for f, line, fn, arg in found:
    if (f, fn, arg) in ALLOW:
        allowed.add((f, fn, arg))
        continue
    msg = f"  {f}:{line}: {fn}: %s <- {arg}"
    if os.environ.get("C_SQL_EXPLAIN"):
        F = next(G for G in idx.fns if G.file == f and G.name == fn)
        msg += "\n      " + explain(an, idx, arg, F)
    bad.append(msg)
for key in sorted(set(ALLOW) - allowed):
    # an enterprise site in a tree without enterprise/ has nothing to match
    if os.path.exists(key[0]):
        bad.append(f"  ALLOW: {key[0]}: {key[1]}: {key[2]} is no longer found: take the entry out")
calls_in_tree = " ".join(n for F in idx.fns for n, a, p in F.calls)
for table, names in (("QUOTERS", QUOTERS), ("FIXED_NAMES", FIXED_NAMES), ("VALIDATORS", VALIDATORS),
                     ("TRUSTED_CALLS", TRUSTED_CALLS)):
    for n in names:
        if not re.search(r"\b%s\b" % re.escape(n), calls_in_tree):
            bad.append(f"  {table}: nothing calls {n}: take the entry out")
for table, names in (("TRUSTED_FIELDS", TRUSTED_FIELDS), ("TRUSTED_GLOBALS", TRUSTED_GLOBALS)):
    for n in names:
        if n not in an.used:
            bad.append(f"  {table}: {n} reaches no SQL any more: take the entry out")
if bad:
    print("check-c-sql-interpolation: a %s in SQL text the analysis cannot prove quoted "
          "(quote it, or list the site in ALLOW with the reason it is safe), or a stale entry:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-c-sql-interpolation: OK ({len(found)} sites on ALLOW, every other %s "
      f"in SQL text proven quoted or fixed)")
PY
