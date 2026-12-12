/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * mapped_graph_register.c — Fast bulk mapped-graph registration in C.
 *
 * Exports:
 *   pdb_mapped_graph_create_c(graph, source, id_columns)
 *     — Registers one table/view as a node mapping and syncs its nodes.
 *       Returns (graph_id, nodes_synced).
 *   pdb_mapped_graph_add_relation_c(graph, source, fk_columns, target, edge_type)
 *     — Registers one FK as an edge mapping and syncs edges. Returns BIGINT.
 *
 * Performance strategy:
 *   - The per-(graph, schema, table) sync_nodes SQL has NO parameters; the
 *     schema/table identifiers and graph_id are literal-interpolated into
 *     the SQL string at plan time. One prepared plan is cached per
 *     (graph_id, schema, table) in a static HTAB kept in TopMemoryContext.
 *     Subsequent refresh calls execute the cached plan directly.
 *   - Same pattern for the tombstone phase and for edge sync.
 *   - The node-graph junction insert is a single static parameterized plan
 *     cached globally.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"

#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/index.h"
#include "catalog/namespace.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "executor/tuptable.h"

/*
 * ExecInsertIndexTuples signature evolved across PG versions:
 *   PG15:       (rri, slot, estate, update, noDupErr, specConflict,
 *                arbiterIndexes)                                                — 7
 *   PG16+:      adds bool onlySummarizing at the end                           — 8
 *
 * The wrapper PDB_EXEC_INSERT_INDEX_TUPLES picks the right arity per version.
 */
#if PG_VERSION_NUM >= 160000
#define PDB_EXEC_INSERT_INDEX_TUPLES(rri, slot, estate) \
    ExecInsertIndexTuples((rri), (slot), (estate), false, false, NULL, NIL, false)
#else
#define PDB_EXEC_INSERT_INDEX_TUPLES(rri, slot, estate) \
    ExecInsertIndexTuples((rri), (slot), (estate), false, false, NULL, NIL)
#endif
#include "miscadmin.h"
#include "nodes/execnodes.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/timestamp.h"
#include "utils/tuplestore.h"

#include "tenant_guard.h"
#include "utils/rls.h"
#include "utils/acl.h"
#include "plexaridb.h"
#include "graph_constraints.h"
#include "pdb_error_codes.h"   /* pdb_error_never_swallowed */

PG_FUNCTION_INFO_V1(pdb_mapped_graph_create_c);
PG_FUNCTION_INFO_V1(pdb_mapped_graph_add_relation_c);

static void
ensure_plan(SPIPlanPtr *slot, const char *sql, int nargs, Oid *argtypes)
{
    SPIPlanPtr p;

    if (*slot != NULL)
        return;

    p = SPI_prepare(sql, nargs, argtypes);
    if (p == NULL)
        ereport(ERROR,
                (errmsg("SPI_prepare failed: %s",
                        SPI_result_code_string(SPI_result))));

    if (SPI_keepplan(p) != 0)
        ereport(ERROR, (errmsg("SPI_keepplan failed")));

    *slot = p;
}

/* ====================================================================== */
/* Plan caches for per-(graph, schema, table) sync_nodes and tombstone    */
/* ====================================================================== */

typedef struct
{
    int32 graph_id;
    char  schema[NAMEDATALEN];
    char  table[NAMEDATALEN];
} SyncNodesPlanKey;

typedef struct
{
    SyncNodesPlanKey key;      /* must be first */
    SPIPlanPtr       plan;
    int64            id_cols_len;  /* detect schema changes (id cols reshaped) */
} SyncNodesPlanEntry;

static HTAB *sync_nodes_plan_cache = NULL;
static HTAB *tombstone_plan_cache  = NULL;

/* Per-(graph, src, tgt, edge_type) edge-sync cache. */
typedef struct
{
    int32 graph_id;
    char  src_schema[NAMEDATALEN];
    char  src_table[NAMEDATALEN];
    char  tgt_schema[NAMEDATALEN];
    char  tgt_table[NAMEDATALEN];
    char  edge_type[NAMEDATALEN];
} SyncEdgesPlanKey;

typedef struct
{
    SyncEdgesPlanKey key;      /* must be first */
    SPIPlanPtr       plan;
    int64            fk_cols_len;
} SyncEdgesPlanEntry;

static HTAB *sync_edges_plan_cache = NULL;

/* Global prepared plans for static SQL (all in TopMemoryContext) */
static SPIPlanPtr plan_lookup_graph_id     = NULL;   /* SELECT graph_id FROM pdb_graphs WHERE name=$1 */
static SPIPlanPtr plan_create_graph        = NULL;   /* SELECT pdb_create_graph($1) */
static SPIPlanPtr plan_check_mapping_node  = NULL;   /* node-mapping existence */
static SPIPlanPtr plan_check_mapping_edge  = NULL;
static SPIPlanPtr plan_upsert_mapping_node = NULL;   /* upsert into pdb_mapped_graph_mappings (node) */
static SPIPlanPtr plan_upsert_mapping_edge = NULL;
static SPIPlanPtr plan_column_exists       = NULL;
static SPIPlanPtr plan_source_exists       = NULL;
static SPIPlanPtr plan_junction_insert     = NULL;   /* junction insert by (graph_id, schema, table) */
static SPIPlanPtr plan_delete_edges        = NULL;   /* DELETE edges by edge_type */
static SPIPlanPtr plan_populate_edge_scope = NULL;   /* pdb_edge_scope bulk insert */
static SPIPlanPtr plan_delete_tombstoned_edges = NULL;
static SPIPlanPtr plan_delete_tombstoned   = NULL;   /* DELETE pdb_nodes tombstoned */

