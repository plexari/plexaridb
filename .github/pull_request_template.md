<!-- Thanks for the PR.  The checklist below is your prompt to think about
     specific bug classes we've seen in this codebase.  Each item links
     to the security playbook for the full pattern + fix template.
     If the answer is "N/A" for your change, just delete that line. -->

## What changed
<!-- One-sentence description.  More in the commit message if needed. -->

## Why
<!-- The "why" — what problem this solves.  Keep it specific. -->

## Before review
<!-- For contributors from outside the project; maintainers delete this
     section.  The rules are in CONTRIBUTING.md, "What to Send, and How"
     and "Sign Your Commits Off". -->

- [ ] The issue where a maintainer agreed to the approach, or invited this
      pull request: #
      (delete this line for documentation, a test, or a small fix for a
      clear bug that needs no issue)
- [ ] Every commit is signed off (`git commit -s`)

## Security checklist
<!-- Tier-2 prompts from docs/security/playbook.md.  Skip rows that
     clearly don't apply.  When in doubt, run `make audit` and consult
     the linked section. -->

- [ ] [SEC-01](../docs/security/playbook.md#sec-01--sql-injection-via-raw-s-to-spi)
      Any new `appendStringInfo(&sql, "...%s...", x)` or
      `snprintf(sql, "...%s...", x)` where `x` is user-controllable and
      `sql` reaches `SPI_execute` / `PQexec`? → use `quote_literal_cstr`
      / `quote_identifier`.
- [ ] [SEC-03](../docs/security/playbook.md#sec-03--pgc_userset-on-a-security-enforcement-guc)
      Any new `DefineCustomStringVariable` / `DefineCustomIntVariable`?
      → if it's a security-enforcement variable, attach
      `check_security_locked_guc` or use `PGC_SUSET`.
- [ ] [SEC-04](../docs/security/playbook.md#sec-04--parser-self-recursion-stack-overflow)
      Any new recursive function in `src/query/cypher/cypher_parser.c`?
      → add `check_stack_depth()` and a depth-counter cap.
- [ ] [SEC-05](../docs/security/playbook.md#sec-05--void-returning-ensure--direct-buflen-write)
      Any new `void ensure(...)`-style grow-helper paired with direct
      `buf->data[buf->len++] = ...` writes? → make ensure return
      `bool`, check at every caller.
- [ ] [SEC-06](../docs/security/playbook.md#sec-06--jwt-validator-pitfalls)
      Changes to JWT validation (`bolt/src/auth.rs`, `Auth::verify_jwt`,
      or the claims parser in `bolt/src/json.rs`)? → verify the
      alg-header check, integer-only `exp`/`nbf`, exact `iss`/`aud`.
- [ ] [SEC-07](../docs/security/playbook.md#sec-07--mmapd-file-header-section-offset--mmap_size)
      New `mmap(...)` + header-offset accumulator? → bounds-check
      final offset vs mmap_size.
- [ ] [SEC-09](../docs/security/playbook.md#sec-09--json-dup-key-out-param-leak)
      Code reading a key from a client's PackStream or JSON map? →
      a decoded map keeps duplicate keys; decide which occurrence
      counts (`Value::get` takes the first) or refuse duplicates, as
      the JWT claims parser does.
- [ ] [SEC-10](../docs/security/playbook.md#sec-10--log-injection-via-control-chars-in-user-input)
      Log line includes user-controlled text? → sanitize control chars
      first (see `sanitize` in `bolt/src/log.rs`).
- [ ] [SEC-11](../docs/security/playbook.md#sec-11--hand-rolled--doubler-instead-of-quote_literal_cstr)
      Any new hand-rolled `'`-doubler or `strchr(*p, '\'')` loop?
      → use `quote_literal_cstr` instead.

## License boundary
<!-- This repository is Apache 2.0, and the core never depends on the
     separately licensed enterprise extension.  See LICENSE-BOUNDARY.md. -->

- [ ] Does any new code refer to the enterprise extension (an
      `#include`, a `\i`, a function call or a symbol)?  If yes, rework
      it so the dependency points the other way.  The `License boundary`
      check catches the usual forms (LICENSE-BOUNDARY.md lists them),
      not every one.

## Verification
<!-- What you ran.  At minimum: -->
- [ ] `make audit-deep` clean (or hits triaged)
- [ ] `bash test/run_regress.sh main` passes
- [ ] `bash scripts/check-license-boundary.sh` passes
- [ ] If touching parser / decoder / network surface: relevant
      `make X-fuzz` / `make X-libfuzz` clean (the Bolt server's
      decoders: `make bolt-test`)

## Threat-model context
<!-- For changes touching auth, GUC enforcement, RLS, or multi-tenant:
     who is the attacker, what can they do before this change, what
     after?  Skip for non-security changes. -->
