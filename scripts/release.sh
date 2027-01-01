#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# release.sh -- cut a release from the CHANGELOG.
#
#   scripts/release.sh plan
#       The version the Unreleased section calls for, and why; what apply
#       would refuse.  Changes nothing.
#   scripts/release.sh apply [--version V] [--date YYYY-MM-DD]
#       Rolls the Unreleased section into "## [V] - DATE" and moves the tree
#       to V: both control files, the install scripts' names and every
#       mention of them, the Bolt server's crate, the basic test's expected
#       version, the version the documentation's examples show, and
#       sql/generated/released_surface.txt.  The upgrade script that waited
#       for a version is named for V, and V's install script is kept in
#       test/upgrade/ for the next one's test, beside those a test names
#       by version.  Then runs check-version.sh
#       and check-changelog-breaking.sh.  Needs a clean tree; the result is
#       left uncommitted for the gate.
#   scripts/release.sh tag
#       After the release commit: makes the annotated tag vV on HEAD, its
#       message the release's CHANGELOG section, and writes the same text to
#       dist/release-notes-vV.md.  The tag stays local; pushing it, which
#       makes the release workflow build the tarballs, is the owner's.
#
# The version: semantic versioning, worked out from the Unreleased section
# (tools/public_surface.py next-version).  An entry with a "**Breaking:**"
# line raises the major number, or the minor number before 1.0; an entry
# under any heading but Fixed and Security raises the minor number; fixes
# alone raise the patch number.  --version may ask for more than that, or a
# pre-release of it (0.2.0-rc.1), never less.  The section must open with a
# summary paragraph before its first heading: it heads the release notes.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

cmd="${1:-}"
[ -n "$cmd" ] || { awk 'NR > 9 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 2; }
shift

python3 -I - "$root" "$cmd" "$@" <<'PY'
import datetime, glob, gzip, os, re, subprocess, sys

root, cmd, args = sys.argv[1], sys.argv[2], sys.argv[3:]
sys.path.insert(0, os.path.join(root, "tools"))
import public_surface as ps                      # noqa: E402

UNDO = ("the tree was clean when apply started; `git reset -q --hard HEAD` puts it back "
        "(it discards every change in the tree, so check `git status` first)")


def die(msg):
    print(f"release: {msg}", file=sys.stderr)
    sys.exit(1)


def git(*a, check=True):
    r = subprocess.run(["git", "-C", root, *a], text=True, capture_output=True)
    if check and r.returncode != 0:
        die(f"git {' '.join(a)}: {r.stderr.strip()}")
    return r.stdout


def control_version():
    with open(os.path.join(root, "plexaridb.control"), encoding="utf-8") as f:
        return re.search(r"^default_version = '(.*)'", f.read(), re.M).group(1)


def key(v):
    """Semantic versioning's order: a pre-release before its release, its
    dot-separated parts compared as numbers where they are numbers."""
    try:
        major, minor, patch, pre = ps.split_version(v)
    except SystemExit as e:
        die(str(e))
    parts = tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in (pre or "").split("."))
    return (major, minor, patch, 0 if pre else 1, parts if pre else ())


def summary(section):
    return section.split("\n### ", 1)[0].strip()


def problems(new_version):
    out = []
    if git("status", "--porcelain").strip():
        out.append("the tree has uncommitted changes")
    section = ps.unreleased(root)
    previews = ps.released_versions(root)[0].count("-") > 0
    if not ps.entries(section) and not previews:
        out.append("the Unreleased section has no entries")
    if not summary(section):
        out.append("the Unreleased section has no summary paragraph before its first "
                   "heading: write what the release brings, in a few sentences")
    if git("tag", "-l", f"v{new_version}").strip():
        out.append(f"the tag v{new_version} exists")
    for p in ps.problems(root):
        out.append(f"check-changelog-breaking: {p}")
    return out


