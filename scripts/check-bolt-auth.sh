#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-bolt-auth.sh -- no Bolt request is honoured before the session's
# credentials are proven, and every session runs as the role its
# credential proves, inside that role's stored scope.
#
# THE CLASS
#
# A server that sets a session's "authenticated" flag and never reads it is
# open: a Bolt 5 HELLO answers SUCCESS and moves to READY "waiting for
# LOGON", so a RUN without a LOGON runs as the pool's login, and a failed
# HELLO or LOGON followed by a RESET is READY too.  Other ways to open the
# server: counting a server configured with one mechanism as "no auth
# configured", and basic auth accepting the JWT (JSON Web Token) secret as
# a password.  A tenant defined by a role's stored scope setting runs with
# no scope unless the server applies it, since PostgreSQL applies ALTER
# ROLE ... SET at a login only and a Bolt session reaches its role by SET
# ROLE.
#
# WHAT IT FLAGS (bolt/src)
#
#  1. Session::dispatch losing its one gate: unless self.authenticated, any
#     message but HELLO and LOGON is refused and the connection closed --
#     after RESET (served out of band, as GOODBYE is by the reader) and
#     before the FAILED step and the state match; the AUTHENTICATION arms
#     admitting anything but HELLO and LOGON; the reader acting on any
#     message but RESET and GOODBYE (it may wipe a login's bytes).
#  2. self.authenticated read to honour a request outside dispatch (the
#     gate), run (the deadline), reset (its state choice), login and finish.
#  3. a path to READY, TX_READY or a stream without authentication: hello
#     and logon set READY only in the Ok arm of `match self.login(...)`;
#     reset chooses READY only when authenticated; elsewhere only the
#     handlers the gate admits (begin, end_tx, run_statement, pull,
#     expire_results).  self.authenticated is set true in login alone, once,
#     after the role switch.
#  4. a login refusal that leaves the session as it was: every Err of login
#     goes through refuse (which fails the session) or closes; logon and
#     logoff drop the earlier authentication first; a login's credential is
#     overwritten once used (the reader's bytes, the decoded fields).
#  5. open access without Auth::configured (the key map or the JWT secret),
#     or basic auth reading the JWT secret.
#  6. a session that runs as a role its credential did not prove: login not
#     switching a configured server's session through pool::role_switch or
#     not closing on an unsafe failure; role_switch not resetting on
#     failure; RESET reaching DISCARD ALL; the pool taking back a connection
#     without the clean check; the server starting without the pool-login
#     check, before the pool; the role checks written anywhere but the
#     extension's shared rule (plexaridb_auth), or that rule losing a test,
#     running as its definer, or its schema becoming creatable.
#  7. the role's stored scope: sql.rs's scope list differing from the
#     settings the extension registers as scope (GUC_NO_RESET_ALL, each
#     PGC_SUSET); the switch not applying the stored settings before the
#     role, or not proving afterwards that each binds it (membership
#     counted); role_reset not clearing them and answering from the clean
#     check; the clean check answering from anything but its row.
#
# drivers/python/tests/test_bolt_auth.py runs each refused and each honoured
# login over Bolt 4.4, 5.0 and 5.4 against a server started with a key.
# Pass a repository root to check another tree.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re

LIT = re.compile(r'r#*"(?:.|\n)*?"#*|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])\'|/\*.*?\*/|//[^\n]*', re.S)


def strip(src):
    """Comments removed, literals kept, offsets kept."""
    def keep(m):
        t = m.group(0)
        if t.startswith("//") or t.startswith("/*"):
            return re.sub(r"[^\n]", " ", t)
        return t
    return LIT.sub(keep, src)


def blank(src):
    """Literals' contents blanked, for brace matching."""
    return LIT.sub(lambda m: m.group(0)[0] + " " * (len(m.group(0)) - 2) + m.group(0)[-1]
                   if len(m.group(0)) >= 2 else m.group(0), src)


