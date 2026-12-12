/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * The ACL helpers: the engine's scope, asked from SQL
 * =========================================
 * Each helper answers what a Cypher statement run now would see.  The
 * scope is read and rendered in one place, cypher_exec.c
 * (cypher_session_scope_clause, plexaridb.h): membership in the current
 * graph, plexaridb.tenant_id, allowed_labels, allowed_edge_types and the
 * node and edge predicates, an edge visible only with both its endpoints.
 * Called from a Cypher statement, the statement's scope applies, its USE
 * graph included.  No helper here reads a scoping setting itself, and none
 * takes a predicate as an argument.
 *
 *   pdb_acl_check(entity_id, entity_type)    the row exists and is visible
 *   pdb_acl_validate_path(path_json)         each element of a path, checked
 *   pdb_acl_accessible_nodes(source, depth)  the visible nodes reachable from
 *                                            a visible source over visible
 *                                            relationships
 *   pdb_acl_traversal_info()                 what the scope filters, and the
 *                                            parsed traversal mode
 *
 * plexaridb.acl_traversal_mode decides what a Cypher variable-length walk
 * does about the rows a predicate hides from it: filter excludes them,
 * block also counts them in a NOTICE, error refuses the walk (the audit at
 * the walk's entry, var_expand_acl_audit in cypher_exec_traverse.c).  These helpers
 * answer the same under every mode: a hidden row is false, blocked, or not
 * traversed.  What a helper cannot answer whole -- an unknown graph, a
 * malformed path element, a reachable set over the visited limit -- raises
 * rather than answering part of it.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "utils/array.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "plexaridb.h"
#include <string.h>
#include <limits.h>

/* plexaridb.cypher_max_visited_nodes: the most nodes one Cypher walk may
 * visit, the same bound applied here (0 means no bound). */
extern int plexaridb_cypher_max_visited_nodes;

PG_FUNCTION_INFO_V1(pdb_acl_check);
PG_FUNCTION_INFO_V1(pdb_acl_validate_path);
PG_FUNCTION_INFO_V1(pdb_acl_accessible_nodes);
PG_FUNCTION_INFO_V1(pdb_acl_traversal_info);

#define ACL_MAX_DEPTH 10

/*
 * A prepared probe "is the row with this id visible": the row read whole
 * under the alias the session's scope is rendered for.  Caller holds SPI;
 * the plan lives until SPI_finish.
 */
static SPIPlanPtr
acl_probe_plan(bool is_node)
{
    char       *clause;
    char       *sql;
    SPIPlanPtr  plan;

    if (is_node)
    {
        clause = cypher_session_scope_clause("n", PDB_SCOPE_NODE);
        sql = psprintf("SELECT 1 FROM pdb_nodes n WHERE n.node_id = $1%s", clause);
    }
    else
    {
        clause = cypher_session_scope_clause("e", PDB_SCOPE_EDGE);
        sql = psprintf("SELECT 1 FROM pdb_edges e WHERE e.edge_id = $1%s", clause);
    }
    plan = SPI_prepare(sql, 1, (Oid[]) {INT8OID});
    if (plan == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("ACL probe could not be prepared: %s",
                        SPI_result_code_string(SPI_result))));
    pfree(sql);
    pfree(clause);
    return plan;
}

static bool
acl_probe(SPIPlanPtr plan, int64 id)
{
    Datum       arg = Int64GetDatum(id);
    int         ret = SPI_execute_plan(plan, &arg, NULL, true, 1);
    bool        found;

    if (ret != SPI_OK_SELECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("ACL probe failed: %s", SPI_result_code_string(ret))));
    found = SPI_processed > 0;
    SPI_freetuptable(SPI_tuptable);
    return found;
}

/* "node" -> 1, "edge" -> 0, anything else -> -1. */
static int
acl_kind(const char *s, int len)
{
    if (len == 4 && strncmp(s, "node", 4) == 0)
        return 1;
    if (len == 4 && strncmp(s, "edge", 4) == 0)
        return 0;
    return -1;
}

/*
 * pdb_acl_check(entity_id bigint, entity_type text) -> boolean
 *
 * True when the node or edge exists in the current graph and the session's
 * scope shows it; false when it is hidden or there is no such row.
 */
Datum
pdb_acl_check(PG_FUNCTION_ARGS)
{
    int64       entity_id;
    text       *entity_type;
    int         kind;
    bool        visible;

    /* NULL in, NULL out, whatever the declaration says. */
    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        PG_RETURN_NULL();
    entity_id = PG_GETARG_INT64(0);
    entity_type = PG_GETARG_TEXT_PP(1);
    kind = acl_kind(VARDATA_ANY(entity_type), VARSIZE_ANY_EXHDR(entity_type));
    if (kind < 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("entity_type must be 'node' or 'edge'")));

    if (SPI_connect() != SPI_OK_CONNECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("pdb_acl_check: SPI_connect failed")));
    visible = acl_probe(acl_probe_plan(kind == 1), entity_id);
    SPI_finish();
    PG_RETURN_BOOL(visible);
}

