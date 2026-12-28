# Releasing PlexariDB

A release is a version number, a section of [CHANGELOG.md](CHANGELOG.md)
and a tag.  The number is worked out from the changelog, not chosen.

## The version number

PlexariDB uses [semantic versioning](https://semver.org/spec/v2.0.0.html):
`MAJOR.MINOR.PATCH`.  What the changelog's Unreleased section holds decides
which number goes up:

| The Unreleased section holds | After 1.0 | Before 1.0 |
|---|---|---|
| an entry with a `**Breaking:**` line | MAJOR | MINOR |
| an entry under Added, Changed, Deprecated or Removed | MINOR | MINOR |
| only entries under Fixed and Security | PATCH | PATCH |

Before 1.0 a breaking change raises only the minor number: a `0.x` version
says the surface is not stable yet.  1.0 is the first release whose users
can count on that rule.

A release may ask for more than the changelog calls for (a minor release
when only fixes are listed), or a pre-release of it (`0.2.0-rc.1`), never
less.  After a pre-release the next release is the one it previews, or
another pre-release of it.

The Python driver (`drivers/python`) is a package of its own and keeps its
own version; the Helm chart's `version` is the chart's, and its
`appVersion` is the release.

## What breaks a user

A change breaks a user when code or configuration that worked with the last
release stops working: a SQL function, table, view or setting removed or
renamed, a function given an argument with no default, a changed answer to
the same call, a Cypher or Bolt behaviour a client relied on, or a store
that has to be rebuilt after upgrading.

The entry that makes such a change carries a line saying what a user must
do, beside its `**Test:**` line:

```markdown
- **The projection pool's setting is `plexaridb.projection_slots`.**  ...
  - **Test:** `plexaridb_projection_store`.
  - **Breaking:** rename `plexaridb.projection_max_per_db` to
    `plexaridb.projection_slots` in configuration.
```

`scripts/check-changelog-breaking.sh` holds part of this mechanically.
`sql/generated/released_surface.txt` records what the last release offered:
its public SQL functions, tables, views and types, the `plexaridb.*`
settings and the version of the C interface between the two extensions
(`PLEXARIDB_ABI_VERSION`); `enterprise/released_surface.txt` records the
enterprise extension's.  Anything recorded there that the tree no longer
offers must be named, in backticks, by a breaking entry; a pattern such as
`pdb_old_name_*` names a family.  A function whose definition still accepts
every call the released one did (the same arguments, with the same names,
first; every new one with a default) is not gone.  What a function returns,
and how Cypher and Bolt behave, are left to the entry's author.

## Cutting a release

```bash
scripts/release.sh plan                  # the next version, and why
```

1. Write the release's summary: a paragraph or two at the top of the
   Unreleased section, before its first heading, saying what the release
   brings.  It opens the release notes.
2. `scripts/release.sh apply` refuses while the breaking check fails, then
   rolls Unreleased into `## [<version>] - <date>` and moves the tree to the
   new version: both control files, the install scripts' names and every
   mention of them, the Bolt server's crate, the chart's `appVersion`, the
   basic test's expected version, the version the documentation's examples
   show, and both `released_surface.txt` files.
   It then runs `scripts/check-version.sh` and
   `scripts/check-changelog-breaking.sh`.  If it stops part way it says so;
   the tree was clean when it started, so `git reset --hard HEAD` restores
   it.
3. Build, install and run the gate (`./docker-dev.sh check`), then commit
   the result as `release: <version>`.  If the SQL has to change before the
   tag, put the change in the upgrade script that ends at `<version>`, not in
   a new one.  Unless `<version>` is a pre-release, which has no kept copy,
   make the kept copy again:
   `gzip -9nc sql/extension/versions/plexaridb--<version>.sql > test/upgrade/plexaridb--<version>.sql.gz`.
4. `scripts/release.sh tag` tags the commit `v<version>`, with the
   release's changelog section as the tag's message, and writes the same
   text to `dist/release-notes-v<version>.md`.

The tag stays local.  Publishing it is a separate decision, made by the
maintainer, and one command: pushing the tag starts
`.github/workflows/release-artifacts.yml`, which builds the tarballs, installs
each one on the official PostgreSQL image and on Rocky Linux 9 (`scripts/ci/release-install-test.sh`) and
creates the GitHub release with the tag's message as its notes.  The release
carries `install-remote.sh` as `install.sh`, and `https://plexari.com/plexaridb/install.sh`
redirects to the latest release's copy, so an installer change reaches users
with the next release.  The same run builds the container image, checks it with
the README's examples, and after the release pushes it to
`ghcr.io/plexari/plexaridb` under the version and, when GitHub calls the
release the latest, `latest`.  An image that fails its check stops the whole
release.  If only the push of the image fails, the release is out without it:
re-run the failed job within 7 days, while the run still has the image.  After the first release with an image,
check that anyone can pull it: GitHub can create a new package as private, and
an owner of the organization makes it public in the package's settings.  A
version with a hyphen (`0.2.0-rc.1`) is published as a
pre-release, which the installer takes only when `--version` names it.

```bash
git push origin v<version>
```

The documentation site is built from `main` and reads the latest release from
the changelog, so it calls `<version>` released as soon as the release commit
is on `main`.  Put that commit on `main` only when the tag is about to be
pushed too.  The site does not call a pre-release the latest release, but its
examples show the pre-release's version, as a build from `main` does.

`scripts/check-release-script.sh` cuts a release candidate and then the
release on a copy of the tree at every gate, so the script works on the
day it is needed.

## Upgrading an installed extension

From the first public release on, a release that changes the extension's
SQL ships an upgrade script, `plexaridb--<previous>--<version>.sql` in
`sql/extension/versions/`, so that `ALTER EXTENSION plexaridb UPDATE`
brings an installed database to the new release; a release that changes
only C ships an empty one.

The upgrade script is written with the change that needs it, not at release
time.  A change to `sql/extension/` or `sql/modules/` puts the same
definitions in `sql/extension/versions/plexaridb--<last release>--unreleased.sql`
(create it if there is none; after a pre-release, see the end of this
section), with whatever moves the data a database already holds.  That
script is not installed or packaged.  `scripts/release.sh apply` names it
for the new version, or writes an empty one when no change needed it.  The
upgrade script of a release is not changed any more.

`test/tap/t/087_extension_update.pl` installs the last release, updates it
with the script, and compares every object of the extension, and the
built-in rows of its tables, with a fresh install's, so a change that the
script lacks fails the gate.  It takes the last release's install script from `test/upgrade/`, where `apply` puts each
release's.  It does not load the last release's library, and it does not
check that existing rows were moved: a script that changes data needs a
test of its own.

After a pre-release there is no `unreleased` script: changes go on into the
upgrade script that ends at the pre-release, which `apply` renames for the
release.  There is no script from a pre-release to the release it previews.
