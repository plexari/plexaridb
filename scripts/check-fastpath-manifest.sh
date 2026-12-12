#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-fastpath-manifest.sh -- the fast-path differential knows every switch,
# and its held-out findings never gain a cause.
#
# test/fastpath/switches.txt classifies each plexaridb.* switch: read at query
# time with a fallback the differential compares against, a fast path off by
# default, a store layout it rebuilds under, or exempt with a reason.  A
# boolean switch the source defines and the manifest does not name fails
# here, so a new fast path enters the differential in the same change as
# its switch.  A name the source no longer defines fails too.
#
# A boolean switch's class must agree with its boot value in the source
# (the literal DefineCustomBoolVariable passes): a fallback, fast or build
# switch's <value> is the one its default is not, and an exempt switch held
# at a value (anything but "-") must default to it.  A default flipped
# without its class (a fast path turned on that the differential never
# compares, or a path held off turned back on) fails here.
#
# test/fastpath/known.txt holds differences the differential tolerates
# until they are fixed, each under a cause.  The set of causes may only
# shrink: a cause that origin/main's copy does not hold is a new wrong
# answer, to be fixed, not tolerated.
#
# FASTPATH_SWITCHES and FASTPATH_KNOWN override the two paths.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os
import re
import subprocess
import sys

switches = os.environ.get("FASTPATH_SWITCHES", "test/fastpath/switches.txt")
known = os.environ.get("FASTPATH_KNOWN", "test/fastpath/known.txt")
bad = []

defined_bool, defined_any = set(), set()
for path in subprocess.check_output(["git", "ls-files", "src/*.c"], text=True).split():
    text = open(path, errors="replace").read()
    for kind, name in re.findall(r'DefineCustom(Bool|String|Enum|Int|Real)Variable\(\s*"(plexaridb\.[a-z0-9_]+)"', text):
        defined_any.add(name)
        if kind == "Bool":
            defined_bool.add(name)



def call_args(text, start):
    """The top-level arguments of the call whose '(' is at text[start]."""
    args, cur, depth, i = [], [], 0, start
    while i < len(text):
        c = text[i]
        if c in "\"'":
            j = i + 1
            while j < len(text) and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            cur.append(text[i:j + 1])
            i = j + 1
            continue
        if text.startswith("/*", i):
            i = text.index("*/", i) + 2
            continue
        if text.startswith("//", i):
            i = text.index("\n", i)
            continue
        if c == "(":
            depth += 1
            if depth == 1:
                i += 1
                continue
        elif c == ")":
            depth -= 1
            if depth == 0:
                args.append("".join(cur).strip())
                return args
        elif c == "," and depth == 1:
            args.append("".join(cur).strip())
            cur = []
            i += 1
            continue
        cur.append(c)
        i += 1
    return args


boot = {}
for path in subprocess.check_output(["git", "ls-files", "src/*.c"], text=True).split():
    text = open(path, errors="replace").read()
    for m in re.finditer(r'DefineCustomBoolVariable\s*\(', text):
        args = call_args(text, m.end() - 1)
        name = re.fullmatch(r'"(plexaridb\.[a-z0-9_]+)"', args[0]) if args else None
        if not name:
            continue
        name = name.group(1)
        value = args[4] if len(args) > 4 else ""
        if value not in ("true", "false"):
            bad.append(f"{path}: {name}'s boot value is {value!r}, not a literal true or false")
            continue
        if boot.setdefault(name, value == "true") != (value == "true"):
            bad.append(f"{name} is defined with two boot values")

classes = {"fallback", "fast", "build", "exempt"}
manifest = {}
for n, line in enumerate(open(switches), 1):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    parts = line.split()
    if len(parts) < 4 or parts[1] not in classes:
        bad.append(f"{switches}:{n}: want '<name> <{'|'.join(sorted(classes))}> <value> <reason>'")
        continue
    if parts[0] in manifest:
        bad.append(f"{switches}:{n}: {parts[0]} is listed twice")
    manifest[parts[0]] = parts[1]
    if parts[0] not in boot or (parts[1] == "exempt" and parts[2] == "-"):
        continue
    if parts[2] not in ("on", "off"):
        bad.append(f"{switches}:{n}: {parts[0]} is boolean; want on or off, not {parts[2]!r}")
        continue
    default = "on" if boot[parts[0]] else "off"
    if parts[1] == "exempt" and parts[2] != default:
        bad.append(f"{switches}:{n}: {parts[0]} is held {parts[2]} but defaults to {default} -- "
                   "a held-off path turned on reaches every query uncompared")
    elif parts[1] != "exempt" and parts[2] == default:
        bad.append(f"{switches}:{n}: {parts[0]} is {parts[1]} {parts[2]} but defaults to {default} -- "
                   "the class names the value its default is not; reclassify it")

for name in sorted(defined_bool - set(manifest)):
    bad.append(f"{name} is not classified in {switches}: is it a fast path with a fallback "
               "(fallback), off by default (fast), a store layout (build), or not a result path (exempt)?")
for name in sorted(defined_bool - set(boot)):
    bad.append(f"{name}: could not read its boot value from its DefineCustomBoolVariable call")
for name in sorted(set(manifest) - defined_any):
    bad.append(f"{switches} names {name}, which the source no longer defines")


def causes(text):
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            parts = line.split(None, 2)
            if len(parts) < 3 or parts[1] not in ("hold", "skip"):
                bad.append(f"{known}: want '<cause> <hold|skip> <statement>': {line[:80]}")
                continue
            out.setdefault(parts[0], 0)
            out[parts[0]] += 1
    return out


here = causes(open(known).read()) if os.path.exists(known) else {}
try:
    main = subprocess.check_output(["git", "show", "origin/main:test/fastpath/known.txt"],
                                   text=True, stderr=subprocess.DEVNULL)
except subprocess.CalledProcessError:
    main = None
if main is not None:
    for cause in sorted(set(here) - set(causes(main))):
        bad.append(f"{known} holds out a cause origin/main does not: {cause} -- "
                   "a new difference is fixed, not held")

for b in bad:
    print(f"check-fastpath-manifest: {b}")
if bad:
    sys.exit(1)
print(f"check-fastpath-manifest: OK ({len(manifest)} switches classified, "
      f"{sum(here.values())} held-out statements under {len(here)} causes)")
PY
