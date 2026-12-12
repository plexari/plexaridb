/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Minimal PostgreSQL stubs for standalone fuzz harness compilation.
 * Provides palloc/pfree/MemoryContext/StringInfo/elog stubs so the
 * Cypher lexer and parser can be compiled and fuzzed without linking
 * against libpq or the full PostgreSQL server.
 */
#ifndef FUZZ_PG_STUBS_H
#define FUZZ_PG_STUBS_H

#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <strings.h>
#include <setjmp.h>
#include <stdarg.h>
#include <ctype.h>
#include <stddef.h>     /* ptrdiff_t */
#include <errno.h>      /* fuzz target: cypher_parser.c uses errno around strtod */

/* ---- Basic PG typedefs ---- */
typedef unsigned int Oid;
typedef int64_t int64;
typedef uint64_t uint64;
typedef int32_t int32;
typedef uint32_t uint32;
typedef int16_t int16;
typedef uint16_t uint16;
typedef signed char int8;
typedef unsigned char uint8;
typedef size_t Size;
typedef uintptr_t Datum;
typedef void *MemoryContext;
typedef float float4;
typedef double float8;
typedef uint32 TransactionId;

/* PG uses FLEXIBLE_ARRAY_MEMBER for trailing variable-length arrays; under
 * a C99 compiler this is just an empty (flexible) array dimension. */
#ifndef FLEXIBLE_ARRAY_MEMBER
#define FLEXIBLE_ARRAY_MEMBER /* empty */
#endif

/* ---- Memory allocation (arena-tracked, reset per fuzz iteration) ----
 *
 * Production palloc lives in a MemoryContext that gets reset/deleted on
 * SPI exit, so a query's AST is freed when the query ends.  The fuzz
 * harness has no such context, so naively routing palloc to malloc leaks
 * every allocation across iterations.  libFuzzer runs ~10^4-10^6 inputs;
 * even a few KB per iteration adds up to OOM.
 *
 * Solution: track every allocation in a global arena.  The harness calls
 * fuzz_arena_reset() at end-of-input to free everything at once — same
 * semantics as MemoryContextReset.
 */
extern void  fuzz_arena_track(void *p);
extern void *fuzz_arena_realloc_track(void *old_ptr, void *new_ptr);
extern void  fuzz_arena_untrack(void *p);
extern void  fuzz_arena_reset(void);

static inline void *palloc(Size size)
{
    void *p = malloc(size);
    if (!p) abort();
    fuzz_arena_track(p);
    return p;
}

static inline void *palloc0(Size size)
{
    void *p = calloc(1, size);
    if (!p) abort();
    fuzz_arena_track(p);
    return p;
}

static inline void *repalloc(void *ptr, Size size)
{
    void *p = realloc(ptr, size);
    if (!p) abort();
    /* realloc may move the block; update the arena entry */
    (void)fuzz_arena_realloc_track(ptr, p);
    return p;
}

static inline void pfree(void *ptr)
{
    if (!ptr) return;
    fuzz_arena_untrack(ptr);
    free(ptr);
}

static inline char *pstrdup(const char *s)
{
    char *r = strdup(s);
    if (!r) abort();
    fuzz_arena_track(r);
    return r;
}

static inline char *pnstrdup(const char *s, Size len)
{
    char *r = (char *)malloc(len + 1);
    if (!r) abort();
    memcpy(r, s, len);
    r[len] = '\0';
    fuzz_arena_track(r);
    return r;
}

/* ---- MemoryContext stubs ---- */
#define CurrentMemoryContext ((MemoryContext)NULL)
#define AllocSetContextCreate(parent, name, ...) ((MemoryContext)NULL)
#define ALLOCSET_DEFAULT_SIZES 0, 0, 0
#define MemoryContextSwitchTo(ctx) ((MemoryContext)NULL)
#define MemoryContextDelete(ctx) ((void)0)
#define MemoryContextReset(ctx) ((void)0)

/* ---- Error handling stubs ---- */
#define ERROR   20
#define WARNING 19
#define NOTICE  18
#define LOG     15
#define DEBUG1  14
#define DEBUG2  13
#define DEBUG3  12

/* elog/ereport: just return silently in fuzz mode (don't abort) */
#define elog(level, ...) ((void)0)
#define ereport(level, ...) ((void)0)
#define errmsg(...) 0
#define errcode(...) 0
#define errhint(...) 0
#define errdetail(...) 0

/* The SQLSTATEs pdb_error_codes.h names; any distinct values do, and a
 * category is the code itself. */
#define ERRCODE_INSUFFICIENT_PRIVILEGE 1
#define ERRCODE_QUERY_CANCELED 2
#define ERRCODE_TRANSACTION_ROLLBACK 3
#define ERRCODE_LOCK_NOT_AVAILABLE 4
#define ERRCODE_OUT_OF_MEMORY 5
#define ERRCODE_TO_CATEGORY(ec) (ec)

#ifndef lengthof
#define lengthof(array) (sizeof(array) / sizeof((array)[0]))
#endif

/* ---- StringInfo (minimal) ---- */
typedef struct StringInfoData
{
    char   *data;
    int     len;
    int     maxlen;
    int     cursor;
} StringInfoData;
typedef StringInfoData *StringInfo;

static inline void initStringInfo(StringInfo str)
{
    str->maxlen = 256;
    str->data = (char *)palloc(str->maxlen);
    str->data[0] = '\0';
    str->len = 0;
    str->cursor = 0;
}

