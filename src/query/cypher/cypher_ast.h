/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_ast.h - Abstract Syntax Tree definitions for openCypher parser
 *
 * All AST nodes start with a CypherAstNode base for type dispatch.
 * Nodes are allocated via palloc in the parser's MemoryContext.
 */

#ifndef CYPHER_AST_H
#define CYPHER_AST_H

#include "postgres.h"
#include "lib/stringinfo.h"
#include <stdbool.h>

/* ============================================================================
 * AST Node Tags
 * ============================================================================ */

typedef enum CypherNodeTag
{
    /* Top-level */
    CYP_AST_QUERY,
    CYP_AST_SINGLE_QUERY,

    /* Clauses */
    CYP_AST_MATCH,
    CYP_AST_RETURN,
    CYP_AST_FINISH,     /* GQL (the ISO Graph Query Language) FINISH:
                         * execute side effects, return no rows */
    CYP_AST_WHEN_ELSE,  /* Cypher 25: WHEN condition THEN query ELSE query END */
    CYP_AST_WITH,
    CYP_AST_CREATE,
    CYP_AST_MERGE,
    CYP_AST_DELETE,
    CYP_AST_SET,
    CYP_AST_REMOVE,
    CYP_AST_UNWIND,
    CYP_AST_LOAD_CSV,
    CYP_AST_LOAD_JSONL,

    /* Patterns */
    CYP_AST_PATTERN,
    CYP_AST_PATTERN_PATH,
    CYP_AST_NODE_PATTERN,
    CYP_AST_REL_PATTERN,

    /* Expressions */
    CYP_AST_IDENT,
    CYP_AST_PROP_ACCESS,
    CYP_AST_LITERAL_INT,
    CYP_AST_LITERAL_FLOAT,
    CYP_AST_LITERAL_STRING,
    CYP_AST_LITERAL_BOOL,
    CYP_AST_LITERAL_NULL,
    CYP_AST_LITERAL_LIST,
    CYP_AST_LITERAL_MAP,
    CYP_AST_PARAM,

    /* Operators */
    CYP_AST_BINARY_OP,
    CYP_AST_UNARY_OP,
    CYP_AST_COMPARISON,

    /* Function calls */
    CYP_AST_FUNC_CALL,

    /* CASE */
    CYP_AST_CASE,
    CYP_AST_CASE_WHEN,

    /* Comprehensions */
    CYP_AST_LIST_COMP,
    CYP_AST_PATTERN_COMP,

    /* Subqueries */
    CYP_AST_EXISTS_SUBQUERY,
    CYP_AST_COUNT_SUBQUERY,
    CYP_AST_CALL_SUBQUERY,

    /* Procedure call */
    CYP_AST_CALL,

    /* Projection items */
    CYP_AST_RETURN_ITEM,
    CYP_AST_SORT_ITEM,

    /* SET/REMOVE items */
    CYP_AST_SET_PROPERTY,
    CYP_AST_SET_LABELS,
    CYP_AST_REMOVE_PROPERTY,
    CYP_AST_REMOVE_LABELS,

    /* Map entry (key: value) */
    CYP_AST_MAP_ENTRY,

    /* Subscript (list indexing) */
    CYP_AST_SUBSCRIPT,

    /* Slice (list slicing) */
    CYP_AST_SLICE,

    /* Quantified predicates: any(x IN list WHERE pred) */
    CYP_AST_QUANTIFIED_EXPR,

    /* Map projection: n { .name, .age, extra: expr } */
    CYP_AST_MAP_PROJECTION,

    /* REDUCE expression: reduce(acc = init, x IN list | expr) */
    CYP_AST_REDUCE,

    /* ALLREDUCE expression: allReduce(acc = init, x IN list | expr, predicate) */
    CYP_AST_ALLREDUCE,

    /* FOREACH clause: FOREACH (x IN list | UPDATE_CLAUSES) */
    CYP_AST_FOREACH,

    /* Label/type check: n:Label or r:TYPE in WHERE expressions */
    CYP_AST_LABEL_CHECK,

    /* Type cast: expr::type (PostgreSQL-style) */
    CYP_AST_TYPE_CAST,

    /* COLLECT {} subquery expression: returns list of values */
    CYP_AST_COLLECT_SUBQUERY,

    /* Schema DDL */
    CYP_AST_CREATE_CONSTRAINT,
    CYP_AST_DROP_CONSTRAINT,
    CYP_AST_SHOW_CONSTRAINTS,
    CYP_AST_SHOW_TRANSACTIONS,
    CYP_AST_CREATE_INDEX,
    CYP_AST_DROP_INDEX,
    CYP_AST_SHOW_INDEXES,
    CYP_AST_SHOW_FUNCTIONS,
    CYP_AST_SHOW_PROCEDURES,
    CYP_AST_SHOW_SETTINGS,
    CYP_AST_CREATE_DATABASE,
    CYP_AST_DROP_DATABASE,
    CYP_AST_SHOW_DATABASES,
    CYP_AST_CREATE_PROCEDURE,
    CYP_AST_DROP_PROCEDURE,

    /* Utility commands */
    CYP_AST_ANALYZE_GRAPH,

    /* Graph namespace switching */
    CYP_AST_USE_GRAPH,

    /* Cypher 25 LET: bind expressions without dropping scope */
    CYP_AST_LET,

    /* TERMINATE TRANSACTIONS */
    CYP_AST_TERMINATE_TRANSACTIONS
} CypherNodeTag;

/* ============================================================================
 * Relationship Direction
 * ============================================================================ */

typedef enum CypherRelDir
{
    CYP_REL_RIGHT = 1,   /* -[r]-> */
    CYP_REL_LEFT = -1,   /* <-[r]- */
    CYP_REL_BOTH = 0     /* -[r]- */
} CypherRelDir;

/* ============================================================================
 * Binary Operator Types
 * ============================================================================ */