static void
acl_bad_element(int index, const char *why)
{
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("pdb_acl_validate_path: element [%d] %s", index, why),
             errdetail("Each element is an object {\"id\": <integer>, "
                       "\"type\": \"node\" or \"edge\"}.")));
}

/*
 * pdb_acl_validate_path(path_json jsonb) -> jsonb
 *
 * Checks each element of a path, a JSONB array of {"id": N, "type":
 * "node"|"edge"} objects (other keys are ignored), as pdb_acl_check does.
 * Returns {"valid", "blocked_count", "total_count", "blocked_entities"}: a
 * hidden or missing row is blocked.  An element that is not such an object
 * raises rather than being skipped, so a path is never reported valid on
 * elements it was not checked on.
 *
 * The path is read whole before SPI connects and the answer built after it
 * finishes, so nothing this function keeps lives in SPI's memory, which
 * SPI_finish frees.
 */
Datum
pdb_acl_validate_path(PG_FUNCTION_ARGS)
{
    Jsonb      *path_jb;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    int         n;
    int         total = 0;
    int64      *ids;
    int        *kinds;
    bool       *visible;
    SPIPlanPtr  plans[2] = {NULL, NULL};
    int         blocked_count = 0;
    int         i;
    StringInfoData out;
    Datum       result_datum;

    if (PG_ARGISNULL(0))
        PG_RETURN_NULL();
    path_jb = PG_GETARG_JSONB_P(0);

    if (!JB_ROOT_IS_ARRAY(path_jb) || JB_ROOT_IS_SCALAR(path_jb))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("pdb_acl_validate_path expects a JSONB array")));

    /* Read every element first: an id and a kind, or raise. */
    n = JB_ROOT_COUNT(path_jb);
    ids = palloc_extended(sizeof(int64) * Max(n, 1), MCXT_ALLOC_HUGE);
    kinds = palloc_extended(sizeof(int) * Max(n, 1), MCXT_ALLOC_HUGE);
    visible = palloc_extended(sizeof(bool) * Max(n, 1), MCXT_ALLOC_HUGE);
    it = JsonbIteratorInit(&path_jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        JsonbValue *idv = NULL;
        JsonbValue *typev = NULL;
        int         kind = -1;

        if (tok != WJB_ELEM)
            continue;           /* skip the array's own begin and end tokens */
        if (total >= n)
            elog(ERROR, "pdb_acl_validate_path: more elements than the array holds");

        if (v.type != jbvBinary || !JsonContainerIsObject(v.val.binary.data))
            acl_bad_element(total, "is not an object");
        else
        {
            idv = getKeyJsonValueFromContainer(v.val.binary.data, "id", 2, NULL);
            typev = getKeyJsonValueFromContainer(v.val.binary.data, "type", 4, NULL);
        }
        if (idv == NULL || idv->type != jbvNumeric)
            acl_bad_element(total, "has no numeric \"id\"");
        else
        {
            Datum       num = NumericGetDatum(idv->val.numeric);

            ids[total] = DatumGetInt64(DirectFunctionCall1(numeric_int8, num));
            if (!DatumGetBool(DirectFunctionCall2(numeric_eq, num,
                                                  NumericGetDatum(int64_to_numeric(ids[total])))))
                acl_bad_element(total, "has an \"id\" that is not an integer");
        }
        if (typev != NULL && typev->type == jbvString)
            kind = acl_kind(typev->val.string.val, typev->val.string.len);
        if (kind < 0)
            acl_bad_element(total, "has no \"type\" of \"node\" or \"edge\"");
        kinds[total] = kind;
        total++;
    }

    /* Probe each: a plan per kind, prepared on first use. */
    if (total > 0)
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("pdb_acl_validate_path: SPI_connect failed")));
        for (i = 0; i < total; i++)
        {
            if (plans[kinds[i]] == NULL)
                plans[kinds[i]] = acl_probe_plan(kinds[i] == 1);
            visible[i] = acl_probe(plans[kinds[i]], ids[i]);
        }
        SPI_finish();
    }

    initStringInfo(&out);
    for (i = 0; i < total; i++)
        if (!visible[i])
            blocked_count++;
    appendStringInfo(&out, "{\"valid\": %s, \"blocked_count\": %d, \"total_count\": %d, "
                     "\"blocked_entities\": [",
                     blocked_count == 0 ? "true" : "false", blocked_count, total);
    blocked_count = 0;
    for (i = 0; i < total; i++)
    {
        if (visible[i])
            continue;
        appendStringInfo(&out, "%s{\"id\":" INT64_FORMAT ",\"type\":\"%s\"}",
                         blocked_count++ > 0 ? "," : "", ids[i],
                         kinds[i] == 1 ? "node" : "edge");
    }
    appendStringInfoString(&out, "]}");
    result_datum = DirectFunctionCall1(jsonb_in, CStringGetDatum(out.data));
    pfree(out.data);
    pfree(ids);
    pfree(kinds);
    pfree(visible);
    PG_RETURN_DATUM(result_datum);
}