static inline void appendStringInfo(StringInfo str, const char *fmt, ...)
{
    va_list args;
    int needed;
    va_start(args, fmt);
    needed = vsnprintf(NULL, 0, fmt, args);
    va_end(args);
    if (str->len + needed + 1 > str->maxlen)
    {
        str->maxlen = (str->len + needed + 1) * 2;
        str->data = (char *)repalloc(str->data, str->maxlen);
    }
    va_start(args, fmt);
    vsnprintf(str->data + str->len, str->maxlen - str->len, fmt, args);
    va_end(args);
    str->len += needed;
}

static inline void appendStringInfoChar(StringInfo str, char ch)
{
    if (str->len + 2 > str->maxlen)
    {
        str->maxlen *= 2;
        str->data = (char *)repalloc(str->data, str->maxlen);
    }
    str->data[str->len++] = ch;
    str->data[str->len] = '\0';
}

static inline void appendStringInfoString(StringInfo str, const char *s)
{
    int slen = strlen(s);
    if (str->len + slen + 1 > str->maxlen)
    {
        str->maxlen = (str->len + slen + 1) * 2;
        str->data = (char *)repalloc(str->data, str->maxlen);
    }
    memcpy(str->data + str->len, s, slen);
    str->len += slen;
    str->data[str->len] = '\0';
}

static inline void appendBinaryStringInfo(StringInfo str, const char *data, int datalen)
{
    if (datalen < 0) return;
    if (str->len + datalen + 1 > str->maxlen)
    {
        str->maxlen = (str->len + datalen + 1) * 2;
        str->data = (char *)repalloc(str->data, str->maxlen);
    }
    memcpy(str->data + str->len, data, datalen);
    str->len += datalen;
    str->data[str->len] = '\0';
}

static inline void resetStringInfo(StringInfo str)
{
    str->data[0] = '\0';
    str->len = 0;
    str->cursor = 0;
}

/* ---- fmgr stubs ---- */
#define PG_FUNCTION_ARGS void
#define PG_FUNCTION_INFO_V1(x)
#define PG_GETARG_TEXT_PP(n) NULL
#define PG_RETURN_NULL() return
#define PG_RETURN_TEXT_P(x) return

/* ---- Misc PG macros ---- */
#define Assert(x) ((void)0)
#define VARDATA_ANY(x) ((char *)(x))
#define VARSIZE_ANY_EXHDR(x) 0
/* Interrupt check -- the backend answers a cancel here.  The fuzz build
 * counts the calls instead: the lexer makes one per token it scans, a
 * token scanned again after the parser backtracks included.  A harness
 * that sets fuzz_step_limit (a bound linear in its input's length) fails
 * the input once the count passes it, so a parse whose work grows faster
 * than its input is a finding, as a crash is.  Zero leaves it off. */
extern long fuzz_steps;
extern long fuzz_step_limit;
extern void fuzz_step_overrun(void);
/* The bound a parse harness sets: tokens scanned, linear in the input's
 * bytes.  A token is at least one byte, so a parse that reads each token a
 * fixed number of times stays under it however long the input. */
#define FUZZ_STEP_LIMIT(size) (64L * (long) (size) + 4096L)
#define CHECK_FOR_INTERRUPTS() \
    do { \
        if (fuzz_step_limit > 0 && ++fuzz_steps > fuzz_step_limit) \
            fuzz_step_overrun(); \
    } while (0)

/* Stack-depth guard -- real PG raises an ERROR when stack usage exceeds
 * max_stack_depth.  The harness records the machine stack's top with
 * FUZZ_STACK_HERE() and sets fuzz_stack_jmp before calling the parser;
 * the guard measures from there and longjmps out past 128KB.  Both ends
 * are frame addresses, never a local's address: under ASan a local whose
 * address is taken may live on the sanitizer's heap-allocated fake stack,
 * and the distance between two of them is then meaningless. */
#define FUZZ_STACK_HERE() ((char *) __builtin_frame_address(0))
extern char  *fuzz_stack_base;
extern sigjmp_buf fuzz_stack_jmp;
extern int        fuzz_stack_jmp_set;

static inline void check_stack_depth(void)
{
    if (!fuzz_stack_base) return;       /* harness didn't set up — be liberal */
    ptrdiff_t used = (ptrdiff_t)(fuzz_stack_base - FUZZ_STACK_HERE());
    /* 128KB threshold — conservative because we only get called from
     * parse_primary, and there are ~6 intermediate frames between calls
     * (parse_expr → ... → parse_primary).  At -O1+ASan each frame can
     * be ~2KB, so 128KB allows ~80 levels of nesting before we bail. */
    if (used > 128 * 1024 && fuzz_stack_jmp_set) {
        siglongjmp(fuzz_stack_jmp, 1);
    }
}
#define Max(a, b) ((a) > (b) ? (a) : (b))
#define Min(a, b) ((a) < (b) ? (a) : (b))
#define pg_toupper(c) toupper((unsigned char)(c))
#define pg_tolower(c) tolower((unsigned char)(c))
#define pg_strcasecmp(a, b) strcasecmp((a), (b))
#define pg_strncasecmp(a, b, n) strncasecmp((a), (b), (n))
#define TEXTOID 25
#define snprintf snprintf
#define psprintf(...) ({ \
    int _n = snprintf(NULL, 0, __VA_ARGS__); \
    char *_s = (char *)palloc(_n + 1); \
    snprintf(_s, _n + 1, __VA_ARGS__); \
    _s; \
})

/* Stub out PG includes that the source files pull in */
#define POSTGRES_H
#define FMGR_H
#define FUNCAPI_H
#define MISCADMIN_H
#define BUILTINS_H
#define MEMUTILS_H
#define STRINGINFO_H

#endif /* FUZZ_PG_STUBS_H */
