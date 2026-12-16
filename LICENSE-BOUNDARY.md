# License boundary

Everything in this repository is licensed under the Apache License 2.0.

A separate PostgreSQL extension, `plexaridb_enterprise`, adds audit,
SIEM export, field encryption and graph-aware access control.  It is
commercially licensed, available on request, and not in this repository.
It installs beside `plexaridb` and depends on it; the two build to
separate libraries.

This page states the two rules that keep the line between them where it
is, and how each is checked.

## Rule 1: nothing here moves behind a commercial license

A feature that is Apache 2.0 in this repository stays Apache 2.0.  It is
not withdrawn into the enterprise extension, and the enterprise
extension does not grow by taking pieces out of the core.  A capability
that belongs in the core is written in the core.

## Rule 2: the core never depends on the enterprise extension

`plexaridb` builds, installs and runs with the enterprise extension
absent, which is the only way this repository can build it at all.
Nothing in the core includes an enterprise header, calls an enterprise
function or reads an enterprise file.

The dependency runs one way.  The enterprise extension calls the core
through the exported functions declared in
[`src/include/plexaridb_abi.h`](src/include/plexaridb_abi.h), a
versioned interface, and refuses to load against a core whose version of
that interface it was not built for.

## How it is checked

- [`scripts/check-license-boundary.sh`](scripts/check-license-boundary.sh)
  searches for the usual ways of breaking rule 2.  It fails on a C file
  under `src/` that includes a header from `enterprise/`, on a SQL file
  under `sql/` that includes a script from there or uses one of the
  function-name prefixes the script lists as the enterprise extension's,
  and on a line of `bolt/` outside a comment that names `enterprise/` or
  `plexaridb_enterprise`.
  It warns, without failing, about a line outside a comment that names
  `enterprise/` under `drivers/`, `tools/` or `scripts/`.  It is a search, not a proof: a dependency
  written some other way is for review to catch.
  [`.github/workflows/license-boundary.yml`](.github/workflows/license-boundary.yml)
  runs it on every push and pull request, and the local gate runs it
  with every other `scripts/check-*.sh`.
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
