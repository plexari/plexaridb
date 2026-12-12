/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Fuzz harness for the packed-parameter walk (cypher_packed_walk): the
 * bytes pdb_cypher_bolt_packed takes from any role.  Beyond the sanitizers'
 * own checks, every walk is held to what the jsonb builder relies on, and a
 * broken promise aborts:
 *   - every string lies inside the input;
 *   - each container emits exactly the count its beginning gave, keys and
 *     values alternating in a map, and ends with the role it began with;
 *   - nesting never passes the limit, and an accepted walk closes the top
 *     map it opened and nothing else;
 *   - two walks of the same bytes agree.
 */
#include "pg_stubs.h"

#include "cypher_packed.h"

#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>

typedef struct Frame
{
    CypherPackedKind kind;
    CypherPackedRole role;
    int64       want;
    int64       got;
    bool        key_next;
} Frame;

typedef struct Check
{
    const unsigned char *buf;
    size_t      len;
    Frame       stack[CYPHER_PACKED_MAX_DEPTH + 2];
    int         depth;
    int         tops;
    uint64      events;
} Check;

static void
child(Check *c, CypherPackedRole role)
{
    Frame      *f;

    if (role == CYPHER_PACKED_TOP)
    {
        if (c->depth != 0 || c->tops++ != 0)
            abort();
        return;
    }
    if (c->depth == 0)
        abort();
    f = &c->stack[c->depth - 1];
    if (f->kind == CYPHER_PACKED_LIST)
    {
        if (role != CYPHER_PACKED_ELEM || f->got >= f->want)
            abort();
        f->got++;
    }
    else
    {
        if (role != (f->key_next ? CYPHER_PACKED_KEY : CYPHER_PACKED_VALUE))
            abort();
        if (f->key_next && f->got >= f->want)
            abort();
        if (!f->key_next)
            f->got++;
        f->key_next = !f->key_next;
    }
}

static void
check_emit(void *arg, CypherPackedKind kind, CypherPackedRole role, int64 ival,
           const char *s, int len)
{
    Check      *c = (Check *) arg;

    c->events++;
    if (kind == CYPHER_PACKED_LIST_END || kind == CYPHER_PACKED_MAP_END)
    {
        Frame      *f;

        if (c->depth == 0)
            abort();
        f = &c->stack[--c->depth];
        if ((kind == CYPHER_PACKED_LIST_END) != (f->kind == CYPHER_PACKED_LIST) ||
            f->role != role || f->got != f->want || (f->kind == CYPHER_PACKED_MAP && !f->key_next))
            abort();
        return;
    }
    if (role == CYPHER_PACKED_KEY && kind != CYPHER_PACKED_STRING)
        abort();
    child(c, role);
    if (kind == CYPHER_PACKED_STRING &&
        (len < 0 || (const unsigned char *) s < c->buf ||
         (const unsigned char *) s + len > c->buf + c->len))
        abort();
    if (kind == CYPHER_PACKED_LIST || kind == CYPHER_PACKED_MAP)
    {
        if (c->depth > CYPHER_PACKED_MAX_DEPTH || ival < 0)
            abort();
        c->stack[c->depth].kind = kind;
        c->stack[c->depth].role = role;
        c->stack[c->depth].want = ival;
        c->stack[c->depth].got = 0;
        c->stack[c->depth].key_next = true;
        c->depth++;
    }
}

int
LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    Check      *a;
    Check      *b;
    size_t      bad_a = 0;
    size_t      bad_b = 0;
    bool        ok_a = false;
    bool        ok_b = false;

    if (size > 1024 * 1024)
        return 0;
    a = calloc(1, sizeof(Check));
    b = calloc(1, sizeof(Check));
    if (a == NULL || b == NULL)
    {
        free(a);
        free(b);
        return 0;
    }
    a->buf = b->buf = data;
    a->len = b->len = size;
    fuzz_stack_base = FUZZ_STACK_HERE();
    fuzz_stack_jmp_set = 1;
    if (sigsetjmp(fuzz_stack_jmp, 1) == 0)
    {
        ok_a = cypher_packed_walk(data, size, check_emit, a, &bad_a);
        ok_b = cypher_packed_walk(data, size, check_emit, b, &bad_b);
        if (ok_a != ok_b || bad_a != bad_b || a->events != b->events || bad_a > size)
            abort();
        if (ok_a && (a->depth != 0 || a->tops != 1 || bad_a != size))
            abort();
    }
    fuzz_stack_jmp_set = 0;
    free(a);
    free(b);
    return 0;
}
