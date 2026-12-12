/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Stack-depth-guard globals used by check_stack_depth() in pg_stubs.h.
 * Always linked into every fuzz binary (libFuzzer or standalone) so the
 * stack-overflow approximation works regardless of which driver is used.
 *
 * They live here, not in standalone_driver.c, because libFuzzer builds
 * link without standalone_driver.c.
 *
 * Also hosts the palloc-arena that tracks every fuzz-time allocation so
 * the harness can free them all between iterations.  Without this,
 * libFuzzer's long inner loop accumulates AST allocations until OOM —
 * which masquerades as a parser DoS bug.
 */
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

char       *fuzz_stack_base   = NULL;
sigjmp_buf  fuzz_stack_jmp;
int         fuzz_stack_jmp_set = 0;

/* The step bound of CHECK_FOR_INTERRUPTS() in pg_stubs.h: the count of
 * calls in this input, and the most it may reach (0: no bound). */
long        fuzz_steps = 0;
long        fuzz_step_limit = 0;

/* Abort, which libFuzzer reports with the input that caused it, as it
 * does a crash. */
void
fuzz_step_overrun(void)
{
    fprintf(stderr, "fuzz: the parse read more than %ld tokens, a bound "
            "linear in the input's length: its work grows faster than "
            "its input\n", fuzz_step_limit);
    abort();
}

/* ---- palloc arena ----------------------------------------------------
 *
 * Open-addressed hash set of live malloc'd pointers.  ~O(1) insert /
 * delete / lookup; reset just walks every slot once and frees each.
 *
 * Capacity grows when load factor > 0.7.  Tombstones are not reclaimed
 * separately — at reset time the whole table is freed and reallocated
 * fresh.
 */
typedef struct {
    void   **slots;       /* NULL = empty, TOMBSTONE = deleted, else live ptr */
    size_t   capacity;
    size_t   live;        /* live entries (not counting tombstones) */
    size_t   in_use;      /* live + tombstones */
} FuzzArena;

#define ARENA_TOMBSTONE ((void *)(uintptr_t)1)

static FuzzArena g_arena = {0};

static size_t arena_hash(void *p)
{
    uintptr_t x = (uintptr_t) p;
    /* fibonacci-style mix; pointers are 8-byte aligned, drop low 3 bits */
    x >>= 3;
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    return (size_t) x;
}

static void arena_grow(size_t new_cap)
{
    void **old_slots = g_arena.slots;
    size_t old_cap = g_arena.capacity;

    void **new_slots = (void **) calloc(new_cap, sizeof(void *));
    if (!new_slots) abort();

    for (size_t i = 0; i < old_cap; i++) {
        void *p = old_slots[i];
        if (!p || p == ARENA_TOMBSTONE) continue;
        size_t mask = new_cap - 1;
        size_t idx = arena_hash(p) & mask;
        while (new_slots[idx]) idx = (idx + 1) & mask;
        new_slots[idx] = p;
    }
    free(old_slots);
    g_arena.slots = new_slots;
    g_arena.capacity = new_cap;
    g_arena.in_use = g_arena.live;
}

void fuzz_arena_track(void *p)
{
    if (!p) return;
    if (g_arena.capacity == 0 ||
        (g_arena.in_use * 10) >= (g_arena.capacity * 7))
    {
        size_t new_cap = g_arena.capacity ? g_arena.capacity * 2 : 1024;
        arena_grow(new_cap);
    }
    size_t mask = g_arena.capacity - 1;
    size_t idx = arena_hash(p) & mask;
    while (g_arena.slots[idx] && g_arena.slots[idx] != ARENA_TOMBSTONE) {
        if (g_arena.slots[idx] == p) return;  /* already tracked */
        idx = (idx + 1) & mask;
    }
    if (g_arena.slots[idx] != ARENA_TOMBSTONE)
        g_arena.in_use++;
    g_arena.slots[idx] = p;
    g_arena.live++;
}

void fuzz_arena_untrack(void *p)
{
    if (!p || g_arena.capacity == 0) return;
    size_t mask = g_arena.capacity - 1;
    size_t idx = arena_hash(p) & mask;
    while (g_arena.slots[idx]) {
        if (g_arena.slots[idx] == p) {
            g_arena.slots[idx] = ARENA_TOMBSTONE;
            g_arena.live--;
            return;
        }
        idx = (idx + 1) & mask;
    }
}

void *fuzz_arena_realloc_track(void *old_ptr, void *new_ptr)
{
    if (old_ptr == new_ptr) {
        if (!old_ptr) fuzz_arena_track(new_ptr);
        return new_ptr;
    }
    fuzz_arena_untrack(old_ptr);
    fuzz_arena_track(new_ptr);
    return new_ptr;
}

void fuzz_arena_reset(void)
{
    for (size_t i = 0; i < g_arena.capacity; i++) {
        void *p = g_arena.slots[i];
        if (p && p != ARENA_TOMBSTONE)
            free(p);
        g_arena.slots[i] = NULL;
    }
    g_arena.live = 0;
    g_arena.in_use = 0;
    /* keep the table itself; it's reused next iteration */
}
