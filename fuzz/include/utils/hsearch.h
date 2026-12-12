/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * fuzz stub for utils/hsearch.h: a table searched in order, for the few
 * entries a parse keeps (the parser's CASE memo).  Keys are compared as
 * bytes (HASH_BLOBS); the entry starts with its key, as in dynahash.
 * Storage comes from palloc, so the arena reset frees it with the parse.
 */
#ifndef FUZZ_HSEARCH_H
#define FUZZ_HSEARCH_H

#define HASH_ELEM       0x0001
#define HASH_BLOBS      0x0002
#define HASH_CONTEXT    0x0004

typedef enum
{
    HASH_FIND,
    HASH_ENTER,
    HASH_REMOVE,
    HASH_ENTER_NULL
} HASHACTION;

typedef struct HASHCTL
{
    Size        keysize;
    Size        entrysize;
    MemoryContext hcxt;
} HASHCTL;

typedef struct HTAB
{
    Size        keysize;
    Size        entrysize;
    long        used;
    long        cap;
    char       *entries;
} HTAB;

static inline HTAB *
hash_create(const char *name, long nelem, HASHCTL *info, int flags)
{
    HTAB       *h = (HTAB *) palloc0(sizeof(HTAB));

    (void) name;
    (void) flags;
    h->keysize = info->keysize;
    h->entrysize = info->entrysize;
    h->cap = nelem > 0 ? nelem : 8;
    h->entries = (char *) palloc0(h->cap * h->entrysize);
    return h;
}

static inline void *
hash_search(HTAB *h, const void *key, HASHACTION action, bool *found)
{
    long        i;
    char       *e;

    for (i = 0; i < h->used; i++)
    {
        e = h->entries + i * h->entrysize;
        if (memcmp(e, key, h->keysize) == 0)
        {
            if (found)
                *found = true;
            if (action == HASH_REMOVE)
            {
                memmove(e, e + h->entrysize, (h->used - i - 1) * h->entrysize);
                h->used--;
            }
            return e;
        }
    }
    if (found)
        *found = false;
    if (action != HASH_ENTER && action != HASH_ENTER_NULL)
        return NULL;
    if (h->used == h->cap)
    {
        h->cap *= 2;
        h->entries = (char *) repalloc(h->entries, h->cap * h->entrysize);
    }
    e = h->entries + h->used++ * h->entrysize;
    memset(e, 0, h->entrysize);
    memcpy(e, key, h->keysize);
    return e;
}

#endif