def plan():
    cur = control_version()
    want, why = ps.next_version(root)
    print(f"current release: {cur}")
    print(f"next release:    {want or 'none'} ({why})")
    for sub in ("Added", "Changed", "Deprecated", "Removed", "Fixed", "Security"):
        n = sum(1 for s, _ in ps.entries(ps.unreleased(root)) if s == sub)
        if n:
            print(f"  {sub}: {n}")
    for p in problems(want or cur):
        print(f"apply would refuse: {p}")
    return 0


VERSIONS = "sql/extension/versions"
EMPTY_UPGRADE = """-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- This release changes no SQL object of the extension.
"""


def upgrade_script(old, version):
    """(the upgrade script's path now, or None when the release changes no
    SQL; its path in the release; the release it starts from)."""
    waiting = [f"{VERSIONS}/plexaridb--{old}--unreleased.sql"]
    if "-" in old:
        # A pre-release's upgrade script becomes the release's: both start
        # at the release before them.
        waiting = [os.path.relpath(p, root)
                    for p in glob.glob(os.path.join(root, VERSIONS, f"plexaridb--*--{old}.sql"))]
    now = next((p for p in waiting if os.path.exists(os.path.join(root, p))), None)
    start = re.match(r"plexaridb--(.+)--", os.path.basename(now)).group(1) if now else old
    return now, f"{VERSIONS}/plexaridb--{start}--{version}.sql", start


def edit(path, pairs, required=True):
    """The file's text with each pair replaced, or None when nothing
    changed; a required pair that is not there stops the release before
    anything is written."""
    full = os.path.join(root, path)
    if not os.path.exists(full):
        if required:
            die(f"{path} is missing")
        return None
    with open(full, encoding="utf-8") as f:
        text = f.read()
    new = text
    for a, b in pairs:
        if required and a not in new:
            die(f"{path} does not hold {a!r}; nothing was changed")
        new = new.replace(a, b)
    return new if new != text else None


