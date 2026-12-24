/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_parser.c - Recursive descent parser for openCypher queries
 *
 * Produces an AST from a token stream.  An outline of the grammar (the
 * parse_* functions below hold the rest: CALL, FOREACH, LOAD, the GQL
 * (ISO Graph Query Language) forms, schema and administration commands):
 *   query -> single_query (set_op single_query)*
 *   set_op -> (UNION | EXCEPT | INTERSECT) [ALL] | NEXT
 *   single_query -> clause+
 *   clause -> match | return | with | create | merge | delete | set | remove | unwind
 *   match -> [OPTIONAL] MATCH pattern [WHERE expr]
 *   pattern -> pattern_path (',' pattern_path)*
 *   pattern_path -> node_pattern (rel_pattern node_pattern)*
 *   node_pattern -> '(' [ident] [':' ident]* [map] ')'
 *   rel_pattern -> left_arrow? '-' '[' [ident] [':' ident] ['*' [int] ['..' int]] ']' '-' right_arrow?
 *   expr -> or_expr
 *   or_expr -> xor_expr (OR xor_expr)*
 *   xor_expr -> and_expr (XOR and_expr)*
 *   and_expr -> not_expr (AND not_expr)*
 *   not_expr -> NOT? comparison
 *   comparison -> addition ((= | <> | < | > | <= | >= | =~) addition)?
 *              | addition IN addition
 *              | addition IS [NOT] NULL
 *              | addition STARTS WITH addition
 *              | addition ENDS WITH addition
 *              | addition CONTAINS addition
 *   addition -> multiplication ((+ | -) multiplication)*
 *   multiplication -> power ((* | / | %) power)*
 *   power -> unary (^ unary)*
 *   unary -> (+ | - | NOT) unary | postfix
 *   postfix -> primary (. ident | '[' expr ']')*
 *   primary -> literal | ident | param | func_call | '(' expr ')' | list | map | case | exists
 */

#include "postgres.h"
#include "utils/hsearch.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "lib/stringinfo.h"

#include "cypher_token.h"
#include "cypher_ast.h"
#include "pdb_error_codes.h"
#include "plexaridb.h"      /* PDB_TUPLESTORE_DONESTORING */

#include <string.h>
#include <limits.h>

/* ============================================================================
 * Parser State
 * ============================================================================ */

typedef struct CypherParser
{
    CypherLexer     lexer;
    MemoryContext   ctx;
    char           *error_msg;
    bool            had_error;
    /* Nesting depth of `CALL { ... }` subqueries (and similar recursive
     * clause-introducing constructs).  Capped at CYP_MAX_CLAUSE_DEPTH so
     * a statement nesting `CALL { CALL { CALL { ... }}}` thousands deep
     * cannot exhaust the stack and crash the backend. */
    int             clause_depth;
    /* Clauses parsed so far at the statement's top level (clause_depth 0),
     * across its UNION parts: an administration command must be the only
     * one (parse_clause). */
    int             top_clauses;
    /* The first of them is a USE, which may precede a command. */
    bool            top_use;
    /* A path selector may follow `p =` here: set by parse_match for its
     * own pattern's paths, cleared for any pattern nested inside one. */
    bool            allow_path_selector;
    /* Names given so far to anonymous quantified relationships whose
     * inline WHERE reads each relationship (hoist_pattern_wheres). */
    int             walk_names;
    /* The CASE word that a simple CASE's subject reads as a variable
     * (CASE case WHEN ...), by its place in the source; NULL for none. */
    const char     *case_name_at;
    /* Each such subject's reading once decided, by its place in the
     * source: the decision rests on the tokens after it alone, so a
     * reparse of an enclosing CASE reuses it rather than trying both
     * readings again (a chain of CASE words would cost 2^n). */
    HTAB           *case_memo;      /* CaseMemoEntry by source place */
    /* Each parenthesis that opens a primary expression, by its place in
     * the source: whether it reads as a pattern predicate, (a)-->(b), or
     * as a parenthesized expression.  The parser tries the pattern first
     * and on failure reads the same tokens again as an expression, so
     * each parenthesis nested inside such a trial was tried both ways
     * once per enclosing trial: nested parentheses and maps cost 9^d.
     * The decision rests on the tokens after the parenthesis alone, so a
     * second reading reuses it. */
    HTAB           *paren_memo;     /* CaseMemoEntry by source place;
                                     * as_name: read as an expression */
    /* SHOW ... YIELD / WHERE rewritten as a procedure CALL (parse_show_query):
     * the WITH that follows the CALL, still to be appended; the columns a
     * RETURN names when the statement has none; whether the statement is
     * such a SHOW, which only a RETURN may follow. */
    CypherAstNode  *show_pending;
    char          **show_return;
    int             show_return_count;
    bool            show_query;
} CypherParser;

typedef struct CaseMemoEntry
{
    const char     *at;             /* hash key: the word's place */
    bool            as_name;
} CaseMemoEntry;

#define CYP_MAX_CLAUSE_DEPTH 64

/* ============================================================================
 * Forward Declarations
 * ============================================================================ */

static CypherAstNode *parse_query(CypherParser *p);
static CypherAstNode *parse_query_from(CypherParser *p, CypherAstList *first,
                                       const CypherToken *at);
static CypherAstNode *parse_single_query(CypherParser *p, CypherAstList *first,
                                         const CypherToken *at);
static CypherAstNode *parse_clause(CypherParser *p);
static CypherAstNode *parse_clause_inner(CypherParser *p);
static CypherAstNode *parse_match(CypherParser *p, bool optional);
static CypherAstNode *parse_return(CypherParser *p);
static CypherAstNode *parse_finish(CypherParser *p);
static CypherAstNode *parse_when_else(CypherParser *p);
static CypherAstNode *parse_with(CypherParser *p);
static CypherAstNode *show_return_clause(CypherParser *p);
static CypherAstNode *parse_let(CypherParser *p);
static CypherAstNode *parse_create(CypherParser *p);
static CypherAstNode *parse_merge(CypherParser *p);
static CypherAstNode *parse_delete(CypherParser *p, bool detach);
static CypherAstNode *parse_set(CypherParser *p);
static CypherAstNode *parse_remove(CypherParser *p);
static CypherAstNode *parse_unwind(CypherParser *p);
static CypherAstNode *parse_load_csv(CypherParser *p);
static CypherAstNode *parse_load_jsonl(CypherParser *p);
static CypherAstNode *parse_call(CypherParser *p);
static CypherAstNode *parse_pattern(CypherParser *p);
static CypherAstNode *parse_pattern_path(CypherParser *p);
static CypherAstNode *parse_node_pattern(CypherParser *p);
static CypherAstNode *parse_rel_pattern(CypherParser *p);
static bool parse_path_selector(CypherParser *p, CypherShortestMode *mode,
                                int *k);
static bool parse_rel_quantifier(CypherParser *p, CypherAstRelPattern *rp);
static CypherAstNode *parse_quantified_path_pattern(CypherParser *p);
static void hoist_pattern_wheres(CypherParser *p, CypherAstNode *pattern,
                                 CypherAstNode **where,
                                 CypherAstNode **hoisted_out);
static CypherAstNode *pattern_match_query(CypherAstNode *pattern,
                                          CypherAstNode *where,
                                          CypherAstNode *ret,
                                          CypherToken tok);
static CypherAstNode *make_return_true(CypherToken tok);
static CypherAstNode *make_return_expr(CypherAstNode *expr, const char *alias,
                                       CypherToken tok);
static void parse_return_body(CypherParser *p, CypherAstReturn *ret);
static CypherAstNode *parse_return_item(CypherParser *p);
static CypherAstNode *parse_sort_item(CypherParser *p);
static CypherAstNode *parse_expr(CypherParser *p);
static CypherAstNode *parse_or_expr(CypherParser *p);
static CypherAstNode *parse_xor_expr(CypherParser *p);
static CypherAstNode *parse_and_expr(CypherParser *p);
static CypherAstNode *parse_not_expr(CypherParser *p);
static CypherAstNode *parse_not_expr_depth(CypherParser *p, int depth);
static CypherAstNode *parse_comparison(CypherParser *p);
static CypherAstNode *parse_postfix_predicates(CypherParser *p,
                                                CypherAstNode *operand);
static CypherAstNode *parse_addition(CypherParser *p);
static CypherAstNode *parse_multiplication(CypherParser *p);
static CypherAstNode *parse_power(CypherParser *p);
static CypherAstNode *parse_unary(CypherParser *p);
static CypherAstNode *parse_unary_depth(CypherParser *p, int depth);
static CypherAstNode *parse_postfix(CypherParser *p);
static CypherAstNode *parse_primary(CypherParser *p);
static CypherAstNode *parse_map_literal(CypherParser *p);
static CypherAstNode *parse_list_literal(CypherParser *p);
static CypherAstNode *parse_case_expr(CypherParser *p);
static CypherAstNode *parse_exists_or_scalar(CypherParser *p);
static void parse_memo_note(CypherParser *p, HTAB **memo, const char *name,
                            const char *at, bool as_name);
static bool parse_subquery_body(CypherParser *p, CypherAstExistsSubquery *sub,
                                CypherToken tok, bool is_count);
static bool check_collect_body(CypherParser *p, CypherAstNode *query);
static CypherAstNode *parse_quantified_expr(CypherParser *p,
                                             const char *quantifier,
                                             CypherToken start_tok);
static CypherAstNode *parse_map_projection(CypherParser *p,
                                            CypherAstNode *source,
                                            CypherToken start_tok);
static CypherAstNode *parse_reduce_expr(CypherParser *p, CypherToken start_tok);
static CypherAstNode *parse_allreduce_expr(CypherParser *p, CypherToken start_tok);
static CypherAstNode *parse_foreach(CypherParser *p);
static CypherAstNode *parse_create_constraint(CypherParser *p);
static CypherAstNode *parse_drop_constraint(CypherParser *p);
static CypherAstNode *parse_create_procedure(CypherParser *p);
static CypherAstNode *parse_drop_procedure(CypherParser *p);
static char *parse_proc_signature_type(CypherParser *p);
static bool parse_proc_signature_list(CypherParser *p,
                                      char ***names_out,
                                      char ***types_out,
                                      bool **nullable_out,
                                      int *count_out,
                                      bool yield_section);
static CypherAstNode *parse_show_constraints(CypherParser *p, CypherToken tok);
static CypherAstNode *parse_show_transactions(CypherParser *p, CypherToken tok);
static CypherAstNode *parse_terminate_transactions(CypherParser *p);
static CypherAstNode *parse_show(CypherParser *p);
static CypherAstNode *parse_create_index(CypherParser *p);
static CypherAstNode *parse_drop_index(CypherParser *p);
static CypherAstNode *parse_show_indexes(CypherParser *p, CypherToken tok);
static void parse_show_optional_yield(CypherParser *p);
static bool parser_match_if_exists(CypherParser *p);
static bool parser_match_if_not_exists(CypherParser *p);

/* ============================================================================
 * Parser Utilities
 * ============================================================================ */

static CypherToken
parser_peek(CypherParser *p)
{
    return cypher_lexer_peek(&p->lexer);
}

static CypherToken
parser_next(CypherParser *p)
{
    return cypher_lexer_next(&p->lexer);
}

static bool
parser_check(CypherParser *p, CypherTokenType type)
{
    return parser_peek(p).type == type;
}

static bool
parser_match(CypherParser *p, CypherTokenType type)
{
    if (parser_peek(p).type == type)
    {
        parser_next(p);
        return true;
    }
    return false;
}

static CypherToken
parser_expect(CypherParser *p, CypherTokenType type)
{
    CypherToken tok = parser_peek(p);

    if (tok.type == type)
        return parser_next(p);

    if (!p->had_error)
    {
        p->had_error = true;
        p->error_msg = psprintf("Expected %s but found %s at line %d, column %d",
                                cypher_token_type_name(type),
                                cypher_token_type_name(tok.type),
                                tok.line, tok.column);
    }

    return tok;
}

/*
 * Build a rich error message with source context and caret indicator.
 *
 * Example output:
 *   Expected clause keyword at line 1, column 15
 *   MATCH (n) RTRN n
 *                 ^
 */
static void
parser_error(CypherParser *p, const char *msg)
{
    CypherToken     tok;
    const char     *src;
    int             src_len;
    const char     *line_start;
    const char     *line_end;
    int             line_len;
    int             caret_col;
    StringInfoData  buf;

    if (p->had_error)
        return;

    tok = parser_peek(p);
    p->had_error = true;

    src = p->lexer.source;
    src_len = p->lexer.source_len;

    /* Find the start of the error line */
    {
        int cur_line = 1;
        const char *s = src;
        line_start = src;
        while (s < src + src_len && cur_line < tok.line)
        {
            if (*s == '\n')
            {
                cur_line++;
                line_start = s + 1;
            }
            s++;
        }
    }

    /* Find end of the error line */
    line_end = line_start;
    while (line_end < src + src_len && *line_end != '\n' && *line_end != '\r')
        line_end++;
    line_len = (int)(line_end - line_start);

    /* Cap displayed line at 120 chars for readability */
    if (line_len > 120)
        line_len = 120;

    /* Caret position (0-based) */
    caret_col = tok.column - 1;
    if (caret_col < 0) caret_col = 0;
    if (caret_col > line_len) caret_col = line_len;

    initStringInfo(&buf);
    appendStringInfo(&buf, "%s at line %d, column %d\n",
                     msg, tok.line, tok.column);
    appendBinaryStringInfo(&buf, line_start, line_len);
    appendStringInfoChar(&buf, '\n');

    /* Caret line */
    for (int i = 0; i < caret_col; i++)
        appendStringInfoChar(&buf, ' ');
    appendStringInfoChar(&buf, '^');

    p->error_msg = buf.data;
}

/* Extract a string from a token into palloc'd memory */
static char *
token_to_string(CypherToken tok)
{
    char *s = palloc(tok.length + 1);
    memcpy(s, tok.start, tok.length);
    s[tok.length] = '\0';
    return s;
}

/*
 * Decode a \uNNNN or \UNNNNNNNN Unicode escape to UTF-8.
 * Returns the number of bytes consumed from src (after the 'u'/'U'),
 * or -1 on error.  Writes UTF-8 bytes into *out and advances *out_pos.
 */
static int
decode_unicode_escape(const char *src, int remaining, char *out, int *out_pos)
{
    int hex_digits;
    uint32 codepoint = 0;
    int k;
    int j = *out_pos;

    /* Determine 4-digit (\u) vs 8-digit (\U) */
    hex_digits = (src[-1] == 'U') ? 8 : 4;

    if (remaining < hex_digits)
        return -1;

    for (k = 0; k < hex_digits; k++)
    {
        char h = src[k];
        uint32 nibble;
        if (h >= '0' && h <= '9')      nibble = h - '0';
        else if (h >= 'a' && h <= 'f') nibble = 10 + h - 'a';
        else if (h >= 'A' && h <= 'F') nibble = 10 + h - 'A';
        else return -1;
        codepoint = (codepoint << 4) | nibble;
    }

    /* Reject null bytes — PostgreSQL text cannot store them */
    if (codepoint == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_TEXT_REPRESENTATION),
                 errmsg("null character (\\u0000) not allowed in Cypher string"),
                 PDB_ERRDETAIL(PDB_ERR_PARSE_NULL_BYTE)));

    /* Reject invalid codepoints */
    if (codepoint > 0x10FFFF)
        return -1;

    /* Encode as UTF-8 */
    if (codepoint < 0x80)
    {
        out[j++] = (char) codepoint;
    }
    else if (codepoint < 0x800)
    {
        out[j++] = (char) (0xC0 | (codepoint >> 6));
        out[j++] = (char) (0x80 | (codepoint & 0x3F));
    }
    else if (codepoint < 0x10000)
    {
        out[j++] = (char) (0xE0 | (codepoint >> 12));
        out[j++] = (char) (0x80 | ((codepoint >> 6) & 0x3F));
        out[j++] = (char) (0x80 | (codepoint & 0x3F));
    }
    else
    {
        out[j++] = (char) (0xF0 | (codepoint >> 18));
        out[j++] = (char) (0x80 | ((codepoint >> 12) & 0x3F));
        out[j++] = (char) (0x80 | ((codepoint >> 6) & 0x3F));
        out[j++] = (char) (0x80 | (codepoint & 0x3F));
    }

    *out_pos = j;
    return hex_digits;
}

/* Extract string content from a string literal token (strips quotes, handles escapes) */
static char *
string_lit_value(CypherToken tok)
{
    const char *src;
    int src_len;
    char *result;
    int j;
    int i;

    /* Strip outer quotes */
    src = tok.start + 1;
    src_len = tok.length - 2;
    /* Allocate extra for possible UTF-8 expansion (4 bytes per \uNNNN) */
    result = palloc(src_len * 4 + 1);
    j = 0;

    for (i = 0; i < src_len; i++)
    {
        if (src[i] == '\\' && i + 1 < src_len)
        {
            i++;
            switch (src[i])
            {
                case 'n':  result[j++] = '\n'; break;
                case 't':  result[j++] = '\t'; break;
                case 'r':  result[j++] = '\r'; break;
                case 'b':  result[j++] = '\b'; break;
                case 'f':  result[j++] = '\f'; break;
                case '\\': result[j++] = '\\'; break;
                case '\'': result[j++] = '\''; break;
                case '"':  result[j++] = '"';  break;
                case '/':  result[j++] = '/';  break;
                case '0':
                    /* \0 — null byte not allowed in PostgreSQL text */
                    ereport(ERROR,
                            (errcode(ERRCODE_INVALID_TEXT_REPRESENTATION),
                             errmsg("null character (\\0) not allowed in Cypher string")));
                    break;
                case 'x':
                {
                    /* \xNN — hex byte escape (exactly 2 hex digits) */
                    int remaining = src_len - i - 1;
                    if (remaining >= 2 &&
                        isxdigit((unsigned char) src[i + 1]) &&
                        isxdigit((unsigned char) src[i + 2]))
                    {
                        unsigned int byte_val = 0;
                        char h;

                        h = src[i + 1];
                        if (h >= '0' && h <= '9')      byte_val = h - '0';
                        else if (h >= 'a' && h <= 'f') byte_val = 10 + h - 'a';
                        else if (h >= 'A' && h <= 'F') byte_val = 10 + h - 'A';

                        byte_val <<= 4;
                        h = src[i + 2];
                        if (h >= '0' && h <= '9')      byte_val |= h - '0';
                        else if (h >= 'a' && h <= 'f') byte_val |= 10 + h - 'a';
                        else if (h >= 'A' && h <= 'F') byte_val |= 10 + h - 'A';

                        if (byte_val == 0)
                            ereport(ERROR,
                                    (errcode(ERRCODE_INVALID_TEXT_REPRESENTATION),
                                     errmsg("null character (\\x00) not allowed in Cypher string")));

                        result[j++] = (char) byte_val;
                        i += 2;
                    }
                    else
                    {
                        ereport(ERROR,
                                (errcode(ERRCODE_INVALID_ESCAPE_SEQUENCE),
                                 errmsg("invalid hex escape: \\x requires exactly 2 hex digits")));
                    }
                    break;
                }
                case 'u':
                case 'U':
                {
                    /* \uNNNN (4 hex digits) or \UNNNNNNNN (8 hex digits) */
                    int consumed = decode_unicode_escape(
                        &src[i + 1], src_len - i - 1, result, &j);
                    if (consumed < 0)
                        ereport(ERROR,
                                (errcode(ERRCODE_INVALID_ESCAPE_SEQUENCE),
                                 errmsg("SyntaxError: InvalidUnicodeLiteral "
                                        "— invalid Unicode escape: \\%c "
                                        "requires %d hex digits",
                                        src[i], src[i] == 'U' ? 8 : 4)));
                    i += consumed;
                    break;
                }
                default:
                    result[j++] = src[i];
                    break;
            }
        }
        else
        {
            result[j++] = src[i];
        }
    }
    result[j] = '\0';
    return result;
}

/* Extract identifier from token: a backtick name loses its outer
 * backticks, and a doubled backtick inside it reads as one. */
static char *
ident_value(CypherToken tok)
{
    if (tok.length >= 2 && tok.start[0] == '`')
    {
        char       *s = palloc(tok.length - 1);
        int         i,
                    j = 0;

        for (i = 1; i < tok.length - 1; i++)
        {
            s[j++] = tok.start[i];
            if (tok.start[i] == '`' && i + 1 < tok.length - 1 &&
                tok.start[i + 1] == '`')
                i++;
        }
        s[j] = '\0';
        return s;
    }
    return token_to_string(tok);
}

/* Accept an IDENT or any identifier-shaped keyword token (END, EXISTS,
 * CONTAINS, …) as a name in non-keyword positions like labels and
 * type names.  Falls back to parser_expect(IDENT) on punctuation
 * tokens so the standard "Expected IDENT" error wins for true
 * malformed input. */
static CypherToken
parser_expect_ident_or_keyword(CypherParser *p)
{
    CypherToken tok = parser_peek(p);
    bool ident_like = false;

    if (tok.type == CYP_TOK_IDENT)
        ident_like = true;
    else if (tok.length > 0 &&
             ((tok.start[0] >= 'A' && tok.start[0] <= 'Z') ||
              (tok.start[0] >= 'a' && tok.start[0] <= 'z') ||
              tok.start[0] == '_' ||
              tok.start[0] == '`'))
        ident_like = true;

    if (ident_like)
    {
        parser_next(p);
        return tok;
    }
    return parser_expect(p, CYP_TOK_IDENT);
}

/*
 * Keywords as names.
 *
 * Every word the lexer reserves is a name where a name is declared -- an
 * alias after AS, a pattern's node, relationship or path variable, an
 * iteration variable -- and where an operand is read and the word has no
 * expression meaning there: `RETURN 1 AS ends`, `MATCH (order) RETURN
 * order`, `WITH 'x' AS starts RETURN starts STARTS WITH 'x'`.  The words
 * keep their meaning wherever the grammar gives them one: as an operator
 * after an operand (STARTS WITH, ENDS WITH, CONTAINS, IN, IS, AND, ...),
 * as a clause or a modifier, and TRUE, FALSE and NULL stay literals as
 * operands.  As an operand a word is a name when what follows it may
 * follow an operand; CASE, EXISTS, NOT and DISTINCT, which can open an
 * operand or modify one, only when the next token ends one.
 */

/* A word the lexer reserves: identifier-shaped, but not an IDENT token. */
static bool
token_is_keyword_word(CypherToken tok)
{
    return tok.type != CYP_TOK_IDENT && tok.length > 0 &&
           ((tok.start[0] >= 'A' && tok.start[0] <= 'Z') ||
            (tok.start[0] >= 'a' && tok.start[0] <= 'z'));
}

/* A keyword that is a literal where an operand is read. */
static bool
token_is_literal_keyword(CypherTokenType t)
{
    return t == CYP_TOK_TRUE || t == CYP_TOK_FALSE || t == CYP_TOK_NULL_LIT;
}

/* The token after the next one; neither is consumed. */
static CypherToken
parser_peek2(CypherParser *p)
{
    CypherLexer saved = p->lexer;
    CypherToken tok;

    parser_next(p);
    tok = parser_peek(p);
    p->lexer = saved;
    return tok;
}

/* A name where one is declared: an IDENT or any keyword word. */
static CypherToken
parser_expect_name(CypherParser *p)
{
    return parser_expect_ident_or_keyword(p);
}

/* Whether an optional name stands next: an IDENT, or a keyword word
 * followed by one of follow[] (the tokens that may come after the name
 * there, so the word cannot be read as anything else). */
static bool
parser_check_name(CypherParser *p, const CypherTokenType *follow, int nfollow)
{
    CypherToken tok = parser_peek(p);
    CypherTokenType next;
    int         i;

    if (tok.type == CYP_TOK_IDENT)
        return true;
    if (!token_is_keyword_word(tok))
        return false;
    next = parser_peek2(p).type;
    for (i = 0; i < nfollow; i++)
        if (follow[i] == next)
            return true;
    return false;
}

/* What may follow a pattern's node variable, relationship variable, path
 * variable and a comprehension's variable ([null IN list] is a
 * comprehension over a variable named null, as Neo4j reads it). */
static const CypherTokenType node_var_follow[] = {
    CYP_TOK_RPAREN, CYP_TOK_COLON, CYP_TOK_LBRACE, CYP_TOK_WHERE, CYP_TOK_IS
};
static const CypherTokenType rel_var_follow[] = {
    CYP_TOK_RBRACKET, CYP_TOK_COLON, CYP_TOK_LBRACE, CYP_TOK_WHERE,
    CYP_TOK_IS, CYP_TOK_STAR
};
static const CypherTokenType path_var_follow[] = {CYP_TOK_EQ};
static const CypherTokenType comp_var_follow[] = {CYP_TOK_IN};

/* Whether a token ends an operand: it can follow one and cannot open
 * one.  A word that may open an operand (CASE, EXISTS, NOT) or modify a
 * projection (DISTINCT) is a name when this follows it. */
static bool
token_ends_operand(CypherTokenType t)
{
    switch (t)
    {
        case CYP_TOK_EOF: case CYP_TOK_SEMICOLON: case CYP_TOK_AS:
        case CYP_TOK_COMMA: case CYP_TOK_RPAREN: case CYP_TOK_RBRACKET:
        case CYP_TOK_RBRACE: case CYP_TOK_DOT: case CYP_TOK_PIPE:
        case CYP_TOK_EQ: case CYP_TOK_NEQ: case CYP_TOK_LT: case CYP_TOK_GT:
        case CYP_TOK_LTE: case CYP_TOK_GTE: case CYP_TOK_STAR:
        case CYP_TOK_SLASH: case CYP_TOK_PERCENT: case CYP_TOK_CARET:
        case CYP_TOK_REGEX_MATCH: case CYP_TOK_PIPE_PIPE:
        case CYP_TOK_AND: case CYP_TOK_OR: case CYP_TOK_XOR: case CYP_TOK_IN:
        case CYP_TOK_IS: case CYP_TOK_STARTS: case CYP_TOK_ENDS:
        case CYP_TOK_CONTAINS: case CYP_TOK_ORDER: case CYP_TOK_SKIP_KW:
        case CYP_TOK_LIMIT: case CYP_TOK_WHERE: case CYP_TOK_UNION:
        case CYP_TOK_RETURN: case CYP_TOK_WITH: case CYP_TOK_MATCH:
        case CYP_TOK_OPTIONAL: case CYP_TOK_UNWIND: case CYP_TOK_CREATE:
        case CYP_TOK_MERGE: case CYP_TOK_DELETE: case CYP_TOK_DETACH:
        case CYP_TOK_SET: case CYP_TOK_REMOVE: case CYP_TOK_CALL:
        case CYP_TOK_FOREACH: case CYP_TOK_LOAD: case CYP_TOK_FINISH:
        case CYP_TOK_THEN: case CYP_TOK_ELSE: case CYP_TOK_END:
        case CYP_TOK_WHEN: case CYP_TOK_ASC: case CYP_TOK_ASCENDING:
        case CYP_TOK_DESC: case CYP_TOK_DESCENDING: case CYP_TOK_YIELD:
            return true;
        default:
            return false;
    }
}

/* Whether DISTINCT, where it may modify a projection, is a variable
 * instead: what follows it ends an operand (RETURN distinct AS d), save
 * `*` (RETURN DISTINCT *).  An aggregate's DISTINCT stays the modifier:
 * count(distinct) lacks its argument, as Neo4j reads it. */
static bool
distinct_is_name(CypherParser *p)
{
    CypherTokenType next = parser_peek2(p).type;

    return next != CYP_TOK_STAR && token_ends_operand(next);
}

/* Whether a keyword word where an operand is read is a name. */
static bool
keyword_is_operand_name(CypherParser *p, CypherToken tok)
{
    if (!token_is_keyword_word(tok) || token_is_literal_keyword(tok.type))
        return false;
    switch (tok.type)
    {
        case CYP_TOK_CASE:
        {
            CypherTokenType next = parser_peek2(p).type;

            if (p->case_name_at != NULL && tok.start == p->case_name_at)
                return true;
            return next != CYP_TOK_WHEN && token_ends_operand(next);
        }
        case CYP_TOK_NOT:
            return token_ends_operand(parser_peek2(p).type);
        case CYP_TOK_EXISTS:
        {
            CypherTokenType next = parser_peek2(p).type;

            return next != CYP_TOK_LPAREN && next != CYP_TOK_LBRACE;
        }
        case CYP_TOK_ALL:
        case CYP_TOK_FILTER:
            return false;       /* their own arms read the bare word */
        default:
        {
            /* A name is followed by what may follow an operand -- an
             * operator, a postfix (. [ : ::), a clause, the end -- so
             * `AND RETURN n` still reads as a missing operand. */
            CypherTokenType next = parser_peek2(p).type;

            return token_ends_operand(next) ||
                   next == CYP_TOK_PLUS || next == CYP_TOK_MINUS ||
                   next == CYP_TOK_DASH || next == CYP_TOK_LBRACKET ||
                   next == CYP_TOK_COLON || next == CYP_TOK_DOUBLECOLON;
        }
    }
}

/* ============================================================================
 * Query-Level Parsing
 * ============================================================================ */

static CypherAstNode *
parse_query(CypherParser *p)
{
    return parse_query_from(p, NULL, NULL);
}

/* A query whose first part begins with the clauses in *first, already
 * parsed from the token *at (both NULL for none); the tokens after them
 * are read from here. */
static CypherAstNode *
parse_query_from(CypherParser *p, CypherAstList *first, const CypherToken *at)
{
    CypherAstQuery *query;
    CypherToken tok;
    CypherAstNode *part;
    bool *new_ua;
    CypherSetOpKind *new_ops;
    int i;

    tok = at ? *at : parser_peek(p);
    query = MAKE_AST(CypherAstQuery, CYP_AST_QUERY, tok.line, tok.column);
    cypher_ast_list_init(&query->parts);
    query->union_all = NULL;
    query->set_ops = NULL;
    query->union_count = 0;

    /* First single query */
    part = parse_single_query(p, first, at);
    if (p->had_error)
        return NULL;
    cypher_ast_list_append(&query->parts, part);

    /* (UNION [ALL] | EXCEPT [ALL] | INTERSECT [ALL] | NEXT) single_query ... */
    while (parser_check(p, CYP_TOK_UNION) ||
           parser_check(p, CYP_TOK_EXCEPT) ||
           parser_check(p, CYP_TOK_INTERSECT) ||
           parser_check(p, CYP_TOK_NEXT))
    {
        bool is_all;
        CypherSetOpKind op_kind;
        CypherToken op_tok;

        op_tok = parser_next(p);
        is_all = (op_tok.type != CYP_TOK_NEXT) && parser_match(p, CYP_TOK_ALL);

        if (op_tok.type == CYP_TOK_UNION)
            op_kind = is_all ? CYP_SETOP_UNION_ALL : CYP_SETOP_UNION;
        else if (op_tok.type == CYP_TOK_EXCEPT)
            op_kind = is_all ? CYP_SETOP_EXCEPT_ALL : CYP_SETOP_EXCEPT;
        else if (op_tok.type == CYP_TOK_NEXT)
            op_kind = CYP_SETOP_NEXT;
        else
            op_kind = is_all ? CYP_SETOP_INTERSECT_ALL : CYP_SETOP_INTERSECT;

        query->union_count++;

        /* Grow the union_all array, kept beside set_ops */
        new_ua = palloc(query->union_count * sizeof(bool));
        if (query->union_all)
        {
            for (i = 0; i < query->union_count - 1; i++)
                new_ua[i] = query->union_all[i];
            pfree(query->union_all);
        }
        new_ua[query->union_count - 1] = is_all;
        query->union_all = new_ua;

        /* Grow set_ops array */
        new_ops = palloc(query->union_count * sizeof(CypherSetOpKind));
        if (query->set_ops)
        {
            for (i = 0; i < query->union_count - 1; i++)
                new_ops[i] = query->set_ops[i];
            pfree(query->set_ops);
        }
        new_ops[query->union_count - 1] = op_kind;
        query->set_ops = new_ops;

        part = parse_single_query(p, NULL, NULL);
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&query->parts, part);
    }

    return (CypherAstNode *) query;
}

/* One part of a query: its clauses, starting with those in *first,
 * already parsed from the token *at (both NULL for none). */
static CypherAstNode *
parse_single_query(CypherParser *p, CypherAstList *first, const CypherToken *at)
{
    CypherAstSingleQuery *sq;
    CypherToken tok;
    CypherAstNode *clause;

    tok = at ? *at : parser_peek(p);
    sq = MAKE_AST(CypherAstSingleQuery, CYP_AST_SINGLE_QUERY, tok.line, tok.column);
    cypher_ast_list_init(&sq->clauses);
    if (first != NULL)
        sq->clauses = *first;

    while (!p->had_error &&
           !parser_check(p, CYP_TOK_EOF) &&
           !parser_check(p, CYP_TOK_UNION) &&
           !parser_check(p, CYP_TOK_EXCEPT) &&
           !parser_check(p, CYP_TOK_INTERSECT) &&
           !parser_check(p, CYP_TOK_NEXT) &&
           !parser_check(p, CYP_TOK_RBRACE) &&
           !parser_check(p, CYP_TOK_SEMICOLON))
    {
        bool        after_show = p->show_query;

        clause = parse_clause(p);
        if (p->had_error)
            return NULL;
        if (clause == NULL)
            break;
        if (after_show && clause->tag != CYP_AST_RETURN)
        {
            parser_error(p, "Invalid input: SHOW ... YIELD may be followed only by RETURN");
            return NULL;
        }
        cypher_ast_list_append(&sq->clauses, clause);
        if (p->show_pending != NULL)
        {
            cypher_ast_list_append(&sq->clauses, p->show_pending);
            p->show_pending = NULL;
        }
    }

    if (sq->clauses.count == 0 && !p->had_error)
    {
        parser_error(p, "Expected at least one clause in query");
        return NULL;
    }

    /* SHOW ... YIELD / WHERE with no RETURN answers its columns. */
    if (p->show_query)
    {
        if (!parser_check(p, CYP_TOK_EOF) && !parser_check(p, CYP_TOK_SEMICOLON))
        {
            parser_error(p, "Invalid input: SHOW ... YIELD must be the whole statement");
            return NULL;
        }
        if (sq->clauses.items[sq->clauses.count - 1]->tag != CYP_AST_RETURN)
            cypher_ast_list_append(&sq->clauses, show_return_clause(p));
    }

    return (CypherAstNode *) sq;
}

/*
 * The name of an administration or schema command, or NULL for a clause
 * that reads or writes the graph.  Such a command is a statement on its
 * own (parse_clause).  scripts/check-admin-clauses.sh holds this list to
 * the clauses the parser's admin branches build.
 */
static const char *
admin_clause_name(CypherNodeTag tag)
{
    switch (tag)
    {
        case CYP_AST_CREATE_CONSTRAINT:      return "CREATE CONSTRAINT";
        case CYP_AST_DROP_CONSTRAINT:        return "DROP CONSTRAINT";
        case CYP_AST_SHOW_CONSTRAINTS:       return "SHOW CONSTRAINTS";
        case CYP_AST_SHOW_TRANSACTIONS:      return "SHOW TRANSACTIONS";
        case CYP_AST_TERMINATE_TRANSACTIONS: return "TERMINATE TRANSACTIONS";
        case CYP_AST_CREATE_INDEX:           return "CREATE INDEX";
        case CYP_AST_DROP_INDEX:             return "DROP INDEX";
        case CYP_AST_SHOW_INDEXES:           return "SHOW INDEXES";
        case CYP_AST_SHOW_FUNCTIONS:         return "SHOW FUNCTIONS";
        case CYP_AST_SHOW_PROCEDURES:        return "SHOW PROCEDURES";
        case CYP_AST_SHOW_SETTINGS:          return "SHOW SETTINGS";
        case CYP_AST_CREATE_DATABASE:        return "CREATE DATABASE";
        case CYP_AST_DROP_DATABASE:          return "DROP DATABASE";
        case CYP_AST_SHOW_DATABASES:         return "SHOW DATABASES";
        case CYP_AST_CREATE_PROCEDURE:       return "CREATE PROCEDURE";
        case CYP_AST_DROP_PROCEDURE:         return "DROP PROCEDURE";
        case CYP_AST_ANALYZE_GRAPH:          return "ANALYZE GRAPH";
        default:                             return NULL;
    }
}

/* A command on the graphs themselves, which no USE may precede. */
static bool
admin_is_database_command(CypherNodeTag tag)
{
    return tag == CYP_AST_CREATE_DATABASE || tag == CYP_AST_DROP_DATABASE ||
           tag == CYP_AST_SHOW_DATABASES;
}

/*
 * One clause.  An administration or schema command must be the whole
 * statement: no clause before it (at the top level, in any UNION part),
 * none after it, and not inside a subquery, as Neo4j refuses them with a
 * syntax error.  Combined, the statement has no defined order or
 * transaction shape -- the command runs, and a RETURN after it replaces
 * its answer (CREATE DATABASE x RETURN 1 would create the graph and
 * answer 1).  The refusal is at parse time, so nothing runs.
 */
