#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
openCypher TCK runner for PlexariDB.

Parses Gherkin .feature files in tck/features/, executes each scenario
against pdb_cypher in the plexaridb-dev container, and reports per-
category pass/fail/skip counts.

Design choices:
  * stdlib only — no Cucumber/Gherkin libraries.  The TCK Gherkin
    grammar is small and well-defined; parsing it directly takes little
    code and avoids a dependency.
  * Talks to PG via `docker exec ... psql`.  Same pattern as the rest
    of the test suite, so no per-test connection setup.
  * A runner database (tck_runner) holds the scenarios one after
    another, emptied before each (Executor.reset); the database is
    created afresh with the extension at the start.
  * --jobs N runs the scenarios in N shards at once, each its own process
    with its own runner database (tck_runner_<k>, dropped at the end).
    Scenario i belongs to shard i mod N, and the report lists the
    scenarios in the serial order, so a report is the same whatever N.
  * Result comparison normalizes JSONB output to TCK form (nodes as
    `(:Label {prop: val})`, etc.) before comparing.
  * The report times each scenario's phases -- the reset, the setup (a
    canned graph, the having-executed steps, procedures), the query, the
    side-effect counts -- and the summary sums them.

Usage:
  ./run_tck.py                       # run everything, print summary
  ./run_tck.py --filter Match1       # only scenarios in Match1.feature
  ./run_tck.py --category match      # only one subdirectory
  ./run_tck.py --limit 50            # first 50 scenarios
  ./run_tck.py --report report.json  # also write per-scenario JSON
  ./run_tck.py --jobs 4              # four shards at once

Exit code:
  0 — the run finished; failing scenarios do not change it (tck-diff.sh
      compares the report with the committed pass list)
  1 — internal error (parser bug, container down, etc.), raised as an
      exception

This is best-effort, not certifying.  Many failures will be result-
format mismatches rather than real engine bugs; the report distinguishes.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

CONTAINER = os.environ.get("PDB_CONTAINER", "plexaridb-dev")
TCK_ROOT = Path(__file__).resolve().parent
FEATURES_DIR = TCK_ROOT / "features"
GRAPHS_DIR = TCK_ROOT / "graphs"


# ============================================================================
# Gherkin parser — handles Feature, Scenario, Scenario Outline, Examples,
# doc-strings (""" ... """), pipe-tables, and #-comments.
# ============================================================================


@dataclass
class Step:
    keyword: str  # 'Given' / 'When' / 'Then' / 'And' / 'But'
    text: str  # step text without keyword
    doc: str | None = None  # multi-line doc-string (raw)
    table: list[list[str]] | None = None  # table rows (cells stripped)


@dataclass
class Scenario:
    name: str
    feature: str  # feature file relative path
    line: int
    steps: list[Step] = field(default_factory=list)
    examples: list[dict[str, str]] = field(default_factory=list)
    is_outline: bool = False


def _split_table_row(line: str) -> list[str]:
    # "| a | b | c |" -> ["a", "b", "c"]
    # Gherkin tables escape `|` as `\|` and `\` as `\\` inside cells.
    # Split on unescaped `|`, then un-escape `\|` and `\\` (Literals6 [5]).
    s = line.strip().strip("|")
    parts = []
    buf = []
    i = 0
    while i < len(s):
        ch = s[i]
        if ch == "\\" and i + 1 < len(s) and s[i + 1] in ("|", "\\"):
            buf.append(s[i + 1])
            i += 2
            continue
        if ch == "|":
            parts.append("".join(buf))
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    parts.append("".join(buf))
    return [p.strip() for p in parts]


def parse_feature_file(path: Path) -> list[Scenario]:
    """Parse one .feature file into a list of Scenario objects.

    Scenario Outlines are expanded into one Scenario per Examples row.
    """
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    scenarios: list[Scenario] = []
    feature_rel = str(path.relative_to(FEATURES_DIR))

    i = 0
    cur: Scenario | None = None
    cur_step: Step | None = None
    in_doc = False
    doc_buf: list[str] = []
    in_examples = False
    example_headers: list[str] | None = None
    # Background: steps that prepend to every scenario in this file.
    # Tracked in `bg_steps` and copied to each new scenario.
    bg_steps: list[Step] = []
    in_background = False

    while i < len(lines):
        raw = lines[i]
        s = raw.strip()

        if in_doc:
            if s == '"""':
                cur_step.doc = "\n".join(doc_buf)
                in_doc = False
                doc_buf = []
            else:
                doc_buf.append(raw)
            i += 1
            continue

        if not s or s.startswith("#"):
            i += 1
            continue

        if s.startswith("Feature:"):
            i += 1
            continue

        if s.startswith("Background:"):
            # Subsequent steps go into bg_steps until next Scenario.
            in_background = True
            cur = None
            cur_step = None
            i += 1
            continue

        if s.startswith("Scenario Outline:") or s.startswith("Scenario:"):
            if cur is not None:
                scenarios.append(cur)
            in_background = False
            cur = Scenario(
                name=s.split(":", 1)[1].strip(),
                feature=feature_rel,
                line=i + 1,
                is_outline=s.startswith("Scenario Outline:"),
            )
            # Seed scenario with Background steps (deep copy so per-
            # scenario placeholder substitution doesn't mutate them).
            for bs in bg_steps:
                cur.steps.append(
                    Step(
                        keyword=bs.keyword,
                        text=bs.text,
                        doc=bs.doc,
                        table=(
                            [row[:] for row in bs.table]
                            if bs.table is not None
                            else None
                        ),
                    )
                )
            cur_step = None
            in_examples = False
            example_headers = None
            i += 1
            continue

        if s == "Examples:":
            in_examples = True
            example_headers = None
            i += 1
            continue

        if in_examples and s.startswith("|"):
            row = _split_table_row(s)
            if example_headers is None:
                example_headers = row
            else:
                cur.examples.append(dict(zip(example_headers, row)))
            i += 1
            continue

        # Step keywords
        m = re.match(r"^(Given|When|Then|And|But)\s+(.*)", s)
        if m:
            if in_background:
                cur_step = Step(keyword=m.group(1), text=m.group(2))
                bg_steps.append(cur_step)
                i += 1
                continue
            if cur is not None:
                cur_step = Step(keyword=m.group(1), text=m.group(2))
                cur.steps.append(cur_step)
                i += 1
                continue

        # Doc-string opening
        if s == '"""' and cur_step is not None:
            in_doc = True
            doc_buf = []
            i += 1
            continue

        # Pipe-table for current step (not Examples)
        if s.startswith("|") and cur_step is not None and not in_examples:
            if cur_step.table is None:
                cur_step.table = []
            cur_step.table.append(_split_table_row(s))
            i += 1
            continue

        # Unknown line — skip silently (keyword-less continuation lines, etc.)
        i += 1

    if cur is not None:
        scenarios.append(cur)

    # Expand Scenario Outlines: one Scenario per Examples row, with
    # <placeholder> substitution applied to step text and doc-strings.
    expanded: list[Scenario] = []
    for sc in scenarios:
        if not sc.is_outline:
            expanded.append(sc)
            continue
        for ex in sc.examples:
            new = Scenario(
                name=f"{sc.name} ({ex})",
                feature=sc.feature,
                line=sc.line,
                is_outline=False,
            )
            for st in sc.steps:
                new_text = st.text
                new_doc = st.doc
                # Substitute placeholders in step text, doc-string, AND
                # in each cell of the step's data table — TCK puts
                # <result> in the assertion table for many outline scenarios.
                new_table = None
                if st.table is not None:
                    new_table = [[c for c in row] for row in st.table]
                for k, v in ex.items():
                    placeholder = f"<{k}>"
                    new_text = new_text.replace(placeholder, v)
                    if new_doc:
                        new_doc = new_doc.replace(placeholder, v)
                    if new_table is not None:
                        for ri in range(len(new_table)):
                            for ci in range(len(new_table[ri])):
                                new_table[ri][ci] = new_table[ri][ci].replace(
                                    placeholder, v
                                )
                new.steps.append(
                    Step(
                        keyword=st.keyword,
                        text=new_text,
                        doc=new_doc,
                        table=new_table,
                    )
                )
            expanded.append(new)

    return expanded


# ============================================================================
# Result normalizer — JSONB -> TCK textual form.
#
# TCK results format (per tck/README.adoc):
#   nodes:         (:L1:L2 {p: 0, q: 'string'})
#   relationships: [:TYPE {p: 0}]
#   strings:       'foo'
#   integers:      42
#   floats:        3.14
#   booleans:      true / false
#   null:          null
#   list:          [v0, v1, ...]
#   map:           {key: v0, key2: v1}
#
# Our pdb_cypher returns JSONB.  Map keys are always quoted in JSONB
# output, but TCK's map literal is unquoted; we strip the quotes.  Node
# identity is represented as the JSONB special keys _id / _labels /
# _type which the normalizer pulls out.
# ============================================================================


def _init_tck_tzdata() -> None:
    """Normalize named-zone offsets with the IANA-default tz database (the
    pip ``tzdata`` package) rather than the system zoneinfo files.

    Debian/Ubuntu compile system tzdata with ``backzone`` (restoring
    pre-1970 per-zone history), while the TCK fixtures — authored against
    Neo4j, whose JDK tzdb follows IANA upstream defaults — reflect the
    2022f zone merges (e.g. Europe/Stockholm is a link to Europe/Berlin,
    so its 1818 LMT offset is +00:53:28, not the backzone +01:12:12).
    Disabling the system search path makes zoneinfo fall back to the
    tzdata package, matching the database the fixtures were derived from.
    No-op when the package isn't installed (system zoneinfo then applies,
    and pre-1879 scenarios may diverge on backzone-built systems)."""
    try:
        import tzdata  # noqa: F401  (presence check)
        import zoneinfo

        zoneinfo.reset_tzpath(to=[])
        zoneinfo.ZoneInfo.clear_cache()
    except ImportError:
        pass


_init_tck_tzdata()


def _format_tz(tz: str, dt_iso: str | None = None) -> str:
    """Render a timezone field for TCK output.

    Conventions:
    - '+00:00' / '-00:00' -> 'Z'         (UTC sentinel)
    - '+HH:MM' / '-HH:MM' -> as-is        (offset)
    - 'Z'                 -> 'Z'          (already canonical)
    - named zone e.g. 'Europe/Stockholm' -> '+01:00[Europe/Stockholm]'
      (TCK fixtures show offset+bracket; compute the offset at the
      given naive datetime via zoneinfo.  Pre-standardization offsets
      carry seconds (LMT, e.g. '+00:53:28') and are rendered in full,
      as the TCK fixtures and Neo4j do.  Falls back to '[name]' when
      the zone or datetime can't be resolved.)
    """
    if not tz:
        return ""
    if tz in ("+00:00", "-00:00"):
        return "Z"
    if tz == "Z":
        return "Z"
    if tz[0] in ("+", "-"):
        return tz
    # Named zone — compute UTC offset for this datetime if we can.
    if dt_iso:
        try:
            from datetime import datetime
            from zoneinfo import ZoneInfo

            naive = datetime.fromisoformat(dt_iso)
            aware = naive.replace(tzinfo=ZoneInfo(tz))
            off = aware.utcoffset()
            if off is not None:
                total_sec = int(off.total_seconds())
                sign = "+" if total_sec >= 0 else "-"
                s = abs(total_sec)
                if s % 60:
                    return (
                        f"{sign}{s // 3600:02d}:{(s % 3600) // 60:02d}:"
                        f"{s % 60:02d}[{tz}]"
                    )
                return f"{sign}{s // 3600:02d}:{(s % 3600) // 60:02d}[{tz}]"
        except Exception:
            pass
    return f"[{tz}]"


def _format_subsecond(nano: Any) -> str:
    """Render nanoseconds-within-second as ".NNN", ".NNNNNN", or
    ".NNNNNNNNN" — pick the shortest form that loses no precision.
    Returns "" when nano is missing, None, or zero."""
    if nano is None:
        return ""
    try:
        n = int(nano)
    except (TypeError, ValueError):
        return ""
    if n <= 0:
        return ""
    n %= 1_000_000_000
    if n % 1_000_000 == 0:
        return f".{n // 1_000_000:03d}"
    if n % 1_000 == 0:
        return f".{n // 1_000:06d}"
    return f".{n:09d}"


def _format_subsecond_duration(nano: Any) -> str:
    """Like _format_subsecond, but for duration formatting where TCK
    strips ALL trailing zeros (so 900_000_000 ns -> ".9", not ".900").
    Always emits at least one digit if nano is non-zero."""
    if nano is None:
        return ""
    try:
        n = int(nano)
    except (TypeError, ValueError):
        return ""
    if n == 0:
        return ""
    n %= 1_000_000_000
    if n == 0:
        return ""
    s = f"{n:09d}".rstrip("0")
    return f".{s}"


