/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * batch_import.c -- bulk import of nodes and relationships.
 *
 * Each function builds multi-row statements a chunk at a time and runs them
 * through SPI: nodes are upserted by id (an UPDATE of the ids that exist and
 * an INSERT of the rest), relationships are inserted.
 *
 * Functions:
 *   pdb_batch_create_nodes(BIGINT[], TEXT[], JSONB[]) -> INT (count)
 *   pdb_batch_create_nodes_labeled(BIGINT[], JSONB, JSONB[]) -> INT (count)
 *   pdb_batch_create_edges(BIGINT[], BIGINT[], TEXT[], JSONB[]) -> INT (count)
 *   pdb_import_json(JSONB) -> JSONB (summary)
 *   pdb_multi_source_import(JSONB) -> JSONB (summary with per-source stats)
 */

#include "plexaridb.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/jsonb.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

extern int plexaridb_max_memory_mb;

/*
 * Rows per multi-row statement.  The values are inlined as quoted literals,
 * not SPI parameters, so the limit only bounds the statement's text.
 */
#define BATCH_CHUNK_SIZE 1000

PG_FUNCTION_INFO_V1(pdb_batch_create_nodes);
PG_FUNCTION_INFO_V1(pdb_batch_create_nodes_labeled);
PG_FUNCTION_INFO_V1(pdb_batch_create_edges);
PG_FUNCTION_INFO_V1(pdb_import_json);
PG_FUNCTION_INFO_V1(pdb_multi_source_import);

/*
 * The node batches upsert without ON CONFLICT, which needs a b-tree key that
 * the node table on the graph access method does not have.  A chunk's rows
 * are a VALUES list between these two: the ids that exist are updated, the
 * rest inserted.  The insert's NOT EXISTS reads the statement's snapshot, so
 * the rows the update changes are not inserted again.
 */
#define NODE_ROWS_HEAD \
    "WITH v (node_id, node_type, properties, graph_id, node_labels) AS (VALUES "
#define NODE_ROWS_UPSERT \
    "), upd AS (" \
    "UPDATE pdb_nodes n SET node_type = v.node_type, properties = v.properties, " \
    "node_labels = v.node_labels, updated_at = NOW() " \
    "FROM v WHERE n.node_id = v.node_id) " \
    "INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) " \
    "SELECT node_id, node_type, properties, graph_id, node_labels FROM v " \
    "WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id)"

/* The one bigint a counting statement returns. */
static int64
spi_single_count(void)
{
    bool    isnull;
    Datum   d;

    if (SPI_processed != 1)
        return 0;
    d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
    return isnull ? 0 : DatumGetInt64(d);
}

/*
 * Append a SQL text[] array literal built from one element of a JSONB
 * array-of-arrays (the label-set for a single node), to `out`.  Each member
 * must be a JSON string; the first becomes the node_type the caller reads
 * back via *first_label_out (a palloc'd copy the caller must free).  Empty or
 * non-array input yields ARRAY['Node'] and 'Node'.
 *
 * Example: the JSONB ["Person","Actor"] -> ARRAY['Person','Actor']::text[],
 * first label "Person".
 */
static void
append_label_set_literal(StringInfo out, Jsonb *labels_json, int idx,
                         char **first_label_out)
{
    JsonbValue *setp;         /* the idx'th element: a sub-array of labels */
    int         nlabels;
    bool        first = true;

    *first_label_out = NULL;

    setp = getIthJsonbValueFromContainer(&labels_json->root, idx);
    if (setp == NULL || setp->type != jbvBinary)
    {
        /* Missing or scalar entry: fall back to a single 'Node' label. */
        appendStringInfoString(out, "ARRAY['Node']::text[]");
        *first_label_out = pstrdup("Node");
        return;
    }

    nlabels = JsonContainerSize(setp->val.binary.data);
    if (nlabels <= 0)
    {
        appendStringInfoString(out, "ARRAY['Node']::text[]");
        *first_label_out = pstrdup("Node");
        return;
    }

    appendStringInfoString(out, "ARRAY[");
    for (int j = 0; j < nlabels; j++)
    {
        JsonbValue *lblp = getIthJsonbValueFromContainer(setp->val.binary.data,
                                                         j);
        char       *lstr;
        char       *quoted;

        if (lblp == NULL || lblp->type != jbvString)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("label at node %d position %d must be a JSON string",
                            idx, j)));

        lstr = pnstrdup(lblp->val.string.val, lblp->val.string.len);
        quoted = quote_literal_cstr(lstr);

        if (!first)
            appendStringInfoString(out, ", ");
        appendStringInfoString(out, quoted);
        first = false;

        if (*first_label_out == NULL)
            *first_label_out = pstrdup(lstr);

        pfree(quoted);
        pfree(lstr);
    }
    appendStringInfoString(out, "]::text[]");
}

