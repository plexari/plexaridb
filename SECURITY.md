# Security Policy

## Supported Versions

| Version | PostgreSQL | Supported |
|---------|-----------|-----------|
| Latest  | 15-18     | Yes       |

## Reporting a Vulnerability

**Do NOT open a public GitHub issue for security vulnerabilities.**

Email security reports to: security@plexari.com

### Response Timeline

- **48 hours**: Acknowledgment of report
- **7 days**: Initial assessment and severity classification
- **30 days**: Fix developed and tested
- **45 days**: Public disclosure (coordinated)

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