typedef enum CypherBinOp
{
    CYP_OP_ADD,
    CYP_OP_SUB,
    CYP_OP_MUL,
    CYP_OP_DIV,
    CYP_OP_MOD,
    CYP_OP_POW,
    CYP_OP_AND,
    CYP_OP_OR,
    CYP_OP_XOR,
    CYP_OP_EQ,
    CYP_OP_NEQ,
    CYP_OP_LT,
    CYP_OP_GT,
    CYP_OP_LTE,
    CYP_OP_GTE,
    CYP_OP_IN,
    CYP_OP_STARTS_WITH,
    CYP_OP_ENDS_WITH,
    CYP_OP_CONTAINS,
    CYP_OP_REGEX_MATCH,
    CYP_OP_CONCAT,
    /* Internal: reversed IN — n.array_prop contains literal value.
     * Created by planner when normalizing "literal IN n.prop" to
     * "n.prop ARRAY_CONTAINS literal" for GIN @> pushdown. */
    CYP_OP_ARRAY_CONTAINS
} CypherBinOp;

/* ============================================================================
 * Unary Operator Types
 * ============================================================================ */

typedef enum CypherUnaryOp
{
    CYP_UNARY_NOT,
    CYP_UNARY_MINUS,
    CYP_UNARY_PLUS,
    CYP_UNARY_IS_NULL,
    CYP_UNARY_IS_NOT_NULL,
    CYP_UNARY_IS_TYPE,
    CYP_UNARY_IS_NOT_TYPE,
    CYP_UNARY_IS_NORMALIZED,
    CYP_UNARY_IS_NOT_NORMALIZED
} CypherUnaryOp;

/* ============================================================================
 * Expression Type Inference
 * ============================================================================ */

typedef enum CypherExprType
{
    CYP_TYPE_UNKNOWN = 0,   /* default / dynamic — type not yet inferred */
    CYP_TYPE_NULL,
    CYP_TYPE_BOOL,
    CYP_TYPE_NUMBER,
    CYP_TYPE_STRING,
    CYP_TYPE_LIST,
    CYP_TYPE_MAP,
    CYP_TYPE_NODE,
    CYP_TYPE_EDGE,
    CYP_TYPE_PATH
} CypherExprType;

/* ============================================================================
 * Dynamic List for Child Nodes
 * ============================================================================ */

typedef struct CypherAstNode CypherAstNode;

typedef struct CypherAstList
{
    CypherAstNode **items;
    int             count;
    int             capacity;
} CypherAstList;

/* ============================================================================
 * Base AST Node
 * ============================================================================ */

struct CypherAstNode
{
    CypherNodeTag   tag;
    int             line;
    int             column;
    CypherExprType  inferred_type;  /* set by analyze pass for expression nodes */
};

/* ============================================================================
 * Top-Level Nodes
 * ============================================================================ */

/* Set operation types for combining query results */
typedef enum CypherSetOpKind
{
    CYP_SETOP_UNION,        /* UNION (distinct) */
    CYP_SETOP_UNION_ALL,    /* UNION ALL */
    CYP_SETOP_EXCEPT,       /* EXCEPT (distinct) */
    CYP_SETOP_EXCEPT_ALL,   /* EXCEPT ALL */
    CYP_SETOP_INTERSECT,    /* INTERSECT (distinct) */
    CYP_SETOP_INTERSECT_ALL,/* INTERSECT ALL */
    CYP_SETOP_NEXT          /* NEXT (sequential composition) */
} CypherSetOpKind;

/* Full query: single_query (UNION|EXCEPT|INTERSECT single_query)* */
typedef struct CypherAstQuery
{
    CypherAstNode     base;
    CypherAstList     parts;        /* list of CypherAstSingleQuery */
    bool             *union_all;    /* is each UNION an ALL? (set_ops says
                                     * which operation each join is) */
    CypherSetOpKind  *set_ops;      /* set operation for each join (array of union_count) */
    int               union_count;  /* number of set operations */
} CypherAstQuery;

/* Single query part: sequence of clauses */
typedef struct CypherAstSingleQuery
{
    CypherAstNode   base;
    CypherAstList   clauses;
} CypherAstSingleQuery;

/* ============================================================================
 * Clause Nodes
 * ============================================================================ */

/* USING INDEX / USING SCAN hint type */
typedef enum CypherHintType
{
    CYP_HINT_INDEX,     /* USING INDEX var:Label(prop) — encourage index use */
    CYP_HINT_SCAN       /* USING SCAN var:Label — force label scan */
} CypherHintType;

/* USING hint for MATCH clause */
typedef struct CypherMatchHint
{
    CypherHintType  type;
    char           *variable;     /* variable name (e.g. "n") */
    char           *label;        /* label name (e.g. "Person") */
    char           *property;     /* property name for INDEX hint, NULL for SCAN */
} CypherMatchHint;

/* GQL SHORTEST path quantifier mode */
typedef enum CypherShortestMode
{
    CYP_SHORTEST_NONE = 0,   /* no shortest quantifier (normal MATCH) */
    CYP_SHORTEST_ANY,        /* ANY SHORTEST — first shortest path */
    CYP_SHORTEST_ALL,        /* ALL SHORTEST — all paths of minimum length */
    CYP_SHORTEST_K           /* SHORTEST k — k shortest paths */
} CypherShortestMode;

/* MATCH / OPTIONAL MATCH */
typedef struct CypherAstMatch
{
    CypherAstNode   base;
    bool            optional;
    CypherAstNode  *pattern;      /* CYP_AST_PATTERN */
    CypherAstNode  *where;        /* expression or NULL */
    CypherAstNode  *pattern_where; /* the pattern's inline WHEREs, which the
                                    * parser conjoined into where (this is
                                    * that subtree): part of the pattern, so
                                    * they apply before a path selector,
                                    * where the rest of where applies after.
                                    * NULL when the pattern has none. */
    char           *graph_name;   /* IN graph_name override, or NULL */
    CypherShortestMode shortest_mode; /* GQL: NONE, ANY, ALL, K.. */
    int             shortest_k;       /* k value for SHORTEST k mode. */
    CypherMatchHint *hints;           /* USING INDEX/SCAN hints (NULL = none) */
    int              hint_count;      /* number of hints */
} CypherAstMatch;