static void
init_plan_caches(void)
{
    if (sync_nodes_plan_cache != NULL)
        return;                 /* already initialised */

    {
        HASHCTL ctl;
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize   = sizeof(SyncNodesPlanKey);
        ctl.entrysize = sizeof(SyncNodesPlanEntry);
        ctl.hcxt      = TopMemoryContext;
        sync_nodes_plan_cache = hash_create("vgraph sync_nodes plans",
                                            64, &ctl,
                                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    {
        HASHCTL ctl;
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize   = sizeof(SyncNodesPlanKey);
        ctl.entrysize = sizeof(SyncNodesPlanEntry);
        ctl.hcxt      = TopMemoryContext;
        tombstone_plan_cache = hash_create("vgraph tombstone plans",
                                           64, &ctl,
                                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    {
        HASHCTL ctl;
        memset(&ctl, 0, sizeof(ctl));
        ctl.keysize   = sizeof(SyncEdgesPlanKey);
        ctl.entrysize = sizeof(SyncEdgesPlanEntry);
        ctl.hcxt      = TopMemoryContext;
        sync_edges_plan_cache = hash_create("vgraph sync_edges plans",
                                            128, &ctl,
                                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
}

/* ====================================================================== */
/* Small helpers                                                          */
/* ====================================================================== */

/* Split "schema.table" or bare "table" into two strings. For a bare name,
 * resolve via to_regclass() over the current search_path. Falls back to
 * 'public' if nothing is resolvable. */
static void
split_qualified(const char *qual, char **schema_out, char **table_out)
{
    const char *dot = strchr(qual, '.');

    if (dot != NULL)
    {
        size_t slen = dot - qual;
        *schema_out = pnstrdup(qual, slen);
        *table_out  = pstrdup(dot + 1);
        return;
    }

    /* Bare name — resolve via to_regclass. */
    {
        Oid argtypes[1] = { TEXTOID };
        Datum vals[1];
        char  nulls[1] = { ' ' };
        int   rc;

        vals[0] = CStringGetTextDatum(qual);
        rc = SPI_execute_with_args(
            "SELECT n.nspname::text, c.relname::text "
            "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
            "WHERE c.oid = to_regclass($1)",
            1, argtypes, vals, nulls, true, 1);
        if (rc == SPI_OK_SELECT && SPI_processed == 1)
        {
            bool isnull;
            Datum ds = SPI_getbinval(SPI_tuptable->vals[0],
                                     SPI_tuptable->tupdesc, 1, &isnull);
            Datum dt = SPI_getbinval(SPI_tuptable->vals[0],
                                     SPI_tuptable->tupdesc, 2, &isnull);
            *schema_out = TextDatumGetCString(ds);
            *table_out  = TextDatumGetCString(dt);
            return;
        }
        /* Unresolved: default to public. */
        *schema_out = pstrdup("public");
        *table_out  = pstrdup(qual);
    }
}

/* initcap(first_letter) — mirror plpgsql: upper(left(v_table,1)) || substr(v_table,2). */
static char *
default_label_from_table(const char *table)
{
    char *out = pstrdup(table);
    if (out[0] != '\0')
        out[0] = pg_toupper((unsigned char) out[0]);
    return out;
}

/* Extract TEXT[] elements into a palloc'd array of char* in current context.
 * Returns count; *out_names is NULL when count is 0. */
static int
text_array_to_cstrings(ArrayType *arr, char ***out_names)
{
    Datum *elems;
    bool  *nulls;
    int    n;
    char **names;
    int i;

    if (arr == NULL)
    {
        *out_names = NULL;
        return 0;
    }
    deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                      &elems, &nulls, &n);
    if (n <= 0)
    {
        *out_names = NULL;
        return 0;
    }
    names = (char **) palloc_extended(n * sizeof(char *), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
    {
        if (nulls[i])
            ereport(ERROR,
                    (errmsg("NULL element in text[] argument")));
        names[i] = TextDatumGetCString(elems[i]);
    }
    *out_names = names;
    return n;
}

/* Verify a column exists on a relation (table or view). */
static bool
column_exists(const char *schema, const char *table, const char *column)
{
    Oid argtypes[3] = { TEXTOID, TEXTOID, TEXTOID };
    Datum vals[3];
    char nulls[3] = { ' ', ' ', ' ' };
    int rc;
    bool exists = false;

    ensure_plan(&plan_column_exists,
        "SELECT 1 FROM pg_attribute a "
        "JOIN pg_class c ON c.oid = a.attrelid "
        "JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname = $1 AND c.relname = $2 AND a.attname = $3 "
        "  AND a.attnum > 0 AND NOT a.attisdropped",
        3, argtypes);

    vals[0] = CStringGetTextDatum(schema);
    vals[1] = CStringGetTextDatum(table);
    vals[2] = CStringGetTextDatum(column);

    rc = SPI_execute_plan(plan_column_exists, vals, nulls, true, 1);
    if (rc == SPI_OK_SELECT && SPI_processed >= 1)
        exists = true;
    return exists;
}

static bool
source_exists(const char *schema, const char *table)
{
    Oid argtypes[2] = { TEXTOID, TEXTOID };
    Datum vals[2];
    char  nulls[2] = { ' ', ' ' };
    int rc;

    ensure_plan(&plan_source_exists,
        "SELECT 1 FROM pg_class c "
        "JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname = $1 AND c.relname = $2 "
        "  AND c.relkind IN ('r','v','m','p')",
        2, argtypes);

    vals[0] = CStringGetTextDatum(schema);
    vals[1] = CStringGetTextDatum(table);
    rc = SPI_execute_plan(plan_source_exists, vals, nulls, true, 1);
    return (rc == SPI_OK_SELECT && SPI_processed >= 1);
}

/* Lookup or create a graph; returns graph_id. */
static int32
get_or_create_graph(const char *graph_name)
{
    Oid argtypes[1] = { TEXTOID };
    Datum vals[1];
    char  nulls[1] = { ' ' };
    int rc;
    int32 gid = 0;
    bool found = false;

    ensure_plan(&plan_lookup_graph_id,
        "SELECT graph_id FROM pdb_graphs WHERE graph_name = $1", 1, argtypes);

    vals[0] = CStringGetTextDatum(graph_name);
    /* read_only=false so SPI takes a fresh snapshot. Required so that
     * graphs created inside a sibling subtransaction that already
     * committed are visible. */
    rc = SPI_execute_plan(plan_lookup_graph_id, vals, nulls, false, 1);
    if (rc == SPI_OK_SELECT && SPI_processed == 1)
    {
        bool isnull;
        Datum d = SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 1, &isnull);
        if (!isnull)
        {
            gid = DatumGetInt32(d);
            found = true;
        }
    }
    if (found)
        return gid;

    ensure_plan(&plan_create_graph,
        "SELECT pdb_create_graph($1)::int4", 1, argtypes);
    rc = SPI_execute_plan(plan_create_graph, vals, nulls, false, 1);
    if (rc != SPI_OK_SELECT || SPI_processed != 1)
        ereport(ERROR, (errmsg("pdb_create_graph failed for \"%s\"", graph_name)));
    {
        bool isnull;
        Datum d = SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 1, &isnull);
        if (isnull)
            ereport(ERROR, (errmsg("pdb_create_graph returned NULL")));
        gid = DatumGetInt32(d);
    }
    return gid;
}

/*
 * Build "ARRAY[s.col1::text, s.col2::text, ...]::text[]".
 *
 * The source_pk column is text[] for single- and multi-column keys alike,
 * so an ARRAY[...]::text[] expression is emitted that matches it
 * via a straight equality comparison. The explicit ::text[] cast keeps the
 * planner from falling back to record-equality and lets the btree index on
 * (graph_id, source_schema, source_table, source_pk) be chosen for the join.
 * Works for both single- and multi-column keys with the same shape.
 */
static char *
build_pk_expr(char **cols, int ncols)
{
    StringInfoData buf;
    int i;

    initStringInfo(&buf);
    appendStringInfoString(&buf, "ARRAY[");
    for (i = 0; i < ncols; i++)
    {
        if (i > 0)
            appendStringInfoString(&buf, ", ");
        appendStringInfo(&buf, "s.%s::text", quote_identifier(cols[i]));
    }
    appendStringInfoString(&buf, "]::text[]");
    return buf.data;
}

/* Build "to_jsonb(s.*) - 'col1' - 'col2' ..." — strip id cols from props. */
static char *
build_props_expr(char **id_cols, int n_id_cols)
{
    StringInfoData buf;
    int i;
    initStringInfo(&buf);
    appendStringInfoString(&buf, "to_jsonb(s.*)");
    for (i = 0; i < n_id_cols; i++)
    {
        /* The column name is a jsonb key here, so a SQL literal. */
        char *quoted_literal = quote_literal_cstr(id_cols[i]);

        appendStringInfo(&buf, " - %s", quoted_literal);
        pfree(quoted_literal);
    }
    return buf.data;
}

/* ====================================================================== */
/* Cached sync_nodes plan execution                                       */
/* ====================================================================== */

/* Prepare-and-cache the sync_nodes plan for (graph_id, schema, table). */
static SPIPlanPtr
get_sync_nodes_plan(int32 graph_id, const char *schema, const char *table,
                    const char *label, char **id_cols, int n_id_cols)
{
    SyncNodesPlanKey key;
    SyncNodesPlanEntry *entry;
    bool found;

    memset(&key, 0, sizeof(key));
    key.graph_id = graph_id;
    strlcpy(key.schema, schema, NAMEDATALEN);
    strlcpy(key.table,  table,  NAMEDATALEN);

    entry = (SyncNodesPlanEntry *) hash_search(sync_nodes_plan_cache, &key,
                                               HASH_ENTER, &found);

    /* If schema reshaped (e.g. id column count changed), invalidate. */
    if (found && entry->id_cols_len != n_id_cols)
    {
        if (entry->plan != NULL)
            SPI_freeplan(entry->plan);
        entry->plan = NULL;
        found = false;
    }

    if (!found || entry->plan == NULL)
    {
        char *pk_expr;
        char *props_expr;
        elog(DEBUG1, "vgraph sync_nodes plan MISS for %s.%s", schema, table);
        pk_expr    = build_pk_expr(id_cols, n_id_cols);
        props_expr = build_props_expr(id_cols, n_id_cols);
        char *qschema    = pstrdup(quote_identifier(schema));
        char *qtable     = pstrdup(quote_identifier(table));
        char *lit_schema = quote_literal_cstr(schema);
        char *lit_table  = quote_literal_cstr(table);
        char *lit_label  = quote_literal_cstr(label);
        StringInfoData sql;
        SPIPlanPtr p;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "WITH src_prep AS ( "
            "    SELECT %s AS pk, %s AS props FROM %s.%s s "
            "), "
            "allocated AS ( "
            "    SELECT sp.pk, sp.props, "
            "           COALESCE(m.node_id, pdb_next_node_id()) AS nid "
            "    FROM src_prep sp "
            "    LEFT JOIN pdb_mapped_node_map m "
            "        ON m.graph_id = %d "
            "       AND m.source_schema = %s "
            "       AND m.source_table  = %s "
            "       AND m.source_pk     = sp.pk "
            "), "
            /* The ids that exist are updated, the rest inserted: ON
             * CONFLICT needs a b-tree key, which the node table on the
             * graph access method does not have.  The insert's NOT EXISTS
             * reads the statement's snapshot, so the rows node_update
             * changes are not inserted again. */
            "node_update AS ( "
            "    UPDATE pdb_nodes n SET "
            "        node_type   = %s, "
            "        properties  = a.props, "
            "        node_labels = ARRAY[%s], "
            "        updated_at  = NOW() "
            "    FROM allocated a WHERE n.node_id = a.nid "
            "), "
            "node_insert AS ( "
            "    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "    SELECT a.nid, %s, a.props, %d, ARRAY[%s] FROM allocated a "
            "    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = a.nid) "
            ") "
            "INSERT INTO pdb_mapped_node_map "
            "    (graph_id, source_schema, source_table, source_pk, node_id, deleted_at) "
            "SELECT %d, %s, %s, a.pk, a.nid, NULL FROM allocated a "
            "ON CONFLICT (graph_id, source_schema, source_table, source_pk) "
            "DO UPDATE SET deleted_at = NULL",
            pk_expr, props_expr, qschema, qtable,
            graph_id, lit_schema, lit_table,
            lit_label, lit_label,
            lit_label, graph_id, lit_label,
            graph_id, lit_schema, lit_table);

        p = SPI_prepare(sql.data, 0, NULL);
        if (p == NULL)
            ereport(ERROR,
                    (errmsg("SPI_prepare(sync_nodes) failed for %s.%s: %s",
                            schema, table,
                            SPI_result_code_string(SPI_result))));
        if (SPI_keepplan(p) != 0)
            ereport(ERROR,
                    (errmsg("SPI_keepplan(sync_nodes) failed for %s.%s",
                            schema, table)));

        entry->plan        = p;
        entry->id_cols_len = n_id_cols;
        pfree(sql.data);
    }
    else
    {
        elog(DEBUG1, "vgraph sync_nodes plan HIT for %s.%s", schema, table);
    }

    return entry->plan;
}

/*
 * The first registrant owns the graph; a later one must have the owner's
 * privileges (_pdb_mapped_claim_owner, mapped_graph_owner.c).  A C
 * registration reads its source as its caller, who chose to read it.
 */
static void
claim_owner(int32 graph_id)
{
    Oid         at[1] = {INT4OID};
    Datum       v[1];

    v[0] = Int32GetDatum(graph_id);
    if (SPI_execute_with_args("SELECT _pdb_mapped_claim_owner($1)", 1, at, v,
                              NULL, false, 0) != SPI_OK_SELECT)
        ereport(ERROR, (errmsg("the mapped graph's owner was not claimed")));
}

/* The relation a registration names, resolved once by
 * _pdb_mapped_register_oid (012_mapped_graph.sql), which refuses a name
 * the graph holds for another relation and a relation it holds under another
 * name.  The mapping stores it; the reads below name it as schema.table,
 * which this has just checked is it, and source_held checks again after. */
static Oid
register_oid(const char *graph_name, const char *schema, const char *table)
{
    Oid     argtypes[3] = { TEXTOID, TEXTOID, TEXTOID };
    Datum   vals[3];
    bool    isnull;
    Datum   d;
    int     rc;

    vals[0] = CStringGetTextDatum(graph_name);
    vals[1] = CStringGetTextDatum(schema);
    vals[2] = CStringGetTextDatum(table);
    rc = SPI_execute_with_args("SELECT _pdb_mapped_register_oid($1, $2, $3)",
                               3, argtypes, vals, NULL, true, 1);
    if (rc != SPI_OK_SELECT || SPI_processed != 1)
        ereport(ERROR, (errmsg("could not resolve the source %s.%s", schema, table)));
    d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
    if (isnull)
        ereport(ERROR, (errmsg("could not resolve the source %s.%s", schema, table)));
    return DatumGetObjectId(d);
}

/* The key columns have a type every writer of key text spells alike
 * (_pdb_mapped_key_types_stable), and lie inside the table's replica
 * identity, or the WAL apply worker could not log a delete
 * (_pdb_mapped_identity_covers): both in 012_mapped_graph.sql, which
 * refuse the key as the SQL registrations do. */
static void
key_columns_or_refuse(Oid relid, char **cols, int ncols)
{
    Oid        argtypes[2] = { OIDOID, TEXTARRAYOID };
    Datum      vals[2];
    Datum     *elems = palloc_extended(sizeof(Datum) * ncols, MCXT_ALLOC_HUGE);
    int        i;

    for (i = 0; i < ncols; i++)
        elems[i] = CStringGetTextDatum(cols[i]);
    vals[0] = ObjectIdGetDatum(relid);
    vals[1] = PointerGetDatum(construct_array(elems, ncols, TEXTOID, -1, false,
                                              TYPALIGN_INT));
    if (SPI_execute_with_args("SELECT _pdb_mapped_key_types_stable($1, $2), "
                              "_pdb_mapped_identity_covers($1, $2)",
                              2, argtypes, vals, NULL, true, 1) != SPI_OK_SELECT)
        ereport(ERROR, (errmsg("could not check the key columns of %s",
                               get_rel_name(relid))));
    pfree(elems);
}

/* After the reads: schema.table still names the mapping's relation, or the
 * transaction rolls back what they wrote (_pdb_mapped_source_held). */
static void
source_held(int32 graph_id, const char *schema, const char *table)
{
    Oid     argtypes[4] = { INT4OID, TEXTOID, TEXTOID, TEXTOID };
    Datum   vals[4];

    vals[0] = Int32GetDatum(graph_id);
    vals[1] = CStringGetTextDatum(schema);
    vals[2] = CStringGetTextDatum(table);
    vals[3] = CStringGetTextDatum(quote_qualified_identifier(schema, table));
    if (SPI_execute_with_args("SELECT _pdb_mapped_source_held($1, $2, $3, $4)",
                              4, argtypes, vals, NULL, true, 1) != SPI_OK_SELECT)
        ereport(ERROR, (errmsg("could not check the source %s.%s", schema, table)));
}

/* A sync reads its source as the role running it and tombstones a row it
 * does not see, so under a policy that restricts that role it would drop the
 * nodes the policy hides: refused, as _pdb_mapped_source_whole refuses in
 * the SQL syncs (scripts/check-topology-row-security.sh). */
static void
source_whole_or_refuse(Oid relid)
{
    if (OidIsValid(relid) && check_enable_rls(relid, InvalidOid, true) == RLS_ENABLED)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("row security on %s applies to %s, so a sync would drop the rows "
                        "its policies hide", get_rel_name(relid),
                        GetUserNameFromId(GetUserId(), false)),
                 errhint("Sync as the table's owner or a role that bypasses row security; "
                         "the janitor does.")));
}

/* Prepare-and-cache the tombstone plan for (graph_id, schema, table). */
static SPIPlanPtr
get_tombstone_plan(int32 graph_id, const char *schema, const char *table,
                   char **id_cols, int n_id_cols)
{
    SyncNodesPlanKey key;
    SyncNodesPlanEntry *entry;
    bool found;

    memset(&key, 0, sizeof(key));
    key.graph_id = graph_id;
    strlcpy(key.schema, schema, NAMEDATALEN);
    strlcpy(key.table,  table,  NAMEDATALEN);

    entry = (SyncNodesPlanEntry *) hash_search(tombstone_plan_cache, &key,
                                               HASH_ENTER, &found);

    if (found && entry->id_cols_len != n_id_cols)
    {
        if (entry->plan != NULL)
            SPI_freeplan(entry->plan);
        entry->plan = NULL;
        found = false;
    }

    if (!found || entry->plan == NULL)
    {
        char *pk_expr    = build_pk_expr(id_cols, n_id_cols);
        char *qschema    = pstrdup(quote_identifier(schema));
        char *qtable     = pstrdup(quote_identifier(table));
        char *lit_schema = quote_literal_cstr(schema);
        char *lit_table  = quote_literal_cstr(table);
        StringInfoData sql;
        SPIPlanPtr p;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "UPDATE pdb_mapped_node_map m "
            "   SET deleted_at = NOW() "
            " WHERE m.graph_id = %d "
            "   AND m.source_schema = %s "
            "   AND m.source_table  = %s "
            "   AND m.deleted_at IS NULL "
            "   AND NOT EXISTS ( "
            "     SELECT 1 FROM %s.%s s WHERE %s = m.source_pk "
            "   )",
            graph_id, lit_schema, lit_table,
            qschema, qtable, pk_expr);

        p = SPI_prepare(sql.data, 0, NULL);
        if (p == NULL)
            ereport(ERROR,
                    (errmsg("SPI_prepare(tombstone) failed for %s.%s",
                            schema, table)));
        if (SPI_keepplan(p) != 0)
            ereport(ERROR,
                    (errmsg("SPI_keepplan(tombstone) failed")));

        entry->plan        = p;
        entry->id_cols_len = n_id_cols;
        pfree(sql.data);
    }
    return entry->plan;
}

