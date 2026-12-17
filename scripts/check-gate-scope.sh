#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-gate-scope.sh -- the documentation gate runs only for prose.
#
# THE CLASS
#
# ./docker-dev.sh check --docs runs the rules, the documentation's examples
# and its build, and none of the test suites.  It is safe only for a change
# that no test suite could judge.  If the script that decides this,
# scripts/ci/gate-scope.sh, came to answer "docs" for a source file, a
# test, a script or a build file, or if the gate stopped asking it, a
# change to code could pass the shorter gate and be proposed as checked.
#
# THE RULE
#
# scripts/ci/gate-scope.sh answers "docs" for a list of paths only when
# there is at least one and each is prose it lists by place: Markdown in
# the top directory, under docs/, agents/ and .github/, the documentation
# site's content, assets and static files, and the README.md of a
# top-level directory other than test/, tck/ and bench/.  A Markdown name
# anywhere else answers "full": the fuzzing corpus is replayed whatever its
# files are called.  This rule asks about paths whose answer is known.  In
# docker-dev.sh, the documentation mode asks the script before it runs
# anything, returns without running where the answer is not "docs", and
# its steps (GATE_DOCS_STEPS) include the rules step, which there also
# runs the rules that only the steps left out run by name
# (gate_named_checks reads GATE_DOCS_RUN).  scripts/check-rule-teeth.sh
# leaves out the mutations of files that are not prose in that gate alone.
#
# Usage: scripts/check-gate-scope.sh [root]   (the root defaults to the
# repository; scripts/check-rule-teeth.sh runs it on a mutated copy)

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="${1:-.}"
SCOPE="$ROOT/scripts/ci/gate-scope.sh"
GATE="$ROOT/docker-dev.sh"
fail=0

# The arguments: a list of paths separated by spaces, and the answer the
# script must give for a change to exactly those paths.
scope_case() {
    local got
    got=$(printf '%s\n' "$1" | tr ' ' '\n' | bash "$SCOPE" --paths 2>&1)
    if [ "$got" != "$2" ]; then
        echo "FAIL: scripts/ci/gate-scope.sh answers '$got' for the paths ($1), not '$2'."
        fail=1
    fi
}
# A file a change adds is not in the tree yet; its name is put together
# here, under a directory that is.
new=added
readme=README.md
scope_case "README.md" docs
scope_case "CONTRIBUTING.md docs/security/tooling.md" docs
scope_case "docs/src/content/docs/index.mdx docs/src/assets/plexaridb-lockup-dark.svg" docs
scope_case "scripts/README.md fuzz/README.md drivers/python/README.md" docs
scope_case ".github/pull_request_template.md agents/skills/store-format.md" docs
scope_case "docs/src/content/docs/${new}-café.md" docs
scope_case "" full
scope_case "fuzz/corpus/cypher_expr/${new}.md" full
scope_case "fuzz/corpus/${readme}" full
scope_case "sql/extension/versions/README.md" full
scope_case "src/${readme}.d/${new}.md" full
scope_case "bench/kit/README.md" full
scope_case "README.MD" full
scope_case "src/engine/csr/graph_store.c" full
scope_case "README.md src/include/plexaridb.h" full
scope_case "sql/modules/utilities/audit.sql" full
scope_case "test/README.md" full
scope_case "test/sql/plexaridb_edge_cases.sql" full
scope_case "tck/README.md" full
scope_case "bench/README.md" full
scope_case "docker-dev.sh" full
scope_case "scripts/ci/gate-scope.sh" full
scope_case "scripts/check-doc-claims.sh" full
scope_case "Makefile" full
scope_case ".github/workflows/ci.yml" full
scope_case "docs/astro.config.mjs" full
scope_case "docs/package.json" full
scope_case "docs/package-lock.json" full
scope_case "docs/scripts/generate-reference.mjs" full
scope_case "README.md.sh" full
scope_case "LICENSE" full

# A rename read as one path, the new one, would let a source file renamed
# to a Markdown name pass for prose.
if [ "$(grep -cF -- 'diff --name-only --no-renames' "$SCOPE")" != 2 ]; then
    echo "FAIL: scripts/ci/gate-scope.sh does not list a rename as the path removed"
    echo "      and the path added in both of its diffs (git diff --no-renames)."
    fail=1
fi

# scripts/check-rule-teeth.sh applies only the mutations of prose files in
# the documentation gate.  Outside it, every mutation must be applied.
if [ "$(grep -cxF -- 'if os.environ.get("GATE_DOCS_RUN"):' "$ROOT/scripts/check-rule-teeth.sh")" != 1 ] ||
   ! grep -qF -- '"scripts/ci/gate-scope.sh"), "--paths"]' "$ROOT/scripts/check-rule-teeth.sh"; then
    echo "FAIL: scripts/check-rule-teeth.sh applies only the mutations of prose files outside the documentation gate,"
    echo "      or no longer asks scripts/ci/gate-scope.sh which files are prose (this rule looks"
    echo "      for one 'if os.environ.get(\"GATE_DOCS_RUN\"):' line and the gate-scope.sh call)."
    fail=1
fi

python3 - "$GATE" <<'PY' || fail=1
import re
import sys

t = open(sys.argv[1], encoding="utf-8").read()
bad = []
m = re.search(r'^GATE_DOCS_STEPS="([^"]*)"', t, re.M)
if not m:
    bad.append("GATE_DOCS_STEPS not found")
elif "rules" not in m.group(1).split():
    bad.append("GATE_DOCS_STEPS leaves out the step that runs every rule (rules)")
body = re.search(r"^run_full_check\(\) \{\n(.*?)^\}", t, re.M | re.S)
body = body.group(1) if body else ""
asked = re.search(
    r'if \[ "\$mode" = docs \]; then\n'
    r'\s*scope=\$\(cd "\$\(dirname "\$GATE_SELF"\)" && bash scripts/ci/gate-scope\.sh [^\n]*\)\n'
    r'\s*if \[ "\$scope" != docs \]; then\n(?:\s*print_error [^\n]*\n)+\s*return 2\n', body)
if not asked:
    bad.append("the documentation mode does not ask scripts/ci/gate-scope.sh and "
               "return where the answer is not 'docs'")
else:
    first = re.search(r"^\s*(gate_step|run_check|execute_in_container|gate_run_steps) ", body, re.M)
    if first and first.start() < asked.start():
        bad.append("the documentation mode runs a step before it asks scripts/ci/gate-scope.sh")
named = re.search(r"^gate_named_checks\(\) \{\n(.*?)^\}", t, re.M | re.S)
if not named or not re.search(
        r'if \[ -n "\$\{GATE_DOCS_RUN:-\}" \]; then\n'
        r'\s*for id in \$GATE_DOCS_STEPS; do posts\+=\("gate_post_\$id"\); done\n', named.group(1)) \
        or not re.search(r'^\s*export GATE_DOCS_RUN=1\n\s*gate_run_steps [^\n]*"\$\{docs_steps\[@\]\}"',
                         body, re.M):
    bad.append("in the documentation gate, a rule that only a step it leaves out runs by "
               "name is run by nothing (gate_named_checks must count the documentation "
               "steps alone, and the mode must export GATE_DOCS_RUN before its steps)")
for b in bad:
    print(f"FAIL: docker-dev.sh: {b}")
sys.exit(1 if bad else 0)
PY

if [ "$fail" -eq 0 ]; then
    echo "check-gate-scope: OK (the documentation gate asks before it runs, runs every rule, and is offered for prose alone)"
fi
exit "$fail"