/* RETURN / WITH / FINISH (share same structure) */
typedef struct CypherAstReturn
{
    CypherAstNode   base;
    bool            distinct;
    bool            return_star;
    bool            is_finish;    /* true for FINISH clause (suppress output) */
    CypherAstList   items;        /* list of CYP_AST_RETURN_ITEM */
    CypherAstNode  *order_by;     /* NULL or first CYP_AST_SORT_ITEM list */
    CypherAstList   sort_items;   /* list of CYP_AST_SORT_ITEM */
    CypherAstNode  *skip_expr;    /* expression or NULL */
    CypherAstNode  *limit_expr;   /* expression or NULL */
    CypherAstNode  *where;        /* WITH ... WHERE (only for WITH) */
    char          **star_hidden;  /* RETURN *: the analyzer's names out of
                                   * scope there (dropped by a WITH, or
                                   * local to an expression), in the
                                   * tree's own memory */
    int             star_hidden_count;
    bool            star_hidden_set;  /* star_hidden computed */
} CypherAstReturn;

/* CREATE */
typedef struct CypherAstCreate
{
    CypherAstNode   base;
    CypherAstNode  *pattern;      /* CYP_AST_PATTERN */
} CypherAstCreate;

/* MERGE */
typedef struct CypherAstMerge
{
    CypherAstNode   base;
    CypherAstNode  *pattern;      /* CYP_AST_PATTERN */
    CypherAstList   on_create;    /* SET items for ON CREATE */
    CypherAstList   on_match;     /* SET items for ON MATCH */
} CypherAstMerge;

/* DELETE / DETACH DELETE */
typedef struct CypherAstDelete
{
    CypherAstNode   base;
    bool            detach;
    CypherAstList   exprs;        /* expressions to delete */
} CypherAstDelete;

/* SET */
typedef struct CypherAstSet
{
    CypherAstNode   base;
    CypherAstList   items;        /* SET items */
} CypherAstSet;

/* REMOVE */
typedef struct CypherAstRemove
{
    CypherAstNode   base;
    CypherAstList   items;        /* REMOVE items */
} CypherAstRemove;

/* UNWIND expr AS var */
typedef struct CypherAstUnwind
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    char           *alias;
} CypherAstUnwind;

/* LOAD CSV [WITH HEADERS] FROM 'url' AS var [NULL 'string'] */
typedef struct CypherAstLoadCsv
{
    CypherAstNode   base;
    CypherAstNode  *url_expr;       /* file path expression (string) */
    char           *alias;          /* row variable name */
    bool            with_headers;   /* true if WITH HEADERS specified */
    char           *null_string;    /* if set, fields matching this become null */
} CypherAstLoadCsv;

/* LOAD JSONL FROM 'path' AS var */
typedef struct CypherAstLoadJsonl
{
    CypherAstNode   base;
    CypherAstNode  *path_expr;      /* file path expression (string) */
    char           *alias;          /* row variable name */
} CypherAstLoadJsonl;

/* ============================================================================
 * Pattern Nodes
 * ============================================================================ */

/* Pattern: comma-separated list of pattern paths */
typedef struct CypherAstPattern
{
    CypherAstNode   base;
    CypherAstList   paths;
} CypherAstPattern;

/* Single path: alternating node_pattern and rel_pattern */
typedef struct CypherAstPatternPath
{
    CypherAstNode   base;
    char           *variable;     /* named path variable (NULL if anonymous) */
    CypherAstList   elements;     /* alternating node/rel patterns */
    /* Set when the pattern was wrapped in Cypher's shortestPath()/
     * allShortestPaths() syntax — propagated up to the parent MATCH's
     * shortest_mode by parse_match. */
    CypherShortestMode shortest_wrapper;
    /* A GQL path selector written after `p =` (MATCH p = SHORTEST 2 ...),
     * as the mode and k parse_path_selector() maps it to; parse_match
     * moves it onto the MATCH.  NONE when the path has none. */
    CypherShortestMode selector;
    int             selector_k;
} CypherAstPatternPath;

/* Node pattern: (var:Label {props}) */
typedef struct CypherAstNodePattern
{
    CypherAstNode   base;
    char           *variable;     /* NULL if anonymous */
    CypherAstList   labels;       /* list of label string nodes (AND semantics) */
    CypherAstList   label_or_groups; /* DNF: list of CYP_AST_LITERAL_LIST, each
                                      * containing labels for an AND-group.
                                      * Groups are OR'd. count=0 means use labels
                                      * field with simple AND semantics. */
    CypherAstNode  *properties;   /* CYP_AST_LITERAL_MAP or NULL */
    CypherAstNode  *inline_where; /* GQL inline WHERE: (n:L WHERE expr).
                                   * The parser moves it into the WHERE of
                                   * the clause, subquery or comprehension
                                   * owning the pattern
                                   * (hoist_pattern_wheres), as it does a
                                   * relationship's; the analyzer refuses
                                   * one nothing took. */
    bool            bound_before; /* CREATE / MERGE: the variable is in
                                   * scope where the pattern stands (the
                                   * analyzer's VariableAlreadyBound test),
                                   * so the element names that binding and
                                   * creates nothing; false for a name the
                                   * pattern introduces */
} CypherAstNodePattern;

/* GQL path semantics (ISO/IEC 39075:2024) */
typedef enum CypherPathSemantics
{
    CYP_PATH_TRAIL = 0,     /* no repeated edges (the default) */
    CYP_PATH_WALK,          /* allow repeated nodes and edges */
    CYP_PATH_ACYCLIC,       /* no repeated nodes */
    CYP_PATH_SIMPLE         /* alias for ACYCLIC */
} CypherPathSemantics;