static CypherAstNode *
parse_clause(CypherParser *p)
{
    CypherLexer     start = p->lexer;
    int             before = p->top_clauses;
    CypherAstNode  *clause = parse_clause_inner(p);
    const char     *admin;

    if (clause == NULL || p->had_error)
        return clause;
    if (p->clause_depth == 0)
    {
        if (before == 0 && clause->tag == CYP_AST_USE_GRAPH)
            p->top_use = true;
        p->top_clauses++;
    }

    admin = admin_clause_name(clause->tag);
    if (admin == NULL)
        return clause;

    /* A USE first names the graph the command runs in, as in Neo4j 5;
     * the database commands act on the graphs themselves and take none. */
    if (p->clause_depth == 0 && before == 1 && p->top_use)
    {
        if (admin_is_database_command(clause->tag))
        {
            p->lexer = start;
            parser_error(p, psprintf("Invalid input '%s': the USE clause does not "
                                     "apply to %s; run it without USE",
                                     token_to_string(parser_peek(p)), admin));
            return NULL;
        }
    }
    else if (p->clause_depth > 0 || before > 0)
    {
        /* point at the command's first token, as Neo4j does */
        p->lexer = start;
        parser_error(p, psprintf("Invalid input '%s': %s must be the whole "
                                 "statement, not part of a larger query",
                                 token_to_string(parser_peek(p)), admin));
        return NULL;
    }
    if (!parser_check(p, CYP_TOK_EOF) && !parser_check(p, CYP_TOK_SEMICOLON))
    {
        parser_error(p, psprintf("Invalid input '%s': expected <EOF> "
                                 "(%s is a statement on its own)",
                                 token_to_string(parser_peek(p)), admin));
        return NULL;
    }
    return clause;
}

static CypherAstNode *
parse_clause_inner(CypherParser *p)
{
    CypherTokenType type;

    /* Bound clause-level recursion: `CALL { CALL { CALL { … }}}` and
     * similar nested-subquery shapes, nested deep enough, exhaust the
     * stack and crash the backend. */
    if (p->clause_depth >= CYP_MAX_CLAUSE_DEPTH)
    {
        parser_error(p, "Clause nesting too deep (CALL/subquery)");
        return NULL;
    }
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    type = parser_peek(p).type;

    switch (type)
    {
        case CYP_TOK_MATCH:
            parser_next(p);
            return parse_match(p, false);

        case CYP_TOK_OPTIONAL:
            parser_next(p);
            if (parser_check(p, CYP_TOK_CALL))
            {
                CypherAstNode *call_node;
                parser_next(p);  /* consume CALL */
                call_node = parse_call(p);
                if (call_node && call_node->tag == CYP_AST_CALL_SUBQUERY)
                    ((CypherAstCallSubquery *) call_node)->optional = true;
                return call_node;
            }
            parser_expect(p, CYP_TOK_MATCH);
            if (p->had_error)
                return NULL;
            return parse_match(p, true);

        case CYP_TOK_RETURN:
            parser_next(p);
            return parse_return(p);

        case CYP_TOK_FINISH:
            parser_next(p);
            return parse_finish(p);

        case CYP_TOK_WHEN:
            parser_next(p);
            return parse_when_else(p);

        case CYP_TOK_WITH:
            parser_next(p);
            return parse_with(p);

        case CYP_TOK_LET:
            parser_next(p);
            return parse_let(p);

        case CYP_TOK_CREATE:
            parser_next(p);
            /* CREATE CONSTRAINT ... or CREATE INDEX ... */
            if (parser_peek(p).type == CYP_TOK_IDENT)
            {
                char *ident_text = token_to_string(parser_peek(p));
                if (pg_strcasecmp(ident_text, "constraint") == 0)
                {
                    parser_next(p);
                    pfree(ident_text);
                    return parse_create_constraint(p);
                }
                if (pg_strcasecmp(ident_text, "index") == 0)
                {
                    parser_next(p);
                    pfree(ident_text);
                    return parse_create_index(p);
                }
                if (pg_strcasecmp(ident_text, "text") == 0 ||
                    pg_strcasecmp(ident_text, "range") == 0 ||
                    pg_strcasecmp(ident_text, "point") == 0)
                {
                    /* CREATE TEXT INDEX / CREATE RANGE INDEX / CREATE POINT INDEX */
                    char *type_text = pstrdup(ident_text);
                    parser_next(p);
                    pfree(ident_text);
                    /* Expect INDEX keyword next */
                    if (parser_peek(p).type == CYP_TOK_IDENT)
                    {
                        char *next = token_to_string(parser_peek(p));
                        if (pg_strcasecmp(next, "index") == 0)
                        {
                            CypherAstNode *node;
                            parser_next(p);
                            pfree(next);
                            node = parse_create_index(p);
                            if (node)
                            {
                                CypherAstCreateIndex *ci = (CypherAstCreateIndex *) node;
                                if (pg_strcasecmp(type_text, "text") == 0)
                                    ci->index_type = CYP_INDEX_TEXT;
                                else if (pg_strcasecmp(type_text, "point") == 0)
                                    ci->index_type = CYP_INDEX_POINT;
                                /* else RANGE is default (0) */
                            }
                            pfree(type_text);
                            return node;
                        }
                        pfree(next);
                    }
                    pfree(type_text);
                    parser_error(p, "Expected INDEX after TEXT/RANGE/POINT");
                    return NULL;
                }
                if (pg_strcasecmp(ident_text, "database") == 0)
                {
                    CypherAstCreateDatabase *cd;
                    CypherToken name_tok;
                    parser_next(p);  /* consume DATABASE */
                    pfree(ident_text);
                    name_tok = parser_expect(p, CYP_TOK_IDENT);
                    if (p->had_error) return NULL;
                    cd = MAKE_AST(CypherAstCreateDatabase, CYP_AST_CREATE_DATABASE,
                                  name_tok.line, name_tok.column);
                    cd->db_name = pstrdup(ident_value(name_tok));
                    /* CREATE DATABASE name IF NOT EXISTS, as Neo4j 5 has it */
                    cd->if_not_exists = parser_match_if_not_exists(p);
                    return (CypherAstNode *) cd;
                }
                if (pg_strcasecmp(ident_text, "procedure") == 0)
                {
                    parser_next(p);
                    pfree(ident_text);
                    return parse_create_procedure(p);
                }
                pfree(ident_text);
            }
            return parse_create(p);

        case CYP_TOK_DROP:
            parser_next(p);
            /* DROP CONSTRAINT ... or DROP INDEX ... or DROP DATABASE ... */
            if (parser_peek(p).type == CYP_TOK_IDENT)
            {
                char *ident_text = token_to_string(parser_peek(p));
                if (pg_strcasecmp(ident_text, "index") == 0)
                {
                    parser_next(p);
                    pfree(ident_text);
                    return parse_drop_index(p);
                }
                if (pg_strcasecmp(ident_text, "procedure") == 0)
                {
                    parser_next(p);
                    pfree(ident_text);
                    return parse_drop_procedure(p);
                }
                if (pg_strcasecmp(ident_text, "database") == 0)
                {
                    CypherAstDropDatabase *dd;
                    CypherToken name_tok;
                    parser_next(p);  /* consume DATABASE */
                    pfree(ident_text);

                    /* DROP DATABASE name IF EXISTS, as Neo4j 5 has it; the
                     * IF EXISTS name order is PlexariDB's own as well. */
                    dd = MAKE_AST(CypherAstDropDatabase, CYP_AST_DROP_DATABASE,
                                  parser_peek(p).line, parser_peek(p).column);
                    dd->if_exists = parser_match_if_exists(p);

                    name_tok = parser_expect(p, CYP_TOK_IDENT);
                    if (p->had_error) return NULL;
                    dd->db_name = pstrdup(ident_value(name_tok));
                    if (!dd->if_exists)
                        dd->if_exists = parser_match_if_exists(p);
                    return (CypherAstNode *) dd;
                }
                pfree(ident_text);
            }
            return parse_drop_constraint(p);

        case CYP_TOK_SHOW:
            parser_next(p);
            return parse_show(p);

        case CYP_TOK_MERGE:
            parser_next(p);
            return parse_merge(p);

        case CYP_TOK_DELETE:
            parser_next(p);
            return parse_delete(p, false);

        case CYP_TOK_DETACH:
            parser_next(p);
            parser_expect(p, CYP_TOK_DELETE);
            if (p->had_error)
                return NULL;
            return parse_delete(p, true);

        case CYP_TOK_SET:
            parser_next(p);
            return parse_set(p);

        case CYP_TOK_REMOVE:
            parser_next(p);
            return parse_remove(p);

        case CYP_TOK_UNWIND:
        case CYP_TOK_FOR:       /* GQL FOR is alias for UNWIND */
            parser_next(p);
            return parse_unwind(p);

        case CYP_TOK_LOAD:
            parser_next(p);
            {
                CypherToken peek = parser_peek(p);
                if (peek.type == CYP_TOK_IDENT &&
                    pg_strcasecmp(ident_value(peek), "jsonl") == 0)
                    return parse_load_jsonl(p);
                else
                    return parse_load_csv(p);
            }

        case CYP_TOK_CALL:
            parser_next(p);
            return parse_call(p);

        case CYP_TOK_FOREACH:
            parser_next(p);
            return parse_foreach(p);

        case CYP_TOK_WHERE:
        case CYP_TOK_FILTER:    /* GQL FILTER is alias for standalone WHERE */
        {
            /*
             * Standalone WHERE/FILTER clause (e.g. after CALL {}):
             * Transform into WITH * WHERE <expr> so the planner and
             * executor handle it identically to an explicit WITH *.
             */
            CypherAstReturn *with;
            CypherToken wtok;

            parser_next(p);  /* consume WHERE */
            wtok = parser_peek(p);
            with = MAKE_AST(CypherAstReturn, CYP_AST_WITH, wtok.line, wtok.column);
            with->where = NULL;
            cypher_ast_list_init(&with->items);
            cypher_ast_list_init(&with->sort_items);
            with->distinct = false;
            with->return_star = true;
            with->order_by = NULL;
            with->skip_expr = NULL;
            with->limit_expr = NULL;

            with->where = parse_expr(p);
            if (p->had_error)
                return NULL;
            return (CypherAstNode *) with;
        }

        case CYP_TOK_USE:
        {
            /* USE graph_name — switch active graph for subsequent clauses */
            CypherToken name_tok;
            CypherAstUseGraph *use_node;
            CypherToken use_tok;

            use_tok = parser_next(p);  /* consume USE */

            /* Optional GRAPH keyword: USE [GRAPH] name */
            if (parser_peek(p).type == CYP_TOK_IDENT)
            {
                char *maybe_graph = token_to_string(parser_peek(p));
                if (pg_strcasecmp(maybe_graph, "graph") == 0)
                {
                    parser_next(p);  /* consume "graph" */
                }
                pfree(maybe_graph);
            }

            /* Expect graph name identifier */
            name_tok = parser_expect(p, CYP_TOK_IDENT);
            if (p->had_error)
                return NULL;

            use_node = MAKE_AST(CypherAstUseGraph, CYP_AST_USE_GRAPH,
                                use_tok.line, use_tok.column);
            use_node->graph_name = ident_value(name_tok);
            return (CypherAstNode *) use_node;
        }

        case CYP_TOK_IDENT:
        {
            /* Context-sensitive commands: TERMINATE TRANSACTIONS, ANALYZE GRAPH */
            char *ident_text = token_to_string(parser_peek(p));
            if (pg_strcasecmp(ident_text, "terminate") == 0)
            {
                CypherToken next_tok;
                char *next_text;

                parser_next(p);  /* consume "terminate" */
                pfree(ident_text);

                next_tok = parser_peek(p);
                if (next_tok.type != CYP_TOK_IDENT)
                {
                    parser_error(p, "Expected TRANSACTIONS after TERMINATE");
                    return NULL;
                }
                next_text = token_to_string(next_tok);
                if (pg_strcasecmp(next_text, "transactions") != 0 &&
                    pg_strcasecmp(next_text, "transaction") != 0)
                {
                    pfree(next_text);
                    parser_error(p, "Expected TRANSACTIONS after TERMINATE");
                    return NULL;
                }
                pfree(next_text);
                parser_next(p);  /* consume "transactions" */

                return parse_terminate_transactions(p);
            }
            if (pg_strcasecmp(ident_text, "analyze") == 0)
            {
                CypherToken next_tok;
                char *next_text;

                parser_next(p);  /* consume "analyze" */
                pfree(ident_text);

                next_tok = parser_peek(p);
                if (next_tok.type != CYP_TOK_IDENT)
                {
                    parser_error(p, "Expected GRAPH after ANALYZE");
                    return NULL;
                }
                next_text = token_to_string(next_tok);
                if (pg_strcasecmp(next_text, "graph") != 0)
                {
                    pfree(next_text);
                    parser_error(p, "Expected GRAPH after ANALYZE");
                    return NULL;
                }
                pfree(next_text);
                parser_next(p);  /* consume "graph" */

                {
                    CypherAstAnalyzeGraph *ag;
                    ag = MAKE_AST(CypherAstAnalyzeGraph, CYP_AST_ANALYZE_GRAPH,
                                  next_tok.line, next_tok.column);
                    return (CypherAstNode *) ag;
                }
            }
            pfree(ident_text);
            parser_error(p, "Expected clause keyword (MATCH, RETURN, CREATE, etc.)");
            return NULL;
        }

        default:
            parser_error(p, "Expected clause keyword (MATCH, RETURN, CREATE, etc.)");
            return NULL;
    }
}

/* ============================================================================
 * Clause Parsing
 * ============================================================================ */

static CypherAstNode *
parse_match(CypherParser *p, bool optional)
{
    CypherAstMatch *match;
    CypherToken tok;

    tok = parser_peek(p);
    match = MAKE_AST(CypherAstMatch, CYP_AST_MATCH, tok.line, tok.column);
    match->optional = optional;
    match->graph_name = NULL;
    match->shortest_mode = CYP_SHORTEST_NONE;
    match->shortest_k = 0;

    /* A GQL path selector before the pattern (parse_path_selector). */
    parse_path_selector(p, &match->shortest_mode, &match->shortest_k);
    if (p->had_error)
        return NULL;

    /* The pattern; its paths may carry a selector after `p =` */
    {
        bool        allow = p->allow_path_selector;

        p->allow_path_selector = true;
        match->pattern = parse_pattern(p);
        p->allow_path_selector = allow;
    }
    if (p->had_error)
        return NULL;

    /* A selective selector before the pattern selects over one path
     * pattern: beside another, Neo4j refuses it (the selection would have
     * no single path to partition by its ends). */
    if (match->shortest_mode != CYP_SHORTEST_NONE &&
        match->pattern && match->pattern->tag == CYP_AST_PATTERN &&
        ((CypherAstPattern *) match->pattern)->paths.count > 1)
    {
        parser_error(p, "Multiple path patterns cannot be used in the same "
                     "clause in combination with a selective path selector");
        return NULL;
    }

    /* A selector after `p =` belongs to the MATCH, as one before the
     * pattern does.  Neo4j refuses it beside other path patterns, and a
     * second selector before the pattern would leave two. */
    if (match->pattern && match->pattern->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pat = (CypherAstPattern *) match->pattern;
        int         pi;

        for (pi = 0; pi < pat->paths.count; pi++)
        {
            CypherAstPatternPath *pp =
                (CypherAstPatternPath *) pat->paths.items[pi];

            if (pp == NULL || pp->base.tag != CYP_AST_PATTERN_PATH ||
                pp->selector == CYP_SHORTEST_NONE)
                continue;
            if (pat->paths.count > 1)
            {
                parser_error(p, "Multiple path patterns cannot be used in the "
                             "same clause in combination with a selective "
                             "path selector");
                return NULL;
            }
            if (match->shortest_mode != CYP_SHORTEST_NONE)
            {
                parser_error(p, "A path selector is written either before "
                             "the pattern or after its path variable, not "
                             "both");
                return NULL;
            }
            match->shortest_mode = pp->selector;
            match->shortest_k = pp->selector_k;
        }
    }

    /* Propagate Cypher's shortestPath()/allShortestPaths() wrappers from
     * any pattern path into match->shortest_mode (it's the same
     * semantic as the GQL `ANY SHORTEST` / `ALL SHORTEST` quantifier
     * already supported above).  If the GQL form already set a mode,
     * keep that — they shouldn't both appear in the same query. */
    if (match->shortest_mode == CYP_SHORTEST_NONE &&
        match->pattern && match->pattern->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pat = (CypherAstPattern *) match->pattern;
        int pi;
        for (pi = 0; pi < pat->paths.count; pi++)
        {
            CypherAstNode *pn = pat->paths.items[pi];
            if (pn && pn->tag == CYP_AST_PATTERN_PATH)
            {
                CypherAstPatternPath *pp = (CypherAstPatternPath *) pn;
                if (pp->shortest_wrapper != CYP_SHORTEST_NONE)
                {
                    match->shortest_mode = pp->shortest_wrapper;
                    match->shortest_k = (pp->shortest_wrapper == CYP_SHORTEST_ANY) ? 1 : 0;
                    break;
                }
            }
        }
    }

    /*
     * IN graph_name — per-MATCH graph override.
     * Disambiguated from the IN operator by context: IN after a pattern
     * (before WHERE/RETURN/etc.) followed by a bare identifier is the
     * graph namespace syntax.  The IN binary operator only appears inside
     * expressions (e.g. x IN [1,2,3]).
     */
    if (parser_check(p, CYP_TOK_IN))
    {
        CypherToken in_tok = parser_peek(p);
        CypherToken after_in;

        /* Peek past IN to see if the next token is a bare identifier
         * that is NOT a clause keyword — that means it's a graph name. */
        parser_next(p);  /* consume IN tentatively */
        after_in = parser_peek(p);

        if (after_in.type == CYP_TOK_IDENT)
        {
            /* This is MATCH pattern IN graph_name */
            match->graph_name = ident_value(after_in);
            parser_next(p);  /* consume graph name */
        }
        else
        {
            /* Not a graph name — put IN back by pushing it to the peeked slot.
             * Since the lexer only has a single lookahead, restore by
             * setting the peeked token directly. */
            p->lexer.peeked = in_tok;
            p->lexer.has_peeked = true;
        }
    }

    /* USING INDEX var:Label(property) / USING SCAN var:Label hints.
     * Multiple hints can be chained before WHERE.
     * "using", "index", "scan" are context-sensitive identifiers. */
    match->hints = NULL;
    match->hint_count = 0;
    while (parser_check(p, CYP_TOK_IDENT))
    {
        CypherToken using_tok = parser_peek(p);
        char *using_str = token_to_string(using_tok);

        if (pg_strcasecmp(using_str, "using") != 0)
        {
            pfree(using_str);
            break;
        }
        pfree(using_str);
        parser_next(p);  /* consume "using" */

        /* Expect "index" or "scan" */
        if (!parser_check(p, CYP_TOK_IDENT))
        {
            parser_error(p, "Expected INDEX or SCAN after USING");
            return NULL;
        }

        {
            CypherToken kind_tok = parser_next(p);
            char *kind_str = token_to_string(kind_tok);
            CypherMatchHint hint;
            memset(&hint, 0, sizeof(hint));

            if (pg_strcasecmp(kind_str, "index") == 0)
                hint.type = CYP_HINT_INDEX;
            else if (pg_strcasecmp(kind_str, "scan") == 0)
                hint.type = CYP_HINT_SCAN;
            else
            {
                parser_error(p, "Expected INDEX or SCAN after USING");
                pfree(kind_str);
                return NULL;
            }
            pfree(kind_str);

            /* Expect variable:Label or variable:Label(property) */
            if (!parser_check(p, CYP_TOK_IDENT))
            {
                parser_error(p, "Expected variable name after USING INDEX/SCAN");
                return NULL;
            }
            {
                CypherToken var_tok = parser_next(p);
                hint.variable = ident_value(var_tok);
            }

            if (!parser_match(p, CYP_TOK_COLON))
            {
                parser_error(p, "Expected ':' after variable in USING hint");
                return NULL;
            }

            if (!parser_check(p, CYP_TOK_IDENT))
            {
                parser_error(p, "Expected label name after ':' in USING hint");
                return NULL;
            }
            {
                CypherToken label_tok = parser_next(p);
                hint.label = ident_value(label_tok);
            }

            /* For INDEX hints, expect (property) */
            if (hint.type == CYP_HINT_INDEX)
            {
                if (!parser_match(p, CYP_TOK_LPAREN))
                {
                    parser_error(p, "Expected '(' after label in USING INDEX hint");
                    return NULL;
                }
                if (!parser_check(p, CYP_TOK_IDENT))
                {
                    parser_error(p, "Expected property name in USING INDEX hint");
                    return NULL;
                }
                {
                    CypherToken prop_tok = parser_next(p);
                    hint.property = ident_value(prop_tok);
                }
                if (!parser_match(p, CYP_TOK_RPAREN))
                {
                    parser_error(p, "Expected ')' after property in USING INDEX hint");
                    return NULL;
                }
            }
            else
            {
                hint.property = NULL;
            }

            /* Append hint */
            match->hint_count++;
            if (match->hint_count == 1)
                match->hints = palloc(sizeof(CypherMatchHint));
            else
                match->hints = repalloc(match->hints,
                                        match->hint_count * sizeof(CypherMatchHint));
            match->hints[match->hint_count - 1] = hint;
        }
    }

    match->where = NULL;
    if (parser_match(p, CYP_TOK_WHERE))
    {
        match->where = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    /* the relationships' inline WHEREs join it (OPTIONAL: inside the
     * optional match, as the WHERE is) */
    hoist_pattern_wheres(p, match->pattern, &match->where,
                         &match->pattern_where);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) match;
}

static CypherAstNode *
parse_return(CypherParser *p)
{
    CypherAstReturn *ret;
    CypherToken tok;

    tok = parser_peek(p);
    ret = MAKE_AST(CypherAstReturn, CYP_AST_RETURN, tok.line, tok.column);
    ret->where = NULL;
    ret->is_finish = false;

    parse_return_body(p, ret);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) ret;
}

/*
 * FINISH clause (GQL/Cypher 25): execute side effects, return no rows.
 * Parsed identically to RETURN but flagged so the executor suppresses output.
 */
static CypherAstNode *
parse_finish(CypherParser *p)
{
    CypherAstReturn *ret;
    CypherToken tok;

    tok = parser_peek(p);
    ret = MAKE_AST(CypherAstReturn, CYP_AST_FINISH, tok.line, tok.column);
    ret->where = NULL;
    ret->is_finish = true;

    /*
     * FINISH has no projection items — it terminates the query.
     * No DISTINCT, ORDER BY, SKIP, LIMIT, or return items.
     */
    ret->distinct = false;
    ret->return_star = false;
    cypher_ast_list_init(&ret->items);
    ret->order_by = NULL;
    cypher_ast_list_init(&ret->sort_items);
    ret->skip_expr = NULL;
    ret->limit_expr = NULL;

    return (CypherAstNode *) ret;
}

/*
 * WHEN condition THEN { query } ELSE { query } END
 * Cypher 25 conditional query composition.
 * Condition is evaluated per row; matching rows go to THEN branch,
 * non-matching rows to ELSE branch. Both branches must RETURN same columns.
 */
static CypherAstNode *
parse_when_else(CypherParser *p)
{
    CypherAstWhenElse *we;
    CypherToken tok;
    CypherAstNode *condition;
    CypherAstNode *then_query;
    CypherAstNode *else_query = NULL;

    tok = parser_peek(p);
    we = MAKE_AST(CypherAstWhenElse, CYP_AST_WHEN_ELSE, tok.line, tok.column);

    /* Parse condition expression */
    condition = parse_expr(p);
    if (p->had_error) return NULL;
    we->condition = condition;

    /* Expect THEN { query } */
    parser_expect(p, CYP_TOK_THEN);
    if (p->had_error) return NULL;

    parser_expect(p, CYP_TOK_LBRACE);
    if (p->had_error) return NULL;
    p->clause_depth++;
    then_query = parse_query(p);
    p->clause_depth--;
    if (p->had_error) return NULL;
    parser_expect(p, CYP_TOK_RBRACE);
    if (p->had_error) return NULL;
    we->then_query = then_query;

    /* Optional ELSE { query } */
    if (parser_check(p, CYP_TOK_ELSE))
    {
        parser_next(p);  /* consume ELSE */
        parser_expect(p, CYP_TOK_LBRACE);
        if (p->had_error) return NULL;
        p->clause_depth++;
        else_query = parse_query(p);
        p->clause_depth--;
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_RBRACE);
        if (p->had_error) return NULL;
    }
    we->else_query = else_query;

    /* Expect END */
    parser_expect(p, CYP_TOK_END);
    if (p->had_error) return NULL;

    return (CypherAstNode *) we;
}

static CypherAstNode *
parse_with(CypherParser *p)
{
    CypherAstReturn *with;
    CypherToken tok;

    tok = parser_peek(p);
    with = MAKE_AST(CypherAstReturn, CYP_AST_WITH, tok.line, tok.column);
    with->where = NULL;

    parse_return_body(p, with);
    if (p->had_error)
        return NULL;

    /* WITH supports WHERE */
    if (parser_match(p, CYP_TOK_WHERE))
    {
        with->where = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    return (CypherAstNode *) with;
}

/*
 * parse_let -- LET variable = expression [, variable = expression ...]
 *
 * Cypher 25 LET clause: binds expressions to variables without dropping scope.
 * Unlike WITH, uses assignment syntax (var = expr) not projection (expr AS var),
 * and does not support DISTINCT, ORDER BY, SKIP, LIMIT, or WHERE.
 */
static CypherAstNode *
parse_let(CypherParser *p)
{
    CypherAstReturn *let;
    CypherToken tok;

    tok = parser_peek(p);
    let = MAKE_AST(CypherAstReturn, CYP_AST_LET, tok.line, tok.column);
    let->where = NULL;
    let->distinct = false;
    let->return_star = false;
    let->order_by = NULL;
    let->skip_expr = NULL;
    let->limit_expr = NULL;
    cypher_ast_list_init(&let->items);
    cypher_ast_list_init(&let->sort_items);

    /* Parse: variable = expression [, variable = expression ...] */
    for (;;)
    {
        CypherAstReturnItem *ri;
        CypherToken var_tok;

        var_tok = parser_expect_name(p);
        if (p->had_error)
            return NULL;

        parser_expect(p, CYP_TOK_EQ);
        if (p->had_error)
            return NULL;

        ri = MAKE_AST(CypherAstReturnItem, CYP_AST_RETURN_ITEM,
                       var_tok.line, var_tok.column);
        ri->expr = parse_expr(p);
        if (p->had_error)
            return NULL;
        ri->alias = ident_value(var_tok);

        cypher_ast_list_append(&let->items, (CypherAstNode *) ri);

        if (!parser_match(p, CYP_TOK_COMMA))
            break;
    }

    return (CypherAstNode *) let;
}

static void
parse_return_body(CypherParser *p, CypherAstReturn *ret)
{
    CypherAstNode *item;

    cypher_ast_list_init(&ret->items);
    cypher_ast_list_init(&ret->sort_items);
    ret->distinct = false;
    ret->return_star = false;
    ret->order_by = NULL;
    ret->skip_expr = NULL;
    ret->limit_expr = NULL;

    /* DISTINCT?  A variable named distinct when what follows ends an
     * operand (RETURN distinct AS d). */
    if (parser_check(p, CYP_TOK_DISTINCT) && !distinct_is_name(p))
        ret->distinct = parser_match(p, CYP_TOK_DISTINCT);

    /* RETURN * [, item]... */
    if (parser_check(p, CYP_TOK_STAR))
    {
        ret->return_star = true;
        parser_next(p);
        while (parser_match(p, CYP_TOK_COMMA))
        {
            item = parse_return_item(p);
            if (p->had_error)
                return;
            cypher_ast_list_append(&ret->items, item);
        }
    }
    else
    {
        /* return items: expr [AS alias] (',' expr [AS alias])* */
        item = parse_return_item(p);
        if (p->had_error)
            return;
        cypher_ast_list_append(&ret->items, item);

        while (parser_match(p, CYP_TOK_COMMA))
        {
            item = parse_return_item(p);
            if (p->had_error)
                return;
            cypher_ast_list_append(&ret->items, item);
        }
    }

    /* ORDER BY */
    if (parser_match(p, CYP_TOK_ORDER))
    {
        CypherAstNode *si;

        parser_expect(p, CYP_TOK_BY);
        if (p->had_error)
            return;

        si = parse_sort_item(p);
        if (p->had_error)
            return;
        cypher_ast_list_append(&ret->sort_items, si);

        while (parser_match(p, CYP_TOK_COMMA))
        {
            si = parse_sort_item(p);
            if (p->had_error)
                return;
            cypher_ast_list_append(&ret->sort_items, si);
        }
    }

    /* SKIP */
    if (parser_match(p, CYP_TOK_SKIP_KW))
    {
        ret->skip_expr = parse_expr(p);
        if (p->had_error)
            return;
    }

    /* LIMIT */
    if (parser_match(p, CYP_TOK_LIMIT))
    {
        ret->limit_expr = parse_expr(p);
        if (p->had_error)
            return;
    }
}

static CypherAstNode *
parse_return_item(CypherParser *p)
{
    CypherAstReturnItem *ri;
    CypherToken tok;

    tok = parser_peek(p);
    ri = MAKE_AST(CypherAstReturnItem, CYP_AST_RETURN_ITEM, tok.line, tok.column);

    ri->expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    ri->alias = NULL;
    if (parser_match(p, CYP_TOK_AS))
    {
        CypherToken alias_tok = parser_expect_name(p);
        if (p->had_error)
            return NULL;
        ri->alias = ident_value(alias_tok);
    }

    return (CypherAstNode *) ri;
}

static CypherAstNode *
parse_sort_item(CypherParser *p)
{
    CypherAstSortItem *si;
    CypherToken tok;

    tok = parser_peek(p);
    si = MAKE_AST(CypherAstSortItem, CYP_AST_SORT_ITEM, tok.line, tok.column);
    si->ascending = true;

    si->expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    if (parser_match(p, CYP_TOK_ASC) || parser_match(p, CYP_TOK_ASCENDING))
        si->ascending = true;
    else if (parser_match(p, CYP_TOK_DESC) || parser_match(p, CYP_TOK_DESCENDING))
        si->ascending = false;

    return (CypherAstNode *) si;
}

static CypherAstNode *
parse_create(CypherParser *p)
{
    CypherAstCreate *create;
    CypherToken tok;

    tok = parser_peek(p);
    create = MAKE_AST(CypherAstCreate, CYP_AST_CREATE, tok.line, tok.column);

    create->pattern = parse_pattern(p);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) create;
}

static CypherAstNode *
parse_merge(CypherParser *p)
{
    CypherAstMerge *merge;
    CypherToken tok;

    tok = parser_peek(p);
    merge = MAKE_AST(CypherAstMerge, CYP_AST_MERGE, tok.line, tok.column);
    cypher_ast_list_init(&merge->on_create);
    cypher_ast_list_init(&merge->on_match);

    merge->pattern = parse_pattern(p);
    if (p->had_error)
        return NULL;

    /* ON CREATE SET/REMOVE ... / ON MATCH SET/REMOVE ... */
    while (parser_check(p, CYP_TOK_ON))
    {
        CypherToken on_tok = parser_next(p);
        CypherTokenType next_type = parser_peek(p).type;
        CypherAstList *target_list;

        if (next_type == CYP_TOK_CREATE)
        {
            parser_next(p);
            target_list = &merge->on_create;
        }
        else if (next_type == CYP_TOK_MATCH)
        {
            parser_next(p);
            target_list = &merge->on_match;
        }
        else
        {
            (void) on_tok;
            parser_error(p, "Expected CREATE or MATCH after ON");
            return NULL;
        }

        /* Accept SET or REMOVE keyword */
        if (parser_match(p, CYP_TOK_SET))
        {
            /* Parse SET items: n.prop = val, n += {map}, n:Label */
            for (;;)
            {
                CypherAstNode *target = parse_expr(p);
                if (p->had_error)
                    return NULL;

                if (parser_match(p, CYP_TOK_EQ))
                {
                    CypherAstNode *value = parse_expr(p);
                    CypherAstSetProperty *sp;
                    if (p->had_error)
                        return NULL;
                    sp = MAKE_AST(CypherAstSetProperty, CYP_AST_SET_PROPERTY,
                                  target->line, target->column);
                    sp->target = target;
                    sp->value = value;
                    cypher_ast_list_append(target_list, (CypherAstNode *) sp);
                }
                else if (parser_match(p, CYP_TOK_PLUS_EQ))
                {
                    CypherAstNode *value = parse_expr(p);
                    CypherAstSetProperty *sp;
                    if (p->had_error)
                        return NULL;
                    sp = MAKE_AST(CypherAstSetProperty, CYP_AST_SET_PROPERTY,
                                  target->line, target->column);
                    sp->target = target;
                    sp->value = value;
                    sp->is_merge = true;
                    cypher_ast_list_append(target_list, (CypherAstNode *) sp);
                }
                else if (target->tag == CYP_AST_LABEL_CHECK)
                {
                    CypherAstLabelCheck *lc = (CypherAstLabelCheck *) target;
                    CypherAstSetLabels *sl;

                    if (lc->expr->tag != CYP_AST_IDENT)
                    {
                        parser_error(p, "SET label requires a variable");
                        return NULL;
                    }
                    sl = MAKE_AST(CypherAstSetLabels, CYP_AST_SET_LABELS,
                                  target->line, target->column);
                    sl->variable = ((CypherAstIdent *) lc->expr)->name;
                    cypher_ast_list_init(&sl->labels);
                    {
                        CypherAstLiteralString *lstr;
                        lstr = MAKE_AST(CypherAstLiteralString,
                                        CYP_AST_LITERAL_STRING,
                                        target->line, target->column);
                        lstr->value = pstrdup(lc->label);
                        cypher_ast_list_append(&sl->labels,
                                               (CypherAstNode *) lstr);
                    }
                    {
                        int ai;
                        for (ai = 0; ai < lc->and_label_count; ai++)
                        {
                            CypherAstLiteralString *lstr =
                                MAKE_AST(CypherAstLiteralString,
                                         CYP_AST_LITERAL_STRING,
                                         target->line, target->column);
                            lstr->value = pstrdup(lc->and_labels[ai]);
                            cypher_ast_list_append(&sl->labels,
                                (CypherAstNode *) lstr);
                        }
                    }
                    cypher_ast_list_append(target_list, (CypherAstNode *) sl);
                }
                else
                {
                    /* BinOp fallback — planner handles this */
                    cypher_ast_list_append(target_list, target);
                }

                if (!parser_match(p, CYP_TOK_COMMA))
                    break;
            }
        }
        else if (parser_match(p, CYP_TOK_REMOVE))
        {
            /* Parse REMOVE items: n.prop, n:Label */
            for (;;)
            {
                CypherAstNode *target = parse_expr(p);
                if (p->had_error)
                    return NULL;

                if (target->tag == CYP_AST_LABEL_CHECK)
                {
                    CypherAstLabelCheck *lc = (CypherAstLabelCheck *) target;
                    CypherAstRemoveLabels *rl;

                    if (lc->expr->tag != CYP_AST_IDENT)
                    {
                        parser_error(p, "REMOVE label requires a variable");
                        return NULL;
                    }
                    rl = MAKE_AST(CypherAstRemoveLabels,
                                  CYP_AST_REMOVE_LABELS,
                                  target->line, target->column);
                    rl->variable = ((CypherAstIdent *) lc->expr)->name;
                    cypher_ast_list_init(&rl->labels);
                    {
                        CypherAstLiteralString *lstr;
                        lstr = MAKE_AST(CypherAstLiteralString,
                                        CYP_AST_LITERAL_STRING,
                                        target->line, target->column);
                        lstr->value = pstrdup(lc->label);
                        cypher_ast_list_append(&rl->labels,
                                               (CypherAstNode *) lstr);
                    }
                    {
                        int ai;
                        for (ai = 0; ai < lc->and_label_count; ai++)
                        {
                            CypherAstLiteralString *lstr =
                                MAKE_AST(CypherAstLiteralString,
                                         CYP_AST_LITERAL_STRING,
                                         target->line, target->column);
                            lstr->value = pstrdup(lc->and_labels[ai]);
                            cypher_ast_list_append(&rl->labels,
                                (CypherAstNode *) lstr);
                        }
                    }
                    cypher_ast_list_append(target_list,
                                           (CypherAstNode *) rl);
                }
                else
                {
                    CypherAstRemoveProperty *rp;
                    rp = MAKE_AST(CypherAstRemoveProperty,
                                  CYP_AST_REMOVE_PROPERTY,
                                  target->line, target->column);
                    rp->target = target;
                    cypher_ast_list_append(target_list,
                                           (CypherAstNode *) rp);
                }

                if (!parser_match(p, CYP_TOK_COMMA))
                    break;
            }
        }
        else
        {
            parser_error(p, "Expected SET or REMOVE after ON CREATE/MATCH");
            return NULL;
        }
    }

    return (CypherAstNode *) merge;
}

static CypherAstNode *
parse_delete(CypherParser *p, bool detach)
{
    CypherAstDelete *del;
    CypherToken tok;
    CypherAstNode *expr;

    tok = parser_peek(p);
    del = MAKE_AST(CypherAstDelete, CYP_AST_DELETE, tok.line, tok.column);
    del->detach = detach;
    cypher_ast_list_init(&del->exprs);

    expr = parse_expr(p);
    if (p->had_error)
        return NULL;
    cypher_ast_list_append(&del->exprs, expr);

    while (parser_match(p, CYP_TOK_COMMA))
    {
        expr = parse_expr(p);
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&del->exprs, expr);
    }

    return (CypherAstNode *) del;
}

