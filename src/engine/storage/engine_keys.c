/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * engine_keys.c -- pdb_engine_key(key text), the SQL face of
 * pdb_is_engine_key() in plexaridb.h.
 *
 * pdb_engine_key() returns true when a property key is one the extension
 * keeps for itself (an entity's reserved fields, the executor's markers,
 * and the names the SQL modules keep in a node's properties), so the SQL
 * functions that list keys and the APOC functions that write maps hide or
 * refuse exactly the keys the C code does.  It looks at its argument alone,
 * with no SPI and no table read, so a SQL function that calls it reads no
 * rows a Cypher statement's scope would have to filter
 * (scripts/check-cypher-sql-scope.sh checks this).
 */
#include "postgres.h"
#include "fmgr.h"
#include "utils/builtins.h"

#include "plexaridb.h"

PG_FUNCTION_INFO_V1(pdb_engine_key);
Datum
pdb_engine_key(PG_FUNCTION_ARGS)
{
    text       *key = PG_GETARG_TEXT_PP(0);

    PG_RETURN_BOOL(pdb_is_engine_key(VARDATA_ANY(key),
                                     (int) VARSIZE_ANY_EXHDR(key)));
}