/* Relationship pattern: -[var:TYPE*min..max {props}]-> */
typedef struct CypherAstRelPattern
{
    CypherAstNode   base;
    char           *variable;     /* NULL if anonymous */
    CypherAstList   types;        /* list of type string nodes */
    CypherRelDir    direction;
    CypherAstNode  *min_hops;     /* NULL = 1 (fixed), or expression */
    CypherAstNode  *max_hops;     /* NULL = 1 (fixed), or expression */
    bool            var_length;   /* has * */
    bool            has_dotdot;   /* true if `..` separator present.
                                   * Distinguishes *N (min=max=N) from
                                   * *N..  (min=N, max=unbounded) — both
                                   * leave max_hops NULL otherwise. */
    CypherAstNode  *properties;   /* CYP_AST_LITERAL_MAP or NULL */
    bool            use_dfs;      /* true if *dfs syntax, false if *bfs or default */
    int             sample_limit; /* Per-source-node LIMIT for neighbor sampling.
                                   * 0 = no limit (default).
                                   * e.g. (m)-[e LIMIT 10]->(n) limits to 10
                                   * neighbors per source node. */
    CypherPathSemantics path_semantics; /* GQL: TRAIL (default), WALK, ACYCLIC,
                                         * SIMPLE. */
    CypherAstNode  *inline_where; /* GQL inline WHERE: -[r:T WHERE expr]->.
                                   * The parser moves it into the WHERE of
                                   * the clause, subquery or comprehension
                                   * owning the pattern (hoist_pattern_wheres),
                                   * so none outlives the parse there; the
                                   * analyzer refuses one nothing took. */
} CypherAstRelPattern;

/* ============================================================================
 * Expression Nodes
 * ============================================================================ */

/* Identifier reference */
typedef struct CypherAstIdent
{
    CypherAstNode   base;
    char           *name;
    /* Cached slot resolution: cypher_eval_expr's CYP_AST_IDENT case
     * would otherwise run cypher_var_table_lookup's strcmp loop on every
     * row.  The slot is cached keyed by the var table's stamp
     * (slot_cache_stamp), which names one version of one table's
     * contents: a subquery planned again per outer row evaluates this
     * node against a table whose layout can differ from the last
     * evaluation's, at the same address.  palloc0 leaves the stamp 0,
     * which no initialized table carries, so the first eval misses.  -1
     * in slot_cache means "lookup found nothing"; >= 0 is the slot. */
    uint64          slot_cache_stamp;
    int             slot_cache;
} CypherAstIdent;

/* Property access: expr.name */
typedef struct CypherAstPropAccess
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    char           *prop_name;
} CypherAstPropAccess;

/* Integer literal */
typedef struct CypherAstLiteralInt
{
    CypherAstNode   base;
    int64           value;
    /* Cached pre-built JSONB Datum, allocated in this AST node's own
     * MemoryContext so its lifetime matches the AST.  palloc0 leaves
     * cached_jsonb at 0, signalling "not yet built"; first eval lazily
     * builds in the AST's context and caches.  Avoids constructing a
     * fresh Numeric + Jsonb per row for the common literal-in-WHERE /
     * literal-in-projection patterns. */
    Datum           cached_jsonb;
    bool            jsonb_built;
} CypherAstLiteralInt;

/* Float literal */
typedef struct CypherAstLiteralFloat
{
    CypherAstNode   base;
    double          value;
    bool            int_overflow; /* true if this float was promoted
                                    from an integer literal too large
                                    for int64 (openCypher TCK scenarios
                                   Literals2 [9] and [10]).  */
    const char     *source_text;  /* the token as written, or NULL for
                                    a float the planner made: names an
                                    unaliased column (1e20 as 1e20), and
                                    tells INT64_MIN's literal form
                                    ("9223372036854775808") from other
                                    out-of-range literals. */
    int             source_len;
    /* See CypherAstLiteralInt: cached Jsonb Datum, lazily built in this
     * node's own MemoryContext on first eval. */
    Datum           cached_jsonb;
    bool            jsonb_built;
} CypherAstLiteralFloat;

/* String literal */
typedef struct CypherAstLiteralString
{
    CypherAstNode   base;
    char           *value;
    Datum           cached_jsonb;
    bool            jsonb_built;
} CypherAstLiteralString;

/* Boolean literal */
typedef struct CypherAstLiteralBool
{
    CypherAstNode   base;
    bool            value;
    Datum           cached_jsonb;
    bool            jsonb_built;
} CypherAstLiteralBool;

/* List literal: [expr, expr, ...] */
typedef struct CypherAstLiteralList
{
    CypherAstNode   base;
    CypherAstList   elements;
} CypherAstLiteralList;

/* Map literal: {key: expr, ...} */
typedef struct CypherAstLiteralMap
{
    CypherAstNode   base;
    CypherAstList   entries;      /* list of CYP_AST_MAP_ENTRY */
} CypherAstLiteralMap;

/* Map entry: key: value  OR  ...expr (spread) */
typedef struct CypherAstMapEntry
{
    CypherAstNode   base;
    char           *key;          /* NULL for spread entries */
    CypherAstNode  *value;        /* the value expression (or spread source) */
    bool            is_spread;    /* true for ...expr entries */
} CypherAstMapEntry;

/* Parameter: $name */
typedef struct CypherAstParam
{
    CypherAstNode   base;
    char           *name;         /* without the $ prefix */
} CypherAstParam;

/* Binary operation */
typedef struct CypherAstBinaryOp
{
    CypherAstNode   base;
    CypherBinOp     op;
    CypherAstNode  *left;
    CypherAstNode  *right;
    /* Row-invariant operand memo.  A comparison like
     * `n.t > datetime() - duration('P30D')` has a right operand that
     * references no row variable, so evaluating it again for every row
     * costs far more than a constant literal would.  The operands are
     * classified once (lazily) and, for a row-invariant operand, cache
     * its Datum keyed by the filter scan generation in CypherExecContext.
     *
     * Keyed by generation (not a bare bool) so a comprehension / subquery
     * that re-evaluates the same AST against a different row stream can't
     * read a stale value — the same staleness discipline as
     * CypherAstIdent.slot_cache_stamp.  palloc0 zero-inits inv_classified=0
     * (forces lazy classification) and *_inv_gen=0 (forces a first miss). */
    signed char     left_invariant;     /* valid once inv_classified: 0/1 */
    signed char     right_invariant;
    signed char     inv_classified;     /* 0 = not yet classified */
    uint64          left_inv_gen;
    uint64          right_inv_gen;
    Datum           left_inv_cache;
    Datum           right_inv_cache;
} CypherAstBinaryOp;