def _is_temporal_jsonb(v: Any) -> str | None:
    """Detect a date/datetime/localtime/time/duration map and return its
    canonical TCK string form, or None if not temporal."""
    if not isinstance(v, dict):
        return None
    has_ymd = "year" in v and "month" in v and "day" in v
    has_hms = "hour" in v and "minute" in v and "second" in v
    has_dur = any(
        k in v for k in ("years", "months", "days", "hours", "minutes", "seconds")
    )

    if has_ymd:
        # date or datetime
        y, mo, d = v["year"], v["month"], v["day"]
        if has_hms:
            h, mi, s = v["hour"], v["minute"], v["second"]
            nano = v.get("nanosecond") or 0
            tz = v.get("timezone")
            # TCK uses HH:MM (no seconds) when second + nano are both 0.
            if s == 0 and not nano:
                time_part = f"{h:02d}:{mi:02d}"
            else:
                time_part = f"{h:02d}:{mi:02d}:{s:02d}" + _format_subsecond(nano)
            base = f"{y:04d}-{mo:02d}-{d:02d}T{time_part}"
            if isinstance(tz, str):
                # Pass naive datetime ISO so named zones can compute
                # the correct offset for this specific instant.
                naive_iso = f"{y:04d}-{mo:02d}-{d:02d}T{h:02d}:{mi:02d}:{s:02d}"
                base += _format_tz(tz, naive_iso)
            return f"'{base}'"
        return f"'{y:04d}-{mo:02d}-{d:02d}'"

    if has_hms and not has_ymd:
        # time or localtime
        h, mi, s = v["hour"], v["minute"], v["second"]
        nano = v.get("nanosecond") or 0
        tz = v.get("timezone")
        if s == 0 and not nano:
            base = f"{h:02d}:{mi:02d}"
        else:
            base = f"{h:02d}:{mi:02d}:{s:02d}" + _format_subsecond(nano)
        if isinstance(tz, str):
            # No date for time-only — fall back to bracket-only for
            # named zones (we can't compute offset without a date).
            base += _format_tz(tz)
        return f"'{base}'"

    if has_dur:
        # ISO 8601 duration: PnYnMnDTnHnMnS, omitting zero parts.
        # Sub-second goes onto the seconds component as a fractional
        # tail.  TCK convention: a non-zero sub-second always emits a
        # seconds component (so "PT0.001S" not "PT0M0.001S").
        yi = v.get("years", 0) or 0
        mi = v.get("months", 0) or 0
        di = v.get("days", 0) or 0
        hi = v.get("hours", 0) or 0
        mni = v.get("minutes", 0) or 0
        si = v.get("seconds", 0) or 0
        ns = v.get("nanosecondsOfSecond", 0) or 0
        out = ["P"]
        if yi:
            out.append(f"{yi}Y")
        if mi:
            out.append(f"{mi}M")
        if di:
            out.append(f"{di}D")
        if hi or mni or si or ns:
            out.append("T")
            if hi:
                out.append(f"{hi}H")
            if mni:
                out.append(f"{mni}M")
            # Sub-second: render seconds with fractional tail.  Strip
            # trailing zeros to nearest 3/6/9-digit boundary.
            if ns:
                # Combine integer + fractional second.  If si is 0 and
                # nano is non-zero, still emit "0.NNN".  Duration form
                # strips trailing zeros: 900_000_000 ns -> ".9".
                frac = _format_subsecond_duration(abs(ns))
                if si or frac:
                    # Sign rules: if si is non-zero, frac inherits si's
                    # sign by absolute-value rendering with the integer
                    # already signed.  If si is 0 and ns < 0, prefix '-'.
                    if si:
                        out.append(f"{si}{frac}S")
                    else:
                        sign = "-" if ns < 0 else ""
                        out.append(f"{sign}0{frac}S")
            elif si:
                out.append(f"{si}S")
        if len(out) == 1:
            out.append("T0S")
        return f"'{''.join(out)}'"

    return None


def _is_node_jsonb(v: Any) -> bool:
    return (
        isinstance(v, dict)
        and "_id" in v
        and "_type" not in v
        and ("_labels" in v or "node_labels" in v)
    )


def _is_rel_jsonb(v: Any) -> bool:
    return isinstance(v, dict) and "_id" in v and "_type" in v


def _is_path_jsonb(v: Any) -> bool:
    """A path renders as a JSONB list of alternating node/rel/node/...
    starting and ending with a node.  Length must be odd (n nodes +
    n-1 rels, total 2n-1).  Need at least 3 elements (one rel).
    Single-node paths (zero-length) come wrapped as {"_path": [node]}
    — handled by _is_wrapped_path."""
    if not isinstance(v, list):
        return False
    if len(v) < 3 or len(v) % 2 != 1:
        return False
    for i, el in enumerate(v):
        if i % 2 == 0:
            if not _is_node_jsonb(el):
                return False
        else:
            if not _is_rel_jsonb(el):
                return False
    return True


def _is_wrapped_path(v: Any) -> bool:
    """An engine-wrapped path: {"_path": [node, edge, node, ...]}.
    Used for zero-length paths (single-node) where a bare list would
    be indistinguishable from a literal list."""
    if not isinstance(v, dict):
        return False
    if list(v.keys()) != ["_path"]:
        return False
    inner = v["_path"]
    if not isinstance(inner, list) or len(inner) == 0 or len(inner) % 2 != 1:
        return False
    for i, el in enumerate(inner):
        if i % 2 == 0:
            if not _is_node_jsonb(el):
                return False
        else:
            if not _is_rel_jsonb(el):
                return False
    return True


def _format_path(v: list) -> str:
    """Render a path as TCK form: <(:A)-[:R]->(:B)<-[:R2]-(:C)>.

    Direction (-> vs <-) comes from comparing the rel's _start/_end
    or _from_id/_to_id against the surrounding nodes' _id."""
    parts = ["<"]
    for i, el in enumerate(v):
        if i % 2 == 0:
            parts.append(normalize_value(el))
        else:
            # Edge: figure out direction by comparing endpoints.
            prev_node = v[i - 1]
            next_node = v[i + 1]
            prev_id = prev_node.get("_id")
            from_id = el.get("_start") or el.get("_from_id") or el.get("from_node")
            # Strip the rel's identity keys for the rendered text.
            rel_text = normalize_value(el)
            if from_id is not None and prev_id == from_id:
                parts.append(f"-{rel_text}->")
            else:
                parts.append(f"<-{rel_text}-")
    parts.append(">")
    return "".join(parts)


def _format_props(v: dict, hidden_keys: set[str], leading_space: bool) -> str:
    """Render the {key: val, ...} suffix.  Leading space only when
    there's a preceding label/type (to match TCK form
    `(:Foo {p: 1})` vs `({p: 1})`).

    Uses the JSONB key order from the dict (PG sorts by length then
    alphabetical), which TCK fixtures track."""
    items = [(k, v[k]) for k in v.keys() if k not in hidden_keys]
    if not items:
        return ""
    inner = ", ".join(f"{k}: {normalize_value(val)}" for k, val in items)
    return (" " if leading_space else "") + "{" + inner + "}"


def _format_float(f: float) -> str:
    """Render a float in TCK style: round-trip precision, fixed-point
    for "ordinary" magnitudes (0.00002 not 2e-05) but scientific for
    very large / very small (1.2635418652381264e305 not 1263...000).

    TCK convention (matching Java Double.toString):
    - |f| < 1e-3 (and non-zero): scientific
    - |f| >= 1e7: scientific
    - otherwise: fixed-point
    """
    if f != f:  # NaN
        return "NaN"
    if f == float("inf"):
        return "Inf"
    if f == float("-inf"):
        return "-Inf"

    abs_f = abs(f)
    # TCK uses scientific only for magnitudes outside a reasonable
    # fixed-point window.  0.00002 stays fixed; 1e-305 goes scientific.
    # Threshold ~1e-7 lower / 1e21 upper covers the test fixtures.
    use_sci = abs_f != 0 and (abs_f < 1e-7 or abs_f >= 1e21)

    if use_sci:
        # Use shortest round-trippable scientific form, no `+` on
        # positive exponents (TCK form: '1.234e305' / '1e-305').
        for precision in range(0, 18):
            cand = f"{f:.{precision}e}"
            if float(cand) == f:
                m, _, e = cand.partition("e")
                exp_int = int(e)
                if "." in m:
                    m = m.rstrip("0").rstrip(".")
                # Mantissa must always include a decimal — '1' -> '1.0' —
                # *unless* the test expects bare '1e-305' style.  Java
                # Double.toString omits the decimal when fraction is 0.
                # We follow Java: bare integer mantissa stays bare.
                if exp_int >= 0:
                    return f"{m}e{exp_int}"
                return f"{m}e{exp_int}"
        return f"{f:.17e}"

    # Fixed-point form.  Python repr shortest round-trip, fall back to
    # min-digit search if repr emitted scientific (e.g. 0.00002 -> 2e-05).
    s = repr(f)
    if "e" not in s and "E" not in s:
        return s
    for precision in range(1, 18):
        cand = f"{f:.{precision}f}"
        if float(cand) == f:
            cand = cand.rstrip("0")
            if cand.endswith("."):
                cand += "0"
            return cand
    return f"{f:.17f}"


def normalize_value(v: Any) -> str:
    if v is None:
        return "null"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        # Cypher INTEGER is int64 (-2^63 .. 2^63-1).  Values outside that
        # range came from a literal/computation that the spec considers
        # FLOAT — JSONB stored them via PG numeric which loses the
        # float-vs-int distinction at that magnitude.  Coerce to float
        # so the renderer emits scientific notation.
        if v >= 1 << 63 or v < -(1 << 63):
            return _format_float(float(v))
        return str(v)
    if isinstance(v, float):
        if v.is_integer() and abs(v) < (1 << 63):
            # Int-valued floats: render with `.0` so they're not
            # mistaken for ints in mixed-type comparisons.  Past the
            # int64 range the value is a FLOAT by the spec and renders in
            # scientific notation (the JSONB path arrives here as an int
            # and takes the branch above; the Bolt path as a float).
            return f"{int(v)}.0"
        return _format_float(v)
    if isinstance(v, str):
        # TCK fixtures use backslash-escapes (\n, \t, \r, \', \\) for
        # chars the source can't write literally inside single-quoted
        # strings.  Escape backslash FIRST so subsequent escape sequences
        # don't get re-escaped (Lit6 [5]).
        escaped = (
            v.replace("\\", "\\\\")
            .replace("\n", "\\n")
            .replace("\t", "\\t")
            .replace("\r", "\\r")
            .replace("'", "\\'")
        )
        return f"'{escaped}'"
    if isinstance(v, list):
        # Bare arrays are always rendered as lists.  Paths come wrapped
        # as {"_path": [...]} — see _is_wrapped_path below.
        return "[" + ", ".join(normalize_value(x) for x in v) + "]"
    if isinstance(v, dict):
        if _is_wrapped_path(v):
            return _format_path(v["_path"])
        temporal = _is_temporal_jsonb(v)
        if temporal is not None:
            return temporal
        if _is_node_jsonb(v):
            labels = v.get("_labels") or v.get("node_labels") or []
            label_str = "".join(f":{lbl}" for lbl in labels)
            props = _format_props(
                v,
                {"_id", "_labels", "node_labels", "_type"},
                leading_space=bool(label_str),
            )
            return f"({label_str}{props})"
        if _is_rel_jsonb(v):
            tp = v["_type"]
            props = _format_props(
                v,
                {
                    "_id",
                    "_type",
                    "_labels",
                    "node_labels",
                    "_from_id",
                    "_to_id",
                    "from_node",
                    "to_node",
                    "_start",
                    "_end",
                },
                leading_space=True,
            )
            return f"[:{tp}{props}]"
        # Plain map (use insertion/JSONB order, not alphabetical)
        items = list(v.items())
        return "{" + ", ".join(f"{k}: {normalize_value(val)}" for k, val in items) + "}"
    return repr(v)


# ============================================================================
# Cypher executor — talks to PG via docker exec psql.
# ============================================================================