/*
 * pdb_batch_create_nodes - Bulk insert nodes from parallel arrays.
 *
 * Args:
 *   node_ids   BIGINT[]  - Array of node IDs
 *   labels     TEXT[]    - Array of node labels (same length)
 *   properties JSONB[]   - Array of JSONB property objects (same length)
 *
 * Returns: INTEGER - number of nodes created/upserted
 */
Datum
pdb_batch_create_nodes(PG_FUNCTION_ARGS)
{
    ArrayType  *ids_array;
    ArrayType  *labels_array;
    ArrayType  *props_array;
    Datum      *id_datums;
    Datum      *label_datums;
    Datum      *prop_datums;
    bool       *id_nulls;
    bool       *label_nulls;
    bool       *prop_nulls;
    int         n_ids, n_labels, n_props;
    int         total_created = 0;
    bool        need_to_finish = false;
    int         gid;
    int         spi_result;

    /* Extract arrays */
    ids_array = PG_GETARG_ARRAYTYPE_P(0);
    labels_array = PG_GETARG_ARRAYTYPE_P(1);
    props_array = PG_GETARG_ARRAYTYPE_P(2);

    deconstruct_array(ids_array, INT8OID, 8, true, TYPALIGN_DOUBLE,
                      &id_datums, &id_nulls, &n_ids);
    deconstruct_array(labels_array, TEXTOID, -1, false, TYPALIGN_INT,
                      &label_datums, &label_nulls, &n_labels);
    deconstruct_array(props_array, JSONBOID, -1, false, TYPALIGN_INT,
                      &prop_datums, &prop_nulls, &n_props);
    for (int pi = 0; pi < n_props; pi++)
        if (!prop_nulls[pi])
            prop_datums[pi] = pdb_props_drop_nulls(prop_datums[pi]);

    /* Validate array lengths match */
    if (n_ids != n_labels || n_ids != n_props)
        ereport(ERROR,
                (errcode(ERRCODE_ARRAY_SUBSCRIPT_ERROR),
                 errmsg("all arrays must have the same length (got %d, %d, %d)",
                        n_ids, n_labels, n_props)));

    if (n_ids == 0)
        PG_RETURN_INT32(0);

    /* Enforce plexaridb.max_memory_mb before batch processing */
    {
        int  budget_mb = pdb_effective_memory_budget_mb();
        Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;
        if (mem_used > mem_limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("batch import memory usage (%zu bytes) exceeds "
                            "the memory budget (%d MB)",
                            mem_used, budget_mb),
                     errhint("Reduce batch size, or set plexaridb.max_memory_mb "
                             "(0 auto-detects with the safety factor).")));
    }

    /* Connect to SPI */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    /* nextval() cannot run in a parallel worker, so turn parallel query off
     * for this transaction. */
    pdb_disable_parallel_for_nextval();

    gid = get_current_graph_id();

    /* Process in chunks to avoid excessive SQL string length */
    for (int chunk_start = 0; chunk_start < n_ids; chunk_start += BATCH_CHUNK_SIZE)
    {
        StringInfoData sql;
        int chunk_end = chunk_start + BATCH_CHUNK_SIZE;
        int ret;

        if (chunk_end > n_ids)
            chunk_end = n_ids;

        /* Build the chunk's multi-row upsert */
        initStringInfo(&sql);
        appendStringInfoString(&sql, NODE_ROWS_HEAD);

        for (int i = chunk_start; i < chunk_end; i++)
        {
            int64   nid;
            char   *label;
            char   *props_str;

            if (id_nulls[i] || label_nulls[i])
                ereport(ERROR,
                        (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                         errmsg("node_id and label cannot be NULL (index %d)", i)));

            nid = DatumGetInt64(id_datums[i]);
            if (nid <= 0)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("node_id must be positive (got %ld at index %d)",
                                (long) nid, i)));

            label = TextDatumGetCString(label_datums[i]);

            if (prop_nulls[i])
                props_str = "'{}'::jsonb";
            else
            {
                Jsonb *jb = DatumGetJsonbP(prop_datums[i]);
                char  *json_cstr = JsonbToCString(NULL, &jb->root,
                                                   VARSIZE(jb));
                /* quote_literal_cstr escapes correctly whatever
                 * standard_conforming_strings is set to; the ::jsonb cast
                 * follows the literal. */
                char *quoted = quote_literal_cstr(json_cstr);
                StringInfoData escaped;
                initStringInfo(&escaped);
                appendStringInfoString(&escaped, quoted);
                appendStringInfoString(&escaped, "::jsonb");
                props_str = escaped.data;
                pfree(quoted);
                pfree(json_cstr);
            }

            if (i > chunk_start)
                appendStringInfoString(&sql, ", ");

            appendStringInfo(&sql, "(%ld, %s, %s, %d, ARRAY[%s]::text[])",
                             (long) nid,
                             quote_literal_cstr(label),
                             props_str,
                             gid,
                             quote_literal_cstr(label));

            pfree(label);
            if (!prop_nulls[i])
                pfree(props_str);
        }

        appendStringInfoString(&sql, NODE_ROWS_UPSERT);

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_INSERT)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("batch node insert failed (chunk %d-%d)",
                            chunk_start, chunk_end - 1)));

        total_created += (chunk_end - chunk_start);

        /* Allow interrupts between chunks */
        CHECK_FOR_INTERRUPTS();
    }

    if (need_to_finish)
        SPI_finish();

    pfree(id_datums);
    pfree(label_datums);
    pfree(prop_datums);

    PG_RETURN_INT32(total_created);
}

