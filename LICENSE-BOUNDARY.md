# License Boundary Policy

The public repository carries the community tier only.  The enterprise
extension is available on request and kept in a private tree until a
company exists to license it; where this document names `enterprise/` or
`LICENSE.enterprise`, it describes that private tree.

The source contains two distinct license tiers that **must not
mix**:

| Tier | License | Location | Distribution |
|---|---|---|---|
| Community | Apache 2.0 | `src/`, `bolt/`, `sql/`, `drivers/`, `test/`, `tools/`, `scripts/`, `bench/`, `tck/`, `fuzz/`, `data/`, `examples/`, `deploy/`, `docs/`, repo root | OSS — PGXN, Debian, Homebrew, container registries |
| Enterprise | BSL 1.1 (`LICENSE.enterprise`, private tree) | `enterprise/` | Paid distribution — separately packaged |

The boundary is **structural**: enterprise code is a separate
PostgreSQL extension (`plexaridb_enterprise`) that declares a runtime
dependency on the community extension (`plexaridb`).  The two compile
to separate `.so` artifacts.  Customers install enterprise on top of
community; they cannot be confused at the artifact level.

This document codifies the policy that keeps the boundary intact in
source.  It is enforced by
[`scripts/check-license-boundary.sh`](scripts/check-license-boundary.sh),
which runs on every pull request.


## The two rules

### Rule 1 — No code migration across the boundary

Code does not move from Apache to BSL, or from BSL to Apache.  Both
directions are banned.

| Direction | Banned because |
|---|---|
| Apache → BSL | We made a public, irrevocable commitment that the community-flagship list is permanent (`enterprise/README.md`, private tree).  Pulling a feature behind the BSL after it was Apache is the move that loses community trust.  Redis and Elastic did this; we will not. |
| BSL → Apache | The four-year Change Date converts BSL code to Apache 2.0 automatically and on a public schedule.  Manually accelerating that for any single feature would create a perception that the conversion is negotiable.  Customers paying the BSL premium need to know the boundary is firm. |

The Change Date is the *only* path from BSL to Apache.  No exceptions,
including for features that "should have been Apache all along."  If a
feature was misclassified at the time of authoring, the correct fix is
a new Apache implementation in `src/`, not a license downgrade of the
existing BSL implementation.


### Rule 2 — No symbol dependencies from Apache to BSL

The Apache `plexaridb.so` extension must build and run with the
`enterprise/` directory entirely absent.

Concretely:

- No `.c` file in `src/` may `#include` a header from `enterprise/`
- No `.sql` file under `sql/` may reference a BSL-only function name
- The `make oss` build target must succeed with `enterprise/` removed
  from the working tree

BSL code is permitted to depend on Apache code, since BSL is a strict
superset of the runtime artifact (`plexaridb_enterprise.so` requires
`plexaridb.so`).  Apache code calling into BSL would invert that
relationship and is forbidden.

The PGDLLEXPORT symbols in `src/include/plexaridb_abi.h` are
exposed *for* the BSL extension to consume; they are exported *from*
the Apache extension.  This is a one-way arrow.


## How the boundary is enforced

### Mechanical

- [`scripts/check-license-boundary.sh`](scripts/check-license-boundary.sh)
  greps `src/` for `#include "enterprise/..."` and fails CI if any
  match exists.
- [`.github/workflows/license-boundary.yml`](.github/workflows/license-boundary.yml)
  runs that script on every push and pull request.  The check is
  required for merge once branch protection is enabled.

### Reviewer

- [`.github/pull_request_template.md`](.github/pull_request_template.md)
  includes a "Does this PR cross the Apache/BSL boundary?" checkbox.
  Reviewers verify the answer before approving.

### Cultural

- [`CONTRIBUTING.md`](CONTRIBUTING.md) explains the no-migration policy
  to new contributors.
- This document, `LICENSE-BOUNDARY.md`, lives at the repo root so
  anyone landing on the project sees it before opening a PR.


## Audit procedure

To verify the boundary at any point in repo history:

```sh
# 1. The mechanical check
bash scripts/check-license-boundary.sh

# 2. The artifact check — community build must succeed without enterprise/
mv enterprise enterprise.audit-tmp
make oss
mv enterprise.audit-tmp enterprise

# 3. The capability check — community install must lack all BSL functions
psql -c "CREATE EXTENSION plexaridb;"
psql -c "SELECT pdb_license_install('any-jwt-string');"
#       expected: ERROR:  function pdb_license_install(...) does not exist
```

Step 2 should be run before every release.  Step 1 runs on every PR.
Step 3 is part of the release smoke test in `scripts/ci/`.


## Background: why a public boundary policy

Open-core companies that lose community trust tend to lose it the same
way: a feature that was open-source gets quietly relicensed, or
"premium" features get carved out of the community core, or the
boundary between tiers becomes ambiguous enough that contributors
can't tell whether their work will end up in the paid tier.

This document is the artifact that makes our boundary unambiguous in
both directions:

- Community contributors know that nothing they write today will be
  relicensed tomorrow.
- Enterprise customers know that nothing they pay for today will
  silently appear in the community build tomorrow.

The boundary script is what makes the policy real.  A boundary that
compiles but isn't enforced is a boundary that drifts.