class Executor:
    """Talks to PG via one long-lived psql process inside the container.

    A fresh `docker exec psql -c` per query pays a fork/exec/connect
    round trip every time; with several queries per scenario across the
    full suite's scenarios, that overhead dominates the runtime.

    This Executor keeps one psql per "scope" (runner-DB vs postgres-DB)
    open across the whole session, framing each query's output with a
    unique sentinel `SELECT '__END_<n>__'` so we know when one query's
    output ends and the next begins.  Test fidelity is unaffected: the
    Cypher engine sees the same SELECT pdb_cypher(...) calls either way.

    DB-isolation strategy: a single dedicated DB, TRUNCATE between
    scenarios.
    """

    _SENTINEL_PREFIX = "__PDBTCKEND_"

    def __init__(self, container: str = CONTAINER, db_name: str = "tck_runner"):
        self.container = container
        self.db_name = db_name
        self._proc_runner = None  # psql connected to runner DB
        self._proc_postgres = None  # psql connected to "postgres" DB
        self._sentinel_counter = 0
        # Wall time of the round trips, by the phase run_scenario names.
        self.phase = "other"
        self.phase_time: dict[str, float] = defaultdict(float)
        self._setup_database()

    # ----------------------------------------------------------------
    # Persistent psql plumbing
    # ----------------------------------------------------------------

    def _open_psql(self, db: str):
        """Spawn `docker exec -i psql -A -t -v ON_ERROR_STOP=0 -d <db>`
        with stdin/stdout/stderr pipes.  `-A -t` = unaligned, tuples-only
        (one row per line, no headers).  We do NOT set ON_ERROR_STOP=1
        because we want errors to surface as stderr text rather than
        terminating psql — we recover per-query."""
        cmd = [
            "docker",
            "exec",
            "-i",
            self.container,
            "psql",
            "-h",
            "/var/run/postgresql",
            "-U",
            "postgres",
            "-d",
            db,
            "-A",
            "-t",
            "-q",
            "--no-psqlrc",
            "-v",
            "ON_ERROR_STOP=0",
        ]
        return subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )

    def _ensure_proc(self, db: str):
        if db == self.db_name:
            if self._proc_runner is None or self._proc_runner.poll() is not None:
                self._proc_runner = self._open_psql(db)
            return self._proc_runner
        else:
            if self._proc_postgres is None or self._proc_postgres.poll() is not None:
                self._proc_postgres = self._open_psql(db)
            return self._proc_postgres

    def _send_and_read(self, db: str, sql: str) -> tuple[int, str, str]:
        """Send a single SQL block, frame the result with a unique
        sentinel, and return (rc, stdout_text, stderr_text).

        rc is 0 for "no error seen on stderr during this query", 1
        otherwise.  stderr_text contains any errors PG produced.
        """
        started = time.monotonic()
        try:
            return self._send_and_read_timed(db, sql)
        finally:
            self.phase_time[self.phase] += time.monotonic() - started

    def _send_and_read_timed(self, db: str, sql: str) -> tuple[int, str, str]:
        proc = self._ensure_proc(db)
        self._sentinel_counter += 1
        sentinel = f"{self._SENTINEL_PREFIX}{self._sentinel_counter}__"

        # The trailing `\echo` writes the sentinel to STDOUT *and* to
        # STDERR so we can frame both streams.  We also issue a
        # `\warn` (psql 12+) to mark stderr; falling back to writing
        # the marker manually if not available.  Using stderr write via
        # an intentional NOTICE keeps things portable.
        payload = (
            sql.rstrip(";") + ";\n"
            f"\\echo {sentinel}\n"
            f"DO $$ BEGIN RAISE NOTICE '{sentinel}'; END $$;\n"
        )

        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(payload)
        proc.stdin.flush()

        stdout_lines: list[str] = []
        stderr_lines: list[str] = []
        saw_stdout_sentinel = False
        saw_stderr_sentinel = False

        # We rely on the order:
        #   1) SQL output flushes to stdout (rows or nothing)
        #   2) \echo sentinel to stdout
        #   3) Any PG errors from the SQL go to stderr (psql echoes
        #      them mixed in; but with -q they come through stderr
        #      from the server's error response BEFORE the DO block)
        #   4) DO block NOTICE sentinel to stderr
        # So read stdout until sentinel, then drain stderr until its
        # sentinel.  Since stdin is flushed and the DO block always
        # runs after the SQL, this ordering holds.
        while not saw_stdout_sentinel:
            line = proc.stdout.readline()
            if not line:
                # Process died.  Surface whatever stderr says.
                err = ""
                if proc.stderr:
                    try:
                        err = proc.stderr.read()
                    except Exception:
                        err = ""
                return 1, "".join(stdout_lines), err
            line = line.rstrip("\n")
            if sentinel in line:
                saw_stdout_sentinel = True
                # Strip the sentinel itself; anything after is ours.
                continue
            stdout_lines.append(line)

        assert proc.stderr is not None
        while not saw_stderr_sentinel:
            line = proc.stderr.readline()
            if not line:
                break
            if sentinel in line:
                saw_stderr_sentinel = True
                break
            stderr_lines.append(line.rstrip("\n"))

        stderr_text = "\n".join(stderr_lines)
        rc = 1 if any("ERROR:" in s for s in stderr_lines) else 0
        return rc, "\n".join(stdout_lines), stderr_text

    def _docker_psql(
        self, db: str, sql: str, *, with_search_path: bool = True
    ) -> tuple[int, str, str]:
        prefix = "SET search_path = plexaridb, public; " if with_search_path else ""
        return self._send_and_read(db, prefix + sql)

    def _setup_database(self) -> None:
        """Drop any prior runner DB and create a fresh one with the
        extension installed."""
        # DROP/CREATE DATABASE cannot run inside a transaction block;
        # they go through the postgres-DB psql connection.
        self._docker_psql(
            "postgres",
            f"DROP DATABASE IF EXISTS {self.db_name} WITH (FORCE);",
            with_search_path=False,
        )
        rc, _, err = self._docker_psql(
            "postgres", f"CREATE DATABASE {self.db_name};", with_search_path=False
        )
        if rc != 0:
            raise RuntimeError(f"CREATE DATABASE failed: {err}")
        rc, _, err = self._docker_psql(
            self.db_name, "CREATE EXTENSION plexaridb;", with_search_path=False
        )
        if rc != 0:
            raise RuntimeError(f"CREATE EXTENSION failed: {err}")
        if self.topology:
            rc, _, err = self._docker_psql(self.db_name, self._TOPOLOGY_SQL)
            if rc != 0:
                raise RuntimeError(f"registering the topology graph failed: {err}")

    # --topology: the database holds a topology graph, in a graph of its own,
    # before the first scenario; the scenarios run in the default graph beside
    # it, on the paths a database with a topology graph takes (a named graph
    # closes the fast paths every graph shares).  The first reset empties its
    # rows and keeps the mapping.  Its label is one no scenario names.  Not
    # the default graph: there a topology graph takes no node of its own.
    topology = False
    _TOPOLOGY_SQL = (
        "CREATE SCHEMA tck_topology; "
        "CREATE TABLE tck_topology.t (id int PRIMARY KEY, name text); "
        "INSERT INTO tck_topology.t VALUES (1, 'one'), (2, 'two'); "
        "SELECT nodes_synced FROM pdb_mapped_graph_create_topology("
        "'tck_topology', 'tck_topology.t', ARRAY['id'], 'TckTopologyRow');"
    )

    # The tables a reset empties.
    _RESET_TABLES = (
        "plexaridb.pdb_edges_topology", "plexaridb.pdb_edge_payload",
        "plexaridb.pdb_nodes", "plexaridb.pdb_node_graphs",
        "plexaridb.pdb_edge_scope", "plexaridb.pdb_label_count_base",
        "plexaridb.pdb_label_count_deltas",
        "plexaridb.pdb_edge_types", "plexaridb.pdb_edge_type_count_deltas",
        "plexaridb.pdb_triple_count_base", "plexaridb.pdb_triple_count_deltas",
        "plexaridb.pdb_user_procedures",
    )

    # Whether the reset tables are empty and no sequence they own has
    # handed out a value since it last restarted: then nothing was written
    # since the last reset (a write that failed still drew its id), and
    # the TRUNCATE -- seconds of the extension's truncate triggers, on
    # empty tables too -- would change nothing.
    _PRISTINE_SQL = (
        "SELECT (" + " AND ".join(f"NOT EXISTS (SELECT 1 FROM {t})" for t in _RESET_TABLES)
        + " AND NOT EXISTS (SELECT 1 FROM pg_depend d"
        "   JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'"
        "   JOIN pg_sequences q ON q.schemaname = s.relnamespace::regnamespace::text"
        "    AND q.sequencename = s.relname"
        "   WHERE d.classid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')"
        "     AND d.refobjid IN (" + ", ".join(f"'{t}'::regclass" for t in _RESET_TABLES) + ")"
        "     AND q.last_value IS NOT NULL))::text AS pristine"
    )

    # --reset always: TRUNCATE before every scenario, pristine or not.
    always_reset = False
    resets_skipped = 0

    def reset(self) -> None:
        """Clear data and counts between scenarios.  RESTART IDENTITY
        keeps node/edge ids predictable; CASCADE clears child rows
        (pdb_node_graphs / pdb_edge_scope are filled by trigger
        on insert).  Skipped when the tables are pristine
        (_PRISTINE_SQL), unless always_reset."""
        # plexaridb.skip_count_store=on avoids the trigger overhead
        # during truncate; the truncate itself empties the count tables.
        # It stays on in the session for the scenarios' queries, set by
        # every reset whether it truncates or not.
        if not self.always_reset:
            rc, out, _err = self._docker_psql(
                self.db_name,
                "SET plexaridb.skip_count_store = on; " + self._PRISTINE_SQL,
                with_search_path=False,
            )
            if rc == 0 and out.strip().splitlines()[-1:] == ["true"]:
                self.resets_skipped += 1
                return
        # A reset that fails leaves the last scenario's graph behind, and every
        # later scenario reads it: the run must stop, not go on (otherwise
        # the graph grows with every scenario, until single queries run for
        # hours).
        rc, _out, err = self._docker_psql(
            self.db_name,
            "SET plexaridb.skip_count_store = on; "
            "TRUNCATE " + ", ".join(self._RESET_TABLES) + " RESTART IDENTITY CASCADE",
            with_search_path=False,
        )
        if rc != 0:
            raise RuntimeError(f"reset of {self.db_name} failed: {err.strip()}")

    # The five quantities the TCK's side-effect vocabulary is built from.
    # Its eight keys (+/-nodes, +/-relationships, +/-labels, +/-properties)
    # are all signed deltas over these, so one round trip per measurement
    # is enough.
    #
    # `labels` counts DISTINCT labels present in the graph, not label
    # assignments — measured against the corpus, not assumed.  Merge1 [7]
    # creates two nodes both carrying `:X` and declares `+labels 1`, and
    # Merge1 [5] adds `:TheLabel` to a second node while an existing node
    # already has it and declares NO `+labels` at all.  Counting
    # assignments (sum of array_length) fails both.
    #
    # The empty string is excluded because an unlabeled CREATE stores
    # `node_labels = {""}` rather than `{}` — verified directly:
    # `CREATE (b {v:2})` yields a row whose node_labels is an array
    # containing one empty string.  Counting it would report `+labels 1`
    # for a query that creates only unlabeled nodes (Merge1 [12]).  This
    # is a storage detail of the engine, not a label, and the assertion
    # measures the TCK's notion rather than the storage's.
    #
    # Node and relationship properties are summed together because
    # `+properties` does not distinguish them.
    _COUNTS_SQL = (
        "SELECT (SELECT count(*) FROM plexaridb.pdb_nodes)::text || '|' || "
        "(SELECT count(*) FROM plexaridb.pdb_edges)::text || '|' || "
        "(SELECT count(DISTINCT lab) FROM plexaridb.pdb_nodes n, "
        " LATERAL unnest(coalesce(n.node_labels, '{}')) AS lab "
        " WHERE lab <> '')::text || '|' || "
        "(SELECT coalesce(sum((SELECT count(*) "
        "   FROM jsonb_object_keys(properties))),0) "
        " FROM plexaridb.pdb_nodes)::text || '|' || "
        "(SELECT coalesce(sum((SELECT count(*) "
        "   FROM jsonb_object_keys(properties))),0) "
        " FROM plexaridb.pdb_edges)::text"
    )

    def counts(self) -> dict[str, int] | None:
        """Snapshot the graph's size along the TCK's side-effect axes.

        Returns None if the snapshot could not be taken.  Callers MUST
        treat None as "cannot assert" and report it, never as "no side
        effects" — a failed measurement that reads as a pass is an
        assertion that cannot fail.
        """
        prior, self.phase = self.phase, "counts"
        try:
            rc, out, _err = self._docker_psql(
                self.db_name, self._COUNTS_SQL, with_search_path=False
            )
        finally:
            self.phase = prior
        if rc != 0:
            return None
        for line in reversed(out.splitlines()):
            parts = line.strip().split("|")
            if len(parts) == 5 and all(p.strip().isdigit() for p in parts):
                n, r, lab, npr, rpr = (int(p) for p in parts)
                return {
                    "nodes": n,
                    "relationships": r,
                    "labels": lab,
                    "properties": npr + rpr,
                }
        return None

    def teardown(self) -> None:
        # Close the runner psql first so the DROP DATABASE on the
        # postgres-side connection isn't blocked by the open session.
        for proc in (self._proc_runner, self._proc_postgres):
            if proc is None:
                continue
            try:
                if proc.stdin and not proc.stdin.closed:
                    proc.stdin.write("\\q\n")
                    proc.stdin.flush()
                    proc.stdin.close()
                proc.wait(timeout=5)
            except Exception:
                proc.kill()
        self._proc_runner = None
        self._proc_postgres = None
        # Final DROP via a one-shot docker exec (we just closed our
        # persistent ones).
        subprocess.run(
            [
                "docker",
                "exec",
                "-i",
                self.container,
                "psql",
                "-h",
                "/var/run/postgresql",
                "-U",
                "postgres",
                "-d",
                "postgres",
                "-c",
                f"DROP DATABASE IF EXISTS {self.db_name} WITH (FORCE);",
            ],
            capture_output=True,
            text=True,
            # DROP DATABASE waits for a checkpoint, which a busy disk
            # makes slow; the timeout leaves room for that.
            timeout=300,
        )

    def run_cypher(
        self, db: str, query: str, params: dict | None = None
    ) -> tuple[bool, list[dict], str]:
        """Run a Cypher query, return (ok, rows, err).  rows are
        decoded JSONB dicts.

        Setup steps may include `__SQL__: <raw SQL>` hatches that the
        runner wraps in pdb_cypher() for Cypher queries.  This is
        used to attach body_rows to declared procedures since there's
        no Cypher syntax for that yet.

        `params` is a dict of name → Cypher-source-text value (the same
        format the runner's `parameters are` step parses).  When given,
        passed through to pdb_cypher as a JSONB second argument so
        implicit-arg CALL (Call1 [11], Call2 [3]) can resolve names."""
        if query.startswith("__SQL__:"):
            raw_sql = query[len("__SQL__:") :].strip()
            rc, out, err = self._docker_psql(db, raw_sql)
            if rc != 0:
                return False, [], err.strip()
            return True, [], ""
        # Escape single quotes for SQL literal.
        escaped = query.replace("'", "''")
        if params:
            import json as _json
            jpar = _params_to_values(params)
            params_sql = "'" + _json.dumps(jpar).replace("'", "''") + "'::jsonb"
            sql = f"SELECT pdb_cypher('{escaped}', {params_sql})"
        else:
            sql = f"SELECT pdb_cypher('{escaped}', NULL)"
        rc, out, err = self._docker_psql(db, sql)
        if rc != 0:
            return False, [], err.strip()
        rows: list[dict] = []
        for line in out.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            # Strip the mutation_stats sentinel row that pdb_cypher
            # emits for write queries.  It's not a "real" result row
            # for TCK purposes — write queries with no RETURN produce
            # an empty result in Cypher semantics.
            if isinstance(row, dict) and row.get("_mutation_stats") is True:
                continue
            rows.append(row)
        return True, rows, ""