static CypherAstNode *
parse_set(CypherParser *p)
{
    CypherAstSet *set;
    CypherToken tok;
    CypherAstNode *target;

    tok = parser_peek(p);
    set = MAKE_AST(CypherAstSet, CYP_AST_SET, tok.line, tok.column);
    cypher_ast_list_init(&set->items);

    /* Parse SET items: each is "expr = expr" or "n:Label" */
    for (;;)
    {
        CypherAstNode *value;
        CypherAstSetProperty *sp;

        target = parse_expr(p);
        if (p->had_error)
            return NULL;

        /* Check for = assignment or += merge */
        if (parser_match(p, CYP_TOK_EQ))
        {
            value = parse_expr(p);
            if (p->had_error)
                return NULL;

            sp = MAKE_AST(CypherAstSetProperty, CYP_AST_SET_PROPERTY,
                          target->line, target->column);
            sp->target = target;
            sp->value = value;
            cypher_ast_list_append(&set->items, (CypherAstNode *) sp);
        }
        else if (parser_match(p, CYP_TOK_PLUS_EQ))
        {
            /* SET n += {map} — property merge.
             * Target must be a variable (Ident), value must be a map.
             * Creates a SetProperty with is_merge=true. */
            value = parse_expr(p);
            if (p->had_error)
                return NULL;

            sp = MAKE_AST(CypherAstSetProperty, CYP_AST_SET_PROPERTY,
                          target->line, target->column);
            sp->target = target;
            sp->value = value;
            sp->is_merge = true;
            cypher_ast_list_append(&set->items, (CypherAstNode *) sp);
        }
        else if (target->tag == CYP_AST_LABEL_CHECK)
        {
            /* SET n:Label    → SET_LABELS with one label
             * SET n:A:B      → single LABEL_CHECK with label="A",
             *                  and_labels=["B"] (parse_postfix flattens).
             * SET n :A :B    → likewise (whitespace is irrelevant). */
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) target;
            CypherAstSetLabels *sl;

            if (lc->expr == NULL || lc->expr->tag != CYP_AST_IDENT)
            {
                parser_error(p, "SET label requires a variable, e.g. SET n:Label");
                return NULL;
            }

            sl = MAKE_AST(CypherAstSetLabels, CYP_AST_SET_LABELS,
                          target->line, target->column);
            sl->variable = ((CypherAstIdent *) lc->expr)->name;
            cypher_ast_list_init(&sl->labels);

            /* Primary label first, then and_labels in source order */
            {
                CypherAstLiteralString *lstr =
                    MAKE_AST(CypherAstLiteralString,
                             CYP_AST_LITERAL_STRING,
                             target->line, target->column);
                lstr->value = pstrdup(lc->label);
                cypher_ast_list_append(&sl->labels, (CypherAstNode *) lstr);
            }
            {
                int i;
                for (i = 0; i < lc->and_label_count; i++)
                {
                    CypherAstLiteralString *lstr =
                        MAKE_AST(CypherAstLiteralString,
                                 CYP_AST_LITERAL_STRING,
                                 target->line, target->column);
                    lstr->value = pstrdup(lc->and_labels[i]);
                    cypher_ast_list_append(&sl->labels,
                        (CypherAstNode *) lstr);
                }
            }
            cypher_ast_list_append(&set->items, (CypherAstNode *) sl);
        }
        else
        {
            /* parse_expr may have consumed '=' as BinOp(=, n.prop, val).
             * The planner handles this case in plan_set. */
            cypher_ast_list_append(&set->items, target);
        }

        if (!parser_match(p, CYP_TOK_COMMA))
            break;
    }

    return (CypherAstNode *) set;
}

static CypherAstNode *
parse_remove(CypherParser *p)
{
    CypherAstRemove *rem;
    CypherToken tok;
    CypherAstNode *target;

    tok = parser_peek(p);
    rem = MAKE_AST(CypherAstRemove, CYP_AST_REMOVE, tok.line, tok.column);
    cypher_ast_list_init(&rem->items);

    /* REMOVE n.prop or REMOVE n:Label */
    for (;;)
    {
        CypherAstRemoveProperty *rp;

        target = parse_expr(p);
        if (p->had_error)
            return NULL;

        if (target->tag == CYP_AST_LABEL_CHECK)
        {
            /* REMOVE n:Label or n:A:B */
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) target;
            CypherAstRemoveLabels *rl;

            if (lc->expr->tag != CYP_AST_IDENT)
            {
                parser_error(p, "REMOVE label requires a variable, e.g. REMOVE n:Label");
                return NULL;
            }

            rl = MAKE_AST(CypherAstRemoveLabels, CYP_AST_REMOVE_LABELS,
                          target->line, target->column);
            rl->variable = ((CypherAstIdent *) lc->expr)->name;
            cypher_ast_list_init(&rl->labels);
            {
                CypherAstLiteralString *lstr;
                lstr = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                target->line, target->column);
                lstr->value = pstrdup(lc->label);
                cypher_ast_list_append(&rl->labels, (CypherAstNode *) lstr);
            }
            {
                int i;
                for (i = 0; i < lc->and_label_count; i++)
                {
                    CypherAstLiteralString *lstr =
                        MAKE_AST(CypherAstLiteralString,
                                 CYP_AST_LITERAL_STRING,
                                 target->line, target->column);
                    lstr->value = pstrdup(lc->and_labels[i]);
                    cypher_ast_list_append(&rl->labels,
                        (CypherAstNode *) lstr);
                }
            }
            cypher_ast_list_append(&rem->items, (CypherAstNode *) rl);
        }
        else
        {
            rp = MAKE_AST(CypherAstRemoveProperty, CYP_AST_REMOVE_PROPERTY,
                           target->line, target->column);
            rp->target = target;
            cypher_ast_list_append(&rem->items, (CypherAstNode *) rp);
        }

        if (!parser_match(p, CYP_TOK_COMMA))
            break;
    }

    return (CypherAstNode *) rem;
}

static CypherAstNode *
parse_unwind(CypherParser *p)
{
    CypherAstUnwind *uw;
    CypherToken tok;
    CypherToken alias_tok;

    tok = parser_peek(p);
    uw = MAKE_AST(CypherAstUnwind, CYP_AST_UNWIND, tok.line, tok.column);

    uw->expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    parser_expect(p, CYP_TOK_AS);
    if (p->had_error)
        return NULL;

    alias_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    uw->alias = ident_value(alias_tok);

    return (CypherAstNode *) uw;
}

/* LOAD CSV [WITH HEADERS] FROM 'url' AS var */
static CypherAstNode *
parse_load_csv(CypherParser *p)
{
    CypherAstLoadCsv *lc;
    CypherToken tok;
    CypherToken ident_tok;
    CypherToken alias_tok;
    char *ident_name;

    tok = parser_peek(p);
    lc = MAKE_AST(CypherAstLoadCsv, CYP_AST_LOAD_CSV, tok.line, tok.column);
    lc->with_headers = false;

    /* Expect: CSV (context-sensitive identifier) */
    ident_tok = parser_expect(p, CYP_TOK_IDENT);
    if (p->had_error)
        return NULL;
    ident_name = ident_value(ident_tok);
    if (pg_strcasecmp(ident_name, "csv") != 0)
    {
        parser_error(p, "expected CSV after LOAD");
        return NULL;
    }

    /* Optional: WITH HEADERS */
    if (parser_check(p, CYP_TOK_WITH))
    {
        parser_next(p);  /* consume WITH */
        ident_tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error)
            return NULL;
        ident_name = ident_value(ident_tok);
        if (pg_strcasecmp(ident_name, "headers") != 0)
        {
            parser_error(p, "expected HEADERS after WITH in LOAD CSV");
            return NULL;
        }
        lc->with_headers = true;
    }

    /* Expect: FROM (context-sensitive identifier) */
    ident_tok = parser_expect(p, CYP_TOK_IDENT);
    if (p->had_error)
        return NULL;
    ident_name = ident_value(ident_tok);
    if (pg_strcasecmp(ident_name, "from") != 0)
    {
        parser_error(p, "expected FROM in LOAD CSV");
        return NULL;
    }

    /* Parse URL/path expression */
    lc->url_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* Expect: AS */
    parser_expect(p, CYP_TOK_AS);
    if (p->had_error)
        return NULL;

    /* Parse alias variable */
    alias_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    lc->alias = ident_value(alias_tok);

    /* Optional: NULL 'string' (null string value) */
    lc->null_string = NULL;
    if (parser_check(p, CYP_TOK_NULL_LIT))
    {
        CypherToken str_tok;

        parser_next(p);  /* consume NULL */
        str_tok = parser_expect(p, CYP_TOK_STRING_LIT);
        if (p->had_error)
            return NULL;
        lc->null_string = string_lit_value(str_tok);
    }

    return (CypherAstNode *) lc;
}

/* LOAD JSONL FROM 'path' AS var */
static CypherAstNode *
parse_load_jsonl(CypherParser *p)
{
    CypherAstLoadJsonl *lj;
    CypherToken tok;
    CypherToken ident_tok;
    CypherToken alias_tok;
    char *ident_name;

    tok = parser_peek(p);
    lj = MAKE_AST(CypherAstLoadJsonl, CYP_AST_LOAD_JSONL, tok.line, tok.column);

    /* Consume JSONL identifier */
    ident_tok = parser_expect(p, CYP_TOK_IDENT);
    if (p->had_error)
        return NULL;
    ident_name = ident_value(ident_tok);
    if (pg_strcasecmp(ident_name, "jsonl") != 0)
    {
        parser_error(p, "expected JSONL after LOAD");
        return NULL;
    }

    /* Expect: FROM (context-sensitive identifier) */
    ident_tok = parser_expect(p, CYP_TOK_IDENT);
    if (p->had_error)
        return NULL;
    ident_name = ident_value(ident_tok);
    if (pg_strcasecmp(ident_name, "from") != 0)
    {
        parser_error(p, "expected FROM in LOAD JSONL");
        return NULL;
    }

    /* Parse path expression */
    lj->path_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* Expect: AS */
    parser_expect(p, CYP_TOK_AS);
    if (p->had_error)
        return NULL;

    /* Parse alias variable */
    alias_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    lj->alias = ident_value(alias_tok);

    return (CypherAstNode *) lj;
}

/* CALL procedure(args) YIELD col1, col2 */
static CypherAstNode *
parse_call(CypherParser *p)
{
    CypherAstCall *call;
    CypherToken tok;
    StringInfoData name_buf;
    StringInfoData shown_buf;
    int yield_cap = 4;

    tok = parser_peek(p);

    /* CALL { ... } subquery block */
    if (tok.type == CYP_TOK_LBRACE)
    {
        CypherAstCallSubquery *csq;
        CypherAstNode *inner;

        parser_next(p);  /* consume { */
        csq = MAKE_AST(CypherAstCallSubquery, CYP_AST_CALL_SUBQUERY,
                        tok.line, tok.column);

        /* Use parse_query() to handle UNION ALL inside CALL {} */
        p->clause_depth++;
        inner = parse_query(p);
        p->clause_depth--;
        if (p->had_error) return NULL;

        csq->inner_query = inner;
        csq->in_transactions = false;
        csq->batch_size = 0;
        csq->on_error = CYP_ON_ERROR_FAIL;
        csq->report_status = false;
        csq->status_var = NULL;

        parser_expect(p, CYP_TOK_RBRACE);
        if (p->had_error) return NULL;

        /* Optional: IN TRANSACTIONS [OF n ROWS] [ON ERROR ...] [REPORT STATUS] */
        {
            CypherToken peek = parser_peek(p);
            if (peek.type == CYP_TOK_IN ||
                (peek.type == CYP_TOK_IDENT &&
                 pg_strcasecmp(token_to_string(peek), "in") == 0))
            {
                char *text;
                parser_next(p);  /* consume IN */

                /* Expect TRANSACTIONS */
                peek = parser_peek(p);
                text = token_to_string(peek);
                if (peek.type != CYP_TOK_IDENT ||
                    pg_strcasecmp(text, "transactions") != 0)
                {
                    pfree(text);
                    parser_error(p, "Expected TRANSACTIONS after IN");
                    return NULL;
                }
                pfree(text);
                parser_next(p);  /* consume TRANSACTIONS */
                csq->in_transactions = true;
                csq->batch_size = 1000;  /* default batch size */

                /* Optional: OF n ROWS */
                peek = parser_peek(p);
                if (peek.type == CYP_TOK_IDENT)
                {
                    text = token_to_string(peek);
                    if (pg_strcasecmp(text, "of") == 0)
                    {
                        CypherToken num_tok;
                        pfree(text);
                        parser_next(p);  /* consume OF */

                        num_tok = parser_expect(p, CYP_TOK_INTEGER_LIT);
                        if (p->had_error) return NULL;
                        csq->batch_size = atoi(token_to_string(num_tok));
                        if (csq->batch_size <= 0)
                            csq->batch_size = 1000;

                        /* Expect ROWS, or ROW (OF 1 ROW) */
                        peek = parser_peek(p);
                        text = token_to_string(peek);
                        if (peek.type == CYP_TOK_IDENT &&
                            (pg_strcasecmp(text, "rows") == 0 ||
                             pg_strcasecmp(text, "row") == 0))
                        {
                            parser_next(p);  /* consume ROWS */
                        }
                        pfree(text);
                    }
                    else
                        pfree(text);
                }

                /* Optional: ON ERROR CONTINUE|BREAK|FAIL */
                peek = parser_peek(p);
                if (peek.type == CYP_TOK_ON ||
                    (peek.type == CYP_TOK_IDENT &&
                     pg_strcasecmp(token_to_string(peek), "on") == 0))
                    {
                        char *err_text;
                        parser_next(p);  /* consume ON */

                        /* Expect ERROR */
                        peek = parser_peek(p);
                        err_text = token_to_string(peek);
                        if (peek.type != CYP_TOK_IDENT ||
                            pg_strcasecmp(err_text, "error") != 0)
                        {
                            pfree(err_text);
                            parser_error(p, "Expected ERROR after ON");
                            return NULL;
                        }
                        pfree(err_text);
                        parser_next(p);  /* consume ERROR */

                        /* Expect CONTINUE|BREAK|FAIL */
                        peek = parser_peek(p);
                        err_text = token_to_string(peek);
                        if (pg_strcasecmp(err_text, "continue") == 0)
                            csq->on_error = CYP_ON_ERROR_CONTINUE;
                        else if (pg_strcasecmp(err_text, "break") == 0)
                            csq->on_error = CYP_ON_ERROR_BREAK;
                        else if (pg_strcasecmp(err_text, "fail") == 0)
                            csq->on_error = CYP_ON_ERROR_FAIL;
                        else
                        {
                            pfree(err_text);
                            parser_error(p, "Expected CONTINUE, BREAK, or FAIL after ON ERROR");
                            return NULL;
                        }
                        pfree(err_text);
                        parser_next(p);  /* consume mode keyword */
                    }

                /* Optional: REPORT STATUS */
                peek = parser_peek(p);
                if (peek.type == CYP_TOK_IDENT)
                {
                    text = token_to_string(peek);
                    if (pg_strcasecmp(text, "report") == 0)
                    {
                        char *stat_text;
                        pfree(text);
                        parser_next(p);  /* consume REPORT */

                        peek = parser_peek(p);
                        stat_text = token_to_string(peek);
                        if (peek.type == CYP_TOK_IDENT &&
                            pg_strcasecmp(stat_text, "status") == 0)
                        {
                            CypherToken var_tok;

                            parser_next(p);  /* consume STATUS */
                            csq->report_status = true;
                            /* REPORT STATUS AS <variable>: a status map per
                             * row, under ON ERROR CONTINUE or BREAK alone,
                             * as in Neo4j. */
                            if (!parser_match(p, CYP_TOK_AS))
                            {
                                pfree(stat_text);
                                parser_error(p, "Expected AS <variable> after REPORT STATUS");
                                return NULL;
                            }
                            var_tok = parser_expect_ident_or_keyword(p);
                            if (p->had_error)
                            {
                                pfree(stat_text);
                                return NULL;
                            }
                            csq->status_var = pstrdup(ident_value(var_tok));
                            if (csq->on_error != CYP_ON_ERROR_CONTINUE &&
                                csq->on_error != CYP_ON_ERROR_BREAK)
                            {
                                pfree(stat_text);
                                parser_error(p, "REPORT STATUS can only be used when specifying "
                                                "ON ERROR CONTINUE or ON ERROR BREAK");
                                return NULL;
                            }
                        }
                        pfree(stat_text);
                    }
                    else
                        pfree(text);
                }
            }
        }

        return (CypherAstNode *) csq;
    }

    call = MAKE_AST(CypherAstCall, CYP_AST_CALL, tok.line, tok.column);
    cypher_ast_list_init(&call->args);
    call->yield_items = NULL;
    call->yield_count = 0;

    /* Parse procedure name: ident.ident -> ident_ident (dots to underscores).
     * Segments after the namespace accept keyword tokens — APOC names use
     * reserved words as components (apoc.coll.union, apoc.do.when). */
    initStringInfo(&name_buf);
    initStringInfo(&shown_buf);
    {
        CypherToken name_tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        appendStringInfoString(&name_buf, ident_value(name_tok));
        appendStringInfoString(&shown_buf, ident_value(name_tok));
    }
    while (parser_match(p, CYP_TOK_DOT))
    {
        CypherToken part_tok = parser_expect_ident_or_keyword(p);
        if (p->had_error) return NULL;
        appendStringInfoChar(&name_buf, '_');
        appendStringInfoString(&name_buf, ident_value(part_tok));
        appendStringInfoChar(&shown_buf, '.');
        appendStringInfoString(&shown_buf, ident_value(part_tok));
    }
    /* Procedure names are case-insensitive (Neo4j semantics); the
     * registered SQL functions are lowercase.  Fold here so the
     * existence check and the quoted invocation both hit them. */
    {
        char *c;
        for (c = name_buf.data; *c; c++)
            if (*c >= 'A' && *c <= 'Z')
                *c = (char) (*c - 'A' + 'a');
    }
    call->procedure_name = pstrdup(name_buf.data);
    pfree(name_buf.data);
    /* The name as written, for what a message tells the caller. */
    call->display_name = shown_buf.data;

    /* Parse argument list — Cypher allows `CALL proc.name` without
     * parens (zero-arg implicit form, Call1 [13]). */
    if (parser_match(p, CYP_TOK_LPAREN))
    {
        if (!parser_match(p, CYP_TOK_RPAREN))
        {
            do {
                CypherAstNode *arg = parse_expr(p);
                if (p->had_error) return NULL;
                cypher_ast_list_append(&call->args, arg);
            } while (parser_match(p, CYP_TOK_COMMA));

            parser_expect(p, CYP_TOK_RPAREN);
            if (p->had_error) return NULL;
        }
    }

    /* Parse optional YIELD clause:
     *   YIELD *                     — wildcard, yield all output columns
     *   YIELD col [AS alias] [, ...] — explicit list with optional aliases
     */
    call->yield_aliases = NULL;
    call->yield_star = false;
    if (parser_match(p, CYP_TOK_YIELD))
    {
        /* YIELD * — must be standalone (no other items) */
        if (parser_match(p, CYP_TOK_STAR))
        {
            call->yield_star = true;
        }
        else
        {
            call->yield_items = palloc(yield_cap * sizeof(char *));
            call->yield_aliases = palloc(yield_cap * sizeof(char *));
            do {
                CypherToken col_tok = parser_expect_name(p);
                if (p->had_error) return NULL;

                if (call->yield_count >= yield_cap)
                {
                    if (yield_cap > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("too many YIELD items")));
                    yield_cap *= 2;
                    call->yield_items = repalloc(call->yield_items,
                                                  yield_cap * sizeof(char *));
                    call->yield_aliases = repalloc(call->yield_aliases,
                                                   yield_cap * sizeof(char *));
                }
                call->yield_items[call->yield_count] = ident_value(col_tok);
                call->yield_aliases[call->yield_count] = NULL;

                /* Optional AS alias */
                if (parser_match(p, CYP_TOK_AS))
                {
                    CypherToken alias_tok = parser_expect_name(p);
                    if (p->had_error) return NULL;
                    call->yield_aliases[call->yield_count] =
                        ident_value(alias_tok);
                }
                call->yield_count++;
            } while (parser_match(p, CYP_TOK_COMMA));
        }
    }

    return (CypherAstNode *) call;
}

/* ============================================================================
 * Pattern Parsing
 * ============================================================================ */

static CypherAstNode *
parse_pattern(CypherParser *p)
{
    CypherAstPattern *pat;
    CypherToken tok;
    CypherAstNode *path;

    tok = parser_peek(p);
    pat = MAKE_AST(CypherAstPattern, CYP_AST_PATTERN, tok.line, tok.column);
    cypher_ast_list_init(&pat->paths);

    path = parse_pattern_path(p);
    if (p->had_error)
        return NULL;
    cypher_ast_list_append(&pat->paths, path);

    while (parser_match(p, CYP_TOK_COMMA))
    {
        path = parse_pattern_path(p);
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&pat->paths, path);
    }

    return (CypherAstNode *) pat;
}

/* left AND right, either of which may be NULL */
static CypherAstNode *
conjoin_where(CypherAstNode *left, CypherAstNode *right)
{
    CypherAstBinaryOp *op;

    if (left == NULL)
        return right;
    if (right == NULL)
        return left;
    op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP,
                  left->line, left->column);
    op->op = CYP_OP_AND;
    op->left = left;
    op->right = right;
    return (CypherAstNode *) op;
}

/*
 * The inline WHERE of each node and relationship in `pattern` (a pattern,
 * or one path) moves into *where: the WHERE of the MATCH, subquery or
 * pattern comprehension the pattern belongs to, ahead of what that WHERE
 * says.  It is the only place an inline predicate is applied, so it holds
 * in every position of every pattern alike; nothing downstream reads one.
 *
 *   - A node's is a conjunct of that WHERE as written: (n:L WHERE pred)
 *     is (n:L) ... WHERE pred, wherever n stands in the path.
 *   - A single relationship's likewise: -[r:T WHERE pred]-> is -[r:T]->
 *     ... WHERE pred.
 *   - A quantified relationship's holds for each relationship of the
 *     walk: all(r IN r WHERE pred), the quantifier's r -- the one
 *     relationship -- shadowing the walk's list inside pred.  An
 *     anonymous walk is named for it (_anon_w_N, hidden like the
 *     planner's _anon_ names).  The quantifier is marked from_pattern:
 *     under a path selector it is part of the pattern and applies before
 *     the selection, where the clause's own WHERE applies after.
 *
 * shortestPath() and allShortestPaths() walk a variable-length
 * relationship, which takes no predicate (Neo4j refuses it there too);
 * their end nodes take one.
 *
 * *hoisted_out (when asked for) receives the conjunction hoisted, a
 * subtree of the new *where: a MATCH keeps it as pattern_where, the part
 * of its WHERE that applies before a path selector.
 */
static void
hoist_pattern_wheres(CypherParser *p, CypherAstNode *pattern,
                     CypherAstNode **where, CypherAstNode **hoisted_out)
{
    CypherAstNode *one[1];
    CypherAstNode **paths;
    int         npaths;
    int         pi;
    CypherAstNode *hoisted = NULL;

    if (pattern == NULL)
        return;
    if (pattern->tag == CYP_AST_PATTERN)
    {
        paths = ((CypherAstPattern *) pattern)->paths.items;
        npaths = ((CypherAstPattern *) pattern)->paths.count;
    }
    else if (pattern->tag == CYP_AST_PATTERN_PATH)
    {
        one[0] = pattern;
        paths = one;
        npaths = 1;
    }
    else
        return;

    for (pi = 0; pi < npaths; pi++)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) paths[pi];
        int         ei;

        if (pp == NULL || pp->base.tag != CYP_AST_PATTERN_PATH)
            continue;
        for (ei = 0; ei < pp->elements.count; ei++)
        {
            CypherAstRelPattern *rp;
            CypherAstNode *pred;

            if (pp->elements.items[ei] == NULL)
                continue;
            if (pp->elements.items[ei]->tag == CYP_AST_NODE_PATTERN)
            {
                CypherAstNodePattern *np =
                    (CypherAstNodePattern *) pp->elements.items[ei];

                if (np->inline_where != NULL)
                {
                    hoisted = conjoin_where(hoisted, np->inline_where);
                    np->inline_where = NULL;
                }
                continue;
            }
            if (pp->elements.items[ei]->tag != CYP_AST_REL_PATTERN)
                continue;
            rp = (CypherAstRelPattern *) pp->elements.items[ei];
            if (rp->inline_where == NULL)
                continue;
            if (pp->shortest_wrapper != CYP_SHORTEST_NONE)
            {
                parser_error(p, "Relationship pattern predicates are not "
                             "supported for variable-length relationships.");
                return;
            }

            pred = rp->inline_where;
            if (rp->var_length)
            {
                CypherAstQuantifiedExpr *qe;
                CypherAstIdent *walk;

                if (rp->variable == NULL)
                    rp->variable = psprintf("_anon_w_%d", p->walk_names++);
                walk = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                pred->line, pred->column);
                walk->name = pstrdup(rp->variable);
                qe = MAKE_AST(CypherAstQuantifiedExpr,
                              CYP_AST_QUANTIFIED_EXPR,
                              pred->line, pred->column);
                qe->quantifier = pstrdup("all");
                qe->variable = pstrdup(rp->variable);
                qe->list_expr = (CypherAstNode *) walk;
                qe->where_expr = pred;
                qe->from_pattern = true;
                pred = (CypherAstNode *) qe;
            }
            rp->inline_where = NULL;
            hoisted = conjoin_where(hoisted, pred);
        }
    }
    *where = conjoin_where(hoisted, *where);
    if (hoisted_out != NULL)
        *hoisted_out = hoisted;
}

/* Whether the next token is the given identifier word (any case). */
static bool
parser_check_word(CypherParser *p, const char *word)
{
    CypherToken tok = parser_peek(p);
    char       *text;
    bool        same;

    if (tok.type != CYP_TOK_IDENT)
        return false;
    text = token_to_string(tok);
    same = pg_strcasecmp(text, word) == 0;
    pfree(text);
    return same;
}

/*
 * A GQL path selector, before a MATCH pattern or after `p =` in one:
 *
 *   ANY SHORTEST    ALL SHORTEST    SHORTEST k    SHORTEST [k] GROUP(S)
 *   ANY [k]         ALL
 *
 * each but GROUP(S) optionally followed by PATH or PATHS.  It maps onto
 * the shortest modes the plan has: ANY and ANY k are ANY SHORTEST and
 * SHORTEST k (any k paths may be the shortest ones), SHORTEST 1 GROUPS
 * is ALL SHORTEST (every path of the least length), and ALL selects
 * nothing.  SHORTEST k GROUPS for k > 1 -- every path of the k least
 * lengths -- has no plan and is refused by name.  A bare SHORTEST is ANY
 * SHORTEST.  Returns whether a selector was read; when none starts here
 * nothing is consumed and *mode is left alone.
 */
static bool
parse_path_selector(CypherParser *p, CypherShortestMode *mode, int *k)
{
    CypherLexer saved = p->lexer;

    if (parser_check_word(p, "any"))
    {
        parser_next(p);
        if (parser_match(p, CYP_TOK_SHORTEST))
        {
            *mode = CYP_SHORTEST_ANY;
            *k = 1;
        }
        else if (parser_check(p, CYP_TOK_INTEGER_LIT))
        {
            int         n = (int) parser_next(p).value.int_val;

            *mode = (n == 1) ? CYP_SHORTEST_ANY : CYP_SHORTEST_K;
            *k = n;
        }
        else if (parser_check(p, CYP_TOK_LPAREN) ||
                 parser_check_word(p, "path") ||
                 parser_check_word(p, "paths"))
        {
            *mode = CYP_SHORTEST_ANY;
            *k = 1;
        }
        else
        {
            p->lexer = saved;   /* `any` names something else */
            return false;
        }
    }
    else if (parser_check(p, CYP_TOK_ALL))
    {
        parser_next(p);
        if (parser_match(p, CYP_TOK_SHORTEST))
        {
            *mode = CYP_SHORTEST_ALL;
            *k = 0;
        }
        else if (parser_check(p, CYP_TOK_LPAREN) ||
                 parser_check_word(p, "path") ||
                 parser_check_word(p, "paths"))
        {
            *mode = CYP_SHORTEST_NONE;      /* every path: no selection */
            *k = 0;
        }
        else
        {
            p->lexer = saved;
            return false;
        }
    }
    else if (parser_match(p, CYP_TOK_SHORTEST))
    {
        int         n = -1;

        if (parser_check(p, CYP_TOK_INTEGER_LIT))
            n = (int) parser_next(p).value.int_val;
        if (parser_check_word(p, "group") || parser_check_word(p, "groups"))
        {
            parser_next(p);
            if (n > 1 || n == 0)
            {
                parser_error(p, psprintf("SHORTEST %d GROUPS is not supported: "
                                         "only SHORTEST 1 GROUPS (every "
                                         "shortest path) is", n));
                return false;
            }
            *mode = CYP_SHORTEST_ALL;
            *k = 0;
            return true;
        }
        if (n >= 0)
        {
            *mode = CYP_SHORTEST_K;
            *k = n;
        }
        else
        {
            *mode = CYP_SHORTEST_ANY;
            *k = 1;
        }
    }
    else
        return false;

    if (parser_check_word(p, "path") || parser_check_word(p, "paths"))
        parser_next(p);
    return true;
}

/*
 * A GQL quantifier after a relationship: + (one or more), * (zero or
 * more), {n}, {m,n}, {,n} or {m,}.  It sets the relationship's
 * variable-length fields as Cypher's *m..n form writes them -- -[:T]->{1,3}
 * is -[:T*1..3]->, + is *1.., * is *0.., {n} is *n -- so both plan alike.
 * Returns whether a quantifier was read.
 */
static bool
parse_rel_quantifier(CypherParser *p, CypherAstRelPattern *rp)
{
    CypherToken qtok = parser_peek(p);
    int         lo = -1;
    int         hi = -1;    /* -1: no upper bound */
    bool        exact = false;
    CypherAstLiteralInt *bound;

    if (parser_match(p, CYP_TOK_PLUS))
        lo = 1;
    else if (parser_match(p, CYP_TOK_STAR))
        lo = 0;
    else if (parser_match(p, CYP_TOK_LBRACE))
    {
        if (parser_check(p, CYP_TOK_INTEGER_LIT))
            lo = (int) parser_next(p).value.int_val;
        if (parser_match(p, CYP_TOK_COMMA))
        {
            if (lo < 0)
                lo = 0;
            if (parser_check(p, CYP_TOK_INTEGER_LIT))
                hi = (int) parser_next(p).value.int_val;
        }
        else if (lo >= 0)
        {
            exact = true;
            hi = lo;
        }
        else
        {
            parser_error(p, "Expected an integer or ',' in a quantifier");
            return false;
        }
        parser_expect(p, CYP_TOK_RBRACE);
        if (p->had_error)
            return false;
        if (hi == 0)
        {
            parser_error(p, "A quantifier for a path pattern must not be "
                         "limited by 0");
            return false;
        }
        if (hi > 0 && lo > hi)
        {
            parser_error(p, "A quantifier for a path pattern must not have a "
                         "lower bound which exceeds its upper bound");
            return false;
        }
    }
    else
        return false;

    if (rp->var_length)
    {
        parser_error(p, "Mixing variable-length relationships ('-[*]-') with "
                     "quantified relationships ('()-->*()') is not allowed");
        return false;
    }
    if (rp->sample_limit > 0)
    {
        parser_error(p, "LIMIT in a variable-length relationship pattern is "
                     "not supported");
        return false;
    }

    rp->var_length = true;
    bound = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                     qtok.line, qtok.column);
    bound->value = lo;
    rp->min_hops = (CypherAstNode *) bound;
    rp->has_dotdot = !exact;
    if (!exact && hi > 0)
    {
        bound = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                         qtok.line, qtok.column);
        bound->value = hi;
        rp->max_hops = (CypherAstNode *) bound;
    }
    return true;
}

/* Whether a quantified path pattern -- ((...)) -- starts here. */
static bool
at_quantified_path_pattern(CypherParser *p)
{
    CypherLexer saved = p->lexer;
    bool        found;

    if (!parser_check(p, CYP_TOK_LPAREN))
        return false;
    parser_next(p);
    found = parser_check(p, CYP_TOK_LPAREN);
    p->lexer = saved;
    return found;
}

/* An anonymous node pattern, (), standing at a quantified path pattern's
 * end where none is written. */
static CypherAstNode *
make_anonymous_node(CypherToken tok)
{
    CypherAstNodePattern *np;

    np = MAKE_AST(CypherAstNodePattern, CYP_AST_NODE_PATTERN,
                  tok.line, tok.column);
    cypher_ast_list_init(&np->labels);
    cypher_ast_list_init(&np->label_or_groups);
    return (CypherAstNode *) np;
}

static bool
node_is_bare(CypherAstNode *node)
{
    CypherAstNodePattern *np = (CypherAstNodePattern *) node;

    return np->variable == NULL && np->labels.count == 0 &&
        np->label_or_groups.count == 0 && np->properties == NULL &&
        np->inline_where == NULL;
}

/*
 * ((node)-[rel]-(node)) quantifier: a quantified path pattern.  The plan
 * walks one as a variable-length relationship, so this takes a single
 * relationship between two anonymous, bare nodes -- (()-[:T]->())+ is
 * -[:T]->+ -- and returns that relationship, quantified.  Any other form
 * (named or labelled inner nodes, a WHERE, more relationships) binds or
 * filters the nodes inside each repetition, which no plan here does: it
 * is refused, naming it.
 */
static CypherAstNode *
parse_quantified_path_pattern(CypherParser *p)
{
    CypherLexer start = p->lexer;
    CypherAstNode *left;
    CypherAstNode *rel;
    CypherAstNode *right;

    parser_expect(p, CYP_TOK_LPAREN);
    if (p->had_error)
        return NULL;
    left = parse_node_pattern(p);
    if (p->had_error)
        return NULL;
    if (!parser_check(p, CYP_TOK_DASH) && !parser_check(p, CYP_TOK_ARROW_LEFT))
    {
        parser_error(p, "Expected a relationship in a quantified path pattern");
        return NULL;
    }
    rel = parse_rel_pattern(p);
    if (p->had_error)
        return NULL;
    right = parse_node_pattern(p);
    if (p->had_error)
        return NULL;

    if (!parser_check(p, CYP_TOK_RPAREN) || !node_is_bare(left) ||
        !node_is_bare(right) || ((CypherAstRelPattern *) rel)->var_length)
    {
        p->lexer = start;
        parser_error(p, "A quantified path pattern is supported only as "
                     "(()-[...]-()) with one relationship between anonymous "
                     "nodes and no WHERE; write it as a quantified "
                     "relationship, -[...]->{m,n}");
        return NULL;
    }
    parser_next(p);     /* the closing ) */

    if (!parse_rel_quantifier(p, (CypherAstRelPattern *) rel))
    {
        if (!p->had_error)
            parser_error(p, "A parenthesized path pattern needs a quantifier "
                         "(+, *, {n}, {m,n})");
        return NULL;
    }
    return rel;
}

static CypherAstNode *
parse_pattern_path(CypherParser *p)
{
    CypherAstPatternPath *path;
    CypherToken tok;
    CypherAstNode *node;
    CypherAstNode *rel;
    bool wrapper_open = false;
    CypherShortestMode shortest_wrapper = CYP_SHORTEST_NONE;
    bool        allow_selector = p->allow_path_selector;

    /* patterns nested in this one (an inline WHERE's) take no selector */
    p->allow_path_selector = false;

    tok = parser_peek(p);
    path = MAKE_AST(CypherAstPatternPath, CYP_AST_PATTERN_PATH, tok.line, tok.column);
    path->variable = NULL;
    path->shortest_wrapper = CYP_SHORTEST_NONE;
    path->selector = CYP_SHORTEST_NONE;
    path->selector_k = 0;
    cypher_ast_list_init(&path->elements);

    /* Check for named path variable: ident = (pattern) */
    if (parser_check_name(p, path_var_follow, lengthof(path_var_follow)))
    {
        /* Save lexer state for backtracking */
        CypherLexer saved = p->lexer;
        CypherToken ident_tok = parser_next(p);

        if (parser_match(p, CYP_TOK_EQ))
        {
            CypherLexer at = p->lexer;

            /* Found "ident = " prefix — this is a named path */
            path->variable = ident_value(ident_tok);

            /* MATCH p = SHORTEST 2 (...): the selector after `p =` */
            if (parse_path_selector(p, &path->selector, &path->selector_k) &&
                !allow_selector)
            {
                p->lexer = at;
                parser_error(p, psprintf("Invalid input '%s': a path selector "
                                         "is allowed only in a MATCH pattern",
                                         token_to_string(parser_peek(p))));
                return NULL;
            }
            if (p->had_error)
                return NULL;
        }
        else
        {
            /* Not a named path — restore lexer to before IDENT */
            p->lexer = saved;
        }
    }

    /* Cypher's (and Neo4j's) wrapper: shortestPath((pattern)) /
     * allShortestPaths((pattern)).  Parse as a pattern with a
     * shortest_wrapper flag; planner / runtime treat it like the GQL
     * `MATCH ANY SHORTEST` / `MATCH ALL SHORTEST` quantifier on the
     * containing MATCH. */
    if (parser_check(p, CYP_TOK_IDENT))
    {
        CypherLexer saved = p->lexer;
        CypherToken fn_tok = parser_next(p);
        char *name = token_to_string(fn_tok);
        if (pg_strcasecmp(name, "shortestPath") == 0 ||
            pg_strcasecmp(name, "allShortestPaths") == 0)
        {
            if (parser_match(p, CYP_TOK_LPAREN))
            {
                if (path->selector != CYP_SHORTEST_NONE)
                {
                    parser_error(p, "A path selector cannot be combined with "
                                 "shortestPath() or allShortestPaths()");
                    pfree(name);
                    return NULL;
                }
                shortest_wrapper = (pg_strcasecmp(name, "shortestPath") == 0)
                    ? CYP_SHORTEST_ANY : CYP_SHORTEST_ALL;
                wrapper_open = true;
            }
            else
            {
                /* IDENT wasn't followed by '(' — not a wrapper, restore. */
                p->lexer = saved;
            }
        }
        else
        {
            /* Not a wrapper, restore. */
            p->lexer = saved;
        }
        pfree(name);
    }

    /* A node, then relationships and nodes in turn.  A quantified path
     * pattern, ((...))+, stands for a relationship
     * (parse_quantified_path_pattern); the nodes beside it are its ends,
     * anonymous where none is written. */
    if (at_quantified_path_pattern(p))
        node = make_anonymous_node(parser_peek(p));
    else
        node = parse_node_pattern(p);
    if (p->had_error)
        return NULL;
    cypher_ast_list_append(&path->elements, node);

    for (;;)
    {
        bool        quantified;

        if (parser_check(p, CYP_TOK_DASH) || parser_check(p, CYP_TOK_ARROW_LEFT))
        {
            quantified = false;
            rel = parse_rel_pattern(p);
        }
        else if (at_quantified_path_pattern(p))
        {
            quantified = true;
            rel = parse_quantified_path_pattern(p);
        }
        else
            break;
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&path->elements, rel);

        /* a relationship ends at a node; a quantified path pattern may end
         * at the next one, or at nothing written */
        if (quantified &&
            (!parser_check(p, CYP_TOK_LPAREN) || at_quantified_path_pattern(p)))
            node = make_anonymous_node(parser_peek(p));
        else
            node = parse_node_pattern(p);
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&path->elements, node);
    }

    if (wrapper_open)
    {
        parser_expect(p, CYP_TOK_RPAREN);
        if (p->had_error)
            return NULL;
        path->shortest_wrapper = shortest_wrapper;
    }

    p->allow_path_selector = allow_selector;
    return (CypherAstNode *) path;
}