/* Unary operation */
typedef struct CypherAstUnaryOp
{
    CypherAstNode   base;
    CypherUnaryOp   op;
    CypherAstNode  *operand;
    char           *type_name;  /* for IS :: TYPE / IS NOT :: TYPE */
} CypherAstUnaryOp;

/* Function call */
typedef struct CypherAstFuncCall
{
    CypherAstNode   base;
    char           *func_name;
    CypherAstList   args;
    bool            distinct;     /* count(DISTINCT x) */
    bool            direct_resolved;    /* direct_fn looked up */
    void           *direct_fn;    /* cypher_func_direct's answer: the
                                   * function to call, or NULL */
} CypherAstFuncCall;

/* CASE expression */
typedef struct CypherAstCase
{
    CypherAstNode   base;
    CypherAstNode  *test_expr;    /* simple CASE expr or NULL */
    CypherAstList   whens;        /* list of CYP_AST_CASE_WHEN */
    CypherAstNode  *else_expr;    /* ELSE expr or NULL */
} CypherAstCase;

/* CASE WHEN condition THEN result */
typedef struct CypherAstCaseWhen
{
    CypherAstNode   base;
    CypherAstNode  *when_expr;
    CypherAstNode  *then_expr;
} CypherAstCaseWhen;

/* List comprehension: [var IN expr WHERE pred | map_expr] */
typedef struct CypherAstListComp
{
    CypherAstNode   base;
    char           *variable;
    CypherAstNode  *list_expr;
    CypherAstNode  *where_expr;   /* NULL if no WHERE */
    CypherAstNode  *map_expr;     /* NULL if no | expr */
} CypherAstListComp;

/* Quantified predicate: any/all/none/single(var IN list WHERE pred) */
typedef struct CypherAstQuantifiedExpr
{
    CypherAstNode   base;
    char           *quantifier;   /* "any", "all", "none", "single" */
    char           *variable;
    CypherAstNode  *list_expr;
    CypherAstNode  *where_expr;
    bool            from_pattern; /* a quantified relationship's inline
                                   * WHERE, which the parser hoisted into
                                   * the clause's WHERE as all(r IN r WHERE
                                   * pred): part of the pattern, so it
                                   * applies before a path selector, where
                                   * the MATCH's own WHERE applies after */
} CypherAstQuantifiedExpr;

/* Pattern comprehension: [(n)-[:REL]->(m) WHERE pred | expr] */
typedef struct CypherAstPatternComp
{
    CypherAstNode   base;
    CypherAstNode  *pattern;      /* CYP_AST_PATTERN_PATH */
    CypherAstNode  *where_expr;   /* optional WHERE filter */
    CypherAstNode  *map_expr;     /* expression after | */
    /* Set by the analyzer where the comprehension stands: the outer names
     * in scope there, as for CypherAstExistsSubquery.  A node or
     * relationship of the pattern among them is bound, and null it
     * matches nothing; inner_query imports them. */
    char          **scope_names;
    int             scope_name_count;
    bool            scope_recorded;
    /* A pattern the comprehension's evaluators cannot walk
     * (cypher_pattern_needs_match): MATCH pattern WHERE where_expr RETURN
     * map_expr, evaluated as a COLLECT subquery is, the planner walking it
     * as a MATCH; NULL otherwise.  The fields above stay for the
     * analyzer. */
    CypherAstNode  *inner_query;
} CypherAstPatternComp;

/* Map projection: source { .prop1, .prop2, key: expr } */
typedef struct CypherAstMapProjection
{
    CypherAstNode   base;
    CypherAstNode  *source;       /* the variable being projected */
    CypherAstList   entries;      /* CYP_AST_MAP_ENTRY: value=NULL means .prop shorthand */
} CypherAstMapProjection;

/* EXISTS { subquery } and COUNT { subquery } — same struct */
typedef struct CypherAstExistsSubquery
{
    CypherAstNode   base;
    CypherAstNode  *pattern;      /* single pattern (bare form, no MATCH) */
    CypherAstNode  *where;        /* optional WHERE of the bare form */
    CypherAstList   match_clauses; /* list of CYP_AST_MATCH for multi-MATCH body */
    bool            is_pattern_predicate; /* true for bare WHERE pattern (no EXISTS kw) */
    CypherAstNode  *inner_query;  /* full inner query (CYP_AST_QUERY) when body
                                     contains WITH/aggregation — supersedes
                                     match_clauses path (openCypher TCK
                                     scenario ExistentialSubquery2 [2]) */
    /* Set by the analyzer where the expression stands: the outer names
     * in scope there.  The body imports exactly these, as a fixed base
     * layer no clause of the body drops.  Unset (scope_recorded false):
     * every outer name is imported. */
    char          **scope_names;
    int             scope_name_count;
    bool            scope_recorded;
} CypherAstExistsSubquery;

/* COLLECT { inner_query } — subquery expression returning a list */
typedef struct CypherAstCollectSubquery
{
    CypherAstNode   base;
    CypherAstNode  *inner_query;  /* full inner query with RETURN (CYP_AST_QUERY) */
    char          **scope_names;  /* as on CypherAstExistsSubquery */
    int             scope_name_count;
    bool            scope_recorded;
} CypherAstCollectSubquery;

/* CALL { inner_query } — subquery block */
/* ON ERROR mode for CALL {} IN TRANSACTIONS */
typedef enum CypherOnErrorMode
{
    CYP_ON_ERROR_FAIL = 0,      /* default: abort on first error */
    CYP_ON_ERROR_CONTINUE,      /* skip failed batch, continue */
    CYP_ON_ERROR_BREAK          /* stop processing, keep successful batches */
} CypherOnErrorMode;

typedef struct CypherAstCallSubquery
{
    CypherAstNode       base;
    CypherAstNode      *inner_query;      /* the full inner query */
    bool                optional;         /* true for OPTIONAL CALL {} */
    bool                in_transactions;  /* true if IN TRANSACTIONS present */
    int                 batch_size;       /* OF n ROWS (0 = default 1000) */
    CypherOnErrorMode   on_error;         /* ON ERROR mode */
    bool                report_status;    /* REPORT STATUS requested */
    char               *status_var;       /* REPORT STATUS AS <name> */
} CypherAstCallSubquery;

