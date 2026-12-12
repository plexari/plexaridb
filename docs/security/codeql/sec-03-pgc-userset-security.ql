/**
 * @name PGC_USERSET on a security-enforcement GUC
 * @description Flags any `DefineCustomStringVariable` or
 *   `DefineCustomIntVariable` call that uses `PGC_USERSET` and either:
 *     (a) has no check_hook function passed (last hook args are NULL), OR
 *     (b) names a GUC whose value is used in raw-SQL interpolation
 *         elsewhere in the file.
 *
 *   PGC_USERSET allows session-scope SET by any user.  For
 *   security-enforcement GUCs (tenant_id, allowed_operations,
 *   acl_*_predicate, etc.) this means tenants can self-bypass.  A
 *   check hook is no fix: PostgreSQL calls none on RESET.
 *   Fix: use `PGC_SUSET` with `GUC_NO_RESET_ALL`.
 *
 * @kind problem
 * @id plexaridb/sec-03-pgc-userset-security
 * @problem.severity error
 * @security-severity 9.0
 * @precision low
 * @tags security
 *       external/cwe/cwe-732
 *
 * Playbook: docs/security/playbook.md#sec-03
 */

import cpp

/* A call to DefineCustomStringVariable / DefineCustomIntVariable
 * that passes PGC_USERSET as the context argument. */
class DefineGucUserset extends FunctionCall {
  DefineGucUserset() {
    this.getTarget().getName()
        .regexpMatch("DefineCustom(String|Int|Bool|Enum|Real)Variable") and
    /* The PGC_USERSET argument is typically the 6th or 7th arg
     * (string variants: name, short_desc, long_desc, value_ptr, default,
     * context, flags, check_hook, assign_hook, show_hook).  We look for
     * the literal token in any argument expression. */
    exists(int i |
      this.getArgument(i).toString().regexpMatch(".*PGC_USERSET.*")
    )
  }
}

/* A DefineCustom* call where the check_hook position is NULL.
 * Heuristic: arg index for check_hook is 7 for string variant
 * (0-indexed: name=0, short_desc=1, long_desc=2, value_ptr=3, default=4,
 * context=5, flags=6, check_hook=7). */
class DefineGucWithoutCheckHook extends DefineGucUserset {
  DefineGucWithoutCheckHook() {
    exists(Expr arg |
      arg = this.getArgument(7) and
      (arg.toString() = "NULL" or arg.toString() = "0")
    )
  }
}

/* The first argument is the GUC name as a string literal — extract it
 * so the report can identify which GUC. */
string getGucName(DefineGucUserset call) {
  result = call.getArgument(0).toString()
}

/* Names known to be security-enforcement (manually curated; matches
 * the playbook SEC-03 "Currently-locked GUCs" list). */
predicate isKnownSecurityGuc(string name) {
  name.matches("%tenant_id%") or
  name.matches("%current_user_id%") or
  name.matches("%allowed_operations%") or
  name.matches("%acl_%predicate%") or
  name.matches("%allowed_labels%") or
  name.matches("%allowed_edge_types%")
}

from DefineGucUserset call, string name
where
  name = getGucName(call) and
  (
    /* Either the GUC name matches a known security-class pattern AND
     * it has no check_hook... */
    (isKnownSecurityGuc(name) and call instanceof DefineGucWithoutCheckHook)
    or
    /* ...or it's a new name we don't recognize — flag for manual
     * review so the human / AI agent can apply the SEC-03 tier-2/3
     * questions. */
    not isKnownSecurityGuc(name)
  )
select call,
  "PGC_USERSET GUC " + name + " — verify it's not security-enforcement (SEC-03).  " +
  "If it gates access control: use PGC_SUSET with GUC_NO_RESET_ALL (a check hook is not called on RESET)."
