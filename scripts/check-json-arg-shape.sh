#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-json-arg-shape.sh -- a function refuses a JSON argument of the
# wrong shape.
#
# THE CLASS
#
# Many functions take a JSON argument of a fixed shape: an options map, a
# list of rows, a GeoJSON geometry, a traversal filter.  Read in another
# shape, PostgreSQL's JSON operators answer quietly: ->> gives NULL for
# every key, so the function runs on its defaults; jsonb_array_elements of
# a key that is not there yields no rows, so a loader reports a load of
# nothing as complete; a check that returns a default ("not a list, so
# false") does the same by hand.  The call answers as though it had been
# asked for nothing, and nothing tells the caller the argument was wrong.
#
# THE RULE
#
# In sql/extension/[0-9]*.sql and sql/modules/**/*.sql, a pdb_* function
# with a JSON parameter named in SHAPED below checks that parameter before
# reading it, in one of these forms:
#
#   - pdb_json_require(<param>, 'object' | 'array', ...), or one of the
#     _pdb_require_* checks built on it (a loader's graph, GeoJSON, a GQL
#     node or relationship);
#   - jsonb_typeof(<param>) compared, with a RAISE within the next three
#     lines.  A comparison followed by RETURN, a default answer, is the
#     class itself and does not count.
#
# A function the rule cannot read -- one in C, or one that hands the value
# unchanged to a function that checks it -- is listed with its reason in
# scripts/ci/json-arg-shape-exempt.txt.  An entry no longer needed (the
# function or its parameter gone, or the body now checks) must be removed.
#
# THE KEY RULE
#
# An options map is also checked for its keys: a key its function does not
# read -- a misspelt option -- would be dropped without a word and the
# function would run on that option's default.  A pdb_* function with a
# parameter named in OPTION_MAPS below checks it with
# pdb_json_require_keys(<param>, <name>, ARRAY[<keys>]), or with a
# _pdb_require_* check that calls it; and every key the body reads from
# the parameter by name (->> 'k', -> 'k', ? 'k') must be in that ARRAY, or
# the function would refuse the option it reads.  A map whose keys are the
# caller's data (property names, a stored document), one checked in C, and
# one handed whole to a function that checks it are listed with the reason
# in scripts/ci/json-option-keys-exempt.txt, under the same stale-entry
# rule.
#
# Not in SHAPED: properties / props.  Node and relationship properties are
# checked by the graph table access method on every write, whichever
# function writes them.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

EXEMPT = "scripts/ci/json-arg-shape-exempt.txt"
KEYS_EXEMPT = "scripts/ci/json-option-keys-exempt.txt"

# Parameter names that carry an options map: checked for their keys too.
OPTION_MAPS = {"options", "p_options", "config", "p_config", "settings",
               "p_settings", "p_schema", "props_cfg"}

# Parameter names that carry a JSON value of a fixed shape.
SHAPED = {
    # maps of options
    "options", "p_options", "config", "p_config", "settings", "p_settings", "p_metadata",
    "p_details", "schema_def", "p_schema", "p_filter", "p_filters",
    "p_property_filters", "node_projection", "relationship_projection",
    "props_cfg", "p_map", "params", "vertex_collections", "cursor_state",
    # lists and documents of rows
    "data", "p_data", "p_edges", "p_arr", "p_array", "p_queries",
    "p_sort_keys", "p_properties_array", "p_definitions", "p_results",
    "p_node_types", "p_edge_types", "p_constraints", "p_when_thens",
    "p_json", "p_conditions", "p_bbox", "p_patch",
    # GeoJSON, and the GQL accessors' nodes and relationships
    "p_geojson", "p_geo1", "p_geo2", "p_node", "p_edge", "p_entity",
}

