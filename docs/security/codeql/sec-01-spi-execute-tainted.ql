/**
 * @name SQL injection via raw %s into SPI_execute
 * @description Flags any path where a value from a known user-input source
 *   (PG_GETARG_TEXT, text_to_cstring, cypher_jsonb_to_cstring,
 *   ps_decode_string) reaches a StringInfo passed to SPI_execute / PQexec
 *   without going through quote_literal_cstr or quote_identifier.
 *
 *   This is a **path-problem** query.  To see the full taint chain in
 *   the result, use `codeql query run --format=text` or open in the
 *   CodeQL VS Code extension.
 *
 * @kind path-problem
 * @id plexaridb/sec-01-spi-execute-tainted
 * @problem.severity error
 * @security-severity 8.0
 * @precision medium
 * @tags security
 *       external/cwe/cwe-89
 *
 * Playbook: docs/security/playbook.md#sec-01
 *
 * To run (x86_64 host only — CodeQL CLI doesn't ship aarch64 yet):
 *   codeql database create plexaridb.db --language=cpp \
 *       --command="make clean && make"
 *   codeql query run docs/security/codeql/sec-01-spi-execute-tainted.ql \
 *       -d plexaridb.db --format=text
 */

import cpp
import semmle.code.cpp.dataflow.new.TaintTracking
import semmle.code.cpp.dataflow.new.DataFlow
import SqlInjectionFlow::PathGraph

/* Sources: function calls that return attacker-influenced data. */
predicate isUserInputCall(FunctionCall fc) {
  fc.getTarget().getName() in [
      "PG_GETARG_TEXT_PP", "PG_GETARG_TEXT_P",
      "text_to_cstring",
      "cypher_jsonb_to_cstring",
      "ps_decode_string"
    ]
}

/* Sinks: first argument of SPI_execute / SPI_exec / PQexec. */
predicate isSpiExecuteSink(Expr e) {
  exists(FunctionCall fc |
    fc.getTarget().getName() in ["SPI_execute", "SPI_exec", "PQexec"] and
    e = fc.getArgument(0)
  )
}

/* Sanitizers: any path through quote_literal_cstr / quote_identifier,
 * or via a parameterized SPI call (which doesn't interpolate). */
predicate isQuotingSanitizer(DataFlow::Node node) {
  exists(FunctionCall fc |
    fc.getTarget().getName() in ["quote_literal_cstr", "quote_identifier"] and
    node.asExpr() = fc
  )
}

module SqlInjectionConfig implements DataFlow::ConfigSig {
  predicate isSource(DataFlow::Node source) {
    isUserInputCall(source.asExpr())
  }

  predicate isSink(DataFlow::Node sink) {
    isSpiExecuteSink(sink.asExpr())
  }

  predicate isBarrier(DataFlow::Node node) {
    isQuotingSanitizer(node)
  }
}

module SqlInjectionFlow = TaintTracking::Global<SqlInjectionConfig>;

from SqlInjectionFlow::PathNode source, SqlInjectionFlow::PathNode sink
where SqlInjectionFlow::flowPath(source, sink)
select sink.getNode(), source, sink,
  "User-controlled value from $@ reaches SPI_execute without " +
  "quote_literal_cstr / quote_identifier (SEC-01).",
  source.getNode(), source.getNode().toString()
