#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-isolation-shared-output.sh -- an isolation spec's setup and teardown
# print nothing that depends on another spec's rows.
#
# THE CLASS
#
# Every isolation spec runs in one shared database, one after another.
# pdb_graph_store_build() returns whether the whole database's store holds
# any node, so its value printed by a setup or teardown block says what the
# specs before it left behind (an earlier spec that failed in its setup, a
# relationship a teardown missed), not anything about this spec.  The
# expected output records whichever value the database held when it was
# written, and a later run that differs fails a spec whose every assertion
# held.
#
# THE RULE (test/isolation/specs/*.spec)
#
# No setup or teardown block prints pdb_graph_store_build()'s own value:
# call it through PERFORM in a DO block, or print a value that does not
# depend on the database, such as "pdb_graph_store_build() IS NOT NULL".
# KNOWN LIMITS: steps are not checked (a step's build runs while the spec's
# own rows exist, so its value is the spec's); other functions whose value
# depends on the whole database are not listed.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, sys

bad = []
BARE = re.compile(r"\bSELECT\s+(?:plexaridb\.)?pdb_graph_store_build\(\)\s*(?:AS\s+\w+\s*)?(?:;|$)",
                  re.I | re.M)
for path in sorted(glob.glob("test/isolation/specs/*.spec")):
    text = open(path, encoding="utf-8", errors="replace").read()
    code = re.sub(r"--[^\n]*|#[^\n]*", "", text)
    for m in re.finditer(r"^(setup|teardown)\s*\{", code, re.M):
        i = m.end() - 1
        depth = 0
        for j in range(i, len(code)):
            depth += {"{": 1, "}": -1}.get(code[j], 0)
            if depth == 0:
                break
        body = code[i + 1:j]
        for b in BARE.finditer(body):
            line = code.count("\n", 0, i + 1 + b.start()) + 1
            bad.append(f"{path}:{line}: the {m.group(1)} block prints pdb_graph_store_build()'s "
                       "value, which depends on what other specs left in the shared database; "
                       "print \"pdb_graph_store_build() IS NOT NULL\" or PERFORM it")
for b in bad:
    print("check-isolation-shared-output: " + b)
if bad:
    sys.exit(1)
print("check-isolation-shared-output: OK")
PY
