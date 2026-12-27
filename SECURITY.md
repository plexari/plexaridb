# Security Policy

## Supported Versions

| Version | PostgreSQL | Supported |
|---------|-----------|-----------|
| Latest  | 15-18     | Yes       |

## Reporting a Vulnerability

**Do NOT open a public GitHub issue for security vulnerabilities.**

Email security reports to: security@plexari.com

### What to Expect

PlexariDB is a small project. The times below are targets, not guarantees:

- We aim to acknowledge your report within 3 business days.
- We aim to send an initial assessment, including severity, within 10
  business days.
- We fix the most serious problems first. How long a fix takes depends on the
  problem, and we will keep you updated while we work on it.
- We ask you to keep the details private until a fix is released, and we will
  agree on a disclosure date with you. If a fix is taking longer than 90 days,
  we will discuss with you what to publish and when.
- We will credit you when we publish the fix, unless you would rather we
  didn't.

### What Qualifies

- SQL injection through Cypher queries
- Buffer overflows in C extension code
- Memory corruption or use-after-free
- Privilege escalation via extension functions
- Denial of service through resource exhaustion (unbounded queries)

### What Does NOT Qualify

- Bugs that require PostgreSQL superuser access (by design)
- Performance issues
- Missing input validation that returns an error (not a crash)