/*
 * pdb_batch_create_nodes_labeled - Bulk insert nodes preserving the FULL label
 * set of each node (a node may have several labels, e.g. :Person:Actor).
 *
 * The single-label pdb_batch_create_nodes stores only ARRAY[label]; importers
 * from Neo4j (where multi-label nodes are common) must use this variant so
 * Cypher can match on any of a node's labels.
 *
 * Args:
 *   node_ids   BIGINT[]  - Array of node IDs
 *   labels     JSONB     - Array of label arrays, one per node, aligned with
 *                          node_ids, e.g. [["Person","Actor"],["Movie"]].
 *                          The first label of each set becomes node_type.
 *   properties JSONB[]   - Array of JSONB property objects (aligned)
 *
 * Returns: INTEGER - number of nodes created/upserted
 */
Datum
pdb_batch_create_nodes_labeled(PG_FUNCTION_ARGS)
{
    ArrayType  *ids_array;
    Jsonb      *labels_json;
    ArrayType  *props_array;
    Datum      *id_datums;
    Datum      *prop_datums;
    bool       *id_nulls;
    bool       *prop_nulls;
    int         n_ids, n_labels, n_props;
    int         total_created = 0;
    bool        need_to_finish = false;
    int         gid;
    int         spi_result;

    ids_array = PG_GETARG_ARRAYTYPE_P(0);
    labels_json = PG_GETARG_JSONB_P(1);
    props_array = PG_GETARG_ARRAYTYPE_P(2);

    if (!JB_ROOT_IS_ARRAY(labels_json))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("labels must be a JSON array of label arrays")));

    deconstruct_array(ids_array, INT8OID, 8, true, TYPALIGN_DOUBLE,
                      &id_datums, &id_nulls, &n_ids);
    deconstruct_array(props_array, JSONBOID, -1, false, TYPALIGN_INT,
                      &prop_datums, &prop_nulls, &n_props);
    for (int pi = 0; pi < n_props; pi++)
        if (!prop_nulls[pi])
            prop_datums[pi] = pdb_props_drop_nulls(prop_datums[pi]);
    n_labels = JB_ROOT_COUNT(labels_json);

    if (n_ids != n_labels || n_ids != n_props)
        ereport(ERROR,
                (errcode(ERRCODE_ARRAY_SUBSCRIPT_ERROR),
                 errmsg("node_ids, labels and properties must have the same "
                        "length (got %d, %d, %d)", n_ids, n_labels, n_props)));

    if (n_ids == 0)
        PG_RETURN_INT32(0);

    {
        int  budget_mb = pdb_effective_memory_budget_mb();
        Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;
        if (mem_used > mem_limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("batch import memory usage (%zu bytes) exceeds "
                            "the memory budget (%d MB)",
                            mem_used, budget_mb),
                     errhint("Reduce batch size, or set plexaridb.max_memory_mb "
                             "(0 auto-detects with the safety factor).")));
    }

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    pdb_disable_parallel_for_nextval();
    gid = get_current_graph_id();

    for (int chunk_start = 0; chunk_start < n_ids; chunk_start += BATCH_CHUNK_SIZE)
    {
        StringInfoData sql;
        int chunk_end = chunk_start + BATCH_CHUNK_SIZE;
        int ret;

        if (chunk_end > n_ids)
            chunk_end = n_ids;

        initStringInfo(&sql);
        appendStringInfoString(&sql, NODE_ROWS_HEAD);

        for (int i = chunk_start; i < chunk_end; i++)
        {
            int64           nid;
            char           *props_str;
            char           *first_label = NULL;
            StringInfoData  labels_lit;
            CHECK_FOR_INTERRUPTS();

            if (id_nulls[i])
                ereport(ERROR,
                        (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                         errmsg("node_id cannot be NULL (index %d)", i)));

            nid = DatumGetInt64(id_datums[i]);
            if (nid <= 0)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("node_id must be positive (got %ld at index %d)",
                                (long) nid, i)));

            if (prop_nulls[i])
                props_str = "'{}'::jsonb";
            else
            {
                Jsonb *jb = DatumGetJsonbP(prop_datums[i]);
                char  *json_cstr = JsonbToCString(NULL, &jb->root, VARSIZE(jb));
                char  *quoted = quote_literal_cstr(json_cstr);
                StringInfoData escaped;
                initStringInfo(&escaped);
                appendStringInfoString(&escaped, quoted);
                appendStringInfoString(&escaped, "::jsonb");
                props_str = escaped.data;
                pfree(quoted);
                pfree(json_cstr);
            }

            /* Build the node_labels ARRAY[...] literal and learn node_type. */
            initStringInfo(&labels_lit);
            append_label_set_literal(&labels_lit, labels_json, i, &first_label);

            if (i > chunk_start)
                appendStringInfoString(&sql, ", ");

            appendStringInfo(&sql, "(%ld, %s, %s, %d, %s)",
                             (long) nid,
                             quote_literal_cstr(first_label),
                             props_str,
                             gid,
                             labels_lit.data);

            pfree(first_label);
            pfree(labels_lit.data);
            if (!prop_nulls[i])
                pfree(props_str);
        }

        appendStringInfoString(&sql, NODE_ROWS_UPSERT);

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_INSERT)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("batch node insert failed (chunk %d-%d)",
                            chunk_start, chunk_end - 1)));

        total_created += (chunk_end - chunk_start);
        CHECK_FOR_INTERRUPTS();
    }

    if (need_to_finish)
        SPI_finish();

    pfree(id_datums);
    pfree(prop_datums);

    PG_RETURN_INT32(total_created);
}

