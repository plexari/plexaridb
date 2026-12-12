/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_lexer.c - Hand-written tokenizer for openCypher queries
 *
 * Implements a zero-copy lexer: tokens point back into the original
 * query string. Keywords are case-insensitive. All allocation uses
 * the provided MemoryContext.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/memutils.h"

#include "cypher_token.h"
#include "plexaridb.h"      /* PDB_TUPLESTORE_DONESTORING */

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <string.h>

/* ============================================================================
 * Keyword Table
 * ============================================================================
 * Sorted alphabetically for binary search. All keywords are stored lowercase.
 */

typedef struct KeywordEntry
{
    const char     *keyword;
    CypherTokenType type;
} KeywordEntry;

static const KeywordEntry keywords[] = {
    {"acyclic",    CYP_TOK_ACYCLIC},
    {"all",        CYP_TOK_ALL},
    {"and",        CYP_TOK_AND},
    {"as",         CYP_TOK_AS},
    {"asc",        CYP_TOK_ASC},
    {"ascending",  CYP_TOK_ASCENDING},
    {"by",         CYP_TOK_BY},
    {"call",       CYP_TOK_CALL},
    {"case",       CYP_TOK_CASE},
    {"contains",   CYP_TOK_CONTAINS},
    {"create",     CYP_TOK_CREATE},
    {"delete",     CYP_TOK_DELETE},
    {"desc",       CYP_TOK_DESC},
    {"descending", CYP_TOK_DESCENDING},
    {"detach",     CYP_TOK_DETACH},
    {"distinct",   CYP_TOK_DISTINCT},
    {"drop",       CYP_TOK_DROP},
    {"else",       CYP_TOK_ELSE},
    {"end",        CYP_TOK_END},
    {"ends",       CYP_TOK_ENDS},
    {"except",     CYP_TOK_EXCEPT},
    {"exists",     CYP_TOK_EXISTS},
    {"explain",    CYP_TOK_EXPLAIN},
    {"false",      CYP_TOK_FALSE},
    {"filter",     CYP_TOK_FILTER},
    {"finish",     CYP_TOK_FINISH},
    {"for",        CYP_TOK_FOR},
    {"foreach",    CYP_TOK_FOREACH},
    {"in",         CYP_TOK_IN},
    {"intersect",  CYP_TOK_INTERSECT},
    {"is",         CYP_TOK_IS},
    {"let",        CYP_TOK_LET},
    {"limit",      CYP_TOK_LIMIT},
    {"load",       CYP_TOK_LOAD},
    {"match",      CYP_TOK_MATCH},
    {"merge",      CYP_TOK_MERGE},
    {"next",       CYP_TOK_NEXT},
    {"not",        CYP_TOK_NOT},
    {"null",       CYP_TOK_NULL_LIT},
    {"offset",     CYP_TOK_SKIP_KW},
    {"on",         CYP_TOK_ON},
    {"optional",   CYP_TOK_OPTIONAL},
    {"or",         CYP_TOK_OR},
    {"order",      CYP_TOK_ORDER},
    {"profile",    CYP_TOK_PROFILE},
    {"remove",     CYP_TOK_REMOVE},
    {"return",     CYP_TOK_RETURN},
    {"set",        CYP_TOK_SET},
    {"shortest",   CYP_TOK_SHORTEST},
    {"show",       CYP_TOK_SHOW},
    {"simple",     CYP_TOK_SIMPLE},
    {"skip",       CYP_TOK_SKIP_KW},
    {"starts",     CYP_TOK_STARTS},
    {"then",       CYP_TOK_THEN},
    {"trail",      CYP_TOK_TRAIL},
    {"true",       CYP_TOK_TRUE},
    {"union",      CYP_TOK_UNION},
    {"unwind",     CYP_TOK_UNWIND},
    {"use",        CYP_TOK_USE},
    {"walk",       CYP_TOK_WALK},
    {"when",       CYP_TOK_WHEN},
    {"where",      CYP_TOK_WHERE},
    {"with",       CYP_TOK_WITH},
    {"xor",        CYP_TOK_XOR},
    {"yield",      CYP_TOK_YIELD},
};

#define NUM_KEYWORDS (sizeof(keywords) / sizeof(keywords[0]))

/* ============================================================================
 * Internal Helpers
 * ============================================================================ */