/* Prepare-and-cache the edge-sync plan. */
static SPIPlanPtr
get_sync_edges_plan(int32 graph_id,
                    const char *src_schema, const char *src_table,
                    char **src_id_cols, int n_src_id_cols,
                    const char *tgt_schema, const char *tgt_table,
                    char **fk_cols, int n_fk_cols,
                    const char *edge_type)
{
    SyncEdgesPlanKey key;
    SyncEdgesPlanEntry *entry;
    bool found;

    memset(&key, 0, sizeof(key));
    key.graph_id = graph_id;
    strlcpy(key.src_schema, src_schema, NAMEDATALEN);
    strlcpy(key.src_table,  src_table,  NAMEDATALEN);
    strlcpy(key.tgt_schema, tgt_schema, NAMEDATALEN);
    strlcpy(key.tgt_table,  tgt_table,  NAMEDATALEN);
    strlcpy(key.edge_type,  edge_type,  NAMEDATALEN);

    entry = (SyncEdgesPlanEntry *) hash_search(sync_edges_plan_cache, &key,
                                               HASH_ENTER, &found);
    if (found && entry->fk_cols_len != n_fk_cols)
    {
        if (entry->plan != NULL)
            SPI_freeplan(entry->plan);
        entry->plan = NULL;
        found = false;
    }

    if (!found || entry->plan == NULL)
    {
        char *src_pk_expr = build_pk_expr(src_id_cols, n_src_id_cols);
        char *fk_expr     = build_pk_expr(fk_cols, n_fk_cols);
        char *qsrc_s      = pstrdup(quote_identifier(src_schema));
        char *qsrc_t      = pstrdup(quote_identifier(src_table));
        char *lit_s_s     = quote_literal_cstr(src_schema);
        char *lit_s_t     = quote_literal_cstr(src_table);
        char *lit_t_s     = quote_literal_cstr(tgt_schema);
        char *lit_t_t     = quote_literal_cstr(tgt_table);
        char *lit_et      = quote_literal_cstr(edge_type);
        StringInfoData sql;
        SPIPlanPtr p;
        int i;

        /* NULL-any guard on FK components */
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id) "
            "SELECT pdb_next_edge_id(), sm.node_id, tm.node_id, pdb_edge_type_id(%s), %d "
            "FROM %s.%s s "
            "JOIN pdb_mapped_node_map sm "
            "  ON sm.graph_id = %d "
            " AND sm.source_schema = %s "
            " AND sm.source_table  = %s "
            " AND sm.source_pk     = %s "
            " AND sm.deleted_at IS NULL "
            "JOIN pdb_mapped_node_map tm "
            "  ON tm.graph_id = %d "
            " AND tm.source_schema = %s "
            " AND tm.source_table  = %s "
            " AND tm.source_pk     = %s "
            " AND tm.deleted_at IS NULL "
            "WHERE ",
            lit_et, graph_id,
            qsrc_s, qsrc_t,
            graph_id, lit_s_s, lit_s_t, src_pk_expr,
            graph_id, lit_t_s, lit_t_t, fk_expr);

        for (i = 0; i < n_fk_cols; i++)
        {
            if (i > 0) appendStringInfoString(&sql, " AND ");
            appendStringInfo(&sql, "s.%s IS NOT NULL",
                             quote_identifier(fk_cols[i]));
        }

        p = SPI_prepare(sql.data, 0, NULL);
        if (p == NULL)
            ereport(ERROR,
                    (errmsg("SPI_prepare(sync_edges) failed for %s.%s->%s.%s",
                            src_schema, src_table, tgt_schema, tgt_table)));
        if (SPI_keepplan(p) != 0)
            ereport(ERROR, (errmsg("SPI_keepplan(sync_edges) failed")));

        entry->plan        = p;
        entry->fk_cols_len = n_fk_cols;
        pfree(sql.data);
    }
    return entry->plan;
}

/* ====================================================================== */
/* GUC: enable bulk-load fast path via table_multi_insert                 */
/* ====================================================================== */

/* When true, first-register node sync uses table_multi_insert instead of
 * INSERT...SELECT.
 *
 * Default OFF: the executor sets up index maintenance once for a whole
 * INSERT...SELECT, while this path calls ExecInsertIndexTuples row by row,
 * so INSERT...SELECT is the better default.  This path writes the same
 * rows, and a session can SET plexaridb.use_bulk_copy = on to use it. */
static bool plexaridb_use_bulk_copy = false;

/* When true, first-register node sync drops the secondary indexes on
 * pdb_nodes and pdb_mapped_node_map BEFORE running the existing
 * INSERT...SELECT pipeline, then recreates them from snapshotted DDL.
 * This is the classic ETL pattern (drop indexes, bulk insert, rebuild).
 *
 * Default OFF because DROP INDEX takes AccessExclusiveLock on the table
 * for the duration of the load, briefly blocking concurrent readers of
 * pdb_nodes. Operators who can tolerate that window for a one-time bulk
 * register should SET plexaridb.use_deferred_index = on per-session.
 *
 * Primary keys and UNIQUE constraints are NEVER dropped — only secondary
 * non-unique indexes — so ON CONFLICT semantics on pdb_mapped_node_map
 * are preserved across the load. */
static bool plexaridb_use_deferred_index = false;

/* Rows fetched per batch by the bulk-load cursor.  Larger batches spread
 * the cost of each cursor fetch and sequence fetch over more rows, but
 * hold more memory per batch. */
#define VGRAPH_BULK_COPY_BATCH 16384

/* Called from _PG_init in plexaridb.c. */
extern void pdb_register_mapped_graph_gucs(void);
void
pdb_register_mapped_graph_gucs(void)
{
    DefineCustomBoolVariable("plexaridb.use_bulk_copy",
        "Use table_multi_insert fast path for first-register mapped graph node sync",
        "When ON, the first registration of a (graph, source) target uses a "
        "streaming table_multi_insert path to populate pdb_nodes and "
        "pdb_mapped_node_map. Refresh (UPSERT) registrations are unaffected. "
        "Default OFF: the existing INSERT...SELECT pipeline outperforms this "
        "path because PG amortizes index-maintenance setup per-statement, "
        "while the bulk path runs ExecInsertIndexTuples per row.",
        &plexaridb_use_bulk_copy,
        false,
        PGC_USERSET,
        0,
        NULL, NULL, NULL);

    DefineCustomBoolVariable("plexaridb.use_deferred_index",
        "Drop and rebuild secondary indexes during bulk register (classic ETL pattern)",
        "When ON, the first registration of a (graph, source) target snapshots "
        "the secondary (non-primary, non-unique) indexes on pdb_nodes and "
        "pdb_mapped_node_map, drops them, runs the standard INSERT...SELECT "
        "node-sync, then recreates the indexes from the saved DDL. The classic "
        "ETL drop-load-rebuild pattern. Primary keys and UNIQUE constraints "
        "are never touched, so ON CONFLICT semantics are preserved. "
        "Default OFF: DROP INDEX takes AccessExclusiveLock on pdb_nodes for "
        "the duration of the load, briefly blocking concurrent readers. "
        "Refresh (UPSERT) registrations are unaffected.",
        &plexaridb_use_deferred_index,
        false,
        PGC_USERSET,
        0,
        NULL, NULL, NULL);
}

/* ====================================================================== */
/* Bulk-load fast path: table_multi_insert + ExecInsertIndexTuples */
/* ====================================================================== */

/* Forward declaration of the bulk insert helper. */
static int64
bulk_register_via_multi_insert(int32 graph_id,
                               const char *schema, const char *table,
                               const char *label,
                               char **id_cols, int n_id_cols);

/* Quick existence check: are there any pdb_mapped_node_map rows for this
 * (graph_id, schema, table)? Used to decide whether the bulk fast path
 * is safe (it only handles the empty-target case). */
static bool
vgraph_has_existing_map_rows(int32 graph_id,
                             const char *schema, const char *table)
{
    static SPIPlanPtr plan = NULL;
    Oid argtypes[3] = { INT4OID, TEXTOID, TEXTOID };
    Datum vals[3];
    char  nulls[3] = { ' ', ' ', ' ' };
    int rc;

    ensure_plan(&plan,
        "SELECT 1 FROM pdb_mapped_node_map "
        " WHERE graph_id = $1 AND source_schema = $2 AND source_table = $3 "
        " LIMIT 1",
        3, argtypes);
    vals[0] = Int32GetDatum(graph_id);
    vals[1] = CStringGetTextDatum(schema);
    vals[2] = CStringGetTextDatum(table);
    rc = SPI_execute_plan(plan, vals, nulls, true, 1);
    return (rc == SPI_OK_SELECT && SPI_processed >= 1);
}