/*
 * pdb_batch_create_edges - Bulk insert edges from parallel arrays.
 *
 * Args:
 *   from_nodes  BIGINT[]  - Source node IDs
 *   to_nodes    BIGINT[]  - Target node IDs
 *   labels      TEXT[]    - Edge type labels
 *   properties  JSONB[]   - Edge properties (optional, defaults to '{}')
 *
 * Returns: INTEGER - number of edges created
 */
Datum
pdb_batch_create_edges(PG_FUNCTION_ARGS)
{
    ArrayType  *from_array;
    ArrayType  *to_array;
    ArrayType  *labels_array;
    ArrayType  *props_array;
    Datum      *from_datums;
    Datum      *to_datums;
    Datum      *label_datums;
    Datum      *prop_datums;
    bool       *from_nulls;
    bool       *to_nulls;
    bool       *label_nulls;
    bool       *prop_nulls;
    int         n_from, n_to, n_labels, n_props;
    int         total_created = 0;
    bool        need_to_finish = false;
    int         gid;
    int         spi_result;

    /* Extract arrays */
    from_array = PG_GETARG_ARRAYTYPE_P(0);
    to_array = PG_GETARG_ARRAYTYPE_P(1);
    labels_array = PG_GETARG_ARRAYTYPE_P(2);
    props_array = PG_GETARG_ARRAYTYPE_P(3);

    deconstruct_array(from_array, INT8OID, 8, true, TYPALIGN_DOUBLE,
                      &from_datums, &from_nulls, &n_from);
    deconstruct_array(to_array, INT8OID, 8, true, TYPALIGN_DOUBLE,
                      &to_datums, &to_nulls, &n_to);
    deconstruct_array(labels_array, TEXTOID, -1, false, TYPALIGN_INT,
                      &label_datums, &label_nulls, &n_labels);
    deconstruct_array(props_array, JSONBOID, -1, false, TYPALIGN_INT,
                      &prop_datums, &prop_nulls, &n_props);
    for (int pi = 0; pi < n_props; pi++)
        if (!prop_nulls[pi])
            prop_datums[pi] = pdb_props_drop_nulls(prop_datums[pi]);

    /* Validate array lengths match */
    if (n_from != n_to || n_from != n_labels || n_from != n_props)
        ereport(ERROR,
                (errcode(ERRCODE_ARRAY_SUBSCRIPT_ERROR),
                 errmsg("all arrays must have the same length (got %d, %d, %d, %d)",
                        n_from, n_to, n_labels, n_props)));

    if (n_from == 0)
        PG_RETURN_INT32(0);

    /* Enforce plexaridb.max_memory_mb before batch processing */
    {
        int  budget_mb = pdb_effective_memory_budget_mb();
        Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;
        if (mem_used > mem_limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("batch edge import memory usage (%zu bytes) exceeds "
                            "the memory budget (%d MB)",
                            mem_used, budget_mb),
                     errhint("Reduce batch size, or set plexaridb.max_memory_mb "
                             "(0 auto-detects with the safety factor).")));
    }

    /* Connect to SPI */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    /* nextval() cannot run in a parallel worker, so turn parallel query off
     * for this transaction. */
    pdb_disable_parallel_for_nextval();

    gid = get_current_graph_id();

    /* Process in chunks */
    for (int chunk_start = 0; chunk_start < n_from; chunk_start += BATCH_CHUNK_SIZE)
    {
        StringInfoData sql;
        int chunk_end = chunk_start + BATCH_CHUNK_SIZE;
        int ret;

        if (chunk_end > n_from)
            chunk_end = n_from;

        /* Build multi-row INSERT with sequence-generated edge IDs */
        initStringInfo(&sql);
        appendStringInfoString(&sql,
            "INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id) VALUES ");

        for (int i = chunk_start; i < chunk_end; i++)
        {
            int64   fnode, tnode;
            char   *label;
            char   *props_str;

            if (from_nulls[i] || to_nulls[i] || label_nulls[i])
                ereport(ERROR,
                        (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                         errmsg("from_node, to_node, and label cannot be NULL (index %d)", i)));

            fnode = DatumGetInt64(from_datums[i]);
            tnode = DatumGetInt64(to_datums[i]);

            if (fnode <= 0 || tnode <= 0)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("node IDs must be positive (got %ld, %ld at index %d)",
                                (long) fnode, (long) tnode, i)));

            label = TextDatumGetCString(label_datums[i]);

            if (prop_nulls[i])
                props_str = "'{}'::jsonb";
            else
            {
                Jsonb *jb = DatumGetJsonbP(prop_datums[i]);
                char  *json_cstr = JsonbToCString(NULL, &jb->root,
                                                   VARSIZE(jb));
                /* quote_literal_cstr, as for nodes, escapes correctly
                 * whatever standard_conforming_strings is set to. */
                char *quoted = quote_literal_cstr(json_cstr);
                StringInfoData escaped;
                initStringInfo(&escaped);
                appendStringInfoString(&escaped, quoted);
                appendStringInfoString(&escaped, "::jsonb");
                props_str = escaped.data;
                pfree(quoted);
                pfree(json_cstr);
            }

            if (i > chunk_start)
                appendStringInfoString(&sql, ", ");

            appendStringInfo(&sql,
                "(pdb_next_edge_id(), %ld, %ld, %s, %s, %d)",
                (long) fnode,
                (long) tnode,
                quote_literal_cstr(label),
                props_str,
                gid);

            pfree(label);
            if (!prop_nulls[i])
                pfree(props_str);
        }

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_INSERT)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("batch edge insert failed (chunk %d-%d)",
                            chunk_start, chunk_end - 1)));

        total_created += (chunk_end - chunk_start);

        CHECK_FOR_INTERRUPTS();
    }

    if (need_to_finish)
        SPI_finish();

    pfree(from_datums);
    pfree(to_datums);
    pfree(label_datums);
    pfree(prop_datums);

    PG_RETURN_INT32(total_created);
}