static inline bool
is_at_end(const CypherLexer *lexer)
{
    return lexer->current >= lexer->source + lexer->source_len;
}

static inline char
peek_char(const CypherLexer *lexer)
{
    if (is_at_end(lexer))
        return '\0';
    return *lexer->current;
}

static inline char
peek_char_ahead(const CypherLexer *lexer, int offset)
{
    if (lexer->current + offset >= lexer->source + lexer->source_len)
        return '\0';
    return *(lexer->current + offset);
}

static inline char
advance_char(CypherLexer *lexer)
{
    char c = *lexer->current;
    lexer->current++;
    if (c == '\n')
    {
        lexer->line++;
        lexer->column = 1;
    }
    else if ((c & 0xC0) != 0x80)
    {
        /* Only increment column for non-continuation UTF-8 bytes */
        lexer->column++;
    }
    return c;
}

static inline bool
is_ident_start(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

static inline bool
is_ident_char(char c)
{
    return is_ident_start(c) || (c >= '0' && c <= '9');
}

static CypherToken
make_token(CypherTokenType type, const char *start, int length,
           int line, int column)
{
    CypherToken tok;
    tok.type = type;
    tok.start = start;
    tok.length = length;
    tok.line = line;
    tok.column = column;
    tok.value.int_val = 0;
    tok.int_overflow = false;
    return tok;
}

static CypherToken
make_error_token(const char *message, int line, int column)
{
    CypherToken tok;
    tok.type = CYP_TOK_ERROR;
    tok.start = message;
    tok.length = strlen(message);
    tok.line = line;
    tok.column = column;
    tok.value.int_val = 0;
    return tok;
}

/* Binary search for keyword */
static CypherTokenType
lookup_keyword(const char *word, int len)
{
    char lower[64];
    int  i;
    int  lo = 0;
    int  hi = NUM_KEYWORDS - 1;

    if (len >= 64)
        return CYP_TOK_IDENT;

    /* Lowercase the word for comparison */
    for (i = 0; i < len; i++)
        lower[i] = (word[i] >= 'A' && word[i] <= 'Z')
                   ? word[i] + ('a' - 'A')
                   : word[i];
    lower[len] = '\0';

    /* Binary search */
    while (lo <= hi)
    {
        int mid = (lo + hi) / 2;
        int cmp = strcmp(lower, keywords[mid].keyword);

        if (cmp < 0)
            hi = mid - 1;
        else if (cmp > 0)
            lo = mid + 1;
        else
            return keywords[mid].type;
    }

    return CYP_TOK_IDENT;
}

/* ============================================================================
 * Skip Whitespace and Comments
 * ============================================================================ */

static void
skip_whitespace_and_comments(CypherLexer *lexer)
{
    for (;;)
    {
        char c;

        if (is_at_end(lexer))
            return;

        c = peek_char(lexer);

        /* Whitespace */
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
        {
            advance_char(lexer);
            continue;
        }

        /* Line comment: // ... */
        if (c == '/' && peek_char_ahead(lexer, 1) == '/')
        {
            advance_char(lexer);
            advance_char(lexer);
            while (!is_at_end(lexer) && peek_char(lexer) != '\n')
                advance_char(lexer);
            continue;
        }

        /* Block comment */
        if (c == '/' && peek_char_ahead(lexer, 1) == '*')
        {
            int start_line = lexer->line;
            int start_col = lexer->column;
            advance_char(lexer);
            advance_char(lexer);
            while (!is_at_end(lexer))
            {
                if (peek_char(lexer) == '*' && peek_char_ahead(lexer, 1) == '/')
                {
                    advance_char(lexer);
                    advance_char(lexer);
                    goto next_ws;
                }
                advance_char(lexer);
            }
            /* Unterminated block comment - just continue, don't error here */
            (void)start_line;
            (void)start_col;
            return;
        }

        return;

next_ws:
        continue;
    }
}

/* ============================================================================
 * Scan Individual Token Types
 * ============================================================================ */

static CypherToken
scan_string(CypherLexer *lexer, char quote)
{
    int         start_line = lexer->line;
    int         start_col = lexer->column;
    const char *start = lexer->current;

    /* Skip opening quote */
    advance_char(lexer);

    while (!is_at_end(lexer))
    {
        char c = peek_char(lexer);

        if (c == '\\')
        {
            /* Escape sequence - skip next char */
            advance_char(lexer);
            if (!is_at_end(lexer))
                advance_char(lexer);
            continue;
        }

        if (c == quote)
        {
            advance_char(lexer);
            /* Token includes quotes */
            return make_token(CYP_TOK_STRING_LIT, start,
                              (int)(lexer->current - start),
                              start_line, start_col);
        }

        advance_char(lexer);
    }

    return make_error_token("Unterminated string literal", start_line, start_col);
}

static CypherToken
scan_number(CypherLexer *lexer)
{
    int         start_line = lexer->line;
    int         start_col = lexer->column;
    const char *start = lexer->current;
    bool        is_float = false;
    int         len;
    CypherToken tok;

    /* Check for hex: 0x... */
    if (peek_char(lexer) == '0' &&
        (peek_char_ahead(lexer, 1) == 'x' || peek_char_ahead(lexer, 1) == 'X'))
    {
        const char *digits_start;
        advance_char(lexer);  /* 0 */
        advance_char(lexer);  /* x */
        digits_start = lexer->current;
        while (!is_at_end(lexer) && isxdigit((unsigned char)peek_char(lexer)))
            advance_char(lexer);

        if (lexer->current == digits_start)
            return make_error_token(
                "SyntaxError: InvalidNumberLiteral — hex literal "
                "requires at least one digit after 0x",
                start_line, start_col);

        tok = make_token(CYP_TOK_INTEGER_LIT, start,
                         (int)(lexer->current - start),
                         start_line, start_col);
        errno = 0;
        tok.value.int_val = strtoll(start, NULL, 16);
        if (errno == ERANGE)
        {
            /* Out of int64 range: emit a float flagged int_overflow, as
             * the decimal case does, so the parser can fold a unary minus
             * back to INT64_MIN and raise IntegerOverflow otherwise. */
            tok = make_token(CYP_TOK_FLOAT_LIT, start,
                             (int)(lexer->current - start),
                             start_line, start_col);
            tok.value.float_val = strtod(start, NULL);
            tok.int_overflow = true;
        }
        return tok;
    }

    /* Check for octal: 0o... */
    if (peek_char(lexer) == '0' &&
        (peek_char_ahead(lexer, 1) == 'o' || peek_char_ahead(lexer, 1) == 'O'))
    {
        const char *digits_start;
        advance_char(lexer);  /* 0 */
        advance_char(lexer);  /* o */
        digits_start = lexer->current;
        while (!is_at_end(lexer) && peek_char(lexer) >= '0' && peek_char(lexer) <= '7')
            advance_char(lexer);

        if (lexer->current == digits_start)
            return make_error_token(
                "SyntaxError: InvalidNumberLiteral — octal literal "
                "requires at least one digit after 0o",
                start_line, start_col);

        tok = make_token(CYP_TOK_INTEGER_LIT, start,
                         (int)(lexer->current - start),
                         start_line, start_col);
        errno = 0;
        tok.value.int_val = strtoll(start + 2, NULL, 8);  /* skip "0o" prefix */
        if (errno == ERANGE)
        {
            /* Out of int64 range: a flagged float, as for hexadecimal. */
            tok = make_token(CYP_TOK_FLOAT_LIT, start,
                             (int)(lexer->current - start),
                             start_line, start_col);
            /* strtod can't parse "0o..." — convert to decimal first. */
            tok.value.float_val = (double) strtoull(start + 2, NULL, 8);
            tok.int_overflow = true;
        }
        return tok;
    }

    /* Check for binary: 0b... */
    if (peek_char(lexer) == '0' &&
        (peek_char_ahead(lexer, 1) == 'b' || peek_char_ahead(lexer, 1) == 'B'))
    {
        const char *digits_start;
        advance_char(lexer);  /* 0 */
        advance_char(lexer);  /* b */
        digits_start = lexer->current;
        while (!is_at_end(lexer) && (peek_char(lexer) == '0' || peek_char(lexer) == '1'))
            advance_char(lexer);

        if (lexer->current == digits_start)
            return make_error_token(
                "SyntaxError: InvalidNumberLiteral — binary literal "
                "requires at least one digit after 0b",
                start_line, start_col);

        tok = make_token(CYP_TOK_INTEGER_LIT, start,
                         (int)(lexer->current - start),
                         start_line, start_col);
        errno = 0;
        tok.value.int_val = strtoll(start + 2, NULL, 2);  /* skip "0b" prefix */
        if (errno == ERANGE)
        {
            tok = make_token(CYP_TOK_FLOAT_LIT, start,
                             (int)(lexer->current - start),
                             start_line, start_col);
            tok.value.float_val = (double) strtoull(start + 2, NULL, 2);
            tok.int_overflow = true;
        }
        return tok;
    }

    /* Scan integer part */
    while (!is_at_end(lexer) && isdigit((unsigned char)peek_char(lexer)))
        advance_char(lexer);

    /* Decimal point? Must be followed by digit to be float (not ".." range) */
    if (!is_at_end(lexer) && peek_char(lexer) == '.' &&
        peek_char_ahead(lexer, 1) != '.')
    {
        if (isdigit((unsigned char)peek_char_ahead(lexer, 1)))
        {
            is_float = true;
            advance_char(lexer);  /* consume '.' */
            while (!is_at_end(lexer) && isdigit((unsigned char)peek_char(lexer)))
                advance_char(lexer);
        }
    }

    /* Exponent? */
    if (!is_at_end(lexer) &&
        (peek_char(lexer) == 'e' || peek_char(lexer) == 'E'))
    {
        is_float = true;
        advance_char(lexer);  /* consume 'e' */
        if (!is_at_end(lexer) &&
            (peek_char(lexer) == '+' || peek_char(lexer) == '-'))
            advance_char(lexer);
        while (!is_at_end(lexer) && isdigit((unsigned char)peek_char(lexer)))
            advance_char(lexer);
    }

    len = (int)(lexer->current - start);

    if (is_float)
    {
        double val;
        tok = make_token(CYP_TOK_FLOAT_LIT, start, len,
                         start_line, start_col);
        errno = 0;
        val = strtod(start, NULL);
        /* Cypher spec: float literal whose magnitude overflows IEEE
         * 754 double is SyntaxError FloatingPointOverflow.  ERANGE
         * with infinite magnitude indicates overflow; underflow to 0
         * also reports ERANGE but the value is finite. */
        if (errno == ERANGE && (val == HUGE_VAL || val == -HUGE_VAL))
            return make_error_token(
                "SyntaxError: FloatingPointOverflow — float literal "
                "out of range",
                start_line, start_col);
        tok.value.float_val = val;
        return tok;
    }
    else
    {
        tok = make_token(CYP_TOK_INTEGER_LIT, start, len,
                         start_line, start_col);
        errno = 0;
        tok.value.int_val = strtoll(start, NULL, 10);
        if (errno == ERANGE)
        {
            /* Overflow for int64.  An unsigned literal that exceeds
             * INT64_MAX — Cypher spec wants SyntaxError IntegerOverflow.
             * For the special case INT64_MIN (-9223372036854775808),
             * the lexer can't tell ahead of time that a unary minus
             * follows; it emits a sentinel float and lets the parser's
             * fold turn it back into an int.  Any other overflow
             * survives as a float and the parser/analyzer rejects it
             * with IntegerOverflow.  Stash a flag on the float token
             * so the parser knows it came from an out-of-range int
             * literal. */
            tok = make_token(CYP_TOK_FLOAT_LIT, start, len,
                             start_line, start_col);
            tok.value.float_val = strtod(start, NULL);
            tok.int_overflow = true;
        }
        return tok;
    }
}

static CypherToken
scan_identifier_or_keyword(CypherLexer *lexer)
{
    int             start_line = lexer->line;
    int             start_col = lexer->column;
    const char     *start = lexer->current;
    int             len;
    CypherTokenType type;

    while (!is_at_end(lexer) && is_ident_char(peek_char(lexer)))
        advance_char(lexer);

    len = (int)(lexer->current - start);
    type = lookup_keyword(start, len);

    return make_token(type, start, len, start_line, start_col);
}

static CypherToken
scan_backtick_identifier(CypherLexer *lexer)
{
    int         start_line = lexer->line;
    int         start_col = lexer->column;
    const char *start = lexer->current;

    advance_char(lexer);  /* skip opening backtick */

    /* A doubled backtick inside the name is one backtick of the name, as
     * in Cypher (`a``b` names a`b); ident_value unescapes it. */
    while (!is_at_end(lexer))
    {
        if (peek_char(lexer) == '`')
        {
            if (peek_char_ahead(lexer, 1) != '`')
                break;
            advance_char(lexer);
            advance_char(lexer);
            continue;
        }
        if (peek_char(lexer) == '\\' && peek_char_ahead(lexer, 1) == '`')
        {
            advance_char(lexer);
            advance_char(lexer);
            continue;
        }
        advance_char(lexer);
    }

    if (is_at_end(lexer))
        return make_error_token("Unterminated backtick identifier",
                                start_line, start_col);

    advance_char(lexer);  /* skip closing backtick */
    return make_token(CYP_TOK_IDENT, start, (int)(lexer->current - start),
                      start_line, start_col);
}

static CypherToken
scan_parameter(CypherLexer *lexer)
{
    int         start_line = lexer->line;
    int         start_col = lexer->column;
    const char *start = lexer->current;

    advance_char(lexer);  /* skip '$' */

    if (is_at_end(lexer) ||
        (!is_ident_start(peek_char(lexer)) &&
         !(peek_char(lexer) >= '0' && peek_char(lexer) <= '9')))
        return make_error_token("Expected parameter name after '$'",
                                start_line, start_col);

    while (!is_at_end(lexer) && is_ident_char(peek_char(lexer)))
        advance_char(lexer);

    return make_token(CYP_TOK_PARAM, start, (int)(lexer->current - start),
                      start_line, start_col);
}

/* ============================================================================
 * Main Lexer Functions
 * ============================================================================ */

void
cypher_lexer_init(CypherLexer *lexer, const char *query, int query_len,
                  MemoryContext ctx)
{
    lexer->source = query;
    lexer->source_len = query_len;
    lexer->current = query;
    lexer->line = 1;
    lexer->column = 1;
    lexer->ctx = ctx;
    lexer->has_peeked = false;
}

CypherToken
cypher_lexer_next(CypherLexer *lexer)
{
    CypherToken tok;
    int         start_line;
    int         start_col;
    const char *start;
    char        c;

    /* Return peeked token if available */
    if (lexer->has_peeked)
    {
        lexer->has_peeked = false;
        return lexer->peeked;
    }

    /* Every token the parser reads is scanned here, a token read again
     * after the parser backtracks included, so this is where a long parse
     * answers a cancel or statement_timeout.  The fuzz build counts these
     * calls instead, and fails an input whose parse reads more tokens
     * than a bound linear in its length (fuzz/pg_stubs.h). */
    CHECK_FOR_INTERRUPTS();

    skip_whitespace_and_comments(lexer);

    if (is_at_end(lexer))
        return make_token(CYP_TOK_EOF, lexer->current, 0,
                          lexer->line, lexer->column);

    start_line = lexer->line;
    start_col = lexer->column;
    start = lexer->current;
    c = peek_char(lexer);

    /* String literals */
    if (c == '\'' || c == '"')
        return scan_string(lexer, c);

    /* Numbers */
    if (isdigit((unsigned char)c))
        return scan_number(lexer);

    /* Identifiers and keywords */
    if (is_ident_start(c))
        return scan_identifier_or_keyword(lexer);

    /* Backtick-quoted identifiers */
    if (c == '`')
        return scan_backtick_identifier(lexer);

    /* Parameters */
    if (c == '$')
        return scan_parameter(lexer);

    /* Single/multi-character operators and punctuation */
    advance_char(lexer);

    switch (c)
    {
        case '(':
            return make_token(CYP_TOK_LPAREN, start, 1, start_line, start_col);
        case ')':
            return make_token(CYP_TOK_RPAREN, start, 1, start_line, start_col);
        case '[':
            return make_token(CYP_TOK_LBRACKET, start, 1, start_line, start_col);
        case ']':
            return make_token(CYP_TOK_RBRACKET, start, 1, start_line, start_col);
        case '{':
            return make_token(CYP_TOK_LBRACE, start, 1, start_line, start_col);
        case '}':
            return make_token(CYP_TOK_RBRACE, start, 1, start_line, start_col);
        case ',':
            return make_token(CYP_TOK_COMMA, start, 1, start_line, start_col);
        case ';':
            return make_token(CYP_TOK_SEMICOLON, start, 1, start_line, start_col);
        case ':':
            if (*lexer->current == ':')
            {
                lexer->current++;
                lexer->column++;
                return make_token(CYP_TOK_DOUBLECOLON, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_COLON, start, 1, start_line, start_col);
        case '|':
            if (*lexer->current == '|')
            {
                lexer->current++;
                lexer->column++;
                return make_token(CYP_TOK_PIPE_PIPE, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_PIPE, start, 1, start_line, start_col);
        case '&':
            return make_token(CYP_TOK_AMP, start, 1, start_line, start_col);
        case '?':
            return make_token(CYP_TOK_QUESTION, start, 1, start_line, start_col);
        case '+':
            if (*lexer->current == '=')
            {
                lexer->current++;
                lexer->column++;
                return make_token(CYP_TOK_PLUS_EQ, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_PLUS, start, 1, start_line, start_col);
        case '*':
            return make_token(CYP_TOK_STAR, start, 1, start_line, start_col);
        case '/':
            return make_token(CYP_TOK_SLASH, start, 1, start_line, start_col);
        case '%':
            return make_token(CYP_TOK_PERCENT, start, 1, start_line, start_col);
        case '^':
            return make_token(CYP_TOK_CARET, start, 1, start_line, start_col);

        case '.':
            if (!is_at_end(lexer) && peek_char(lexer) == '.')
            {
                advance_char(lexer);
                /* Check for ... (spread operator) */
                if (!is_at_end(lexer) && peek_char(lexer) == '.')
                {
                    advance_char(lexer);
                    return make_token(CYP_TOK_DOTDOTDOT, start, 3, start_line, start_col);
                }
                return make_token(CYP_TOK_DOTDOT, start, 2, start_line, start_col);
            }
            /* Check if this starts a float like .5 */
            if (!is_at_end(lexer) && isdigit((unsigned char)peek_char(lexer)))
            {
                /* Back up and scan as number */
                lexer->current = start;
                lexer->column = start_col;
                return scan_number(lexer);
            }
            return make_token(CYP_TOK_DOT, start, 1, start_line, start_col);

        case '-':
            /* Check for -> arrow */
            if (!is_at_end(lexer) && peek_char(lexer) == '>')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_ARROW_RIGHT, start, 2, start_line, start_col);
            }
            /* Could be negative number start, but in Cypher that's handled
             * by the parser as unary minus. So just return DASH/MINUS. */
            return make_token(CYP_TOK_DASH, start, 1, start_line, start_col);

        case '<':
            /* Check for <- arrow */
            if (!is_at_end(lexer) && peek_char(lexer) == '-')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_ARROW_LEFT, start, 2, start_line, start_col);
            }
            /* Check for <> (not equal) */
            if (!is_at_end(lexer) && peek_char(lexer) == '>')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_NEQ, start, 2, start_line, start_col);
            }
            /* Check for <= */
            if (!is_at_end(lexer) && peek_char(lexer) == '=')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_LTE, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_LT, start, 1, start_line, start_col);

        case '>':
            if (!is_at_end(lexer) && peek_char(lexer) == '=')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_GTE, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_GT, start, 1, start_line, start_col);

        case '=':
            if (!is_at_end(lexer) && peek_char(lexer) == '~')
            {
                advance_char(lexer);
                return make_token(CYP_TOK_REGEX_MATCH, start, 2, start_line, start_col);
            }
            return make_token(CYP_TOK_EQ, start, 1, start_line, start_col);

        case '!':
            /* GQL (the ISO Graph Query Language) label negation: !Label */
            return make_token(CYP_TOK_EXCL, start, 1, start_line, start_col);

        default:
            break;
    }

    /* Unknown character — skip full UTF-8 codepoint if multibyte */
    if ((c & 0x80) != 0)
    {
        /* Consume remaining continuation bytes of this codepoint */
        while (!is_at_end(lexer) && (peek_char(lexer) & 0xC0) == 0x80)
            advance_char(lexer);
    }
    tok = make_error_token("Unexpected character", start_line, start_col);
    tok.start = start;
    tok.length = (int)(lexer->current - start);
    return tok;
}

