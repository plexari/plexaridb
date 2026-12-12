/**
 * @name Log injection via %s with user-controlled value
 * @description Flags log-call sites where `%s` formats a string that
 *   came from user input (PG_GETARG_TEXT, cypher_jsonb_to_cstring,
 *   etc.) without first going through a sanitizer (any function whose
 *   name suggests "escape"/"sanitize"/"redact").  C only: the Rust Bolt
 *   server in bolt/ passes client text through log::sanitize.  An attacker can embed control
 *   characters (\n, \r) in the value to forge log lines.
 *
 * @kind problem
 * @id plexaridb/sec-10-log-injection
 * @problem.severity warning
 * @security-severity 4.0
 * @precision low
 * @tags security
 *       external/cwe/cwe-117
 *
 * Playbook: docs/security/playbook.md#sec-10
 */

import cpp

/* Calls to logging macros / functions that take a printf-style format. */
class LogCall extends FunctionCall {
  LogCall() {
    this.getTarget().getName() in [
        "elog", "ereport", "fprintf",
        "syslog", "perror"
      ]
  }
}

/* User-input sources (same as SEC-01). */
predicate isUserInputCall(FunctionCall fc) {
  fc.getTarget().getName() in [
      "PG_GETARG_TEXT_PP", "PG_GETARG_TEXT_P",
      "text_to_cstring",
      "cypher_jsonb_to_cstring",
      "ps_decode_string",
      "json_extract_str", "json_extract_string",
      "ws_json_get_string"
    ]
}

/* Sanitizers — functions whose name suggests they neutralize log output. */
predicate isLogSanitizer(FunctionCall fc) {
  fc.getTarget().getName().regexpMatch("(?i).*(redact|sanitize|escape|quote_literal).*")
}

/* Find a log call where an argument's value originated from a user-input
 * call.  Heuristic: look for a local variable name that appears in both
 * the log call's args AND a recent user-input assignment.  Inexact;
 * false-positive prone — review hits manually. */
from LogCall log, FunctionCall input, Variable v
where
  isUserInputCall(input) and
  log.getEnclosingFunction() = input.getEnclosingFunction() and
  /* Some arg of the log call references this variable. */
  exists(VariableAccess va | va = log.getAnArgument().getAChild*() and va.getTarget() = v) and
  /* The variable was assigned from the input call. */
  exists(AssignExpr a | a.getRValue() = input and a.getLValue().(VariableAccess).getTarget() = v) and
  /* No sanitizer was called on this variable before the log call. */
  not exists(FunctionCall san | isLogSanitizer(san) and
    san.getEnclosingFunction() = log.getEnclosingFunction() and
    san.getAnArgument().toString().regexpMatch(".*" + v.getName() + ".*"))
select log,
  "Log call may include unsanitized user-controlled string " + v.getName() +
  " — control chars (newline / carriage return) in the value could forge log lines (SEC-10).  " +
  "Run through a sanitizer or hex-escape control chars first."