static CypherAstNode *
parse_node_pattern(CypherParser *p)
{
    CypherAstNodePattern *np;
    CypherToken tok;

    tok = parser_peek(p);
    parser_expect(p, CYP_TOK_LPAREN);
    if (p->had_error)
        return NULL;

    np = MAKE_AST(CypherAstNodePattern, CYP_AST_NODE_PATTERN, tok.line, tok.column);
    np->variable = NULL;
    cypher_ast_list_init(&np->labels);
    cypher_ast_list_init(&np->label_or_groups);
    np->properties = NULL;
    np->inline_where = NULL;

    /* Optional variable name */
    if (parser_check_name(p, node_var_follow, lengthof(node_var_follow)))
    {
        CypherToken var_tok = parser_next(p);
        np->variable = ident_value(var_tok);
    }

    /* Optional labels: :Label1:Label2 or :L1&L2|L3
     *
     * Grammar (after initial colon):
     *   label_expr     -> and_group ('|' and_group)*
     *   and_group      -> label (('&' | ':') label)*
     *   label          -> IDENT
     *
     * When no '|' is used, labels go into np->labels (AND semantics).
     * When '|' is used, all labels go into np->label_or_groups (DNF). */
    if (parser_match(p, CYP_TOK_COLON))
    {
        CypherToken label_tok;
        CypherAstLiteralString *label_node;
        CypherAstLiteralList *current_group;
        bool has_or = false;

        /* Start first AND-group */
        current_group = MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST,
                                 tok.line, tok.column);
        cypher_ast_list_init(&current_group->elements);

        /* First label: optional ! prefix for negation, % prefix for a
         * wildcard (both GQL) */
        {
            bool negated = false;
            bool wildcard = false;
            if (parser_match(p, CYP_TOK_EXCL))
                negated = true;
            if (parser_match(p, CYP_TOK_PERCENT))
                wildcard = true;

            label_tok = parser_expect_ident_or_keyword(p);
            if (p->had_error)
                return NULL;

            label_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                  label_tok.line, label_tok.column);
            if (negated)
            {
                /* Store with ! prefix for planner to interpret as NOT */
                char *raw = ident_value(label_tok);
                label_node->value = psprintf("!%s", raw);
                pfree(raw);
            }
            else if (wildcard)
            {
                /* Store with % prefix for planner to interpret as LIKE */
                char *raw = ident_value(label_tok);
                label_node->value = psprintf("%%%s", raw);
                pfree(raw);
            }
            else
            {
                label_node->value = ident_value(label_tok);
            }
        }
        cypher_ast_list_append(&current_group->elements, (CypherAstNode *) label_node);

        /* Continue: &Label (AND), |Label (OR new group), :Label (AND, the
         * older Cypher spelling) */
        for (;;)
        {
            if (parser_match(p, CYP_TOK_AMP))
            {
                /* & means AND: add to current group */
                bool neg = parser_match(p, CYP_TOK_EXCL);
                bool wc = parser_match(p, CYP_TOK_PERCENT);
                label_tok = parser_expect_ident_or_keyword(p);
                if (p->had_error)
                    return NULL;
                label_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                      label_tok.line, label_tok.column);
                {
                    char *raw = ident_value(label_tok);
                    if (neg)
                        label_node->value = psprintf("!%s", raw);
                    else if (wc)
                        label_node->value = psprintf("%%%s", raw);
                    else
                        label_node->value = raw;
                    if (neg || wc) pfree(raw);
                }
                cypher_ast_list_append(&current_group->elements, (CypherAstNode *) label_node);
            }
            else if (parser_match(p, CYP_TOK_PIPE))
            {
                /* | means OR: finish current group, start new one */
                has_or = true;
                cypher_ast_list_append(&np->label_or_groups,
                                       (CypherAstNode *) current_group);

                current_group = MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST,
                                         tok.line, tok.column);
                cypher_ast_list_init(&current_group->elements);

                /* Allow optional colon after pipe: :A|:B */
                parser_match(p, CYP_TOK_COLON);

                {
                    bool neg = parser_match(p, CYP_TOK_EXCL);
                    bool wc = parser_match(p, CYP_TOK_PERCENT);
                    label_tok = parser_expect_ident_or_keyword(p);
                    if (p->had_error)
                        return NULL;
                    label_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                          label_tok.line, label_tok.column);
                    {
                        char *raw = ident_value(label_tok);
                        if (neg)
                            label_node->value = psprintf("!%s", raw);
                        else if (wc)
                            label_node->value = psprintf("%%%s", raw);
                        else
                            label_node->value = raw;
                        if (neg || wc) pfree(raw);
                    }
                }
                cypher_ast_list_append(&current_group->elements, (CypherAstNode *) label_node);
            }
            else if (parser_match(p, CYP_TOK_COLON))
            {
                /* The older Cypher colon separator: :A:B means AND */
                bool neg = parser_match(p, CYP_TOK_EXCL);
                bool wc = parser_match(p, CYP_TOK_PERCENT);
                label_tok = parser_expect_ident_or_keyword(p);
                if (p->had_error)
                    return NULL;
                label_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                      label_tok.line, label_tok.column);
                {
                    char *raw = ident_value(label_tok);
                    if (neg)
                        label_node->value = psprintf("!%s", raw);
                    else if (wc)
                        label_node->value = psprintf("%%%s", raw);
                    else
                        label_node->value = raw;
                    if (neg || wc) pfree(raw);
                }
                cypher_ast_list_append(&current_group->elements, (CypherAstNode *) label_node);
            }
            else
            {
                break;
            }
        }

        if (has_or)
        {
            /* Finish last OR group */
            cypher_ast_list_append(&np->label_or_groups,
                                   (CypherAstNode *) current_group);
        }
        else
        {
            /* No OR: copy the group's labels into the flat labels list, each
             * name once: (:A:A) is (:A), and a node created from the pattern
             * must not store the label twice. */
            int i, j;

            for (i = 0; i < current_group->elements.count; i++)
            {
                CypherAstLiteralString *lbl =
                    (CypherAstLiteralString *)current_group->elements.items[i];

                /* A statement can name very many labels, and each is
                 * compared with all before it. */
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < np->labels.count; j++)
                    if (strcmp(((CypherAstLiteralString *)np->labels.items[j])->value,
                               lbl->value) == 0)
                        break;
                if (j == np->labels.count)
                    cypher_ast_list_append(&np->labels, (CypherAstNode *)lbl);
            }
        }
    }

    /* Optional properties: {key: value, ...} */
    if (parser_check(p, CYP_TOK_LBRACE))
    {
        np->properties = parse_map_literal(p);
        if (p->had_error)
            return NULL;
    }

    /* GQL inline WHERE: (n:Label WHERE expr).  The clause, subquery or
     * comprehension owning the pattern takes it into its WHERE
     * (hoist_pattern_wheres). */
    if (parser_match(p, CYP_TOK_WHERE) || parser_match(p, CYP_TOK_FILTER))
    {
        np->inline_where = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    parser_expect(p, CYP_TOK_RPAREN);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) np;
}

static CypherAstNode *
parse_rel_pattern(CypherParser *p)
{
    CypherAstRelPattern *rp;
    CypherToken tok;
    bool left_arrow = false;

    tok = parser_peek(p);
    rp = MAKE_AST(CypherAstRelPattern, CYP_AST_REL_PATTERN, tok.line, tok.column);
    rp->variable = NULL;
    cypher_ast_list_init(&rp->types);
    rp->direction = CYP_REL_BOTH;
    rp->min_hops = NULL;
    rp->max_hops = NULL;
    rp->var_length = false;
    rp->properties = NULL;
    rp->use_dfs = false;
    rp->sample_limit = 0;
    rp->path_semantics = CYP_PATH_TRAIL;  /* default: no repeated edges */
    rp->inline_where = NULL;

    /* Left arrow: <- or just - */
    if (parser_match(p, CYP_TOK_ARROW_LEFT))
        left_arrow = true;
    else
        parser_expect(p, CYP_TOK_DASH);

    if (p->had_error)
        return NULL;

    /* Optional bracket section: [var:TYPE*min..max {props}] */
    if (parser_match(p, CYP_TOK_LBRACKET))
    {
        /* Optional variable */
        if (parser_check_name(p, rel_var_follow, lengthof(rel_var_follow)))
        {
            CypherToken var_tok = parser_next(p);
            rp->variable = ident_value(var_tok);
        }

        /* Optional type: :TYPE or :TYPE1|TYPE2 */
        if (parser_match(p, CYP_TOK_COLON))
        {
            CypherToken type_tok;
            CypherAstLiteralString *type_node;

            type_tok = parser_expect_ident_or_keyword(p);
            if (p->had_error)
                return NULL;

            type_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                 type_tok.line, type_tok.column);
            type_node->value = ident_value(type_tok);
            cypher_ast_list_append(&rp->types, (CypherAstNode *) type_node);

            /* Multiple types: |TYPE2|TYPE3  or  |:TYPE2|:TYPE3 */
            while (parser_match(p, CYP_TOK_PIPE))
            {
                /* Allow optional colon after pipe (both :T1|T2 and :T1|:T2) */
                parser_match(p, CYP_TOK_COLON);

                type_tok = parser_expect_ident_or_keyword(p);
                if (p->had_error)
                    return NULL;

                type_node = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                                     type_tok.line, type_tok.column);
                type_node->value = ident_value(type_tok);
                /* A type named twice is one type.  Kept once here, the list
                 * is a set for every reader: one that walks a store band or
                 * adds a count for each entry would take the repeated type
                 * twice. */
                {
                    int seen;

                    for (seen = 0; seen < rp->types.count; seen++)
                        if (strcmp(((CypherAstLiteralString *)rp->types.items[seen])->value,
                                   type_node->value) == 0)
                            break;
                    if (seen < rp->types.count)
                        continue;
                }
                cypher_ast_list_append(&rp->types, (CypherAstNode *) type_node);
            }
        }

        /* Variable-length: *[dfs|bfs]min..max */
        if (parser_match(p, CYP_TOK_STAR))
        {
            rp->var_length = true;

            /* Optional traversal strategy: *dfs or *bfs
             * Handles both *dfs 1..3 (space) and *dfs1..3 (no space).
             * When no space, the lexer produces IDENT "dfs1" — the
             * trailing digits are extracted as min_hops. */
            if (parser_check(p, CYP_TOK_IDENT))
            {
                char *kw = token_to_string(parser_peek(p));
                size_t kwlen = strlen(kw);
                bool is_dfs = (kwlen >= 3 && pg_strncasecmp(kw, "dfs", 3) == 0);
                bool is_bfs = (kwlen >= 3 && pg_strncasecmp(kw, "bfs", 3) == 0);

                if (is_dfs || is_bfs)
                {
                    CypherToken strat_tok = parser_next(p);
                    rp->use_dfs = is_dfs;

                    /* Check for trailing digits: "dfs1" → min_hops = 1 */
                    if (kwlen > 3 && kw[3] >= '0' && kw[3] <= '9')
                    {
                        CypherAstLiteralInt *min_node;
                        min_node = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                                            strat_tok.line, strat_tok.column);
                        min_node->value = atoi(kw + 3);
                        rp->min_hops = (CypherAstNode *) min_node;
                    }
                }
                pfree(kw);
            }

            /* Optional GQL path semantics: TRAIL, WALK, ACYCLIC, SIMPLE
             * Syntax: *TRAIL 1..5  or  *1..5 TRAIL  or  *WALK */
            if (parser_check(p, CYP_TOK_TRAIL))
            {
                parser_next(p);
                rp->path_semantics = CYP_PATH_TRAIL;
            }
            else if (parser_check(p, CYP_TOK_WALK))
            {
                parser_next(p);
                rp->path_semantics = CYP_PATH_WALK;
            }
            else if (parser_check(p, CYP_TOK_ACYCLIC))
            {
                parser_next(p);
                rp->path_semantics = CYP_PATH_ACYCLIC;
            }
            else if (parser_check(p, CYP_TOK_SIMPLE))
            {
                parser_next(p);
                rp->path_semantics = CYP_PATH_SIMPLE;
            }

            /* Optional min (only if not already set by *dfs1 pattern) */
            if (rp->min_hops == NULL && parser_check(p, CYP_TOK_INTEGER_LIT))
            {
                CypherToken min_tok = parser_next(p);
                CypherAstLiteralInt *min_node;

                min_node = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                                    min_tok.line, min_tok.column);
                min_node->value = min_tok.value.int_val;
                rp->min_hops = (CypherAstNode *) min_node;
            }

            /* Optional ..max */
            if (parser_match(p, CYP_TOK_DOTDOT))
            {
                rp->has_dotdot = true;
                if (parser_check(p, CYP_TOK_INTEGER_LIT))
                {
                    CypherToken max_tok = parser_next(p);
                    CypherAstLiteralInt *max_node;

                    max_node = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                                        max_tok.line, max_tok.column);
                    max_node->value = max_tok.value.int_val;
                    rp->max_hops = (CypherAstNode *) max_node;
                }
            }
        }

        /* Optional inline LIMIT for per-source-node sampling.
         * Syntax: -[e LIMIT 10]-> or -[:TYPE LIMIT 5]-> */
        if (parser_match(p, CYP_TOK_LIMIT))
        {
            CypherToken limit_tok;

            limit_tok = parser_expect(p, CYP_TOK_INTEGER_LIT);
            if (p->had_error)
                return NULL;
            rp->sample_limit = (int) limit_tok.value.int_val;
            if (rp->sample_limit <= 0)
            {
                parser_error(p, "LIMIT in relationship pattern must be a positive integer");
                return NULL;
            }
            /* A per-source sample has no defined meaning on a walk (per
             * source, per depth or per path): refuse it rather than
             * return every path. */
            if (rp->var_length)
            {
                parser_error(p, "LIMIT in a variable-length relationship pattern is not supported");
                return NULL;
            }
        }

        /* Optional properties */
        if (parser_check(p, CYP_TOK_LBRACE))
        {
            rp->properties = parse_map_literal(p);
            if (p->had_error)
                return NULL;
        }

        /* GQL inline WHERE, after the properties: -[r:T {k: v} WHERE
         * pred]->.  A quantifier after the brackets makes it hold for
         * each relationship of the walk (hoist_pattern_wheres); a
         * variable length written inside them (*m..n) takes none, as in
         * Neo4j. */
        if (parser_check(p, CYP_TOK_WHERE))
        {
            if (rp->var_length)
            {
                parser_error(p, "Relationship pattern predicates are not "
                             "supported for variable-length relationships.");
                return NULL;
            }
            parser_next(p);
            rp->inline_where = parse_expr(p);
            if (p->had_error)
                return NULL;
        }

        parser_expect(p, CYP_TOK_RBRACKET);
        if (p->had_error)
            return NULL;
    }

    /* Right part: -> or - */
    if (parser_match(p, CYP_TOK_ARROW_RIGHT))
    {
        if (left_arrow)
            rp->direction = CYP_REL_BOTH;
        else
            rp->direction = CYP_REL_RIGHT;
    }
    else
    {
        parser_expect(p, CYP_TOK_DASH);
        if (p->had_error)
            return NULL;

        if (left_arrow)
            rp->direction = CYP_REL_LEFT;
        else
            rp->direction = CYP_REL_BOTH;
    }

    /* GQL quantified relationship: -[:T]->+, -[:T]->{1,3} */
    parse_rel_quantifier(p, rp);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) rp;
}

/* ============================================================================
 * Expression Parsing (Precedence Climbing)
 * ============================================================================ */

static CypherAstNode *
parse_expr(CypherParser *p)
{
    return parse_or_expr(p);
}

static CypherAstNode *
parse_or_expr(CypherParser *p)
{
    CypherAstNode *left = parse_xor_expr(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_OR))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_xor_expr(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_OR;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

static CypherAstNode *
parse_xor_expr(CypherParser *p)
{
    CypherAstNode *left = parse_and_expr(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_XOR))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_and_expr(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_XOR;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

static CypherAstNode *
parse_and_expr(CypherParser *p)
{
    CypherAstNode *left = parse_not_expr(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_AND))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_not_expr(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_AND;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

/* See parse_unary_depth for why an explicit depth cap is needed in
 * addition to check_stack_depth — large per-frame size means the
 * kernel guard-page trips before PG's runtime check can fire. */
#define CYP_MAX_NOT_CHAIN 256

static CypherAstNode *
parse_not_expr_depth(CypherParser *p, int depth)
{
    if (depth >= CYP_MAX_NOT_CHAIN)
    {
        parser_error(p, "NOT operator chain too deep");
        return NULL;
    }
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (parser_check(p, CYP_TOK_NOT) &&
        !keyword_is_operand_name(p, parser_peek(p)))
    {
        CypherAstUnaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *operand = parse_not_expr_depth(p, depth + 1);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, tok.line, tok.column);
        op->op = CYP_UNARY_NOT;
        op->operand = operand;
        return (CypherAstNode *) op;
    }

    return parse_comparison(p);
}

/* Public entry point — preserves existing callers (parse_and_expr). */
static CypherAstNode *
parse_not_expr(CypherParser *p)
{
    return parse_not_expr_depth(p, 0);
}

/* Apply IS [NOT] NULL / IS [NOT] :: TYPE / IS [NOT] NORMALIZED / IN
 * predicates to the given operand, returning the wrapped AST when one
 * applies (else the operand unchanged).  Each call consumes at most
 * ONE postfix predicate; chained `a IS NOT NULL IS NOT NULL` works
 * via repeated application when the parser loops. */
static CypherAstNode *
parse_postfix_predicates(CypherParser *p, CypherAstNode *operand)
{
    if (parser_check(p, CYP_TOK_IS))
    {
        CypherAstUnaryOp *op;
        CypherToken tok = parser_next(p);
        bool is_not = parser_match(p, CYP_TOK_NOT);

        /* IS [NOT] :: TYPE */
        if (parser_match(p, CYP_TOK_DOUBLECOLON))
        {
            CypherToken type_tok = parser_next(p);
            char *type_name;
            if (type_tok.type != CYP_TOK_IDENT &&
                type_tok.type != CYP_TOK_NULL_LIT)
            {
                parser_error(p, "expected type name after ::");
                return NULL;
            }
            type_name = pnstrdup(type_tok.start, type_tok.length);
            op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP,
                          tok.line, tok.column);
            op->op = is_not ? CYP_UNARY_IS_NOT_TYPE : CYP_UNARY_IS_TYPE;
            op->operand = operand;
            op->type_name = type_name;
            return (CypherAstNode *) op;
        }

        /* IS [NOT] NORMALIZED */
        if (parser_check(p, CYP_TOK_IDENT) &&
            parser_peek(p).length == 10 &&
            pg_strncasecmp(parser_peek(p).start, "normalized", 10) == 0)
        {
            parser_next(p);
            op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP,
                          tok.line, tok.column);
            op->op = is_not ? CYP_UNARY_IS_NOT_NORMALIZED
                            : CYP_UNARY_IS_NORMALIZED;
            op->operand = operand;
            op->type_name = NULL;
            return (CypherAstNode *) op;
        }

        parser_expect(p, CYP_TOK_NULL_LIT);
        if (p->had_error)
            return NULL;
        op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP,
                      tok.line, tok.column);
        op->op = is_not ? CYP_UNARY_IS_NOT_NULL : CYP_UNARY_IS_NULL;
        op->operand = operand;
        op->type_name = NULL;
        return (CypherAstNode *) op;
    }
    if (parser_check(p, CYP_TOK_IN))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_addition(p);
        if (p->had_error)
            return NULL;
        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP,
                      tok.line, tok.column);
        op->op = CYP_OP_IN;
        op->left = operand;
        op->right = right;
        return (CypherAstNode *) op;
    }
    /* NOT IN sugar.  Two-token lookahead: snapshot the lexer state, try
     * to consume NOT then IN; if the IN doesn't follow, restore so the
     * outer parser sees an unconsumed NOT (which it handles via
     * parse_not_expr as a Boolean negation).  Without this lookahead,
     * `WHERE x NOT IN [...]` would parse `x` then bail because there's
     * no operator between `x` and `NOT`. */
    if (parser_check(p, CYP_TOK_NOT))
    {
        CypherLexer  saved_lexer = p->lexer;
        CypherToken  not_tok     = parser_next(p);
        if (parser_check(p, CYP_TOK_IN))
        {
            CypherAstBinaryOp *in_op;
            CypherAstUnaryOp  *not_op;
            CypherAstNode     *right;
            parser_next(p);                  /* consume IN */
            right = parse_addition(p);
            if (p->had_error)
                return NULL;
            in_op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP,
                             not_tok.line, not_tok.column);
            in_op->op = CYP_OP_IN;
            in_op->left = operand;
            in_op->right = right;
            not_op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP,
                              not_tok.line, not_tok.column);
            not_op->op = CYP_UNARY_NOT;
            not_op->operand = (CypherAstNode *) in_op;
            return (CypherAstNode *) not_op;
        }
        /* Not followed by IN — restore lexer so caller can re-handle. */
        p->lexer = saved_lexer;
    }
    return operand;
}

static CypherAstNode *
parse_comparison(CypherParser *p)
{
    CypherAstNode *left = parse_addition(p);
    CypherAstNode *result = NULL;
    CypherAstNode *prev_right = NULL;

    if (p->had_error)
        return NULL;

    /* Postfix predicates on the LHS bind tighter than comparisons:
     * `a IS NULL = b` -> `(a IS NULL) = b`. */
    left = parse_postfix_predicates(p, left);
    if (p->had_error)
        return NULL;

    /* Comparison operators.  Cypher allows chained comparisons:
     *   1 < x < 10  ==  1 < x AND x < 10
     *   a = b = c   ==  a = b AND b = c
     * Build a left-folded AND of pairwise BinOps and reuse the
     * middle expression's *parsed AST* on both sides.  This relies on
     * the parser producing side-effect-free Cypher expressions;
     * shared AST nodes are evaluated twice but produce the same
     * value.  ($x and pdb_sql() in the middle would be evaluated
     * twice — same as Postgres BETWEEN.) */
    /* IS [NOT] NULL / IS [NOT] :: TYPE / IN have higher precedence
     * than = / != / < / > etc. in Cypher.  The TCK precedence tests
     * spell `false = true IS NULL` and expect it to parse as
     * `false = (true IS NULL)`.  Each operand of a comparison is
     * captured through parse_postfix_predicates() so the
     * IS / IN attaches to the immediate operand, not the whole
     * comparison expression. */
    while (parser_check(p, CYP_TOK_EQ) || parser_check(p, CYP_TOK_NEQ) ||
           parser_check(p, CYP_TOK_LT) || parser_check(p, CYP_TOK_GT) ||
           parser_check(p, CYP_TOK_LTE) || parser_check(p, CYP_TOK_GTE) ||
           parser_check(p, CYP_TOK_REGEX_MATCH))
    {
        CypherAstBinaryOp *op;
        CypherBinOp bin_op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right;
        CypherAstNode *cmp_left;

        switch (tok.type)
        {
            case CYP_TOK_EQ:          bin_op = CYP_OP_EQ; break;
            case CYP_TOK_NEQ:         bin_op = CYP_OP_NEQ; break;
            case CYP_TOK_LT:          bin_op = CYP_OP_LT; break;
            case CYP_TOK_GT:          bin_op = CYP_OP_GT; break;
            case CYP_TOK_LTE:         bin_op = CYP_OP_LTE; break;
            case CYP_TOK_GTE:         bin_op = CYP_OP_GTE; break;
            case CYP_TOK_REGEX_MATCH: bin_op = CYP_OP_REGEX_MATCH; break;
            default:                  bin_op = CYP_OP_EQ; break;
        }

        right = parse_addition(p);
        if (p->had_error)
            return NULL;
        /* Postfix predicates on the right operand bind tighter than
         * the comparison: `a = b IS NULL` -> `a = (b IS NULL)`.  Same
         * for `IN`.  A single trailing IS/IN is absorbed here. */
        right = parse_postfix_predicates(p, right);
        if (p->had_error)
            return NULL;

        /* For the second-and-later comparisons, the left side is the
         * previous right (the chained "middle" expression). */
        cmp_left = (result == NULL) ? left : prev_right;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = bin_op;
        op->left = cmp_left;
        op->right = right;

        if (result == NULL)
            result = (CypherAstNode *) op;
        else
        {
            CypherAstBinaryOp *and_op = MAKE_AST(CypherAstBinaryOp,
                CYP_AST_BINARY_OP, tok.line, tok.column);
            and_op->op = CYP_OP_AND;
            and_op->left = result;
            and_op->right = (CypherAstNode *) op;
            result = (CypherAstNode *) and_op;
        }
        prev_right = right;
    }
    if (result != NULL)
        return result;
    /* No comparison operator was seen — `left` already had postfix
     * predicates applied above (IS NULL / IN), so just return it. */

    /* STARTS WITH */
    if (parser_check(p, CYP_TOK_STARTS))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right;

        /* Expect "WITH" as identifier (not the WITH keyword since the lexer
         * recognizes WITH as CYP_TOK_WITH keyword) */
        if (!parser_match(p, CYP_TOK_WITH))
        {
            parser_error(p, "Expected WITH after STARTS");
            return NULL;
        }

        right = parse_addition(p);
        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_STARTS_WITH;
        op->left = left;
        op->right = right;
        return (CypherAstNode *) op;
    }

    /* ENDS WITH */
    if (parser_check(p, CYP_TOK_ENDS))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right;

        if (!parser_match(p, CYP_TOK_WITH))
        {
            parser_error(p, "Expected WITH after ENDS");
            return NULL;
        }

        right = parse_addition(p);
        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_ENDS_WITH;
        op->left = left;
        op->right = right;
        return (CypherAstNode *) op;
    }

    /* CONTAINS */
    if (parser_check(p, CYP_TOK_CONTAINS))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_addition(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_CONTAINS;
        op->left = left;
        op->right = right;
        return (CypherAstNode *) op;
    }

    return left;
}

static CypherAstNode *
parse_addition(CypherParser *p)
{
    CypherAstNode *left = parse_multiplication(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_PLUS) || parser_check(p, CYP_TOK_DASH) ||
           parser_check(p, CYP_TOK_PIPE_PIPE))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherBinOp bin_op;

        if (tok.type == CYP_TOK_PLUS)
            bin_op = CYP_OP_ADD;
        else if (tok.type == CYP_TOK_DASH)
            bin_op = CYP_OP_SUB;
        else
            bin_op = CYP_OP_CONCAT;
        CypherAstNode *right = parse_multiplication(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = bin_op;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

static CypherAstNode *
parse_multiplication(CypherParser *p)
{
    CypherAstNode *left = parse_power(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_STAR) || parser_check(p, CYP_TOK_SLASH) ||
           parser_check(p, CYP_TOK_PERCENT))
    {
        CypherAstBinaryOp *op;
        CypherBinOp bin_op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right;

        switch (tok.type)
        {
            case CYP_TOK_STAR:    bin_op = CYP_OP_MUL; break;
            case CYP_TOK_SLASH:   bin_op = CYP_OP_DIV; break;
            case CYP_TOK_PERCENT: bin_op = CYP_OP_MOD; break;
            default:              bin_op = CYP_OP_MUL; break;
        }

        right = parse_power(p);
        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = bin_op;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

static CypherAstNode *
parse_power(CypherParser *p)
{
    /* `^` is left-associative per openCypher TCK Precedence2 [3]:
     *   4 ^ (3+2) ^ 3 = (4^5)^3 = 1073741824.0
     * Left-fold on a loop. */
    CypherAstNode *left = parse_unary(p);

    if (p->had_error)
        return NULL;

    while (parser_check(p, CYP_TOK_CARET))
    {
        CypherAstBinaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *right = parse_unary(p);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP, tok.line, tok.column);
        op->op = CYP_OP_POW;
        op->left = left;
        op->right = right;
        left = (CypherAstNode *) op;
    }

    return left;
}

/* Hard cap on unary-operator chain depth.  parse_unary recurses
 * directly into itself on consecutive `+`/`-` and each frame is large,
 * so a long chain can overrun the stack in a function prologue *before*
 * check_stack_depth can fire, because the kernel's guard page is
 * touched first.  Cap the
 * chain length explicitly; legitimate queries never have more than a
 * handful of consecutive unary operators. */
#define CYP_MAX_UNARY_CHAIN 256

static CypherAstNode *
parse_unary_depth(CypherParser *p, int depth)
{
    /* Both checks: the depth cap (cheap, deterministic) and
     * check_stack_depth (the general guard, which fires in time when
     * the frames are smaller). */
    if (depth >= CYP_MAX_UNARY_CHAIN)
    {
        parser_error(p, "Unary operator chain too deep");
        return NULL;
    }
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    if (parser_check(p, CYP_TOK_DASH))
    {
        CypherAstUnaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *operand = parse_unary_depth(p, depth + 1);

        if (p->had_error)
            return NULL;

        /*
         * Fold -<integer_literal> at parse time to produce negative ints,
         * when the negation fits: INT64_MIN (itself a folded literal, as in
         * --9223372036854775808) has no negation in int64, and stays an
         * operation for the evaluator.
         */
        if (operand->tag == CYP_AST_LITERAL_INT &&
            ((CypherAstLiteralInt *) operand)->value != INT64_MIN)
        {
            CypherAstLiteralInt *lit = (CypherAstLiteralInt *) operand;
            lit->value = -lit->value;
            return operand;
        }

        /* Fold -<integer literal> to INT64_MIN.  The lexer turns an
         * integer literal too large for int64 into a float flagged
         * int_overflow, so -9223372036854775808 arrives as the negation
         * of such a float.  Only that flag folds, and only when the
         * source text is INT64_MIN's magnitude (in any base); any other
         * overflowed literal (e.g. 9223372036854775809) stays a float for
         * the analyzer to refuse as IntegerOverflow.  A literal written
         * as a float, -9223372036854775808.0, is a Float and never folds. */
        if (operand->tag == CYP_AST_LITERAL_FLOAT)
        {
            CypherAstLiteralFloat *flit = (CypherAstLiteralFloat *) operand;
            bool fold_ok = false;

            if (flit->int_overflow)
            {
                static const char int_min_str[] = "9223372036854775808";
                if (flit->source_text != NULL &&
                    flit->source_len == (int) sizeof(int_min_str) - 1 &&
                    memcmp(flit->source_text, int_min_str,
                           sizeof(int_min_str) - 1) == 0)
                    fold_ok = true;
                /* Accept hex (0x8000000000000000), octal
                 * (0o1000000000000000000000), and binary
                 * (0b1000...0) representations of |INT_MIN| too. */
                else if (flit->source_text != NULL &&
                         flit->source_len > 2 &&
                         flit->source_text[0] == '0')
                {
                    char prefix = flit->source_text[1];
                    int base = 0;
                    if (prefix == 'x' || prefix == 'X') base = 16;
                    else if (prefix == 'o' || prefix == 'O') base = 8;
                    else if (prefix == 'b' || prefix == 'B') base = 2;
                    if (base != 0)
                    {
                        char *endp = NULL;
                        char buf[80];
                        int copy_len = flit->source_len - 2;
                        if (copy_len > 0 &&
                            copy_len < (int) sizeof(buf))
                        {
                            memcpy(buf, flit->source_text + 2, copy_len);
                            buf[copy_len] = '\0';
                            errno = 0;
                            uint64 v = strtoull(buf, &endp, base);
                            if (errno == 0 && endp != buf &&
                                v == (uint64) INT64_MIN)
                                fold_ok = true;
                        }
                    }
                }
            }

            if (fold_ok)
            {
                CypherAstLiteralInt *ilit;

                ilit = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                                operand->line, operand->column);
                ilit->value = INT64_MIN;
                return (CypherAstNode *) ilit;
            }
        }

        op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, tok.line, tok.column);
        op->op = CYP_UNARY_MINUS;
        op->operand = operand;
        return (CypherAstNode *) op;
    }

    if (parser_check(p, CYP_TOK_PLUS))
    {
        CypherAstUnaryOp *op;
        CypherToken tok = parser_next(p);
        CypherAstNode *operand = parse_unary_depth(p, depth + 1);

        if (p->had_error)
            return NULL;

        op = MAKE_AST(CypherAstUnaryOp, CYP_AST_UNARY_OP, tok.line, tok.column);
        op->op = CYP_UNARY_PLUS;
        op->operand = operand;
        return (CypherAstNode *) op;
    }

    return parse_postfix(p);
}

/* Public entry point — preserves existing callers (parse_power). */
static CypherAstNode *
parse_unary(CypherParser *p)
{
    return parse_unary_depth(p, 0);
}

static CypherAstNode *
parse_postfix(CypherParser *p)
{
    CypherToken head = parser_peek(p);
    CypherAstNode *expr = parse_primary(p);
    /* A map projection applies to a variable alone, as Neo4j's grammar
     * has it: directly after a bare name, never after a literal, a
     * property, a subscript, a parenthesised expression or another
     * projection. */
    bool        projectable;

    if (p->had_error)
        return NULL;
    projectable = expr != NULL && expr->tag == CYP_AST_IDENT &&
                  head.type != CYP_TOK_LPAREN;

    for (;;)
    {
        bool        at_variable = projectable;

        projectable = false;

        /* Property access: .name
         * The right-hand side accepts an IDENT or any keyword token
         * whose text looks like an identifier — so n.exists, n.end,
         * n.contains etc. work even though those are keywords in
         * other positions. */
        if (parser_check(p, CYP_TOK_DOT))
        {
            CypherAstPropAccess *pa;
            CypherToken tok = parser_next(p);
            CypherToken prop_tok = parser_peek(p);
            bool ident_like = false;
            if (prop_tok.type == CYP_TOK_IDENT)
                ident_like = true;
            else if (prop_tok.length > 0 &&
                     ((prop_tok.start[0] >= 'A' && prop_tok.start[0] <= 'Z') ||
                      (prop_tok.start[0] >= 'a' && prop_tok.start[0] <= 'z') ||
                      prop_tok.start[0] == '_' ||
                      prop_tok.start[0] == '`'))
                ident_like = true;
            if (!ident_like)
            {
                /* Fall back to canonical IDENT-required path so the
                 * existing parse-error message is produced. */
                prop_tok = parser_expect(p, CYP_TOK_IDENT);
                if (p->had_error)
                    return NULL;
            }
            else
            {
                parser_next(p);  /* consume the identifier-like token */
            }

            pa = MAKE_AST(CypherAstPropAccess, CYP_AST_PROP_ACCESS,
                          tok.line, tok.column);
            pa->expr = expr;
            pa->prop_name = ident_value(prop_tok);
            expr = (CypherAstNode *) pa;
            continue;
        }

        /* Subscript: expr[index] or slice expr[s..e] / expr[..e] / expr[s..] */
        if (parser_check(p, CYP_TOK_LBRACKET))
        {
            CypherToken tok = parser_next(p);
            CypherAstNode *first = NULL;
            bool had_first = false;

            /* [..end] form: leading DOTDOT, no start expression */
            if (!parser_check(p, CYP_TOK_DOTDOT))
            {
                first = parse_expr(p);
                if (p->had_error)
                    return NULL;
                had_first = true;
            }

            if (parser_check(p, CYP_TOK_DOTDOT))
            {
                CypherAstSlice *sl;
                CypherAstNode *end_expr = NULL;

                parser_next(p);  /* consume DOTDOT */

                /* [start..] form: trailing DOTDOT, no end expression */
                if (!parser_check(p, CYP_TOK_RBRACKET))
                {
                    end_expr = parse_expr(p);
                    if (p->had_error)
                        return NULL;
                }

                parser_expect(p, CYP_TOK_RBRACKET);
                if (p->had_error)
                    return NULL;

                sl = MAKE_AST(CypherAstSlice, CYP_AST_SLICE,
                              tok.line, tok.column);
                sl->expr = expr;
                sl->start = had_first ? first : NULL;
                sl->end = end_expr;
                expr = (CypherAstNode *) sl;
            }
            else
            {
                CypherAstSubscript *sub;

                parser_expect(p, CYP_TOK_RBRACKET);
                if (p->had_error)
                    return NULL;

                sub = MAKE_AST(CypherAstSubscript, CYP_AST_SUBSCRIPT,
                               tok.line, tok.column);
                sub->expr = expr;
                sub->index = first;
                expr = (CypherAstNode *) sub;
            }
            continue;
        }

        /* Map projection: variable { .prop, key: val } */
        if (at_variable && parser_check(p, CYP_TOK_LBRACE))
        {
            CypherToken brace_tok = parser_peek(p);
            expr = parse_map_projection(p, expr, brace_tok);
            if (p->had_error)
                return NULL;
            continue;
        }

        /* Type cast: expr::type (PostgreSQL-style) */
        if (parser_check(p, CYP_TOK_DOUBLECOLON))
        {
            CypherAstTypeCast *cast;
            CypherToken cast_tok = parser_next(p);
            CypherToken type_tok = parser_expect(p, CYP_TOK_IDENT);

            if (p->had_error)
                return NULL;

            cast = MAKE_AST(CypherAstTypeCast, CYP_AST_TYPE_CAST,
                            cast_tok.line, cast_tok.column);
            cast->expr = expr;
            cast->target_type = ident_value(type_tok);
            expr = (CypherAstNode *) cast;
            continue;
        }

        /* Label/type check: n:Label, n:A|B, n:A:B, or r:TYPE in WHERE
         * expressions.  Chained `:` (n:A:B) means AND — all required.
         * Pipe (n:A|B) means OR — any of them.  Mixed (n:A:B|C) treats
         * `|` as the lower-precedence boundary; AND-labels are collected
         * up to a pipe, then everything after is OR. */
        if (parser_check(p, CYP_TOK_COLON))
        {
            CypherAstLabelCheck *lc;
            CypherToken colon_tok = parser_next(p);
            CypherToken label_tok = parser_expect(p, CYP_TOK_IDENT);

            if (p->had_error)
                return NULL;

            lc = MAKE_AST(CypherAstLabelCheck, CYP_AST_LABEL_CHECK,
                          colon_tok.line, colon_tok.column);
            lc->expr = expr;
            lc->label = ident_value(label_tok);
            lc->or_labels = NULL;
            lc->or_label_count = 0;
            lc->and_labels = NULL;
            lc->and_label_count = 0;

            /* Collect chained AND labels: n:A:B:C */
            {
                int and_capacity = 0;
                while (parser_check(p, CYP_TOK_COLON))
                {
                    CypherToken next_tok;
                    parser_next(p);  /* consume `:` */
                    next_tok = parser_expect(p, CYP_TOK_IDENT);
                    if (p->had_error)
                        return NULL;

                    if (lc->and_label_count >= and_capacity)
                    {
                        char **new_labels;
                        and_capacity = and_capacity ? and_capacity * 2 : 4;
                        new_labels = palloc(and_capacity * sizeof(char *));
                        if (lc->and_labels)
                        {
                            memcpy(new_labels, lc->and_labels,
                                   lc->and_label_count * sizeof(char *));
                            pfree(lc->and_labels);
                        }
                        lc->and_labels = new_labels;
                    }
                    lc->and_labels[lc->and_label_count++] = ident_value(next_tok);
                }
            }

            /* Check for |Label OR alternatives: n:Movie|Person|Animal */
            if (parser_check(p, CYP_TOK_PIPE))
            {
                int capacity = 4;
                lc->or_labels = palloc(capacity * sizeof(char *));

                while (parser_match(p, CYP_TOK_PIPE))
                {
                    CypherToken alt_tok;
                    /* Allow optional colon after pipe: n:A|:B */
                    parser_match(p, CYP_TOK_COLON);
                    alt_tok = parser_expect(p, CYP_TOK_IDENT);
                    if (p->had_error)
                        return NULL;

                    if (lc->or_label_count >= capacity)
                    {
                        if (capacity > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("too many label alternatives")));
                        capacity *= 2;
                        char **new_labels = palloc(capacity * sizeof(char *));
                        memcpy(new_labels, lc->or_labels,
                               lc->or_label_count * sizeof(char *));
                        pfree(lc->or_labels);
                        lc->or_labels = new_labels;
                    }
                    lc->or_labels[lc->or_label_count++] = ident_value(alt_tok);
                }
            }

            expr = (CypherAstNode *) lc;
            continue;
        }

        break;
    }

    return expr;
}