/* CALL procedure(args) [YIELD col1 [AS a1], col2 [AS a2] | YIELD *]
 *
 * yield_items: column names from YIELD (the procedure's output columns).
 * yield_aliases (parallel): optional alias for each yielded column.
 *   Entry is NULL when no alias was given (alias defaults to the column
 *   name).  Entry is the alias string when `col AS alias` was written.
 * yield_star: true when `YIELD *` was used (yield all declared columns;
 *   yield_items / yield_aliases are unused / empty).
 */
typedef struct CypherAstCall
{
    CypherAstNode   base;
    char           *procedure_name;   /* e.g. "pdb_pagerank" */
    char           *display_name;     /* as the query wrote it, e.g.
                                       * "gds.pageRank.stream"; NULL for
                                       * one the parser built */
    CypherAstList   args;             /* expression arguments */
    char          **yield_items;      /* column names from YIELD */
    char          **yield_aliases;    /* alias per item; NULL = no alias */
    int             yield_count;
    bool            yield_star;       /* YIELD * */
} CypherAstCall;

/* Cypher 25: WHEN condition THEN query ELSE query END */
typedef struct CypherAstWhenElse
{
    CypherAstNode   base;          /* tag = CYP_AST_WHEN_ELSE */
    CypherAstNode  *condition;     /* boolean expression */
    CypherAstNode  *then_query;    /* inner query for THEN branch */
    CypherAstNode  *else_query;    /* inner query for ELSE branch, or NULL */
} CypherAstWhenElse;

/* Subscript: expr[index] */
typedef struct CypherAstSubscript
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    CypherAstNode  *index;
} CypherAstSubscript;

/* Slice: expr[start..end] / expr[..end] / expr[start..]
 * NULL start means "from the beginning"; NULL end means "to the end".
 * Negative indexes count from the back, matching Cypher / Python. */
typedef struct CypherAstSlice
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    CypherAstNode  *start;
    CypherAstNode  *end;
} CypherAstSlice;

/* ============================================================================
 * Projection Items
 * ============================================================================ */

/* RETURN/WITH item: expr AS alias */
typedef struct CypherAstReturnItem
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    char           *alias;        /* NULL if no AS */
} CypherAstReturnItem;

/* ORDER BY item: expr ASC/DESC */
typedef struct CypherAstSortItem
{
    CypherAstNode   base;
    CypherAstNode  *expr;
    bool            ascending;    /* true = ASC (default), false = DESC */
} CypherAstSortItem;

/* ============================================================================
 * SET/REMOVE Items
 * ============================================================================ */

/* SET n.prop = expr */
typedef struct CypherAstSetProperty
{
    CypherAstNode   base;
    CypherAstNode  *target;       /* property access expression */
    CypherAstNode  *value;
    bool            is_merge;     /* true for += (property merge), false for = */
} CypherAstSetProperty;

/* SET n:Label */
typedef struct CypherAstSetLabels
{
    CypherAstNode   base;
    char           *variable;
    CypherAstList   labels;
} CypherAstSetLabels;

/* REMOVE n.prop */
typedef struct CypherAstRemoveProperty
{
    CypherAstNode   base;
    CypherAstNode  *target;       /* property access expression */
} CypherAstRemoveProperty;

/* REMOVE n:Label */
typedef struct CypherAstRemoveLabels
{
    CypherAstNode   base;
    char           *variable;
    CypherAstList   labels;
} CypherAstRemoveLabels;

/* Label/type check: n:Label, n:A|B, or r:TYPE in WHERE expressions */
typedef struct CypherAstLabelCheck
{
    CypherAstNode   base;
    CypherAstNode  *expr;         /* the variable expression */
    char           *label;        /* primary label or type name to check */
    char          **or_labels;    /* additional OR labels (NULL if single) */
    int             or_label_count; /* number of additional OR labels */
    char          **and_labels;   /* additional AND labels (n:A:B) — node
                                   * must have ALL of {label} ∪ and_labels */
    int             and_label_count;
} CypherAstLabelCheck;

/* Type cast: expr::type (PostgreSQL-style) */
typedef struct CypherAstTypeCast
{
    CypherAstNode   base;
    CypherAstNode  *expr;         /* expression being cast */
    char           *target_type;  /* PostgreSQL type name (e.g., "int", "text") */
} CypherAstTypeCast;

/* REDUCE expression: reduce(accumulator = init, variable IN list | expression) */
typedef struct CypherAstReduce
{
    CypherAstNode   base;
    char           *accumulator;    /* accumulator variable name */
    CypherAstNode  *init_expr;      /* initial value expression */
    char           *variable;       /* iteration variable name */
    CypherAstNode  *list_expr;      /* list to iterate over */
    CypherAstNode  *expr;           /* expression evaluated per element */
} CypherAstReduce;

/* allReduce(acc = init, x IN list | reducer, predicate) */
typedef struct CypherAstAllReduce
{
    CypherAstNode   base;
    char           *accumulator;    /* accumulator variable name */
    CypherAstNode  *init_expr;      /* initial value expression */
    char           *variable;       /* iteration variable name */
    CypherAstNode  *list_expr;      /* list to iterate over */
    CypherAstNode  *expr;           /* reducer expression per element */
    CypherAstNode  *predicate;      /* predicate checked per step */
} CypherAstAllReduce;

/* FOREACH clause: FOREACH (variable IN list | clauses) */
typedef struct CypherAstForeach
{
    CypherAstNode   base;
    char           *variable;       /* iteration variable name */
    CypherAstNode  *list_expr;      /* list to iterate over */
    CypherAstList   clauses;        /* update clauses (CREATE, SET, DELETE, etc.) */
} CypherAstForeach;

/* ============================================================================
 * Schema DDL Nodes
 * ============================================================================ */