/* A growable list of ids. */
typedef struct AclIds
{
    int64      *ids;
    int         count;
    int         cap;
} AclIds;

static void
acl_ids_push(AclIds *l, int64 id)
{
    if (l->count >= l->cap)
    {
        if (l->cap > INT_MAX / 2)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("pdb_acl_accessible_nodes: too many nodes")));
        l->cap = l->cap > 0 ? l->cap * 2 : 64;
        l->ids = l->ids ? repalloc_huge(l->ids, sizeof(int64) * l->cap)
            : palloc_extended(sizeof(int64) * l->cap, MCXT_ALLOC_HUGE);
    }
    l->ids[l->count++] = id;
}

/* Run `sql` with the ids of `in` as its int8[] $1, and append the first
 * column of every row it returns to `out`. */
static void
acl_ids_query(const char *sql, const AclIds *in, AclIds *out)
{
    Datum      *elems = palloc_extended(sizeof(Datum) * Max(in->count, 1), MCXT_ALLOC_HUGE);
    ArrayType  *arr;
    int         ret;
    uint64      i;

    for (i = 0; i < (uint64) in->count; i++)
        elems[i] = Int64GetDatum(in->ids[i]);
    arr = construct_array(elems, in->count, INT8OID, sizeof(int64),
                          FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
    ret = SPI_execute_with_args(sql, 1, (Oid[]) {INT8ARRAYOID},
                                (Datum[]) {PointerGetDatum(arr)}, NULL, true, 0);
    if (ret != SPI_OK_SELECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("pdb_acl_accessible_nodes: expansion failed: %s",
                        SPI_result_code_string(ret))));
    out->count = 0;
    for (i = 0; i < SPI_processed; i++)
    {
        bool        isnull;
        Datum       d = SPI_getbinval(SPI_tuptable->vals[i],
                                      SPI_tuptable->tupdesc, 1, &isnull);

        if (!isnull)
            acl_ids_push(out, DatumGetInt64(d));
    }
    SPI_freetuptable(SPI_tuptable);
    pfree(elems);
    pfree(arr);
}

/*
 * pdb_acl_accessible_nodes(source_id bigint, max_depth int default 3)
 *     -> setof bigint
 *
 * The source, when the session's scope shows it, and every visible node
 * reachable from it within max_depth (1 to 10) hops over visible
 * relationships, in either direction.  A hidden node is not traversed
 * through.  A hidden or missing source answers no rows.  A reachable set
 * larger than plexaridb.cypher_max_visited_nodes raises: the answer would
 * be incomplete.
 */
