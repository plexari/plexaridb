/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_error_codes.h — the extension's structured error codes
 *
 * Each code names an error's category and subcategory, as
 * PDB.<Category>.<Subcategory>, and travels in the error's DETAIL field
 * (PDB_ERRDETAIL below), so a client can match on the code instead of
 * parsing the message text.  The SQL function pdb_error_codes()
 * (sql/modules/utilities/runtime.sql) lists every code defined here;
 * scripts/check-error-codes.sh fails when the two differ.
 */

#ifndef PDB_ERROR_CODES_H
#define PDB_ERROR_CODES_H

/* ============================================================================
 * Parse / Syntax Errors
 * ============================================================================ */
#define PDB_ERR_PARSE_SYNTAX            "PDB.Parse.SyntaxError"
#define PDB_ERR_PARSE_INVALID_TOKEN     "PDB.Parse.InvalidToken"
#define PDB_ERR_PARSE_UNICODE_ESCAPE    "PDB.Parse.UnicodeEscape"
#define PDB_ERR_PARSE_NULL_BYTE         "PDB.Parse.NullByte"

/* ============================================================================
 * Constraint Violation Errors
 * ============================================================================ */
#define PDB_ERR_CONSTRAINT_UNIQUE       "PDB.Constraint.UniqueViolation"
#define PDB_ERR_CONSTRAINT_FK           "PDB.Constraint.ForeignKeyViolation"
#define PDB_ERR_CONSTRAINT_CHECK        "PDB.Constraint.CheckViolation"
#define PDB_ERR_CONSTRAINT_NOT_NULL     "PDB.Constraint.NotNullViolation"
#define PDB_ERR_CONSTRAINT_INTEGRITY    "PDB.Constraint.IntegrityViolation"

/* ============================================================================
 * Type / Value Errors
 * ============================================================================ */
#define PDB_ERR_TYPE_MISMATCH           "PDB.Type.Mismatch"
#define PDB_ERR_TYPE_INVALID_VALUE      "PDB.Type.InvalidValue"
#define PDB_ERR_TYPE_OVERFLOW           "PDB.Type.Overflow"
#define PDB_ERR_TYPE_INVALID_CAST       "PDB.Type.InvalidCast"

/* ============================================================================
 * Permission / Authorization Errors
 * ============================================================================ */
#define PDB_ERR_AUTH_UNAUTHORIZED       "PDB.Auth.Unauthorized"
#define PDB_ERR_AUTH_FORBIDDEN          "PDB.Auth.Forbidden"
#define PDB_ERR_AUTH_EXPIRED            "PDB.Auth.Expired"

/* ============================================================================
 * Entity Not Found Errors
 * ============================================================================ */
#define PDB_ERR_NOT_FOUND_NODE          "PDB.NotFound.Node"
#define PDB_ERR_NOT_FOUND_EDGE          "PDB.NotFound.Edge"
#define PDB_ERR_NOT_FOUND_GRAPH         "PDB.NotFound.Graph"
#define PDB_ERR_NOT_FOUND_ENTITY        "PDB.NotFound.Entity"
#define PDB_ERR_NOT_FOUND_FUNCTION      "PDB.NotFound.Function"
#define PDB_ERR_NOT_FOUND_LABEL         "PDB.NotFound.Label"

/* ============================================================================
 * Limit Exceeded Errors
 * ============================================================================ */
#define PDB_ERR_LIMIT_RESULT_ROWS       "PDB.Limit.ResultRows"
#define PDB_ERR_LIMIT_MEMORY            "PDB.Limit.Memory"
#define PDB_ERR_LIMIT_DEPTH             "PDB.Limit.TraversalDepth"
#define PDB_ERR_LIMIT_FRONTIER          "PDB.Limit.FrontierSize"
#define PDB_ERR_LIMIT_LIST_SIZE         "PDB.Limit.ListSize"
#define PDB_ERR_LIMIT_TIMEOUT           "PDB.Limit.Timeout"
#define PDB_ERR_LIMIT_VISITED_NODES     "PDB.Limit.VisitedNodes"
#define PDB_ERR_LIMIT_DEGREE            "PDB.Limit.DegreeCap"
#define PDB_ERR_LIMIT_DATUM_SIZE        "PDB.Limit.DatumSize"

/* ============================================================================
 * Arithmetic Errors (Bolt: Neo.ClientError.Statement.ArithmeticError)
 * ============================================================================ */
#define PDB_ERR_ARITHMETIC_INTEGER_OVERFLOW "PDB.Arithmetic.IntegerOverflow"

/* ============================================================================
 * Feature / Unsupported Errors
 * ============================================================================ */
