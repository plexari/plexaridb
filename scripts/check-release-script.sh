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
# version, and released_surface.txt records it.  One upgrade script leads
# from the last release to it, none waits for a version, and the release's
# install script is kept for the next upgrade's test.  scripts/ci/release-kind.sh
# names the highest version, and no other, the latest release.  After a commit, `release.sh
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

# Which release GitHub calls the latest.
kind() { local want=$1 tag=$2 got; shift 2; got=$(printf '%s\n' "$@" | bash scripts/ci/release-kind.sh "$tag") || got=refused
    [ "$got" = "$want" ] || fail "release-kind.sh $tag after \"$*\" says $got, not $want"; }
kind --latest v0.3.1 v0.3.0 v0.2.0
kind --latest v0.10.0 v0.9.0 v0.3.0
kind --latest v1.0.0 v0.10.0
kind --latest v0.1.0 ""
kind --latest=false v0.2.1 v0.3.0 v0.2.0
kind --latest=false v0.9.1 v0.10.0 v0.9.0
kind --prerelease v0.4.0-rc.1 v0.3.0
kind refused main v0.3.0
grep -q 'release-kind.sh "$GITHUB_REF_NAME"' .github/workflows/release-artifacts.yml \
    || fail "the release workflow no longer asks scripts/ci/release-kind.sh"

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
    [ -f "sql/extension/versions/plexaridb--$stable--$expect.sql" ] \
        || fail "no upgrade script from $stable to $expect"
    [ -z "$(find sql/extension/versions -name '*--unreleased.sql')" ] \
        || fail "an upgrade script still waits for a version"
    # A released upgrade script stays; a pre-release's becomes the release's.
    case "$prev" in
        *-*) [ -z "$(find sql/extension/versions -name "*--$prev.sql")" ] \
                 || fail "an upgrade script still ends at the pre-release $prev" ;;
    esac
    [ "$(sed -n 1p "sql/extension/versions/plexaridb--$expect.sql")" = "-- PlexariDB Extension v$expect" ] \
        || fail "the install script's first line names another version"
    bash tools/build_extension_sql.sh --check >/dev/null || fail "the install script is not what its sources build"
    case "$expect" in
        *-*) [ ! -e "test/upgrade/plexaridb--$expect.sql.gz" ] || fail "a pre-release is kept to upgrade from" ;;
        *) gzip -dc "test/upgrade/plexaridb--$expect.sql.gz" | cmp -s - "sql/extension/versions/plexaridb--$expect.sql" \
               || fail "test/upgrade/ does not hold the install script of $expect"
           [ -e "test/upgrade/plexaridb--$stable.sql.gz" ] || fail "test/upgrade/ no longer holds $stable"
           # Nor may a script go that a test installs by its version.
           for from in $(grep -l 'release_script(' test/tap/t/*.pl | xargs sed -n "s/^my [$]from = '\([0-9.]*\)';$/\1/p"); do
               [ -e "test/upgrade/plexaridb--$from.sql.gz" ] || fail "test/upgrade/ no longer holds $from, which a test installs"
           done ;;
    esac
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
# The release the upgrade starts from: the last one that is not a pre-release.
stable=$old
case "$old" in *-*) stable=$(basename sql/extension/versions/plexaridb--*--"$old".sql | sed 's/^plexaridb--//; s/--.*//') ;; esac
want=$(python3 -I tools/public_surface.py next-version . | sed -n 1p)
# Straight after a release the Unreleased section is empty.  The copy is
# given one fix to release, so the script is exercised in that state too.
an_entry() {
    python3 -I - <<'PY'
p = "CHANGELOG.md"
s = open(p, encoding="utf-8").read()
s = s.replace("## [Unreleased]\n", "## [Unreleased]\n\n### Fixed\n\n- A fix entered by check-release-script.sh.\n", 1)
open(p, "w", encoding="utf-8").write(s)
PY
    "${G[@]}" commit -qam "an entry to release"
    want=$(python3 -I tools/public_surface.py next-version . | sed -n 1p)
    [ "$want" != none ] || fail "an entry under Fixed calls for no release"
}
[ "$want" != none ] || an_entry
# An upgrade script that waits for its version, so that naming one is
# exercised straight after a release too.
case "$old" in
    *-*) ;;
    *) waiting="sql/extension/versions/plexaridb--$old--unreleased.sql"
       if [ ! -e "$waiting" ]; then
           echo "-- Entered by check-release-script.sh." > "$waiting"
           "${G[@]}" add "$waiting"
           "${G[@]}" commit -qm "an upgrade script"
       fi ;;
esac
# A release candidate first (the next one, in a tree that is at one), then
# the release it previews, which the CHANGELOG then calls for with nothing
# new in Unreleased.
rc="$want-rc.1"
case "$old" in "$want"-rc.*) rc="$want-rc.$((${old##*-rc.} + 1))" ;; esac
cut "$rc" "$rc"
[ "$(python3 -I tools/public_surface.py next-version . | sed -n 1p)" = "$want" ] \
    || fail "after $rc the next release is not $want"
cut "" "$want"
# Then a release after that one, which changes no SQL: the upgrade script
# to $want stays, and an empty one leads on from it.
first=$want
stable=$first
an_entry
cut "" "$want"
[ -f "sql/extension/versions/plexaridb--$first--$want.sql" ] || fail "no upgrade script from $first to $want"
[ -n "$(find sql/extension/versions -name "plexaridb--*--$first.sql")" ] || fail "the upgrade script to $first is gone"
# check-version.sh says which file holds a stale name, also when that file is
# an upgrade script, whose own name holds two versions.
last="sql/extension/versions/plexaridb--$first--$want.sql"
printf -- '-- plexaridb--%s.sql\n' 0.0.0 >> "$last"
out=$(bash scripts/check-version.sh 2>&1) && fail "check-version.sh passes a stale name in $last"
grep -qF "stale install-script name: $last:" <<<"$out" \
    || { echo "$out"; fail "check-version.sh does not name $last, which holds a stale name"; }
echo "check-release-script: OK ($old to $rc to $first to $want on a copy: apply, its checks, the tags and the notes)"
