# Extension Version Files

## Layout

```
versions/
└── plexaridb--<version>.sql                # Full install of the current release
```

This directory holds the install script for `plexaridb.control`'s
`default_version`, the one definition of the version
(`scripts/check-version.sh`); `scripts/release.sh` renames it when a
release is cut.  Once a release has been installed anywhere, each later
release adds an upgrade script from it here:

```
versions/
├── plexaridb--<version>.sql                # Full install of the current release
└── plexaridb--<previous>--<version>.sql    # Upgrade from the release before it
```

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
`scripts/check-version.sh` (`RELEASING.md` at the repository root).  Once a
release has been installed anywhere, the upgrade script
`plexaridb--<previous>--<version>.sql` is written with the change that
needs it.
