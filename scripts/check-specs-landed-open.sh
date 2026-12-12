#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-specs-landed-open.sh -- the specs check refuses a work order left
# open after its work landed, and only that.
#
# THE CLASS
#
# A work order's fix is committed under its Work-Order trailer and the order
# is never closed: it stays active with no completion report, and the specs
# tree lists finished work as open.  scripts/check_specs.py refuses it
# (landed-open, specs/GRAMMAR.md, "Closing a work order").  That rule reads
# git history, which the copy of the tree check-rule-teeth.sh makes does not
# have, so its teeth are shown here instead.
#
# THE RULE
#
# In a small repository built in a temporary directory, with one work
# order, the specs check must:
#   1. refuse an active order once a commit under its trailer changes a
#      file outside specs/, naming the order and that commit;
#   2. accept it when the order has a "## Remaining" section with text;
#   3. refuse it when that section is empty, or sits inside fenced code;
#   4. accept it when the order is done;
#   5. accept an active order whose only commits under its trailer change
#      specs/ alone, and one whose trailer names another order;
#   6. skip the rule, saying so, in a shallow clone, in a tree with no
#      git checkout, and in a checkout with no commit.
set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if ! command -v git > /dev/null; then
    echo "check-specs-landed-open: OK -- no git here, and the rule reads git"
    exit 0
fi
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
repo="$work/repo"
# The fixture's order and another order's id, put together from a number.
id="WO-$((1))"
other="WO-$((2))"
order="specs/work-orders/$id.md"

fail() {
    echo "check-specs-landed-open: FAIL -- $*"
    exit 1
}
g() { git -C "$repo" -c user.name=check -c user.email=check@example.invalid "$@"; }
# Write the order with a status ($1) and extra body text ($2), and commit
# every change with a message ($3) and an optional trailer ($4).
commit() {
    printf -- '---\nid: %s\ntitle: "An order"\nstatus: %s\nprovenance: generated\n---\n\n# An order\n\n%b' \
        "$id" "$1" "$2" > "$repo/$order"
    g add -A
    g commit -q --allow-empty -m "$3" ${4:+-m "$4"} || fail "could not commit in $repo"
}
# Run the specs check on a tree ($1); its output is left in $out.
check() { out="$(python3 -I "$root/scripts/check_specs.py" "$1" 2>&1)"; }
refused() { check "$repo" && fail "$1 is accepted:"$'\n'"$out"
            case "$out" in *"landed-open: $order: commit $2 "*) ;; *) fail "$1 is refused, but not as landed-open naming commit $2:"$'\n'"$out" ;; esac; }
accepted() { check "$repo" || fail "$1 is refused:"$'\n'"$out"
             case "$out" in *"not checked"*) fail "$1: the rule was skipped where git history is there:"$'\n'"$out" ;; esac; }
skipped() { check "$1" || fail "$2 is refused:"$'\n'"$out"
            case "$out" in *"landed-open not checked"*) ;; *) fail "$2: the check does not say the rule was skipped:"$'\n'"$out" ;; esac; }

mkdir -p "$repo/specs/work-orders" "$repo/code"
: > "$repo/specs/prefixes.toml"
git init -q "$repo" || fail "git init"
printf -- '---\nid: %s\ntitle: "An order"\nstatus: active\nprovenance: generated\n---\n' "$id" > "$repo/$order"
skipped "$repo" "a checkout with no commit"

commit active "" "specs: the order"
commit active "A note.\n" "specs: a note on the order" "Work-Order: $id"
echo one > "$repo/code/other.c"
commit active "A note.\n" "another order's change" "Work-Order: $other"
accepted "an active order whose trailer is only on commits inside specs/ (5)"

echo one > "$repo/code/fix.c"
commit active "A note.\n" "the fix" "Work-Order: $id"
fix="$(g rev-parse --short HEAD)"
refused "an active order after its fix landed (1)" "$fix"
commit active "## Remaining\n\n- slice 2: the writer\n\n## Gate\n\nNone.\n" "specs: what is left"
accepted "an active order that lists what remains (2)"
commit active "## Remaining\n\n## Gate\n\nNone.\n" "specs: an empty section"
refused "an order whose Remaining section is empty (3)" "$fix"
commit active '```\n## Remaining\n\n- slice 2\n```\n' "specs: the section inside a code block"
refused "an order whose Remaining section is inside fenced code (3)" "$fix"
commit draft "" "specs: back to a draft"
refused "a draft order after its fix landed (1)" "$fix"
commit done "## Completion report\n\n- shipped.\n" "specs: the order closes" "Work-Order: $id"
accepted "a done order (4)"

commit active "" "specs: the order reopened"
refused "a reopened order (1)" "$fix"
git clone -q --depth 1 "file://$repo" "$work/shallow" || fail "git clone --depth 1"
skipped "$work/shallow" "a shallow clone (6)"
mkdir "$work/export" && cp -r "$repo/specs" "$repo/code" "$work/export/"
# The export sits under the temporary directory, outside any checkout; a
# tree nested in another repository is skipped by the same test.
skipped "$work/export" "a tree with no git checkout (6)"
mkdir "$repo/nested" && cp -r "$repo/specs" "$repo/nested/"
skipped "$repo/nested" "a tree nested in another checkout (6)"

echo "check-specs-landed-open: OK (an open order is refused once its work landed outside specs/; one that lists what remains, a done one and a tree without history are not)"