def functions(t):
    """name -> list of (start, end) of each fn body."""
    b = blank(t)
    out = {}
    for m in re.finditer(r"\bfn\s+(\w+)\s*(<[^>{]*>)?\s*\(", b):
        i = b.find("{", m.end())
        semi = b.find(";", m.end())
        if i < 0 or (0 <= semi < i):
            continue
        depth, j = 0, i
        while j < len(b):
            if b[j] == "{":
                depth += 1
            elif b[j] == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        out.setdefault(m.group(1), []).append((i, j))
    return out


def enclosing(fns, pos):
    best = None
    for name, spans in fns.items():
        for s, e in spans:
            if s <= pos <= e and (best is None or s > best[1]):
                best = (name, s)
    return best[0] if best else None


def body(t, fns, name):
    spans = fns.get(name)
    return t[spans[0][0]:spans[0][1] + 1] if spans else ""


def line(t, pos):
    return t.count("\n", 0, pos) + 1


bad = []
S, P, A, M, Q = ("bolt/src/session.rs", "bolt/src/pool.rs", "bolt/src/auth.rs",
                 "bolt/src/main.rs", "bolt/src/sql.rs")
st = strip(open(S, encoding="utf-8").read())
sf = functions(st)

# 1. the gate
d = body(st, sf, "dispatch")
gate = re.search(r"if\s+!self\.authenticated\s*&&\s*m\.tag\s*!=\s*tag::HELLO\s*&&\s*m\.tag\s*!=\s*"
                 r"tag::LOGON\s*\{[^{}]*return\s+Flow::Close;\s*\}", d)
if not gate:
    bad.append(f"{S}: dispatch must refuse, and close on, any message but HELLO and LOGON "
               "unless self.authenticated")
else:
    for marker in ("if self.state == State::Failed", "match (self.state, m.tag)"):
        at = d.find(marker)
        if at < 0 or at < gate.start():
            bad.append(f"{S}: the authentication gate must come before `{marker}`")
    rs = d.find("if m.tag == tag::RESET")
    if rs < 0 or rs > gate.start():
        bad.append(f"{S}: RESET is served before the gate, which follows it")
arms = set(re.findall(r"\(State::Authentication,\s*(tag::\w+)\)", d))
if not arms or arms - {"tag::HELLO", "tag::LOGON"}:
    bad.append(f"{S}: AUTHENTICATION must accept HELLO and LOGON only (arms {sorted(arms)})")
if not re.search(r"\(State::Authentication,\s*\w+\)\s*=>\s*\{[^{}]*Flow::Close\s*\}", blank(d)):
    bad.append(f"{S}: any other message in AUTHENTICATION must close the connection")
rd = body(st, sf, "reader")
rd_raw = rd
# the one other mention allowed: a login's bytes wiped once decoded
rd = re.sub(r"if\s+matches!\(parsed,\s*Ok\(\(tag::HELLO\s*\|\s*tag::LOGON,\s*_\)\)\)\s*\{\s*"
            r"wipe\(&mut bytes\);\s*\}", "", rd)
if set(re.findall(r"tag::(\w+)", rd)) - {"GOODBYE", "RESET"}:
    bad.append(f"{S}: the reader acts on {sorted(set(re.findall(r'tag::(\w+)', rd)))}; "
               "it handles RESET and GOODBYE alone (and wipes a login's bytes)")

# 4b. a login's credential is overwritten once used: in the message bytes
# the reader decoded, and in the decoded fields after each login handler
if d.count("wipe_credentials(&mut f);") != 3 or "wipe(&mut bytes);" not in rd_raw:
    bad.append(f"{S}: a login's credential must be wiped: the reader's bytes, and the fields "
               "after hello and both logon arms (wipe_credentials)")

# 2. reads of self.authenticated
for m in re.finditer(r"self\.authenticated\b(?!\s*=[^=])", st):
    fn = enclosing(sf, m.start())
    if fn not in ("dispatch", "run", "reset", "login", "finish"):
        bad.append(f"{S}:{line(st, m.start())}: {fn} reads self.authenticated -- the gate in "
                   "dispatch is the one check")

