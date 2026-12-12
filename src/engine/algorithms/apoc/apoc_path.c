/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * apoc_path.c - APOC path expansion functions (C implementations)
 *
 * Implements:
 * - apoc.path.expand: BFS with relationship/label filters
 * - apoc.path.expandConfig: Config-driven expansion
 * - apoc.path.subgraphNodes: Return all reachable nodes
 */

#include "postgres.h"
#include "funcapi.h"
#include "fmgr.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/fmgrprotos.h"
#include "miscadmin.h"
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include <limits.h>
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(apoc_path_expand);
PG_FUNCTION_INFO_V1(apoc_path_expandconfig);
PG_FUNCTION_INFO_V1(apoc_path_subgraphnodes);

/* BFS result entry */
typedef struct PathResult {
    int64   node_id;
    char   *path_json;  /* JSON array of node IDs representing the path */
} PathResult;

/* BFS state for SRF */
typedef struct PathState {
    PathResult *results;
    int         count;
    int         current;
} PathState;

/* Parsed label filter */
#define MAX_LABEL_FILTERS 32

typedef struct LabelFilter {
    char   *whitelist[MAX_LABEL_FILTERS];   /* +Label: only traverse these */
    int     wl_count;
    char   *blacklist[MAX_LABEL_FILTERS];   /* -Label: never traverse these */
    int     bl_count;
    char   *termination[MAX_LABEL_FILTERS]; /* /Label: include but don't expand */
    int     tm_count;
    char   *endnode[MAX_LABEL_FILTERS];     /* >Label: only include in results */
    int     en_count;
} LabelFilter;

/*
 * Parse label filter string like "+Person|-Company|/Terminal|>EndNode"
 * Multiple labels separated by |
 */
static void
parse_label_filter(const char *filter_str, LabelFilter *lf)
{
    char *buf, *token, *saveptr;

    memset(lf, 0, sizeof(LabelFilter));

    if (!filter_str || filter_str[0] == '\0')
        return;

    buf = pstrdup(filter_str);

    for (token = strtok_r(buf, "|", &saveptr);
         token != NULL;
         token = strtok_r(NULL, "|", &saveptr))
    {
        CHECK_FOR_INTERRUPTS();
        /* Trim whitespace */
        while (*token == ' ') token++;

        if (token[0] == '+' && lf->wl_count < MAX_LABEL_FILTERS)
            lf->whitelist[lf->wl_count++] = pstrdup(token + 1);
        else if (token[0] == '-' && lf->bl_count < MAX_LABEL_FILTERS)
            lf->blacklist[lf->bl_count++] = pstrdup(token + 1);
        else if (token[0] == '/' && lf->tm_count < MAX_LABEL_FILTERS)
            lf->termination[lf->tm_count++] = pstrdup(token + 1);
        else if (token[0] == '>' && lf->en_count < MAX_LABEL_FILTERS)
            lf->endnode[lf->en_count++] = pstrdup(token + 1);
        else if (token[0] != '\0' && lf->wl_count < MAX_LABEL_FILTERS) {
            /* No prefix = whitelist (same as +) */
            lf->whitelist[lf->wl_count++] = pstrdup(token);
        }
    }

    pfree(buf);
}

/*
 * Check if a node_type matches any label in a list.
 * node_type is the primary type string from pdb_nodes.
 */
static bool
label_matches_list(const char *node_type, char **labels, int count)
{
    int i;
    for (i = 0; i < count; i++) {
        if (strcmp(node_type, labels[i]) == 0)
            return true;
    }
    return false;
}

/*
 * Check if a node passes the label filter for BFS traversal (frontier expansion).
 * Returns true if the node should be added to the frontier.
 */
static bool
label_filter_allows_traverse(const char *node_type, LabelFilter *lf)
{
    /* Blacklist: never traverse */
    if (lf->bl_count > 0 && label_matches_list(node_type, lf->blacklist, lf->bl_count))
        return false;

    /* Whitelist: only traverse matching labels (termination and endnode also allowed to reach) */
    if (lf->wl_count > 0) {
        if (label_matches_list(node_type, lf->whitelist, lf->wl_count))
            return true;
        if (lf->tm_count > 0 && label_matches_list(node_type, lf->termination, lf->tm_count))
            return true;
        if (lf->en_count > 0 && label_matches_list(node_type, lf->endnode, lf->en_count))
            return true;
        return false;
    }

    return true;
}