/* The extension's own relation of that name (pdb_relid): never one of the
 * same name in another schema. */
static Oid
lookup_pdb_table_oid(const char *relname)
{
    return pdb_relid(relname);
}

/*
 * bulk_register_via_multi_insert
 *
 * Streaming bulk-load path for first-register node sync. Opens a SPI cursor
 * over the source rows, builds (pdb_nodes, pdb_mapped_node_map) tuples in
 * batches, and writes each batch via table_multi_insert + ExecInsertIndexTuples.
 *
 * Pre-conditions (caller responsibility):
 *   - Inside an SPI_connect'd region.
 *   - graph_id is valid; (graph_id, schema, table) has NO existing rows in
 *     pdb_mapped_node_map (verified by vgraph_has_existing_map_rows).
 *
 * Triggers: table_multi_insert fires no trigger, statement or row, so a
 * node uniqueness constraint, whose keys the statement trigger writes,
 * keeps the caller off this path.  The pdb_node_graphs maintenance trigger
 * is replaced by an explicit junction insert the caller
 * (vgraph_create_internal) makes at the end.  The tenant and creator-id
 * stamping would be skipped too, so the path refuses to run when
 * plexaridb.tenant_id or plexaridb.current_user_id is set, or when row
 * security applies to either table.
 *
 * Returns: number of source rows synced.
 */
static int64
bulk_register_via_multi_insert(int32 graph_id,
                               const char *schema, const char *table,
                               const char *label,
                               char **id_cols, int n_id_cols)
{
    Relation       nodes_rel;
    Relation       vnm_rel;
    TupleDesc      nodes_td;
    TupleDesc      vnm_td;
    Oid            nodes_oid;
    Oid            vnm_oid;
    int            nodes_natts;
    int            vnm_natts;

    /* Attribute numbers (1-based) on each table. */
    int            n_node_id, n_node_type, n_props, n_graph_id, n_node_labels;
    int            n_created_at, n_updated_at;
    int            n_v_graph_id, n_v_schema, n_v_table,
                   n_v_pk, n_v_node_id, n_v_deleted_at;

    /* Per-batch executor state and result-rel infos for index maintenance. */
    EState        *estate;
    ResultRelInfo *nodes_rri;
    ResultRelInfo *vnm_rri;

    /* Bulk insert state per relation. */
    BulkInsertState bistate_nodes;
    BulkInsertState bistate_vnm;

    /* Command id used for table_multi_insert. */
    CommandId      cid;

    /* Cursor over source rows. */
    char          *pk_expr;
    char          *props_expr;
    char          *qschema;
    char          *qtable;
    StringInfoData src_sql;
    Portal         portal;

    /* Per-batch label literal as TextDatum (constant across batches). */
    Datum          label_datum;
    Datum          label_arr_datum;
    Datum          schema_datum;
    Datum          table_datum;
    Datum          graph_id_datum;
    Timestamp      now_ts;

    /* Accumulator. volatile because it is updated inside PG_TRY and the
     * compiler can't prove longjmp won't clobber it. */
    volatile int64 synced = 0;

    /* Per-batch memory context (reset between batches to bound memory). */
    MemoryContext  batch_cxt;
    MemoryContext  outer_cxt;

    /* ---------- Open relations ---------- */
    nodes_oid = lookup_pdb_table_oid("pdb_nodes");
    vnm_oid   = lookup_pdb_table_oid("pdb_mapped_node_map");
    if (!OidIsValid(nodes_oid) || !OidIsValid(vnm_oid))
        ereport(ERROR,
                (errmsg("bulk_register: pdb_nodes or pdb_mapped_node_map not found")));

    nodes_rel = table_open(nodes_oid, RowExclusiveLock);
    vnm_rel   = table_open(vnm_oid,   RowExclusiveLock);

    /* table_multi_insert writes past the row triggers, row security and
     * the INSERT permission check the executor would make: refuse under a
     * tenant or row security, and check the privilege here. */
    pdb_tenant_refuse_owner_tool("mapped graph registration's bulk copy");
    if (check_enable_rls(nodes_oid, InvalidOid, false) == RLS_ENABLED ||
        check_enable_rls(vnm_oid, InvalidOid, false) == RLS_ENABLED)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("mapped graph registration's bulk copy does not run under row security"),
                 errhint("SET plexaridb.use_bulk_copy = off: the registration then inserts "
                         "through the executor, under the policies.")));
    {
        AclResult   acl = pg_class_aclcheck(nodes_oid, GetUserId(), ACL_INSERT);

        if (acl != ACLCHECK_OK)
            aclcheck_error(acl, OBJECT_TABLE, RelationGetRelationName(nodes_rel));
        acl = pg_class_aclcheck(vnm_oid, GetUserId(), ACL_INSERT);
        if (acl != ACLCHECK_OK)
            aclcheck_error(acl, OBJECT_TABLE, RelationGetRelationName(vnm_rel));
    }

    nodes_td  = RelationGetDescr(nodes_rel);
    vnm_td    = RelationGetDescr(vnm_rel);
    nodes_natts = nodes_td->natts;
    vnm_natts   = vnm_td->natts;

    /* ---------- Resolve attribute numbers by name ---------- */
    n_node_id = n_node_type = n_props = n_graph_id = n_node_labels = 0;
    n_created_at = n_updated_at = 0;
    {
        int i;
        for (i = 0; i < nodes_natts; i++)
        {
            Form_pg_attribute att = TupleDescAttr(nodes_td, i);
            const char *name = NameStr(att->attname);
            if (att->attisdropped) continue;
            if      (strcmp(name, "node_id")          == 0) n_node_id     = i + 1;
            else if (strcmp(name, "node_type")        == 0) n_node_type   = i + 1;
            else if (strcmp(name, "properties")       == 0) n_props       = i + 1;
            else if (strcmp(name, "graph_id")         == 0) n_graph_id    = i + 1;
            else if (strcmp(name, "node_labels")      == 0) n_node_labels = i + 1;
            else if (strcmp(name, "created_at")       == 0) n_created_at  = i + 1;
            else if (strcmp(name, "updated_at")       == 0) n_updated_at  = i + 1;
        }
    }
    if (!n_node_id || !n_node_type || !n_props || !n_graph_id || !n_node_labels)
    {
        table_close(vnm_rel, RowExclusiveLock);
        table_close(nodes_rel, RowExclusiveLock);
        ereport(ERROR,
                (errmsg("bulk_register: pdb_nodes missing required columns")));
    }

    n_v_graph_id = n_v_schema = n_v_table = 0;
    n_v_pk = n_v_node_id = n_v_deleted_at = 0;
    {
        int i;
        for (i = 0; i < vnm_natts; i++)
        {
            Form_pg_attribute att = TupleDescAttr(vnm_td, i);
            const char *name = NameStr(att->attname);
            if (att->attisdropped) continue;
            if      (strcmp(name, "graph_id")      == 0) n_v_graph_id   = i + 1;
            else if (strcmp(name, "source_schema") == 0) n_v_schema     = i + 1;
            else if (strcmp(name, "source_table")  == 0) n_v_table      = i + 1;
            else if (strcmp(name, "source_pk")     == 0) n_v_pk         = i + 1;
            else if (strcmp(name, "node_id")       == 0) n_v_node_id    = i + 1;
            else if (strcmp(name, "deleted_at")    == 0) n_v_deleted_at = i + 1;
        }
    }
    if (!n_v_graph_id || !n_v_schema || !n_v_table ||
        !n_v_pk || !n_v_node_id)
    {
        table_close(vnm_rel, RowExclusiveLock);
        table_close(nodes_rel, RowExclusiveLock);
        ereport(ERROR,
                (errmsg("bulk_register: pdb_mapped_node_map missing required columns")));
    }

    /* ---------- Build constant per-batch datums ---------- */
    label_datum    = CStringGetTextDatum(label);
    {
        Datum elems[1];
        elems[0] = CStringGetTextDatum(label);
        label_arr_datum = PointerGetDatum(
            construct_array(elems, 1, TEXTOID, -1, false, TYPALIGN_INT));
    }
    schema_datum   = CStringGetTextDatum(schema);
    table_datum    = CStringGetTextDatum(table);
    graph_id_datum = Int32GetDatum(graph_id);
    now_ts         = GetCurrentTimestamp();

    /* ---------- Set up executor state for index maintenance ---------- */
    estate    = CreateExecutorState();
    nodes_rri = makeNode(ResultRelInfo);
    vnm_rri   = makeNode(ResultRelInfo);
    InitResultRelInfo(nodes_rri, nodes_rel, 1, NULL, 0);
    InitResultRelInfo(vnm_rri,   vnm_rel,   1, NULL, 0);
    ExecOpenIndices(nodes_rri, false);
    ExecOpenIndices(vnm_rri,   false);

    bistate_nodes = GetBulkInsertState();
    bistate_vnm   = GetBulkInsertState();

    cid  = GetCurrentCommandId(true);

    /* ---------- Build & open the source cursor ---------- */
    pk_expr    = build_pk_expr(id_cols, n_id_cols);
    props_expr = build_props_expr(id_cols, n_id_cols);
    qschema    = pstrdup(quote_identifier(schema));
    qtable     = pstrdup(quote_identifier(table));

    initStringInfo(&src_sql);
    appendStringInfo(&src_sql,
        "SELECT %s AS pk, %s AS props FROM %s.%s s",
        pk_expr, props_expr, qschema, qtable);

    portal = SPI_cursor_open_with_args("vgraph_bulk_src",
                                       src_sql.data,
                                       0, NULL, NULL, NULL,
                                       true,           /* read_only */
                                       0);
    if (portal == NULL)
        ereport(ERROR, (errmsg("SPI_cursor_open_with_args(bulk_src) failed: %s",
                               SPI_result_code_string(SPI_result))));

    /* Per-batch context lives under the SPI/per-query memory. The context
     * is allocated in CurrentMemoryContext (the SPI exec context) so it is
     * cleaned up even on early error. */
    outer_cxt = CurrentMemoryContext;
    batch_cxt = AllocSetContextCreate(outer_cxt,
                                      "vgraph bulk batch",
                                      ALLOCSET_DEFAULT_SIZES);

    /* ---------- Streaming batch loop ---------- */
    PG_TRY();
    {
        TupleTableSlot **node_slots = NULL;
        TupleTableSlot **vnm_slots  = NULL;

        for (;;)
        {
            uint64 nbatch;
            uint64 i;
            MemoryContext old;

            CHECK_FOR_INTERRUPTS();

            SPI_cursor_fetch(portal, true, VGRAPH_BULK_COPY_BATCH);
            nbatch = SPI_processed;
            if (nbatch == 0)
                break;

            MemoryContextReset(batch_cxt);
            old = MemoryContextSwitchTo(batch_cxt);

            node_slots = (TupleTableSlot **) palloc_extended(sizeof(TupleTableSlot *) * nbatch, MCXT_ALLOC_HUGE);
            vnm_slots  = (TupleTableSlot **) palloc_extended(sizeof(TupleTableSlot *) * nbatch, MCXT_ALLOC_HUGE);

            /*
             * Phase A: extract per-row pk + props from SPI cursor result.
             *
             * This MUST happen before any SPI_execute_* call (incl. the
             * sequence batch fetch below), because those reset SPI_tuptable
             * and would invalidate the SPITupleTable pointer underneath it.
             *
             * The Datums pulled out remain valid because deconstruct_array
             * isn't involved — these are direct binval pointers into the
             * SPI tuple memory which is owned by the cursor portal and lives
             * until the next fetch or close.
             *
             * The pk/props are also datumCopy'd into the batch context so
             * they survive past any later SPI calls in the same batch.
             */
            {
                TupleDesc src_td = SPI_tuptable->tupdesc;
                Datum   *pk_arr    = (Datum *) palloc_extended(sizeof(Datum) * nbatch, MCXT_ALLOC_HUGE);
                Datum   *props_arr = (Datum *) palloc_extended(sizeof(Datum) * nbatch, MCXT_ALLOC_HUGE);
                bool    *props_isnull = (bool *) palloc_extended(sizeof(bool) * nbatch, MCXT_ALLOC_HUGE);
                int64   *nid_arr   = (int64 *) palloc_extended(sizeof(int64) * nbatch, MCXT_ALLOC_HUGE);

                for (i = 0; i < nbatch; i++)
                {
                    HeapTuple src = SPI_tuptable->vals[i];
                    bool isnull_pk, isnull_props;
                    Datum pk_val   = SPI_getbinval(src, src_td, 1, &isnull_pk);
                    Datum props_val = SPI_getbinval(src, src_td, 2, &isnull_props);

                    if (isnull_pk)
                        ereport(ERROR,
                                (errmsg("bulk_register: NULL pk in source row")));

                    /* Copy datums into batch_cxt so they survive past the
                     * upcoming SPI_execute (sequence batch fetch). */
                    pk_arr[i] = datumCopy(pk_val, false /* byval */, -1 /* varlena */);
                    if (isnull_props)
                    {
                        props_arr[i]   = (Datum) 0;
                        props_isnull[i] = true;
                    }
                    else
                    {
                        props_arr[i]   = datumCopy(props_val, false, -1);
                        props_isnull[i] = false;
                    }
                }

                /* Phase B: the batch's node ids, each passing over an id a
                 * node holds (pdb_tam_next_node_ids): the sequence's blocks
                 * are per session, and an explicit-id insert or a re-sync
                 * can leave a held id ahead of it. */
                pdb_tam_next_node_ids(nid_arr, (int) nbatch);

                /* Phase C: build heap tuples and slots. */
                for (i = 0; i < nbatch; i++)
                {
                    Datum       node_vals[INDEX_MAX_KEYS];
                    bool        node_nulls[INDEX_MAX_KEYS];
                    Datum       v_vals[INDEX_MAX_KEYS];
                    bool        v_nulls[INDEX_MAX_KEYS];
                    HeapTuple   ntup;
                    HeapTuple   vtup;
                    TupleTableSlot *nslot;
                    TupleTableSlot *vslot;
                    int         k;
                    CHECK_FOR_INTERRUPTS();

                    /* ---- pdb_nodes tuple ---- */
                    for (k = 0; k < nodes_natts; k++)
                    {
                        node_vals[k]  = (Datum) 0;
                        node_nulls[k] = true;
                    }
                    node_vals [n_node_id     - 1] = Int64GetDatum(nid_arr[i]);
                    node_nulls[n_node_id     - 1] = false;
                    node_vals [n_node_type   - 1] = label_datum;
                    node_nulls[n_node_type   - 1] = false;
                    if (props_isnull[i])
                    {
                        /* Substitute empty jsonb to honour NOT NULL semantics
                         * (DEFAULT '{}' is not applied by table_multi_insert). */
                        node_vals[n_props - 1] =
                            DirectFunctionCall1(jsonb_in, CStringGetDatum("{}"));
                    }
                    else
                    {
                        node_vals[n_props - 1] = props_arr[i];
                    }
                    node_nulls[n_props       - 1] = false;
                    node_vals [n_graph_id    - 1] = graph_id_datum;
                    node_nulls[n_graph_id    - 1] = false;
                    node_vals [n_node_labels - 1] = label_arr_datum;
                    node_nulls[n_node_labels - 1] = false;
                    if (n_created_at > 0)
                    {
                        node_vals [n_created_at - 1] = TimestampGetDatum(now_ts);
                        node_nulls[n_created_at - 1] = false;
                    }
                    if (n_updated_at > 0)
                    {
                        node_vals [n_updated_at - 1] = TimestampGetDatum(now_ts);
                        node_nulls[n_updated_at - 1] = false;
                    }
                    /* vector_embedding stays NULL. */

                    ntup  = heap_form_tuple(nodes_td, node_vals, node_nulls);
                    nslot = MakeSingleTupleTableSlot(nodes_td, &TTSOpsHeapTuple);
                    ExecStoreHeapTuple(ntup, nslot, false);
                    node_slots[i] = nslot;

                    /* ---- pdb_mapped_node_map tuple ---- */
                    for (k = 0; k < vnm_natts; k++)
                    {
                        v_vals[k]  = (Datum) 0;
                        v_nulls[k] = true;
                    }
                    v_vals [n_v_graph_id - 1] = graph_id_datum;
                    v_nulls[n_v_graph_id - 1] = false;
                    v_vals [n_v_schema   - 1] = schema_datum;
                    v_nulls[n_v_schema   - 1] = false;
                    v_vals [n_v_table    - 1] = table_datum;
                    v_nulls[n_v_table    - 1] = false;
                    v_vals [n_v_pk       - 1] = pk_arr[i];
                    v_nulls[n_v_pk       - 1] = false;
                    v_vals [n_v_node_id  - 1] = Int64GetDatum(nid_arr[i]);
                    v_nulls[n_v_node_id  - 1] = false;
                    /* deleted_at stays NULL. */

                    vtup  = heap_form_tuple(vnm_td, v_vals, v_nulls);
                    vslot = MakeSingleTupleTableSlot(vnm_td, &TTSOpsHeapTuple);
                    ExecStoreHeapTuple(vtup, vslot, false);
                    vnm_slots[i] = vslot;
                }
            }

            /* ---- Bulk insert into pdb_nodes, then index it ---- */
            table_multi_insert(nodes_rel, node_slots, (int) nbatch,
                               cid, 0, bistate_nodes);
            for (i = 0; i < nbatch; i++)
            {
                List *recheck;
                /* Re-store as heap tuple slot so ExecInsertIndexTuples can
                 * read the ItemPointer set by table_multi_insert. */
                recheck = PDB_EXEC_INSERT_INDEX_TUPLES(nodes_rri, node_slots[i],
                                                       estate);
                list_free(recheck);
                ExecDropSingleTupleTableSlot(node_slots[i]);
            }

            /* ---- Bulk insert into pdb_mapped_node_map, then index it ---- */
            table_multi_insert(vnm_rel, vnm_slots, (int) nbatch,
                               cid, 0, bistate_vnm);
            for (i = 0; i < nbatch; i++)
            {
                List *recheck;
                recheck = PDB_EXEC_INSERT_INDEX_TUPLES(vnm_rri, vnm_slots[i],
                                                       estate);
                list_free(recheck);
                ExecDropSingleTupleTableSlot(vnm_slots[i]);
            }

            synced += (int64) nbatch;
            MemoryContextSwitchTo(old);
        }
    }
    PG_CATCH();
    {
        SPI_cursor_close(portal);
        FreeBulkInsertState(bistate_nodes);
        FreeBulkInsertState(bistate_vnm);
        ExecCloseIndices(nodes_rri);
        ExecCloseIndices(vnm_rri);
        FreeExecutorState(estate);
        table_close(vnm_rel,   RowExclusiveLock);
        table_close(nodes_rel, RowExclusiveLock);
        PG_RE_THROW();
    }
    PG_END_TRY();

    /* ---------- Cleanup ---------- */
    SPI_cursor_close(portal);
    FreeBulkInsertState(bistate_nodes);
    FreeBulkInsertState(bistate_vnm);
    ExecCloseIndices(nodes_rri);
    ExecCloseIndices(vnm_rri);
    FreeExecutorState(estate);
    MemoryContextDelete(batch_cxt);
    table_close(vnm_rel,   RowExclusiveLock);
    table_close(nodes_rel, RowExclusiveLock);

    pfree(src_sql.data);
    return synced;
}

