# License boundary

Everything in this repository is licensed under the Apache License 2.0.

A separate PostgreSQL extension, `plexaridb_enterprise`, adds audit,
SIEM export, field encryption and graph-aware access control.  It is
commercially licensed, available on request, and not in this repository.
It installs beside `plexaridb` and depends on it; the two build to
separate libraries.

This page states the two rules that keep the line between them where it
is, and how the second is checked.  The first is a commitment; nothing
mechanical checks it.

## Rule 1: nothing here moves behind a commercial license

A feature that is Apache 2.0 in this repository stays Apache 2.0.  It is
not withdrawn into the enterprise extension, and the enterprise
extension does not grow by taking pieces out of the core.  A capability
that belongs in the core is written in the core.

## Rule 2: the core never depends on the enterprise extension

`plexaridb` builds, installs and runs with the enterprise extension
absent, which is the only way this repository can build it at all.
Nothing under `src/`, `sql/` or `bolt/` includes an enterprise header,
calls an enterprise function or reads an enterprise file.

The dependency runs one way.  The enterprise extension builds on the
core's SQL objects and settings.  The core reports the version of the
interface it offers (`pdb_extension_abi_version`, declared in
[`src/include/plexaridb_abi.h`](src/include/plexaridb_abi.h)), so that
the enterprise extension can refuse to load against a core it was not
built for.

## How rule 2 is checked

- [`scripts/check-license-boundary.sh`](scripts/check-license-boundary.sh)
  searches for the usual ways of breaking it.  It fails on a line under
  `src/` that is an `#include` of a path reaching `enterprise/`; on a
  line under `sql/` that is a psql include of a path containing
  `enterprise/`, or that uses, outside a comment, one of the
  function-name prefixes the script lists as the enterprise
  extension's; and on a line of a tracked file under `bolt/`, outside a
  comment, that names `enterprise/` or `plexaridb_enterprise`.  It
  warns, without failing, about a line outside a comment that names
  `enterprise/` under `drivers/`, `tools/` or `scripts/`.  It is a
  search, not a proof: a dependency written some other way is for
  review to catch.
  [`.github/workflows/license-boundary.yml`](.github/workflows/license-boundary.yml)
  runs it on every push to `main` and every pull request into it, in the
  plexari organization's repository, and the local gate runs it
  with the other `scripts/check-*.sh` rules.
- The pull request template
  ([`.github/pull_request_template.md`](.github/pull_request_template.md))
  asks whether a change reaches across the boundary.

To check an installation, create the core extension alone and ask for an
enterprise function; it does not exist:

```sql
CREATE EXTENSION plexaridb;
SELECT pdb_license_install('any-string');
-- ERROR:  function pdb_license_install(unknown) does not exist
```
