/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb_abi.h — the stable binary interface plexaridb.so offers other
 * extensions
 *
 * The Apache-licensed extension (plexaridb.so) is loaded at server start
 * through shared_preload_libraries and provides services that the
 * enterprise extension, and in time third-party PlexariDB extensions, look
 * up at run time.  This header is the contract for that interface (the
 * ABI, application binary interface).
 *
 * Conventions:
 *   - Every symbol here is declared PGDLLEXPORT in plexaridb.so and
 *     PGDLLIMPORT in consumers.  The PLEXARIDB_ABI_EXPORT macro picks
 *     the right one based on whether plexaridb.so itself is being
 *     built (PLEXARIDB_BUILDING_DSO=1 in its CFLAGS).
 *
 *   - PLEXARIDB_ABI_VERSION is bumped any time the meaning of an
 *     existing symbol changes (signature, semantics, or required call
 *     order).  The enterprise extension's _PG_init checks it at load
 *     time and raises an error on a mismatch: refusing to load is far
 *     better than crashing on a stale symbol.
 *
 *   - Adding a new symbol does NOT require an ABI bump as long as it
 *     is purely additive.  Removing or renaming one does.
 *
 * This is intentionally a tiny surface.  The goal is to keep the
 * license boundary between the Apache 2.0 extension and the separately licensed
 * enterprise extension strict at the binary level too: the enterprise
 * library reaches into plexaridb.so only through the symbols in this
 * header, never through includes from the other source tree.
 */

#ifndef PLEXARIDB_ABI_H
#define PLEXARIDB_ABI_H

#include "postgres.h"

#ifdef PLEXARIDB_BUILDING_DSO
#define PLEXARIDB_ABI_EXPORT PGDLLEXPORT
#else
#define PLEXARIDB_ABI_EXPORT PGDLLIMPORT
#endif

/*
 * The ABI version, raised on any breaking change.  The enterprise extension
 * compares the value it was compiled against (this constant, built into its
 * library) with the value the running plexaridb.so reports at _PG_init.
 *
 * Version 3 exports pdb_extension_abi_version alone.  Version 2 also
 * exported pdb_entity_validator_hook; dropping that symbol broke the ABI,
 * so a consumer built against version 2 refuses to load.
 */
#define PLEXARIDB_ABI_VERSION 3

/*
 * Return the ABI version of the loaded plexaridb.so.  Dependent extensions
 * call it from _PG_init to refuse to load on a version mismatch.  The
 * signature of this function never changes; only the value it returns does.
 */
extern PLEXARIDB_ABI_EXPORT int pdb_extension_abi_version(void);

#endif /* PLEXARIDB_ABI_H */