/* ====================================================================== */
/* Deferred-index bulk-load path                                           */
/*                                                                        */
/* Snapshot secondary index DDL on pdb_nodes / pdb_mapped_node_map,      */
/* drop those indexes, run the existing first-register INSERT...SELECT    */
/* (via the cached sync_nodes plan), then recreate the indexes from the   */
/* saved DDL. Index names and DDL strings live in TopMemoryContext so     */
/* they survive subtransaction boundaries (a caller may wrap each call in */
/* a subtransaction; on rollback the snapshot must still be reachable to  */
/* drive the index rebuild in PG_CATCH).                                  */
/* ====================================================================== */

/*
 * Snapshot the secondary (non-primary, non-unique) indexes on `relid`.
 *
 * Allocates the result arrays in TopMemoryContext so the strings persist
 * across subtransaction abort. Returns count via *n_out; *names_out and
 * *ddl_out are parallel arrays.
 */
static void
snapshot_index_ddl(Oid relid,
                   char ***names_out, char ***ddl_out, int *n_out)
{
    Oid    argtypes[1] = { OIDOID };
    Datum  vals[1];
    char   nulls[1] = { ' ' };
    int    rc;
    int    n;
    char **names = NULL;
    char **ddls  = NULL;
    MemoryContext old;

    *names_out = NULL;
    *ddl_out   = NULL;
    *n_out     = 0;

    vals[0] = ObjectIdGetDatum(relid);

    /* Filter to non-primary AND non-unique indexes. The UNIQUE constraint
     * on pdb_mapped_node_map (graph_id, source_schema, source_table,
     * source_pk) must be preserved so ON CONFLICT semantics still work
     * after the rebuild. Names returned via ::regclass include schema if
     * needed. */
    /* read_only=false so SPI takes a fresh snapshot. Required: when one
     * transaction registers several tables, each prior table's
     * snapshot+drop+recreate cycle changes the pg_class/pg_index oids
     * for the recreated indexes. With read_only=true, SPI reuses the
     * outer transaction's older snapshot in which pg_get_indexdef()
     * returns NULL for the freshly-recreated index oids. */
    rc = SPI_execute_with_args(
        "SELECT indexrelid::regclass::text AS idxname, "
        "       pg_get_indexdef(indexrelid) AS ddl "
        "  FROM pg_index "
        " WHERE indrelid = $1 "
        "   AND NOT indisprimary "
        "   AND NOT indisunique "
        " ORDER BY indexrelid",
        1, argtypes, vals, nulls, false /* read_only */, 0);
    if (rc != SPI_OK_SELECT)
        ereport(ERROR,
                (errmsg("snapshot_index_ddl: SPI failed (rc=%d) for relid %u",
                        rc, relid)));

    n = (int) SPI_processed;
    if (n == 0)
        return;

    /* Allocate result arrays in TopMemoryContext so they survive
     * subtransaction abort (PG_CATCH path needs them to rebuild). */
    old = MemoryContextSwitchTo(TopMemoryContext);
    names = (char **) palloc_extended(n * sizeof(char *), MCXT_ALLOC_HUGE);
    ddls  = (char **) palloc_extended(n * sizeof(char *), MCXT_ALLOC_HUGE);
    MemoryContextSwitchTo(old);

    for (int i = 0; i < n; i++)
    {
        bool  isnull_n, isnull_d;
        Datum d_name = SPI_getbinval(SPI_tuptable->vals[i],
                                     SPI_tuptable->tupdesc, 1, &isnull_n);
        Datum d_ddl  = SPI_getbinval(SPI_tuptable->vals[i],
                                     SPI_tuptable->tupdesc, 2, &isnull_d);
        char *name_local;
        char *ddl_local;

        if (isnull_n || isnull_d)
            ereport(ERROR,
                    (errmsg("snapshot_index_ddl: NULL row in pg_index lookup "
                            "for relid %u (isnull_n=%d isnull_d=%d)",
                            relid, (int) isnull_n, (int) isnull_d)));

        /* SPI tuple memory is per-call; copy strings into TopMemoryContext. */
        name_local = TextDatumGetCString(d_name);
        ddl_local  = TextDatumGetCString(d_ddl);

        old = MemoryContextSwitchTo(TopMemoryContext);
        names[i] = pstrdup(name_local);
        ddls[i]  = pstrdup(ddl_local);
        MemoryContextSwitchTo(old);

        pfree(name_local);
        pfree(ddl_local);
    }

    *names_out = names;
    *ddl_out   = ddls;
    *n_out     = n;
}