# 3. paths to READY and the streams
ADMITTED = {"begin", "end_tx", "run_statement", "pull", "expire_results"}
for m in re.finditer(r"\bself\.state\s*=\s*([^;]+);", st):
    rhs = m.group(1)
    if not re.search(r"State::(Ready|TxReady|Streaming|TxStreaming)|ready_state\(\)", rhs):
        continue
    fn = enclosing(sf, m.start())
    ln = line(st, m.start())
    if fn in ("hello", "logon"):
        b = body(st, sf, fn)
        ok = re.search(r"match\s+self\.login\([^)]*\)\.await\s*\{\s*Ok\(\(\)\)\s*=>\s*\{[^{}]*"
                       r"self\.state\s*=\s*State::Ready;", b)
        if not ok or b.count("self.state = State::Ready;") != 1:
            bad.append(f"{S}:{ln}: {fn} reaches READY other than in the Ok arm of self.login")
    elif fn == "reset":
        if not re.fullmatch(r"if\s+self\.authenticated\s*\{\s*State::Ready\s*\}\s*else\s*\{\s*"
                            r"State::Authentication\s*\}", rhs.strip()):
            bad.append(f"{S}:{ln}: reset chooses READY on something but self.authenticated")
    elif fn not in ADMITTED:
        bad.append(f"{S}:{ln}: {fn} sets {rhs.strip()[:40]} and is not a handler the gate admits")
sets_true = [m.start() for m in re.finditer(r"self\.authenticated\s*=\s*true\s*;", st)]
lg = sf.get("login", [(0, 0)])[0]
sw = st.find("pool::role_switch(", lg[0], lg[1])
if len(sets_true) != 1 or enclosing(sf, sets_true[0]) != "login" or sw < 0 or sets_true[0] < sw:
    bad.append(f"{S}: self.authenticated is set true once, in login, after the role switch")

# 4. refusals
lb = body(st, sf, "login")
lbb = blank(lb)
returns = 0
for m in re.finditer(r"return\s+Err\(", lbb):
    depth, j = 1, m.end()
    while j < len(lbb) and depth:
        depth += {"(": 1, ")": -1}.get(lbb[j], 0)
        j += 1
    arg = lbb[m.end():j - 1].strip()
    returns += 1
    if not (arg.startswith("refuse(self,") or arg == "Flow::Close"):
        bad.append(f"{S}: login returns Err({arg[:40]}) other than through refuse or a close")
if returns < 5:
    bad.append(f"{S}: login's refusals are not where this rule looks ({returns} found)")
if not re.search(r"let\s+refuse\s*=\s*\|s:[^|]*\|[^{]*\{.*?s\.state\s*=\s*State::Failed;", lb, re.S):
    bad.append(f"{S}: login's refuse must fail the session (State::Failed)")
for fn in ("logon", "logoff"):
    b = body(st, sf, fn)
    off = b.find("self.authenticated = false;")
    after = b.find("self.login(") if fn == "logon" else b.find("self.success(")
    if off < 0 or after < 0 or off > after:
        bad.append(f"{S}: {fn} must drop the earlier authentication first")

# 5. open access
at = strip(open(A, encoding="utf-8").read())
af = functions(at)
if not re.search(r"!self\.keys\.is_empty\(\)\s*\|\|\s*self\.jwt\.is_some\(\)", body(at, af, "configured")):
    bad.append(f"{A}: Auth::configured must count the key map and the JWT secret")
bm = re.search(r'"basic"\s*=>\s*\{(.*?)\n\s*\}\s*\n\s*"bearer"', body(at, af, "verify"), re.S)
if not bm or "jwt" in bm.group(1):
    bad.append(f"{A}: basic auth compares the password with the JWT secret, or is gone")
if not re.search(r"if\s+shared\.auth\.configured\(\)\s*\{\s*match\s+shared\.auth\.verify\(", lb):
    bad.append(f"{S}: login may take no credential only when no mechanism is configured "
               "(shared.auth.configured())")

# 6. the role
if not re.search(r"pool::role_switch\(", lb) or "SwitchError::Refused" not in lb or \
        not re.search(r"SwitchError::Unsafe\([^)]*\)\)?\s*=>\s*\{[^{}]*self\.backend\s*=\s*None;[^{}]*"
                      r"return\s+Err\(Flow::Close\);", blank(lb)):
    bad.append(f"{S}: login must switch through pool::role_switch and close, dropping the "
               "backend, when the switch's reset failed")