/*
 * pdb_import_json - Import nodes and edges from a single JSONB document.
 *
 * Expected format:
 *   {
 *     "nodes": [
 *       {"id": 1, "label": "Person", "properties": {"name": "Alice"}},
 *       ...
 *     ],
 *     "edges": [
 *       {"from": 1, "to": 2, "label": "KNOWS", "properties": {"since": 2020}},
 *       ...
 *     ]
 *   }
 *
 * Returns: JSONB summary {"nodes_created": N, "edges_created": M}
 */
Datum
pdb_import_json(PG_FUNCTION_ARGS)
{
    Jsonb          *input = PG_GETARG_JSONB_P(0);
    bool            need_to_finish = false;
    int             spi_result;
    int             gid;
    int             nodes_created = 0;
    int             edges_created = 0;
    StringInfoData  result_json;

    /* Enforce plexaridb.max_memory_mb before JSON import */
    {
        int  budget_mb = pdb_effective_memory_budget_mb();
        Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
        Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;
        if (mem_used > mem_limit)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("JSON import memory usage (%zu bytes) exceeds "
                            "the memory budget (%d MB)",
                            mem_used, budget_mb),
                     errhint("Reduce import size, or set plexaridb.max_memory_mb "
                             "(0 auto-detects with the safety factor).")));
    }

    /* Connect to SPI */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    /* nextval() cannot run in a parallel worker, so turn parallel query off
     * for this transaction. */
    pdb_disable_parallel_for_nextval();

    gid = get_current_graph_id();

    /* The document's shape, checked first: read in another shape, the
     * queries below find no elements and the import reports nothing
     * created as though that were the answer. */
    if (SPI_execute_with_args("SELECT _pdb_require_graph_data($1)", 1,
                              (Oid[]) {JSONBOID},
                              (Datum[]) {JsonbPGetDatum(input)},
                              NULL, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "pdb_import_json: the document's check did not run");
    /* A node without an id, or an edge without both ends, would be skipped
     * by the queries below; it is refused instead. */
    if (SPI_execute_with_args(
            "SELECT (SELECT count(*) FROM jsonb_array_elements(COALESCE($1->'nodes', '[]')) e "
            "         WHERE e->>'id' IS NULL), "
            "       (SELECT count(*) FROM jsonb_array_elements(COALESCE($1->'edges', '[]')) e "
            "         WHERE e->>'from' IS NULL OR e->>'to' IS NULL)",
            1, (Oid[]) {JSONBOID}, (Datum[]) {JsonbPGetDatum(input)},
            NULL, true, 0) == SPI_OK_SELECT && SPI_processed == 1)
    {
        bool  isnull;
        int64 no_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                  SPI_tuptable->tupdesc, 1, &isnull));
        int64 no_end = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                   SPI_tuptable->tupdesc, 2, &isnull));

        if (no_id > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("%lld of the nodes have no \"id\"", (long long) no_id)));
        if (no_end > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("%lld of the edges lack \"from\" or \"to\"", (long long) no_end)));
    }

    /*
     * Use SPI to extract and process nodes and edges from the JSONB input.
     * This approach leverages PostgreSQL's own JSONB processing which is
     * more robust than manual iterator walking for nested structures.
     */

    /* Import nodes */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        /* The ids that exist are updated, the rest inserted (see
         * NODE_ROWS_UPSERT); the count is both. */
        appendStringInfo(&sql,
            "WITH v AS ("
            "  SELECT (elem->>'id')::bigint AS node_id, "
            "         COALESCE(elem->>'label', 'node') AS node_type, "
            "         pdb_props_drop_nulls(COALESCE(elem->'properties', '{}')) AS properties "
            "  FROM jsonb_array_elements($1->'nodes') AS elem "
            "  WHERE elem->>'id' IS NOT NULL), "
            "upd AS ("
            "  UPDATE pdb_nodes n SET node_type = v.node_type, "
            "         properties = v.properties, "
            "         node_labels = ARRAY[v.node_type]::text[], "
            "         updated_at = NOW() "
            "  FROM v WHERE n.node_id = v.node_id RETURNING 1), "
            "ins AS ("
            "  INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "  SELECT node_id, node_type, properties, %d, ARRAY[node_type]::text[] FROM v "
            "  WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id) "
            "  RETURNING 1) "
            "SELECT (SELECT count(*) FROM upd) + (SELECT count(*) FROM ins)",
            gid);

        ret = SPI_execute_with_args(
            sql.data,
            1,
            (Oid[]) {JSONBOID},
            (Datum[]) {JsonbPGetDatum(input)},
            NULL,
            false,
            0
        );
        pfree(sql.data);

        if (ret == SPI_OK_SELECT)
            nodes_created = (int) spi_single_count();
        /* If 'nodes' key doesn't exist, jsonb_array_elements returns 0 rows - that's OK */
    }

    /* Import edges */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id) "
            "SELECT "
            "  pdb_next_edge_id(), "
            "  (elem->>'from')::bigint, "
            "  (elem->>'to')::bigint, "
            "  COALESCE(elem->>'label', elem->>'type', 'edge'), "
            "  pdb_props_drop_nulls(COALESCE(elem->'properties', '{}')), "
            "  %d "
            "FROM jsonb_array_elements($1->'edges') AS elem "
            "WHERE elem->>'from' IS NOT NULL AND elem->>'to' IS NOT NULL",
            gid);

        ret = SPI_execute_with_args(
            sql.data,
            1,
            (Oid[]) {JSONBOID},
            (Datum[]) {JsonbPGetDatum(input)},
            NULL,
            false,
            0
        );
        pfree(sql.data);

        if (ret == SPI_OK_INSERT)
            edges_created = SPI_processed;
    }

    if (need_to_finish)
        SPI_finish();

    /* Build result JSONB */
    initStringInfo(&result_json);
    appendStringInfo(&result_json,
        "{\"nodes_created\": %d, \"edges_created\": %d}",
        nodes_created, edges_created);

    PG_RETURN_DATUM(
        DirectFunctionCall1(jsonb_in,
                            CStringGetDatum(result_json.data)));
}