FN = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:\w+\.)?(\w+)\s*\(", re.I)


def params(text, start):
    """The parameter list after the opening parenthesis at start."""
    depth, i = 1, start
    while i < len(text) and depth:
        depth += {"(": 1, ")": -1}.get(text[i], 0)
        i += 1
    return text[start:i - 1]


def checked(body, p):
    if re.search(r"(?:pdb_json_require(?:_keys)?|_pdb_require_\w+)\(\s*" + p + r"\b", body):
        return True
    lines = body.split("\n")
    for i, l in enumerate(lines):
        if re.search(r"jsonb_typeof\(\s*" + p + r"\s*\)", l):
            if any("RAISE" in x for x in lines[i:i + 4]):
                return True
    return False


def read_exempt(path):
    out = {}
    for raw in open(path, encoding="utf-8"):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 2)
        if len(parts) < 3:
            print(f"check-json-arg-shape: {path}: an entry needs a function, a parameter and a reason: {line}")
            sys.exit(1)
        out[(parts[0], parts[1])] = parts[2]
    return out


exempt = read_exempt(EXEMPT)
keys_exempt = read_exempt(KEYS_EXEMPT)

files = sorted(glob.glob("sql/extension/[0-9]*.sql") +
               glob.glob("sql/modules/**/*.sql", recursive=True))
found, bad = set(), []
option_found = set()

# The _pdb_require_* checks that apply pdb_json_require_keys.
key_helpers = set()
for f in files:
    text = open(f, encoding="utf-8").read()
    ms = list(FN.finditer(text))
    for i, m in enumerate(ms):
        body = text[m.end():ms[i + 1].start() if i + 1 < len(ms) else len(text)]
        if m.group(1).startswith("_pdb_require_") and "pdb_json_require_keys(" in body:
            key_helpers.add(m.group(1))


def key_findings(body, p):
    """Findings for an options map: no key check, or a key read but not allowed."""
    calls = list(re.finditer(r"pdb_json_require_keys\(\s*" + p + r"\s*,[^;]*;", body))
    helper = any(re.search(h + r"\(\s*" + p + r"\b", body) for h in key_helpers)
    if not calls and not helper:
        return ["is not checked for its keys (pdb_json_require_keys)"]
    allowed = set()
    for c in calls:
        allowed |= set(re.findall(r"'(\w+)'", c.group(0).split("ARRAY", 1)[-1]))
    if helper:
        return []
    read = set(re.findall(r"\b" + p + r"\s*(?:->>?|\?)\s*'(\w+)'", body))
    return [f"reads the option '{k}' its key check refuses" for k in sorted(read - allowed)]

for f in files:
    text = open(f, encoding="utf-8").read()
    ms = list(FN.finditer(text))
    for i, m in enumerate(ms):
        name = m.group(1)
        if not name.startswith("pdb_"):
            continue
        args = params(text, m.end())
        body = text[m.end():ms[i + 1].start() if i + 1 < len(ms) else len(text)]
        line = text.count("\n", 0, m.start()) + 1
        for a in re.split(r",(?![^()]*\))", args):
            pm = re.match(r"\s*(?:IN\s+)?(\w+)\s+jsonb\b", a, re.I)
            if not pm or pm.group(1) not in SHAPED:
                continue
            p = pm.group(1)
            found.add((name, p))
            if p in OPTION_MAPS:
                option_found.add((name, p))
                if (name, p) not in keys_exempt:
                    for why in key_findings(body, p):
                        bad.append(f"  {f}:{line}: {name}: {p} {why}")
            if (name, p) in exempt:
                continue
            if not checked(body, p):
                bad.append(f"  {f}:{line}: {name}: {p} is read without a shape check")

for (name, p) in sorted(exempt):
    if (name, p) not in found:
        bad.append(f"  {EXEMPT}: {name} {p} is no longer a shaped parameter: remove the entry")
for (name, p) in sorted(keys_exempt):
    if (name, p) not in option_found:
        bad.append(f"  {KEYS_EXEMPT}: {name} {p} is no longer an options map: remove the entry")

if bad:
    print("check-json-arg-shape: a JSON argument read without checking its shape or its keys:")
    print("\n".join(bad))
    print("Check it with pdb_json_require (or a _pdb_require_* check) before reading it, "
          "so a value of the wrong shape is refused rather than answered from defaults; "
          "check an options map with pdb_json_require_keys and the keys the function reads.")
    sys.exit(1)
print(f"check-json-arg-shape: OK ({len(found)} shaped JSON parameters, {len(exempt)} exempt; "
      f"{len(option_found)} options maps, {len(keys_exempt)} exempt from the key rule)")
PY
