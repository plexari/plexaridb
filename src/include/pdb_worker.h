/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef PDB_WORKER_H
#define PDB_WORKER_H

#include "postgres.h"

#include "utils/guc.h"

/*
 * A background worker runs as the bootstrap superuser, and its connection
 * takes the search_path the database's settings give it (ALTER DATABASE ...
 * SET search_path), which the database's owner chooses.  A name the worker's
 * SQL leaves unqualified -- a function, an operator, an aggregate -- would
 * then be looked up first in a schema that owner controls, and run with the
 * worker's rights.
 *
 * Every worker calls this right after it connects.  The path is the one the
 * extension's own functions pin: the extension's schema, which only its
 * owner can create objects in, then pg_catalog, with temporary objects
 * last.  It is set as a session setting, so it replaces the database's and
 * a later SET LOCAL in the worker still applies.
 * scripts/check-worker-spi-qualified.sh requires the call.
 */
static inline void
pdb_worker_pin_search_path(void)
{
    SetConfigOption("search_path", "plexaridb, pg_catalog, pg_temp",
                    PGC_USERSET, PGC_S_SESSION);
}

#endif                          /* PDB_WORKER_H */
