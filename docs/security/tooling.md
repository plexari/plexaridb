# Audit tooling and the supply chain

Which tools check this code for security problems, and why some common
ones are left out.

## Third-party scanners are not part of routine auditing

Scanners such as Semgrep, Snyk and Trivy are not run on this tree, on a
developer's machine or in CI:

1. They read every source file.
2. Most download rules, queries or a vulnerability database from a remote
   registry on each run.
3. They bring dozens of transitive dependencies.
4. A compromise of the tool, its registry or any of those dependencies
   hands an attacker the source, and the CI secrets when it runs there.

## What is used

Each of these is in the repository, packaged by the distribution, or
small enough to pin and read:

- `make audit`: pattern searches over the source, with no dependencies
  and no network (`scripts/ci/audit.sh`).  It is advisory: it prints
  hits to review and never fails the gate.
- `make cypher-fuzz`: a short coverage-guided libFuzzer run of each
  harness in `fuzz/`, held to a coverage floor.  The gate runs it.
  `make libfuzz-all` builds the same harnesses for longer runs.
- AddressSanitizer and UndefinedBehaviorSanitizer builds, from the
  distribution's compiler.
- `-Wall -Wextra` in the extension's build, with format warnings as
  errors.
- `make audit-pgspot`: pgspot, a small checker for extension SQL, run
  offline once installed.
- `make audit-codeql`: the queries in [`codeql/`](codeql/), run locally
  against a database built from this tree.

## Secret scanning

CI scans the git history for committed secrets with gitleaks
(`scripts/ci/secret-scan.sh`).  It runs from a container image pinned to
a version tag, with gitleaks's default rules and this repository's
allowlist (`.gitleaks.toml`).

## Container images

Images are not scanned for known vulnerabilities, in CI or by a Makefile
target: an image scanner downloads its database on every run, as above.
The base images are pinned by digest in `docker/Dockerfile`.  Each release
publishes an image, `ghcr.io/plexari/plexaridb`, and a published image does
not change: a vulnerability in its base image or packages is answered by
moving the pin to a newer digest and making a new release.

Anyone who scans an image built from this repository should expect one
group of findings: Go standard library advisories against the `gosu`
binary that the official PostgreSQL image ships.  `gosu` runs once, at
container start, to drop from root to the postgres user, and the packages
those advisories name are not in the code it runs.

## GitHub Actions and dependency updates

The workflows name each action by the commit it was reviewed at, not by
a tag its publisher can move (`scripts/check-actions-pinned.sh`).
Dependabot proposes updates in one pull request a week, and a new release
only once it is seven days old (`.github/dependabot.yml`), so a release
published from a compromised account has time to be withdrawn first.