/*
 * Check if a node passes the label filter for result inclusion.
 * Termination nodes ARE included in results. Endnode filter restricts results.
 */
static bool
label_filter_allows_result(const char *node_type, LabelFilter *lf)
{
    /* Endnode filter: only these labels appear in results */
    if (lf->en_count > 0)
        return label_matches_list(node_type, lf->endnode, lf->en_count);

    /* Blacklist nodes never in results */
    if (lf->bl_count > 0 && label_matches_list(node_type, lf->blacklist, lf->bl_count))
        return false;

    return true;
}

/*
 * Check if a node is a termination node (include but don't expand further).
 */
static bool
label_filter_is_termination(const char *node_type, LabelFilter *lf)
{
    return lf->tm_count > 0 && label_matches_list(node_type, lf->termination, lf->tm_count);
}

#define MAX_REL_FILTERS 16

typedef enum RelDir { REL_DIR_BOTH, REL_DIR_OUT, REL_DIR_IN } RelDir;

typedef struct RelFilter {
    char   *types[MAX_REL_FILTERS];  /* "" matches any type */
    RelDir  dirs[MAX_REL_FILTERS];
    int     count;
} RelFilter;

/*
 * Parse "KNOWS|FOLLOWS|>LIKES|<HATES" into (type, direction) pairs.
 * '>' = traverse outgoing only, '<' = incoming only, bare = both.
 */
static void
parse_rel_filter(const char *rel_filter, RelFilter *rf)
{
    char *buf;
    char *token;
    char *saveptr;

    rf->count = 0;
    if (!rel_filter || rel_filter[0] == '\0')
        return;

    buf = pstrdup(rel_filter);
    for (token = strtok_r(buf, "|", &saveptr);
         token != NULL && rf->count < MAX_REL_FILTERS;
         token = strtok_r(NULL, "|", &saveptr))
    {
        RelDir dir = REL_DIR_BOTH;
        if (token[0] == '>') { dir = REL_DIR_OUT; token++; }
        else if (token[0] == '<') { dir = REL_DIR_IN; token++; }
        rf->types[rf->count] = pstrdup(token);
        rf->dirs[rf->count] = dir;
        rf->count++;
    }
    pfree(buf);
}

/*
 * Does any filter token allow stepping across an edge of edge_type in
 * the given traversal direction (outgoing = frontier is the edge's
 * from_node)?  Empty rel filter allows everything.
 */
static bool
rel_filter_allows_step(const RelFilter *rf, const char *edge_type,
                       bool outgoing)
{
    int i;

    if (rf->count == 0)
        return true;
    for (i = 0; i < rf->count; i++)
    {
        if (rf->types[i][0] != '\0' &&
            strcmp(rf->types[i], edge_type) != 0)
            continue;
        if (rf->dirs[i] == REL_DIR_BOTH ||
            (outgoing && rf->dirs[i] == REL_DIR_OUT) ||
            (!outgoing && rf->dirs[i] == REL_DIR_IN))
            return true;
    }
    return false;
}

/*
 * Parse a relationship filter string like "KNOWS|FOLLOWS|>LIKES|<HATES"
 * into a SQL WHERE clause fragment.
 * - No prefix: both directions
 * - '>': outgoing only (source matches)
 * - '<': incoming only (target matches)
 */
static void
build_rel_filter(StringInfoData *where, const char *rel_filter)
{
    char *buf;
    char *token;
    char *saveptr;
    bool first = true;

    if (!rel_filter || rel_filter[0] == '\0')
        return;

    buf = pstrdup(rel_filter);

    appendStringInfoString(where, " AND (");

    for (token = strtok_r(buf, "|", &saveptr);
         token != NULL;
         token = strtok_r(NULL, "|", &saveptr))
    {
        if (!first)
            appendStringInfoString(where, " OR ");
        first = false;

        /* Quote the edge-type token via quote_literal_cstr so a token
         * like  X' OR 1=1 --  can't break out of the literal and inject
         * SQL into the WHERE clause. */
        {
            const char *tt = (token[0] == '>' || token[0] == '<') ? token + 1 : token;
            if (tt[0] == '\0')
                appendStringInfoString(where, "true");  /* ">": any type */
            else
            {
                char *q = quote_literal_cstr(tt);
                appendStringInfo(where, "e.edge_type = %s", q);
                pfree(q);
            }
        }
    }

    appendStringInfoChar(where, ')');
    pfree(buf);
}

