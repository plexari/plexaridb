#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bolt-switches.sh -- an on/off setting of the Bolt server is read one
# way, and a value it does not understand stops the server.
#
# THE CLASS
#
# The Bolt server's on/off settings turn protections on: refuse plaintext
# connections, keep statement text out of the log.  Each can be given as a
# flag or as an environment variable.  A variable compared with one spelling
# of "on" reads every other spelling as off: BOLT_REQUIRE_TLS=on once left
# a server without a certificate serving plaintext, with nothing in its log
# to say the setting had been ignored.  (The security playbook's class
# SEC-28.)
#
# THE RULE (bolt/src/config.rs)
#
#  1. Every option that takes no value and names an environment variable is
#     read by Given::switch, which reads the truth values and refuses any
#     other text, naming the variable.
#  2. Outside the functions that read a setting's text (Given::text,
#     Given::switch), a value taken from the environment is not turned into
#     a truth value: a line that calls env.get(...) holds no is_some_and,
#     map_or, is_some, is_none, starts_with or eq_ignore_ascii_case call and
#     no comparison with Some(...).
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

src = open("bolt/src/config.rs").read()
code = src.split("#[cfg(test)]", 1)[0]
bad = []

table = re.search(r"const OPTIONS:.*?= &\[(.*?)\n\];", code, re.S)
if not table:
    print("check-bolt-switches: bolt/src/config.rs has no OPTIONS table the check can read")
    sys.exit(1)
switches = re.findall(r'\("([a-z0-9-]+)",\s*(?:None|Some\(\'.\'\)),\s*false,\s*Some\("([A-Z0-9_]+)"\)\)', table.group(1))
if not switches:
    print("check-bolt-switches: no on/off option with an environment variable was found; the check reads nothing")
    sys.exit(1)
for name, var in switches:
    if f'g.switch("{name}")?' not in code:
        bad.append(f"--{name} ({var}) is not read by g.switch(\"{name}\")?")
    if re.search(rf'g\.flag\("{re.escape(name)}"\)', code):
        bad.append(f"--{name} ({var}) is read by g.flag, which does not read its variable")

for n, line in enumerate(code.split("\n"), 1):
    if "env.get(" in line and re.search(r"\.(is_some_and|map_or|is_some|is_none|starts_with|eq_ignore_ascii_case)\(|\)\s*[=!]=\s*Some", line):
        bad.append(f"line {n} turns an environment variable into a truth value outside Given::switch: {line.strip()}")

helper = re.search(r"fn switch\(.*?\n    }\n", code, re.S)
if not helper or "Err(ConfigError::Invalid" not in helper.group(0):
    bad.append("Given::switch does not refuse a value it does not understand")

if bad:
    print("check-bolt-switches: an on/off setting of the Bolt server can be misread as off:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-bolt-switches: OK ({len(switches)} on/off settings with a variable, each read by Given::switch)")
PY