CypherToken
cypher_lexer_peek(CypherLexer *lexer)
{
    if (!lexer->has_peeked)
    {
        lexer->peeked = cypher_lexer_next(lexer);
        lexer->has_peeked = true;
    }
    return lexer->peeked;
}

/* ============================================================================
 * Token Type Names (for debugging and test output)
 * ============================================================================ */

const char *
cypher_token_type_name(CypherTokenType type)
{
    switch (type)
    {
        case CYP_TOK_INTEGER_LIT:   return "INTEGER";
        case CYP_TOK_FLOAT_LIT:    return "FLOAT";
        case CYP_TOK_STRING_LIT:   return "STRING";
        case CYP_TOK_TRUE:         return "TRUE";
        case CYP_TOK_FALSE:        return "FALSE";
        case CYP_TOK_NULL_LIT:     return "NULL";
        case CYP_TOK_IDENT:        return "IDENT";
        case CYP_TOK_PARAM:        return "PARAM";
        case CYP_TOK_MATCH:        return "MATCH";
        case CYP_TOK_OPTIONAL:     return "OPTIONAL";
        case CYP_TOK_WHERE:        return "WHERE";
        case CYP_TOK_RETURN:       return "RETURN";
        case CYP_TOK_WITH:         return "WITH";
        case CYP_TOK_CREATE:       return "CREATE";
        case CYP_TOK_MERGE:        return "MERGE";
        case CYP_TOK_DELETE:       return "DELETE";
        case CYP_TOK_DETACH:       return "DETACH";
        case CYP_TOK_SET:          return "SET";
        case CYP_TOK_REMOVE:       return "REMOVE";
        case CYP_TOK_UNWIND:       return "UNWIND";
        case CYP_TOK_LOAD:         return "LOAD";
        case CYP_TOK_UNION:        return "UNION";
        case CYP_TOK_EXCEPT:       return "EXCEPT";
        case CYP_TOK_INTERSECT:    return "INTERSECT";
        case CYP_TOK_NEXT:         return "NEXT";
        case CYP_TOK_CALL:         return "CALL";
        case CYP_TOK_YIELD:        return "YIELD";
        case CYP_TOK_ORDER:        return "ORDER";
        case CYP_TOK_BY:           return "BY";
        case CYP_TOK_SKIP_KW:      return "SKIP";
        case CYP_TOK_LIMIT:        return "LIMIT";
        case CYP_TOK_ASC:          return "ASC";
        case CYP_TOK_ASCENDING:    return "ASCENDING";
        case CYP_TOK_DESC:         return "DESC";
        case CYP_TOK_DESCENDING:   return "DESCENDING";
        case CYP_TOK_DISTINCT:     return "DISTINCT";
        case CYP_TOK_AS:           return "AS";
        case CYP_TOK_ON:           return "ON";
        case CYP_TOK_ALL:          return "ALL";
        case CYP_TOK_AND:          return "AND";
        case CYP_TOK_OR:           return "OR";
        case CYP_TOK_NOT:          return "NOT";
        case CYP_TOK_XOR:          return "XOR";
        case CYP_TOK_IN:           return "IN";
        case CYP_TOK_IS:           return "IS";
        case CYP_TOK_STARTS:       return "STARTS";
        case CYP_TOK_ENDS:         return "ENDS";
        case CYP_TOK_CONTAINS:     return "CONTAINS";
        case CYP_TOK_CASE:         return "CASE";
        case CYP_TOK_WHEN:         return "WHEN";
        case CYP_TOK_THEN:         return "THEN";
        case CYP_TOK_ELSE:         return "ELSE";
        case CYP_TOK_END:          return "END";
        case CYP_TOK_EXISTS:       return "EXISTS";
        case CYP_TOK_COUNT:        return "COUNT";
        case CYP_TOK_EXPLAIN:      return "EXPLAIN";
        case CYP_TOK_PROFILE:      return "PROFILE";
        case CYP_TOK_DROP:         return "DROP";
        case CYP_TOK_SHOW:         return "SHOW";
        case CYP_TOK_EQ:           return "EQ";
        case CYP_TOK_NEQ:          return "NEQ";
        case CYP_TOK_LT:           return "LT";
        case CYP_TOK_GT:           return "GT";
        case CYP_TOK_LTE:          return "LTE";
        case CYP_TOK_GTE:          return "GTE";
        case CYP_TOK_REGEX_MATCH:  return "REGEX_MATCH";
        case CYP_TOK_PLUS:         return "PLUS";
        case CYP_TOK_PLUS_EQ:      return "PLUS_EQ";
        case CYP_TOK_MINUS:        return "MINUS";
        case CYP_TOK_STAR:         return "STAR";
        case CYP_TOK_SLASH:        return "SLASH";
        case CYP_TOK_PERCENT:      return "PERCENT";
        case CYP_TOK_CARET:        return "CARET";
        case CYP_TOK_DOT:          return "DOT";
        case CYP_TOK_DOTDOT:       return "DOTDOT";
        case CYP_TOK_DOTDOTDOT:    return "DOTDOTDOT";
        case CYP_TOK_COMMA:        return "COMMA";
        case CYP_TOK_COLON:        return "COLON";
        case CYP_TOK_SEMICOLON:    return "SEMICOLON";
        case CYP_TOK_PIPE:         return "PIPE";
        case CYP_TOK_PIPE_PIPE:    return "PIPE_PIPE";
        case CYP_TOK_AMP:          return "AMP";
        case CYP_TOK_QUESTION:     return "QUESTION";
        case CYP_TOK_LPAREN:       return "LPAREN";
        case CYP_TOK_RPAREN:       return "RPAREN";
        case CYP_TOK_LBRACKET:     return "LBRACKET";
        case CYP_TOK_RBRACKET:     return "RBRACKET";
        case CYP_TOK_LBRACE:       return "LBRACE";
        case CYP_TOK_RBRACE:       return "RBRACE";
        case CYP_TOK_DASH:         return "DASH";
        case CYP_TOK_ARROW_RIGHT:  return "ARROW_RIGHT";
        case CYP_TOK_ARROW_LEFT:   return "ARROW_LEFT";
        case CYP_TOK_FOREACH:      return "FOREACH";
        case CYP_TOK_USE:          return "USE";
        case CYP_TOK_LET:          return "LET";
        case CYP_TOK_FILTER:       return "FILTER";
        case CYP_TOK_FINISH:       return "FINISH";
        case CYP_TOK_FOR:          return "FOR";
        case CYP_TOK_TRAIL:        return "TRAIL";
        case CYP_TOK_WALK:         return "WALK";
        case CYP_TOK_ACYCLIC:      return "ACYCLIC";
        case CYP_TOK_SIMPLE:       return "SIMPLE";
        case CYP_TOK_SHORTEST:     return "SHORTEST";
        case CYP_TOK_ANY:          return "ANY";
        case CYP_TOK_EXCL:         return "EXCL";
        case CYP_TOK_DOUBLECOLON:  return "DOUBLECOLON";
        case CYP_TOK_EOF:          return "EOF";
        case CYP_TOK_ERROR:        return "ERROR";
    }
    return "UNKNOWN";
}