/*
 * Drop each index in the array via SPI. Uses IF EXISTS so a re-entry
 * (e.g. after a partial PG_CATCH cleanup) is harmless. The names came
 * back from regclass::text so they may already include a schema prefix;
 * passed through quote_identifier-style escaping by re-parsing as a
 * qualified name.
 */
static void
drop_secondary_indexes(char **names, int n)
{
    for (int i = 0; i < n; i++)
    {
        StringInfoData sql;
        int rc;

        initStringInfo(&sql);
        /* The name is already a regclass-formatted text — it may contain
         * "schema.name" with quoting where needed. ::regclass output is
         * round-trip safe for DROP INDEX. */
        appendStringInfo(&sql, "DROP INDEX IF EXISTS %s", names[i]);
        rc = SPI_execute(sql.data, false, 0);
        if (rc != SPI_OK_UTILITY)
            ereport(ERROR,
                    (errmsg("DROP INDEX failed (rc=%d) for %s", rc, names[i])));
        pfree(sql.data);
    }
}

/*
 * Re-execute saved CREATE INDEX statements. Each DDL string is the full
 * pg_get_indexdef output (CREATE INDEX ... ON ... USING ... (...)).
 */
static void
recreate_indexes(char **ddl, int n)
{
    for (int i = 0; i < n; i++)
    {
        int rc = SPI_execute(ddl[i], false, 0);
        if (rc != SPI_OK_UTILITY)
            ereport(ERROR,
                    (errmsg("CREATE INDEX failed (rc=%d): %s", rc, ddl[i])));
    }
}

/*
 * Free the snapshot arrays allocated by snapshot_index_ddl. Safe to
 * call with n=0/NULL inputs.
 */
static void
free_index_snapshot(char **names, char **ddls, int n)
{
    if (n <= 0)
        return;
    for (int i = 0; i < n; i++)
    {
        if (names != NULL && names[i] != NULL) pfree(names[i]);
        if (ddls  != NULL && ddls[i]  != NULL) pfree(ddls[i]);
    }
    if (names != NULL) pfree(names);
    if (ddls  != NULL) pfree(ddls);
}

/*
 * bulk_register_via_deferred_index
 *
 * Same role as bulk_register_via_multi_insert but with a different
 * approach: drop secondary indexes, run the existing INSERT...SELECT
 * (via the cached sync_nodes plan), then rebuild the indexes.
 *
 * Failure recovery uses a subtransaction wrapping the whole
 * drop / insert / recreate sequence. On error, RollbackAndReleaseCurrentSubTransaction
 * undoes BOTH the DROP INDEX and any partial inserts, restoring the
 * pre-call state. Catalog operations are transactional, so the original
 * indexes reappear automatically — there is no need to re-execute the
 * recreate DDL during error unwind (which would violate PG_CATCH's
 * "no new SQL until error is cleared" rule and crash the backend).
 *
 * Returns: number of source rows synced (from SPI_processed of the
 * INSERT...SELECT, as the default first-register path returns it).
 */
static int64
bulk_register_via_deferred_index(int32 graph_id,
                                 const char *schema, const char *table,
                                 const char *label,
                                 char **id_cols, int n_id_cols)
{
    Oid pdb_nodes_oid;
    Oid pdb_vnm_oid;
    char **node_idx_names = NULL;
    char **node_idx_ddl   = NULL;
    int    n_node_idx     = 0;
    char **vnm_idx_names  = NULL;
    char **vnm_idx_ddl    = NULL;
    int    n_vnm_idx      = 0;
    volatile int64 synced = 0;
    MemoryContext caller_cxt = CurrentMemoryContext;
    ResourceOwner caller_owner = CurrentResourceOwner;

    pdb_nodes_oid = lookup_pdb_table_oid("pdb_nodes");
    pdb_vnm_oid   = lookup_pdb_table_oid("pdb_mapped_node_map");
    if (!OidIsValid(pdb_nodes_oid) || !OidIsValid(pdb_vnm_oid))
        ereport(ERROR,
                (errmsg("deferred_index: pdb_nodes or pdb_mapped_node_map not found")));

    /* Step 1: snapshot secondary index DDL into TopMemoryContext.
     * If snapshot fails there is no cleanup to do — nothing dropped yet. */
    snapshot_index_ddl(pdb_nodes_oid,
                       &node_idx_names, &node_idx_ddl, &n_node_idx);
    snapshot_index_ddl(pdb_vnm_oid,
                       &vnm_idx_names,  &vnm_idx_ddl,  &n_vnm_idx);

    /* Step 2: open a subtransaction so error recovery can rollback the
     * DROP INDEX statements transactionally. Catalog DDL is MVCC and
     * respects subtransaction boundaries — rollback restores the
     * dropped indexes automatically. */
    BeginInternalSubTransaction(NULL);
    /* BeginInternalSubTransaction switches into TopTransactionContext;
     * switch back to the caller's context for local allocations. */
    MemoryContextSwitchTo(caller_cxt);

    PG_TRY();
    {
        SPIPlanPtr plan;
        int        rc;

        /* Step 3: drop the secondary indexes. */
        drop_secondary_indexes(node_idx_names, n_node_idx);
        drop_secondary_indexes(vnm_idx_names,  n_vnm_idx);

        /* Step 4: run the existing first-register INSERT...SELECT, untouched.
         * Same SQL, same cached plan as the default path — only the index
         * maintenance has been deferred. */
        plan = get_sync_nodes_plan(graph_id, schema, table,
                                   label, id_cols, n_id_cols);
        rc = SPI_execute_plan(plan, NULL, NULL, false, 0);
        if (rc != SPI_OK_INSERT && rc != SPI_OK_SELECT &&
            rc != SPI_OK_UPDATE && rc != SPI_OK_INSERT_RETURNING &&
            rc != SPI_OK_UTILITY && rc != SPI_OK_SELINTO)
            ereport(ERROR,
                    (errmsg("deferred_index sync_nodes SPI failed (rc=%d) for %s.%s",
                            rc, schema, table)));
        synced = (int64) SPI_processed;

        /* Step 5: recreate indexes from snapshotted DDL. */
        recreate_indexes(node_idx_ddl, n_node_idx);
        recreate_indexes(vnm_idx_ddl,  n_vnm_idx);

        /* Step 6: commit the subtransaction. */
        ReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(caller_cxt);
        CurrentResourceOwner = caller_owner;
    }
    PG_CATCH();
    {
        /* Step 7: rollback the subtransaction. This:
         *   - clears the SPI/elog error state, allowing further SQL
         *   - undoes the DROP INDEX statements transactionally, so the
         *     ORIGINAL secondary indexes are restored automatically
         *   - undoes any partial inserts from the failed sync_nodes call
         *
         * No need to manually run CREATE INDEX in error recovery: catalog
         * MVCC handles it. This also avoids the "cannot CREATE INDEX while
         * in use" backend crash that occurs when issuing new SQL inside
         * PG_CATCH before the error is cleared. */
        MemoryContextSwitchTo(caller_cxt);
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(caller_cxt);
        CurrentResourceOwner = caller_owner;

        /* Snapshot arrays in TopMemoryContext are leaked on PG_RE_THROW;
         * acceptable: this is a one-shot failure path and the strings are
         * a few KB at most. */
        PG_RE_THROW();
    }
    PG_END_TRY();

    /* Success path: free the snapshot. */
    free_index_snapshot(node_idx_names, node_idx_ddl, n_node_idx);
    free_index_snapshot(vnm_idx_names,  vnm_idx_ddl,  n_vnm_idx);

    return synced;
}

/* ====================================================================== */
/* INTERNAL: create (register node mapping + sync nodes)                  */
/* ====================================================================== */

/* Returns nodes_synced via out parameter; returns graph_id as the function
 * value. Caller must be inside SPI_connect'd context. */
