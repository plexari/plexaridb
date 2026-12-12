# CodeQL queries for PlexariDB

These are the bug-class queries grep can't express.  They run via the
CodeQL CLI against a built database of the project.

## Why CodeQL (and why not Semgrep / Snyk / Trivy)

We deliberately avoid SaaS scanners (see `SECURITY_AUDIT.md` supply-chain
section).  CodeQL is special-cased because:

- Queries are version-pinnable to a specific QL ruleset hash.
- Queries can be self-written and self-audited (these are < 100 lines each).
- The CodeQL CLI is downloadable from GitHub directly, no transitive
  Python/Go deps.  Run offline after first install.
- It can express inter-procedural taint tracking, which is the one
  thing grep fundamentally cannot do.

We pin the CodeQL CLI version + checksum in `docs/security/codeql/README.md`
(this file) and `make audit-codeql` verifies before running.

## Setup (one-time)

### Architecture support

CodeQL CLI ships for **linux64 (x86_64)** and **macos64** only.  Native
aarch64 (Apple Silicon, AWS Graviton, NVIDIA Grace, etc.) is NOT
supported by upstream as of CodeQL 2.18.0.

If your dev host is aarch64:
- **Recommended:** skip local CodeQL; rely on the CI workflow
  (`.github/workflows/codeql.yml`) which runs on GitHub's x86_64
  runners.  The queries here are still useful as version-pinned
  reference for what we want CI to check.
- **Alternative:** run CodeQL in an x86_64 docker container via
  qemu-user-static.  Slow (~10× native) but works for occasional
  local verification.

### Native install (x86_64 Linux/macOS)

```bash
CODEQL_VERSION=2.18.0  # pin
mkdir -p ~/.local/codeql
cd ~/.local/codeql
wget "https://github.com/github/codeql-cli-binaries/releases/download/v${CODEQL_VERSION}/codeql-linux64.zip"
sha256sum codeql-linux64.zip  # verify against the release notes
unzip codeql-linux64.zip
export PATH=~/.local/codeql/codeql:$PATH

# Build the CodeQL database (one-time per major code change)
cd /plexaridb
codeql database create plexaridb.db --language=cpp \
    --command="make clean && make"
```

## Running queries

```bash
# Run one query
codeql query run docs/security/codeql/sec-01-spi-execute-tainted.ql \
    -d plexaridb.db --output=results.bqrs
codeql bqrs decode results.bqrs --format=text

# Run all queries
for q in docs/security/codeql/*.ql; do
    echo "=== $(basename $q) ==="
    codeql query run "$q" -d plexaridb.db --output=/tmp/r.bqrs && \
        codeql bqrs decode /tmp/r.bqrs --format=text
done
```

Or use the convenience target:
```bash
make audit-codeql   # runs all *.ql in this directory, reports
```

## Current queries

| File | Catches | Playbook |
|---|---|---|
| `sec-01-spi-execute-tainted.ql` | User-input → SPI_execute without quoting | [SEC-01](../playbook.md#sec-01) |
| `sec-03-pgc-userset-security.ql` | PGC_USERSET on a possible security-enforcement GUC | [SEC-03](../playbook.md#sec-03) |
| `sec-05-void-ensure-oob.ql` | `void` ensure() + unchecked direct write | [SEC-05](../playbook.md#sec-05) |
| `sec-09-json-dup-key-leak.ql` | Key-dispatch *out = X without prior free() | [SEC-09](../playbook.md#sec-09) |
| `sec-10-log-injection.ql` | Log call with user-input variable not sanitized | [SEC-10](../playbook.md#sec-10) |

## When to add a new query

The bar is high.  CodeQL queries are real maintenance — they false-positive,
they break on AST changes, they need re-running on every diff.  Only add
one when:

1. The bug class is in the playbook (SEC-NN).
2. grep / awk can't express it (data-flow, missing checks across calls).
3. The bug has appeared at least twice (i.e., regression evidence
   shows a real risk class, not a one-off).

When adding a query, also update:
- This README's "Current queries" table
- The playbook's SEC-NN section's "Tier 1 — automated" line
- The Makefile's `audit-codeql` target if you want it run automatically