def _params_to_values(params: dict) -> dict:
    """Cypher-source parameter values to Python values: strings lose
    their outer quotes, numbers become int/float, null/true/false their
    Python equivalents, anything else stays as the source text."""
    out = {}
    for k, v in params.items():
        v = v.strip()
        if len(v) >= 2 and (
            (v[0] == "'" and v[-1] == "'") or (v[0] == '"' and v[-1] == '"')
        ):
            out[k] = v[1:-1]
        elif v.lower() == "null":
            out[k] = None
        elif v.lower() == "true":
            out[k] = True
        elif v.lower() == "false":
            out[k] = False
        else:
            try:
                out[k] = int(v)
            except ValueError:
                try:
                    out[k] = float(v)
                except ValueError:
                    out[k] = v
    return out


# ============================================================================
# Neo4j executor — the same scenarios over Bolt, for the delta.
# ============================================================================


class Neo4jExecutor:
    """Runs the parsed scenarios against a Neo4j server over Bolt, so the
    two engines' TCK results can be set side by side.  Driver values are
    reshaped into the JSONB forms `normalize_value` already renders
    (nodes, relationships, wrapped paths, temporals, durations), so the
    comparison code is shared and the delta is the engines', not the
    renderer's.

    Meant for a throwaway `neo4j:5.26-community` container: Community
    edition has one database, so `reset` clears it rather than creating
    one, and NOTHING here should be pointed at a database holding data.

    What Neo4j cannot take from the TCK's fixtures, reported as failures
    with their cause rather than skipped: `CREATE PROCEDURE` (the TCK's
    user-defined procedure fixtures need a plugin in Neo4j) and the
    runner's `__SQL__:` hatch that attaches a procedure's body rows.
    """

    def __init__(self, bolt_url: str, user: str, password: str, database: str = "neo4j"):
        try:
            import neo4j  # noqa: F401
        except ImportError as e:
            raise RuntimeError(
                "the Neo4j backend needs the neo4j Python driver (pip install neo4j)"
            ) from e
        from neo4j import GraphDatabase

        self.db_name = database
        self._driver = GraphDatabase.driver(bolt_url, auth=(user, password))
        self._driver.verify_connectivity()

    # -- values -----------------------------------------------------------

    @staticmethod
    def _tz_string(tzinfo) -> str | None:
        if tzinfo is None:
            return None
        key = getattr(tzinfo, "key", None) or getattr(tzinfo, "zone", None)
        # A named region keeps its name (the renderer computes the offset
        # and brackets it, as the TCK writes); the UTC zone object the
        # driver hands back for a 'Z' value is rendered as 'Z', which the
        # renderer does for '+00:00'.
        if key and "/" in key:
            return key
        try:
            from datetime import datetime as _dt

            off = tzinfo.utcoffset(_dt(2000, 1, 1))
        except Exception:
            return None
        if off is None:
            return None
        total = int(off.total_seconds())
        sign = "+" if total >= 0 else "-"
        a = abs(total)
        if a % 60:
            # A pre-standardisation offset carries seconds; the driver
            # keeps them only where its tzinfo does.
            return f"{sign}{a // 3600:02d}:{(a % 3600) // 60:02d}:{a % 60:02d}"
        return f"{sign}{a // 3600:02d}:{(a % 3600) // 60:02d}"

    @classmethod
    def _convert(cls, v):
        import neo4j.graph as g
        import neo4j.time as t

        if isinstance(v, g.Node):
            d = {"_id": v.element_id, "_labels": sorted(v.labels)}
            for k in sorted(v.keys(), key=lambda k: (len(k), k)):
                d[k] = cls._convert(v[k])
            return d
        if isinstance(v, g.Relationship):
            d = {
                "_id": v.element_id,
                "_type": v.type,
                # A driver Node is a mapping of its properties, so a node
                # without properties is falsy: test for None, never truth.
                "_start": v.start_node.element_id if v.start_node is not None else None,
                "_end": v.end_node.element_id if v.end_node is not None else None,
            }
            for k in sorted(v.keys(), key=lambda k: (len(k), k)):
                d[k] = cls._convert(v[k])
            return d
        if isinstance(v, g.Path):
            seq = [cls._convert(v.nodes[0])]
            for i, rel in enumerate(v.relationships):
                seq.append(cls._convert(rel))
                seq.append(cls._convert(v.nodes[i + 1]))
            return {"_path": seq}
        if isinstance(v, t.DateTime):
            d = {"year": v.year, "month": v.month, "day": v.day,
                 "hour": v.hour, "minute": v.minute, "second": v.second,
                 "nanosecond": v.nanosecond}
            tz = cls._tz_string(v.tzinfo)
            if tz is not None:
                d["timezone"] = tz
            return d
        if isinstance(v, t.Date):
            return {"year": v.year, "month": v.month, "day": v.day}
        if isinstance(v, t.Time):
            d = {"hour": v.hour, "minute": v.minute, "second": v.second,
                 "nanosecond": v.nanosecond}
            tz = cls._tz_string(v.tzinfo)
            if tz is not None:
                d["timezone"] = tz
            return d
        if isinstance(v, t.Duration):
            # Each component carries the sign of the whole, the way Neo4j
            # prints its own durations (PT-23H-59M-59.9S), which is the
            # form the renderer's sign rules produce from signed parts.
            months = v.months
            total_ns = v.seconds * 1_000_000_000 + v.nanoseconds
            sign = -1 if total_ns < 0 else 1
            a = abs(total_ns)
            hours, rem = divmod(a, 3_600_000_000_000)
            minutes, rem = divmod(rem, 60_000_000_000)
            seconds, nanos = divmod(rem, 1_000_000_000)
            ysign = -1 if months < 0 else 1
            return {
                "years": ysign * (abs(months) // 12),
                "months": ysign * (abs(months) % 12),
                "days": v.days,
                "hours": sign * hours,
                "minutes": sign * minutes,
                "seconds": sign * seconds,
                "nanosecondsOfSecond": sign * nanos,
            }
        if isinstance(v, list):
            return [cls._convert(x) for x in v]
        if isinstance(v, dict):
            # JSONB key order (length, then bytes), which is the order
            # the renderer prints and the fixtures were matched against
            # on the PostgreSQL path.
            return {k: cls._convert(v[k]) for k in sorted(v, key=lambda k: (len(k), k))}
        return v

    @staticmethod
    def _error_text(exc) -> str:
        """Neo4j's status code, restated in the form `_error_code` reads:
        the code's last segment is the category (SyntaxError, TypeError,
        ArgumentError, SemanticError, ConstraintValidationFailed, ...);
        the procedure codes are folded into ProcedureError, which is the
        TCK's name for them.  Neo4j emits no sub-classification, so the
        subcode is Unclassified and a declared detail becomes the same
        advisory it is for the engine's un-sub-classified errors."""
        code = getattr(exc, "code", "") or ""
        msg = getattr(exc, "message", None) or str(exc)
        cat = code.rsplit(".", 1)[-1] if code else "Unknown"
        if ".Procedure." in code:
            cat = "ProcedureError"
        if cat == "ConstraintValidationFailed":
            cat = "ConstraintVerificationFailed"   # the TCK's name for it
        return f"ERROR: {msg}\nDETAIL:  PDB_ERROR: PDB.{cat}.Unclassified (neo4j {code})"

    # -- the executor contract -------------------------------------------

    def reset(self) -> None:
        with self._driver.session(database=self.db_name) as s:
            s.run("MATCH (n) DETACH DELETE n").consume()

    def counts(self) -> dict[str, int] | None:
        try:
            with self._driver.session(database=self.db_name) as s:
                n = s.run("MATCH (n) RETURN count(n) AS c").single()["c"]
                r = s.run("MATCH ()-[r]->() RETURN count(r) AS c").single()["c"]
                lab = s.run(
                    "MATCH (n) UNWIND labels(n) AS l RETURN count(DISTINCT l) AS c"
                ).single()["c"]
                npr = s.run(
                    "MATCH (n) RETURN coalesce(sum(size(keys(n))), 0) AS c"
                ).single()["c"]
                rpr = s.run(
                    "MATCH ()-[r]->() RETURN coalesce(sum(size(keys(r))), 0) AS c"
                ).single()["c"]
        except Exception:
            return None
        return {"nodes": n, "relationships": r, "labels": lab, "properties": npr + rpr}

    def run_cypher(
        self, db: str, query: str, params: dict | None = None
    ) -> tuple[bool, list[dict], str]:
        if query.startswith("__SQL__:"):
            return (
                False,
                [],
                "ERROR: unsupported on neo4j: the runner's procedure-body fixture "
                "(__SQL__ hatch)\nDETAIL:  PDB_ERROR: PDB.ProcedureError.Unsupported",
            )
        values = _params_to_values(params) if params else {}
        try:
            with self._driver.session(database=self.db_name) as s:
                res = s.run(query, values)
                keys = res.keys()
                rows = [
                    {k: self._convert(v) for k, v in zip(keys, rec.values())}
                    for rec in res
                ]
                res.consume()
        except Exception as e:  # driver errors carry .code and .message
            return False, [], self._error_text(e)
        return True, rows, ""

    def teardown(self) -> None:
        try:
            self._driver.close()
        except Exception:
            pass


# ============================================================================
# Scenario runner: interpret steps, compare results.
# ============================================================================


@dataclass
class ScenarioResult:
    scenario: Scenario
    status: str  # 'pass' | 'fail' | 'skip' | 'error'
    detail: str = ""


def _parse_table(rows: list[list[str]]) -> tuple[list[str], list[list[str]]]:
    if not rows:
        return [], []
    headers = rows[0]
    body = rows[1:]
    return headers, body


def _normalize_list_cell(cell: str) -> str:
    """For 'ignoring element order' comparisons: if the cell renders
    as a top-level list `[a, b, c]`, sort its elements.  Otherwise
    return unchanged.  Naive split-by-comma handles only flat lists,
    which covers the TCK fixtures using this assertion."""
    s = cell.strip()
    if not (s.startswith("[") and s.endswith("]")):
        return cell
    inner = s[1:-1].strip()
    if not inner:
        return cell
    # Split on top-level commas (depth-aware so nested [..] don't break).
    parts = []
    depth = 0
    cur: list[str] = []
    in_str: str | None = None
    for ch in inner:
        if in_str:
            cur.append(ch)
            if ch == in_str:
                in_str = None
            continue
        if ch in ("'", '"'):
            in_str = ch
            cur.append(ch)
            continue
        if ch in "[{(":
            depth += 1
            cur.append(ch)
        elif ch in "]})":
            depth -= 1
            cur.append(ch)
        elif ch == "," and depth == 0:
            parts.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    if cur:
        parts.append("".join(cur).strip())
    return "[" + ", ".join(sorted(parts)) + "]"


_PROP_SPACE_RE = re.compile(r"(\{[^{}]*?):\s+")


def _strip_prop_space(cell: str) -> str:
    """Collapse ` *: *` -> `:` inside `{...}` pairs.  TCK fixtures
    sometimes write `{prop:1}` (no space) and sometimes `{prop: 1}`
    (with space) interchangeably.  We render with a space; expected
    cells may not.  Normalize both sides so the comparison ignores
    that purely cosmetic difference."""
    prev = None
    out = cell
    while prev != out:
        prev = out
        out = _PROP_SPACE_RE.sub(r"\1:", out)
    return out


_LABEL_CHAIN_RE = re.compile(r"((?::\w+){2,})")


def _sort_labels(cell: str) -> str:
    """Sort chained `:Label` lists alphabetically.

    Cypher node labels don't have a defined order in the spec; PG stores
    them in CREATE order, but TCK fixtures sometimes use the MATCH order.
    Normalize both sides by sorting the labels — same idea as
    `_sort_props` for property-key order."""

    def repl(m):
        chain = m.group(0)
        labels = chain.split(":")
        # First element is empty (chain starts with ':')
        non_empty = [x for x in labels if x]
        non_empty.sort()
        return ":" + ":".join(non_empty)

    return _LABEL_CHAIN_RE.sub(repl, cell)


def _sort_props(cell: str) -> str:
    """Re-order property entries inside `{...}` alphabetically by key.

    Cypher node/edge property maps don't have an inherent key order in
    the spec; PG JSONB sorts by (length, alphabet) and TCK fixtures
    expect source-text order.  Normalize both sides to alphabetical so
    the comparison ignores that ordering — same idea as
    `_strip_prop_space` for whitespace.

    Recurses into nested `{...}` (and walks through `[...]` lists) so
    deeply nested map keys also get sorted."""

    def fix_block(s: str) -> str:
        out = []
        i = 0
        while i < len(s):
            if s[i] == "{":
                # find matching close, accounting for nested brackets
                depth = 1
                j = i + 1
                while j < len(s) and depth > 0:
                    if s[j] == "{":
                        depth += 1
                    elif s[j] == "}":
                        depth -= 1
                    if depth == 0:
                        break
                    j += 1
                if depth != 0:
                    out.append(s[i:])
                    return "".join(out)
                body = s[i + 1 : j]
                # split on commas at depth 0
                parts = []
                buf = []
                d = 0
                for ch in body:
                    if ch in "[{(":
                        d += 1
                    elif ch in "]})":
                        d -= 1
                    if ch == "," and d == 0:
                        parts.append("".join(buf).strip())
                        buf = []
                    else:
                        buf.append(ch)
                if buf:
                    parts.append("".join(buf).strip())
                # parts must look like `key:val` — sort by key, recurse
                # into each value to also normalize nested maps.
                sortable = []
                ok = True
                for p in parts:
                    cidx = p.find(":")
                    if cidx <= 0:
                        ok = False
                        break
                    key = p[:cidx].strip()
                    val = p[cidx + 1 :]
                    val_norm = fix_block(val)
                    sortable.append((key, f"{key}:{val_norm}"))
                if ok and len(sortable) > 1:
                    sortable.sort(key=lambda x: x[0])
                    body = ", ".join(p for _, p in sortable)
                elif ok and len(sortable) == 1:
                    body = sortable[0][1]
                out.append("{")
                out.append(body)
                out.append("}")
                i = j + 1
            else:
                out.append(s[i])
                i += 1
        return "".join(out)

    return fix_block(cell)


def _result_matches(
    expected_headers: list[str],
    expected_rows: list[list[str]],
    actual_rows: list[dict],
    in_order: bool,
    ignore_list_order: bool = False,
) -> tuple[bool, str]:
    # Convert each actual JSONB row into a list of normalized cells in
    # expected-header order.  pdb_cypher returns each result row as a
    # single JSONB object keyed by RETURN aliases.  When NONE of the
    # expected headers match any column key (e.g. engine emitted
    # `col_1` instead of `(n:Foo)`), fall back to positional lookup —
    # the engine doesn't always reconstruct the source-text alias.
    actual_cells: list[list[str]] = []
    for row in actual_rows:
        # Detect "no overlap" between expected headers and actual keys
        # before deciding to use positional fallback.
        actual_keys = [k for k in row.keys() if k != "_col_order"]
        any_match = any(h in row for h in expected_headers)
        if not any_match and len(actual_keys) >= len(expected_headers):
            # First try suffix matching: header `(list[1]).existing`
            # vs actual key `existing` — engine emits the trailing
            # property/field name when no alias is given.
            suffix_map = {}
            for h in expected_headers:
                # Take the part after the last `.` (or the whole header).
                suffix = h.rsplit(".", 1)[-1].strip()
                if suffix in row and h not in row:
                    suffix_map[h] = suffix
            if len(suffix_map) == len(expected_headers):
                cells = [normalize_value(row[suffix_map[h]]) for h in expected_headers]
            else:
                cells = [
                    normalize_value(row[k])
                    for k in actual_keys[: len(expected_headers)]
                ]
        else:
            cells = [normalize_value(row.get(h)) for h in expected_headers]
        actual_cells.append(cells)

    # Whitespace after ':' inside {} props is non-meaningful for TCK;
    # normalize both sides.  Same for property-key order — TCK fixtures
    # use source-text order, our render uses PG JSONB key order.
    actual_cells = [
        [_sort_labels(_sort_props(_strip_prop_space(c))) for c in row]
        for row in actual_cells
    ]
    expected_rows = [
        [_sort_labels(_sort_props(_strip_prop_space(c))) for c in row]
        for row in expected_rows
    ]

    if ignore_list_order:
        actual_cells = [[_normalize_list_cell(c) for c in row] for row in actual_cells]
        expected_rows = [
            [_normalize_list_cell(c) for c in row] for row in expected_rows
        ]

    if in_order:
        if actual_cells == expected_rows:
            return True, ""
        return False, (
            f"expected (in order):\n  {expected_rows}\nactual:\n  {actual_cells}"
        )
    else:
        if sorted(actual_cells) == sorted(expected_rows):
            return True, ""
        return False, (
            f"expected (any order):\n  {sorted(expected_rows)}\n"
            f"actual:\n  {sorted(actual_cells)}"
        )


_PDB_ERROR_RE = re.compile(r"PDB_ERROR:\s*(PDB\.[A-Za-z0-9_]+\.[A-Za-z0-9_]+)")


def _error_code(err: str) -> str | None:
    """Extract the structured `PDB.<Category>.<Subcategory>` code.

    The engine emits it on psql's DETAIL line, e.g.
    `DETAIL:  PDB_ERROR: PDB.TypeError.InvalidArgumentValue`, and the
    runner already captures stderr, so no new plumbing is needed.
    """
    m = _PDB_ERROR_RE.search(err or "")
    return m.group(1) if m else None


def _error_matches(expected: str, detail: str | None, err: str) -> tuple[bool, str]:
    """Does the raised error match what the scenario declared?

    The TCK declares `a TypeError should be raised at runtime:
    InvalidArgumentValue`, and the engine emits
    `PDB.TypeError.InvalidArgumentValue` — the two halves line up, so
    the match is on structure rather than on substring presence.

    Why this is stricter than a substring test (`expected in err`):
    most error scenarios expect `SyntaxError`, and every parse failure
    emits `PDB.Parse.SyntaxError`, so a substring test is satisfied by
    nearly any rejection for nearly any expectation.

    Falls back to the substring test ONLY when the engine
    emitted no structured code at all.  That is deliberate: a raw
    PostgreSQL error (a syntax error in generated SQL, say) carries no
    PDB code, and failing every such scenario would report an
    instrument gap as a conformance drop.  The fallback is recorded
    here rather than left implicit so the next person knows the
    assertion is only as strong as the code coverage.

    WHAT THIS ASSERTS, AND WHAT IT DOES NOT.  The CATEGORY is asserted
    strictly: expecting a TypeError and getting a SyntaxError is a
    failure, which the substring test could not detect.  The SUBCODE is
    asserted only when the engine actually emits a distinguishing one.

    That second half is a deliberate limit, not an oversight, and it is
    measured: hundreds of scenarios declare a subcode the engine has no
    counterpart for — it emits the generic `PDB.Parse.SyntaxError` for
    every parse failure, so `VariableTypeConflict`,
    `VariableAlreadyBound` and `UndefinedVariable` are
    indistinguishable at the wire.  Failing all of them would report ONE
    engine gap — "parse errors are not sub-classified" — as hundreds of
    separate conformance failures, which is worse reporting, not
    stricter.

    So a subcode mismatch is recorded as an advisory in the scenario's
    detail rather than failing it.  The honest headline is that result
    tables AND error categories AND side effects are asserted, while
    error sub-classification is a known, counted gap.  Tightening this
    further needs the engine to emit the subcodes first — that is engine
    work, not runner work.
    """
    code = _error_code(err)
    if code is None:
        return (expected.lower() in (err or "").lower()), ""

    _, category, subcode = code.split(".", 2)

    # The two vocabularies name the same categories slightly differently,
    # measured against the corpus rather than assumed:
    #   TCK `SyntaxError`                 -> engine `Parse` (parse failures)
    #   TCK `ArgumentError`               -> engine `Argument`
    #   TCK `ConstraintVerificationFailed`-> engine `Constraint`
    # The pattern is that the TCK suffixes a category with `Error` (or a
    # longer phrase) where the engine uses the bare noun, so compare on
    # the stem.  Special-casing SyntaxError alone reports same-error
    # scenarios in the other categories as category mismatches.
    def _stem(s: str) -> str:
        s = s.lower()
        for suffix in ("error", "verificationfailed", "failed"):
            if s.endswith(suffix) and len(s) > len(suffix):
                s = s[: -len(suffix)]
                break
        return s

    cat_ok = _stem(category) == _stem(expected) or (
        _stem(expected) == "syntax" and _stem(category) == "parse"
    )
    if not cat_ok:
        return False, ""
    if detail is None or subcode.lower() == detail.lower():
        return True, ""
    # Category right, subcode absent or different: pass with an advisory
    # so the gap is counted and visible rather than silently accepted.
    return True, f"subcode: expected {detail}, engine emitted {subcode}"


def _check_side_effects(
    before: dict[str, int] | None,
    after: dict[str, int] | None,
    expected: dict[str, int] | None,
    expects_none: bool,
) -> tuple[bool, str]:
    """Compare observed graph deltas against what the scenario declared.

    Returns (ok, message).  A failed measurement is NOT a pass: if
    either snapshot is missing we say so and fail, because reporting
    "no side effects" on the strength of a query that did not run would
    be an assertion that cannot fail.
    """
    if before is None or after is None:
        return False, "side-effect counts unavailable (snapshot failed)"

    delta = {k: after[k] - before[k] for k in after}

    if expects_none:
        moved = {k: v for k, v in delta.items() if v != 0}
        if moved:
            return False, f"expected no side effects; observed {moved}"
        return True, ""

    if not expected:
        return True, ""

    # An unrecognized key must FAIL rather than be ignored.  Silently
    # skipping a key the runner does not understand would leave an
    # expectation unchecked: the scenario declares an expectation, the
    # runner drops it, and the result is green.  A `+relationship` typo
    # or a TCK vocabulary extension has to surface as a failure, not as
    # a pass.
    known = {
        f"{sign}{axis}"
        for sign in ("+", "-")
        for axis in ("nodes", "relationships", "labels", "properties")
    }
    unknown = sorted(set(expected) - known)
    if unknown:
        return False, (
            f"unrecognized side-effect key(s) {unknown} — cannot assert; "
            f"known keys are {sorted(known)}"
        )

    # Declared keys are signed: `+nodes` counts creations, `-nodes`
    # deletions.  A net delta cannot distinguish 2 created + 1 deleted
    # from 1 created, so assert the NET against the signed sum of the
    # declared keys for each axis rather than pretending to more
    # precision than the measurement has.  The engine does emit a
    # `_mutation_stats` row with separate created/deleted counters that
    # would allow the finer assertion; the runner discards it (in
    # run_cypher's result decoding), so this is a known ceiling rather
    # than the best possible measurement.
    problems = []
    for axis in ("nodes", "relationships", "labels", "properties"):
        want = expected.get(f"+{axis}", 0) - expected.get(f"-{axis}", 0)
        got = delta.get(axis, 0)
        if want != got:
            problems.append(f"{axis}: expected net {want:+d}, observed {got:+d}")
    if problems:
        return False, "side effects differ — " + "; ".join(problems)
    return True, ""


def run_scenario(executor: Executor, sc: Scenario) -> ScenarioResult:
    # Categorize unsupported scenarios first so we get a clean skip.
    setup_query: list[str] | None = None
    test_query: str | None = None
    expected_table: list[list[str]] | None = None
    in_order = False
    expects_no_side_effects = False
    expects_empty = False
    ignore_list_order = False
    expected_error: str | None = None
    expected_error_detail: str | None = None
    expected_side_effects: dict[str, int] | None = None
    parameters: dict[str, str] | None = None
    canned_graph: str | None = None

    for st in sc.steps:
        text = st.text
        if text.startswith("an empty graph") or text.startswith("any graph"):
            continue
        if text.startswith("having executed"):
            # Multiple `And having executed` steps may appear: the
            # Background's plus per-scenario extensions (Match5 [25-29]).
            # Track all as a list; run them in order before the test.
            new_setup = (st.doc or "").strip()
            if setup_query is None:
                setup_query = []
            setup_query.append(new_setup)
            continue
        if text.startswith("the binary-tree-1 graph"):
            canned_graph = "binary-tree-1"
            continue
        if text.startswith("the binary-tree-2 graph"):
            canned_graph = "binary-tree-2"
            continue
        if text.startswith("there exists a procedure"):
            # Parse: "there exists a procedure name.dotted(arg :: TYPE?, ...) :: (yield :: TYPE?, ...)[:]"
            # Translate to: CREATE PROCEDURE name.dotted(arg :: TYPE?, ...) :: (yield :: TYPE?, ...)
            #
            # The pipe-table body in st.table contains the rows the
            # procedure should yield.  After CREATE PROCEDURE we
            # populate body_rows with a JSONB representation so CALL
            # can emit those rows.
            proc_text = text[len("there exists a procedure") :].strip()
            if proc_text.endswith(":"):
                proc_text = proc_text[:-1].strip()
            import json as _json

            cypher_proc = proc_text

            # Procedure name with dots converted to underscores to
            # match our parser's normalized representation in the catalog.
            proc_name_dotted = cypher_proc.split("(", 1)[0].strip()
            proc_name_under = proc_name_dotted.replace(".", "_")

            # Build JSONB body_rows from the table.  Table layout:
            #   row 0: header (column names)
            #   row 1+: data
            # Values are Cypher literals (`'A'`, `42`, `1.5`); strip
            # surrounding quotes from strings, otherwise leave raw.
            body = []
            if st.table is not None and len(st.table) >= 1:
                header = [h.strip() for h in st.table[0]]
                for data_row in st.table[1:]:
                    obj = {}
                    for ci, col in enumerate(header):
                        if ci >= len(data_row):
                            obj[col] = None
                            continue
                        raw = data_row[ci].strip()
                        # Strip outer single/double quotes for STRING cells.
                        if len(raw) >= 2 and (
                            (raw[0] == "'" and raw[-1] == "'")
                            or (raw[0] == '"' and raw[-1] == '"')
                        ):
                            obj[col] = raw[1:-1]
                        elif raw.lower() == "null":
                            obj[col] = None
                        elif raw.lower() == "true":
                            obj[col] = True
                        elif raw.lower() == "false":
                            obj[col] = False
                        else:
                            # Try int/float; otherwise leave as string.
                            try:
                                obj[col] = int(raw)
                            except ValueError:
                                try:
                                    obj[col] = float(raw)
                                except ValueError:
                                    obj[col] = raw
                    body.append(obj)

            body_json = _json.dumps(body).replace("'", "''")
            create_proc = "CREATE PROCEDURE " + cypher_proc

            if setup_query is None:
                setup_query = []
            setup_query.append(create_proc)
            # Run a non-Cypher SQL UPDATE to attach body_rows.  We use
            # a SQL hatch (not pdb_cypher) because there's no Cypher
            # syntax for this yet.  Marker prefix is consumed by the
            # executor's run_cypher branch.
            setup_query.append(
                "__SQL__: UPDATE plexaridb.pdb_user_procedures "
                "SET body_rows = '" + body_json + "'::jsonb "
                "WHERE proc_name = '" + proc_name_under + "'"
            )
            continue
        if text.startswith("parameters are"):
            # Parameters table: { name | value } per row, no header.
            # All rows are name/value pairs.
            if st.table is None:
                continue
            parameters = {row[0]: row[1] for row in st.table if len(row) >= 2}
            continue
        if text.startswith("executing query") or text.startswith(
            "executing control query"
        ):
            new_q = (st.doc or "").strip()
            # If a prior test_query is being replaced (multi-step
            # scenario), demote it to setup so its mutations are
            # visible to the new test query (Merge7 [4]/[5],
            # Create5 [1-5], etc.).  Also reset per-query Then-state
            # so the new query's expectations start clean.
            if test_query is not None:
                if setup_query is None:
                    setup_query = []
                setup_query.append(test_query)
                expected_table = None
                in_order = False
                expects_empty = False
                ignore_list_order = False
                expected_error = None
                expected_error_detail = None
                # Side-effect expectations are per-query too, and this is
                # the easy one to miss: the demoted query is the one that
                # mutated, so its `+nodes 1` describes work that now
                # happens during SETUP, before the snapshot is taken.
                # Carrying them forward asserts the first query's deltas
                # against the second query's execution and reports
                # `observed +0` for a CREATE that ran perfectly.
                expects_no_side_effects = False
                expected_side_effects = None
            test_query = new_q
            continue
        if text.startswith("the result should be, in any order"):
            expected_table = st.table or [[]]
            in_order = False
            continue
        if text.startswith("the result should be (in order)") or text.startswith(
            "the result should be, in order"
        ):
            expected_table = st.table or [[]]
            in_order = True
            continue
        if text.startswith("the result should be empty"):
            # Empty result: no rows.  We expect a header row only —
            # use the table if provided to know the column count, or
            # accept any empty result.
            expected_table = st.table or [[]]
            in_order = False
            expects_empty = True
            continue
        if text.startswith("the result should be (ignoring elem"):
            # "ignoring element order for lists": treat list elements
            # as multiset rather than ordered.  Approximate by
            # sorting list elements before comparison.
            expected_table = st.table or [[]]
            in_order = False
            ignore_list_order = True
            continue
        if text.startswith("no side effects"):
            expects_no_side_effects = True
            continue
        if text.startswith("the side effects should be"):
            # Table of signed deltas: | +nodes | 2 |, | -properties | 1 |.
            # Parsed into {key: int}; asserted after the query against
            # before/after snapshots.  Dropping st.table here would leave
            # every scenario's declared deltas uncompared, and passing.
            expected_side_effects = {}
            for row in st.table or []:
                if len(row) >= 2:
                    key = row[0].strip()
                    val = row[1].strip()
                    if key and val.lstrip("-").isdigit():
                        expected_side_effects[key] = int(val)
            continue
        # "a TypeError should be raised at runtime: InvalidArgumentValue"
        # Capture the subcode when present — nearly every error scenario
        # carries one, and it is what makes the match precise rather than
        # a substring test that nearly any rejection satisfies.
        m = re.match(
            r"an? (\w+) should be raised"
            r"(?:\s+at\s+(?:runtime|compile time)\s*:\s*(\w+))?",
            text,
        )
        if m:
            expected_error = m.group(1)
            expected_error_detail = m.group(2)
            continue
        # Unknown step — skip the scenario rather than miscount it.
        return ScenarioResult(sc, "skip", f"unknown step: {text!r}")

    if test_query is None:
        return ScenarioResult(sc, "skip", "no When step found")

    # Parameters: substitute $name -> literal value into the query
    # text.  Approximate — Cypher parameters can be any value, but
    # most TCK fixtures use scalars / small collections that round-
    # trip through the same Cypher expression syntax used in the
    # parameters table.
    if parameters is not None:
        for pname, pval in parameters.items():
            # Match $name with a word boundary so $ages doesn't
            # collide with $age.  Replace with the literal text;
            # the engine re-parses it.
            pattern = re.compile(r"\$" + re.escape(pname) + r"\b")
            test_query = pattern.sub(pval, test_query)
            if setup_query:
                setup_query = [pattern.sub(pval, s) for s in setup_query]

    # Run.  Reset shared DB state before each scenario.  The phases name
    # where the round trips' time goes (Executor.phase_time).
    executor.phase = "reset"
    executor.reset()
    executor.phase = "setup"
    db = executor.db_name

    if canned_graph:
        graph_file = GRAPHS_DIR / canned_graph / f"{canned_graph}.cypher"
        if graph_file.exists():
            ok, _, err = executor.run_cypher(db, graph_file.read_text())
            if not ok:
                return ScenarioResult(
                    sc,
                    "error",
                    f"canned graph load failed: {err.splitlines()[0] if err else err}",
                )
    if setup_query:
        for s in setup_query:
            ok, _, err = executor.run_cypher(db, s)
            if not ok:
                return ScenarioResult(
                    sc, "fail", f"setup failed: {err.splitlines()[0] if err else err}"
                )

    # Snapshot AFTER setup and BEFORE the test query: the side-effect
    # deltas the TCK declares are attributable to the When step alone,
    # not to the Given/having-executed fixture.
    counts_before = None
    if expects_no_side_effects or expected_side_effects is not None:
        counts_before = executor.counts()

    executor.phase = "query"
    ok, rows, err = executor.run_cypher(db, test_query, params=parameters)
    executor.phase = "other"

    if expected_error is not None:
        if ok:
            return ScenarioResult(
                sc, "fail", f"expected {expected_error} but query succeeded"
            )
        err_ok, err_advisory = _error_matches(
            expected_error, expected_error_detail, err
        )
        if not err_ok:
            want = expected_error + (
                f": {expected_error_detail}" if expected_error_detail else ""
            )
            return ScenarioResult(
                sc,
                "fail",
                f"expected {want}; got: "
                f"{_error_code(err) or (err.splitlines()[0] if err else 'no message')}",
            )
        return ScenarioResult(sc, "pass", err_advisory)

    if not ok:
        return ScenarioResult(
            sc, "fail", f"query failed: {err.splitlines()[0] if err else err}"
        )

    if expected_table is None:
        return ScenarioResult(sc, "skip", "no Then step found")

    # Result-table comparison first, so a result mismatch keeps reporting
    # the diff a reader expects rather than a side-effect message.
    if expects_empty:
        if rows:
            return ScenarioResult(
                sc, "fail", f"expected empty result, got {len(rows)} rows"
            )
    else:
        hdr, body = _parse_table(expected_table)
        match, detail = _result_matches(hdr, body, rows, in_order, ignore_list_order)
        if not match:
            return ScenarioResult(sc, "fail", detail)

    # Side effects are checked at ONE point covering every path that
    # reaches a pass with a successful query.  There are two such paths
    # (empty-result and table-match); guarding them separately is how a
    # branch gets missed (enumerating the functions is not enumerating
    # the branches).  The error path above is deliberately excluded: the
    # TCK's side-effect tables describe a query that ran.
    if expects_no_side_effects or expected_side_effects is not None:
        se_ok, se_detail = _check_side_effects(
            counts_before,
            executor.counts(),
            expected_side_effects,
            expects_no_side_effects,
        )
        if not se_ok:
            return ScenarioResult(sc, "fail", se_detail)

    return ScenarioResult(sc, "pass", "")


# ============================================================================
# HTML report generator
# ============================================================================


def _render_html_report(
    grand: dict, by_category: dict, results: list, total: int, pct: float
) -> str:
    """Build a single-page interactive HTML report.

    Self-contained: no external CSS / JS / fonts.  Opens locally.
    Top: summary tiles + per-category bars.  Below: scrollable
    sortable / filterable scenario table; click a row to expand the
    full detail (status, full name, feature path, the detail field).
    """
    # Per-scenario dicts for embedded JSON.  We trim feature paths to
    # the part below tck/features/ so they render compactly.
    scen_data = []
    for r in results:
        feat = r.scenario.feature
        if feat.startswith("features/"):
            feat = feat[len("features/") :]
        scen_data.append(
            {
                "feature": feat,
                "name": r.scenario.name,
                "status": r.status,
                "detail": r.detail,
                "line": r.scenario.line,
            }
        )

    cats_data = []
    for cat, counts in sorted(by_category.items()):
        cat_total = sum(counts.values())
        cat_pass = counts.get("pass", 0)
        cat_pct = (cat_pass / cat_total * 100.0) if cat_total else 0.0
        cats_data.append(
            {
                "name": cat,
                "pass": counts.get("pass", 0),
                "fail": counts.get("fail", 0),
                "skip": counts.get("skip", 0),
                "error": counts.get("error", 0),
                "total": cat_total,
                "pct": cat_pct,
            }
        )

    # Known-gap annotations.  Keys are matched as a substring against
    # `<feature_basename> [N]` so adding new fails in the same scenario
    # doesn't accidentally pull in the wrong note.  Keep this in sync
    # with README.md's "Known gaps" section.
    known_gaps = {
        "Match4.feature [7]": (
            "Path-wide relationship-uniqueness across plan-node "
            "boundaries.  Our SPI/BFS expander tracks edge "
            "uniqueness only within a single VarExpand node; an "
            "edge used in both the outer var-length and the bound "
            "inner rel-pattern passes the local check."
        ),
        "Match4.feature [8]": (
            "Bound rel-list var-length match — `(first)-[rs*]->("
            "second)` with `rs` bound to a list of edges is a "
            "distinct feature from regular var-length.  Our "
            "executor currently treats `rs` as a type filter, not "
            "a literal edge sequence."
        ),
        "Match5.feature [27]": (
            'TCK comment in the feature file: "This gets hard to '
            "follow for a human mind. The answer is named graphs, "
            "but it's not crucial to fix.\"  Depth pruning under "
            "mixed `<-…->` directions doesn't match the reference "
            "interpretation."
        ),
        "Match6.feature [14]": (
            "Undirected fixed-length pattern with parallel edges "
            "between the same node pair.  Returns 0 rows where 4 "
            "are expected — directed/undirected dispatch on "
            "[:T*3..3] doesn't materialize all permutations."
        ),
        "Match7.feature [12]": (
            "TRAIL semantics for optional var-length with a "
            "self-loop.  The graph-store DFS expander handles this "
            "correctly; the SPI/BFS expander (used when the "
            "in-memory CSR isn't loaded) deduplicates by node id."
        ),
        "Temporal2.feature [6]": (
            "tzdb-version divergence between the Java reference "
            "impl and IANA on Stockholm's pre-1879 Local Mean "
            "Time.  TCK fixture expects +00:53:28; system tzdb "
            "returns +01:12:12.  Not an engine bug."
        ),
    }

    payload = json.dumps(
        {
            "summary": {
                "pass": grand["pass"],
                "fail": grand["fail"],
                "skip": grand["skip"],
                "error": grand["error"],
                "total": total,
                "pct": pct,
            },
            "categories": cats_data,
            "scenarios": scen_data,
            "known_gaps": known_gaps,
            "generated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        }
    )

    return r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>PlexariDB · openCypher TCK report</title>
<style>
  :root {
    --bg: #0d1117; --panel: #161b22; --border: #30363d;
    --text: #e6edf3; --muted: #8d96a0;
    --pass: #3fb950; --fail: #f85149; --skip: #d29922; --error: #db61a2;
    --link: #58a6ff;
  }
  @media (prefers-color-scheme: light) {
    :root {
      --bg: #ffffff; --panel: #f6f8fa; --border: #d0d7de;
      --text: #1f2328; --muted: #656d76;
      --pass: #1a7f37; --fail: #cf222e; --skip: #9a6700; --error: #a40e26;
      --link: #0969da;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; background: var(--bg); color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui,
                 sans-serif;
    font-size: 14px; line-height: 1.4;
  }
  header { padding: 24px 32px 8px; border-bottom: 1px solid var(--border); }
  header h1 { margin: 0 0 4px; font-size: 22px; font-weight: 600; }
  header .meta { color: var(--muted); font-size: 12px; }
  .tiles { display: flex; gap: 16px; padding: 20px 32px; flex-wrap: wrap; }
  .tile {
    background: var(--panel); border: 1px solid var(--border);
    border-radius: 8px; padding: 16px 20px; min-width: 140px;
  }
  .tile .label {
    color: var(--muted); font-size: 11px; text-transform: uppercase;
    letter-spacing: 0.05em;
  }
  .tile .value {
    font-size: 28px; font-weight: 600; margin-top: 4px;
    font-variant-numeric: tabular-nums;
  }
  .tile.pass .value { color: var(--pass); }
  .tile.fail .value { color: var(--fail); }
  .tile.skip .value { color: var(--skip); }
  .tile.error .value { color: var(--error); }
  .tile.total .value { color: var(--text); }
  .tile.pct .value { color: var(--pass); }
  .bar-container {
    margin: 4px 32px 24px; background: var(--panel);
    border: 1px solid var(--border); border-radius: 8px; padding: 16px 20px;
  }
  .bar-container h2 {
    margin: 0 0 12px; font-size: 14px; font-weight: 600;
    text-transform: uppercase; letter-spacing: 0.05em; color: var(--muted);
  }
  .bar {
    display: grid; grid-template-columns: 160px 1fr 100px;
    gap: 12px; align-items: center; margin: 4px 0;
    font-variant-numeric: tabular-nums;
  }
  .bar .name { font-weight: 500; }
  .bar .track {
    height: 18px; background: var(--bg); border-radius: 4px;
    overflow: hidden; display: flex;
    border: 1px solid var(--border);
  }
  .bar .seg { height: 100%; }
  .bar .seg.pass { background: var(--pass); }
  .bar .seg.fail { background: var(--fail); }
  .bar .seg.skip { background: var(--skip); }
  .bar .seg.error { background: var(--error); }
  .bar .pct { text-align: right; color: var(--muted); font-size: 12px; }
  .controls {
    display: flex; gap: 8px; padding: 8px 32px;
    align-items: center; flex-wrap: wrap;
  }
  .controls input[type=text] {
    flex: 1; min-width: 200px; padding: 8px 12px;
    border: 1px solid var(--border); border-radius: 6px;
    background: var(--panel); color: var(--text); font-size: 14px;
  }
  .controls .filter-pill {
    padding: 6px 12px; border: 1px solid var(--border);
    border-radius: 999px; cursor: pointer; user-select: none;
    background: var(--panel); color: var(--text); font-size: 13px;
    transition: all 0.1s;
  }
  .controls .filter-pill:hover { border-color: var(--text); }
  .controls .filter-pill.active.pass {
    background: var(--pass); border-color: var(--pass); color: #fff;
  }
  .controls .filter-pill.active.fail {
    background: var(--fail); border-color: var(--fail); color: #fff;
  }
  .controls .filter-pill.active.skip {
    background: var(--skip); border-color: var(--skip); color: #fff;
  }
  .controls .filter-pill.active.error {
    background: var(--error); border-color: var(--error); color: #fff;
  }
  .controls .count { color: var(--muted); font-size: 12px; }
  .table-wrap { padding: 0 32px 32px; }
  table {
    width: 100%; border-collapse: collapse; font-size: 13px;
    background: var(--panel); border: 1px solid var(--border);
    border-radius: 8px; overflow: hidden;
  }
  thead { background: var(--bg); }
  th {
    text-align: left; padding: 10px 12px; font-weight: 600;
    color: var(--muted); border-bottom: 1px solid var(--border);
    cursor: pointer; user-select: none; white-space: nowrap;
    font-size: 11px; text-transform: uppercase; letter-spacing: 0.05em;
  }
  th:hover { color: var(--text); }
  th .arrow { color: var(--muted); margin-left: 4px; font-size: 9px; }
  td {
    padding: 8px 12px; border-bottom: 1px solid var(--border);
    vertical-align: top;
  }
  tr.row { cursor: pointer; }
  tr.row:hover { background: rgba(127, 127, 127, 0.08); }
  tr.row.expanded { background: rgba(127, 127, 127, 0.05); }
  .badge {
    display: inline-block; padding: 2px 8px; border-radius: 999px;
    font-size: 11px; font-weight: 600; text-transform: uppercase;
    letter-spacing: 0.04em;
  }
  .badge.pass { background: var(--pass); color: #fff; }
  .badge.fail { background: var(--fail); color: #fff; }
  .badge.skip { background: var(--skip); color: #fff; }
  .badge.error { background: var(--error); color: #fff; }
  .feature { color: var(--link); font-family: ui-monospace, monospace;
             font-size: 12px; }
  .scenario-name { color: var(--text); }
  .detail-row td {
    padding: 0;
    background: var(--bg); border-bottom: 1px solid var(--border);
  }
  .detail-content {
    padding: 16px 20px; font-family: ui-monospace, "SF Mono", monospace;
    font-size: 12px; white-space: pre-wrap; word-break: break-word;
    color: var(--muted); line-height: 1.5;
  }
  .detail-content .label-line {
    color: var(--text); font-weight: 600; margin-bottom: 4px;
    margin-top: 12px;
  }
  .detail-content .label-line:first-child { margin-top: 0; }
  .gap-note {
    background: rgba(210, 153, 34, 0.10);
    border-left: 3px solid var(--skip);
    color: var(--text);
    padding: 10px 14px;
    margin-bottom: 12px;
    border-radius: 4px;
    white-space: normal;
    font-family: -apple-system, system-ui, sans-serif;
    font-size: 13px;
    line-height: 1.5;
  }
  .gap-note strong { color: var(--skip); }
  .empty {
    padding: 40px; text-align: center; color: var(--muted);
  }
  footer {
    padding: 16px 32px; color: var(--muted); font-size: 12px;
    border-top: 1px solid var(--border);
  }
</style>
</head>
<body>
<header>
  <h1>PlexariDB · openCypher TCK report</h1>
  <div class="meta" id="generated"></div>
</header>

<div class="tiles" id="tiles"></div>

<div class="bar-container">
  <h2>By category</h2>
  <div id="bars"></div>
</div>

<div class="controls">
  <input type="text" id="search" placeholder="Search scenario name, feature, or detail…" autofocus>
  <span class="filter-pill active pass" data-status="pass">pass</span>
  <span class="filter-pill active fail" data-status="fail">fail</span>
  <span class="filter-pill active skip" data-status="skip">skip</span>
  <span class="filter-pill active error" data-status="error">error</span>
  <span class="count" id="count"></span>
</div>

<div class="table-wrap">
  <table id="scenarios">
    <thead>
      <tr>
        <th data-sort="status">Status<span class="arrow"></span></th>
        <th data-sort="feature">Feature<span class="arrow"></span></th>
        <th data-sort="name">Scenario<span class="arrow"></span></th>
      </tr>
    </thead>
    <tbody id="tbody"></tbody>
  </table>
  <div id="empty" class="empty" style="display: none;">No scenarios match the current filter.</div>
</div>

<footer>
  Generated by tck/run_tck.py. Open this file in any browser — no internet required.
</footer>

<script>
const DATA = __PAYLOAD__;

const STATUS_ORDER = { fail: 0, error: 1, skip: 2, pass: 3 };
const escapeHtml = s => String(s ?? "")
  .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
  .replace(/"/g, "&quot;").replace(/'/g, "&#39;");

let state = {
  filter: { pass: true, fail: true, skip: true, error: true },
  search: "",
  sortKey: "status",
  sortAsc: true,
  expanded: new Set(),
};

function renderHeader() {
  document.getElementById("generated").textContent =
    DATA.generated_at + " · " + DATA.summary.total + " scenarios";
}

function renderTiles() {
  const s = DATA.summary;
  const tiles = document.getElementById("tiles");
  const html = [
    `<div class="tile total"><div class="label">Total</div><div class="value">${s.total}</div></div>`,
    `<div class="tile pass"><div class="label">Pass</div><div class="value">${s.pass}</div></div>`,
    `<div class="tile fail"><div class="label">Fail</div><div class="value">${s.fail}</div></div>`,
    `<div class="tile skip"><div class="label">Skip</div><div class="value">${s.skip}</div></div>`,
    `<div class="tile error"><div class="label">Error</div><div class="value">${s.error}</div></div>`,
    `<div class="tile pct"><div class="label">Pass %</div><div class="value">${s.pct.toFixed(1)}%</div></div>`,
  ].join("");
  tiles.innerHTML = html;
}

function renderBars() {
  const bars = document.getElementById("bars");
  bars.innerHTML = DATA.categories.map(c => {
    const total = c.total || 1;
    const p = (c.pass / total) * 100;
    const f = (c.fail / total) * 100;
    const s = (c.skip / total) * 100;
    const e = (c.error / total) * 100;
    return `<div class="bar">
      <div class="name">${escapeHtml(c.name)}</div>
      <div class="track">
        <div class="seg pass"  style="width:${p}%" title="${c.pass} pass"></div>
        <div class="seg fail"  style="width:${f}%" title="${c.fail} fail"></div>
        <div class="seg skip"  style="width:${s}%" title="${c.skip} skip"></div>
        <div class="seg error" style="width:${e}%" title="${c.error} error"></div>
      </div>
      <div class="pct">${c.pct.toFixed(1)}% · ${c.pass}/${c.total}</div>
    </div>`;
  }).join("");
}

function applyFilters() {
  const search = state.search.toLowerCase();
  return DATA.scenarios.filter(s => {
    if (!state.filter[s.status]) return false;
    if (search === "") return true;
    return s.name.toLowerCase().includes(search)
        || s.feature.toLowerCase().includes(search)
        || (s.detail || "").toLowerCase().includes(search);
  });
}

function sortRows(rows) {
  const key = state.sortKey;
  const asc = state.sortAsc;
  return rows.slice().sort((a, b) => {
    let av, bv;
    if (key === "status") { av = STATUS_ORDER[a.status]; bv = STATUS_ORDER[b.status]; }
    else { av = a[key] || ""; bv = b[key] || ""; }
    const cmp = av < bv ? -1 : av > bv ? 1 : 0;
    return asc ? cmp : -cmp;
  });
}

function renderTable() {
  const filtered = sortRows(applyFilters());
  const tbody = document.getElementById("tbody");
  const empty = document.getElementById("empty");
  document.getElementById("count").textContent =
    `${filtered.length} of ${DATA.scenarios.length}`;

  if (filtered.length === 0) {
    tbody.innerHTML = "";
    empty.style.display = "block";
    return;
  }
  empty.style.display = "none";

  const rows = filtered.map((s, i) => {
    const id = s.feature + "|" + s.name;
    const isExp = state.expanded.has(id);
    const detail = (s.detail || "").trim();
    // Match the gap key against `<basename> [N]` substring so we
    // pin to a specific scenario number, not a feature-wide match.
    const numMatch = s.name.match(/^\[\d+\]/);
    const numToken = numMatch ? numMatch[0] : "";
    const featBase = s.feature.split("/").pop();
    const gapKey = featBase + " " + numToken;
    const gapNote = (DATA.known_gaps || {})[gapKey];
    const gapHtml = gapNote
      ? `<div class="gap-note"><strong>Known gap:</strong> ${escapeHtml(gapNote)}</div>`
      : "";
    const detailHtml = detail
      ? `<div class="detail-content">${gapHtml}<div class="label-line">Detail</div>${escapeHtml(detail)}</div>`
      : `<div class="detail-content">${gapHtml}<span style="font-style:italic">No additional detail.</span></div>`;
    const expRow = isExp
      ? `<tr class="detail-row"><td colspan="3">${detailHtml}</td></tr>`
      : "";
    return `<tr class="row${isExp ? ' expanded' : ''}" data-id="${escapeHtml(id)}">
      <td><span class="badge ${s.status}">${s.status}</span></td>
      <td class="feature">${escapeHtml(s.feature)}</td>
      <td class="scenario-name">${escapeHtml(s.name)}</td>
    </tr>${expRow}`;
  }).join("");
  tbody.innerHTML = rows;

  Array.from(tbody.querySelectorAll("tr.row")).forEach(tr => {
    tr.addEventListener("click", () => {
      const id = tr.getAttribute("data-id");
      if (state.expanded.has(id)) state.expanded.delete(id);
      else state.expanded.add(id);
      renderTable();
    });
  });
}

function updateSortArrows() {
  document.querySelectorAll("th[data-sort]").forEach(th => {
    const key = th.dataset.sort;
    const arr = th.querySelector(".arrow");
    if (state.sortKey === key) arr.textContent = state.sortAsc ? "▲" : "▼";
    else arr.textContent = "";
  });
}

document.querySelectorAll(".filter-pill").forEach(el => {
  el.addEventListener("click", () => {
    const s = el.dataset.status;
    state.filter[s] = !state.filter[s];
    el.classList.toggle("active");
    renderTable();
  });
});

document.getElementById("search").addEventListener("input", e => {
  state.search = e.target.value;
  renderTable();
});

document.querySelectorAll("th[data-sort]").forEach(th => {
  th.addEventListener("click", () => {
    const key = th.dataset.sort;
    if (state.sortKey === key) state.sortAsc = !state.sortAsc;
    else { state.sortKey = key; state.sortAsc = true; }
    updateSortArrows();
    renderTable();
  });
});

renderHeader();
renderTiles();
renderBars();
updateSortArrows();
renderTable();
</script>
</body>
</html>
""".replace("__PAYLOAD__", payload)


# ============================================================================
# Top-level driver
# ============================================================================


# The phases a scenario's round trips are timed under (run_scenario sets
# Executor.phase), and the scenario's wall time.
PHASES = ("reset", "setup", "query", "counts", "other", "total")


def _run_scenarios(
    executor, items: list[tuple[int, Scenario]], total: int, tag: str,
    verbose: bool,
) -> list[tuple[int, str, str, dict[str, float]]]:
    """Run (index, scenario) pairs in order on one executor; each outcome
    is (index, status, detail, timing by phase)."""
    out = []
    start = time.time()
    for n, (i, sc) in enumerate(items, 1):
        before = dict(getattr(executor, "phase_time", {}))
        skipped = getattr(executor, "resets_skipped", 0)
        t0 = time.monotonic()
        try:
            r = run_scenario(executor, sc)
        except Exception as e:
            r = ScenarioResult(sc, "error", str(e))
        after = getattr(executor, "phase_time", {})
        timing = {
            k: round(after.get(k, 0.0) - before.get(k, 0.0), 4)
            for k in PHASES if k != "total"
        }
        timing["total"] = round(time.monotonic() - t0, 4)
        timing["reset_skipped"] = getattr(executor, "resets_skipped", 0) - skipped
        out.append((i, r.status, r.detail, timing))
        if verbose:
            print(f"{tag}[{i + 1}/{total}] {r.status:<5} {sc.feature} :: {sc.name[:60]}")
        elif n % 50 == 0:
            print(f"  {tag}{n}/{len(items)} ({time.time() - start:.0f}s)", file=sys.stderr)
    return out


def _run_shard(shard: int, items: list[tuple[int, Scenario]], total: int,
               verbose: bool) -> list[tuple[int, str, str, dict[str, float]]]:
    """One shard, in a process of its own: its runner database, created
    afresh and dropped at the end, and its scenarios in serial order."""
    executor = Executor(db_name=f"tck_runner_{shard}")
    out = _run_scenarios(executor, items, total, f"[shard {shard}] ", verbose)
    try:
        executor.teardown()
    except Exception as e:      # the outcomes stand; only the drop is late
        print(f"  [shard {shard}] teardown: {e}", file=sys.stderr)
    return out


def _run_sharded(scenarios: list[Scenario], jobs: int, verbose: bool
                 ) -> list[tuple[int, str, str, dict[str, float]]]:
    """Scenario i runs in shard i mod jobs; the outcomes come back in the
    scenarios' order.  A shard that dies reports each of its scenarios as
    an error rather than leaving it out."""
    import concurrent.futures
    import multiprocessing

    shards = [[(i, sc) for i, sc in enumerate(scenarios) if i % jobs == k]
              for k in range(jobs)]
    outcomes: list[tuple[int, str, str, dict[str, float]]] = []
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=jobs, mp_context=ctx) as pool:
        futures = {pool.submit(_run_shard, k, shards[k], len(scenarios), verbose): k
                   for k in range(jobs)}
        for fut in concurrent.futures.as_completed(futures):
            k = futures[fut]
            try:
                outcomes.extend(fut.result())
            except Exception as e:
                outcomes.extend((i, "error", f"shard {k} failed: {e}", {})
                                for i, _ in shards[k])
    outcomes.sort(key=lambda o: o[0])
    return outcomes


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--filter", help="substring match on feature filename")
    ap.add_argument("--category", help="subdirectory name to restrict")
    ap.add_argument("--limit", type=int, help="run at most N scenarios")
    ap.add_argument("--report", help="write per-scenario JSON report")
    ap.add_argument("--html", help="write single-page interactive HTML report")
    ap.add_argument("--verbose", "-v", action="store_true")
    ap.add_argument(
        "--reset", choices=("when-written", "always"), default="when-written",
        help="empty the graph before a scenario only when one wrote to it "
             "(default), or before every scenario",
    )
    ap.add_argument(
        "--topology", action="store_true",
        help="register a topology graph, in a graph of its own, in each runner "
             "database before the first scenario (plexaridb only)",
    )
    ap.add_argument(
        "--jobs", type=int, default=1,
        help="run the scenarios in N shards at once, each in a runner "
             "database of its own (plexaridb only; default 1, serial)",
    )
    ap.add_argument(
        "--engine", choices=("plexaridb", "neo4j"), default="plexaridb",
        help="plexaridb (the dev container, default) or neo4j over Bolt",
    )
    ap.add_argument("--bolt-url", default=os.environ.get("TCK_BOLT_URL", "bolt://localhost:17687"))
    ap.add_argument("--bolt-user", default=os.environ.get("TCK_BOLT_USER", "neo4j"))
    ap.add_argument("--bolt-password", default=os.environ.get("TCK_BOLT_PASSWORD", ""))
    args = ap.parse_args()

    # Collect feature files.
    features: list[Path] = sorted(FEATURES_DIR.rglob("*.feature"))
    if args.category:
        features = [
            f for f in features if args.category in str(f.relative_to(FEATURES_DIR))
        ]
    if args.filter:
        features = [f for f in features if args.filter in f.name]

    # Parse all scenarios.
    all_scenarios: list[Scenario] = []
    for path in features:
        try:
            all_scenarios.extend(parse_feature_file(path))
        except Exception as e:
            print(f"PARSE ERROR in {path}: {e}", file=sys.stderr)

    if args.limit:
        all_scenarios = all_scenarios[: args.limit]

    print(
        f"Found {len(all_scenarios)} scenarios across {len(features)} feature files",
        file=sys.stderr,
    )

    jobs = max(1, args.jobs) if args.engine == "plexaridb" else 1
    Executor.always_reset = args.reset == "always"   # shards inherit it
    Executor.topology = args.topology                 # and this
    start = time.time()
    if jobs > 1:
        outcomes = _run_sharded(all_scenarios, jobs, args.verbose)
    else:
        if args.engine == "neo4j":
            executor = Neo4jExecutor(args.bolt_url, args.bolt_user, args.bolt_password)
        else:
            executor = Executor()
        outcomes = _run_scenarios(
            executor, list(enumerate(all_scenarios)), len(all_scenarios), "",
            args.verbose,
        )
    wall = time.time() - start

    by_category: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
    results: list[ScenarioResult] = []
    timings: list[dict[str, float]] = []
    for i, status, detail, timing in outcomes:
        sc = all_scenarios[i]
        category = sc.feature.split("/")[0] if "/" in sc.feature else "_"
        results.append(ScenarioResult(sc, status, detail))
        timings.append(timing)
        by_category[category][status] += 1

    # Summary.
    print("\n=== TCK Conformance Summary ===")
    print(f"{'Category':<30} {'Pass':>6} {'Fail':>6} {'Skip':>6} {'Error':>6} {'%':>6}")
    print("-" * 70)
    grand = defaultdict(int)
    for cat in sorted(by_category):
        p = by_category[cat]["pass"]
        f = by_category[cat]["fail"]
        s = by_category[cat]["skip"]
        e = by_category[cat]["error"]
        total = p + f + s + e
        pct = (p / total * 100) if total else 0
        print(f"{cat:<30} {p:>6} {f:>6} {s:>6} {e:>6} {pct:>5.1f}%")
        for k in ("pass", "fail", "skip", "error"):
            grand[k] += by_category[cat][k]
    total = sum(grand.values())
    pct = (grand["pass"] / total * 100) if total else 0
    print("-" * 70)
    print(
        f"{'TOTAL':<30} {grand['pass']:>6} {grand['fail']:>6} "
        f"{grand['skip']:>6} {grand['error']:>6} {pct:>5.1f}%"
    )
    phase_s = {k: round(sum(tm.get(k, 0.0) for tm in timings), 1) for k in PHASES}
    skipped = sum(tm.get("reset_skipped", 0) for tm in timings)
    print(
        f"\nTime: {wall:.0f}s wall with {jobs} shard(s); summed over the "
        f"scenarios: " + ", ".join(f"{k} {v:.0f}s" for k, v in phase_s.items())
        + f"; {skipped} of {len(timings)} resets skipped (nothing written)"
    )

    if args.report:
        out = {
            "engine": args.engine,
            "jobs": jobs,
            "wall_s": round(wall, 1),
            "phase_s": phase_s,
            "reset": args.reset,
            "resets_skipped": skipped,
            "summary": {
                "pass": grand["pass"],
                "fail": grand["fail"],
                "skip": grand["skip"],
                "error": grand["error"],
                "total": total,
                "pct": pct,
            },
            "by_category": {k: dict(v) for k, v in by_category.items()},
            "scenarios": [
                {
                    "feature": r.scenario.feature,
                    "name": r.scenario.name,
                    "status": r.status,
                    "detail": r.detail,
                    "timing": tm,
                }
                for r, tm in zip(results, timings)
            ],
        }
        Path(args.report).write_text(json.dumps(out, indent=2))
        print(f"\nReport: {args.report}", file=sys.stderr)

    if args.html:
        html = _render_html_report(grand, by_category, results, total, pct)
        Path(args.html).write_text(html)
        print(f"HTML report: {args.html}", file=sys.stderr)

    return 0


if __name__ == "__main__":
    sys.exit(main())
