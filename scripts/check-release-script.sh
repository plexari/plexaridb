#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-release-script.sh -- scripts/release.sh cuts a release this tree can
# pass its checks with.
#
# THE CLASS
#
# A release script runs once every few weeks, by someone in a hurry, against
# a tree that has changed since it last ran: a file that names the version
# has been added, a check has learnt a new rule.  A script that is only run
# at release time fails at release time, or worse, leaves a tree that names
# two versions and is tagged anyway.
#
# THE RULE
#
# On a copy of this tree (tracked files and new ones, as they stand), with a
# summary paragraph added to the Unreleased section (and one fix, where the
# section holds no entry), `release.sh apply`
# succeeds, which runs check-version.sh and check-changelog-breaking.sh on
# the result; the CHANGELOG then carries the release's section and an empty
# Unreleased one, the control files and the install scripts name the new
# version, and released_surface.txt records it.  After a commit, `release.sh
# tag` makes the tag and the notes file.  The copy is a repository of its
# own, removed at the end; this tree is not touched.
set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
fail() { echo "check-release-script: $*"; exit 1; }

( cd "$root" && git ls-files -z --cached --others --exclude-standard \
    | while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then printf '%s\0' "$f"; fi; done \
    | tar --null -T - -cf - ) | tar -xf - -C "$work"
cd "$work"
git init -q
git -c user.name=release-check -c user.email=release-check@localhost add -A --force
git -c user.name=release-check -c user.email=release-check@localhost commit -qm base

python3 -I tools/public_surface.py selftest || fail "the surface tool's own cases fail"

G=(git -c user.name=release-check -c user.email=release-check@localhost)
ctl() { sed -n "s/^default_version = '\(.*\)'/\1/p" plexaridb.control; }

# One release: a summary for the Unreleased section, apply (with the
# version asked for, if any), the checks on the result, the commit, the tag.
cut() {
    local ask="$1" expect="$2" prev out
    prev=$(ctl)
    python3 -I - <<'PY'
p = "CHANGELOG.md"
s = open(p, encoding="utf-8").read()
s = s.replace("## [Unreleased]\n", "## [Unreleased]\n\nA release cut by check-release-script.sh.\n", 1)
open(p, "w", encoding="utf-8").write(s)
PY
    "${G[@]}" commit -qam summary
    out=$(bash scripts/release.sh apply ${ask:+--version "$ask"} --date 2000-01-01 2>&1) \
        || { echo "$out"; fail "apply to $expect failed"; }
    [ "$(ctl)" = "$expect" ] || fail "apply set $(ctl), expected $expect"
    grep -qx "## \[$expect\] - 2000-01-01" CHANGELOG.md || fail "no '## [$expect] - 2000-01-01' section"
    python3 -I - <<'PY' || fail "the Unreleased section is not empty after apply"
import sys
sys.path.insert(0, "tools")
import public_surface as ps
sys.exit(1 if ps.unreleased(".").strip() else 0)
PY
    [ -f "sql/extension/versions/plexaridb--$expect.sql" ] || fail "the install script was not renamed"
    [ ! -e "sql/extension/versions/plexaridb--$prev.sql" ] || fail "the old install script is still there"
    grep -qx "version $expect" sql/generated/released_surface.txt \
        || fail "released_surface.txt does not record $expect"
    "${G[@]}" commit -qam "release: $expect"
    out=$(bash scripts/release.sh tag 2>&1) || { echo "$out"; fail "tag v$expect failed"; }
    git rev-parse -q --verify "refs/tags/v$expect" >/dev/null || fail "no tag v$expect"
    grep -q "A release cut by check-release-script.sh." "dist/release-notes-v$expect.md" \
        || fail "the notes file does not open with the summary"
    # The release workflow takes the GitHub release's text from the tag's
    # message, read this way; it must be the notes, headings included.
    git cat-file tag "v$expect" | sed '1,/^$/d' | cmp -s - "dist/release-notes-v$expect.md" \
        || fail "the message of tag v$expect is not the notes file"
    grep -q "cat-file tag \"\$GITHUB_REF_NAME\" | sed '1,/^\$/d'" .github/workflows/release-artifacts.yml \
        || fail "the release workflow no longer reads the tag's message the way this check does"
}

old=$(ctl)
want=$(python3 -I tools/public_surface.py next-version . | sed -n 1p)
if [ "$want" = none ]; then
    # Straight after a release the Unreleased section is empty.  The copy is
    # given one fix to release, so the script is exercised in that state too.
    python3 -I - <<'PY'
p = "CHANGELOG.md"
s = open(p, encoding="utf-8").read()
s = s.replace("## [Unreleased]\n", "## [Unreleased]\n\n### Fixed\n\n- A fix entered by check-release-script.sh.\n", 1)
open(p, "w", encoding="utf-8").write(s)
PY
    "${G[@]}" commit -qam "an entry to release"
    want=$(python3 -I tools/public_surface.py next-version . | sed -n 1p)
    [ "$want" != none ] || fail "an entry under Fixed calls for no release"
fi
# A release candidate first, then the release it previews, which the
# CHANGELOG then calls for with nothing new in Unreleased.
cut "$want-rc.1" "$want-rc.1"
[ "$(python3 -I tools/public_surface.py next-version . | sed -n 1p)" = "$want" ] \
    || fail "after $want-rc.1 the next release is not $want"
cut "" "$want"
echo "check-release-script: OK ($old to $want-rc.1 to $want on a copy: apply, its checks, the tags and the notes)"
