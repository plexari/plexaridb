/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * fuzz stub for src/include/plexaridb.h.  The real header needs the
 * server's headers and version; the lexer and parser read only the
 * tuplestore macro from it, a no-op with no tuplestore here.
 */
#ifndef PLEXARIDB_H
#define PLEXARIDB_H

#define PDB_TUPLESTORE_DONESTORING(ts) ((void) 0)

#endif
