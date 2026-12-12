# Security — start here

This directory is PlexariDB's security audit framework.  It is the
**single source of truth** for the bug classes we've found, the
patterns to look for, and the tools we run.

## Files

| File | Purpose | Read when |
|---|---|---|
| [`playbook.md`](playbook.md) | Catalog of 14 bug classes, each with TL;DR + tier-1/2/3 audit instructions + fix template | Reviewing a PR.  Adding code in a security-sensitive area.  Onboarding. |
| [`threat-model.md`](threat-model.md) | STRIDE matrix per surface (SQL / Bolt / the metrics port / mmap'd CSR) | New surface introduced.  Reviewing customer-specific threat assumptions. |
| [`cwe-coverage.md`](cwe-coverage.md) | CWE Base-level weakness matrix (165 entries) mapping each applicable CWE → SEC-NN class | Compliance review.  Ensuring no whole class of weakness is missed. |
| [`multi-tenant.md`](multi-tenant.md) | Multi-tenant deployment guide — RLS setup, APOC revocation, role layout | Before exposing a PlexariDB instance to multiple tenants. |
| [`tls.md`](tls.md) | TLS hardening guide — cipher list, min-version, mTLS, compliance cross-reference | Hardening for SOC 2 / FedRAMP / PCI-DSS / HIPAA deployments. |
| [`codeql/`](codeql/) | CodeQL queries for the bug classes grep can't catch | Running `make audit-codeql`.  Adding a data-flow check. |
| `open-issues.md` | NEEDS_HUMAN_REVIEW items (deployment-pattern decisions) | Before a customer engagement.  Planning multi-tenant deployments. |
| [`audit-2026-05.md`](audit-2026-05.md) | The May 2026 audit and its findings | Looking up "when was this bug class introduced / fixed?" |

## If you have 5 minutes

Read the **TL;DR table** at the top of [`playbook.md`](playbook.md).
That's the index — 13 rows, each pointing at a section with the
full pattern.

## If you're reviewing a PR

1. Run `bash scripts/ci/pre-commit-audit.sh` on the changed files.
   It maps each file to the relevant playbook sections.
2. For each SEC-NN it lists, read the matching section of `playbook.md`.
3. Apply the tier-2 questions.  These are the prompts on the
   `.github/pull_request_template.md` checklist.
4. If tier-3 (data-flow / cross-file) feels relevant, invoke
   `Agent(subagent_type="security-auditor")` for an AI second opinion.

## If you're adding new code

The PR template's checklist surfaces the questions automatically.
But the short version: for each new file you touch, ask:

| Question | If yes → playbook section |
|---|---|
| Does this build SQL via `appendStringInfo` / `snprintf`? | [SEC-01](playbook.md#sec-01) |
| Does this register a new GUC that affects access control? | [SEC-03](playbook.md#sec-03) |
| Does this add a recursive parser function? | [SEC-04](playbook.md#sec-04) |
| Does this add a buffer-grow helper paired with direct writes? | [SEC-05](playbook.md#sec-05) |
| Does this change JWT or auth-secret handling? | [SEC-06](playbook.md#sec-06), [SEC-08](playbook.md#sec-08) |
| Does this `mmap()` a file and walk header offsets? | [SEC-07](playbook.md#sec-07) |
| Does this parse JSON / packstream maps by key into out-params? | [SEC-09](playbook.md#sec-09) |
| Does this log user-controlled text? | [SEC-10](playbook.md#sec-10) |

## If you're an AI agent (or future Claude session)

Read this file, then `playbook.md` in full.  Then invoke
`Agent(subagent_type="security-auditor")` on the diff.  The subagent
is configured to apply the playbook's tier-2 and tier-3 questions
mechanically and return a structured report.

The playbook is the source of truth.  Memory notes I (Claude) saved
in past sessions are *summaries* of what's in the playbook; if memory
and playbook disagree, the playbook is authoritative.

## How the three tiers compose

```
Tier 1 (automated)             Tier 2 (reviewer)            Tier 3 (AI / threat-model)
──────────────────             ─────────────────            ──────────────────────────
scripts/ci/audit.sh        ↘                                ↗  Agent(security-auditor)
make audit-deep            ↘   .github/pull_request_      ↗   reads playbook + diff,
scripts/ci/pre-commit-     →   template.md surfaces      →    correlates cross-file,
  audit.sh                 ↗   tier-2 questions per PR    ↘   asks tier-3 questions
docs/security/codeql/*.ql  ↗                                ↘  (data-flow, intent)
make audit-smith           ↗                                  (random-Cypher fuzz)
make audit-matrix          ↗                                  (multi-PG-version build)
```

The PR template links to playbook sections.  The subagent reads the
playbook.  The audit script prints playbook anchors.  Every artifact
points at the same canonical source.

## Available make targets

| Target | Purpose | When |
|---|---|---|
| `make audit-deep` | Grep-based pattern scan (audit.sh) | Pre-commit |
| `make audit-precommit [REV=...]` | Map changed files to playbook sections | Before commit |
| `make audit-codeql` | Run CodeQL queries (x86_64 only) | Pre-merge on x86 host |
| `make audit-matrix [VERS=...]` | Cold build + main pg_regress schedule against PG 14/15/16/17/18 | Before release |
| `make audit-smith [N=...]` | Random-Cypher executor fuzz | Weekly; pre-release |
| `make audit-pgspot` | pgspot SQL safety scanner | Before SQL changes; pre-release |
| `make audit-diff` | PlexariDB ↔ Neo4j differential | When testing parser/semantic changes |
| `make audit-diff-baseline` | Capture PlexariDB-only baseline (no Neo4j needed) | Before refactor; pre-release |
| `make audit-memory [N=...]` | RSS-slope leak detector over N queries | Pre-release; suspecting a leak |
| `make audit-full` | All local checks combined | Big change pre-commit |
| `make fuzz-all` | Sanitizer fuzz on every parser | Pre-release |
| `make cypher-libfuzz` | Coverage-guided cypher fuzz | Active bug-hunting |

## What you cannot find here

- **Cryptographic primitive review.**  We use OpenSSL HMAC; we have not
  formally verified its constant-time properties match our needs.
  Trust the upstream library; if the threat model requires
  formal-methods crypto, that's an out-of-tree decision.
- **Customer-specific threat models.**  The playbook documents the
  *codebase's* attack surface.  Specific deployments (multi-tenant
  SaaS vs single-tenant on-prem vs air-gapped) bring their own
  threat models.  See `open-issues.md` for the NEEDS_REVIEW items
  that depend on deployment context.
- **A finished audit.**  The playbook is *living*.  New code can
  introduce new bug classes.  The 13 currently listed are the ones
  we've encountered; the next one will require adding SEC-14.

## Maintenance

The playbook is updated when:

1. A new bug class is found in this codebase (add SEC-NN section).
2. A bug class is decisively fixed and removed from active risk
   (mark "Currently safe" in that section, but never delete the
   section — it's the regression-prevention record).
3. The audit script gets a new check that catches a class (update
   the SEC-NN's "Tier 1 — automated" line).

If you're updating the playbook, also:
- Update the TL;DR table at the top.
- Update `scripts/ci/pre-commit-audit.sh`'s path → SEC-ID map if
  the new class has specific files.
- Update `.github/pull_request_template.md`'s checklist if it's a
  class reviewers should ask about routinely.

That's it.  No other files duplicate this knowledge.
