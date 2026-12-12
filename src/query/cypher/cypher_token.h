/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_token.h - Token types and lexer structures for openCypher parser
 */

#ifndef CYPHER_TOKEN_H
#define CYPHER_TOKEN_H

#include "postgres.h"

/* ============================================================================
 * Token Types
 * ============================================================================ */

typedef enum CypherTokenType
{
    /* Literals */
    CYP_TOK_INTEGER_LIT,    /* 42, 0xFF */
    CYP_TOK_FLOAT_LIT,      /* 3.14, 1e10 */
    CYP_TOK_STRING_LIT,     /* 'hello' or "hello" */
    CYP_TOK_TRUE,           /* true */
    CYP_TOK_FALSE,          /* false */
    CYP_TOK_NULL_LIT,       /* null */

    /* Identifiers and parameters */
    CYP_TOK_IDENT,          /* variable/label names */
    CYP_TOK_PARAM,          /* $param */

    /* Keywords - clauses */
    CYP_TOK_MATCH,
    CYP_TOK_OPTIONAL,
    CYP_TOK_WHERE,
    CYP_TOK_RETURN,
    CYP_TOK_WITH,
    CYP_TOK_CREATE,
    CYP_TOK_MERGE,
    CYP_TOK_DELETE,
    CYP_TOK_DETACH,
    CYP_TOK_SET,
    CYP_TOK_REMOVE,
    CYP_TOK_UNWIND,
    CYP_TOK_LOAD,
    CYP_TOK_UNION,
    CYP_TOK_EXCEPT,
    CYP_TOK_INTERSECT,
    CYP_TOK_NEXT,           /* NEXT (sequential composition) */
    CYP_TOK_CALL,
    CYP_TOK_YIELD,
    CYP_TOK_FOREACH,

    /* Keywords - modifiers */
    CYP_TOK_ORDER,
    CYP_TOK_BY,
    CYP_TOK_SKIP_KW,        /* SKIP (avoid macro conflict) */
    CYP_TOK_LIMIT,
    CYP_TOK_ASC,
    CYP_TOK_ASCENDING,
    CYP_TOK_DESC,
    CYP_TOK_DESCENDING,
    CYP_TOK_DISTINCT,
    CYP_TOK_AS,
    CYP_TOK_ON,
    CYP_TOK_ALL,

    /* Keywords - boolean operators */
    CYP_TOK_AND,
    CYP_TOK_OR,
    CYP_TOK_NOT,
    CYP_TOK_XOR,
    CYP_TOK_IN,
    CYP_TOK_IS,

    /* Keywords - string predicates */
    CYP_TOK_STARTS,
    CYP_TOK_ENDS,
    CYP_TOK_CONTAINS,

    /* Keywords - CASE */
    CYP_TOK_CASE,
    CYP_TOK_WHEN,
    CYP_TOK_THEN,
    CYP_TOK_ELSE,
    CYP_TOK_END,

    /* Keywords - subqueries */
    CYP_TOK_EXISTS,
    CYP_TOK_COUNT,

    /* Keywords - query modifiers */
    CYP_TOK_EXPLAIN,
    CYP_TOK_PROFILE,

    /* Keywords - DDL */
    CYP_TOK_DROP,
    CYP_TOK_SHOW,
    CYP_TOK_USE,

    /* Keywords - aliases from GQL (the ISO Graph Query Language) */
    CYP_TOK_LET,            /* GQL LET = Cypher WITH */
    CYP_TOK_FILTER,         /* GQL FILTER = Cypher WHERE */
    CYP_TOK_FOR,            /* GQL FOR = Cypher UNWIND */
    CYP_TOK_FINISH,         /* GQL FINISH = RETURN with no result rows */

    /* Keywords - GQL path semantics */
    CYP_TOK_TRAIL,          /* TRAIL - no repeated edges */
    CYP_TOK_WALK,           /* WALK - allow repeated nodes/edges */
    CYP_TOK_ACYCLIC,        /* ACYCLIC - no repeated nodes */
    CYP_TOK_SIMPLE,         /* SIMPLE - alias for ACYCLIC */
    CYP_TOK_SHORTEST,       /* SHORTEST - path quantifier */
    CYP_TOK_ANY,            /* ANY - path quantifier modifier */
    CYP_TOK_EXCL,           /* ! - label negation */

    /* Comparison operators */
    CYP_TOK_EQ,             /* = */
    CYP_TOK_NEQ,            /* <> */
    CYP_TOK_LT,             /* < */
    CYP_TOK_GT,             /* > */
    CYP_TOK_LTE,            /* <= */
    CYP_TOK_GTE,            /* >= */
    CYP_TOK_REGEX_MATCH,    /* =~ */

    /* Arithmetic operators */
    CYP_TOK_PLUS,           /* + */
    CYP_TOK_MINUS,          /* - */
    CYP_TOK_STAR,           /* * */
    CYP_TOK_SLASH,          /* / */
    CYP_TOK_PERCENT,        /* % */
    CYP_TOK_CARET,          /* ^ (power) */
    CYP_TOK_PLUS_EQ,        /* += (property merge) */

    /* Punctuation */
    CYP_TOK_DOT,            /* . */
    CYP_TOK_DOTDOT,         /* .. (range in var-length) */
    CYP_TOK_DOTDOTDOT,      /* ... (spread in map literals) */
    CYP_TOK_COMMA,          /* , */
    CYP_TOK_COLON,          /* : */
    CYP_TOK_DOUBLECOLON,    /* :: (PG type cast) */
    CYP_TOK_SEMICOLON,      /* ; */
    CYP_TOK_PIPE,           /* | */
    CYP_TOK_PIPE_PIPE,     /* || (concat) */
    CYP_TOK_AMP,            /* & */
    CYP_TOK_QUESTION,       /* ? (a nullable type in a procedure signature) */

    /* Delimiters */
    CYP_TOK_LPAREN,         /* ( */
    CYP_TOK_RPAREN,         /* ) */
    CYP_TOK_LBRACKET,       /* [ */
    CYP_TOK_RBRACKET,       /* ] */
    CYP_TOK_LBRACE,         /* { */
    CYP_TOK_RBRACE,         /* } */

    /* Relationship arrows */
    CYP_TOK_DASH,           /* - (part of relationship) */
    CYP_TOK_ARROW_RIGHT,    /* -> */
    CYP_TOK_ARROW_LEFT,     /* <- */

    /* Special */
    CYP_TOK_EOF,
    CYP_TOK_ERROR
} CypherTokenType;