static CypherAstNode *
parse_primary(CypherParser *p)
{
    CypherToken tok;

    /* Deep parenthesized expressions like RETURN (((...((1))...))) recurse
     * through parse_primary → parse_expr → parse_or_expr → ... → parse_primary.
     * Without this guard, a few thousand levels of nesting overflow the C
     * stack and crash the backend (a remote denial of service through
     * pdb_cypher).
     * check_stack_depth raises an ERROR before the stack runs out. */
    check_stack_depth();
    CHECK_FOR_INTERRUPTS();

    tok = parser_peek(p);
    if (keyword_is_operand_name(p, tok))
        tok.type = CYP_TOK_IDENT;   /* read by the identifier arm */

    switch (tok.type)
    {
        /* Integer literal */
        case CYP_TOK_INTEGER_LIT:
        {
            CypherAstLiteralInt *lit;

            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                           tok.line, tok.column);
            lit->value = tok.value.int_val;
            return (CypherAstNode *) lit;
        }

        /* Float literal */
        case CYP_TOK_FLOAT_LIT:
        {
            CypherAstLiteralFloat *lit;

            parser_next(p);

            /* An integer literal too large for int64 (the lexer set
             * int_overflow) becomes a float literal flagged
             * int_overflow, keeping its source text.  The unary-minus
             * fold turns -9223372036854775808 back into INT64_MIN; the
             * analyzer raises SyntaxError IntegerOverflow for any
             * flagged literal left. */
            if (tok.int_overflow)
            {
                /* Defer to the unary-minus arm to fold INT64_MIN. */
                lit = MAKE_AST(CypherAstLiteralFloat, CYP_AST_LITERAL_FLOAT,
                               tok.line, tok.column);
                lit->value = tok.value.float_val;
                lit->int_overflow = true;
                lit->source_text = tok.start;
                lit->source_len = tok.length;
                return (CypherAstNode *) lit;
            }

            lit = MAKE_AST(CypherAstLiteralFloat, CYP_AST_LITERAL_FLOAT,
                           tok.line, tok.column);
            lit->value = tok.value.float_val;
            /* the literal as written names an unaliased column (1e20,
             * not its digits), as Neo4j names it; copied, since the tree
             * can outlive the statement's text */
            lit->source_text = pnstrdup(tok.start, tok.length);
            lit->source_len = tok.length;
            return (CypherAstNode *) lit;
        }

        /* String literal */
        case CYP_TOK_STRING_LIT:
        {
            CypherAstLiteralString *lit;

            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                           tok.line, tok.column);
            lit->value = string_lit_value(tok);
            return (CypherAstNode *) lit;
        }

        /* Boolean literals */
        case CYP_TOK_TRUE:
        {
            CypherAstLiteralBool *lit;

            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralBool, CYP_AST_LITERAL_BOOL,
                           tok.line, tok.column);
            lit->value = true;
            return (CypherAstNode *) lit;
        }

        case CYP_TOK_FALSE:
        {
            CypherAstLiteralBool *lit;

            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralBool, CYP_AST_LITERAL_BOOL,
                           tok.line, tok.column);
            lit->value = false;
            return (CypherAstNode *) lit;
        }

        /* NULL literal */
        case CYP_TOK_NULL_LIT:
        {
            parser_next(p);
            return (CypherAstNode *) MAKE_AST(CypherAstNode, CYP_AST_LITERAL_NULL,
                                              tok.line, tok.column);
        }

        /* Parameter */
        case CYP_TOK_PARAM:
        {
            CypherAstParam *param;

            parser_next(p);
            param = MAKE_AST(CypherAstParam, CYP_AST_PARAM,
                             tok.line, tok.column);
            /* Strip the '$' prefix */
            param->name = palloc(tok.length);
            memcpy(param->name, tok.start + 1, tok.length - 1);
            param->name[tok.length - 1] = '\0';
            return (CypherAstNode *) param;
        }

        /* List literal */
        case CYP_TOK_LBRACKET:
            return parse_list_literal(p);

        /* Map literal */
        case CYP_TOK_LBRACE:
            return parse_map_literal(p);

        /* Parenthesized expression — or, in WHERE/predicate context,
         * a bare pattern predicate `(a)-[]->(b)` which Cypher 4 allowed
         * as shorthand for `EXISTS { (a)-[]->(b) }`.  Detect by trying
         * to parse a pattern_path and only commit if it matches a
         * pattern shape (node + at least one rel-node pair).  On
         * failure, restore the lexer and fall through to the
         * conventional parenthesized-expression path. */
        case CYP_TOK_LPAREN:
        {
            CypherAstNode *inner;
            CypherLexer saved = p->lexer;
            bool saved_err = p->had_error;
            char *saved_msg = p->error_msg;
            CypherToken paren_tok = parser_peek(p);
            CaseMemoEntry *seen = p->paren_memo
                ? hash_search(p->paren_memo, &paren_tok.start, HASH_FIND, NULL)
                : NULL;
            CypherAstNode *path_attempt = NULL;

            /* A parenthesis already read as an expression is not tried as
             * a pattern again (paren_memo). */
            if (seen == NULL || !seen->as_name)
                path_attempt = parse_pattern_path(p);

            if (!p->had_error && path_attempt != NULL &&
                path_attempt->tag == CYP_AST_PATTERN_PATH)
            {
                CypherAstPatternPath *pp =
                    (CypherAstPatternPath *) path_attempt;
                /* A bare pattern predicate is meaningful only when it
                 * has at least one relationship (node + rel + node).
                 * A solitary `(x)` should fall through to the
                 * parenthesized-expression path so things like
                 * `(a + b) * c` still work. */
                if (pp->elements.count >= 3)
                {
                    CypherAstExistsSubquery *exists;
                    CypherAstPattern *pat = MAKE_AST(CypherAstPattern,
                        CYP_AST_PATTERN, paren_tok.line, paren_tok.column);
                    cypher_ast_list_init(&pat->paths);
                    cypher_ast_list_append(&pat->paths, path_attempt);

                    exists = MAKE_AST(CypherAstExistsSubquery,
                        CYP_AST_EXISTS_SUBQUERY,
                        paren_tok.line, paren_tok.column);
                    exists->pattern = (CypherAstNode *) pat;
                    exists->where = NULL;
                    cypher_ast_list_init(&exists->match_clauses);
                    exists->is_pattern_predicate = true;
                    if (cypher_pattern_needs_match(exists->pattern))
                        exists->inner_query =
                            pattern_match_query(exists->pattern, NULL,
                                                make_return_true(paren_tok),
                                                paren_tok);
                    return (CypherAstNode *) exists;
                }
            }

            /* Not a pattern (or single-node only) — restore and parse
             * as a parenthesized expression. */
            p->lexer = saved;
            p->had_error = saved_err;
            p->error_msg = saved_msg;
            /* Noted only from a clean start: an error already raised would
             * have failed the trial whatever the tokens. */
            if (seen == NULL && !saved_err)
                parse_memo_note(p, &p->paren_memo,
                                "cypher parenthesis readings",
                                paren_tok.start, true);

            parser_next(p);
            inner = parse_expr(p);
            if (p->had_error)
                return NULL;
            parser_expect(p, CYP_TOK_RPAREN);
            if (p->had_error)
                return NULL;
            return inner;
        }

        /* CASE expression */
        case CYP_TOK_CASE:
            return parse_case_expr(p);

        /* EXISTS subquery or EXISTS(expr) scalar predicate */
        case CYP_TOK_EXISTS:
            return parse_exists_or_scalar(p);

        /* Identifier or function call */
        case CYP_TOK_IDENT:
        {
            CypherAstIdent *ident;
            CypherToken id_tok = parser_next(p);
            char *name = ident_value(id_tok);

            /* COUNT {} subquery: count followed by { */
            if (pg_strcasecmp(name, "count") == 0 &&
                parser_check(p, CYP_TOK_LBRACE))
            {
                CypherAstExistsSubquery *csub;

                parser_next(p);  /* consume { */
                csub = MAKE_AST(CypherAstExistsSubquery, CYP_AST_COUNT_SUBQUERY,
                                id_tok.line, id_tok.column);
                if (!parse_subquery_body(p, csub, id_tok, true))
                    return NULL;
                return (CypherAstNode *) csub;
            }

            /* COLLECT {} subquery: collect followed by { — returns list */
            if (pg_strcasecmp(name, "collect") == 0 &&
                parser_check(p, CYP_TOK_LBRACE))
            {
                CypherAstCollectSubquery *csub;

                parser_next(p);  /* consume { */
                csub = MAKE_AST(CypherAstCollectSubquery,
                                CYP_AST_COLLECT_SUBQUERY,
                                id_tok.line, id_tok.column);

                /* Full query body (supports MATCH, WITH, CALL {}, RETURN) */
                p->clause_depth++;
                csub->inner_query = parse_query(p);
                p->clause_depth--;
                if (p->had_error) return NULL;
                if (!check_collect_body(p, csub->inner_query))
                    return NULL;

                parser_expect(p, CYP_TOK_RBRACE);
                if (p->had_error) return NULL;

                return (CypherAstNode *) csub;
            }

            /* Quantified predicates: any/none/single(x IN list WHERE pred) */
            if ((pg_strcasecmp(name, "any") == 0 || pg_strcasecmp(name, "none") == 0 ||
                 pg_strcasecmp(name, "single") == 0) &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                /* normalize: the evaluator matches the quantifier
                 * string exactly, so the AST always carries the
                 * lowercase canonical name */
                const char *qname = (pg_strcasecmp(name, "any") == 0) ? "any"
                                  : (pg_strcasecmp(name, "none") == 0) ? "none"
                                  : "single";

                parser_next(p);   /* consume '(' */
                return parse_quantified_expr(p, qname, id_tok);
            }

            /* REDUCE expression: reduce(acc = init, x IN list | expr) */
            if (pg_strcasecmp(name, "reduce") == 0 &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                parser_next(p);   /* consume '(' */
                return parse_reduce_expr(p, id_tok);
            }

            /* ALLREDUCE expression: allReduce(acc = init, x IN list | expr, pred) */
            if (pg_strcasecmp(name, "allreduce") == 0 &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                parser_next(p);   /* consume '(' */
                return parse_allreduce_expr(p, id_tok);
            }

            /* EXTRACT expression: extract(var IN list | expr)
             * Deprecated Cypher syntax, equivalent to [var IN list | expr] */
            if (pg_strcasecmp(name, "extract") == 0 &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                CypherAstListComp *lc;
                CypherToken var_tok;

                parser_next(p);   /* consume '(' */

                /* Expect: var IN list_expr | map_expr */
                var_tok = parser_expect_name(p);
                if (p->had_error) return NULL;

                parser_expect(p, CYP_TOK_IN);
                if (p->had_error) return NULL;

                lc = MAKE_AST(CypherAstListComp, CYP_AST_LIST_COMP,
                              id_tok.line, id_tok.column);
                lc->variable = ident_value(var_tok);
                lc->where_expr = NULL;
                lc->map_expr = NULL;

                lc->list_expr = parse_expr(p);
                if (p->had_error) return NULL;

                /* Optional WHERE clause */
                if (parser_match(p, CYP_TOK_WHERE))
                {
                    lc->where_expr = parse_expr(p);
                    if (p->had_error) return NULL;
                }

                /* Require | map_expr for extract() */
                if (parser_match(p, CYP_TOK_PIPE))
                {
                    lc->map_expr = parse_expr(p);
                    if (p->had_error) return NULL;
                }

                parser_expect(p, CYP_TOK_RPAREN);
                if (p->had_error) return NULL;

                return (CypherAstNode *) lc;
            }

            /* FILTER expression: filter(var IN list WHERE pred)
             * Deprecated Cypher syntax, equivalent to [var IN list WHERE pred] */
            if (pg_strcasecmp(name, "filter") == 0 &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                CypherAstListComp *lc;
                CypherToken var_tok;

                parser_next(p);   /* consume '(' */

                var_tok = parser_expect_name(p);
                if (p->had_error) return NULL;

                parser_expect(p, CYP_TOK_IN);
                if (p->had_error) return NULL;

                lc = MAKE_AST(CypherAstListComp, CYP_AST_LIST_COMP,
                              id_tok.line, id_tok.column);
                lc->variable = ident_value(var_tok);
                lc->where_expr = NULL;
                lc->map_expr = NULL;

                lc->list_expr = parse_expr(p);
                if (p->had_error) return NULL;

                /* Require WHERE clause for filter() */
                if (parser_match(p, CYP_TOK_WHERE))
                {
                    lc->where_expr = parse_expr(p);
                    if (p->had_error) return NULL;
                }

                parser_expect(p, CYP_TOK_RPAREN);
                if (p->had_error) return NULL;

                return (CypherAstNode *) lc;
            }

            /* OpenCypher size((pattern)) / length((pattern)) for degree.
             * Rewritten to COUNT { pattern } at parse time. */
            if ((pg_strcasecmp(name, "size") == 0 ||
                 pg_strcasecmp(name, "length") == 0) &&
                parser_check(p, CYP_TOK_LPAREN))
            {
                CypherLexer saved_lexer = p->lexer;
                bool saved_error = p->had_error;
                char *saved_error_msg = p->error_msg;
                /* The outer parenthesis, a call's, is no primary's start,
                 * so its place in paren_memo is this site's alone. */
                const char *outer_at = parser_next(p).start;  /* outer '(' */
                CaseMemoEntry *seen = p->paren_memo
                    ? hash_search(p->paren_memo, &outer_at, HASH_FIND, NULL)
                    : NULL;

                /* A pattern expression starts with '(' for a node pattern;
                 * one already read as a call is not tried again. */
                if (seen == NULL && parser_check(p, CYP_TOK_LPAREN))
                {
                    CypherAstNode *pp = parse_pattern_path(p);

                    if (!p->had_error && pp)
                    {
                        CypherAstPatternPath *path = (CypherAstPatternPath *) pp;

                        /* Must have relationships (elements > 1) to be a
                         * pattern expression, and outer ')' must follow. */
                        if (path->elements.count > 1 &&
                            parser_check(p, CYP_TOK_RPAREN))
                        {
                            CypherAstExistsSubquery *csub;
                            CypherAstPattern *pat;

                            parser_next(p);  /* consume outer ')' */

                            pat = MAKE_AST(CypherAstPattern, CYP_AST_PATTERN,
                                           id_tok.line, id_tok.column);
                            cypher_ast_list_init(&pat->paths);
                            cypher_ast_list_append(&pat->paths, pp);

                            csub = MAKE_AST(CypherAstExistsSubquery,
                                            CYP_AST_COUNT_SUBQUERY,
                                            id_tok.line, id_tok.column);
                            csub->pattern = (CypherAstNode *) pat;
                            csub->where = NULL;
                            cypher_ast_list_init(&csub->match_clauses);
                            csub->is_pattern_predicate = true;
                            if (cypher_pattern_needs_match(csub->pattern))
                                csub->inner_query =
                                    pattern_match_query(csub->pattern, NULL,
                                                        make_return_true(id_tok),
                                                        id_tok);

                            return (CypherAstNode *) csub;
                        }
                    }

                    /* Not a pattern expression — restore and fall through */
                    p->lexer = saved_lexer;
                    p->had_error = saved_error;
                    p->error_msg = saved_error_msg;
                    if (!saved_error)
                        parse_memo_note(p, &p->paren_memo,
                                        "cypher parenthesis readings",
                                        outer_at, true);
                }
                else
                {
                    /* No inner '(' — not a pattern, restore */
                    p->lexer = saved_lexer;
                }
            }

            /* Check for dotted function call:  ns.func(...) or
             * ns.sub.func(...) (multi-segment, like apoc.map.merge,
             * apoc.text.join, apoc.coll.distinct).  Keywords are
             * accepted as segment names because openCypher reserves
             * many of them (merge, return, with, etc.) but APOC uses
             * those names as procedure-namespace components. */
            if (parser_check(p, CYP_TOK_DOT))
            {
                CypherLexer saved = p->lexer;
                StringInfoData dotted;
                bool committed = false;

                initStringInfo(&dotted);
                appendStringInfoString(&dotted, name);

                while (parser_check(p, CYP_TOK_DOT))
                {
                    CypherLexer dot_saved = p->lexer;
                    parser_next(p);  /* consume '.' */

                    if (parser_check(p, CYP_TOK_EOF) ||
                        parser_check(p, CYP_TOK_DOT) ||
                        parser_check(p, CYP_TOK_LPAREN) ||
                        parser_check(p, CYP_TOK_RPAREN))
                    {
                        /* Not a valid segment — restore and stop. */
                        p->lexer = dot_saved;
                        break;
                    }

                    {
                        CypherToken seg_tok = parser_next(p);
                        char *seg = token_to_string(seg_tok);
                        appendStringInfoChar(&dotted, '.');
                        appendStringInfoString(&dotted, seg);
                        pfree(seg);
                    }
                }

                if (parser_check(p, CYP_TOK_LPAREN))
                {
                    name = dotted.data;
                    committed = true;
                }

                if (!committed)
                {
                    /* Not a dotted function call — restore and let
                     * postfix property access handle the dot. */
                    pfree(dotted.data);
                    p->lexer = saved;
                }
            }

            /* Check for function call: ident '(' */
            if (parser_check(p, CYP_TOK_LPAREN))
            {
                CypherAstFuncCall *func;

                parser_next(p);  /* consume '(' */

                func = MAKE_AST(CypherAstFuncCall, CYP_AST_FUNC_CALL,
                                id_tok.line, id_tok.column);
                func->func_name = name;
                func->distinct = false;
                cypher_ast_list_init(&func->args);

                /* Check for DISTINCT */
                func->distinct = parser_match(p, CYP_TOK_DISTINCT);

                /* Arguments */
                if (!parser_check(p, CYP_TOK_RPAREN))
                {
                    CypherAstNode *arg;

                    /* Special case: count(*) */
                    if (parser_check(p, CYP_TOK_STAR))
                    {
                        CypherToken star_tok = parser_next(p);
                        CypherAstIdent *star_ident;

                        star_ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                              star_tok.line, star_tok.column);
                        star_ident->name = pstrdup("*");
                        cypher_ast_list_append(&func->args,
                                               (CypherAstNode *) star_ident);
                    }
                    else
                    {
                        arg = parse_expr(p);
                        if (p->had_error)
                            return NULL;
                        cypher_ast_list_append(&func->args, arg);

                        while (parser_match(p, CYP_TOK_COMMA))
                        {
                            arg = parse_expr(p);
                            if (p->had_error)
                                return NULL;
                            cypher_ast_list_append(&func->args, arg);
                        }
                    }
                }

                parser_expect(p, CYP_TOK_RPAREN);
                if (p->had_error)
                    return NULL;

                return (CypherAstNode *) func;
            }

            /* Plain identifier */
            ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                             id_tok.line, id_tok.column);
            ident->name = name;
            return (CypherAstNode *) ident;
        }

        /* FILTER in expression position: the deprecated
         * filter(var IN list WHERE pred) construct.  The word is a
         * GQL clause keyword at every casing, so the identifier path
         * below never sees it — without this case the construct would
         * not parse at ANY casing. */
        case CYP_TOK_FILTER:
        {
            CypherToken kw_tok = parser_next(p);

            if (parser_check(p, CYP_TOK_LPAREN))
            {
                CypherAstListComp *lc;
                CypherToken var_tok;

                parser_next(p);   /* consume '(' */
                var_tok = parser_expect_name(p);
                if (p->had_error) return NULL;
                parser_expect(p, CYP_TOK_IN);
                if (p->had_error) return NULL;

                lc = MAKE_AST(CypherAstListComp, CYP_AST_LIST_COMP,
                              kw_tok.line, kw_tok.column);
                lc->variable = ident_value(var_tok);
                lc->where_expr = NULL;
                lc->map_expr = NULL;
                lc->list_expr = parse_expr(p);
                if (p->had_error) return NULL;
                if (parser_match(p, CYP_TOK_WHERE))
                {
                    lc->where_expr = parse_expr(p);
                    if (p->had_error) return NULL;
                }
                parser_expect(p, CYP_TOK_RPAREN);
                if (p->had_error) return NULL;
                return (CypherAstNode *) lc;
            }
            /* Standalone FILTER used as ident */
            {
                CypherAstIdent *ident;

                ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                 kw_tok.line, kw_tok.column);
                ident->name = token_to_string(kw_tok);
                return (CypherAstNode *) ident;
            }
        }

        /* ALL as quantified predicate or function */
        case CYP_TOK_ALL:
        {
            CypherToken kw_tok = parser_next(p);

            if (parser_check(p, CYP_TOK_LPAREN))
            {
                parser_next(p);   /* consume '(' */
                /* all(x IN list WHERE pred) */
                return parse_quantified_expr(p, "all", kw_tok);
            }

            /* Standalone ALL used as ident */
            {
                CypherAstIdent *ident;

                ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                 kw_tok.line, kw_tok.column);
                ident->name = token_to_string(kw_tok);
                return (CypherAstNode *) ident;
            }
        }

        /* NOT as keyword-like function */
        case CYP_TOK_NOT:
        {
            CypherToken kw_tok = parser_next(p);
            char *name = token_to_string(kw_tok);

            if (parser_check(p, CYP_TOK_LPAREN))
            {
                CypherAstFuncCall *func;
                CypherAstNode *arg;

                parser_next(p);
                func = MAKE_AST(CypherAstFuncCall, CYP_AST_FUNC_CALL,
                                kw_tok.line, kw_tok.column);
                func->func_name = name;
                func->distinct = false;
                cypher_ast_list_init(&func->args);

                if (!parser_check(p, CYP_TOK_RPAREN))
                {
                    arg = parse_expr(p);
                    if (p->had_error)
                        return NULL;
                    cypher_ast_list_append(&func->args, arg);

                    while (parser_match(p, CYP_TOK_COMMA))
                    {
                        arg = parse_expr(p);
                        if (p->had_error)
                            return NULL;
                        cypher_ast_list_append(&func->args, arg);
                    }
                }

                parser_expect(p, CYP_TOK_RPAREN);
                if (p->had_error)
                    return NULL;

                return (CypherAstNode *) func;
            }

            /* Standalone keyword used as ident */
            {
                CypherAstIdent *ident;

                ident = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                 kw_tok.line, kw_tok.column);
                ident->name = name;
                return (CypherAstNode *) ident;
            }
        }

        default:
            parser_error(p, "Expected expression");
            return NULL;
    }
}

/* ============================================================================
 * Literal Parsing
 * ============================================================================ */

static CypherAstNode *
parse_list_literal(CypherParser *p)
{
    CypherAstLiteralList *list;
    CypherToken tok;

    tok = parser_peek(p);
    parser_expect(p, CYP_TOK_LBRACKET);
    if (p->had_error)
        return NULL;

    /* Check for pattern comprehension.  Forms:
     *   [(n)-[:REL]->(m) WHERE pred | expr]      (anonymous path)
     *   [p = (n)-->() WHERE pred | p]            (named path)
     * The named form needs 2-token lookahead (IDENT then EQ).
     * Snapshot the lexer state, peek by consuming, then either commit
     * (named form) or restore. */
    bool is_pattern_comp = parser_check(p, CYP_TOK_LPAREN);
    char *path_var = NULL;
    if (!is_pattern_comp && parser_check(p, CYP_TOK_IDENT))
    {
        CypherLexer saved = p->lexer;
        CypherToken vtok = parser_next(p);
        if (parser_check(p, CYP_TOK_EQ))
        {
            parser_next(p);  /* consume = */
            if (parser_check(p, CYP_TOK_LPAREN))
            {
                path_var = pnstrdup(vtok.start, vtok.length);
                is_pattern_comp = true;
            }
            else
            {
                /* Not a pattern comp; restore and fall through. */
                p->lexer = saved;
            }
        }
        else
        {
            p->lexer = saved;
        }
    }
    if (is_pattern_comp)
    {
        CypherAstPatternComp *pc;

        pc = MAKE_AST(CypherAstPatternComp, CYP_AST_PATTERN_COMP,
                       tok.line, tok.column);
        pc->where_expr = NULL;
        pc->map_expr = NULL;

        /* Parse the pattern path: (n)-[:TYPE]->(m) */
        pc->pattern = parse_pattern_path(p);
        if (p->had_error)
            return NULL;

        /* Attach the path variable to the parsed path so analyzer
         * binds it.  CypherAstPatternPath has a `variable` field. */
        if (path_var && pc->pattern &&
            pc->pattern->tag == CYP_AST_PATTERN_PATH)
        {
            CypherAstPatternPath *pp =
                (CypherAstPatternPath *) pc->pattern;
            pp->variable = path_var;
        }

        /* Optional WHERE clause */
        if (parser_match(p, CYP_TOK_WHERE))
        {
            pc->where_expr = parse_expr(p);
            if (p->had_error)
                return NULL;
        }
        hoist_pattern_wheres(p, pc->pattern, &pc->where_expr, NULL);
        if (p->had_error)
            return NULL;

        /* Required | map expression */
        parser_expect(p, CYP_TOK_PIPE);
        if (p->had_error)
            return NULL;

        pc->map_expr = parse_expr(p);
        if (p->had_error)
            return NULL;

        parser_expect(p, CYP_TOK_RBRACKET);
        if (p->had_error)
            return NULL;

        /* a pattern the comprehension's evaluators cannot walk
         * (cypher_pattern_needs_match): the MATCH the planner walks, one
         * element per row it returns */
        if (cypher_pattern_needs_match(pc->pattern))
            pc->inner_query =
                pattern_match_query(pc->pattern, pc->where_expr,
                                    make_return_expr(pc->map_expr,
                                                     "__pdb_comprehension", tok),
                                    tok);

        return (CypherAstNode *) pc;
    }

    /* Check for list comprehension: [var IN expr WHERE pred | map_expr]
     *
     * This needs 2-token lookahead (IDENT followed by IN).  Snapshot the
     * lexer state, consume IDENT and inspect the next token; if it
     * isn't IN, restore the lexer so parse_expr can re-read the IDENT
     * as the start of a regular expression (this matters for shapes
     * like `[i*10, i*20]` where the ident is followed by a binary op). */
    if (parser_check_name(p, comp_var_follow, lengthof(comp_var_follow)))
    {
        CypherLexer saved_lexer = p->lexer;
        CypherToken var_tok = parser_next(p);

        if (parser_match(p, CYP_TOK_IN))
        {
            /* List comprehension: [var IN list_expr [WHERE pred] [| map_expr]] */
            CypherAstListComp *lc;

            lc = MAKE_AST(CypherAstListComp, CYP_AST_LIST_COMP,
                          tok.line, tok.column);
            lc->variable = ident_value(var_tok);
            lc->where_expr = NULL;
            lc->map_expr = NULL;

            lc->list_expr = parse_expr(p);
            if (p->had_error)
                return NULL;

            /* Optional WHERE clause */
            if (parser_match(p, CYP_TOK_WHERE))
            {
                lc->where_expr = parse_expr(p);
                if (p->had_error)
                    return NULL;
            }

            /* Optional | map expression */
            if (parser_match(p, CYP_TOK_PIPE))
            {
                lc->map_expr = parse_expr(p);
                if (p->had_error)
                    return NULL;
            }

            parser_expect(p, CYP_TOK_RBRACKET);
            if (p->had_error)
                return NULL;

            return (CypherAstNode *) lc;
        }
        else
        {
            /*
             * Not a comprehension — restore the lexer to before the
             * IDENT and fall through to regular list-literal parsing.
             * This lets parse_expr handle postfix ops (.prop, [idx])
             * and binary ops (i*10, i+1) on the leading element. */
            (void) var_tok;
            p->lexer = saved_lexer;
        }
    }

    list = MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST,
                    tok.line, tok.column);
    cypher_ast_list_init(&list->elements);

    if (!parser_check(p, CYP_TOK_RBRACKET))
    {
        CypherAstNode *elem;

        elem = parse_expr(p);
        if (p->had_error)
            return NULL;
        cypher_ast_list_append(&list->elements, elem);

        while (parser_match(p, CYP_TOK_COMMA))
        {
            /* Trailing comma: [1, 2, 3,] */
            if (parser_check(p, CYP_TOK_RBRACKET))
                break;
            elem = parse_expr(p);
            if (p->had_error)
                return NULL;
            cypher_ast_list_append(&list->elements, elem);
        }
    }

    parser_expect(p, CYP_TOK_RBRACKET);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) list;
}

static CypherAstNode *
parse_map_literal(CypherParser *p)
{
    CypherAstLiteralMap *map;
    CypherToken tok;

    tok = parser_peek(p);
    parser_expect(p, CYP_TOK_LBRACE);
    if (p->had_error)
        return NULL;

    map = MAKE_AST(CypherAstLiteralMap, CYP_AST_LITERAL_MAP,
                   tok.line, tok.column);
    cypher_ast_list_init(&map->entries);

    if (!parser_check(p, CYP_TOK_RBRACE))
    {
        for (;;)
        {
            CypherAstMapEntry *entry;
            CypherToken key_tok;
            CypherAstNode *value;

            /* Spread entry: ...expr */
            if (parser_check(p, CYP_TOK_DOTDOTDOT))
            {
                CypherToken spread_tok = parser_next(p);
                value = parse_expr(p);
                if (p->had_error)
                    return NULL;

                entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY,
                                 spread_tok.line, spread_tok.column);
                entry->key = NULL;
                entry->value = value;
                entry->is_spread = true;
                cypher_ast_list_append(&map->entries, (CypherAstNode *) entry);

                if (!parser_match(p, CYP_TOK_COMMA))
                    break;
                if (parser_check(p, CYP_TOK_RBRACE))
                    break;
                continue;
            }

            /* Map keys can be identifiers OR Cypher keywords.
             * Neo4j accepts {return: 1, match: 2}; this parser follows.
             * String-literal keys ({"k": v}) are also allowed for
             * compatibility with JSON-like inputs. */
            if (parser_check(p, CYP_TOK_STRING_LIT))
            {
                CypherToken str_tok = parser_next(p);
                key_tok = str_tok;
                key_tok.type = CYP_TOK_IDENT;  /* downstream uses as ident */
            }
            else
            {
                key_tok = parser_peek(p);
                /* Reject only the truly-not-a-key cases. */
                if (key_tok.type == CYP_TOK_RBRACE ||
                    key_tok.type == CYP_TOK_COLON ||
                    key_tok.type == CYP_TOK_COMMA ||
                    key_tok.type == CYP_TOK_EOF)
                {
                    parser_expect(p, CYP_TOK_IDENT);  /* triggers error */
                    return NULL;
                }
                parser_next(p);
            }

            parser_expect(p, CYP_TOK_COLON);
            if (p->had_error)
                return NULL;

            value = parse_expr(p);
            if (p->had_error)
                return NULL;

            entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY,
                             key_tok.line, key_tok.column);
            entry->key = ident_value(key_tok);
            entry->value = value;
            entry->is_spread = false;
            cypher_ast_list_append(&map->entries, (CypherAstNode *) entry);

            if (!parser_match(p, CYP_TOK_COMMA))
                break;
            /* Trailing comma: {a: 1, b: 2,} */
            if (parser_check(p, CYP_TOK_RBRACE))
                break;
        }
    }

    parser_expect(p, CYP_TOK_RBRACE);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) map;
}

/* ============================================================================
 * Quantified Predicate: any/all/none/single(var IN list WHERE pred)
 * Caller has already consumed the function name and '('.
 * ============================================================================ */

static CypherAstNode *
parse_quantified_expr(CypherParser *p, const char *quantifier,
                      CypherToken start_tok)
{
    CypherAstQuantifiedExpr *qe;
    CypherToken var_tok;

    qe = MAKE_AST(CypherAstQuantifiedExpr, CYP_AST_QUANTIFIED_EXPR,
                   start_tok.line, start_tok.column);
    qe->quantifier = pstrdup(quantifier);
    qe->where_expr = NULL;

    /* variable */
    var_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    qe->variable = ident_value(var_tok);

    /* IN */
    parser_expect(p, CYP_TOK_IN);
    if (p->had_error)
        return NULL;

    /* list expression */
    qe->list_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* WHERE predicate */
    if (parser_match(p, CYP_TOK_WHERE))
    {
        qe->where_expr = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    parser_expect(p, CYP_TOK_RPAREN);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) qe;
}

/* ============================================================================
 * Map Projection: source { .prop1, .prop2, key: expr, variable }
 * Caller provides the already-parsed source expression.
 * ============================================================================ */

static CypherAstNode *
parse_map_projection(CypherParser *p, CypherAstNode *source,
                     CypherToken start_tok)
{
    CypherAstMapProjection *mp;

    parser_expect(p, CYP_TOK_LBRACE);
    if (p->had_error)
        return NULL;

    mp = MAKE_AST(CypherAstMapProjection, CYP_AST_MAP_PROJECTION,
                   start_tok.line, start_tok.column);
    mp->source = source;
    cypher_ast_list_init(&mp->entries);

    if (!parser_check(p, CYP_TOK_RBRACE))
    {
        for (;;)
        {
            CypherAstMapEntry *entry;

            if (parser_match(p, CYP_TOK_DOT))
            {
                /* .propName shorthand -> key=propName, value=NULL.
                 * .* wildcard -> key="*", value=NULL (signals "all
                 * source properties"); the evaluator expands this
                 * into every non-internal field of the source. */
                if (parser_match(p, CYP_TOK_STAR))
                {
                    entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY,
                                     start_tok.line, start_tok.column);
                    entry->key = pstrdup("*");
                    entry->value = NULL;
                }
                else
                {
                    CypherToken prop_tok = parser_expect(p, CYP_TOK_IDENT);
                    if (p->had_error)
                        return NULL;

                    entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY,
                                     prop_tok.line, prop_tok.column);
                    entry->key = ident_value(prop_tok);
                    entry->value = NULL;   /* signals .prop shorthand */
                }
            }
            else
            {
                /* key: expr, or a variable selector: `n{.x, k}` holds
                 * the variable k under its own name. */
                CypherToken key_tok = parser_expect(p, CYP_TOK_IDENT);
                CypherAstNode *value;
                if (p->had_error)
                    return NULL;

                if (!parser_check(p, CYP_TOK_COLON))
                {
                    CypherAstIdent *var = MAKE_AST(CypherAstIdent, CYP_AST_IDENT,
                                                   key_tok.line, key_tok.column);

                    var->name = ident_value(key_tok);
                    value = (CypherAstNode *) var;
                }
                else
                {
                    parser_expect(p, CYP_TOK_COLON);
                    if (p->had_error)
                        return NULL;

                    value = parse_expr(p);
                    if (p->had_error)
                        return NULL;
                }

                entry = MAKE_AST(CypherAstMapEntry, CYP_AST_MAP_ENTRY,
                                 key_tok.line, key_tok.column);
                entry->key = ident_value(key_tok);
                entry->value = value;
            }

            cypher_ast_list_append(&mp->entries, (CypherAstNode *) entry);

            if (!parser_match(p, CYP_TOK_COMMA))
                break;
        }
    }

    parser_expect(p, CYP_TOK_RBRACE);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) mp;
}