/*
 * pdb_multi_source_import - Import graph data from multiple sources with
 * automatic shared-node deduplication and dependency resolution.
 *
 * Solves the common pattern where multiple data sources (tables) reference
 * shared nodes. Instead of requiring each source to independently check for
 * and create shared nodes, this function:
 *   1. Collects all nodes from all sources
 *   2. Deduplicates by node_id (last-write-wins for properties)
 *   3. Upserts all unique nodes in one batch
 *   4. Auto-creates placeholder nodes for any IDs referenced by edges but
 *      not present in any source's node list
 *   5. Inserts all edges from all sources
 *
 * Input format (JSONB):
 *   {
 *     "sources": [
 *       {
 *         "name": "employees",
 *         "nodes": [{"id": 1, "label": "Person", "properties": {...}}, ...],
 *         "edges": [{"from": 1, "to": 2, "label": "KNOWS", "properties": {...}}, ...]
 *       },
 *       {
 *         "name": "departments",
 *         "nodes": [{"id": 2, "label": "Person", "properties": {...}}, ...],
 *         "edges": [...]
 *       }
 *     ],
 *     "auto_create_nodes": true  -- (default true) auto-create missing referenced nodes
 *   }
 *
 * Returns: JSONB summary
 *   {
 *     "nodes_merged": N,
 *     "nodes_auto_created": M,
 *     "edges_created": E,
 *     "sources_processed": S
 *   }
 */