/* ============================================================================
 * PostgreSQL SQL-callable function: pdb_cypher_lex
 *
 * Returns TABLE(token_type TEXT, token_value TEXT, line INT, col INT)
 * for debugging and testing the lexer.
 * ============================================================================ */

#ifndef FUZZ_BUILD
PG_FUNCTION_INFO_V1(pdb_cypher_lex);

Datum
pdb_cypher_lex(PG_FUNCTION_ARGS)
{
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc       tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext   per_query_ctx;
    MemoryContext   oldcontext;
    text           *query_text;
    char           *query;
    int             query_len;
    CypherLexer     lexer;

    /* Check caller context */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("materialize mode required, but it is not allowed in this context")));

    /* Get query string */
    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    /* Setup result tuplestore */
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(4);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "token_type", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "token_value", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "line", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "col", INT4OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    /* Initialize lexer */
    cypher_lexer_init(&lexer, query, query_len, CurrentMemoryContext);

    /* Tokenize and add to result */
    for (;;)
    {
        CypherToken tok = cypher_lexer_next(&lexer);
        Datum       values[4];
        bool        nulls[4] = {false, false, false, false};

        values[0] = CStringGetTextDatum(cypher_token_type_name(tok.type));

        /* Extract token value text */
        if (tok.length > 0 && tok.start != NULL)
        {
            char *val = palloc(tok.length + 1);
            memcpy(val, tok.start, tok.length);
            val[tok.length] = '\0';
            values[1] = CStringGetTextDatum(val);
            pfree(val);
        }
        else
        {
            values[1] = CStringGetTextDatum("");
        }

        values[2] = Int32GetDatum(tok.line);
        values[3] = Int32GetDatum(tok.column);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);

        if (tok.type == CYP_TOK_EOF || tok.type == CYP_TOK_ERROR)
            break;
    }

    PDB_TUPLESTORE_DONESTORING(tupstore);

    pfree(query);

    PG_RETURN_VOID();
}
#endif /* !FUZZ_BUILD */