/*
 * Execute BFS from start_node with filters, up to max_depth.
 * Returns results allocated in the given memory context.
 */
static void
do_bfs(int64 start_node, const char *rel_filter, const char *label_filter,
       int min_depth, int max_depth, PathResult **out_results, int *out_count,
       MemoryContext result_ctx)
{
    /* Simple BFS using SPI queries */
    int64 *queue;
    int64 *next_queue;
    int    q_size, nq_size;
    int    q_cap, nq_cap;
    int    vis_cap = 1024;
    int64 *vis_ids;
    int    vis_count = 0;
    int    depth;
    PathResult *results = NULL;
    int    res_count = 0;
    int    res_cap = 64;
    StringInfoData query;
    LabelFilter lf;
    bool   has_label_filter;
    int    gid = get_current_graph_id();

    RelFilter rf;

    /* Parse relationship filter into (type, direction) pairs; the SQL
     * below narrows by type only, direction is enforced per step. */
    parse_rel_filter(rel_filter, &rf);

    /* Parse label filter */
    parse_label_filter(label_filter, &lf);
    has_label_filter = (lf.wl_count > 0 || lf.bl_count > 0 ||
                        lf.tm_count > 0 || lf.en_count > 0);

    /* Allocate in caller's context; copied to result_ctx later */
    q_cap = 64;
    nq_cap = 64;
    queue = palloc_extended(sizeof(int64) * q_cap, MCXT_ALLOC_HUGE);
    next_queue = palloc_extended(sizeof(int64) * nq_cap, MCXT_ALLOC_HUGE);
    vis_ids = palloc_extended(sizeof(int64) * vis_cap, MCXT_ALLOC_HUGE);
    results = palloc_extended(sizeof(PathResult) * res_cap, MCXT_ALLOC_HUGE);

    /* Seed */
    queue[0] = start_node;
    q_size = 1;
    vis_ids[vis_count++] = start_node;

    initStringInfo(&query);

    for (depth = 1; depth <= max_depth && q_size > 0; depth++) {
        int i, j;
        nq_size = 0;

        CHECK_FOR_INTERRUPTS();

        /* Build query for all frontier nodes */
        resetStringInfo(&query);
        if (has_label_filter) {
            /* JOIN pdb_nodes to get node_type for label filtering */
            appendStringInfoString(&query,
                "SELECT e.to_node, e.from_node, "
                "nt.node_type AS to_type, nf.node_type AS from_type, "
                "e.edge_type "
                "FROM pdb_edges e ");
            pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            appendStringInfoString(&query,
                "JOIN pdb_nodes nt ON nt.node_id = e.to_node ");
            pdb_scope_join(&query, "nt", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&query,
                "JOIN pdb_nodes nf ON nf.node_id = e.from_node ");
            pdb_scope_join(&query, "nf", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&query,
                "WHERE (");
        } else {
            appendStringInfoString(&query,
                "SELECT e.to_node, e.from_node, e.edge_type FROM pdb_edges e ");
            pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            appendStringInfoString(&query,
                "WHERE (");
        }

        for (i = 0; i < q_size; i++) {
            if (i > 0)
                appendStringInfoString(&query, " OR ");
            appendStringInfo(&query, "e.from_node = %ld OR e.to_node = %ld",
                             (long)queue[i], (long)queue[i]);
        }
        appendStringInfoChar(&query, ')');

        /* Add relationship filter */
        if (rel_filter && rel_filter[0] != '\0')
            build_rel_filter(&query, rel_filter);

        if (SPI_execute(query.data, true, 0) == SPI_OK_SELECT) {
            for (j = 0; j < (int)SPI_processed; j++) {
                CHECK_FOR_INTERRUPTS();
                bool isnull;
                int64 target = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[j],
                    SPI_tuptable->tupdesc, 1, &isnull));
                int64 source = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[j],
                    SPI_tuptable->tupdesc, 2, &isnull));
                char *to_type = NULL;
                char *from_type = NULL;
                int64 neighbor;
                int k, e;
                bool is_visited = false;
                bool is_frontier_neighbor = false;

                char *row_edge_type = NULL;

                if (has_label_filter) {
                    Datum d;
                    d = SPI_getbinval(SPI_tuptable->vals[j],
                        SPI_tuptable->tupdesc, 3, &isnull);
                    if (!isnull)
                        to_type = TextDatumGetCString(d);
                    d = SPI_getbinval(SPI_tuptable->vals[j],
                        SPI_tuptable->tupdesc, 4, &isnull);
                    if (!isnull)
                        from_type = TextDatumGetCString(d);
                }
                {
                    Datum d = SPI_getbinval(SPI_tuptable->vals[j],
                        SPI_tuptable->tupdesc,
                        has_label_filter ? 5 : 3, &isnull);
                    if (!isnull)
                        row_edge_type = TextDatumGetCString(d);
                }

                /* Determine the neighbor (the unvisited node of this edge) */
                /* Check both endpoints */
                for (e = 0; e < 2; e++) {
                    const char *neighbor_type;
                    CHECK_FOR_INTERRUPTS();

                    neighbor = (e == 0) ? target : source;
                    neighbor_type = (e == 0) ? to_type : from_type;

                    /* Check if already visited */
                    is_visited = false;
                    for (k = 0; k < vis_count; k++) {
                        if (vis_ids[k] == neighbor) {
                            is_visited = true;
                            break;
                        }
                    }
                    if (is_visited)
                        continue;

                    /* Check if this is actually a neighbor of a frontier node */
                    is_frontier_neighbor = false;
                    for (k = 0; k < q_size; k++) {
                        if ((queue[k] == source && neighbor == target) ||
                            (queue[k] == target && neighbor == source)) {
                            is_frontier_neighbor = true;
                            break;
                        }
                    }
                    if (!is_frontier_neighbor)
                        continue;

                    /* Enforce per-token direction: stepping to the edge's
                     * to_node (e==0) traverses it outgoing; stepping back
                     * to from_node traverses it incoming. */
                    if (row_edge_type != NULL &&
                        !rel_filter_allows_step(&rf, row_edge_type, e == 0))
                        continue;

                    /* Apply label filter for traversal */
                    if (has_label_filter && neighbor_type) {
                        if (!label_filter_allows_traverse(neighbor_type, &lf))
                            continue;
                    }

                    /* Add to visited */
                    if (vis_count >= vis_cap) {
                        if (vis_cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("apoc.path.expand: visited set too large")));
                        vis_cap *= 2;
                        vis_ids = repalloc_huge(vis_ids, sizeof(int64) * vis_cap);
                    }
                    vis_ids[vis_count++] = neighbor;

                    /* Check termination: include in results but don't expand */
                    if (has_label_filter && neighbor_type &&
                        label_filter_is_termination(neighbor_type, &lf)) {
                        /* Add to results if in depth range, but NOT to frontier */
                        if (depth >= min_depth) {
                            if (res_count >= res_cap) {
                                if (res_cap > INT_MAX / 2)
                                    ereport(ERROR,
                                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                             errmsg("apoc.path.expand: result set too large")));
                                res_cap *= 2;
                                results = repalloc_huge(results, sizeof(PathResult) * res_cap);
                            }
                            results[res_count].node_id = neighbor;
                            results[res_count].path_json = NULL;
                            res_count++;
                        }
                        continue; /* Don't add to next_queue */
                    }

                    /* Add to next queue */
                    if (nq_size >= nq_cap) {
                        if (nq_cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("apoc.path.expand: queue too large")));
                        nq_cap *= 2;
                        next_queue = repalloc_huge(next_queue, sizeof(int64) * nq_cap);
                    }
                    next_queue[nq_size++] = neighbor;

                    /* Add to results if within depth range and passes result filter */
                    if (depth >= min_depth) {
                        bool include = true;

                        if (has_label_filter && neighbor_type)
                            include = label_filter_allows_result(neighbor_type, &lf);

                        if (include) {
                            if (res_count >= res_cap) {
                                if (res_cap > INT_MAX / 2)
                                    ereport(ERROR,
                                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                             errmsg("apoc.path.expand: result set too large")));
                                res_cap *= 2;
                                results = repalloc_huge(results, sizeof(PathResult) * res_cap);
                            }
                            results[res_count].node_id = neighbor;
                            results[res_count].path_json = NULL;
                            res_count++;
                        }
                    }
                }
            }
        }

        /* Swap queues */
        {
            int64 *tmp;
            int tmp_cap;

            tmp = queue;
            queue = next_queue;
            next_queue = tmp;
            q_size = nq_size;

            tmp_cap = q_cap;
            q_cap = nq_cap;
            nq_cap = tmp_cap;
        }
    }

    /* Copy results to result context */
    if (res_count > 0 && result_ctx != CurrentMemoryContext) {
        MemoryContext old = MemoryContextSwitchTo(result_ctx);
        PathResult *copy = palloc_extended(sizeof(PathResult) * res_count, MCXT_ALLOC_HUGE);
        memcpy(copy, results, sizeof(PathResult) * res_count);
        MemoryContextSwitchTo(old);
        *out_results = copy;
    } else {
        *out_results = results;
    }
    *out_count = res_count;

    pfree(query.data);
}