/* ============================================================================
 * Token Structure
 * ============================================================================ */

typedef struct CypherToken
{
    CypherTokenType type;
    const char     *start;      /* pointer into original query string */
    int             length;
    int             line;
    int             column;

    /* Pre-computed values for literals */
    union
    {
        int64       int_val;
        double      float_val;
    } value;

    /* True for FLOAT_LIT tokens that originated from an integer
     * literal too large for int64.  Lets the parser raise
     * SyntaxError IntegerOverflow per Cypher spec. */
    bool            int_overflow;
} CypherToken;

/* ============================================================================
 * Lexer State
 * ============================================================================ */

typedef struct CypherLexer
{
    const char     *source;     /* original query string (not owned) */
    int             source_len;
    const char     *current;    /* current scan position */
    int             line;
    int             column;
    MemoryContext   ctx;        /* memory context for allocations */

    /* Token buffer for lookahead */
    CypherToken     peeked;
    bool            has_peeked;
} CypherLexer;

/* ============================================================================
 * Lexer API
 * ============================================================================ */

/* Initialize a lexer for the given query string */
void cypher_lexer_init(CypherLexer *lexer, const char *query, int query_len,
                       MemoryContext ctx);

/* Get the next token (advances position) */
CypherToken cypher_lexer_next(CypherLexer *lexer);

/* Peek at the next token without consuming it */
CypherToken cypher_lexer_peek(CypherLexer *lexer);

/* Get a human-readable name for a token type */
const char *cypher_token_type_name(CypherTokenType type);

#endif /* CYPHER_TOKEN_H */