if not re.search(r"let\s+role\s*=\s*if\s+shared\.auth\.configured\(\)", lb) or \
        not re.search(r"if\s+let\s+Some\(role\)\s*=\s*role\s*\{\s*let\s+r\s*=\s*pool::role_switch\(", lb):
    bad.append(f"{S}: a configured server's session must run as the role its credential proves")
if "DISCARD" in body(st, sf, "reset"):
    bad.append(f"{S}: RESET reaches DISCARD ALL, which drops the session's role")
pt = strip(open(P, encoding="utf-8").read())
pf = functions(pt)
rsw = body(pt, pf, "role_switch")
if not re.search(r"Err\(why\)\s*=>\s*\{\s*if\s+role_reset\(c\)\.await\s*\{\s*Err\(SwitchError::Refused\(why\)\)"
                 r"\s*\}\s*else\s*\{\s*Err\(SwitchError::Unsafe\(why\)\)", rsw):
    bad.append(f"{P}: role_switch must reset the role on failure and report a failed reset (Unsafe)")
if not re.search(r"\bb\.reset\(\)\.await", body(pt, pf, "release")):
    bad.append(f"{P}: release must take a connection back only after its reset")
breset = [b for n, spans in pf.items() if n == "reset" for b in [pt[spans[0][0]:spans[0][1] + 1]]]
if not breset or not re.search(r"role_reset\(c\)\.await\s*\}\s*$", breset[0]):
    bad.append(f"{P}: Backend::reset's answer must be role_reset's (the clean check)")
mt = strip(open(M, encoding="utf-8").read())
plr = mt.find("pool::pool_login_refusal(")
pnew = mt.find("pool::Pool::new(")
if plr < 0 or pnew < 0 or plr > pnew or not re.search(
        r"Ok\(Some\(why\)\)\s*if\s+auth_on\s*=>\s*\{[^{}]*return\s+1;", blank(mt[plr:pnew])):
    bad.append(f"{M}: the pool login must be checked, refusing to start, before the pool is created")
sq = strip(open(Q, encoding="utf-8").read())
if 'pub const ROLE_REFUSAL: &str = "SELECT plexaridb_auth.pdb_role_refusal($1)";' not in sq:
    bad.append(f"{Q}: ROLE_REFUSAL must call plexaridb_auth.pdb_role_refusal($1), the rule the "
               "extension shares")
if "plexaridb_auth.pdb_pool_login_refusal(" not in body(pt, pf, "pool_login_refusal"):
    bad.append(f"{P}: pool_login_refusal must call plexaridb_auth.pdb_pool_login_refusal")
FN = "sql/extension/010_sql_functions.sql"
fn = open(FN, encoding="utf-8").read()


def sql_body(name):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + re.escape(name) + r"\(.*?AS \$\$(.*?)\$\$", fn, re.S)
    return m.group(1) if m else ""


rr_body = sql_body("plexaridb_auth.pdb_role_refusal")
for col in ("r.rolname IS DISTINCT FROM p_role", "r.rolsuper", "r.rolbypassrls", "r.rolcreaterole",
            "session_user", "pg_read_all_data", "pg_signal_backend", "pdb_node_role_backstop"):
    if col not in rr_body:
        bad.append(f"{FN}: plexaridb_auth.pdb_role_refusal no longer tests {col}")
pl_body = sql_body("plexaridb_auth.pdb_pool_login_refusal")
for col in ("r.rolsuper OR r.rolbypassrls", "inherit_option", "has_table_privilege",
            "e.extowner", "nspowner", "relowner"):
    if col not in pl_body:
        bad.append(f"{FN}: plexaridb_auth.pdb_pool_login_refusal no longer tests {col}")
if "SECURITY DEFINER" in rr_body + pl_body or re.search(
        r"pdb_(role|pool_login)_refusal\(.*?\$\$ LANGUAGE \w+ [^;]*SECURITY DEFINER", fn, re.S):
    bad.append(f"{FN}: the role checks must run as the caller (not SECURITY DEFINER)")