#define PDB_ERR_UNSUPPORTED_FEATURE     "PDB.Unsupported.Feature"
#define PDB_ERR_UNSUPPORTED_CLAUSE      "PDB.Unsupported.Clause"
#define PDB_ERR_UNSUPPORTED_FUNCTION    "PDB.Unsupported.Function"

/* ============================================================================
 * Internal / System Errors
 * ============================================================================ */
#define PDB_ERR_INTERNAL_ERROR          "PDB.Internal.Error"
#define PDB_ERR_INTERNAL_SPI_FAILURE    "PDB.Internal.SPIFailure"
#define PDB_ERR_INTERNAL_OOM            "PDB.Internal.OutOfMemory"

/* ============================================================================
 * Transaction Errors
 * ============================================================================ */
#define PDB_ERR_TX_DEADLOCK             "PDB.Transaction.Deadlock"
#define PDB_ERR_TX_TIMEOUT              "PDB.Transaction.Timeout"
#define PDB_ERR_TX_CONCURRENT           "PDB.Transaction.ConcurrentAccess"

/* ============================================================================
 * Request / Protocol Errors
 * ============================================================================ */
#define PDB_ERR_REQUEST_INVALID         "PDB.Request.Invalid"
#define PDB_ERR_REQUEST_BAD_PARAM       "PDB.Request.BadParameter"
#define PDB_ERR_REQUEST_METHOD          "PDB.Request.MethodNotAllowed"
#define PDB_ERR_REQUEST_NOT_FOUND       "PDB.Request.RouteNotFound"

/* ============================================================================
 * Schema Errors
 * ============================================================================ */
#define PDB_ERR_SCHEMA_INDEX_EXISTS     "PDB.Schema.IndexAlreadyExists"
#define PDB_ERR_SCHEMA_INDEX_NOT_FOUND  "PDB.Schema.IndexNotFound"

/* ============================================================================
 * The prefix of the errdetail() text that carries a code, as
 * "PDB_ERROR: PDB.Category.Subcategory".  Clients read the code from the
 * DETAIL field of the PostgreSQL error.
 * ============================================================================ */
#define PDB_ERROR_DETAIL_PREFIX "PDB_ERROR: "

/*
 * Puts a code in an ereport's DETAIL.  For example:
 *   ereport(ERROR,
 *       (errcode(ERRCODE_SYNTAX_ERROR),
 *        errmsg("unexpected token '%s'", tok),
 *        PDB_ERRDETAIL(PDB_ERR_PARSE_SYNTAX)));
 */
#define PDB_ERRDETAIL(pdb_code)  errdetail("%s%s", PDB_ERROR_DETAIL_PREFIX, pdb_code)

/*
 * The SQLSTATEs no PG_CATCH may swallow.
 *  - 42501 insufficient_privilege: every security and scope refusal raises
 *    it.  Swallowed, a refusal becomes a silent row -- a repeatable probe
 *    of what the scope hides -- and never reaches the server's log.
 *  - 57014 query_canceled: a cancel or a statement timeout.  Swallowed, the
 *    statement runs on past it, and nothing raises it again.
 * Every PG_CATCH that flushes an error without re-throwing it consults
 * this first and re-throws what it names; scripts/check-error-swallow.sh
 * holds every such catch to it.
 */
static inline bool
pdb_error_never_swallowed(int sqlerrcode)
{
    return sqlerrcode == ERRCODE_INSUFFICIENT_PRIVILEGE ||
           sqlerrcode == ERRCODE_QUERY_CANCELED;
}

/*
 * The SQLSTATEs that a PG_CATCH which declines must still raise.  Such a
 * catch flushes the error and returns no result, so the caller runs the
 * same work another way (usually the SQL path), which decides.
 *  - 57014 query_canceled: as above.
 *  - class 40, 40001 and 40P01 among them: a caller's retry signal, and
 *    the transaction's state is no longer the one the other path assumes.
 *  - 55P03 lock_not_available: a lock timeout or NOWAIT the session set.
 *  - 53200 out_of_memory: the other path would only fail the same way.
 * A privilege refusal is not named: the other path runs the same read as
 * the same user and raises the refusal where it applies.  Only a catch
 * listed in DECLINES in scripts/check-error-swallow.sh consults this in
 * place of pdb_error_never_swallowed.
 */
static inline bool
pdb_error_never_declined(int sqlerrcode)
{
    return sqlerrcode == ERRCODE_QUERY_CANCELED ||
           ERRCODE_TO_CATEGORY(sqlerrcode) == ERRCODE_TRANSACTION_ROLLBACK ||
           sqlerrcode == ERRCODE_LOCK_NOT_AVAILABLE ||
           sqlerrcode == ERRCODE_OUT_OF_MEMORY;
}

#endif /* PDB_ERROR_CODES_H */