/* Record a reading decided at the source place `at` in *memo, which is
 * made on first use. */
static void
parse_memo_note(CypherParser *p, HTAB **memo, const char *name,
                const char *at, bool as_name)
{
    CaseMemoEntry *e;

    if (*memo == NULL)
    {
        HASHCTL     ctl;

        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize = sizeof(const char *);
        ctl.entrysize = sizeof(CaseMemoEntry);
        ctl.hcxt = p->ctx;
        *memo = hash_create(name, 16, &ctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    e = hash_search(*memo, &at, HASH_ENTER, NULL);
    e->as_name = as_name;
}

/* Record how the CASE word at `at` reads as a simple CASE's subject. */
static void
case_memo_note(CypherParser *p, const char *at, bool as_name)
{
    parse_memo_note(p, &p->case_memo, "cypher CASE subject readings",
                    at, as_name);
}

static CypherAstNode *
parse_case_expr(CypherParser *p)
{
    CypherAstCase *cas;
    CypherToken tok;

    tok = parser_peek(p);
    parser_expect(p, CYP_TOK_CASE);
    if (p->had_error)
        return NULL;

    cas = MAKE_AST(CypherAstCase, CYP_AST_CASE, tok.line, tok.column);
    cas->test_expr = NULL;
    cas->else_expr = NULL;
    cypher_ast_list_init(&cas->whens);

    /* Simple CASE: CASE expr WHEN ...
     *
     * A subject that starts with the word CASE is a nested CASE, or the
     * variable `case` (CASE case WHEN 1 THEN ..., CASE case + 1 WHEN ...).
     * The nested reading must be followed by the outer WHEN; where it is
     * not, or does not parse, the word is the variable. */
    if (!parser_check(p, CYP_TOK_WHEN))
    {
        CypherToken sub = parser_peek(p);

        if (sub.type == CYP_TOK_CASE)
        {
            int         known = -1;     /* -1 undecided, 0 nested, 1 name */
            CaseMemoEntry *seen = p->case_memo
                ? hash_search(p->case_memo, &sub.start, HASH_FIND, NULL) : NULL;

            if (seen)
                known = seen->as_name ? 1 : 0;
            if (known < 0)
            {
                /* Off the stack: a deep chain nests one copy per level. */
                CypherParser *saved = palloc(sizeof(CypherParser));
                bool        as_name;

                *saved = *p;

                cas->test_expr = parse_expr(p);
                as_name = p->had_error || !parser_check(p, CYP_TOK_WHEN);
                if (as_name)
                {
                    /* Back to the subject, keeping what the trial decided. */
                    HTAB       *memo = p->case_memo;
                    HTAB       *pmemo = p->paren_memo;

                    *p = *saved;
                    p->case_memo = memo;
                    p->paren_memo = pmemo;
                }
                case_memo_note(p, sub.start, as_name);
                pfree(saved);
                known = as_name ? 1 : 0;    /* nested: test_expr is parsed */
            }
            else if (known == 0)
                cas->test_expr = parse_expr(p);
            if (known == 1)
            {
                const char *outer = p->case_name_at;

                p->case_name_at = sub.start;
                cas->test_expr = parse_expr(p);
                p->case_name_at = outer;
            }
        }
        else
            cas->test_expr = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    /* WHEN ... THEN ...
     *
     * Simple CASE supports comma-separated values per WHEN branch:
     *   CASE x WHEN 1, 2, 3 THEN "low" WHEN 4, 5 THEN "high" END
     *
     * If a comma appears in any WHEN, the whole CASE is rewritten
     * to searched form: each WHEN expr becomes (test_expr IN [list]),
     * and test_expr is cleared at the end so the evaluator takes the
     * searched-CASE path.  Branches that already saw only a single
     * value get rewritten too — to (test_expr = single_value) — so
     * all branches use the same evaluation path. */
    {
        bool any_multi_value = false;
        /* Which WHENs carried several values: known by how they were
         * written, never by the value's shape -- a single WHEN [1, 2]
         * is one list value, compared by equality. */
        bool       *multi = NULL;
        int         multi_cap = 0;

        while (parser_match(p, CYP_TOK_WHEN))
        {
            CypherAstCaseWhen *cw;
            CypherToken when_tok = parser_peek(p);
            CypherAstNode *first_when_expr;
            CypherAstLiteralList *items = NULL;

            cw = MAKE_AST(CypherAstCaseWhen, CYP_AST_CASE_WHEN,
                           when_tok.line, when_tok.column);

            first_when_expr = parse_expr(p);
            if (p->had_error)
                return NULL;

            if (parser_check(p, CYP_TOK_COMMA))
            {
                /* Multi-value WHEN — collect all values into a list. */
                items = MAKE_AST(CypherAstLiteralList, CYP_AST_LITERAL_LIST,
                                  when_tok.line, when_tok.column);
                cypher_ast_list_init(&items->elements);
                cypher_ast_list_append(&items->elements, first_when_expr);

                while (parser_match(p, CYP_TOK_COMMA))
                {
                    CypherAstNode *next_val = parse_expr(p);
                    if (p->had_error)
                        return NULL;
                    cypher_ast_list_append(&items->elements, next_val);
                }
                any_multi_value = true;
            }

            cw->when_expr = first_when_expr;
            /* A multi-value WHEN keeps its values in when_expr, as a
             * list, until the loop ends; the post-loop rewrite reads it
             * there (multi[] says which WHENs carry one). */
            if (items != NULL)
            {
                /* when_expr holds the list for now; it is wrapped once
                 * the loop knows whether to use simple or searched
                 * form. */
                cw->when_expr = (CypherAstNode *) items;
            }

            parser_expect(p, CYP_TOK_THEN);
            if (p->had_error)
                return NULL;

            cw->then_expr = parse_expr(p);
            if (p->had_error)
                return NULL;

            if (cas->whens.count >= multi_cap)
            {
                multi_cap = multi_cap > 0 ? multi_cap * 2 : 8;
                multi = multi == NULL ? palloc(multi_cap * sizeof(bool)) :
                    repalloc(multi, multi_cap * sizeof(bool));
            }
            multi[cas->whens.count] = (items != NULL);
            cypher_ast_list_append(&cas->whens, (CypherAstNode *) cw);
        }

        /* Post-loop rewrite: if any WHEN was multi-value AND a
         * test_expr is present (simple CASE), rewrite every WHEN to an
         * IN-list predicate against the test_expr, then clear test_expr
         * so the evaluator uses the searched-CASE path (which interprets each
         * WHEN as a boolean predicate). */
        if (any_multi_value && cas->test_expr != NULL)
        {
            int wi;
            for (wi = 0; wi < cas->whens.count; wi++)
            {
                CypherAstCaseWhen *cw =
                    (CypherAstCaseWhen *) cas->whens.items[wi];
                CypherAstBinaryOp *pred;

                pred = MAKE_AST(CypherAstBinaryOp, CYP_AST_BINARY_OP,
                                 cw->base.line, cw->base.column);
                if (multi[wi])
                {
                    /* Multi-value: (test_expr IN [v1, v2, ...]), the list
                     * built from the WHEN's own values, so the operand
                     * equals one of them (a list value among them
                     * included). */
                    pred->op = CYP_OP_IN;
                    pred->left = cas->test_expr;
                    pred->right = cw->when_expr;
                }
                else
                {
                    /* Single-value: (test_expr = value), a list value
                     * included. */
                    pred->op = CYP_OP_EQ;
                    pred->left = cas->test_expr;
                    pred->right = cw->when_expr;
                }
                cw->when_expr = (CypherAstNode *) pred;
            }
            /* All WHENs are now searched-CASE predicates against
             * test_expr; the evaluator's searched-CASE path will
             * eval each predicate and pick the first true.  test_expr
             * is now unused (referenced indirectly by the predicates). */
            cas->test_expr = NULL;
        }
    }

    /* ELSE */
    if (parser_match(p, CYP_TOK_ELSE))
    {
        cas->else_expr = parse_expr(p);
        if (p->had_error)
            return NULL;
    }

    parser_expect(p, CYP_TOK_END);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) cas;
}

/*
 * parse_exists_or_scalar - disambiguate EXISTS { subquery } vs EXISTS(expr)
 *
 * EXISTS(expr) is the scalar property-existence predicate from openCypher:
 *   WHERE EXISTS(n.name)  =>  true if n.name is not null
 */
static CypherAstNode *
parse_exists_or_scalar(CypherParser *p)
{
    CypherToken exists_tok;

    exists_tok = parser_peek(p);
    parser_expect(p, CYP_TOK_EXISTS);
    if (p->had_error)
        return NULL;

    if (parser_check(p, CYP_TOK_LPAREN))
    {
        /* EXISTS(expr) — scalar property-existence predicate */
        CypherAstFuncCall *fc;
        parser_next(p);  /* consume ( */
        fc = MAKE_AST(CypherAstFuncCall, CYP_AST_FUNC_CALL,
                      exists_tok.line, exists_tok.column);
        fc->func_name = pstrdup("exists");
        fc->distinct = false;
        cypher_ast_list_init(&fc->args);
        cypher_ast_list_append(&fc->args, parse_expr(p));
        if (p->had_error)
            return NULL;
        parser_expect(p, CYP_TOK_RPAREN);
        return (CypherAstNode *) fc;
    }

    /* Otherwise must be EXISTS { ... } subquery — continue parsing */
    parser_expect(p, CYP_TOK_LBRACE);
    if (p->had_error)
        return NULL;

    {
        CypherAstExistsSubquery *exists;

        exists = MAKE_AST(CypherAstExistsSubquery, CYP_AST_EXISTS_SUBQUERY,
                          exists_tok.line, exists_tok.column);
        if (!parse_subquery_body(p, exists, exists_tok, false))
            return NULL;
        return (CypherAstNode *) exists;
    }
}

/* ----------------------------------------------------------------
 * EXISTS { } and COUNT { } bodies
 *
 * A body takes one of three forms:
 *   - a bare pattern, with an optional WHERE (sub->pattern, sub->where);
 *   - MATCH clauses only (sub->match_clauses), which the pattern and SQL
 *     probes in the evaluator serve;
 *   - anything else, a full query (sub->inner_query), planned per outer
 *     row as COLLECT { } is.
 * EXISTS answers whether the body has a row, COUNT how many rows it has:
 * after DISTINCT, an aggregate, UNION, SKIP and LIMIT, as Neo4j 5 counts
 * them.  A body that reads and writes is refused, as Neo4j refuses it.
 * ---------------------------------------------------------------- */

/* RETURN true: the row a body that ends without a RETURN answers. */
static CypherAstNode *
make_return_true(CypherToken tok)
{
    CypherAstReturn *ret;
    CypherAstReturnItem *ri;
    CypherAstLiteralBool *b;

    ret = MAKE_AST(CypherAstReturn, CYP_AST_RETURN, tok.line, tok.column);
    ret->distinct = false;
    ret->return_star = false;
    ret->is_finish = false;
    cypher_ast_list_init(&ret->items);
    cypher_ast_list_init(&ret->sort_items);
    ret->order_by = NULL;
    ret->skip_expr = NULL;
    ret->limit_expr = NULL;
    ret->where = NULL;
    ri = MAKE_AST(CypherAstReturnItem, CYP_AST_RETURN_ITEM, tok.line, tok.column);
    b = MAKE_AST(CypherAstLiteralBool, CYP_AST_LITERAL_BOOL, tok.line, tok.column);
    b->value = true;
    ri->expr = (CypherAstNode *) b;
    ri->alias = NULL;
    cypher_ast_list_append(&ret->items, (CypherAstNode *) ri);
    return (CypherAstNode *) ret;
}

/* RETURN expr AS alias: a pattern comprehension's projection, as its
 * variable-length query returns it. */
static CypherAstNode *
make_return_expr(CypherAstNode *expr, const char *alias, CypherToken tok)
{
    CypherAstReturn *ret = (CypherAstReturn *) make_return_true(tok);
    CypherAstReturnItem *ri = (CypherAstReturnItem *) ret->items.items[0];

    ri->expr = expr;
    ri->alias = pstrdup(alias);
    return (CypherAstNode *) ret;
}

/* The relationships of a pattern (CYP_AST_PATTERN or CYP_AST_PATTERN_PATH),
 * up to `max`; the count, which may exceed max. */
static int
pattern_relationships(CypherAstNode *pattern, CypherAstRelPattern **out, int max)
{
    int         n = 0;
    int         i;

    check_stack_depth();

    CHECK_FOR_INTERRUPTS();

    if (pattern == NULL)
        return 0;
    if (pattern->tag == CYP_AST_PATTERN)
    {
        CypherAstPattern *pat = (CypherAstPattern *) pattern;

        for (i = 0; i < pat->paths.count; i++)
            n += pattern_relationships(pat->paths.items[i], out + Min(n, max),
                                       Max(max - n, 0));
        return n;
    }
    if (pattern->tag == CYP_AST_PATTERN_PATH)
    {
        CypherAstPatternPath *pp = (CypherAstPatternPath *) pattern;

        for (i = 0; i < pp->elements.count; i++)
        {
            CypherAstNode *e = pp->elements.items[i];

            if (e != NULL && e->tag == CYP_AST_REL_PATTERN)
            {
                if (n < max)
                    out[n] = (CypherAstRelPattern *) e;
                n++;
            }
        }
    }
    return n;
}

/*
 * Whether an expression's pattern must be answered by a planned MATCH
 * (cypher_ast.h).  The expression evaluators -- the one-hop SQL, the
 * subquery probes, the comprehension's join and its native count -- walk
 * one hop per relationship and keep no two of them distinct, so a planned
 * MATCH answers:
 *   - a variable-length relationship (a quantified path pattern included,
 *     which parses to one);
 *   - two or more relationships, unless no edge could serve two of them
 *     and each is walked in its direction: every one directed, with a
 *     single type, the types all different (the shape that the
 *     evaluator's two-hop probe of the store and the comprehension's count
 *     read from the store serve).
 */
bool
cypher_pattern_needs_match(CypherAstNode *pattern)
{
#define NEEDS_MATCH_MAX 16
    CypherAstRelPattern *rels[NEEDS_MATCH_MAX];
    int         n = pattern_relationships(pattern, rels, NEEDS_MATCH_MAX);
    int         i;
    int         j;

    if (n > NEEDS_MATCH_MAX)
        return true;
    for (i = 0; i < n; i++)
        if (rels[i]->var_length)
            return true;
    if (n < 2)
        return false;
    for (i = 0; i < n; i++)
        if (rels[i]->direction == CYP_REL_BOTH || rels[i]->types.count != 1 ||
            rels[i]->types.items[0]->tag != CYP_AST_LITERAL_STRING)
            return true;
    for (i = 0; i < n; i++)
        for (j = i + 1; j < n; j++)
            if (strcmp(((CypherAstLiteralString *) rels[i]->types.items[0])->value,
                       ((CypherAstLiteralString *) rels[j]->types.items[0])->value) == 0)
                return true;
    return false;
#undef NEEDS_MATCH_MAX
}

/*
 * `MATCH <pattern> [WHERE <where>] <ret>` as a full query.  An expression
 * whose pattern needs it (cypher_pattern_needs_match) -- a pattern
 * predicate, an EXISTS or COUNT body, size(), a pattern comprehension --
 * is answered by it: the planner walks the pattern as a MATCH does
 * (variable-length bounds, the zero-length row, trails, maps, the end's
 * constraints, every relationship distinct).  The expression keeps its
 * pattern for the analyzer's checks; evaluation reads the query.
 */
static CypherAstNode *
pattern_match_query(CypherAstNode *pattern, CypherAstNode *where,
                    CypherAstNode *ret, CypherToken tok)
{
    CypherAstMatch *m = MAKE_AST(CypherAstMatch, CYP_AST_MATCH, tok.line, tok.column);
    CypherAstSingleQuery *sq = MAKE_AST(CypherAstSingleQuery, CYP_AST_SINGLE_QUERY,
                                        tok.line, tok.column);
    CypherAstQuery *q = MAKE_AST(CypherAstQuery, CYP_AST_QUERY, tok.line, tok.column);

    if (pattern->tag == CYP_AST_PATTERN_PATH)
    {
        CypherAstPattern *pat = MAKE_AST(CypherAstPattern, CYP_AST_PATTERN,
                                         tok.line, tok.column);

        cypher_ast_list_init(&pat->paths);
        cypher_ast_list_append(&pat->paths, pattern);
        pattern = (CypherAstNode *) pat;
    }
    m->optional = false;
    m->pattern = pattern;
    m->where = where;
    m->pattern_where = NULL;
    m->graph_name = NULL;
    m->shortest_mode = CYP_SHORTEST_NONE;
    m->shortest_k = 0;
    cypher_ast_list_init(&sq->clauses);
    cypher_ast_list_append(&sq->clauses, (CypherAstNode *) m);
    cypher_ast_list_append(&sq->clauses, ret);
    cypher_ast_list_init(&q->parts);
    cypher_ast_list_append(&q->parts, (CypherAstNode *) sq);
    return (CypherAstNode *) q;
}

/* Whether a RETURN closing MATCH clauses has one row per MATCH row (no
 * aggregate, paging or filter; for COUNT no DISTINCT either), so the
 * MATCH-only form answers for it.  An item that is anything but a name,
 * a property read, a literal or a parameter sends the body down the
 * full-query path, which answers every RETURN. */
static bool
return_keeps_match_rows(CypherAstReturn *ret, bool is_count)
{
    int         i;

    if (ret->skip_expr != NULL || ret->limit_expr != NULL ||
        ret->where != NULL || ret->is_finish)
        return false;
    if (is_count && ret->distinct)
        return false;
    for (i = 0; i < ret->items.count; i++)
    {
        CypherAstNode *e = ((CypherAstReturnItem *) ret->items.items[i])->expr;

        while (e != NULL && e->tag == CYP_AST_PROP_ACCESS)
            e = ((CypherAstPropAccess *) e)->expr;
        if (e == NULL)
            return false;
        switch (e->tag)
        {
            case CYP_AST_IDENT:
            case CYP_AST_PARAM:
            case CYP_AST_LITERAL_INT:
            case CYP_AST_LITERAL_FLOAT:
            case CYP_AST_LITERAL_STRING:
            case CYP_AST_LITERAL_BOOL:
            case CYP_AST_LITERAL_NULL:
                break;
            default:
                return false;
        }
    }
    return true;
}

/* The first updating clause of a query body, a CALL { } body's included,
 * or NULL. */
static CypherAstNode *
body_updating_clause(CypherAstNode *query)
{
    CypherAstQuery *q;
    int         i, j;

    check_stack_depth();

    CHECK_FOR_INTERRUPTS();

    if (query == NULL || query->tag != CYP_AST_QUERY)
        return NULL;
    q = (CypherAstQuery *) query;
    for (i = 0; i < q->parts.count; i++)
    {
        CypherAstSingleQuery *sq = (CypherAstSingleQuery *) q->parts.items[i];

        if (sq == NULL || sq->base.tag != CYP_AST_SINGLE_QUERY)
            continue;
        for (j = 0; j < sq->clauses.count; j++)
        {
            CypherAstNode *c = sq->clauses.items[j];

            switch (c->tag)
            {
                case CYP_AST_CREATE:
                case CYP_AST_MERGE:
                case CYP_AST_DELETE:
                case CYP_AST_SET:
                case CYP_AST_REMOVE:
                case CYP_AST_FOREACH:
                    return c;
                case CYP_AST_CALL_SUBQUERY:
                {
                    CypherAstNode *u = body_updating_clause(
                        ((CypherAstCallSubquery *) c)->inner_query);

                    if (u != NULL)
                        return u;
                    break;
                }
                default:
                    break;
            }
        }
    }
    return NULL;
}

/* A COLLECT body reads only, and every part ends in a RETURN of one
 * column: the list's elements.  Neo4j refuses the rest at compile time:
 * an updating clause (InvalidClauseComposition), parts of different
 * widths, and any other end -- two columns, RETURN * (even over one
 * name), a WITH or FINISH -- with "A Collect Expression must end with a
 * single return column". */
static bool
check_collect_body(CypherParser *p, CypherAstNode *query)
{
    CypherAstQuery *q;
    int         i;
    int         width0 = 0;

    if (body_updating_clause(query) != NULL)
    {
        parser_error(p, "SyntaxError: InvalidClauseComposition: a COLLECT "
                        "subquery cannot contain an updating clause");
        return false;
    }
    if (query == NULL || query->tag != CYP_AST_QUERY)
        return true;
    q = (CypherAstQuery *) query;
    for (i = 0; i < q->parts.count; i++)
    {
        CypherAstSingleQuery *sq = (CypherAstSingleQuery *) q->parts.items[i];
        CypherAstNode *last = NULL;
        int         width = -1;

        if (sq != NULL && sq->base.tag == CYP_AST_SINGLE_QUERY &&
            sq->clauses.count > 0)
            last = sq->clauses.items[sq->clauses.count - 1];
        if (last != NULL && last->tag == CYP_AST_RETURN &&
            !((CypherAstReturn *) last)->return_star &&
            !((CypherAstReturn *) last)->is_finish)
            width = ((CypherAstReturn *) last)->items.count;
        if (i == 0)
            width0 = width;
        else if (width != width0)
        {
            parser_error(p, "SyntaxError: DifferentColumnsInUnion: all "
                            "sub queries in a UNION must return the same "
                            "columns");
            return false;
        }
    }
    if (width0 != 1)
    {
        parser_error(p, "SyntaxError: A Collect Expression must end with a "
                        "single return column");
        return false;
    }
    return true;
}

/* The body after `EXISTS {` or `COUNT {`, through its closing brace. */
static bool
parse_subquery_body(CypherParser *p, CypherAstExistsSubquery *sub,
                    CypherToken tok, bool is_count)
{
    CypherAstList first;
    CypherToken first_tok;
    bool        have_first = false;

    cypher_ast_list_init(&first);
    memset(&first_tok, 0, sizeof(first_tok));

    sub->pattern = NULL;
    sub->where = NULL;
    sub->inner_query = NULL;
    cypher_ast_list_init(&sub->match_clauses);

    /* a bare pattern: (n)-->(m) [WHERE ...] */
    if (parser_check(p, CYP_TOK_LPAREN))
    {
        sub->pattern = parse_pattern(p);
        if (p->had_error)
            return false;
        if (parser_match(p, CYP_TOK_WHERE))
        {
            sub->where = parse_expr(p);
            if (p->had_error)
                return false;
        }
        hoist_pattern_wheres(p, sub->pattern, &sub->where, NULL);
        if (p->had_error)
            return false;
        if (cypher_pattern_needs_match(sub->pattern))
            sub->inner_query = pattern_match_query(sub->pattern, sub->where,
                                                   make_return_true(tok), tok);
        parser_expect(p, CYP_TOK_RBRACE);
        return !p->had_error;
    }

    /* MATCH clauses only, perhaps closed by a RETURN that keeps their
     * rows.  Anything more is a full query, which goes on from the clauses
     * read so far: they are its first, and are not read again.  Reading
     * the body again from its start read every subquery nested in it
     * twice, so a body nested d deep cost 2^d. */
    if (parser_check(p, CYP_TOK_MATCH))
    {
        bool        match_only = false;

        first_tok = parser_peek(p);
        have_first = true;
        while (parser_check(p, CYP_TOK_MATCH))
        {
            CypherAstNode *m;

            parser_next(p);
            m = parse_match(p, false);
            if (p->had_error)
                return false;
            cypher_ast_list_append(&first, m);
        }
        if (parser_check(p, CYP_TOK_RBRACE))
            match_only = true;
        else if (parser_check(p, CYP_TOK_RETURN))
        {
            CypherAstNode *ret;

            parser_next(p);
            ret = parse_return(p);
            if (p->had_error)
                return false;
            cypher_ast_list_append(&first, ret);
            match_only = parser_check(p, CYP_TOK_RBRACE) &&
                ret != NULL && ret->tag == CYP_AST_RETURN &&
                return_keeps_match_rows((CypherAstReturn *) ret, is_count);
        }
        /* a pattern the evaluators cannot walk (cypher_pattern_needs_match):
         * the full query, which the planner walks as a MATCH */
        if (match_only)
        {
            int         mi;

            for (mi = 0; mi < first.count && match_only; mi++)
                if (first.items[mi]->tag == CYP_AST_MATCH &&
                    cypher_pattern_needs_match(((CypherAstMatch *) first.items[mi])->pattern))
                    match_only = false;
        }
        if (match_only)
        {
            int         mi;

            for (mi = 0; mi < first.count; mi++)
                if (first.items[mi]->tag == CYP_AST_MATCH)
                    cypher_ast_list_append(&sub->match_clauses, first.items[mi]);
            parser_expect(p, CYP_TOK_RBRACE);
            return !p->had_error;
        }
    }

    /* a full query */
    {
        CypherAstNode *query;
        CypherAstNode *upd;
        CypherAstQuery *q;
        int         i;

        p->clause_depth++;
        query = have_first ? parse_query_from(p, &first, &first_tok)
            : parse_query(p);
        p->clause_depth--;
        if (p->had_error || query == NULL)
            return false;
        upd = body_updating_clause(query);
        if (upd != NULL)
        {
            parser_error(p, is_count
                ? "SyntaxError: InvalidClauseComposition: a COUNT subquery cannot contain an updating clause"
                : "SyntaxError: InvalidClauseComposition: an EXISTS subquery cannot contain an updating clause");
            return false;
        }
        /* each part answers its rows: one that ends without a RETURN
         * returns true per row */
        if (query->tag == CYP_AST_QUERY)
        {
            q = (CypherAstQuery *) query;
            for (i = 0; i < q->parts.count; i++)
            {
                CypherAstSingleQuery *sq =
                    (CypherAstSingleQuery *) q->parts.items[i];
                CypherAstNode *last;

                if (sq == NULL || sq->base.tag != CYP_AST_SINGLE_QUERY)
                    continue;
                last = (sq->clauses.count > 0)
                    ? sq->clauses.items[sq->clauses.count - 1] : NULL;
                if (last == NULL ||
                    (last->tag != CYP_AST_RETURN && last->tag != CYP_AST_FINISH))
                    cypher_ast_list_append(&sq->clauses, make_return_true(tok));
            }
        }
        parser_expect(p, CYP_TOK_RBRACE);
        if (p->had_error)
            return false;
        sub->inner_query = query;
        return true;
    }
}

/* ============================================================================
 * REDUCE expression: reduce(accumulator = init, variable IN list | expr)
 * Called after consuming 'reduce' and '('
 * ============================================================================ */

static CypherAstNode *
parse_reduce_expr(CypherParser *p, CypherToken start_tok)
{
    CypherAstReduce *red;
    CypherToken acc_tok, var_tok;

    red = MAKE_AST(CypherAstReduce, CYP_AST_REDUCE,
                   start_tok.line, start_tok.column);

    /* accumulator name */
    acc_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    red->accumulator = ident_value(acc_tok);

    /* '=' */
    parser_expect(p, CYP_TOK_EQ);
    if (p->had_error)
        return NULL;

    /* initial value expression */
    red->init_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* ',' */
    parser_expect(p, CYP_TOK_COMMA);
    if (p->had_error)
        return NULL;

    /* iteration variable */
    var_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    red->variable = ident_value(var_tok);

    /* IN */
    parser_expect(p, CYP_TOK_IN);
    if (p->had_error)
        return NULL;

    /* list expression */
    red->list_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* '|' */
    parser_expect(p, CYP_TOK_PIPE);
    if (p->had_error)
        return NULL;

    /* accumulation expression */
    red->expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* ')' */
    parser_expect(p, CYP_TOK_RPAREN);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) red;
}

/*
 * allReduce(acc = init, x IN list | reducer, predicate)
 * Called after consuming 'allReduce' and '('
 */
static CypherAstNode *
parse_allreduce_expr(CypherParser *p, CypherToken start_tok)
{
    CypherAstAllReduce *ar;
    CypherToken acc_tok, var_tok;

    ar = MAKE_AST(CypherAstAllReduce, CYP_AST_ALLREDUCE,
                   start_tok.line, start_tok.column);

    /* accumulator name */
    acc_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    ar->accumulator = ident_value(acc_tok);

    /* '=' */
    parser_expect(p, CYP_TOK_EQ);
    if (p->had_error)
        return NULL;

    /* initial value expression */
    ar->init_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* ',' */
    parser_expect(p, CYP_TOK_COMMA);
    if (p->had_error)
        return NULL;

    /* iteration variable */
    var_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    ar->variable = ident_value(var_tok);

    /* IN */
    parser_expect(p, CYP_TOK_IN);
    if (p->had_error)
        return NULL;

    /* list expression */
    ar->list_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* '|' */
    parser_expect(p, CYP_TOK_PIPE);
    if (p->had_error)
        return NULL;

    /* reducer expression */
    ar->expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* ',' */
    parser_expect(p, CYP_TOK_COMMA);
    if (p->had_error)
        return NULL;

    /* predicate expression */
    ar->predicate = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* ')' */
    parser_expect(p, CYP_TOK_RPAREN);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) ar;
}

/* ============================================================================
 * FOREACH clause: FOREACH (variable IN list | update_clauses)
 * Called after consuming 'FOREACH'
 * ============================================================================ */

static CypherAstNode *
parse_foreach(CypherParser *p)
{
    CypherAstForeach *fe;
    CypherToken tok, var_tok;

    tok = parser_peek(p);
    fe = MAKE_AST(CypherAstForeach, CYP_AST_FOREACH,
                  tok.line, tok.column);
    cypher_ast_list_init(&fe->clauses);

    /* '(' */
    parser_expect(p, CYP_TOK_LPAREN);
    if (p->had_error)
        return NULL;

    /* variable */
    var_tok = parser_expect_name(p);
    if (p->had_error)
        return NULL;
    fe->variable = ident_value(var_tok);

    /* IN */
    parser_expect(p, CYP_TOK_IN);
    if (p->had_error)
        return NULL;

    /* list expression */
    fe->list_expr = parse_expr(p);
    if (p->had_error)
        return NULL;

    /* '|' */
    parser_expect(p, CYP_TOK_PIPE);
    if (p->had_error)
        return NULL;

    /* One or more update clauses (CREATE, SET, DELETE, MERGE, REMOVE, FOREACH).
     * FOREACH bodies can recurse arbitrarily — bump clause_depth so the
     * parse_clause guard fires on attacker-controlled deep nests. */
    p->clause_depth++;
    while (!parser_check(p, CYP_TOK_RPAREN) && !parser_check(p, CYP_TOK_EOF))
    {
        CypherAstNode *clause = parse_clause(p);
        if (p->had_error) {
            p->clause_depth--;
            return NULL;
        }
        cypher_ast_list_append(&fe->clauses, clause);
    }
    p->clause_depth--;

    if (fe->clauses.count == 0)
    {
        parser_error(p, "FOREACH requires at least one update clause");
        return NULL;
    }

    /* ')' */
    parser_expect(p, CYP_TOK_RPAREN);
    if (p->had_error)
        return NULL;

    return (CypherAstNode *) fe;
}

/* ============================================================================
 * Schema DDL Parsing
 * ============================================================================ */

/*
 * Helper: check if next token is IDENT matching a context-sensitive keyword.
 * Returns true and consumes the token if matched, false otherwise.
 */
static bool
parser_match_ident(CypherParser *p, const char *keyword)
{
    CypherToken tok = parser_peek(p);
    if (tok.type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(tok);
        if (pg_strcasecmp(text, keyword) == 0)
        {
            parser_next(p);
            pfree(text);
            return true;
        }
        pfree(text);
    }
    return false;
}

/*
 * Match IF EXISTS.  IF counts only when EXISTS follows it, so a name
 * spelled `if` is still a name.
 */
static bool
parser_match_if_exists(CypherParser *p)
{
    CypherLexer save = p->lexer;
    CypherToken tok;

    if (!parser_match_ident(p, "if"))
        return false;
    tok = parser_peek(p);
    if (tok.type == CYP_TOK_EXISTS)
    {
        parser_next(p);
        return true;
    }
    p->lexer = save;
    return false;
}

/* IF NOT EXISTS, consumed when all three words are next; otherwise
 * nothing is consumed. */
static bool
parser_match_if_not_exists(CypherParser *p)
{
    CypherLexer save = p->lexer;
    const char *const rest[] = {"not", "exists"};
    int         i;

    if (!parser_match_ident(p, "if"))
        return false;
    for (i = 0; i < 2; i++)
    {
        char   *text = token_to_string(parser_peek(p));
        bool    ok = pg_strcasecmp(text, rest[i]) == 0;

        pfree(text);
        if (!ok)
        {
            p->lexer = save;
            return false;
        }
        parser_next(p);
    }
    return true;
}

/*
 * Parse: CREATE CONSTRAINT [name] FOR (n:Label) REQUIRE n.prop IS UNIQUE
 * Parse: CREATE CONSTRAINT [name] FOR (n:Label) REQUIRE n.prop IS NOT NULL
 * Parse: CREATE CONSTRAINT [name] FOR (n:Label) REQUIRE (n.p1, n.p2) IS NODE KEY
 * Parse: CREATE CONSTRAINT [name] FOR ()-[r:TYPE]-() REQUIRE r.prop IS NOT NULL
 *
 * Also supports the older syntax:
 *   CREATE CONSTRAINT ON (n:Label) ASSERT n.prop IS UNIQUE
 *
 * Called after CREATE CONSTRAINT has been consumed.
 */
static CypherAstNode *
parse_create_constraint(CypherParser *p)
{
    CypherAstCreateConstraint *cc;
    CypherToken tok;
    char *var_name;
    char *prop_name;
    bool is_edge = false;
    int prop_capacity = 4;

    tok = parser_peek(p);
    cc = MAKE_AST(CypherAstCreateConstraint, CYP_AST_CREATE_CONSTRAINT,
                  tok.line, tok.column);
    cc->constraint_name = NULL;
    cc->label = NULL;
    cc->is_edge = false;
    cc->if_not_exists = false;
    cc->kind = CYP_CONSTRAINT_UNIQUE;
    cc->properties = palloc(prop_capacity * sizeof(char *));
    cc->property_count = 0;

    /* Optional constraint name (before FOR/ON) */
    if (parser_peek(p).type == CYP_TOK_IDENT)
    {
        CypherToken name_tok = parser_peek(p);
        char *text = token_to_string(name_tok);

        /* A quoted name is a name whatever it spells; unquoted, FOR and
         * IF begin the rest of the statement. */
        if (name_tok.start[0] == '`' ||
            (pg_strcasecmp(text, "for") != 0 && pg_strcasecmp(text, "if") != 0))
        {
            /* This is a constraint name, its quotes removed */
            cc->constraint_name = ident_value(name_tok);
            parser_next(p);
        }
        pfree(text);
    }

    /* Optional IF NOT EXISTS, after the name */
    if (parser_peek(p).type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(parser_peek(p));
        bool  is_if = pg_strcasecmp(text, "if") == 0;

        pfree(text);
        if (is_if)
        {
            const char *const expected[] = {"not", "exists"};
            int         i;

            parser_next(p);
            for (i = 0; i < 2; i++)
            {
                text = token_to_string(parser_peek(p));
                if (pg_strcasecmp(text, expected[i]) != 0)
                {
                    pfree(text);
                    parser_error(p, "Expected NOT EXISTS after IF");
                    return NULL;
                }
                pfree(text);
                parser_next(p);
            }
            cc->if_not_exists = true;
        }
    }

    /* FOR, or ON in the older syntax — FOR may be keyword token or ident */
    if (!parser_match(p, CYP_TOK_FOR) &&
        !parser_match_ident(p, "for") &&
        !parser_match(p, CYP_TOK_ON))
    {
        parser_error(p, "Expected FOR or ON after CREATE CONSTRAINT [name]");
        return NULL;
    }

    /* Pattern: (n:Label) or ()-[r:TYPE]-() */
    parser_expect(p, CYP_TOK_LPAREN);
    if (p->had_error)
        return NULL;

    if (parser_check(p, CYP_TOK_RPAREN))
    {
        /* ()-[r:TYPE]-() relationship constraint pattern */
        parser_next(p);  /* consume ')' */
        is_edge = true;
        cc->is_edge = true;

        /* Expect '-' '[' */
        parser_expect(p, CYP_TOK_DASH);
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_LBRACKET);
        if (p->had_error) return NULL;

        /* r:TYPE */
        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        var_name = ident_value(tok);

        parser_expect(p, CYP_TOK_COLON);
        if (p->had_error) return NULL;
        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        cc->label = ident_value(tok);

        parser_expect(p, CYP_TOK_RBRACKET);
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_DASH);
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_LPAREN);
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_RPAREN);
        if (p->had_error) return NULL;
    }
    else
    {
        /* (n:Label) node constraint pattern */
        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error)
            return NULL;
        var_name = ident_value(tok);

        parser_expect(p, CYP_TOK_COLON);
        if (p->had_error)
            return NULL;

        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error)
            return NULL;
        cc->label = ident_value(tok);

        parser_expect(p, CYP_TOK_RPAREN);
        if (p->had_error)
            return NULL;
    }

    /* REQUIRE, or ASSERT as older Cypher versions spell it */
    if (!parser_match_ident(p, "require") && !parser_match_ident(p, "assert"))
    {
        parser_error(p, "Expected REQUIRE or ASSERT after constraint pattern");
        return NULL;
    }

    /*
     * Property list: n.prop or (n.prop1, n.prop2)
     * For relationship constraints, also allow: r IS UNIQUE [PER SOURCE|TARGET]
     * (no property access — constrains the relationship itself)
     */
    if (is_edge && parser_check(p, CYP_TOK_IDENT))
    {
        /* Peek ahead: if next is IS (not DOT), this is "r IS UNIQUE" form */
        CypherToken next1 = parser_peek(p);
        /* Save position — look ahead past the ident */
        parser_next(p);  /* consume var name */
        if (parser_check(p, CYP_TOK_IS))
        {
            /* "r IS UNIQUE [PER SOURCE|TARGET]" — relationship-level constraint */
            cc->property_count = 0;
            goto parse_constraint_kind;
        }
        else if (parser_check(p, CYP_TOK_DOT))
        {
            /* "r.prop IS ..." — property-level, continue normal parsing */
            parser_next(p);  /* consume '.' */
            tok = parser_expect(p, CYP_TOK_IDENT);
            if (p->had_error) return NULL;
            prop_name = ident_value(tok);
            cc->properties[0] = prop_name;
            cc->property_count = 1;
        }
        else
        {
            parser_error(p, "Expected IS or . after variable in constraint");
            return NULL;
        }
        (void) next1;
    }
    else if (parser_check(p, CYP_TOK_LPAREN))
    {
        /* Composite: (n.prop1, n.prop2) */
        parser_next(p);  /* consume '(' */
        for (;;)
        {
            /* Expect var.prop */
            parser_expect(p, CYP_TOK_IDENT);  /* var name (skip) */
            if (p->had_error) return NULL;
            parser_expect(p, CYP_TOK_DOT);
            if (p->had_error) return NULL;
            tok = parser_expect(p, CYP_TOK_IDENT);
            if (p->had_error) return NULL;
            prop_name = ident_value(tok);

            if (cc->property_count >= prop_capacity)
            {
                if (prop_capacity > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("too many properties in CREATE CONSTRAINT")));
                prop_capacity *= 2;
                char **new_props = palloc(prop_capacity * sizeof(char *));
                memcpy(new_props, cc->properties,
                       cc->property_count * sizeof(char *));
                pfree(cc->properties);
                cc->properties = new_props;
            }
            cc->properties[cc->property_count++] = prop_name;

            if (!parser_match(p, CYP_TOK_COMMA))
                break;
        }
        parser_expect(p, CYP_TOK_RPAREN);
        if (p->had_error) return NULL;
    }
    else
    {
        /* Single: n.prop */
        parser_expect(p, CYP_TOK_IDENT);  /* var name (skip) */
        if (p->had_error) return NULL;
        parser_expect(p, CYP_TOK_DOT);
        if (p->had_error) return NULL;
        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        prop_name = ident_value(tok);
        cc->properties[0] = prop_name;
        cc->property_count = 1;
    }