Datum
pdb_acl_accessible_nodes(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    /* A NULL argument: no rows, whatever the declaration says. */
    if (SRF_IS_FIRSTCALL() &&
        (PG_ARGISNULL(0) || (PG_NARGS() > 1 && PG_ARGISNULL(1))))
    {
        funcctx = SRF_FIRSTCALL_INIT();
        SRF_RETURN_DONE(funcctx);
    }

    if (SRF_IS_FIRSTCALL())
    {
        int64       source_id = PG_GETARG_INT64(0);
        int         max_depth = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 3;
        int         max_visited = plexaridb_cypher_max_visited_nodes;
        AclIds     *result;
        AclIds      frontier = {0};
        AclIds      reached = {0};
        AclIds      fresh = {0};
        AclIds      admitted = {0};
        HTAB       *seen;
        HASHCTL     hctl;
        char       *node_clause;
        char       *edge_clause;
        char       *expand_sql;
        char       *admit_sql;
        int         depth;
        int         i;
        bool        found;

        if (max_depth < 1 || max_depth > ACL_MAX_DEPTH)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("pdb_acl_accessible_nodes: max_depth must be between 1 and %d, got %d",
                            ACL_MAX_DEPTH, max_depth)));

        funcctx = SRF_FIRSTCALL_INIT();
        result = MemoryContextAllocZero(funcctx->multi_call_memory_ctx,
                                        sizeof(AclIds));
        funcctx->user_fctx = result;

        if (SPI_connect() != SPI_OK_CONNECT)
            ereport(ERROR,
                    (errcode(ERRCODE_INTERNAL_ERROR),
                     errmsg("pdb_acl_accessible_nodes: SPI_connect failed")));

        node_clause = cypher_session_scope_clause("n", PDB_SCOPE_NODE);
        edge_clause = cypher_session_scope_clause("e", PDB_SCOPE_EDGE);
        admit_sql = psprintf("SELECT n.node_id FROM pdb_nodes n "
                             "WHERE n.node_id = ANY($1)%s", node_clause);
        expand_sql = psprintf("SELECT DISTINCT CASE WHEN e.from_node = ANY($1) "
                              "THEN e.to_node ELSE e.from_node END "
                              "FROM pdb_edges e "
                              "WHERE (e.from_node = ANY($1) OR e.to_node = ANY($1))%s",
                              edge_clause);

        memset(&hctl, 0, sizeof(hctl));
        hctl.keysize = sizeof(int64);
        hctl.entrysize = sizeof(int64);
        hctl.hcxt = CurrentMemoryContext;
        seen = hash_create("pdb_acl_accessible_nodes", 256, &hctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        /* The source: visible, or no rows. */
        acl_ids_push(&frontier, source_id);
        acl_ids_query(admit_sql, &frontier, &admitted);
        if (admitted.count == 0)
            frontier.count = 0;
        else
        {
            MemoryContext old = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            acl_ids_push(result, source_id);
            MemoryContextSwitchTo(old);
            hash_search(seen, &source_id, HASH_ENTER, NULL);
        }

        for (depth = 0; depth < max_depth && frontier.count > 0; depth++)
        {
            CHECK_FOR_INTERRUPTS();

            /* The far ends of the visible relationships at the frontier
             * (the edge scope admits a relationship only with both its
             * endpoints visible), not seen yet. */
            acl_ids_query(expand_sql, &frontier, &reached);
            fresh.count = 0;
            for (i = 0; i < reached.count; i++)
            {
                hash_search(seen, &reached.ids[i], HASH_FIND, &found);
                if (!found)
                    acl_ids_push(&fresh, reached.ids[i]);
            }
            if (fresh.count == 0)
                break;

            /* Keep each new id only when it is a node of the current graph that
             * the scope shows. */
            acl_ids_query(admit_sql, &fresh, &admitted);
            frontier.count = 0;
            for (i = 0; i < admitted.count; i++)
            {
                int64       nid = admitted.ids[i];
                MemoryContext old;

                hash_search(seen, &nid, HASH_ENTER, &found);
                if (found)
                    continue;
                if (max_visited > 0 && result->count >= max_visited)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("pdb_acl_accessible_nodes reached plexaridb.cypher_max_visited_nodes (%d)",
                                    max_visited),
                             errhint("Raise the setting or lower max_depth; "
                                     "the reachable set would be incomplete.")));
                old = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
                acl_ids_push(result, nid);
                MemoryContextSwitchTo(old);
                acl_ids_push(&frontier, nid);
            }
        }

        SPI_finish();
        funcctx->max_calls = result->count;
    }

    funcctx = SRF_PERCALL_SETUP();
    if (funcctx->call_cntr < funcctx->max_calls)
    {
        AclIds     *result = (AclIds *) funcctx->user_fctx;

        /* Read the id before SRF_RETURN_NEXT, which advances call_cntr. */
        Datum       val = Int64GetDatum(result->ids[funcctx->call_cntr]);

        SRF_RETURN_NEXT(funcctx, val);
    }
    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_acl_traversal_info() -> jsonb
 *
 * What the session's scope filters, read as a statement reads it:
 *   mode                acl_traversal_mode, parsed (an unknown mode raises)
 *   has_acl             a row can be hidden: any filter below
 *   tenant              plexaridb.tenant_id
 *   node_predicate      the tenant's or acl_node_predicate
 *   edge_predicate      acl_edge_predicate
 *   allowed_labels      the label list
 *   allowed_edge_types  the relationship-type list
 */
Datum
pdb_acl_traversal_info(PG_FUNCTION_ARGS)
{
    PdbSessionScopeInfo info;
    char       *result;
    Datum       result_datum;

    if (SPI_connect() != SPI_OK_CONNECT)
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("pdb_acl_traversal_info: SPI_connect failed")));
    cypher_session_scope_info(&info);
    SPI_finish();

    result = psprintf("{\"mode\": \"%s\", \"has_acl\": %s, \"tenant\": %s, "
                      "\"node_predicate\": %s, \"edge_predicate\": %s, "
                      "\"allowed_labels\": %s, \"allowed_edge_types\": %s}",
                      info.mode,
                      info.active ? "true" : "false",
                      info.tenant ? "true" : "false",
                      info.node_predicate ? "true" : "false",
                      info.edge_predicate ? "true" : "false",
                      info.labels ? "true" : "false",
                      info.edge_types ? "true" : "false");
    result_datum = DirectFunctionCall1(jsonb_in, CStringGetDatum(result));
    pfree(result);
    PG_RETURN_DATUM(result_datum);
}