/*
 * apoc_path_expand(start_node, rel_filter, label_filter, min_depth, max_depth)
 * RETURNS TABLE (path JSONB, node_id BIGINT)
 */
Datum
apoc_path_expand(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "start_node", 3, "min_depth", 4, "max_depth");
    FuncCallContext *funcctx;
    PathState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        int64 start_node = PG_GETARG_INT64(0);
        char *rel_filter = PG_ARGISNULL(1) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(1));
        char *label_filter = PG_ARGISNULL(2) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(2));
        int min_depth = PG_GETARG_INT32(3);
        int max_depth = PG_GETARG_INT32(4);

        funcctx = SRF_FIRSTCALL_INIT();

        /* Do SPI work in caller's context */
        SPI_connect();
        {
            PathResult *results = NULL;
            int count = 0;

            do_bfs(start_node, rel_filter, label_filter, min_depth, max_depth,
                   &results, &count, funcctx->multi_call_memory_ctx);

            SPI_finish();

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc(sizeof(PathState));
            state->results = results;
            state->count = count;
            state->current = 0;

            funcctx->user_fctx = state;
            funcctx->max_calls = count;

            if (get_call_result_type(fcinfo, NULL, &funcctx->tuple_desc) != TYPEFUNC_COMPOSITE)
                ereport(ERROR, (errmsg("return type must be a row type")));
            funcctx->tuple_desc = BlessTupleDesc(funcctx->tuple_desc);

            MemoryContextSwitchTo(oldcontext);
        }
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (PathState *) funcctx->user_fctx;

    if (state->current < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        char path_buf[64];

        /* Build a simple path JSON: [node_id] */
        snprintf(path_buf, sizeof(path_buf), "[%ld]", (long)state->results[state->current].node_id);

        values[0] = DirectFunctionCall1(jsonb_in, CStringGetDatum(path_buf));
        values[1] = Int64GetDatum(state->results[state->current].node_id);
        nulls[0] = false;
        nulls[1] = false;

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        state->current++;

        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * apoc_path_expandconfig(start_node, config)
 * RETURNS TABLE (path JSONB, node_id BIGINT)
 *
 * Config keys: relationshipFilter, labelFilter, minLevel, maxLevel
 */
Datum
apoc_path_expandconfig(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    PathState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        int64 start_node = PG_GETARG_INT64(0);
        Jsonb *config = PG_GETARG_JSONB_P(1);
        char *rel_filter = "";
        char *label_filter = "";
        int min_depth = 1;
        int max_depth = 3;
        JsonbValue key_val, *found;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Extract config values */
        key_val.type = jbvString;

        key_val.val.string.val = "relationshipFilter";
        key_val.val.string.len = strlen("relationshipFilter");
        found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
        if (found && found->type == jbvString) {
            rel_filter = pnstrdup(found->val.string.val, found->val.string.len);
        }

        key_val.val.string.val = "labelFilter";
        key_val.val.string.len = strlen("labelFilter");
        found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
        if (found && found->type == jbvString) {
            label_filter = pnstrdup(found->val.string.val, found->val.string.len);
        }

        key_val.val.string.val = "minLevel";
        key_val.val.string.len = strlen("minLevel");
        found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
        if (found && found->type == jbvNumeric) {
            min_depth = DatumGetInt32(DirectFunctionCall1(numeric_int4,
                NumericGetDatum(found->val.numeric)));
        }

        key_val.val.string.val = "maxLevel";
        key_val.val.string.len = strlen("maxLevel");
        found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
        if (found && found->type == jbvNumeric) {
            max_depth = DatumGetInt32(DirectFunctionCall1(numeric_int4,
                NumericGetDatum(found->val.numeric)));
        }

        SPI_connect();
        {
            PathResult *results = NULL;
            int count = 0;

            do_bfs(start_node, rel_filter, label_filter, min_depth, max_depth,
                   &results, &count, funcctx->multi_call_memory_ctx);

            SPI_finish();

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc(sizeof(PathState));
            state->results = results;
            state->count = count;
            state->current = 0;

            funcctx->user_fctx = state;
            funcctx->max_calls = count;

            if (get_call_result_type(fcinfo, NULL, &funcctx->tuple_desc) != TYPEFUNC_COMPOSITE)
                ereport(ERROR, (errmsg("return type must be a row type")));
            funcctx->tuple_desc = BlessTupleDesc(funcctx->tuple_desc);

            MemoryContextSwitchTo(oldcontext);
        }
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (PathState *) funcctx->user_fctx;

    if (state->current < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        char path_buf[64];

        snprintf(path_buf, sizeof(path_buf), "[%ld]", (long)state->results[state->current].node_id);
        values[0] = DirectFunctionCall1(jsonb_in, CStringGetDatum(path_buf));
        values[1] = Int64GetDatum(state->results[state->current].node_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        state->current++;

        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * apoc_path_subgraphnodes(start_node, config)
 * RETURNS TABLE (node_id BIGINT)
 *
 * Returns all nodes reachable within maxLevel hops.
 */
Datum
apoc_path_subgraphnodes(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "start_node");
    FuncCallContext *funcctx;
    PathState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        int64 start_node = PG_GETARG_INT64(0);
        Jsonb *config = PG_ARGISNULL(1) ? NULL : PG_GETARG_JSONB_P(1);
        char *rel_filter = "";
        char *label_filter_str = "";
        int max_depth = 3;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Extract config values */
        if (config) {
            JsonbValue key_val, *found;
            key_val.type = jbvString;

            key_val.val.string.val = "maxLevel";
            key_val.val.string.len = strlen("maxLevel");
            found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
            if (found && found->type == jbvNumeric) {
                max_depth = DatumGetInt32(DirectFunctionCall1(numeric_int4,
                    NumericGetDatum(found->val.numeric)));
            }

            key_val.val.string.val = "relationshipFilter";
            key_val.val.string.len = strlen("relationshipFilter");
            found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
            if (found && found->type == jbvString)
                rel_filter = pnstrdup(found->val.string.val, found->val.string.len);

            key_val.val.string.val = "labelFilter";
            key_val.val.string.len = strlen("labelFilter");
            found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
            if (found && found->type == jbvString)
                label_filter_str = pnstrdup(found->val.string.val, found->val.string.len);
        }

        SPI_connect();
        {
            PathResult *results = NULL;
            int count = 0;

            do_bfs(start_node, rel_filter, label_filter_str, 1, max_depth,
                   &results, &count, funcctx->multi_call_memory_ctx);

            SPI_finish();

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc(sizeof(PathState));
            state->results = results;
            state->count = count;
            state->current = 0;

            funcctx->user_fctx = state;
            funcctx->max_calls = count;

            MemoryContextSwitchTo(oldcontext);
        }
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (PathState *) funcctx->user_fctx;

    if (state->current < state->count) {
        Datum result;

        result = Int64GetDatum(state->results[state->current].node_id);
        state->current++;

        /* Single-column RETURNS TABLE is TYPEFUNC_SCALAR: return datum directly */
        SRF_RETURN_NEXT(funcctx, result);
    }

    SRF_RETURN_DONE(funcctx);
}
