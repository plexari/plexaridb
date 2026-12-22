/* Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * pdb_file_trailer.h — the last bytes of a file published by a rename
 *
 * The store's base, its fold segments and the projection files are each
 * written under a temporary name and renamed over the live one, so a reader
 * that opens the file once reads one write whole.  A copy that opens it
 * again for each piece does not: pg_rewind --source-server asks the running
 * source for each file a megabyte at a time, and a file published between
 * two pieces leaves the copy the old file's first part and the new one's
 * rest.  Where the two files are the same size, nothing else in the copy
 * shows it, and its rows are wrong.
 *
 * So each write draws an id at random and puts it in the file's header and
 * in its last eight bytes.  The pieces are copied in order, so a copy put
 * together from two files has the header of the earlier one and the trailer
 * of the later one, or no trailer, where the later file is larger and the
 * copy stops at the earlier one's size, or is shorter than what was copied
 * already.  No rows are read from either.  A base or a fold segment of a
 * format older than the trailer cannot be checked.
 */
#ifndef PDB_FILE_TRAILER_H
#define PDB_FILE_TRAILER_H

#include "postgres.h"

typedef struct PdbFileTrailer
{
    uint32 magic;    /* PDB_FILE_TRAILER_MAGIC */
    uint32 build_id; /* the id the file's header holds */
} PdbFileTrailer;

#define PDB_FILE_TRAILER_MAGIC 0x45444247 /* "GBDE" */

/* An id for one write of a file: random, never 0.  False when the system
 * gives no random bytes. */
static inline bool
pdb_file_build_id_draw(uint32 *id)
{
    do
    {
        if (!pg_strong_random(id, sizeof(*id)))
            return false;
    } while (*id == 0);
    return true;
}

static inline PdbFileTrailer
pdb_file_trailer(uint32 build_id)
{
    PdbFileTrailer t;

    t.magic = PDB_FILE_TRAILER_MAGIC;
    t.build_id = build_id;
    return t;
}

/* Why a file's last bytes are not the end of the write its header names, or
 * NULL when they are. */
static inline const char *
pdb_file_trailer_invalid(const PdbFileTrailer *t, uint32 build_id)
{
    if (t->magic != PDB_FILE_TRAILER_MAGIC)
        return "truncated: it does not end in a trailer";
    if (t->build_id != build_id)
        return "its beginning and its end are from two different builds";
    return NULL;
}

/* The same over a mapped file of size bytes, header_size of them its
 * header. */
static inline const char *
pdb_mapped_trailer_invalid(const void *base, size_t size, size_t header_size, uint32 build_id)
{
    PdbFileTrailer t;

    if (size < header_size + sizeof(t))
        return "truncated: it ends before its trailer";
    memcpy(&t, (const char *)base + size - sizeof(t), sizeof(t));
    return pdb_file_trailer_invalid(&t, build_id);
}

#endif /* PDB_FILE_TRAILER_H */