parse_constraint_kind:
    /* IS UNIQUE / IS NOT NULL / IS NODE KEY */
    parser_expect(p, CYP_TOK_IS);
    if (p->had_error) return NULL;

    if (parser_match(p, CYP_TOK_NOT))
    {
        /* IS NOT NULL */
        if (!parser_match(p, CYP_TOK_NULL_LIT))
        {
            parser_error(p, "Expected NULL after IS NOT");
            return NULL;
        }
        cc->kind = CYP_CONSTRAINT_NOT_NULL;
    }
    else if (parser_match_ident(p, "unique"))
    {
        /*
         * IS UNIQUE — for relationship constraints without properties,
         * check for optional PER SOURCE/TARGET modifier.
         */
        if (is_edge && cc->property_count == 0)
        {
            /* Check for PER SOURCE or PER TARGET */
            if (parser_match_ident(p, "per"))
            {
                if (parser_match_ident(p, "source"))
                    cc->kind = CYP_CONSTRAINT_REL_UNIQUE_SOURCE;
                else if (parser_match_ident(p, "target"))
                    cc->kind = CYP_CONSTRAINT_REL_UNIQUE_TARGET;
                else
                {
                    parser_error(p, "Expected SOURCE or TARGET after PER");
                    return NULL;
                }
            }
            else
            {
                cc->kind = CYP_CONSTRAINT_REL_UNIQUE;
            }
        }
        else
        {
            cc->kind = CYP_CONSTRAINT_UNIQUE;
        }
    }
    else if (parser_match_ident(p, "node"))
    {
        /* IS NODE KEY */
        if (!parser_match_ident(p, "key"))
        {
            parser_error(p, "Expected KEY after NODE");
            return NULL;
        }
        cc->kind = CYP_CONSTRAINT_NODE_KEY;
    }
    else if (parser_match(p, CYP_TOK_DOUBLECOLON))
    {
        /* IS :: TYPE — property type constraint */
        tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        cc->kind = CYP_CONSTRAINT_TYPE_CHECK;
        cc->type_name = ident_value(tok);
    }
    else
    {
        parser_error(p, "Expected UNIQUE, NOT NULL, NODE KEY, or :: TYPE after IS");
        return NULL;
    }

    (void) var_name;  /* var_name is for syntax only */
    return (CypherAstNode *) cc;
}

/*
 * Parse: DROP CONSTRAINT name [IF EXISTS], or DROP CONSTRAINT IF EXISTS name
 * Called after DROP has been consumed.
 */
static CypherAstNode *
parse_drop_constraint(CypherParser *p)
{
    CypherAstDropConstraint *dc;
    CypherToken tok;

    /* Expect CONSTRAINT (context-sensitive) */
    if (!parser_match_ident(p, "constraint"))
    {
        parser_error(p, "Expected CONSTRAINT after DROP");
        return NULL;
    }

    tok = parser_peek(p);
    dc = MAKE_AST(CypherAstDropConstraint, CYP_AST_DROP_CONSTRAINT,
                  tok.line, tok.column);
    dc->if_exists = parser_match_if_exists(p);

    /* Constraint name */
    tok = parser_expect(p, CYP_TOK_IDENT);
    if (p->had_error)
        return NULL;
    dc->constraint_name = ident_value(tok);
    if (!dc->if_exists)
        dc->if_exists = parser_match_if_exists(p);

    return (CypherAstNode *) dc;
}

/*
 * Parse one type of a procedure signature and return it upper-cased:
 * a name (keywords such as ANY and NODE included), or LIST<type> with
 * the element type parsed the same way, so LIST<LIST<INTEGER>> nests.
 * An element type may carry its own '?', kept in the text.  Returns NULL
 * after reporting a parse error.
 */
static char *
parse_proc_signature_type(CypherParser *p)
{
    CypherToken tok = parser_expect_ident_or_keyword(p);
    StringInfoData buf;
    char *c;

    check_stack_depth();

    CHECK_FOR_INTERRUPTS();

    if (p->had_error)
        return NULL;
    initStringInfo(&buf);
    appendStringInfoString(&buf, ident_value(tok));
    for (c = buf.data; *c; c++)
        if (*c >= 'a' && *c <= 'z')
            *c = (char) (*c - 'a' + 'A');
    if (strcmp(buf.data, "LIST") == 0 && parser_match(p, CYP_TOK_LT))
    {
        char *elem = parse_proc_signature_type(p);

        if (elem == NULL)
            return NULL;
        appendStringInfo(&buf, "<%s", elem);
        if (parser_match(p, CYP_TOK_QUESTION))
            appendStringInfoChar(&buf, '?');
        if (!parser_match(p, CYP_TOK_GT))
        {
            parser_error(p, "Expected '>' to close a LIST element type in procedure signature");
            return NULL;
        }
        appendStringInfoChar(&buf, '>');
    }
    return buf.data;
}

/*
 * Parse one of the comma-separated (name :: TYPE?) entries in a procedure
 * signature.  Returns true on success.  Allocates and fills *names/types/
 * nullable arrays with `*count_out` entries.  On entry, the opening LPAREN
 * has not yet been consumed.  When `yield_section` is true, an empty list
 * `()` is allowed (zero-yield procedures).
 *
 * Grammar:
 *   '(' [name '::' type ['?'] (',' name '::' type ['?'])*] ')'
 *   type: name | 'LIST' '<' type ['?'] '>'
 */
static bool
parse_proc_signature_list(CypherParser *p,
                          char ***names_out,
                          char ***types_out,
                          bool **nullable_out,
                          int *count_out,
                          bool yield_section)
{
    char **names = NULL;
    char **types = NULL;
    bool  *nullable = NULL;
    int    cap = 4, count = 0;

    *names_out = NULL;
    *types_out = NULL;
    *nullable_out = NULL;
    *count_out = 0;

    if (!parser_match(p, CYP_TOK_LPAREN))
    {
        parser_error(p, "Expected '(' in procedure signature");
        return false;
    }

    /* Empty signature ()? */
    if (parser_match(p, CYP_TOK_RPAREN))
    {
        (void) yield_section;  /* both arg-list and yield-list allow empty */
        return true;
    }

    names = palloc(cap * sizeof(char *));
    types = palloc(cap * sizeof(char *));
    nullable = palloc(cap * sizeof(bool));

    do {
        CypherToken name_tok = parser_peek(p);
        char       *type_name;

        /* Accept IDENT or any common keyword that's plausibly used as
         * a parameter name (TCK declarations use `in :: INTEGER?`, where
         * `in` is the IN keyword).  This is permissive because Cypher
         * spec allows keywords as parameter names. */
        if (name_tok.type == CYP_TOK_IDENT ||
            name_tok.type == CYP_TOK_IN ||
            name_tok.type == CYP_TOK_AS ||
            name_tok.type == CYP_TOK_ON ||
            name_tok.type == CYP_TOK_BY ||
            name_tok.type == CYP_TOK_OR ||
            name_tok.type == CYP_TOK_AND ||
            name_tok.type == CYP_TOK_NOT)
        {
            parser_next(p);  /* consume the name token */
        }
        else
        {
            parser_error(p, "Expected parameter name in procedure signature");
            return false;
        }

        if (!parser_match(p, CYP_TOK_DOUBLECOLON))
        {
            parser_error(p, "Expected '::' after parameter name");
            return false;
        }

        /* The type, stored upper-cased: a name, or LIST<element type>
         * with the element type nested to any depth. */
        type_name = parse_proc_signature_type(p);
        if (type_name == NULL) return false;

        if (count >= cap)
        {
            if (cap > INT_MAX / 2)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("too many parameters in procedure signature")));
            cap *= 2;
            names    = repalloc(names,    cap * sizeof(char *));
            types    = repalloc(types,    cap * sizeof(char *));
            nullable = repalloc(nullable, cap * sizeof(bool));
        }
        /* For keyword tokens (IN/AS/etc.), use token_to_string to get
         * the raw source text.  For IDENT, ident_value strips backticks. */
        if (name_tok.type == CYP_TOK_IDENT)
            names[count] = pstrdup(ident_value(name_tok));
        else
            names[count] = token_to_string(name_tok);
        types[count] = type_name;

        /* A trailing '?' marks the entry nullable. */
        nullable[count] = parser_match(p, CYP_TOK_QUESTION);
        count++;
    } while (parser_match(p, CYP_TOK_COMMA));

    if (!parser_match(p, CYP_TOK_RPAREN))
    {
        parser_error(p, "Expected ')' to close procedure signature");
        return false;
    }

    *names_out = names;
    *types_out = types;
    *nullable_out = nullable;
    *count_out = count;
    return true;
}

/*
 * Parse: CREATE PROCEDURE name(args) :: (yields) [AS { body }]
 *
 * Called after CREATE PROCEDURE has been consumed.  An AS body is
 * refused, so a procedure is a declaration only (body_query is NULL);
 * that is what the openCypher TCK's declarations need.
 */
static CypherAstNode *
parse_create_procedure(CypherParser *p)
{
    CypherAstCreateProcedure *cp;
    StringInfoData name_buf;
    CypherToken tok;

    tok = parser_peek(p);
    cp = MAKE_AST(CypherAstCreateProcedure, CYP_AST_CREATE_PROCEDURE,
                  tok.line, tok.column);

    /* Procedure name: dotted, joined with '_' to match CALL's convention.
     * Keyword tokens are valid segments (apoc.coll.union et al). */
    initStringInfo(&name_buf);
    {
        CypherToken name_tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        appendStringInfoString(&name_buf, ident_value(name_tok));
    }
    while (parser_match(p, CYP_TOK_DOT))
    {
        CypherToken part_tok = parser_expect_ident_or_keyword(p);
        if (p->had_error) return NULL;
        appendStringInfoChar(&name_buf, '_');
        appendStringInfoString(&name_buf, ident_value(part_tok));
    }
    {
        char *c;
        for (c = name_buf.data; *c; c++)
            if (*c >= 'A' && *c <= 'Z')
                *c = (char) (*c - 'A' + 'a');
    }
    cp->procedure_name = pstrdup(name_buf.data);
    pfree(name_buf.data);

    /* Argument list */
    if (!parse_proc_signature_list(p, &cp->arg_names, &cp->arg_types,
                                   &cp->arg_nullable, &cp->arg_count,
                                   false))
        return NULL;

    /* :: (yield_list) */
    if (!parser_match(p, CYP_TOK_DOUBLECOLON))
    {
        parser_error(p, "Expected '::' after procedure argument list");
        return NULL;
    }
    if (!parse_proc_signature_list(p, &cp->yield_names, &cp->yield_types,
                                   &cp->yield_nullable, &cp->yield_count,
                                   true))
        return NULL;

    /* An AS { body } is refused with a clear error rather than silently
     * dropped. */
    if (parser_peek(p).type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(parser_peek(p));
        if (pg_strcasecmp(text, "as") == 0)
        {
            pfree(text);
            parser_error(p,
                "CREATE PROCEDURE takes no AS body: it declares a "
                "signature, and a CALL of the procedure returns no rows");
            return NULL;
        }
        pfree(text);
    }

    cp->body_query = NULL;
    return (CypherAstNode *) cp;
}

/*
 * Parse: DROP PROCEDURE [IF EXISTS] name
 * Called after DROP PROCEDURE has been consumed.
 */
static CypherAstNode *
parse_drop_procedure(CypherParser *p)
{
    CypherAstDropProcedure *dp;
    CypherToken tok;
    StringInfoData name_buf;

    tok = parser_peek(p);
    dp = MAKE_AST(CypherAstDropProcedure, CYP_AST_DROP_PROCEDURE,
                  tok.line, tok.column);
    dp->if_exists = false;

    /* Optional IF EXISTS */
    if (parser_peek(p).type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(parser_peek(p));
        if (pg_strcasecmp(text, "if") == 0)
        {
            parser_next(p);  /* consume IF */
            pfree(text);
            if (!parser_match(p, CYP_TOK_EXISTS))
            {
                parser_error(p, "Expected EXISTS after IF");
                return NULL;
            }
            dp->if_exists = true;
        }
        else
        {
            pfree(text);
        }
    }

    /* Procedure name (dotted) */
    initStringInfo(&name_buf);
    {
        CypherToken name_tok = parser_expect(p, CYP_TOK_IDENT);
        if (p->had_error) return NULL;
        appendStringInfoString(&name_buf, ident_value(name_tok));
    }
    while (parser_match(p, CYP_TOK_DOT))
    {
        /* ident_or_keyword, matching CREATE PROCEDURE and CALL: namespace
         * segments are frequently Cypher keywords (apoc.coll.union,
         * apoc.map.merge).  Accepting only CYP_TOK_IDENT here would make
         * DROP fail at parse time for a name CREATE and CALL both accept
         * -- worse than a lookup miss, since IF EXISTS cannot swallow a
         * parse error. */
        CypherToken part_tok = parser_expect_ident_or_keyword(p);
        if (p->had_error) return NULL;
        appendStringInfoChar(&name_buf, '_');
        appendStringInfoString(&name_buf, ident_value(part_tok));
    }
    /* Procedure names are case-insensitive (Neo4j semantics), and both
     * CREATE PROCEDURE and CALL fold here.  DROP has to fold too or it
     * looks up a name that was never stored: CREATE test.doNothing
     * writes `test_donothing`, so an unfolded DROP searches for
     * `test_doNothing` and reports UnknownProcedure for a procedure
     * that plainly exists. */
    {
        char *c;
        for (c = name_buf.data; *c; c++)
            if (*c >= 'A' && *c <= 'Z')
                *c = (char) (*c - 'A' + 'a');
    }
    dp->procedure_name = pstrdup(name_buf.data);
    pfree(name_buf.data);

    return (CypherAstNode *) dp;
}

/*
 * Parse: SHOW CONSTRAINTS [YIELD ...]
 * Called after SHOW CONSTRAINTS has been consumed.
 */
static CypherAstNode *
parse_show_constraints(CypherParser *p, CypherToken tok)
{
    CypherAstShowConstraints *sc;

    sc = MAKE_AST(CypherAstShowConstraints, CYP_AST_SHOW_CONSTRAINTS,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) sc;
}

/*
 * Parse: SHOW TRANSACTIONS [YIELD ...]
 * Called after SHOW TRANSACTIONS has been consumed.
 */
static CypherAstNode *
parse_show_transactions(CypherParser *p, CypherToken tok)
{
    CypherAstShowTransactions *st;

    st = MAKE_AST(CypherAstShowTransactions, CYP_AST_SHOW_TRANSACTIONS,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) st;
}

/*
 * Parse: TERMINATE TRANSACTIONS id1, id2, ...
 * Called after TERMINATE TRANSACTIONS has been consumed.  Each id is a
 * string (the transactionId SHOW TRANSACTIONS prints), an integer (the
 * same process id) or a parameter holding either or a list of them; the
 * executor checks every one.
 */
static CypherAstNode *
parse_terminate_transactions(CypherParser *p)
{
    CypherAstTerminateTransactions *tt;
    CypherToken tok;

    tok = parser_peek(p);
    tt = MAKE_AST(CypherAstTerminateTransactions, CYP_AST_TERMINATE_TRANSACTIONS,
                  tok.line, tok.column);
    cypher_ast_list_init(&tt->tx_ids);

    for (;;)
    {
        CypherAstNode *id_expr;

        tok = parser_peek(p);
        if (tok.type == CYP_TOK_INTEGER_LIT)
        {
            CypherAstLiteralInt *lit;
            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralInt, CYP_AST_LITERAL_INT,
                           tok.line, tok.column);
            lit->value = tok.value.int_val;
            id_expr = (CypherAstNode *) lit;
        }
        else if (tok.type == CYP_TOK_STRING_LIT)
        {
            CypherAstLiteralString *lit;
            parser_next(p);
            lit = MAKE_AST(CypherAstLiteralString, CYP_AST_LITERAL_STRING,
                           tok.line, tok.column);
            lit->value = string_lit_value(tok);
            id_expr = (CypherAstNode *) lit;
        }
        else if (tok.type == CYP_TOK_PARAM)
        {
            CypherAstParam *param;

            parser_next(p);
            param = MAKE_AST(CypherAstParam, CYP_AST_PARAM,
                             tok.line, tok.column);
            param->name = pnstrdup(tok.start + 1, tok.length - 1);
            id_expr = (CypherAstNode *) param;
        }
        else
        {
            parser_error(p, "Expected a transaction id (a string, an integer or a parameter)");
            return NULL;
        }

        cypher_ast_list_append(&tt->tx_ids, id_expr);

        /* Check for comma separator */
        tok = parser_peek(p);
        if (tok.type != CYP_TOK_COMMA)
            break;
        parser_next(p);  /* consume comma */
    }

    return (CypherAstNode *) tt;
}

/*
 * Parse: CREATE INDEX [name] [IF NOT EXISTS] FOR (n:Label) ON (n.property)
 * Called after CREATE INDEX has been consumed.
 */
static CypherAstNode *
parse_create_index(CypherParser *p)
{
    CypherAstCreateIndex *ci;
    CypherToken          tok = parser_peek(p);
    char                *index_name = NULL;
    bool                 if_not_exists = false;
    char                *label;
    char                *property_name;

    ci = MAKE_AST(CypherAstCreateIndex, CYP_AST_CREATE_INDEX,
                  tok.line, tok.column);

    /* Optional: IF NOT EXISTS */
    if (tok.type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(tok);
        if (pg_strcasecmp(text, "if") == 0)
        {
            parser_next(p);
            pfree(text);
            /* Expect NOT */
            tok = parser_peek(p);
            text = token_to_string(tok);
            if (pg_strcasecmp(text, "not") != 0)
            {
                pfree(text);
                parser_error(p, "Expected NOT after IF");
                return NULL;
            }
            parser_next(p);
            pfree(text);
            /* Expect EXISTS */
            tok = parser_peek(p);
            text = token_to_string(tok);
            if (pg_strcasecmp(text, "exists") != 0)
            {
                pfree(text);
                parser_error(p, "Expected EXISTS after IF NOT");
                return NULL;
            }
            parser_next(p);
            pfree(text);
            if_not_exists = true;
        }
        else
        {
            /* It's a named index: CREATE INDEX myname ..., its quotes removed */
            index_name = ident_value(tok);
            parser_next(p);
            pfree(text);

            /* Check for IF NOT EXISTS after name */
            tok = parser_peek(p);
            if (tok.type == CYP_TOK_IDENT)
            {
                text = token_to_string(tok);
                if (pg_strcasecmp(text, "if") == 0)
                {
                    parser_next(p);
                    pfree(text);
                    tok = parser_peek(p);
                    text = token_to_string(tok);
                    if (pg_strcasecmp(text, "not") == 0)
                    {
                        parser_next(p);
                        pfree(text);
                        tok = parser_peek(p);
                        text = token_to_string(tok);
                        if (pg_strcasecmp(text, "exists") == 0)
                        {
                            parser_next(p);
                            pfree(text);
                            if_not_exists = true;
                        }
                        else
                        {
                            pfree(text);
                            parser_error(p, "Expected EXISTS after IF NOT");
                            return NULL;
                        }
                    }
                    else
                    {
                        pfree(text);
                        parser_error(p, "Expected NOT after IF");
                        return NULL;
                    }
                }
                else
                    pfree(text);
            }
        }
    }

    /* Expect FOR (keyword token CYP_TOK_FOR) */
    tok = parser_peek(p);
    if (tok.type == CYP_TOK_FOR)
    {
        parser_next(p);
    }
    else if (tok.type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(tok);
        if (pg_strcasecmp(text, "for") == 0)
        {
            parser_next(p);
            pfree(text);
        }
        else
        {
            pfree(text);
            parser_error(p, "Expected FOR after CREATE INDEX");
            return NULL;
        }
    }
    else
    {
        parser_error(p, "Expected FOR after CREATE INDEX");
        return NULL;
    }

    /* Expect (n:Label) */
    parser_expect(p, CYP_TOK_LPAREN);
    if (parser_check(p, CYP_TOK_RPAREN))
    {
        parser_error(p, "CREATE INDEX on a relationship property is not supported");
        return NULL;
    }
    parser_expect(p, CYP_TOK_IDENT);  /* variable name, ignored */
    parser_expect(p, CYP_TOK_COLON);
    tok = parser_expect(p, CYP_TOK_IDENT);
    label = pstrdup(token_to_string(tok));
    parser_expect(p, CYP_TOK_RPAREN);

    /* Expect ON (may be keyword or ident) */
    tok = parser_peek(p);
    {
        bool got_on = false;
        if (tok.type == CYP_TOK_IDENT)
        {
            char *text = token_to_string(tok);
            if (pg_strcasecmp(text, "on") == 0)
                got_on = true;
            pfree(text);
        }
        /* ON might also be a keyword token in some contexts */
        if (!got_on && tok.type != CYP_TOK_IDENT)
        {
            char *text = token_to_string(tok);
            if (pg_strcasecmp(text, "on") == 0)
                got_on = true;
            pfree(text);
        }
        if (!got_on)
        {
            parser_error(p, "Expected ON after label pattern");
            return NULL;
        }
        parser_next(p);
    }

    /* Expect (n.property) */
    parser_expect(p, CYP_TOK_LPAREN);
    parser_expect(p, CYP_TOK_IDENT);  /* variable name, ignored */
    parser_expect(p, CYP_TOK_DOT);
    tok = parser_expect(p, CYP_TOK_IDENT);
    property_name = pstrdup(token_to_string(tok));
    if (parser_check(p, CYP_TOK_COMMA))
    {
        parser_error(p, "CREATE INDEX on more than one property is not supported");
        return NULL;
    }
    parser_expect(p, CYP_TOK_RPAREN);

    ci->index_name = index_name;
    ci->label = label;
    ci->property_name = property_name;
    ci->if_not_exists = if_not_exists;

    return (CypherAstNode *) ci;
}

/*
 * Parse: DROP INDEX name [IF EXISTS]
 * Called after DROP INDEX has been consumed.
 */
static CypherAstNode *
parse_drop_index(CypherParser *p)
{
    CypherAstDropIndex *di;
    CypherToken         tok = parser_peek(p);
    char               *index_name;
    bool                if_exists = false;

    di = MAKE_AST(CypherAstDropIndex, CYP_AST_DROP_INDEX,
                  tok.line, tok.column);

    /* Expect index name */
    tok = parser_expect(p, CYP_TOK_IDENT);
    index_name = ident_value(tok);

    /* Optional: IF EXISTS */
    tok = parser_peek(p);
    if (tok.type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(tok);
        if (pg_strcasecmp(text, "if") == 0)
        {
            parser_next(p);
            pfree(text);
            tok = parser_peek(p);
            text = token_to_string(tok);
            if (pg_strcasecmp(text, "exists") == 0)
            {
                parser_next(p);
                pfree(text);
                if_exists = true;
            }
            else
            {
                pfree(text);
                parser_error(p, "Expected EXISTS after IF");
                return NULL;
            }
        }
        else
            pfree(text);
    }

    di->index_name = index_name;
    di->if_exists = if_exists;

    return (CypherAstNode *) di;
}

/*
 * Consume an optional YIELD clause after a SHOW subcommand that keeps its
 * own answer: YIELD *, or a list of column names, each with an optional
 * AS alias.  The list is accepted and discarded (the SHOW returns its
 * fixed set of columns), so external tools can issue the statement.  A
 * WHERE is not consumed here.  A SHOW whose YIELD or WHERE parse_show
 * hands to parse_show_query never reaches this function.
 */
static void
parse_show_optional_yield(CypherParser *p)
{
    if (parser_match(p, CYP_TOK_YIELD))
    {
        if (parser_peek(p).type == CYP_TOK_STAR)
        {
            parser_next(p);
        }
        else
        {
            do {
                CypherToken col_tok = parser_peek(p);
                if (col_tok.type != CYP_TOK_IDENT)
                    break;
                parser_next(p);
                /* optional AS alias */
                if (parser_match(p, CYP_TOK_AS))
                {
                    if (parser_peek(p).type == CYP_TOK_IDENT)
                        parser_next(p);
                }
            } while (parser_match(p, CYP_TOK_COMMA));
        }
    }
}

/*
 * Parse: SHOW INDEXES [YIELD ...]
 * Called after SHOW INDEXES has been consumed.
 */
static CypherAstNode *
parse_show_indexes(CypherParser *p, CypherToken tok)
{
    CypherAstShowIndexes *si;

    si = MAKE_AST(CypherAstShowIndexes, CYP_AST_SHOW_INDEXES,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) si;
}

/*
 * Parse: SHOW FUNCTIONS [YIELD ...]
 * Called after SHOW FUNCTIONS has been consumed.
 */
static CypherAstNode *
parse_show_functions(CypherParser *p, CypherToken tok)
{
    CypherAstShowFunctions *sf;

    sf = MAKE_AST(CypherAstShowFunctions, CYP_AST_SHOW_FUNCTIONS,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) sf;
}

/*
 * Parse: SHOW PROCEDURES [YIELD ...]
 * Called after SHOW PROCEDURES has been consumed.
 */
static CypherAstNode *
parse_show_procedures(CypherParser *p, CypherToken tok)
{
    CypherAstShowProcedures *sp;

    sp = MAKE_AST(CypherAstShowProcedures, CYP_AST_SHOW_PROCEDURES,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) sp;
}

/*
 * Parse: SHOW SETTINGS [YIELD ...]
 * Called after SHOW SETTINGS has been consumed.
 */
static CypherAstNode *
parse_show_settings(CypherParser *p, CypherToken tok)
{
    CypherAstShowSettings *ss;

    ss = MAKE_AST(CypherAstShowSettings, CYP_AST_SHOW_SETTINGS,
                  tok.line, tok.column);
    parse_show_optional_yield(p);

    return (CypherAstNode *) ss;
}

/*
 * SHOW INDEXES | CONSTRAINTS | PROCEDURES | FUNCTIONS | TRANSACTIONS |
 * SETTINGS | DATABASES followed by YIELD or WHERE, as Neo4j 5 accepts
 * them: the rows of a built-in procedure with Neo4j's columns
 * (pdb.show_indexes and the rest, cypher_exec.c),
 *
 *     SHOW INDEXES YIELD <items> [ORDER BY] [SKIP] [LIMIT] [WHERE] [RETURN ...]
 *       -> CALL pdb.show_indexes() YIELD <every column>
 *          WITH <items> [ORDER BY] [SKIP] [LIMIT] [WHERE]
 *          RETURN ... (or the items' names)
 *     SHOW INDEXES WHERE <expr>
 *       -> CALL pdb.show_indexes() YIELD <the default columns>
 *          WITH * WHERE <expr>  RETURN <the default columns>
 *
 * YIELD's body has WITH's grammar, so it is parsed as one.  Like every
 * SHOW it is the whole statement: nothing before it, and only a RETURN
 * after it.  A plain SHOW keeps its own answer.
 */
typedef struct ShowColumns
{
    const char *kind;           /* the SHOW keyword */
    const char *procedure;      /* the built-in procedure */
    int         n_default;      /* the first n columns are the default */
    const char *const *columns; /* every column, NULL-terminated */
} ShowColumns;

static const char *const show_index_columns[] = {
    "id", "name", "state", "populationPercent", "type", "entityType",
    "labelsOrTypes", "properties", "indexProvider", "owningConstraint",
    "lastRead", "readCount",
    "trackedSince", "options", "failureMessage", "createStatement", NULL
};
static const char *const show_constraint_columns[] = {
    "id", "name", "type", "entityType", "labelsOrTypes", "properties",
    "ownedIndex", "propertyType",
    "options", "createStatement", NULL
};
static const char *const show_procedure_columns[] = {
    "name", "description", "mode", "worksOnSystem",
    "signature", "argumentDescription", "returnDescription", "admin",
    "rolesExecution", "rolesBoostedExecution", "isDeprecated", "option", NULL
};
static const char *const show_function_columns[] = {
    "name", "category", "description",
    "signature", "isBuiltIn", "argumentDescription", "returnDescription",
    "aggregating", "rolesExecution", "rolesBoostedExecution", "isDeprecated", NULL
};

static const char *const show_transaction_columns[] = {
    "database", "transactionId", "currentQueryId", "connectionId",
    "clientAddress", "username", "currentQuery", "startTime", "status",
    "elapsedTime",
    "outerTransactionId", "metaData", "parameters", "planner", "runtime",
    "indexes", "currentQueryStartTime", "protocol", "requestUri",
    "currentQueryStatus", "statusDetails", "resourceInformation",
    "activeLockCount", "currentQueryActiveLockCount", "cpuTime", "waitTime",
    "idleTime", "currentQueryElapsedTime", "currentQueryCpuTime",
    "currentQueryWaitTime", "currentQueryIdleTime",
    "currentQueryAllocatedBytes", "allocatedDirectBytes",
    "estimatedUsedHeapMemory", "pageHits", "pageFaults",
    "currentQueryPageHits", "currentQueryPageFaults",
    "initializationStackTrace", NULL
};
static const char *const show_setting_columns[] = {
    "name", "value", "isDynamic", "defaultValue", "description",
    "startupValue", "isExplicitlySet", "validValues", "isDeprecated", NULL
};
static const char *const show_database_columns[] = {
    "name", "type", "aliases", "access", "address", "role", "writer",
    "requestedStatus", "currentStatus", "statusMessage", "default", "home",
    "constituents",
    "databaseID", "serverID", "creationTime", "lastStartTime",
    "lastStopTime", "store", "lastCommittedTxn", "replicationLag",
    "currentPrimariesCount", "currentSecondariesCount",
    "requestedPrimariesCount", "requestedSecondariesCount", "options", NULL
};

static const ShowColumns show_queries[] = {
    {"INDEXES", "pdb_show_indexes", 12, show_index_columns},
    {"CONSTRAINTS", "pdb_show_constraints", 8, show_constraint_columns},
    {"PROCEDURES", "pdb_show_procedures", 4, show_procedure_columns},
    {"FUNCTIONS", "pdb_show_functions", 3, show_function_columns},
    {"TRANSACTIONS", "pdb_show_transactions", 10, show_transaction_columns},
    {"SETTINGS", "pdb_show_settings", 5, show_setting_columns},
    {"DATABASES", "pdb_show_databases", 13, show_database_columns},
};

/* The SHOW kind for a keyword (singular or plural), or NULL. */
static const ShowColumns *
show_query_kind(const char *word)
{
    int         i;

    for (i = 0; i < (int) lengthof(show_queries); i++)
    {
        const char *k = show_queries[i].kind;
        size_t      len = strlen(k);

        if (pg_strcasecmp(word, k) == 0 ||
            (strlen(word) == len - 1 && pg_strncasecmp(word, k, len - 1) == 0))
            return &show_queries[i];
    }
    return NULL;
}

static int
show_column_count(const ShowColumns *sc)
{
    int         n = 0;

    while (sc->columns[n] != NULL)
        n++;
    return n;
}

/* RETURN of the columns parse_show_query recorded. */
static CypherAstNode *
show_return_clause(CypherParser *p)
{
    CypherToken tok = parser_peek(p);
    CypherAstReturn *ret = MAKE_AST(CypherAstReturn, CYP_AST_RETURN, tok.line, tok.column);
    int         i;

    cypher_ast_list_init(&ret->items);
    cypher_ast_list_init(&ret->sort_items);
    for (i = 0; i < p->show_return_count; i++)
    {
        CypherAstIdent *id = MAKE_AST(CypherAstIdent, CYP_AST_IDENT, tok.line, tok.column);
        CypherAstReturnItem *ri = MAKE_AST(CypherAstReturnItem, CYP_AST_RETURN_ITEM,
                                           tok.line, tok.column);

        id->name = pstrdup(p->show_return[i]);
        ri->expr = (CypherAstNode *) id;
        ri->alias = NULL;
        cypher_ast_list_append(&ret->items, (CypherAstNode *) ri);
    }
    return (CypherAstNode *) ret;
}

static CypherAstNode *
parse_show_query(CypherParser *p, const ShowColumns *sc, CypherToken tok)
{
    CypherAstCall *call;
    CypherAstReturn *with;
    bool        yield = parser_check(p, CYP_TOK_YIELD);
    int         n_all = show_column_count(sc);
    int         n_yield = yield ? n_all : sc->n_default;
    int         i;

    if (p->clause_depth == 0 && p->top_clauses == 1 && p->top_use)
    {
        if (strcmp(sc->kind, "DATABASES") == 0)
        {
            parser_error(p, "Invalid input: the USE clause does not apply to "
                            "SHOW DATABASES; run it without USE");
            return NULL;
        }
    }
    else if (p->clause_depth > 0 || p->top_clauses > 0)
    {
        parser_error(p, psprintf("Invalid input: SHOW %s must be the whole statement, "
                                 "not part of a larger query", sc->kind));
        return NULL;
    }

    call = MAKE_AST(CypherAstCall, CYP_AST_CALL, tok.line, tok.column);
    cypher_ast_list_init(&call->args);
    call->procedure_name = pstrdup(sc->procedure);
    call->display_name = NULL;
    call->yield_items = palloc(sizeof(char *) * n_yield);
    call->yield_aliases = palloc0(sizeof(char *) * n_yield);
    call->yield_count = n_yield;
    for (i = 0; i < n_yield; i++)
        call->yield_items[i] = pstrdup(sc->columns[i]);

    if (yield)
    {
        parser_next(p);         /* YIELD */
        with = (CypherAstReturn *) parse_with(p);
        if (p->had_error || with == NULL)
            return NULL;
        if (with->return_star)
        {
            p->show_return = (char **) sc->columns;
            p->show_return_count = n_all;
        }
        else
        {
            p->show_return = palloc(sizeof(char *) * Max(with->items.count, 1));
            p->show_return_count = with->items.count;
            for (i = 0; i < with->items.count; i++)
            {
                CypherAstReturnItem *ri = (CypherAstReturnItem *) with->items.items[i];

                if (ri->alias != NULL)
                    p->show_return[i] = ri->alias;
                else if (ri->expr != NULL && ri->expr->tag == CYP_AST_IDENT)
                    p->show_return[i] = ((CypherAstIdent *) ri->expr)->name;
                else
                {
                    parser_error(p, "SHOW ... YIELD: an expression must be named with AS");
                    return NULL;
                }
            }
        }
    }
    else
    {
        CypherToken wtok;
        bool        where = parser_check(p, CYP_TOK_WHERE);

        if (where)
            parser_next(p);     /* WHERE */
        wtok = parser_peek(p);
        with = MAKE_AST(CypherAstReturn, CYP_AST_WITH, wtok.line, wtok.column);
        cypher_ast_list_init(&with->items);
        cypher_ast_list_init(&with->sort_items);
        with->return_star = true;
        with->where = where ? parse_expr(p) : NULL;
        if (p->had_error)
            return NULL;
        p->show_return = (char **) sc->columns;
        p->show_return_count = sc->n_default;
    }
    p->show_pending = (CypherAstNode *) with;
    p->show_query = true;
    return (CypherAstNode *) call;
}