static int32
vgraph_create_internal(const char *graph_name,
                       const char *source,
                       char **id_cols, int n_id_cols,
                       int64 *out_nodes_synced)
{
    char *schema, *table;
    int32 graph_id;
    char *label;
    int i;
    Oid   relid;

    if (n_id_cols <= 0)
        ereport(ERROR, (errmsg("id_columns must contain at least one column")));

    /* An owner's tool: it writes nodes outside the tenant trigger's reach
     * (the bulk copy) and from another table's rows. */
    pdb_tenant_refuse_owner_tool("mapped graph registration");

    split_qualified(source, &schema, &table);

    if (!source_exists(schema, table))
        ereport(ERROR,
                (errmsg("source \"%s.%s\" does not exist (table or view)",
                        schema, table)));
    relid = register_oid(graph_name, schema, table);
    source_whole_or_refuse(relid);

    for (i = 0; i < n_id_cols; i++)
    {
        if (!column_exists(schema, table, id_cols[i]))
            ereport(ERROR,
                    (errmsg("id column \"%s\" does not exist on %s.%s",
                            id_cols[i], schema, table)));
    }
    key_columns_or_refuse(relid, id_cols, n_id_cols);

    graph_id = get_or_create_graph(graph_name);
    claim_owner(graph_id);

    label = default_label_from_table(table);

    /* ------ Upsert mapping row ------ */
    {
        int rc;
        Oid check_args[3] = { TEXTOID, TEXTOID, TEXTOID };

        ensure_plan(&plan_check_mapping_node,
            "SELECT 1 FROM pdb_mapped_graph_mappings "
            "WHERE graph_name = $1 AND source_schema = $2 AND source_table = $3 "
            "  AND mapping_type = 'node'",
            3, check_args);
        {
            Datum v3[3];
            char  n3[3] = { ' ', ' ', ' ' };
            bool already;

            v3[0] = CStringGetTextDatum(graph_name);
            v3[1] = CStringGetTextDatum(schema);
            v3[2] = CStringGetTextDatum(table);
            rc = SPI_execute_plan(plan_check_mapping_node, v3, n3, false, 1);
            already = (rc == SPI_OK_SELECT && SPI_processed >= 1);

            if (!already)
            {
                /* Build text[] id_cols for the INSERT */
                ArrayType *id_cols_arr;
                Datum *datums = (Datum *) palloc_extended(n_id_cols * sizeof(Datum), MCXT_ALLOC_HUGE);
                int j;
                for (j = 0; j < n_id_cols; j++)
                    datums[j] = CStringGetTextDatum(id_cols[j]);
                id_cols_arr = construct_array(datums, n_id_cols, TEXTOID,
                                              -1, false, TYPALIGN_INT);

                {
                    Oid ins_args[8] = { TEXTOID, INT4OID, TEXTOID, TEXTOID,
                                         TEXTOID, TEXTARRAYOID, TEXTOID, OIDOID };
                    ensure_plan(&plan_upsert_mapping_node,
                        "INSERT INTO pdb_mapped_graph_mappings "
                        "  (graph_name, graph_id, mapping_type, source_schema, source_table, "
                        "   id_column, id_columns, label_expr, source_oid) "
                        "VALUES ($1, $2, 'node', $3, $4, $5, $6, $7, $8)",
                        8, ins_args);
                }
                {
                    Datum iv[8];
                    char  in[8] = { ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ' };
                    iv[0] = CStringGetTextDatum(graph_name);
                    iv[1] = Int32GetDatum(graph_id);
                    iv[2] = CStringGetTextDatum(schema);
                    iv[3] = CStringGetTextDatum(table);
                    iv[4] = CStringGetTextDatum(id_cols[0]);
                    iv[5] = PointerGetDatum(id_cols_arr);
                    iv[6] = CStringGetTextDatum(label);
                    iv[7] = ObjectIdGetDatum(relid);
                    rc = SPI_execute_plan(plan_upsert_mapping_node, iv, in, false, 0);
                    if (rc != SPI_OK_INSERT)
                        ereport(ERROR,
                                (errmsg("insert into pdb_mapped_graph_mappings failed (rc=%d)", rc)));
                }
            }
        }
    }

    /* ------ Sync nodes ------
     *
     * Three first-register fast paths, dispatched in priority order:
     *
     *   1. plexaridb.use_deferred_index: drop secondary indexes on
     *      pdb_nodes and pdb_mapped_node_map, run the existing
     *      INSERT...SELECT, rebuild the indexes.  Uses the same cached
     *      SQL as the default path; only index maintenance is deferred.
     *      Amortizes index insertion cost over the full row set.
     *      Brief AccessExclusive lock on pdb_nodes during the load —
     *      operators must opt in.
     *
     *   2. plexaridb.use_bulk_copy: table_multi_insert path.
     *      Off by default — see the GUC docstring.
     *
     *   3. Default first-register path: cached INSERT...SELECT plan.
     *
     * Refresh (UPSERT) registrations always fall through to the cached
     * INSERT...SELECT plan regardless of GUC settings.
     */
    {
        bool is_first_register = !vgraph_has_existing_map_rows(graph_id,
                                                               schema, table);

        if (is_first_register && plexaridb_use_deferred_index)
        {
            int64 synced = bulk_register_via_deferred_index(graph_id,
                                                            schema, table,
                                                            label,
                                                            id_cols, n_id_cols);
            if (out_nodes_synced != NULL)
                *out_nodes_synced = synced;
        }
        else if (is_first_register && plexaridb_use_bulk_copy &&
                 !pdb_graph_constraints_any_keyed())
        {
            int64 synced = bulk_register_via_multi_insert(graph_id,
                                                          schema, table,
                                                          label,
                                                          id_cols, n_id_cols);
            if (out_nodes_synced != NULL)
                *out_nodes_synced = synced;
        }
        else
        {
            SPIPlanPtr plan = get_sync_nodes_plan(graph_id, schema, table,
                                                  label, id_cols, n_id_cols);
            int rc = SPI_execute_plan(plan, NULL, NULL, false, 0);
            /* CTE with RETURNING + final INSERT — SPI returns SPI_OK_INSERT. */
            if (rc != SPI_OK_INSERT && rc != SPI_OK_SELECT &&
                rc != SPI_OK_UPDATE && rc != SPI_OK_INSERT_RETURNING &&
                rc != SPI_OK_UTILITY && rc != SPI_OK_SELINTO)
                ereport(ERROR,
                        (errmsg("sync_nodes SPI failed (rc=%d) for %s.%s",
                                rc, schema, table)));
            if (out_nodes_synced != NULL)
                *out_nodes_synced = (int64) SPI_processed;
        }
    }

    /* ------ Tombstone phase ------ */
    {
        SPIPlanPtr plan = get_tombstone_plan(graph_id, schema, table,
                                             id_cols, n_id_cols);
        int rc = SPI_execute_plan(plan, NULL, NULL, false, 0);
        if (rc != SPI_OK_UPDATE)
            ereport(ERROR,
                    (errmsg("tombstone SPI failed (rc=%d) for %s.%s",
                            rc, schema, table)));
    }
    source_held(graph_id, schema, table);

    /* ------ Delete pdb_nodes for tombstoned rows ------ */
    {
        Oid argtypes[3] = { INT4OID, TEXTOID, TEXTOID };
        Datum vals[3];
        char  nulls[3] = { ' ', ' ', ' ' };
        /* A node a relationship names refuses deletion (the endpoint rule
         * keeps ON DELETE RESTRICT's meaning), so an edge cannot outlive
         * its endpoint; the SQL sync in 012_mapped_graph.sql runs this
         * same delete.
         * pdb-edge-delete-ok: endpoint-forced cascade for tombstoned nodes. */
        ensure_plan(&plan_delete_tombstoned_edges,
            "DELETE FROM pdb_edges_topology "
            " WHERE from_node IN ( "
            "     SELECT m.node_id FROM pdb_mapped_node_map m "
            "      WHERE m.graph_id = $1 "
            "        AND m.source_schema = $2 "
            "        AND m.source_table  = $3 "
            "        AND m.deleted_at IS NOT NULL "
            "   ) "
            "    OR to_node IN ( "
            "     SELECT m.node_id FROM pdb_mapped_node_map m "
            "      WHERE m.graph_id = $1 "
            "        AND m.source_schema = $2 "
            "        AND m.source_table  = $3 "
            "        AND m.deleted_at IS NOT NULL "
            "   )",
            3, argtypes);
        ensure_plan(&plan_delete_tombstoned,
            "DELETE FROM pdb_nodes "
            " WHERE graph_id = $1 "
            "   AND node_id IN ( "
            "     SELECT m.node_id FROM pdb_mapped_node_map m "
            "      WHERE m.graph_id = $1 "
            "        AND m.source_schema = $2 "
            "        AND m.source_table  = $3 "
            "        AND m.deleted_at IS NOT NULL "
            "   )",
            3, argtypes);
        vals[0] = Int32GetDatum(graph_id);
        vals[1] = CStringGetTextDatum(schema);
        vals[2] = CStringGetTextDatum(table);
        (void) SPI_execute_plan(plan_delete_tombstoned_edges, vals, nulls, false, 0);
        (void) SPI_execute_plan(plan_delete_tombstoned, vals, nulls, false, 0);
    }

    /* ------ Junction membership ------ */
    {
        Oid argtypes[3] = { INT4OID, TEXTOID, TEXTOID };
        Datum vals[3];
        char  nulls[3] = { ' ', ' ', ' ' };

        ensure_plan(&plan_junction_insert,
            "INSERT INTO pdb_node_graphs (node_id, graph_id) "
            "SELECT m.node_id, $1 FROM pdb_mapped_node_map m "
            "WHERE m.graph_id = $1 AND $1 <> 1 "
            "  AND m.source_schema = $2 "
            "  AND m.source_table  = $3 "
            "  AND m.deleted_at IS NULL "
            "ON CONFLICT (node_id, graph_id) DO NOTHING",
            3, argtypes);

        vals[0] = Int32GetDatum(graph_id);
        vals[1] = CStringGetTextDatum(schema);
        vals[2] = CStringGetTextDatum(table);
        (void) SPI_execute_plan(plan_junction_insert, vals, nulls, false, 0);
    }

    return graph_id;
}

/* ====================================================================== */
/* INTERNAL: add_relation (register edge mapping + sync edges)            */
/* ====================================================================== */

/* Fetch src-side id_columns for a registered node mapping. Caller owns
 * returned char** array (allocated in current memory context). */
static int
fetch_node_id_cols(const char *graph_name,
                   const char *schema, const char *table,
                   char ***out_cols, char **out_label)
{
    Oid argtypes[3] = { TEXTOID, TEXTOID, TEXTOID };
    Datum vals[3];
    char  nulls[3] = { ' ', ' ', ' ' };
    int rc;
    int n = 0;
    static SPIPlanPtr plan = NULL;

    ensure_plan(&plan,
        "SELECT COALESCE(id_columns, ARRAY[id_column])::text[], label_expr "
        "FROM pdb_mapped_graph_mappings "
        "WHERE graph_name = $1 AND source_schema = $2 AND source_table = $3 "
        "  AND mapping_type = 'node' LIMIT 1",
        3, argtypes);
    vals[0] = CStringGetTextDatum(graph_name);
    vals[1] = CStringGetTextDatum(schema);
    vals[2] = CStringGetTextDatum(table);
    rc = SPI_execute_plan(plan, vals, nulls, false, 1);
    if (rc != SPI_OK_SELECT || SPI_processed != 1)
        ereport(ERROR,
                (errmsg("source %s.%s not registered in graph \"%s\"",
                        schema, table, graph_name)));
    {
        bool isnull_a, isnull_b;
        Datum d_cols  = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull_a);
        Datum d_label = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 2, &isnull_b);

        if (isnull_a)
            ereport(ERROR, (errmsg("id_columns NULL for %s.%s", schema, table)));

        n = text_array_to_cstrings(DatumGetArrayTypeP(d_cols), out_cols);
        if (!isnull_b)
            *out_label = TextDatumGetCString(d_label);
        else
            *out_label = NULL;
    }
    return n;
}