/* Constraint kind for CREATE CONSTRAINT */
typedef enum CypherConstraintKind
{
    CYP_CONSTRAINT_UNIQUE,              /* IS UNIQUE (property) */
    CYP_CONSTRAINT_NOT_NULL,            /* IS NOT NULL */
    CYP_CONSTRAINT_NODE_KEY,            /* IS NODE KEY (unique + not null) */
    CYP_CONSTRAINT_REL_UNIQUE,          /* relationship IS UNIQUE (no dup edges) */
    CYP_CONSTRAINT_REL_UNIQUE_SOURCE,   /* IS UNIQUE PER SOURCE (1:N / one outgoing) */
    CYP_CONSTRAINT_REL_UNIQUE_TARGET,   /* IS UNIQUE PER TARGET (N:1 / one incoming) */
    CYP_CONSTRAINT_TYPE_CHECK           /* IS :: TYPE (property type enforcement) */
} CypherConstraintKind;

/* CREATE CONSTRAINT [name] FOR (n:Label) REQUIRE n.prop IS UNIQUE/NOT NULL
 * CREATE CONSTRAINT [name] FOR ()-[r:TYPE]-() REQUIRE r.prop IS NOT NULL */
typedef struct CypherAstCreateConstraint
{
    CypherAstNode           base;
    char                   *constraint_name;  /* optional user-specified name */
    char                   *label;            /* node label or edge type */
    bool                    is_edge;          /* true for relationship constraints */
    CypherConstraintKind    kind;
    char                  **properties;       /* property names */
    int                     property_count;
    char                   *type_name;        /* for IS :: TYPE constraints */
    bool                    if_not_exists;
} CypherAstCreateConstraint;

/* DROP CONSTRAINT name [IF EXISTS] */
typedef struct CypherAstDropConstraint
{
    CypherAstNode   base;
    char           *constraint_name;
    bool            if_exists;
} CypherAstDropConstraint;

/* CREATE PROCEDURE name(arg :: TYPE?, ...) :: (yield :: TYPE?, ...) [AS body]
 *
 * The parser refuses an AS body, so a procedure is a declaration only:
 * CALL checks its arguments and YIELD names against the signature and
 * returns the rows stored in its pdb_user_procedures row (body_rows, an
 * empty JSONB array unless something writes rows there), so by default no
 * rows.  The openCypher TCK declares procedures this way. */
typedef struct CypherAstCreateProcedure
{
    CypherAstNode   base;
    char           *procedure_name;     /* dotted name, e.g. "test.doNothing" */
    char          **arg_names;
    char          **arg_types;          /* Cypher type names */
    bool           *arg_nullable;
    int             arg_count;
    char          **yield_names;
    char          **yield_types;
    bool           *yield_nullable;
    int             yield_count;
    /* The body of CREATE PROCEDURE ... AS { ... }; always NULL, since the
     * parser refuses a body. */
    CypherAstNode  *body_query;
} CypherAstCreateProcedure;

/* DROP PROCEDURE [IF EXISTS] name */
typedef struct CypherAstDropProcedure
{
    CypherAstNode   base;
    char           *procedure_name;
    bool            if_exists;
} CypherAstDropProcedure;

/* SHOW CONSTRAINTS */
typedef struct CypherAstShowConstraints
{
    CypherAstNode   base;
} CypherAstShowConstraints;

/* SHOW TRANSACTIONS */
typedef struct CypherAstShowTransactions
{
    CypherAstNode   base;
} CypherAstShowTransactions;

/* TERMINATE TRANSACTIONS id1, id2, ... */
typedef struct CypherAstTerminateTransactions
{
    CypherAstNode   base;
    CypherAstList   tx_ids;     /* string, integer and parameter nodes */
} CypherAstTerminateTransactions;

/* Index type for CREATE INDEX */
typedef enum CypherIndexType
{
    CYP_INDEX_RANGE = 0,    /* default B-tree index */
    CYP_INDEX_TEXT,          /* pg_trgm GIN index for CONTAINS/ENDS WITH */
    CYP_INDEX_POINT         /* reserved for spatial indexes */
} CypherIndexType;

/* CREATE [RANGE|TEXT|POINT] INDEX [name] FOR (n:Label) ON (n.property) */
typedef struct CypherAstCreateIndex
{
    CypherAstNode   base;
    char           *index_name;     /* optional user-specified name */
    char           *label;          /* node label */
    char           *property_name;  /* property to index */
    bool            if_not_exists;
    CypherIndexType index_type;     /* RANGE, TEXT, or POINT */
} CypherAstCreateIndex;

/* DROP INDEX name [IF EXISTS] */
typedef struct CypherAstDropIndex
{
    CypherAstNode   base;
    char           *index_name;
    bool            if_exists;
} CypherAstDropIndex;

/* SHOW INDEXES */
typedef struct CypherAstShowIndexes
{
    CypherAstNode   base;
} CypherAstShowIndexes;

/* SHOW FUNCTIONS */
typedef struct CypherAstShowFunctions
{
    CypherAstNode   base;
} CypherAstShowFunctions;

/* SHOW PROCEDURES */
typedef struct CypherAstShowProcedures
{
    CypherAstNode   base;
} CypherAstShowProcedures;

/* SHOW SETTINGS */
typedef struct CypherAstShowSettings
{
    CypherAstNode   base;
} CypherAstShowSettings;

/* CREATE DATABASE name [IF NOT EXISTS] */
typedef struct CypherAstCreateDatabase
{
    CypherAstNode   base;
    char           *db_name;
    bool            if_not_exists;
} CypherAstCreateDatabase;

/* DROP DATABASE name */
typedef struct CypherAstDropDatabase
{
    CypherAstNode   base;
    char           *db_name;
    bool            if_exists;
} CypherAstDropDatabase;

/* SHOW DATABASES */
typedef struct CypherAstShowDatabases
{
    CypherAstNode   base;
} CypherAstShowDatabases;

/* ANALYZE GRAPH — flush plan cache and run PostgreSQL ANALYZE */
typedef struct CypherAstAnalyzeGraph
{
    CypherAstNode   base;
} CypherAstAnalyzeGraph;