if not re.search(r"GRANT USAGE ON SCHEMA plexaridb_auth TO PUBLIC;", fn) or \
        re.search(r"GRANT (CREATE|ALL)[^;]*ON SCHEMA plexaridb_auth", fn):
    bad.append(f"{FN}: plexaridb_auth is usable by every role and creatable by none")

# 7. the role's stored scope
lm = re.search(r"macro_rules!\s*scope_settings\s*\{\s*\(\)\s*=>\s*\{(.*?)\};\s*\}", sq, re.S)
listed = set(re.findall(r"'(plexaridb\.[a-z_]+)'", lm.group(1))) if lm else set()
GC = "src/runtime/guc/plexaridb_guc.c"
gsrc = open(GC, encoding="utf-8").read()
gc = re.sub(r"/\*.*?\*/|//[^\n]*", lambda m: re.sub(r"[^\n]", " ", m.group(0)), gsrc, flags=re.S)
gb = re.sub(r'"(?:\\.|[^"\\\n])*"', lambda m: '"' + " " * (len(m.group(0)) - 2) + '"', gc)
scope = set()
for m in re.finditer(r"DefineCustom\w+Variable\(\s*(\"[^\"]*\")(.*?)\);", gb, re.S):
    name = gc[m.start(1) + 1:m.end(1) - 1]
    if "GUC_NO_RESET_ALL" in m.group(2):
        scope.add(name)
        if "PGC_SUSET" not in m.group(2):
            bad.append(f"{GC}: {name} is a scope setting and must be PGC_SUSET")
if not scope or listed != scope:
    bad.append(f"{Q}: scope_settings! must name exactly the scope settings {GC} registers "
               f"(GUC_NO_RESET_ALL): missing {sorted(scope - listed)}, extra {sorted(listed - scope)}")
steps = body(pt, pf, "switch_steps")
order = [steps.find(k) for k in ("sql::ROLE_SETTINGS", "sql::SET_SETTING", "sql::SET_ROLE",
                                  "sql::IS_CURRENT_USER", "sql::ROLE_REFUSAL", "sql::ROLE_SETTING_BOUND")]
if -1 in order or order != sorted(order):
    bad.append(f"{P}: switch_steps must read the stored settings, apply them, set the role, prove "
               "it, ask the extension's verdict, then prove each setting binds the role -- in order")
if not re.search(r"sql::ROLE_SETTING_BOUND.*?if\s+bound\s*!=\s*Some\(Some\(true\)\)\s*\{\s*return\s+Err\(",
                 steps, re.S):
    bad.append(f"{P}: switch_steps must fail when an applied setting does not bind the role")
rr7 = body(pt, pf, "role_reset")
if not re.search(r"sql::RESET_ROLE.*?is_true\(c,\s*sql::CLEAN\).*?sql::SCOPE_CLEAR.*?"
                 r"&&\s*is_true\(c,\s*sql::CLEAN\)\.await\s*\}\s*$", rr7, re.S):
    bad.append(f"{P}: role_reset must reset the role, clear the scope settings and answer from the "
               "clean check (sql::CLEAN)")
it = body(pt, pf, "is_true")
if not re.search(r'Some\(Some\(v\)\)\s*if\s+v\s*==\s*"t"', it) or "true" in it.replace('"t"', ""):
    bad.append(f"{P}: is_true answers from the check's row alone")
if "pg_catalog.pg_has_role(current_user, g.oid, 'MEMBER')" not in sq or \
        not re.search(r"current_user = session_user.*?NOT EXISTS", sq, re.S):
    bad.append(f"{Q}: the read-back must count every role the role is a member of, and the clean "
               "check must find the pool login with no scope setting")

if bad:
    print("check-bolt-auth: a request can be honoured before its credentials are proven:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- every Bolt request waits on the dispatcher's authentication gate; "
      "no path reaches READY unauthenticated; every session runs as the "
      "role its credential proves, inside that role's stored scope")
PY