static int64
vgraph_add_relation_internal(const char *graph_name,
                             const char *source,
                             char **fk_cols, int n_fk_cols,
                             const char *target,
                             const char *edge_type)
{
    char *src_schema, *src_table;
    char *tgt_schema, *tgt_table;
    int32 graph_id;
    char **src_id_cols;
    int   n_src_id_cols;
    char *unused_label;
    int i;
    int64 edges_synced = 0;
    Oid   relid;

    if (n_fk_cols <= 0)
        ereport(ERROR, (errmsg("fk_columns must contain at least one column")));

    pdb_tenant_refuse_owner_tool("mapped graph registration");

    split_qualified(source, &src_schema, &src_table);
    split_qualified(target, &tgt_schema, &tgt_table);
    relid = register_oid(graph_name, src_schema, src_table);
    source_whole_or_refuse(relid);

    for (i = 0; i < n_fk_cols; i++)
    {
        if (!column_exists(src_schema, src_table, fk_cols[i]))
            ereport(ERROR,
                    (errmsg("fk column \"%s\" does not exist on %s.%s",
                            fk_cols[i], src_schema, src_table)));
    }

    /* Look up graph_id; both src & tgt node mappings must exist. */
    {
        Oid at[1] = { TEXTOID };
        Datum v[1];
        char  n[1] = { ' ' };
        int rc;
        bool found = false;
        ensure_plan(&plan_lookup_graph_id,
            "SELECT graph_id FROM pdb_graphs WHERE graph_name = $1", 1, at);
        v[0] = CStringGetTextDatum(graph_name);
        /* read_only=false for fresh snapshot (see get_or_create_graph). */
        rc = SPI_execute_plan(plan_lookup_graph_id, v, n, false, 1);
        if (rc == SPI_OK_SELECT && SPI_processed == 1)
        {
            bool isnull;
            Datum d = SPI_getbinval(SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 1, &isnull);
            if (!isnull) { graph_id = DatumGetInt32(d); found = true; }
        }
        if (!found)
            ereport(ERROR,
                    (errmsg("mapped graph \"%s\" does not exist", graph_name)));
    }
    /* cppcheck-suppress legacyUninitvar ;
     * graph_id is set with found, and a lookup that finds no graph raises ERROR
     * above. */
    claim_owner(graph_id);

    /* Pull src-side id_columns (needed to build the PK join expr). */
    n_src_id_cols = fetch_node_id_cols(graph_name, src_schema, src_table,
                                       &src_id_cols, &unused_label);

    /* Verify target is also registered (label/id_cols not needed here). */
    {
        char **tgt_cols_tmp = NULL;
        char *tgt_label_tmp = NULL;
        (void) fetch_node_id_cols(graph_name, tgt_schema, tgt_table,
                                  &tgt_cols_tmp, &tgt_label_tmp);
    }

    /* ------ Idempotent mapping insert ------ */
    {
        Oid argtypes[6] = { TEXTOID, TEXTOID, TEXTOID, TEXTARRAYOID, TEXTOID, TEXTOID };
        Datum *fk_datums = (Datum *) palloc_extended(n_fk_cols * sizeof(Datum), MCXT_ALLOC_HUGE);
        ArrayType *fk_arr;
        int rc;
        int j;

        for (j = 0; j < n_fk_cols; j++)
            fk_datums[j] = CStringGetTextDatum(fk_cols[j]);
        fk_arr = construct_array(fk_datums, n_fk_cols, TEXTOID, -1, false, TYPALIGN_INT);

        /* Existence check: same src, fk_cols, tgt, edge_type */
        ensure_plan(&plan_check_mapping_edge,
            "SELECT 1 FROM pdb_mapped_graph_mappings "
            " WHERE graph_name    = $1 "
            "   AND source_schema = $2 "
            "   AND source_table  = $3 "
            "   AND fk_columns    = $4 "
            "   AND target_schema = $5 "
            "   AND target_table  = $6 "
            "   AND mapping_type  = 'edge'",
            6, argtypes);
        {
            Datum v[6];
            char  n[6] = { ' ', ' ', ' ', ' ', ' ', ' ' };
            bool already;
            v[0] = CStringGetTextDatum(graph_name);
            v[1] = CStringGetTextDatum(src_schema);
            v[2] = CStringGetTextDatum(src_table);
            v[3] = PointerGetDatum(fk_arr);
            v[4] = CStringGetTextDatum(tgt_schema);
            v[5] = CStringGetTextDatum(tgt_table);
            rc = SPI_execute_plan(plan_check_mapping_edge, v, n, false, 1);
            already = (rc == SPI_OK_SELECT && SPI_processed >= 1);

            if (!already)
            {
                Oid it[10] = { TEXTOID, INT4OID, TEXTOID, TEXTOID,
                               TEXTOID, TEXTARRAYOID, TEXTOID, TEXTOID, TEXTOID, TEXTOID };
                Datum iv[10];
                char  in[10] = { ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ' };
                ensure_plan(&plan_upsert_mapping_edge,
                    "INSERT INTO pdb_mapped_graph_mappings "
                    "  (graph_name, graph_id, mapping_type, source_schema, source_table, "
                    "   fk_column, fk_columns, target_schema, target_table, edge_type, "
                    "   source_oid) "
                    "VALUES ($1, $2, 'edge', $3, $4, $5, $6, $7, $8, $9, $10)",
                    10, (Oid[]) { TEXTOID, INT4OID, TEXTOID, TEXTOID,
                                  TEXTOID, TEXTARRAYOID, TEXTOID, TEXTOID, TEXTOID,
                                  OIDOID });
                (void) it;
                iv[0] = CStringGetTextDatum(graph_name);
                iv[1] = Int32GetDatum(graph_id);
                iv[2] = CStringGetTextDatum(src_schema);
                iv[3] = CStringGetTextDatum(src_table);
                iv[4] = CStringGetTextDatum(fk_cols[0]);
                iv[5] = PointerGetDatum(fk_arr);
                iv[6] = CStringGetTextDatum(tgt_schema);
                iv[7] = CStringGetTextDatum(tgt_table);
                iv[8] = CStringGetTextDatum(edge_type);
                iv[9] = ObjectIdGetDatum(relid);
                rc = SPI_execute_plan(plan_upsert_mapping_edge, iv, in, false, 0);
                if (rc != SPI_OK_INSERT)
                    ereport(ERROR,
                            (errmsg("insert edge mapping failed (rc=%d)", rc)));
            }
        }
    }

    /* ------ A topology graph holds the foreign-key columns in the
     * source's anchor, as the SQL registration does ------ */
    {
        Oid     argtypes[3] = {INT4OID, TEXTOID, TEXTOID};
        Datum   vals[3];
        int     rc;

        vals[0] = Int32GetDatum(graph_id);
        vals[1] = CStringGetTextDatum(src_schema);
        vals[2] = CStringGetTextDatum(src_table);
        rc = SPI_execute_with_args("SELECT _pdb_mapped_anchor_set($1, $2, $3) "
                                   "WHERE _pdb_mapped_is_topology($1)",
                                   3, argtypes, vals, NULL, false, 0);
        if (rc != SPI_OK_SELECT)
            ereport(ERROR,
                    (errmsg("the anchor of %s.%s was not made (rc=%d)", src_schema, src_table, rc)));
    }

    /* ------ Delete pre-existing edges of this type (full rebuild) ------ */
    {
        Oid argtypes[2] = { INT4OID, TEXTOID };
        Datum vals[2];
        char  nulls[2] = { ' ', ' ' };
        ensure_plan(&plan_delete_edges,
            "DELETE FROM pdb_edges_topology WHERE graph_id = $1 AND edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = $2)",
            2, argtypes);
        vals[0] = Int32GetDatum(graph_id);
        vals[1] = CStringGetTextDatum(edge_type);
        (void) SPI_execute_plan(plan_delete_edges, vals, nulls, false, 0);
    }

    /* ------ Set plexaridb.bulk_edge_insert for the edge inserts ------ */
    (void) set_config_option("plexaridb.bulk_edge_insert", "on",
                             PGC_USERSET, PGC_S_SESSION,
                             GUC_ACTION_LOCAL, true, 0, false);

    /* ------ Insert edges via cached plan ------ */
    {
        SPIPlanPtr plan = get_sync_edges_plan(graph_id,
                                              src_schema, src_table,
                                              src_id_cols, n_src_id_cols,
                                              tgt_schema, tgt_table,
                                              fk_cols, n_fk_cols,
                                              edge_type);
        int rc = SPI_execute_plan(plan, NULL, NULL, false, 0);
        if (rc != SPI_OK_INSERT && rc != SPI_OK_INSERT_RETURNING)
            ereport(ERROR,
                    (errmsg("sync_edges SPI failed (rc=%d) for %s.%s -> %s.%s",
                            rc, src_schema, src_table, tgt_schema, tgt_table)));
        edges_synced = (int64) SPI_processed;
    }
    source_held(graph_id, src_schema, src_table);

    /* ------ Populate pdb_edge_scope (bulk) ------ */
    {
        Oid argtypes[2] = { INT4OID, TEXTOID };
        Datum vals[2];
        char  nulls[2] = { ' ', ' ' };
        ensure_plan(&plan_populate_edge_scope,
            "INSERT INTO pdb_edge_scope (edge_id, graph_id) "
            "SELECT edge_id, $1 FROM pdb_edges_topology "
            "WHERE graph_id = $1 AND $1 <> 1 "
            "  AND edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = $2) "
            "ON CONFLICT (edge_id, graph_id) DO NOTHING",
            2, argtypes);
        vals[0] = Int32GetDatum(graph_id);
        vals[1] = CStringGetTextDatum(edge_type);
        (void) SPI_execute_plan(plan_populate_edge_scope, vals, nulls, false, 0);
    }

    (void) set_config_option("plexaridb.bulk_edge_insert", "off",
                             PGC_USERSET, PGC_S_SESSION,
                             GUC_ACTION_LOCAL, true, 0, false);

    return edges_synced;
}

/* ====================================================================== */
/* PUBLIC SQL: pdb_mapped_graph_create_c                                 */
/* ====================================================================== */

Datum
pdb_mapped_graph_create_c(PG_FUNCTION_ARGS)
{
    ReturnSetInfo  *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc       tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext   per_query_cxt;
    MemoryContext   old_cxt;
    char *graph_name;
    char *source;
    ArrayType *id_cols_arr;
    char **id_cols;
    int   n_id_cols;
    int32 graph_id;
    int64 nodes_synced = 0;
    Datum values[2];
    bool  nulls[2] = { false, false };

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2))
        ereport(ERROR, (errmsg("all arguments are required and must be non-NULL")));

    graph_name = text_to_cstring(PG_GETARG_TEXT_PP(0));
    source     = text_to_cstring(PG_GETARG_TEXT_PP(1));
    id_cols_arr = PG_GETARG_ARRAYTYPE_P(2);

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo) ||
        (rsinfo->allowedModes & SFRM_Materialize) == 0)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("materialize mode required")));
    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("function returning record called in incompatible context")));

    per_query_cxt = rsinfo->econtext->ecxt_per_query_memory;
    old_cxt = MemoryContextSwitchTo(per_query_cxt);
    tupdesc = CreateTupleDescCopy(tupdesc);
    tupdesc = BlessTupleDesc(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;
    MemoryContextSwitchTo(old_cxt);

    if (SPI_connect() != SPI_OK_CONNECT)
        ereport(ERROR, (errmsg("SPI_connect failed")));

    init_plan_caches();

    n_id_cols = text_array_to_cstrings(id_cols_arr, &id_cols);
    if (n_id_cols <= 0)
        ereport(ERROR, (errmsg("id_columns must contain at least one element")));

    graph_id = vgraph_create_internal(graph_name, source,
                                      id_cols, n_id_cols, &nodes_synced);

    SPI_finish();

    values[0] = Int32GetDatum(graph_id);
    values[1] = Int64GetDatum(nodes_synced);
    tuplestore_putvalues(tupstore, tupdesc, values, nulls);

    return (Datum) 0;
}

/* ====================================================================== */
/* PUBLIC SQL: pdb_mapped_graph_add_relation_c                           */
/* ====================================================================== */

Datum
pdb_mapped_graph_add_relation_c(PG_FUNCTION_ARGS)
{
    char *graph_name;
    char *source;
    ArrayType *fk_cols_arr;
    char *target;
    char *edge_type;
    char **fk_cols;
    int   n_fk_cols;
    int64 edges_synced;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2) ||
        PG_ARGISNULL(3) || PG_ARGISNULL(4))
        ereport(ERROR, (errmsg("all arguments are required and must be non-NULL")));

    graph_name  = text_to_cstring(PG_GETARG_TEXT_PP(0));
    source      = text_to_cstring(PG_GETARG_TEXT_PP(1));
    fk_cols_arr = PG_GETARG_ARRAYTYPE_P(2);
    target      = text_to_cstring(PG_GETARG_TEXT_PP(3));
    edge_type   = text_to_cstring(PG_GETARG_TEXT_PP(4));

    if (SPI_connect() != SPI_OK_CONNECT)
        ereport(ERROR, (errmsg("SPI_connect failed")));

    init_plan_caches();

    n_fk_cols = text_array_to_cstrings(fk_cols_arr, &fk_cols);
    if (n_fk_cols <= 0)
        ereport(ERROR, (errmsg("fk_columns must contain at least one element")));

    edges_synced = vgraph_add_relation_internal(graph_name, source,
                                                fk_cols, n_fk_cols,
                                                target, edge_type);

    SPI_finish();

    PG_RETURN_INT64(edges_synced);
}
