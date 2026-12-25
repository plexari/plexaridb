# Extension Version Files

## Layout

```
versions/
├── plexaridb--<version>.sql                   # Full install, built from this tree's sources
├── plexaridb--<previous>--<version>.sql       # Upgrade from the release before it
└── plexaridb--<version>--unreleased.sql       # Upgrade to the next release, not installed
```

This directory holds the install script for `plexaridb.control`'s
`default_version`, the one definition of the version
(`scripts/check-version.sh`); `scripts/release.sh` renames it when a
release is cut.  Each release after the first adds an upgrade script from
the one before it.  Between releases the install script already holds the
changes since the last one, under the last one's version, and the
`unreleased` script holds the same changes for a database of that release.

## How PostgreSQL uses these

- `CREATE EXTENSION plexaridb` loads `plexaridb--<default_version>.sql`.
- `ALTER EXTENSION plexaridb UPDATE TO '<version>'` loads
  `plexaridb--<previous>--<version>.sql`, chaining upgrade scripts where
  needed.

## Build

```bash
# Rebuild the install script from its sources:
./tools/build_extension_sql.sh
```

The sources are `sql/extension/[0-9]*.sql`; the script concatenates them in
lexical order into `plexaridb--0.1.0.sql` here.  The repo-root copy, which
PGXS's `DATA =` installs, is made by the Makefile whenever a source changes.

## Creating a new version

`scripts/release.sh apply` sets `default_version` in both control files,
renames the install scripts and every mention of them, and runs
`scripts/check-version.sh` (`RELEASING.md` at the repository root).  It
also gives the `unreleased` upgrade script its version.  That script is
written with the change that needs it (`RELEASING.md`, "Upgrading an
installed extension").  After a pre-release there is none: the upgrade
script that ends at the pre-release takes the changes.