def apply():
    version, date = None, datetime.date.today().isoformat()
    i = 0
    while i < len(args):
        if args[i] in ("--version", "--date"):
            if i + 1 >= len(args) or args[i + 1].startswith("--"):
                die(f"{args[i]} takes a value")
            if args[i] == "--version":
                version = args[i + 1]
            else:
                date = args[i + 1]
            i += 2
        else:
            die(f"unknown argument {args[i]!r}")
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
        die("--date takes YYYY-MM-DD")
    old = control_version()
    want, why = ps.next_version(root)
    if want is None:
        die(why)
    if version is None:
        version = want
    elif key(version) < key(want) and not version.startswith(want + "-"):
        die(f"{version} is less than the {want} the Unreleased section calls for ({why})")
    if key(version) <= key(old):
        die(f"{version} is not after the current release {old}")
    bad = problems(version)
    if bad:
        die("; ".join(bad))

    # Every edit is worked out first; nothing is written until all of them
    # are known to apply.
    writes = {}
    log = edit("CHANGELOG.md", [("## [Unreleased]\n", f"## [Unreleased]\n\n## [{version}] - {date}\n")])
    if log.count(f"## [{version}] - {date}\n") != 1:
        die("CHANGELOG.md has more than one '## [Unreleased]' heading")
    writes["CHANGELOG.md"] = log
    writes["plexaridb.control"] = edit("plexaridb.control",
                                       [(f"default_version = '{old}'", f"default_version = '{version}'")])
    if ps.has_enterprise(root):
        writes["enterprise/plexaridb_enterprise.control"] = edit(
            "enterprise/plexaridb_enterprise.control",
            [(f"default_version = '{old}'", f"default_version = '{version}'")])
    writes["bolt/Cargo.toml"] = edit("bolt/Cargo.toml",
                                     [(f'[package]\nname = "plexaridb-bolt"\nversion = "{old}"',
                                       f'[package]\nname = "plexaridb-bolt"\nversion = "{version}"')])
    writes["bolt/Cargo.lock"] = edit("bolt/Cargo.lock",
                                     [(f'name = "plexaridb-bolt"\nversion = "{old}"',
                                       f'name = "plexaridb-bolt"\nversion = "{version}"')])
    writes["deploy/helm/plexaridb/Chart.yaml"] = edit("deploy/helm/plexaridb/Chart.yaml",
                                                      [(f'appVersion: "{old}"', f'appVersion: "{version}"')])
    writes["test/expected/plexaridb_basic.out"] = edit(
        "test/expected/plexaridb_basic.out",
        [(f"\n plexaridb | {old}\n", f"\n plexaridb | {version}\n"),
         (f"\n-------------\n {old}\n", f"\n-------------\n {version}\n")])
    # What the documentation's examples show an install answering; the
    # forms check-version.sh reads.
    for path in git("ls-files", "docs/src/content/docs").split("\n"):
        if path.endswith((".md", ".mdx")):
            shown = edit(path, [(f"\n plexaridb | {old}\n", f"\n plexaridb | {version}\n"),
                                (f"\n pdb_version\n-------------\n {old}\n",
                                 f"\n pdb_version\n-------------\n {version}\n"),
                                (f'"version":"{old}"', f'"version":"{version}"')], required=False)
            if shown is not None:
                writes[path] = shown
    moves = [(f"sql/extension/versions/plexaridb--{old}.sql",
              f"sql/extension/versions/plexaridb--{version}.sql")]
    if ps.has_enterprise(root):
        moves.append((f"enterprise/plexaridb_enterprise--{old}.sql",
                      f"enterprise/plexaridb_enterprise--{version}.sql"))
    for a, _ in moves:
        if not os.path.exists(os.path.join(root, a)):
            die(f"{a} is missing; nothing was changed")
    names = [(f"plexaridb--{old}.sql", f"plexaridb--{version}.sql"),
             (f"plexaridb_enterprise--{old}.sql", f"plexaridb_enterprise--{version}.sql"),
             (f"-- PlexariDB Extension v{old}", f"-- PlexariDB Extension v{version}")]
    upgrade_now, upgrade, start = upgrade_script(old, version)
    if os.path.exists(os.path.join(root, upgrade)):
        die(f"{upgrade} exists; an upgrade script waits for its version as "
            f"plexaridb--{old}--unreleased.sql; nothing was changed")
    kept = f"test/upgrade/plexaridb--{version}.sql.gz"
    made = [kept] + ([] if upgrade_now else [upgrade])
    hits = git("grep", "-lIE", r"plexaridb(_enterprise)?--[0-9][0-9.]*(-[0-9A-Za-z.]+)?\.sql",
               "--", ".",
               ":!bench/comparisons/results", ":!specs", ":!CHANGELOG.md", ":!HISTORY.md",
               ":!scripts/check-rule-teeth.sh", check=False).split()
    for path in hits:
        pending = writes.get(path)
        if pending is None:
            writes[path] = edit(path, names, required=False)
        else:
            for a, b in names:
                pending = pending.replace(a, b)
            writes[path] = pending

    try:
        for path, text in writes.items():
            if text is not None:
                with open(os.path.join(root, path), "w", encoding="utf-8") as f:
                    f.write(text)
        for a, b in moves:
            git("mv", a, b)
        if upgrade_now:
            git("mv", upgrade_now, upgrade)
        else:
            with open(os.path.join(root, upgrade), "w", encoding="utf-8") as f:
                f.write(EMPTY_UPGRADE)
            git("add", upgrade)
        # What the next upgrade script's test installs first.  A pre-release
        # is not a release to upgrade from.
        if "-" not in version:
            with open(os.path.join(root, moves[0][1]), "rb") as f:
                script = f.read()
            with open(os.path.join(root, kept), "wb") as f:
                f.write(gzip.compress(script, 9, mtime=0))
            git("add", "-f", kept)
            # Older ones go, but for those a test installs by version.
            keep = {version, start}
            for p in glob.glob(os.path.join(root, "test/tap/t/*.pl")):
                with open(p, encoding="utf-8") as f:
                    text = f.read()
                if "release_script(" in text:
                    keep.update(re.findall(r"'(\d+\.\d+\.\d+)'", text))
            for p in glob.glob(os.path.join(root, "test/upgrade/plexaridb--*.sql.gz")):
                p = os.path.relpath(p, root)
                if p not in {f"test/upgrade/plexaridb--{v}.sql.gz" for v in keep}:
                    git("rm", "-q", "-f", p)
        for tier in ps.tiers(root):
            with open(os.path.join(root, ps.RELEASED[tier]), "w", encoding="utf-8") as f:
                f.write(ps.render(tier, version, ps.surface(root, tier)))
    except (OSError, SystemExit) as e:
        # New files, which the reset below would leave.
        for p in made:
            if os.path.exists(os.path.join(root, p)):
                git("rm", "-q", "-f", "--cached", "--ignore-unmatch", p, check=False)
                os.remove(os.path.join(root, p))
        die(f"stopped part way ({e}); {UNDO}")

    for check in ("scripts/check-version.sh", "scripts/check-changelog-breaking.sh"):
        r = subprocess.run(["bash", os.path.join(root, check), root], text=True,
                           capture_output=True)
        sys.stdout.write(r.stdout + r.stderr)
        if r.returncode != 0:
            die(f"{check} fails on the released tree; fix what it names before the release "
                f"commit, or {UNDO}")
    print(f"release: the tree is {version}.  Next: build and install, run the gate, commit "
          f"(\"release: {version}\"), then scripts/release.sh tag.")
    return 0