/*
 * Parse: SHOW <keyword>
 * Dispatches to the appropriate SHOW subcommand.
 * Called after SHOW has been consumed.
 */
static CypherAstNode *
parse_show(CypherParser *p)
{
    CypherToken tok;

    tok = parser_peek(p);

    if (tok.type == CYP_TOK_IDENT)
    {
        char *text = token_to_string(tok);
        const ShowColumns *sq = show_query_kind(text);

        if (sq != NULL)
        {
            CypherLexer save = p->lexer;
            CypherToken after;

            parser_next(p);
            after = parser_peek(p);
            if (after.type == CYP_TOK_YIELD || after.type == CYP_TOK_WHERE ||
                (strcmp(sq->kind, "INDEXES") == 0 &&
                 (after.type == CYP_TOK_EOF || after.type == CYP_TOK_SEMICOLON)))
            {
                pfree(text);
                return parse_show_query(p, sq, tok);
            }
            /* a plain SHOW: put the keyword back */
            p->lexer = save;
        }

        if (pg_strcasecmp(text, "constraints") == 0 ||
            pg_strcasecmp(text, "constraint") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_constraints(p, tok);
        }
        else if (pg_strcasecmp(text, "transactions") == 0 ||
                 pg_strcasecmp(text, "transaction") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_transactions(p, tok);
        }
        else if (pg_strcasecmp(text, "indexes") == 0 ||
                 pg_strcasecmp(text, "index") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_indexes(p, tok);
        }
        else if (pg_strcasecmp(text, "functions") == 0 ||
                 pg_strcasecmp(text, "function") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_functions(p, tok);
        }
        else if (pg_strcasecmp(text, "procedures") == 0 ||
                 pg_strcasecmp(text, "procedure") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_procedures(p, tok);
        }
        else if (pg_strcasecmp(text, "settings") == 0 ||
                 pg_strcasecmp(text, "setting") == 0)
        {
            parser_next(p);
            pfree(text);
            return parse_show_settings(p, tok);
        }
        else if (pg_strcasecmp(text, "databases") == 0 ||
                 pg_strcasecmp(text, "database") == 0)
        {
            CypherAstShowDatabases *sd;
            parser_next(p);
            pfree(text);
            sd = MAKE_AST(CypherAstShowDatabases, CYP_AST_SHOW_DATABASES,
                          tok.line, tok.column);
            parse_show_optional_yield(p);
            return (CypherAstNode *) sd;
        }
        else
        {
            pfree(text);
            parser_error(p, "Expected CONSTRAINTS, TRANSACTIONS, INDEXES, FUNCTIONS, PROCEDURES, SETTINGS, or DATABASES after SHOW");
            return NULL;
        }
    }
    else
    {
        parser_error(p, "Expected CONSTRAINTS, TRANSACTIONS, INDEXES, FUNCTIONS, PROCEDURES, SETTINGS, or DATABASES after SHOW");
        return NULL;
    }
}

/* ============================================================================
 * Public Parser API
 * ============================================================================ */

/*
 * A statement, and each part of a UNION, may not end with WITH: Neo4j
 * refuses it at compile time rather than answer the WITH's rows as if it
 * were a RETURN.  Only the statement as a whole is checked here; a
 * subquery body has its own rules (COLLECT's in check_collect_body).  A
 * standalone CALL followed by WITH * WHERE is left to the planner, whose
 * error names that form.
 */
static void
check_query_ends(CypherParser *p, CypherAstNode *ast)
{
    CypherAstQuery *q;
    int         i;

    if (ast == NULL || ast->tag != CYP_AST_QUERY)
        return;
    q = (CypherAstQuery *) ast;
    for (i = 0; i < q->parts.count; i++)
    {
        CypherAstSingleQuery *sq = (CypherAstSingleQuery *) q->parts.items[i];
        CypherAstNode *last;
        int         n;

        if (sq == NULL || sq->base.tag != CYP_AST_SINGLE_QUERY ||
            sq->clauses.count == 0)
            continue;
        n = sq->clauses.count;
        last = sq->clauses.items[n - 1];
        if (last->tag != CYP_AST_WITH)
            continue;
        if (n >= 2 && sq->clauses.items[n - 2]->tag == CYP_AST_CALL &&
            ((CypherAstReturn *) last)->return_star &&
            ((CypherAstReturn *) last)->where != NULL)
            continue;
        parser_error(p, "SyntaxError: Query cannot conclude with WITH (must "
                        "be a RETURN clause, a FINISH clause, an update "
                        "clause, a unit subquery call, or a procedure call "
                        "with no YIELD)");
        return;
    }
}

CypherAstNode *
cypher_parse(const char *query, int query_len,
             MemoryContext ctx, char **error_msg)
{
    CypherParser parser;
    CypherAstNode *result;
    MemoryContext old_ctx;

    old_ctx = MemoryContextSwitchTo(ctx);

    parser.ctx = ctx;
    parser.error_msg = NULL;
    parser.had_error = false;
    parser.clause_depth = 0;
    parser.top_clauses = 0;
    parser.top_use = false;
    parser.allow_path_selector = false;
    parser.walk_names = 0;
    parser.case_name_at = NULL;
    parser.case_memo = NULL;
    parser.paren_memo = NULL;
    parser.show_pending = NULL;
    parser.show_return = NULL;
    parser.show_return_count = 0;
    parser.show_query = false;
    cypher_lexer_init(&parser.lexer, query, query_len, ctx);

    result = parse_query(&parser);

    /* Allow an optional trailing semicolon — Cypher tools (and the TCK
     * canned graph fixtures) commonly end statements with `;`. */
    if (!parser.had_error && parser_check(&parser, CYP_TOK_SEMICOLON))
        parser_next(&parser);

    /* Check for trailing tokens */
    if (!parser.had_error && !parser_check(&parser, CYP_TOK_EOF))
    {
        parser_error(&parser, "Unexpected token after query");
        result = NULL;
    }

    if (!parser.had_error)
        check_query_ends(&parser, result);

    MemoryContextSwitchTo(old_ctx);

    if (parser.had_error)
    {
        if (error_msg)
            *error_msg = parser.error_msg;
        return NULL;
    }

    if (error_msg)
        *error_msg = NULL;

    return result;
}

/* ============================================================================
 * Expression-Only Parser (for UDF bodies)
 * ============================================================================ */

CypherAstNode *
cypher_parse_expression(const char *expr_text, int expr_len,
                        MemoryContext ctx, char **error_msg)
{
    CypherParser parser;
    CypherAstNode *result;
    MemoryContext old_ctx;

    old_ctx = MemoryContextSwitchTo(ctx);

    parser.ctx = ctx;
    parser.error_msg = NULL;
    parser.had_error = false;
    parser.clause_depth = 0;
    parser.top_clauses = 0;
    parser.top_use = false;
    parser.allow_path_selector = false;
    parser.walk_names = 0;
    parser.case_name_at = NULL;
    parser.case_memo = NULL;
    parser.paren_memo = NULL;
    parser.show_pending = NULL;
    parser.show_return = NULL;
    parser.show_return_count = 0;
    parser.show_query = false;
    cypher_lexer_init(&parser.lexer, expr_text, expr_len, ctx);

    result = parse_expr(&parser);

    /* Check for trailing tokens */
    if (!parser.had_error && !parser_check(&parser, CYP_TOK_EOF))
    {
        parser_error(&parser, "Unexpected token after expression");
        result = NULL;
    }

    MemoryContextSwitchTo(old_ctx);

    if (parser.had_error)
    {
        if (error_msg)
            *error_msg = parser.error_msg;
        return NULL;
    }

    if (error_msg)
        *error_msg = NULL;

    return result;
}

/* ============================================================================
 * AST Tag Names
 * ============================================================================ */

const char *
cypher_ast_tag_name(CypherNodeTag tag)
{
    switch (tag)
    {
        case CYP_AST_QUERY:            return "Query";
        case CYP_AST_SINGLE_QUERY:     return "SingleQuery";
        case CYP_AST_MATCH:            return "Match";
        case CYP_AST_RETURN:           return "Return";
        case CYP_AST_FINISH:          return "Finish";
        case CYP_AST_WITH:             return "With";
        case CYP_AST_LET:             return "Let";
        case CYP_AST_CREATE:           return "Create";
        case CYP_AST_MERGE:            return "Merge";
        case CYP_AST_DELETE:           return "Delete";
        case CYP_AST_SET:              return "Set";
        case CYP_AST_REMOVE:           return "Remove";
        case CYP_AST_UNWIND:           return "Unwind";
        case CYP_AST_LOAD_CSV:         return "LoadCsv";
        case CYP_AST_LOAD_JSONL:       return "LoadJsonl";
        case CYP_AST_PATTERN:          return "Pattern";
        case CYP_AST_PATTERN_PATH:     return "PatternPath";
        case CYP_AST_NODE_PATTERN:     return "NodePattern";
        case CYP_AST_REL_PATTERN:      return "RelPattern";
        case CYP_AST_IDENT:            return "Ident";
        case CYP_AST_PROP_ACCESS:      return "PropAccess";
        case CYP_AST_LITERAL_INT:      return "LiteralInt";
        case CYP_AST_LITERAL_FLOAT:    return "LiteralFloat";
        case CYP_AST_LITERAL_STRING:   return "LiteralString";
        case CYP_AST_LITERAL_BOOL:     return "LiteralBool";
        case CYP_AST_LITERAL_NULL:     return "LiteralNull";
        case CYP_AST_LITERAL_LIST:     return "LiteralList";
        case CYP_AST_LITERAL_MAP:      return "LiteralMap";
        case CYP_AST_PARAM:            return "Param";
        case CYP_AST_BINARY_OP:        return "BinaryOp";
        case CYP_AST_UNARY_OP:         return "UnaryOp";
        case CYP_AST_COMPARISON:       return "Comparison";
        case CYP_AST_FUNC_CALL:        return "FuncCall";
        case CYP_AST_CASE:             return "Case";
        case CYP_AST_CASE_WHEN:        return "CaseWhen";
        case CYP_AST_LIST_COMP:        return "ListComp";
        case CYP_AST_PATTERN_COMP:     return "PatternComp";
        case CYP_AST_EXISTS_SUBQUERY:  return "ExistsSubquery";
        case CYP_AST_CALL:             return "Call";
        case CYP_AST_RETURN_ITEM:      return "ReturnItem";
        case CYP_AST_SORT_ITEM:        return "SortItem";
        case CYP_AST_SET_PROPERTY:     return "SetProperty";
        case CYP_AST_SET_LABELS:       return "SetLabels";
        case CYP_AST_REMOVE_PROPERTY:  return "RemoveProperty";
        case CYP_AST_REMOVE_LABELS:    return "RemoveLabels";
        case CYP_AST_MAP_ENTRY:        return "MapEntry";
        case CYP_AST_SUBSCRIPT:        return "Subscript";
        case CYP_AST_SLICE:            return "Slice";
        case CYP_AST_QUANTIFIED_EXPR:  return "QuantifiedExpr";
        case CYP_AST_MAP_PROJECTION:   return "MapProjection";
        case CYP_AST_REDUCE:           return "Reduce";
        case CYP_AST_ALLREDUCE:        return "AllReduce";
        case CYP_AST_FOREACH:          return "Foreach";
        case CYP_AST_COUNT_SUBQUERY:   return "CountSubquery";
        case CYP_AST_CALL_SUBQUERY:    return "CallSubquery";
        case CYP_AST_LABEL_CHECK:      return "LabelCheck";
        case CYP_AST_COLLECT_SUBQUERY: return "CollectSubquery";
        case CYP_AST_CREATE_CONSTRAINT: return "CreateConstraint";
        case CYP_AST_DROP_CONSTRAINT:   return "DropConstraint";
        case CYP_AST_SHOW_CONSTRAINTS:  return "ShowConstraints";
        case CYP_AST_SHOW_TRANSACTIONS: return "ShowTransactions";
        case CYP_AST_TERMINATE_TRANSACTIONS: return "TerminateTransactions";
        case CYP_AST_ANALYZE_GRAPH:     return "AnalyzeGraph";
        case CYP_AST_USE_GRAPH:         return "UseGraph";
        case CYP_AST_TYPE_CAST:         return "TypeCast";
    }
    return "Unknown";
}

/* ============================================================================
 * AST Pretty Printer (for pdb_cypher_parse debug output)
 * ============================================================================ */

static const char *
binop_name(CypherBinOp op)
{
    switch (op)
    {
        case CYP_OP_ADD:         return "+";
        case CYP_OP_SUB:         return "-";
        case CYP_OP_MUL:         return "*";
        case CYP_OP_DIV:         return "/";
        case CYP_OP_MOD:         return "%";
        case CYP_OP_POW:         return "^";
        case CYP_OP_AND:         return "AND";
        case CYP_OP_OR:          return "OR";
        case CYP_OP_XOR:         return "XOR";
        case CYP_OP_EQ:          return "=";
        case CYP_OP_NEQ:         return "<>";
        case CYP_OP_LT:          return "<";
        case CYP_OP_GT:          return ">";
        case CYP_OP_LTE:         return "<=";
        case CYP_OP_GTE:         return ">=";
        case CYP_OP_IN:          return "IN";
        case CYP_OP_STARTS_WITH: return "STARTS WITH";
        case CYP_OP_ENDS_WITH:   return "ENDS WITH";
        case CYP_OP_CONTAINS:    return "CONTAINS";
        case CYP_OP_REGEX_MATCH:     return "=~";
        case CYP_OP_CONCAT:          return "||";
        case CYP_OP_ARRAY_CONTAINS:  return "ARRAY_CONTAINS";
    }
    return "?";
}

static const char *
unaryop_name(CypherUnaryOp op)
{
    switch (op)
    {
        case CYP_UNARY_NOT:         return "NOT";
        case CYP_UNARY_MINUS:       return "-";
        case CYP_UNARY_PLUS:        return "+";
        case CYP_UNARY_IS_NULL:     return "IS NULL";
        case CYP_UNARY_IS_NOT_NULL: return "IS NOT NULL";
        case CYP_UNARY_IS_TYPE:     return "IS ::";
        case CYP_UNARY_IS_NOT_TYPE: return "IS NOT ::";
        case CYP_UNARY_IS_NORMALIZED:     return "IS NORMALIZED";
        case CYP_UNARY_IS_NOT_NORMALIZED: return "IS NOT NORMALIZED";
    }
    return "?";
}

void
cypher_ast_print(CypherAstNode *node, StringInfo buf, int depth)
{
    int i;
    int indent;

    check_stack_depth();

    CHECK_FOR_INTERRUPTS();

    if (node == NULL)
    {
        appendStringInfoString(buf, "(null)");
        return;
    }

    /* Indent */
    for (indent = 0; indent < depth * 2; indent++)
        appendStringInfoChar(buf, ' ');

    switch (node->tag)
    {
        case CYP_AST_QUERY:
        {
            CypherAstQuery *q = (CypherAstQuery *) node;
            appendStringInfoString(buf, "Query\n");
            for (i = 0; i < q->parts.count; i++)
            {
                if (i > 0)
                {
                    int j;
                    for (j = 0; j < (depth + 1) * 2; j++)
                        appendStringInfoChar(buf, ' ');
                    if (q->set_ops)
                    {
                        const char *op_name;
                        switch (q->set_ops[i - 1])
                        {
                            case CYP_SETOP_UNION:           op_name = "UNION"; break;
                            case CYP_SETOP_UNION_ALL:       op_name = "UNION ALL"; break;
                            case CYP_SETOP_EXCEPT:          op_name = "EXCEPT"; break;
                            case CYP_SETOP_EXCEPT_ALL:      op_name = "EXCEPT ALL"; break;
                            case CYP_SETOP_INTERSECT:       op_name = "INTERSECT"; break;
                            case CYP_SETOP_INTERSECT_ALL:   op_name = "INTERSECT ALL"; break;
                            case CYP_SETOP_NEXT:            op_name = "NEXT"; break;
                            default:                        op_name = "UNION"; break;
                        }
                        appendStringInfo(buf, "%s\n", op_name);
                    }
                    else
                        appendStringInfo(buf, "UNION%s\n",
                                         (q->union_all && q->union_all[i - 1]) ? " ALL" : "");
                }
                cypher_ast_print(q->parts.items[i], buf, depth + 1);
            }
            break;
        }

        case CYP_AST_SINGLE_QUERY:
        {
            CypherAstSingleQuery *sq = (CypherAstSingleQuery *) node;
            appendStringInfoString(buf, "SingleQuery\n");
            for (i = 0; i < sq->clauses.count; i++)
                cypher_ast_print(sq->clauses.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_MATCH:
        {
            CypherAstMatch *m = (CypherAstMatch *) node;
            if (m->graph_name)
                appendStringInfo(buf, "%sMATCH IN %s\n",
                                 m->optional ? "OPTIONAL " : "", m->graph_name);
            else
                appendStringInfo(buf, "%sMATCH\n",
                                 m->optional ? "OPTIONAL " : "");
            cypher_ast_print(m->pattern, buf, depth + 1);
            if (m->where)
            {
                int j;
                for (j = 0; j < (depth + 1) * 2; j++)
                    appendStringInfoChar(buf, ' ');
                appendStringInfoString(buf, "WHERE\n");
                cypher_ast_print(m->where, buf, depth + 2);
            }
            break;
        }

        case CYP_AST_FINISH:
        {
            appendStringInfo(buf, "FINISH\n");
            break;
        }

        case CYP_AST_RETURN:
        case CYP_AST_WITH:
        case CYP_AST_LET:
        {
            CypherAstReturn *r = (CypherAstReturn *) node;
            appendStringInfo(buf, "%s%s%s\n",
                             node->tag == CYP_AST_LET ? "LET" :
                             node->tag == CYP_AST_WITH ? "WITH" : "RETURN",
                             r->distinct ? " DISTINCT" : "",
                             r->return_star ? " *" : "");
            for (i = 0; i < r->items.count; i++)
                cypher_ast_print(r->items.items[i], buf, depth + 1);
            for (i = 0; i < r->sort_items.count; i++)
                cypher_ast_print(r->sort_items.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_CREATE:
        {
            CypherAstCreate *c = (CypherAstCreate *) node;
            appendStringInfoString(buf, "CREATE\n");
            cypher_ast_print(c->pattern, buf, depth + 1);
            break;
        }

        case CYP_AST_MERGE:
        {
            CypherAstMerge *m = (CypherAstMerge *) node;
            appendStringInfoString(buf, "MERGE\n");
            cypher_ast_print(m->pattern, buf, depth + 1);
            break;
        }

        case CYP_AST_DELETE:
        {
            CypherAstDelete *d = (CypherAstDelete *) node;
            appendStringInfo(buf, "%sDELETE\n", d->detach ? "DETACH " : "");
            for (i = 0; i < d->exprs.count; i++)
                cypher_ast_print(d->exprs.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_UNWIND:
        {
            CypherAstUnwind *u = (CypherAstUnwind *) node;
            appendStringInfo(buf, "UNWIND AS %s\n", u->alias);
            cypher_ast_print(u->expr, buf, depth + 1);
            break;
        }

        case CYP_AST_LOAD_CSV:
        {
            CypherAstLoadCsv *lc = (CypherAstLoadCsv *) node;
            if (lc->null_string)
                appendStringInfo(buf, "LOAD CSV%s AS %s NULL '%s'\n",
                                 lc->with_headers ? " WITH HEADERS" : "",
                                 lc->alias, lc->null_string);
            else
                appendStringInfo(buf, "LOAD CSV%s AS %s\n",
                                 lc->with_headers ? " WITH HEADERS" : "",
                                 lc->alias);
            cypher_ast_print(lc->url_expr, buf, depth + 1);
            break;
        }

        case CYP_AST_LOAD_JSONL:
        {
            CypherAstLoadJsonl *lj = (CypherAstLoadJsonl *) node;
            appendStringInfo(buf, "LOAD JSONL AS %s\n", lj->alias);
            cypher_ast_print(lj->path_expr, buf, depth + 1);
            break;
        }

        case CYP_AST_SET:
        {
            CypherAstSet *s = (CypherAstSet *) node;
            appendStringInfoString(buf, "SET\n");
            for (i = 0; i < s->items.count; i++)
                cypher_ast_print(s->items.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_REMOVE:
        {
            CypherAstRemove *r = (CypherAstRemove *) node;
            appendStringInfoString(buf, "REMOVE\n");
            for (i = 0; i < r->items.count; i++)
                cypher_ast_print(r->items.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_PATTERN:
        {
            CypherAstPattern *pat = (CypherAstPattern *) node;
            appendStringInfoString(buf, "Pattern\n");
            for (i = 0; i < pat->paths.count; i++)
                cypher_ast_print(pat->paths.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_PATTERN_PATH:
        {
            CypherAstPatternPath *pp = (CypherAstPatternPath *) node;
            appendStringInfoString(buf, "PatternPath\n");
            for (i = 0; i < pp->elements.count; i++)
                cypher_ast_print(pp->elements.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_NODE_PATTERN:
        {
            CypherAstNodePattern *np = (CypherAstNodePattern *) node;
            appendStringInfo(buf, "Node(%s",
                             np->variable ? np->variable : "");
            if (np->label_or_groups.count > 0)
            {
                int gi;
                appendStringInfoChar(buf, ':');
                for (gi = 0; gi < np->label_or_groups.count; gi++)
                {
                    CypherAstLiteralList *grp =
                        (CypherAstLiteralList *) np->label_or_groups.items[gi];
                    int li;
                    if (gi > 0)
                        appendStringInfoChar(buf, '|');
                    for (li = 0; li < grp->elements.count; li++)
                    {
                        CypherAstLiteralString *lbl =
                            (CypherAstLiteralString *) grp->elements.items[li];
                        if (li > 0)
                            appendStringInfoChar(buf, '&');
                        appendStringInfoString(buf, lbl->value);
                    }
                }
            }
            else
            {
                for (i = 0; i < np->labels.count; i++)
                {
                    CypherAstLiteralString *lbl =
                        (CypherAstLiteralString *) np->labels.items[i];
                    appendStringInfo(buf, ":%s", lbl->value);
                }
            }
            appendStringInfoString(buf, ")\n");
            if (np->properties)
                cypher_ast_print(np->properties, buf, depth + 1);
            break;
        }

        case CYP_AST_REL_PATTERN:
        {
            CypherAstRelPattern *rp = (CypherAstRelPattern *) node;
            const char *dir_str = rp->direction == CYP_REL_RIGHT ? "->"
                                : rp->direction == CYP_REL_LEFT ? "<-"
                                : "--";
            appendStringInfo(buf, "Rel(%s%s %s",
                             dir_str,
                             rp->variable ? rp->variable : "",
                             rp->var_length ? "*" : "");
            for (i = 0; i < rp->types.count; i++)
            {
                CypherAstLiteralString *t =
                    (CypherAstLiteralString *) rp->types.items[i];
                appendStringInfo(buf, "%s%s", i > 0 ? "|" : ":", t->value);
            }
            appendStringInfoString(buf, ")\n");
            break;
        }

        case CYP_AST_IDENT:
        {
            CypherAstIdent *id = (CypherAstIdent *) node;
            appendStringInfo(buf, "Ident(%s)\n", id->name);
            break;
        }

        case CYP_AST_PROP_ACCESS:
        {
            CypherAstPropAccess *pa = (CypherAstPropAccess *) node;
            appendStringInfo(buf, "PropAccess(.%s)\n", pa->prop_name);
            cypher_ast_print(pa->expr, buf, depth + 1);
            break;
        }

        case CYP_AST_LITERAL_INT:
        {
            CypherAstLiteralInt *lit = (CypherAstLiteralInt *) node;
            appendStringInfo(buf, "Int(%ld)\n", (long) lit->value);
            break;
        }

        case CYP_AST_LITERAL_FLOAT:
        {
            CypherAstLiteralFloat *lit = (CypherAstLiteralFloat *) node;
            appendStringInfo(buf, "Float(%g)\n", lit->value);
            break;
        }

        case CYP_AST_LITERAL_STRING:
        {
            CypherAstLiteralString *lit = (CypherAstLiteralString *) node;
            appendStringInfo(buf, "String('%s')\n", lit->value);
            break;
        }

        case CYP_AST_LITERAL_BOOL:
        {
            CypherAstLiteralBool *lit = (CypherAstLiteralBool *) node;
            appendStringInfo(buf, "Bool(%s)\n", lit->value ? "true" : "false");
            break;
        }

        case CYP_AST_LITERAL_NULL:
            appendStringInfoString(buf, "Null\n");
            break;

        case CYP_AST_LITERAL_LIST:
        {
            CypherAstLiteralList *list = (CypherAstLiteralList *) node;
            appendStringInfo(buf, "List[%d]\n", list->elements.count);
            for (i = 0; i < list->elements.count; i++)
                cypher_ast_print(list->elements.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_LITERAL_MAP:
        {
            CypherAstLiteralMap *map = (CypherAstLiteralMap *) node;
            appendStringInfo(buf, "Map{%d}\n", map->entries.count);
            for (i = 0; i < map->entries.count; i++)
                cypher_ast_print(map->entries.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_MAP_ENTRY:
        {
            CypherAstMapEntry *e = (CypherAstMapEntry *) node;
            appendStringInfo(buf, "Entry(%s)\n", e->key);
            cypher_ast_print(e->value, buf, depth + 1);
            break;
        }

        case CYP_AST_PARAM:
        {
            CypherAstParam *param = (CypherAstParam *) node;
            appendStringInfo(buf, "Param($%s)\n", param->name);
            break;
        }

        case CYP_AST_BINARY_OP:
        {
            CypherAstBinaryOp *op = (CypherAstBinaryOp *) node;
            appendStringInfo(buf, "BinOp(%s)\n", binop_name(op->op));
            cypher_ast_print(op->left, buf, depth + 1);
            cypher_ast_print(op->right, buf, depth + 1);
            break;
        }

        case CYP_AST_UNARY_OP:
        {
            CypherAstUnaryOp *op = (CypherAstUnaryOp *) node;
            appendStringInfo(buf, "UnaryOp(%s)\n", unaryop_name(op->op));
            cypher_ast_print(op->operand, buf, depth + 1);
            break;
        }

        case CYP_AST_FUNC_CALL:
        {
            CypherAstFuncCall *fc = (CypherAstFuncCall *) node;
            appendStringInfo(buf, "FuncCall(%s%s)\n",
                             fc->func_name,
                             fc->distinct ? " DISTINCT" : "");
            for (i = 0; i < fc->args.count; i++)
                cypher_ast_print(fc->args.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_CASE:
        {
            CypherAstCase *cas = (CypherAstCase *) node;
            appendStringInfoString(buf, "Case\n");
            if (cas->test_expr)
                cypher_ast_print(cas->test_expr, buf, depth + 1);
            for (i = 0; i < cas->whens.count; i++)
                cypher_ast_print(cas->whens.items[i], buf, depth + 1);
            if (cas->else_expr)
            {
                int j;
                for (j = 0; j < (depth + 1) * 2; j++)
                    appendStringInfoChar(buf, ' ');
                appendStringInfoString(buf, "ELSE\n");
                cypher_ast_print(cas->else_expr, buf, depth + 2);
            }
            break;
        }

        case CYP_AST_CASE_WHEN:
        {
            CypherAstCaseWhen *cw = (CypherAstCaseWhen *) node;
            appendStringInfoString(buf, "WHEN\n");
            cypher_ast_print(cw->when_expr, buf, depth + 1);
            {
                int j;
                for (j = 0; j < (depth + 1) * 2; j++)
                    appendStringInfoChar(buf, ' ');
                appendStringInfoString(buf, "THEN\n");
            }
            cypher_ast_print(cw->then_expr, buf, depth + 2);
            break;
        }

        case CYP_AST_RETURN_ITEM:
        {
            CypherAstReturnItem *ri = (CypherAstReturnItem *) node;
            if (ri->alias)
                appendStringInfo(buf, "ReturnItem(AS %s)\n", ri->alias);
            else
                appendStringInfoString(buf, "ReturnItem\n");
            cypher_ast_print(ri->expr, buf, depth + 1);
            break;
        }

        case CYP_AST_SORT_ITEM:
        {
            CypherAstSortItem *si = (CypherAstSortItem *) node;
            appendStringInfo(buf, "SortItem(%s)\n",
                             si->ascending ? "ASC" : "DESC");
            cypher_ast_print(si->expr, buf, depth + 1);
            break;
        }

        case CYP_AST_SET_PROPERTY:
        {
            CypherAstSetProperty *sp = (CypherAstSetProperty *) node;
            appendStringInfoString(buf, "SetProperty\n");
            cypher_ast_print(sp->target, buf, depth + 1);
            cypher_ast_print(sp->value, buf, depth + 1);
            break;
        }

        case CYP_AST_REMOVE_PROPERTY:
        {
            CypherAstRemoveProperty *rp = (CypherAstRemoveProperty *) node;
            appendStringInfoString(buf, "RemoveProperty\n");
            cypher_ast_print(rp->target, buf, depth + 1);
            break;
        }

        case CYP_AST_EXISTS_SUBQUERY:
        case CYP_AST_COUNT_SUBQUERY:
        {
            CypherAstExistsSubquery *es = (CypherAstExistsSubquery *) node;
            appendStringInfoString(buf,
                node->tag == CYP_AST_EXISTS_SUBQUERY ? "EXISTS\n" : "COUNT\n");
            if (es->match_clauses.count > 0)
            {
                int mc;
                for (mc = 0; mc < es->match_clauses.count; mc++)
                    cypher_ast_print(es->match_clauses.items[mc],
                                     buf, depth + 1);
            }
            else
            {
                if (es->pattern)
                    cypher_ast_print(es->pattern, buf, depth + 1);
                if (es->where)
                    cypher_ast_print(es->where, buf, depth + 1);
            }
            break;
        }

        case CYP_AST_COLLECT_SUBQUERY:
        {
            CypherAstCollectSubquery *cs = (CypherAstCollectSubquery *) node;
            appendStringInfoString(buf, "COLLECT\n");
            if (cs->inner_query)
                cypher_ast_print(cs->inner_query, buf, depth + 1);
            break;
        }

        case CYP_AST_SUBSCRIPT:
        {
            CypherAstSubscript *sub = (CypherAstSubscript *) node;
            appendStringInfoString(buf, "Subscript\n");
            cypher_ast_print(sub->expr, buf, depth + 1);
            cypher_ast_print(sub->index, buf, depth + 1);
            break;
        }

        case CYP_AST_SLICE:
        {
            CypherAstSlice *sl = (CypherAstSlice *) node;
            appendStringInfoString(buf, "Slice\n");
            cypher_ast_print(sl->expr, buf, depth + 1);
            if (sl->start) cypher_ast_print(sl->start, buf, depth + 1);
            if (sl->end)   cypher_ast_print(sl->end, buf, depth + 1);
            break;
        }

        case CYP_AST_LIST_COMP:
        {
            CypherAstListComp *lc = (CypherAstListComp *) node;
            appendStringInfo(buf, "ListComp(%s)\n", lc->variable);
            cypher_ast_print(lc->list_expr, buf, depth + 1);
            if (lc->where_expr)
                cypher_ast_print(lc->where_expr, buf, depth + 1);
            if (lc->map_expr)
                cypher_ast_print(lc->map_expr, buf, depth + 1);
            break;
        }

        case CYP_AST_QUANTIFIED_EXPR:
        {
            CypherAstQuantifiedExpr *qe = (CypherAstQuantifiedExpr *) node;
            appendStringInfo(buf, "Quantified(%s, %s)\n",
                             qe->quantifier, qe->variable);
            cypher_ast_print(qe->list_expr, buf, depth + 1);
            if (qe->where_expr)
                cypher_ast_print(qe->where_expr, buf, depth + 1);
            break;
        }

        case CYP_AST_MAP_PROJECTION:
        {
            CypherAstMapProjection *mp = (CypherAstMapProjection *) node;
            appendStringInfo(buf, "MapProjection[%d]\n", mp->entries.count);
            cypher_ast_print(mp->source, buf, depth + 1);
            for (i = 0; i < mp->entries.count; i++)
                cypher_ast_print(mp->entries.items[i], buf, depth + 1);
            break;
        }

        case CYP_AST_PATTERN_COMP:
        {
            CypherAstPatternComp *pc = (CypherAstPatternComp *) node;
            appendStringInfo(buf, "PatternComp\n");
            cypher_ast_print(pc->pattern, buf, depth + 1);
            if (pc->where_expr)
                cypher_ast_print(pc->where_expr, buf, depth + 1);
            if (pc->map_expr)
                cypher_ast_print(pc->map_expr, buf, depth + 1);
            break;
        }

        case CYP_AST_LABEL_CHECK:
        {
            CypherAstLabelCheck *lc = (CypherAstLabelCheck *) node;
            appendStringInfo(buf, "LabelCheck(:%s)\n", lc->label);
            cypher_ast_print(lc->expr, buf, depth + 1);
            break;
        }

        case CYP_AST_USE_GRAPH:
        {
            CypherAstUseGraph *ug = (CypherAstUseGraph *) node;
            appendStringInfo(buf, "USE GRAPH %s\n", ug->graph_name);
            break;
        }

        default:
            appendStringInfo(buf, "%s\n", cypher_ast_tag_name(node->tag));
            break;
    }
}

/* ============================================================================
 * SQL-Callable Functions: pdb_cypher_parse and pdb_cypher_parse_check
 * ============================================================================ */

#ifndef FUZZ_BUILD
PG_FUNCTION_INFO_V1(pdb_cypher_parse);

Datum
pdb_cypher_parse(PG_FUNCTION_ARGS)
{
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc       tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext   per_query_ctx;
    MemoryContext   oldcontext;
    MemoryContext   parse_ctx;
    text           *query_text;
    char           *query;
    int             query_len;
    CypherAstNode  *ast;
    char           *error_msg;
    StringInfoData  buf;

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

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_type", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "detail", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "depth", INT4OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult = tupstore;
    rsinfo->setDesc = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    /* Create a dedicated memory context for parsing */
    parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                      "CypherParseContext",
                                      ALLOCSET_DEFAULT_SIZES);

    /* Parse */
    error_msg = NULL;
    ast = cypher_parse(query, query_len, parse_ctx, &error_msg);

    if (ast == NULL)
    {
        /* Return error as single row */
        Datum   values[3];
        bool    nulls[3] = {false, false, false};

        values[0] = CStringGetTextDatum("ERROR");
        values[1] = CStringGetTextDatum(error_msg ? error_msg : "Unknown parse error");
        values[2] = Int32GetDatum(0);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }
    else
    {
        /* Print the AST tree and output as rows */
        char *line_start;
        char *ptr;
        int current_depth;

        initStringInfo(&buf);
        cypher_ast_print(ast, &buf, 0);

        /* Split output into lines and extract depth from indentation */
        line_start = buf.data;
        for (ptr = buf.data; ; ptr++)
        {
            if (*ptr == '\n' || *ptr == '\0')
            {
                if (ptr > line_start)
                {
                    Datum   values[3];
                    bool    nulls[3] = {false, false, false};
                    char   *content;
                    int     spaces;
                    char    save;

                    /* Count leading spaces for depth */
                    spaces = 0;
                    content = line_start;
                    while (*content == ' ')
                    {
                        spaces++;
                        content++;
                    }
                    current_depth = spaces / 2;

                    /* Extract node type and detail */
                    save = *ptr;
                    *ptr = '\0';

                    values[0] = CStringGetTextDatum(cypher_ast_tag_name(CYP_AST_QUERY));
                    values[1] = CStringGetTextDatum(content);
                    values[2] = Int32GetDatum(current_depth);

                    /* Use the actual line content as both type and detail */
                    {
                        char *paren = strchr(content, '(');
                        if (paren)
                        {
                            char type_buf[128];
                            int type_len = (int)(paren - content);

                            if (type_len > 127) type_len = 127;
                            memcpy(type_buf, content, type_len);
                            type_buf[type_len] = '\0';
                            values[0] = CStringGetTextDatum(type_buf);
                            values[1] = CStringGetTextDatum(content);
                        }
                        else
                        {
                            values[0] = CStringGetTextDatum(content);
                            values[1] = CStringGetTextDatum(content);
                        }
                    }

                    tuplestore_putvalues(tupstore, tupdesc, values, nulls);
                    *ptr = save;
                }
                line_start = ptr + 1;

                if (*ptr == '\0')
                    break;
            }
        }

        pfree(buf.data);
    }

    MemoryContextDelete(parse_ctx);

    PDB_TUPLESTORE_DONESTORING(tupstore);

    pfree(query);

    PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(pdb_cypher_parse_check);

Datum
pdb_cypher_parse_check(PG_FUNCTION_ARGS)
{
    text           *query_text;
    char           *query;
    int             query_len;
    MemoryContext   parse_ctx;
    CypherAstNode  *ast;
    char           *error_msg;
    text           *result;

    query_text = PG_GETARG_TEXT_PP(0);
    query = text_to_cstring(query_text);
    query_len = strlen(query);

    parse_ctx = AllocSetContextCreate(CurrentMemoryContext,
                                      "CypherParseCheckContext",
                                      ALLOCSET_DEFAULT_SIZES);

    error_msg = NULL;
    ast = cypher_parse(query, query_len, parse_ctx, &error_msg);

    /* The message lives in parse_ctx: build the result before the delete. */
    if (ast != NULL)
        result = cstring_to_text("OK");
    else
        result = cstring_to_text(error_msg ? error_msg : "Unknown error");

    MemoryContextDelete(parse_ctx);
    pfree(query);

    PG_RETURN_TEXT_P(result);
}
#endif /* !FUZZ_BUILD */
