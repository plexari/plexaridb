#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Unit tests for the TCK runner's assertion helpers.

WHY THIS EXISTS
===============

The runner can report every scenario passing while
`expects_no_side_effects` is a dead variable, the `"the side effects
should be"` branch parses each scenario's table and throws it away, and
error matching is a substring test that nearly any rejection satisfies.
Nothing fails, because an assertion that cannot fail and an assertion
that passes render identically in a green suite.

Running the full TCK does not protect these helpers: it is slow, needs a
live container, and — this is the point — it stays green through all
three defects.  So the helpers get their own test, and every case below
asserts BOTH directions: the thing that must pass and the thing that
must fail.  A test that only checks the passing direction cannot tell a
working assertion from a dead one.

Run: python3 tck/test_assertions.py   (stdlib only, no container)
"""

import importlib.util
import sys
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "run_tck", Path(__file__).parent / "run_tck.py"
)
_rt = importlib.util.module_from_spec(_spec)
sys.modules["run_tck"] = _rt
_spec.loader.exec_module(_rt)

_failures: list[str] = []


def check(label: str, got, want) -> None:
    if got != want:
        _failures.append(f"{label}\n     got:  {got!r}\n     want: {want!r}")


# ---------------------------------------------------------------------
# Error matching.  Category is asserted STRICTLY; subcode is advisory
# because the engine emits no distinguishing code for parse failures.
# ---------------------------------------------------------------------
TYPE_ERR = "ERROR: x\nDETAIL:  PDB_ERROR: PDB.TypeError.InvalidArgumentValue"
PARSE_ERR = "ERROR: y\nDETAIL:  PDB_ERROR: PDB.Parse.SyntaxError"
ARG_ERR = "ERROR: z\nDETAIL:  PDB_ERROR: PDB.Argument.InvalidType"
CONSTRAINT_ERR = "ERROR: c\nDETAIL:  PDB_ERROR: PDB.Constraint.UniqueViolation"

check(
    "code extracted from DETAIL line",
    _rt._error_code(TYPE_ERR),
    "PDB.TypeError.InvalidArgumentValue",
)
check("no PDB code -> None", _rt._error_code("ERROR: plain postgres error"), None)

# Exact match, no advisory.
check(
    "TypeError+subcode matches exactly",
    _rt._error_matches("TypeError", "InvalidArgumentValue", TYPE_ERR),
    (True, ""),
)

# A wrong category must FAIL (a substring test can pass it).
check(
    "expect TypeError, got Parse.SyntaxError -> FAIL",
    _rt._error_matches("TypeError", None, PARSE_ERR)[0],
    False,
)
check(
    "expect SyntaxError, got TypeError -> FAIL",
    _rt._error_matches("SyntaxError", None, TYPE_ERR)[0],
    False,
)

# Same error, different vocabulary spelling: category stems must match.
check(
    "SyntaxError vs engine's Parse category",
    _rt._error_matches("SyntaxError", None, PARSE_ERR)[0],
    True,
)
check(
    "ArgumentError vs engine's Argument category",
    _rt._error_matches("ArgumentError", "InvalidArgumentType", ARG_ERR)[0],
    True,
)
check(
    "ConstraintVerificationFailed vs Constraint",
    _rt._error_matches("ConstraintVerificationFailed", None, CONSTRAINT_ERR)[0],
    True,
)

# Subcode the engine cannot emit: passes, but records an advisory so the
# gap is counted rather than silently accepted.
_ok, _adv = _rt._error_matches("SyntaxError", "VariableTypeConflict", PARSE_ERR)
check("unemittable subcode passes", _ok, True)
check("unemittable subcode records an advisory", bool(_adv), True)

# No structured code at all -> substring fallback, both directions.
check(
    "fallback matches",
    _rt._error_matches("SyntaxError", None, "ERROR: SyntaxError!")[0],
    True,
)
check(
    "fallback rejects",
    _rt._error_matches("TypeError", None, "ERROR: SyntaxError!")[0],
    False,
)

# ---------------------------------------------------------------------
# Side effects.
# ---------------------------------------------------------------------
BEFORE = {"nodes": 2, "relationships": 1, "labels": 1, "properties": 4}


def after(**delta):
    d = dict(BEFORE)
    for k, v in delta.items():
        d[k] += v
    return d


check(
    "no side effects, nothing moved -> pass",
    _rt._check_side_effects(BEFORE, dict(BEFORE), None, True),
    (True, ""),
)
check(
    "no side effects, a node appeared -> FAIL",
    _rt._check_side_effects(BEFORE, after(nodes=1), None, True)[0],
    False,
)
check(
    "declared +nodes 1 matches -> pass",
    _rt._check_side_effects(BEFORE, after(nodes=1), {"+nodes": 1}, False),
    (True, ""),
)
check(
    "declared +nodes 2, observed 1 -> FAIL",
    _rt._check_side_effects(BEFORE, after(nodes=1), {"+nodes": 2}, False)[0],
    False,
)
check(
    "declared -nodes 1 matches a deletion -> pass",
    _rt._check_side_effects(BEFORE, after(nodes=-1), {"-nodes": 1}, False),
    (True, ""),
)
check(
    "multi-axis table matches -> pass",
    _rt._check_side_effects(
        BEFORE, after(nodes=1, properties=1), {"+nodes": 1, "+properties": 1}, False
    ),
    (True, ""),
)

# A FAILED MEASUREMENT IS NOT A PASS.  Reporting "no side effects" on a
# snapshot that never happened is the dead-assertion bug wearing a
# different hat.
check(
    "missing before-snapshot -> FAIL",
    _rt._check_side_effects(None, after(nodes=1), None, True)[0],
    False,
)
check(
    "missing after-snapshot -> FAIL",
    _rt._check_side_effects(BEFORE, None, None, True)[0],
    False,
)

# An unrecognized key must fail rather than be silently skipped.
check(
    "unknown side-effect key -> FAIL",
    _rt._check_side_effects(BEFORE, after(nodes=1), {"+relationship": 1}, False)[0],
    False,
)
check(
    "unknown key names itself in the message",
    "+relationship"
    in _rt._check_side_effects(BEFORE, after(nodes=1), {"+relationship": 1}, False)[1],
    True,
)

# ---------------------------------------------------------------------
# THE BEHAVIORAL GUARD.  Drive run_scenario end to end against a stub
# executor and assert the OBSERVABLE OUTCOME: a scenario declaring "no
# side effects" whose graph demonstrably moved must come back `fail`.
#
# A guard that asserts something ABOUT THE CODE (a name appears; a call
# exists) rather than about what the code DOES is defeated by a one-line
# patch:
#
#   Counting textual mentions of each flag passes with the call site
#      disabled by `if False:` -- every mention is still there.
#   Walking the AST for a reachable CALL to each helper passes with the
#      call left in place and only its verdict discarded
#      (`if False and not se_ok:`).  The helper really is called; its
#      answer just goes nowhere, and the real runner reports 1 pass /
#      0 fail on a scenario that creates a node while declaring no side
#      effects.
#
# Only the outcome is the property worth guarding, so this drives the
# real function and reads the real verdict.
# ---------------------------------------------------------------------


class _StubExecutor(_rt.Executor):
    """Minimal Executor stand-in: no container, no database.

    SUBCLASSES the real Executor deliberately.  A bare-class stub is
    DISTINGUISHABLE from the real thing, so an assertion can be made
    live for the test and dead for production —

        if hasattr(executor, "_docker_psql"):
            expects_no_side_effects = False

    — which reads as a plausible "only assert when there is a real
    snapshot surface" refactor, passes a guard built on such a stub, and
    lets the real runner report 1 pass / 0 fail on a scenario that
    creates a node while declaring `no side effects`.

    Subclassing closes that: the stub IS an Executor, carries every
    attribute and method the real one does, and passes isinstance.  Only
    the two I/O methods are overridden, and __init__ is bypassed so no
    container is required.
    """

    def __init__(self, before, after):
        # Deliberately NOT calling super().__init__ — it opens psql
        # processes and creates a database.  Set the attributes the real
        # constructor would, so the object is complete.  This list is
        # exhaustive: Executor.__init__ assigns exactly these five and
        # calls only _setup_database, and dir(real) - dir(stub) is empty.
        self.container = "stub-container"
        # MUST match the real default.  main() constructs Executor() bare,
        # so production always uses "tck_runner"; matching it means no
        # condition can key on the VALUE to be live here and dead there.
        # This is load-bearing, not cosmetic — a distinctive name would
        # reopen the discriminability hole subclassing exists to close.
        self.db_name = "tck_runner"
        self._proc_runner = None
        self._proc_postgres = None
        self._sentinel_counter = 0
        self._snapshots = [before, after]
        self._i = 0

    def reset(self):
        self._i = 0

    def counts(self):
        snap = self._snapshots[min(self._i, len(self._snapshots) - 1)]
        self._i += 1
        return dict(snap) if snap is not None else None

    def run_cypher(self, db, query, params=None):
        if self._err is not None:
            return False, [], self._err
        return True, list(self._rows), ""

    # Error-path support: when set, run_cypher reports this stderr text.
    _err = None
    # Rows run_cypher returns.  Overridden per-case so an empty-result
    # scenario can be driven honestly rather than being failed by the
    # stub's own output.
    _rows = ({"n": 1},)


def _scenario(*steps):
    return _rt.Scenario(
        name="probe", feature="probe.feature", line=1, steps=list(steps)
    )


_MOVED = ({"nodes": 0, "relationships": 0, "labels": 0, "properties": 0},
          {"nodes": 1, "relationships": 0, "labels": 0, "properties": 1})
_STILL = ({"nodes": 0, "relationships": 0, "labels": 0, "properties": 0},
          {"nodes": 0, "relationships": 0, "labels": 0, "properties": 0})

# Declares "no side effects"; the stub reports the graph grew.  The only
# correct outcome is `fail`.  This is the defect the guard exists for:
# a side-effect assertion that never runs.
_sc = _scenario(
    _rt.Step("When", "executing query", doc="CREATE (n)"),
    _rt.Step("Then", "the result should be, in any order",
             table=[["n"], ["1"]]),
    _rt.Step("And", "no side effects"),
)
_res = _rt.run_scenario(_StubExecutor(*_MOVED), _sc)
check("declared no-side-effects + graph moved -> status fail",
      _res.status, "fail")

# Control: same scenario, graph did not move -> must pass.  Without this
# the check above could be satisfied by a runner that fails everything.
_res_ok = _rt.run_scenario(_StubExecutor(*_STILL), _scenario(
    _rt.Step("When", "executing query", doc="MATCH (n) RETURN n"),
    _rt.Step("Then", "the result should be, in any order",
             table=[["n"], ["1"]]),
    _rt.Step("And", "no side effects"),
))
check("declared no-side-effects + graph still -> status pass",
      _res_ok.status, "pass")

# A declared side-effect TABLE that does not match must also fail.
_res_tbl = _rt.run_scenario(_StubExecutor(*_MOVED), _scenario(
    _rt.Step("When", "executing query", doc="CREATE (n)"),
    _rt.Step("Then", "the result should be, in any order",
             table=[["n"], ["1"]]),
    _rt.Step("And", "the side effects should be",
             table=[["+nodes", "5"]]),
))
check("declared +nodes 5, observed +1 -> status fail",
      _res_tbl.status, "fail")

# And the matching table must pass.
_res_tbl_ok = _rt.run_scenario(_StubExecutor(*_MOVED), _scenario(
    _rt.Step("When", "executing query", doc="CREATE (n)"),
    _rt.Step("Then", "the result should be, in any order",
             table=[["n"], ["1"]]),
    _rt.Step("And", "the side effects should be",
             table=[["+nodes", "1"], ["+properties", "1"]]),
))
check("declared +nodes 1 +properties 1, observed same -> status pass",
      _res_tbl_ok.status, "pass")

# The EMPTY-RESULT path.  run_scenario has TWO routes to a passing
# verdict — `the result should be empty` and `the result should be, in
# any order` — and every case above uses the second.  A one-line early
# `return ScenarioResult(sc, "pass", "")` in the expects_empty branch
# passes them all: many corpus scenarios declare an empty result AND side
# effects, and under that patch such a scenario passes with its side
# effects never checked.
#
# The comment in run_scenario at that block warns that guarding branches
# separately "is how a branch gets missed"; a test that enumerates one
# branch has the same gap.  Enumerate the routes to a verdict, not just
# the assertion helpers.
_ex_e = _StubExecutor(*_MOVED); _ex_e._rows = ()
_res_empty = _rt.run_scenario(_ex_e, _scenario(
    _rt.Step("When", "executing query", doc="CREATE (n)"),
    _rt.Step("Then", "the result should be empty"),
    _rt.Step("And", "no side effects"),
))
check("empty-result path: declared no side effects + graph moved -> fail",
      _res_empty.status, "fail")

# Control on the same path.
_ex_eo = _StubExecutor(*_STILL); _ex_eo._rows = ()
_res_empty_ok = _rt.run_scenario(_ex_eo, _scenario(
    _rt.Step("When", "executing query", doc="MATCH (n) DELETE n"),
    _rt.Step("Then", "the result should be empty"),
    _rt.Step("And", "no side effects"),
))
check("empty-result path: nothing moved -> pass",
      _res_empty_ok.status, "pass")

# And a declared table on the empty-result path.
_ex_et = _StubExecutor(*_MOVED); _ex_et._rows = ()
_res_empty_tbl = _rt.run_scenario(_ex_et, _scenario(
    _rt.Step("When", "executing query", doc="CREATE (n)"),
    _rt.Step("Then", "the result should be empty"),
    _rt.Step("And", "the side effects should be", table=[["+nodes", "9"]]),
))
check("empty-result path: declared +nodes 9, observed +1 -> fail",
      _res_empty_tbl.status, "fail")


# ---------------------------------------------------------------------
# The ERROR path, behaviorally.  Unit checks of _error_matches prove the
# helper is correct; they prove nothing about whether run_scenario still
# CONSULTS it.  A patch can restore a bare substring match on the error
# text while leaving the helper alive and every unit check green:
#
#     err_ok, err_advisory = (expected_error.lower() in err.lower()), ""
#     _unused = _error_matches(expected_error, expected_error_detail, err)
#
# Under that patch a wrong-category error scenario passes silently while
# the guard prints OK.  So
# the error half needs the same outcome-level guard the side-effect half
# has.
# ---------------------------------------------------------------------

_PARSE_ERR_TEXT = "ERROR:  boom\nDETAIL:  PDB_ERROR: PDB.Parse.SyntaxError"


def _err_scenario(expect_step: str):
    return _scenario(
        _rt.Step("When", "executing query", doc="RETURN 1"),
        _rt.Step("Then", expect_step),
    )


# Wrong CATEGORY must fail, and the case has to DISCRIMINATE: it must be
# one a substring matcher would PASS.  "Expect SemanticError, engine
# raises Parse.SyntaxError" does not do: "semanticerror" is not a
# substring of that error either, so both matchers agree on fail and the
# case proves nothing about which one is wired in.
#
# This one disagrees.  The engine raises a TypeError whose message text
# contains the word "SyntaxError" (engine messages routinely embed
# codes), so:
#     substring matcher  -> "syntaxerror" IS present -> PASS  (wrong)
#     structural matcher -> category is TypeError    -> FAIL  (right)
_MIXED_ERR_TEXT = (
    "ERROR:  SyntaxError-adjacent message\n"
    "DETAIL:  PDB_ERROR: PDB.TypeError.InvalidArgumentValue"
)
_ex = _StubExecutor(*_STILL)
_ex._err = _MIXED_ERR_TEXT
check(
    "expect SyntaxError, engine raises a TypeError mentioning it -> fail",
    _rt.run_scenario(_ex, _err_scenario("a SyntaxError should be raised")).status,
    "fail",
)

# Control: the matching category must still pass, so the check above
# cannot be satisfied by a runner that fails every error scenario.
_ex_ok = _StubExecutor(*_STILL)
_ex_ok._err = _PARSE_ERR_TEXT
check(
    "expect SyntaxError, engine raises Parse.SyntaxError -> status pass",
    _rt.run_scenario(_ex_ok, _err_scenario("a SyntaxError should be raised")).status,
    "pass",
)

# A subcode the engine cannot emit still PASSES (counted advisory, not a
# failure) — the deliberate limit _error_matches documents.  Guard it
# so nobody "tightens" it into hundreds of failures without reading why.
_ex_adv = _StubExecutor(*_STILL)
_ex_adv._err = _PARSE_ERR_TEXT
_adv_res = _rt.run_scenario(
    _ex_adv,
    _err_scenario("a SyntaxError should be raised at compile time: VariableTypeConflict"),
)
check("unemittable subcode -> still pass", _adv_res.status, "pass")
check(
    "unemittable subcode -> advisory recorded in detail",
    _adv_res.detail.startswith("subcode:"),
    True,
)

# WHY THE BEHAVIORAL CASES ABOVE COVER MORE THAN THE CALL SITE.
#
# An assertion can be disabled anywhere along its chain, not just where
# run_scenario invokes it.  Because the cases above read the returned
# STATUS, they are indifferent to where the break is.  Patching each
# link in turn turns the suite red:
#
#   _check_side_effects returns True unconditionally     -> caught
#   the parse loop sets expects_no_side_effects = False  -> caught
#   the side-effect table is parsed into None            -> caught
#   run_cypher's verdict is discarded at the call site   -> caught
#
# That is the argument for outcome-level testing over code-shape
# testing, stated as a property rather than as a list: any break
# anywhere in the chain changes the verdict, and the verdict is what
# these cases read.
#
# ---------------------------------------------------------------------
# WHITELIST THE CONDITION, rather than blacklisting the tells.
#
# Even a subclassed stub can be told apart from the real executor (by
# _err/_snapshots/_i, or by `type(executor) is not Executor`).  A
# BLACKLIST that forbids `executor.<x>`, `hasattr(executor, ...)` and
# `type(executor)` inside run_scenario is blind to one line: `_ex =
# executor`, then probe `_ex` — every check matches the literal name
# `executor`, so binding it first hides the probe.  Under that patch the
# real runner passes a scenario whose side effects it never checked while
# the guard prints OK.
#
# A blacklist enumerates the ways to cheat, which is the same losing
# shape as enumerating the tells.  Invert it: the side-effect check must
# fire on the DECLARATION and nothing else, so require its condition to
# mention only the two flags.  Aliasing cannot help — the whitelist never
# names `executor`, so there is no name to rebind — and every known
# vector (hasattr, getattr, type(), __class__.__name__, db_name value,
# and the alias itself) violates it identically by introducing a term
# that is not one of the two.
#
# THE CEILING, chosen rather than overlooked.  Neutering the flags
# UPSTREAM while leaving the gate condition pure still passes:
#     _live = hasattr(executor, "_err")
#     if not _live: expects_no_side_effects = False
# The whitelist inspects conditions, not assignments, and closing that
# needs another rule — with something else one step beyond it.
#
# This gate is for ACCIDENTAL decay: a refactor that drops an assertion,
# a tidy-up early return, a helper that stops being consulted.  Each
# shape above but the last is a plausible accident, and each check here
# closes a real class.  Nobody writes the block above except to evade
# this specific test, and a gate cannot stop an author editing the
# gate's own subject.
# The ceiling is chosen, not overlooked: a check decides which failures
# it is for and stops where the remaining evasions fall outside that
# class.
# ---------------------------------------------------------------------
import ast as _ast

_SE_FLAGS = {"expects_no_side_effects", "expected_side_effects"}

_src = (Path(__file__).parent / "run_tck.py").read_text()
_tree = _ast.parse(_src)
_fn = next(
    (n for n in _ast.walk(_tree)
     if isinstance(n, _ast.FunctionDef) and n.name == "run_scenario"),
    None,
)
check("run_scenario exists", _fn is not None, True)

if _fn is not None:
    # Every `if` whose test mentions a side-effect flag is a gate on the
    # assertion.  Its condition may name ONLY those flags: no executor,
    # no alias of one, no call, no attribute of anything else.
    _violations = []
    for _n in _ast.walk(_fn):
        if not isinstance(_n, _ast.If):
            continue
        _names = {x.id for x in _ast.walk(_n.test) if isinstance(x, _ast.Name)}
        if not (_names & _SE_FLAGS):
            continue
        _extra = _names - _SE_FLAGS
        _calls = [
            x.func.id
            for x in _ast.walk(_n.test)
            if isinstance(x, _ast.Call) and isinstance(x.func, _ast.Name)
        ]
        _attrs = [
            x.attr for x in _ast.walk(_n.test) if isinstance(x, _ast.Attribute)
        ]
        if _extra or _calls or _attrs:
            _violations.append(
                f"line {_n.lineno}: names={sorted(_extra)} "
                f"calls={_calls} attrs={_attrs}"
            )
    check(
        "the side-effect check is gated on the DECLARATION alone "
        f"(violations: {_violations})",
        _violations,
        [],
    )

if _failures:
    print(f"FAIL — {len(_failures)} assertion(s):\n")
    for f in _failures:
        print("  •", f)
    sys.exit(1)
print("OK: TCK assertion helpers behave in both directions.")