def tag():
    if git("status", "--porcelain").strip():
        die("the tree has uncommitted changes")
    version = control_version()
    versions = ps.released_versions(root)
    if not versions or versions[0] != version:
        die(f"plexaridb.control says {version}, the CHANGELOG's last release is "
            f"{versions[0] if versions else 'none'}: run apply and commit first")
    for tier in ps.tiers(root):
        recorded, _ = ps.load_released(root, tier)
        if recorded != version:
            die(f"{ps.RELEASED[tier]} records {recorded}, not {version}")
    for p in glob.glob(os.path.join(root, VERSIONS, "plexaridb--*--unreleased.sql")):
        die(f"{os.path.relpath(p, root)} is not in the release: before the tag, a change to the SQL "
            f"goes in the upgrade script that ends at {version}")
    if "-" not in version:
        with open(os.path.join(root, f"{VERSIONS}/plexaridb--{version}.sql"), "rb") as f:
            script = f.read()
        with gzip.open(os.path.join(root, f"test/upgrade/plexaridb--{version}.sql.gz")) as f:
            if f.read() != script:
                die(f"test/upgrade/plexaridb--{version}.sql.gz is not the install script of {version}: "
                    f"gzip -9nc {VERSIONS}/plexaridb--{version}.sql > test/upgrade/plexaridb--{version}.sql.gz")
    if git("log", "-1", "--format=%s").strip() != f"release: {version}":
        die(f"HEAD is not the release commit (\"release: {version}\")")
    if git("tag", "-l", f"v{version}").strip():
        die(f"the tag v{version} exists")
    notes = None
    for heading, text in ps.changelog_sections(root):
        if heading.startswith(f"## [{version}]"):
            notes = text.strip("\n") + "\n"
            break
    os.makedirs(os.path.join(root, "dist"), exist_ok=True)
    path = os.path.join(root, "dist", f"release-notes-v{version}.md")
    with open(path, "w", encoding="utf-8") as f:
        f.write(notes)
    # Verbatim: git would otherwise drop every line that starts with "#",
    # which is every heading of the notes, and the release workflow takes
    # the GitHub release's text from this message.
    git("tag", "-a", "--cleanup=verbatim", f"v{version}", "-F", path)
    print(f"release: tagged v{version} here; notes in dist/release-notes-v{version}.md.")
    print("release: publishing is the owner's: git push origin v" + version +
          " starts the tarball build, and the GitHub release takes the tag's message.")
    return 0


if cmd == "plan":
    sys.exit(plan())
if cmd == "apply":
    sys.exit(apply())
if cmd == "tag":
    sys.exit(tag())
die(f"unknown command {cmd!r}: plan, apply or tag")
PY
