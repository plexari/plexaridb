/**
 * @name void-returning ensure() followed by unchecked buf[len++] write
 * @description Flags every call to a void-returning capacity-grow helper
 *   (ps_ensure, similar) where the next statement does an unchecked
 *   write via buf->data[buf->len++] or memcpy(buf->data + buf->len, ...).
 *   This is the OOB-on-OOM pattern: if ensure() can't grow the buffer,
 *   the following direct write goes past the allocated region.
 * @kind problem
 * @id plexaridb/sec-05-void-ensure-oob
 * @problem.severity warning
 * @security-severity 7.5
 * @precision medium
 * @tags security
 *       external/cwe/cwe-787
 *
 * Playbook: docs/security/playbook.md#sec-05
 *
 * Heuristic: looks at functions whose name contains "ensure", "grow",
 * or "reserve" and returns void.  Flags the call followed by an
 * adjacent direct buffer write.  May produce false positives — review
 * each hit against the playbook section.
 */

import cpp

/* A call to a void-returning capacity-grow helper. */
class GrowHelperCall extends FunctionCall {
  GrowHelperCall() {
    this.getTarget().getType() instanceof VoidType and
    this.getTarget()
        .getName()
        .regexpMatch("(?i).*(ensure|grow|reserve).*") and
    /* First arg should be pointer-to-struct (the buffer). */
    this.getArgument(0).getType().getUnderlyingType() instanceof PointerType
  }
}

/* A statement that directly writes into buf->data using buf->len. */
class DirectBufferWriteStmt extends ExprStmt {
  DirectBufferWriteStmt() {
    /* Pattern A: `buf->data[buf->len++] = ...` */
    exists(AssignExpr assign | assign = this.getExpr() and
      assign.getLValue().toString().regexpMatch(".*\\[.*\\+\\+\\].*"))
    or
    /* Pattern B: `memcpy(buf->data + buf->len, ...)` */
    exists(FunctionCall mc | mc = this.getExpr() and
      mc.getTarget().getName() = "memcpy" and
      mc.getArgument(0).toString().regexpMatch(".*\\+.*len.*"))
  }
}

from GrowHelperCall grow, ExprStmt growStmt, DirectBufferWriteStmt write,
     Block parent, int growIdx
where
  growStmt.getExpr() = grow and
  parent.getStmt(growIdx) = growStmt and
  parent.getStmt(growIdx + 1) = write
select grow,
  "Call to void-returning grow-helper '" + grow.getTarget().getName() +
  "' is immediately followed by an unchecked buffer write at " +
  write.getLocation() + ".  If the grow fails (OOM / capacity overflow), " +
  "the next write goes OOB.  See SEC-05 — convert ensure() to return bool, " +
  "check at every call site."
