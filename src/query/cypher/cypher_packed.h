/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_packed.h -- a statement's parameters in the packed form: the subset
 * of PackStream the Bolt server sends for parameters that are all nulls,
 * booleans, integers, strings, lists and maps.
 */
#ifndef CYPHER_PACKED_H
#define CYPHER_PACKED_H

#include <stddef.h>

/* The Bolt server's own limits (bolt/src/packstream.rs MAX_DEPTH,
 * MAX_VALUES): the top map at depth 0, every key and value counted. */
#define CYPHER_PACKED_MAX_DEPTH     256
#define CYPHER_PACKED_MAX_VALUES    (4 << 20)
/* The longest string a jsonb holds (JENTRY_OFFLENMASK). */
#define CYPHER_PACKED_MAX_STRING    0x0FFFFFFF

typedef enum CypherPackedKind
{
    CYPHER_PACKED_NULL,
    CYPHER_PACKED_BOOL,
    CYPHER_PACKED_INT,
    CYPHER_PACKED_STRING,
    CYPHER_PACKED_LIST,         /* a list begins */
    CYPHER_PACKED_LIST_END,
    CYPHER_PACKED_MAP,          /* a map begins */
    CYPHER_PACKED_MAP_END
} CypherPackedKind;

typedef enum CypherPackedRole
{
    CYPHER_PACKED_TOP,          /* the parameters' map */
    CYPHER_PACKED_ELEM,         /* a list's element */
    CYPHER_PACKED_KEY,          /* a map's key (always a string) */
    CYPHER_PACKED_VALUE         /* a map's value */
} CypherPackedRole;

/* One value as the walk meets it: an integer in ival, a string's bytes in
 * s and len (inside the input, valid UTF-8 with no NUL), a container's
 * count of elements or pairs in ival at its beginning.  A container's end
 * comes with the role its beginning had. */
typedef void (*CypherPackedEmit) (void *arg, CypherPackedKind kind, CypherPackedRole role,
                                  int64 ival, const char *s, int len);

/*
 * Walk len bytes as one packed map, emitting each value in order.  False
 * when the bytes are not in the packed form, *bad_at the offset where the
 * walk stopped: an unknown or refused marker (a float, bytes, a
 * structure), a top value that is not a map, a key that is not a string, a
 * count or length past the bytes left, a string that is not UTF-8 or holds
 * a NUL, nesting past CYPHER_PACKED_MAX_DEPTH, more than
 * CYPHER_PACKED_MAX_VALUES values, or bytes after the map.  Values emitted
 * before a refusal are the caller's to discard.
 */
extern bool cypher_packed_walk(const unsigned char *buf, size_t len, CypherPackedEmit emit,
                               void *arg, size_t *bad_at);

#endif                          /* CYPHER_PACKED_H */