Datum
pdb_multi_source_import(PG_FUNCTION_ARGS)
{
    Jsonb          *input = PG_GETARG_JSONB_P(0);
    bool            need_to_finish = false;
    int             spi_result;
    int             gid;
    int             nodes_merged = 0;
    int             nodes_auto_created = 0;
    int             edges_created = 0;
    int             sources_processed = 0;
    StringInfoData  result_json;

    /* Connect to SPI */
    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT)
        need_to_finish = true;
    else if (spi_result != SPI_ERROR_CONNECT)
        elog(ERROR, "SPI_connect failed with code %d", spi_result);

    /* nextval() cannot run in a parallel worker, so turn parallel query off
     * for this transaction. */
    pdb_disable_parallel_for_nextval();

    gid = get_current_graph_id();

    /* The sources' shape, checked first, for the same reason as in
     * pdb_import_json. */
    if (SPI_execute_with_args("SELECT _pdb_require_multi_source($1)", 1,
                              (Oid[]) {JSONBOID},
                              (Datum[]) {JsonbPGetDatum(input)},
                              NULL, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "pdb_multi_source_import: the sources' check did not run");

    /*
     * Step 1: Load all source data into a temp table for deduplication.
     * Using SQL-level processing via jsonb_array_elements is more efficient
     * than C-level JSONB iteration for deeply nested structures.
     */

    /* Create temp tables for staging */
    SPI_execute(
        "CREATE TEMP TABLE IF NOT EXISTS _pdb_import_nodes ("
        "  node_id BIGINT, label TEXT, props JSONB, source_ord INT"
        ") ON COMMIT DROP",
        false, 0);

    SPI_execute(
        "CREATE TEMP TABLE IF NOT EXISTS _pdb_import_edges ("
        "  from_node BIGINT, to_node BIGINT, label TEXT, props JSONB"
        ") ON COMMIT DROP",
        false, 0);

    /* Truncate in case of reuse within same transaction */
    SPI_execute("TRUNCATE _pdb_import_nodes, _pdb_import_edges", false, 0);

    /*
     * Step 2: Extract nodes and edges from all sources into temp tables.
     * Later sources overwrite earlier ones for shared node_ids (last-write-wins).
     */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO _pdb_import_nodes (node_id, label, props, source_ord) "
            "SELECT "
            "  (n->>'id')::bigint, "
            "  COALESCE(n->>'label', 'node'), "
            "  pdb_props_drop_nulls(COALESCE(n->'properties', '{}')), "
            "  src_ord "
            "FROM jsonb_array_elements($1->'sources') WITH ORDINALITY AS s(src, src_ord), "
            "     jsonb_array_elements(src->'nodes') AS n "
            "WHERE n->>'id' IS NOT NULL");

        ret = SPI_execute_with_args(sql.data, 1,
            (Oid[]) {JSONBOID},
            (Datum[]) {JsonbPGetDatum(input)},
            NULL, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_INSERT)
            elog(ERROR, "failed to stage nodes from sources");
    }

    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO _pdb_import_edges (from_node, to_node, label, props) "
            "SELECT "
            "  (e->>'from')::bigint, "
            "  (e->>'to')::bigint, "
            "  COALESCE(e->>'label', e->>'type', 'edge'), "
            "  pdb_props_drop_nulls(COALESCE(e->'properties', '{}')) "
            "FROM jsonb_array_elements($1->'sources') AS s(src), "
            "     jsonb_array_elements(src->'edges') AS e "
            "WHERE e->>'from' IS NOT NULL AND e->>'to' IS NOT NULL");

        ret = SPI_execute_with_args(sql.data, 1,
            (Oid[]) {JSONBOID},
            (Datum[]) {JsonbPGetDatum(input)},
            NULL, false, 0);
        pfree(sql.data);

        if (ret != SPI_OK_INSERT)
            elog(ERROR, "failed to stage edges from sources");
    }

    /* Count sources processed */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT count(*) FROM jsonb_array_elements($1->'sources')");

        ret = SPI_execute_with_args(sql.data, 1,
            (Oid[]) {JSONBOID},
            (Datum[]) {JsonbPGetDatum(input)},
            NULL, true, 0);
        pfree(sql.data);

        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            bool isnull;
            Datum d = SPI_getbinval(SPI_tuptable->vals[0],
                                     SPI_tuptable->tupdesc, 1, &isnull);
            if (!isnull)
                sources_processed = DatumGetInt64(d);
        }
    }

    /*
     * Step 3: Deduplicate and upsert all nodes.
     * DISTINCT ON (node_id) ORDER BY source_ord DESC = last-write-wins.
     * The ids that exist are updated, the rest inserted (see
     * NODE_ROWS_UPSERT); the count is both.
     */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "WITH v AS ("
            "  SELECT DISTINCT ON (node_id) node_id, label, props "
            "  FROM _pdb_import_nodes ORDER BY node_id, source_ord DESC), "
            "upd AS ("
            "  UPDATE pdb_nodes n SET node_type = v.label, properties = v.props, "
            "         node_labels = ARRAY[v.label]::text[], updated_at = NOW() "
            "  FROM v WHERE n.node_id = v.node_id RETURNING 1), "
            "ins AS ("
            "  INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "  SELECT node_id, label, props, %d, ARRAY[label]::text[] FROM v "
            "  WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id) "
            "  RETURNING 1) "
            "SELECT (SELECT count(*) FROM upd) + (SELECT count(*) FROM ins)",
            gid);

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret == SPI_OK_SELECT)
            nodes_merged = (int) spi_single_count();
    }

    /*
     * Step 4: Auto-create placeholder nodes for edge references not in any source.
     * This solves the shared-node dependency problem: edges can reference nodes
     * that haven't been explicitly provided in any source's nodes array.
     */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) "
            "SELECT DISTINCT ref_id, 'node', '{}'::jsonb, %d, ARRAY['node']::text[] "
            "FROM ("
            "  SELECT from_node AS ref_id FROM _pdb_import_edges "
            "  UNION "
            "  SELECT to_node FROM _pdb_import_edges"
            ") refs "
            "WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = refs.ref_id)",
            gid);

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret == SPI_OK_INSERT)
            nodes_auto_created = SPI_processed;
    }

    /*
     * Step 5: Insert all edges.
     */
    {
        StringInfoData sql;
        int ret;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id) "
            "SELECT pdb_next_edge_id(), from_node, to_node, label, props, %d "
            "FROM _pdb_import_edges",
            gid);

        ret = SPI_execute(sql.data, false, 0);
        pfree(sql.data);

        if (ret == SPI_OK_INSERT)
            edges_created = SPI_processed;
    }

    /* Cleanup temp tables */
    SPI_execute("DROP TABLE IF EXISTS _pdb_import_nodes, _pdb_import_edges", false, 0);

    if (need_to_finish)
        SPI_finish();

    /* Build result JSONB */
    initStringInfo(&result_json);
    appendStringInfo(&result_json,
        "{\"nodes_merged\": %d, \"nodes_auto_created\": %d, "
        "\"edges_created\": %d, \"sources_processed\": %d}",
        nodes_merged, nodes_auto_created,
        edges_created, sources_processed);

    PG_RETURN_DATUM(
        DirectFunctionCall1(jsonb_in,
                            CStringGetDatum(result_json.data)));
}
