/**
 * @name JSON / packstream dup-key out-param leak
 * @description Flags loops over JSON-body / packstream maps that
 *   assign to `char **` (or similar) out-params by key without freeing
 *   the previous value.  Repeated keys leak the prior allocation.
 *   For credential fields, the prior leak retains plaintext secret bytes
 *   on the heap (heap-disclosure amplifier).
 *
 *   Pattern: `if (strcmp(key, "X") == 0) { *out_x = decode_string(...); }`
 *   should be `{ free(*out_x); *out_x = decode_string(...); }`.
 *
 * @kind problem
 * @id plexaridb/sec-09-json-dup-key-leak
 * @problem.severity warning
 * @security-severity 5.0
 * @precision medium
 * @tags security
 *       external/cwe/cwe-401
 *
 * Playbook: docs/security/playbook.md#sec-09
 */

import cpp

/* Find assignments inside a key-dispatch chain: an AssignExpr to a
 * pointer dereference (`*out_x = ...`) where the enclosing if-stmt
 * is a `strcmp(key, "literal") == 0` check. */
class KeyDispatchAssign extends AssignExpr {
  KeyDispatchAssign() {
    /* LHS is a pointer-deref like *out_x or out_x[0]. */
    this.getLValue() instanceof PointerDereferenceExpr
    and
    /* Enclosing condition contains strcmp(*, "literal") == 0. */
    exists(IfStmt enclosing, FunctionCall sc |
      enclosing.getThen().getEnclosingStmt*() = this.getEnclosingStmt() and
      sc.getTarget().getName() = "strcmp" and
      sc.getEnclosingFunction() = this.getEnclosingFunction() and
      sc.getArgument(1) instanceof StringLiteral
    )
  }
}

/* Find a free() call on the same pointer dereference in the same
 * block — sanitizer for the above. */
predicate hasPriorFree(AssignExpr assign) {
  exists(FunctionCall freeCall, Block parent, int freeIdx, int assignIdx |
    freeCall.getTarget().getName() = "free" and
    parent.getAStmt() = freeCall.getEnclosingStmt() and
    parent.getAStmt() = assign.getEnclosingStmt() and
    parent.getStmt(freeIdx) = freeCall.getEnclosingStmt() and
    parent.getStmt(assignIdx) = assign.getEnclosingStmt() and
    freeIdx < assignIdx and
    /* The freed pointer must be the same lvalue. */
    freeCall.getArgument(0).toString() = assign.getLValue().toString()
  )
}

from KeyDispatchAssign assign
where not hasPriorFree(assign)
select assign,
  "Assignment to *out via key-dispatch (strcmp) without a prior free() — " +
  "duplicate keys leak the prior allocation (SEC-09).  Add `free(*out)` before " +
  "the assignment; if the field is credentials, also memset to zero first."