/* USE graph_name — switch active graph for subsequent clauses */
typedef struct CypherAstUseGraph
{
    CypherAstNode   base;
    char           *graph_name;     /* target graph name */
} CypherAstUseGraph;

/* ============================================================================
 * AST List Helper Functions
 * ============================================================================ */

static inline void
cypher_ast_list_init(CypherAstList *list)
{
    list->items = NULL;
    list->count = 0;
    list->capacity = 0;
}

static inline void
cypher_ast_list_append(CypherAstList *list, CypherAstNode *node)
{
    if (list->count >= list->capacity)
    {
        int new_cap = list->capacity == 0 ? 4 : list->capacity * 2;
        CypherAstNode **new_items = palloc(new_cap * sizeof(CypherAstNode *));
        if (list->items)
        {
            memcpy(new_items, list->items, list->count * sizeof(CypherAstNode *));
            pfree(list->items);
        }
        list->items = new_items;
        list->capacity = new_cap;
    }
    list->items[list->count++] = node;
}

/* ============================================================================
 * AST Node Constructor Helpers
 * ============================================================================ */

static inline CypherAstNode *
cypher_ast_alloc(CypherNodeTag tag, Size size, int line, int col)
{
    CypherAstNode *node = (CypherAstNode *) palloc0(size);
    node->tag = tag;
    node->line = line;
    node->column = col;
    return node;
}

#define MAKE_AST(type, tag, line, col) \
    ((type *) cypher_ast_alloc(tag, sizeof(type), line, col))

/* ============================================================================
 * Parser API
 * ============================================================================ */

/* Parse a Cypher query string into an AST. Returns NULL on error. */
CypherAstNode *cypher_parse(const char *query, int query_len,
                            MemoryContext ctx, char **error_msg);

/* Parse a single Cypher expression into an AST. Returns NULL on error. */
CypherAstNode *cypher_parse_expression(const char *expr_text, int expr_len,
                                        MemoryContext ctx, char **error_msg);

/* Whether an expression's pattern (CYP_AST_PATTERN or CYP_AST_PATTERN_PATH)
 * must be answered by a planned MATCH (cypher_parser.c): it holds a
 * variable-length relationship, or two or more relationships the
 * expression evaluators would not keep distinct. */
bool cypher_pattern_needs_match(CypherAstNode *pattern);

/* Get a human-readable name for an AST node tag */
const char *cypher_ast_tag_name(CypherNodeTag tag);

/* Print an AST tree into a StringInfo for debugging */
void cypher_ast_print(CypherAstNode *node, StringInfo buf, int depth);

/*
 * Every expression child of expr, each handed to fn with the names the child
 * is evaluated under that expr binds (a comprehension's variable, a reduce's
 * accumulator and variable, a pattern comprehension's pattern variables).  A
 * subquery's body (EXISTS, COUNT, COLLECT) is clauses with its own scope, not
 * a child.  The one walk every analysis that must see a whole expression
 * uses (the aggregate detector, the implicit grouping check, the aggregate
 * finders): scripts/check-expr-walk.sh holds it to every node kind.
 */
typedef void (*CypherAstExprChildFn) (CypherAstNode *child, char **bound,
                                      int nbound, void *arg);
void cypher_ast_expr_children(CypherAstNode *expr, CypherAstExprChildFn fn,
                              void *arg);

/* A name an enclosing comprehension, quantifier or reduce binds, on a chain
 * from the innermost: an expression under it that names it reads that
 * binding, not an outer variable or alias of the same name. */
typedef struct CypherAstBound
{
    const char *name;
    const struct CypherAstBound *next;
} CypherAstBound;

bool cypher_ast_bound_has(const CypherAstBound *bound, const char *name);

/*
 * expr with fn applied from the top down.  fn sees each node with the names
 * bound where it stands and answers the node itself, to go on into its
 * children, or a replacement, taken as it is.  A node with a replaced child
 * is copied, so the statement's own tree is never written: a subquery's
 * body is analyzed and planned again for each evaluation, in memory that
 * does not outlive it.  A subquery and a pattern comprehension are handed
 * to fn and not entered: their bodies have a scope of their own.  Every
 * rewrite of an expression (an alias to its definition, a projected
 * expression to its alias) goes through this walk, and
 * scripts/check-expr-walk.sh holds it to every node kind.
 */
typedef CypherAstNode *(*CypherAstRewriteFn) (CypherAstNode *node,
                                              const CypherAstBound *bound,
                                              void *arg);
CypherAstNode *cypher_ast_expr_rewrite(CypherAstNode *expr, CypherAstRewriteFn fn,
                                       void *arg, const CypherAstBound *bound);

/* Whether a and b are the same expression: the same kinds, operators,
 * names and literals, child by child; a subquery and a pattern
 * comprehension by their fingerprints (cypher_ast_fingerprint_equal).
 * Matching an expression with a projected one uses this, never their text
 * (scripts/check-expr-walk.sh): the text drops parentheses and abbreviates
 * comprehensions. */
bool cypher_ast_expr_equal(const CypherAstNode *a, const CypherAstNode *b);

/* Whether a and b have the same plan-cache fingerprint under one name
 * table (cypher_query.c): the comparison of a subquery or a pattern
 * comprehension, whose bodies are clauses and patterns. */
bool cypher_ast_fingerprint_equal(CypherAstNode *a, CypherAstNode *b);

/* Whether expr may read one of the names on the chain.  A subquery or
 * pattern comprehension reads every name in its recorded scope, or any
 * name when none was recorded. */
bool cypher_ast_expr_reads_any(CypherAstNode *expr, const CypherAstBound *names);

/* expr with each sub-expression that equals a projected item of w (one with
 * an alias) replaced by the alias: the rows past an aggregate or DISTINCT
 * hold the item's value, not the variables it was computed from.  With
 * idents false, a bare variable or parameter is left as written.  A
 * sub-expression that reads a name a comprehension binds around it is not
 * the item's value and is not replaced. */
CypherAstNode *cypher_ast_items_to_aliases(CypherAstNode *expr,
                                           CypherAstReturn *w, bool idents);

#endif /* CYPHER_AST_H */
