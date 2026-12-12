/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * plexaridb_guc.h — registering the extension's settings at load time
 *
 * Declares the two functions plexaridb_init.c calls during _PG_init to
 * define and then reserve the plexaridb.* settings (GUCs, PostgreSQL's
 * Grand Unified Configuration variables).  The variables themselves are
 * declared extern in plexaridb.h, which every file that reads them
 * includes; only these registration functions are private to runtime/.
 */

#ifndef PLEXARIDB_GUC_H
#define PLEXARIDB_GUC_H

/* Define every plexaridb.* setting.  It must run inside _PG_init, and only
 * once: a second call would redefine the settings and raise an error, which
 * the `initialized` guard in _PG_init prevents. */
extern void pdb_register_gucs(void);

/* Reserve the plexaridb prefix, so an unknown plexaridb.* name is refused.
 * It runs last in _PG_init, after every DefineCustom*Variable call. */
extern void pdb_reserve_guc_prefix(void);

#endif /* PLEXARIDB_GUC_H */
