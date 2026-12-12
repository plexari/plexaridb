/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * The SQL-callable traversals: pdb_dfs_traversal, pdb_bfs_traversal (and
 * pdb_bfs_traversal_original, its both-directions form) and the untyped
 * pdb_find_shortest_path.
 *
 * Each reads a node's neighbours from the store when it answers for the
 * caller (graphview_default), and otherwise from a neighbour source
 * (pdb_neighbours.h) opened on the first read the store cannot answer: one
 * keyed read on a plan prepared once, or on a named graph its edges listed
 * once.  No read builds and plans a query of its own, so a walk along a
 * long path does not plan one query per node.  Every buffer grows with the
 * walk: nothing is cut short at a fixed size.
 */

#include "plexaridb.h"
#include "graphview.h"
#include "pdb_neighbours.h"
#include "utils/memutils.h"
#include "utils/hsearch.h"
#include "miscadmin.h"
#include <string.h>
#include "pdb_args.h"

/* plexaridb.dfs_supernode_degree_cap: a depth-first search (DFS) reads at
 * most this many of a node's neighbours, the lowest ids first; 0 reads all */
extern int plexaridb_cypher_supernode_degree_cap;

/* A growable array of node ids */
typedef struct
{
    int64      *ids;
    int32       count;
    int32       capacity;
} IdList;

static void
idlist_init(IdList *l, int32 capacity)
{
    l->capacity = Max(capacity, 16);
    l->ids = palloc_extended((Size) l->capacity * sizeof(int64), MCXT_ALLOC_HUGE);
    l->count = 0;
}

static void
idlist_push(IdList *l, int64 id)
{
    if (l->count >= l->capacity)
    {
        if (l->capacity > PG_INT32_MAX / 2)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("traversal visits more than %d nodes", l->capacity)));
        l->capacity *= 2;
        l->ids = repalloc_huge(l->ids, (Size) l->capacity * sizeof(int64));
    }
    l->ids[l->count++] = id;
}

static int
cmp_int64(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/*
 * A traversal's neighbour reads: the store's view when it answers, else a
 * neighbour source opened on first use.  Open, read and close under the
 * caller's SPI connection.
 */
typedef struct
{
    GraphView  *gv;             /* the store's view; NULL on the SQL path */
    PdbAdjMode  mode;
    PdbNbrSource *src;          /* opened on the first read the store cannot answer */
} TravReader;

static void
trav_open(TravReader *r, PdbAdjMode mode)
{
    r->gv = graphview_default();
    r->mode = mode;
    r->src = NULL;
}

/*
 * node_id's neighbours, palloc'd (NULL when *count is 0).  From the store,
 * one entry per relationship in the store's order, ascending when sorted;
 * from SQL, distinct and ascending.
 */
static int64 *
trav_neighbours(TravReader *r, int64 node_id, bool sorted, int32 *count)
{
    int64      *ids = NULL;

    if (r->gv != NULL)
    {
        int32       n = -1;

        if (r->mode == PDB_ADJ_BOTH)
            ids = graphview_get_neighbors(r->gv, node_id, &n);
        else
            ids = graphview_get_directed_neighbors(r->gv, node_id,
                                                   r->mode == PDB_ADJ_OUT ? 0 : 1, &n);
        if (n >= 0)
        {
            if (sorted && n > 1)
                qsort(ids, n, sizeof(int64), cmp_int64);
            *count = n;
            return n > 0 ? ids : NULL;
        }
    }
    if (r->src == NULL)
        r->src = pdb_nbr_open(r->mode, false, PDB_NBR_KEYED);
    *count = pdb_nbr_get(r->src, node_id, &ids, NULL);
    return ids;
}

static void
trav_close(TravReader *r)
{
    if (r->src != NULL)
        pdb_nbr_close(r->src);
    r->src = NULL;
}

/* Whether node_id is a node of the current graph, read as the caller */
static bool
node_exists(int64 node_id)
{
    int         ret;
    int         gid = get_current_graph_id();
    Oid         argtypes[2] = {INT8OID, INT4OID};
    Datum       values[2] = {Int64GetDatum(node_id), Int32GetDatum(gid)};
    StringInfoData exq;

    initStringInfo(&exq);
    appendStringInfoString(&exq, "SELECT 1 FROM pdb_nodes n");
    pdb_scope_join(&exq, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&exq, " WHERE n.node_id = $1 LIMIT 1");
    ret = SPI_execute_with_args(exq.data, 2, argtypes, values, NULL, true, 0);
    pfree(exq.data);

    return ret == SPI_OK_SELECT && SPI_processed > 0;
}

/* Visited set entry: the node and, for a shortest path, the node it was reached from */
typedef struct
{
    int64       node_id;        /* hash key */
    int64       parent;
    int32       depth;
} TravVisit;

static HTAB *
visited_create(const char *name)
{
    HASHCTL     ctl;

    MemSet(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(int64);
    ctl.entrysize = sizeof(TravVisit);
    ctl.hcxt = CurrentMemoryContext;
    return hash_create(name, 1024, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
}

/*
 * Depth-first search from start_node along outgoing relationships, to
 * max_depth.  A node is listed when first pushed; a node's neighbours are
 * pushed lowest id first, at most plexaridb.dfs_supernode_degree_cap of
 * them.  NULL when the start node is not in the graph.
 */
int64 *
dfs_traversal(int64 start_node, int32 max_depth, int32 *path_count)
{
    MemoryContext dfs_context;
    MemoryContext old_context;
    TravReader  reader;
    HTAB       *visited;
    IdList      stack;
    IdList      depths;
    IdList      result;
    int32       degree_cap = Max(plexaridb_cypher_supernode_degree_cap, 0);
    int64      *final_result;
    TravVisit  *entry;
    bool        found;

    *path_count = 0;
    if (!node_exists(start_node))
        return NULL;

    /* everything but the answer is freed at once when the walk ends */
    dfs_context = AllocSetContextCreate(CurrentMemoryContext, "DFS Traversal",
                                        ALLOCSET_DEFAULT_SIZES);
    old_context = MemoryContextSwitchTo(dfs_context);

    trav_open(&reader, PDB_ADJ_OUT);
    visited = visited_create("DFS Visited");
    idlist_init(&stack, 256);
    idlist_init(&depths, 256);
    idlist_init(&result, 1024);

    entry = (TravVisit *) hash_search(visited, &start_node, HASH_ENTER, &found);
    entry->depth = 0;
    idlist_push(&stack, start_node);
    idlist_push(&depths, 0);
    idlist_push(&result, start_node);

    while (stack.count > 0)
    {
        int64       node;
        int32       depth;
        int64      *nbrs;
        int32       n;
        int32       i;

        CHECK_FOR_INTERRUPTS();
        node = stack.ids[--stack.count];
        depth = (int32) depths.ids[--depths.count];
        if (depth >= max_depth)
            continue;

        nbrs = trav_neighbours(&reader, node, true, &n);
        if (degree_cap > 0 && n > degree_cap)
            n = degree_cap;
        for (i = 0; i < n; i++)
        {
            entry = (TravVisit *) hash_search(visited, &nbrs[i], HASH_ENTER, &found);
            if (found)
                continue;
            entry->depth = depth + 1;
            idlist_push(&result, nbrs[i]);
            idlist_push(&stack, nbrs[i]);
            idlist_push(&depths, depth + 1);
        }
        if (nbrs)
            pfree(nbrs);
    }
    trav_close(&reader);

    MemoryContextSwitchTo(old_context);
    final_result = palloc_extended(Max(result.count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(final_result, result.ids, result.count * sizeof(int64));
    *path_count = result.count;
    MemoryContextDelete(dfs_context);
    return final_result;
}

/*
 * Breadth-first search from start_node, level by level, to max_depth:
 * direction 'outgoing', 'incoming' or 'both'.  Each level lists its nodes
 * in the order they were reached: the previous level's nodes in turn, each
 * node's neighbours in the reader's order.  When the store does not answer,
 * the previous level is read in ascending id order, and both directions
 * read all of its outgoing lists first and then all of its incoming ones.
 * NULL when the start node is not in the graph.
 */
int64 *
bfs_traversal_batched(int64 start_node, int32 max_depth, const char *direction, int32 *path_count)
{
    TravReader  readers[2];
    int32       passes;
    IdList      order;          /* the level sorted by id, when SQL answers */
    HTAB       *visited;
    IdList      result;
    int32       level_start = 0;
    int32       depth;
    int32       p;
    PdbAdjMode  mode;
    bool        found;

    *path_count = 0;
    if (strcmp(direction, "outgoing") == 0)
        mode = PDB_ADJ_OUT;
    else if (strcmp(direction, "incoming") == 0)
        mode = PDB_ADJ_IN;
    else if (strcmp(direction, "both") == 0)
        mode = PDB_ADJ_BOTH;
    else
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("invalid direction: \"%s\"", direction),
                 errhint("Valid directions are: 'outgoing', 'incoming', 'both'")));
    if (!node_exists(start_node))
        return NULL;

    trav_open(&readers[0], mode);
    passes = 1;
    if (mode == PDB_ADJ_BOTH && readers[0].gv == NULL)
    {
        readers[0].mode = PDB_ADJ_OUT;
        trav_open(&readers[1], PDB_ADJ_IN);
        passes = 2;
    }
    visited = visited_create("BFS Visited");
    idlist_init(&result, 1024);
    idlist_init(&order, 1024);
    (void) hash_search(visited, &start_node, HASH_ENTER, &found);
    idlist_push(&result, start_node);

    /* result holds every level: the current one is [level_start, level_end) */
    for (depth = 0; depth < max_depth && level_start < result.count; depth++)
    {
        int32       level_end = result.count;
        int32       width = level_end - level_start;
        bool        sorted = (readers[0].gv == NULL);
        int32       pk;

        /*
         * result may move as it grows, so the level is read by index, or
         * from a sorted copy when SQL answers.
         */
        if (sorted)
        {
            order.count = 0;
            for (pk = 0; pk < width; pk++)
                idlist_push(&order, result.ids[level_start + pk]);
            qsort(order.ids, width, sizeof(int64), cmp_int64);
        }

        /*
         * Read the level once per pass (one pass, or outgoing then incoming
         * when SQL answers both directions); pk counts (pass, node) pairs.
         */
        for (pk = 0; pk < passes * width; pk++)
        {
            int64      *nbrs;
            int32       n;
            int32       i;

            CHECK_FOR_INTERRUPTS();
            nbrs = trav_neighbours(&readers[pk / width],
                                   sorted ? order.ids[pk % width]
                                   : result.ids[level_start + pk % width],
                                   false, &n);
            for (i = 0; i < n; i++)
            {
                (void) hash_search(visited, &nbrs[i], HASH_ENTER, &found);
                if (!found)
                    idlist_push(&result, nbrs[i]);
            }
            if (nbrs)
                pfree(nbrs);
        }
        level_start = level_end;
    }
    for (p = 0; p < passes; p++)
        trav_close(&readers[p]);
    hash_destroy(visited);

    *path_count = result.count;
    return result.ids;
}

/*
 * One shortest path from start_node to target_node along outgoing
 * relationships, by breadth-first search, neighbours lowest id first: the
 * path is start .. target.  NULL when either node is not in the graph or no
 * path joins them.
 */
int64 *
find_shortest_path(int64 start_node, int64 target_node, int32 *path_length)
{
    TravReader  reader;
    HTAB       *visited;
    IdList      queue;
    int64      *path = NULL;
    int32       head = 0;
    bool        reached = false;
    TravVisit  *entry;
    bool        found;

    *path_length = 0;
    if (!node_exists(start_node) || !node_exists(target_node))
        return NULL;
    if (start_node == target_node)
    {
        path = palloc(sizeof(int64));
        path[0] = start_node;
        *path_length = 1;
        return path;
    }

    trav_open(&reader, PDB_ADJ_OUT);
    visited = visited_create("Shortest Path Visited");
    idlist_init(&queue, 1024);
    entry = (TravVisit *) hash_search(visited, &start_node, HASH_ENTER, &found);
    entry->parent = start_node;
    entry->depth = 0;
    idlist_push(&queue, start_node);

    while (head < queue.count && !reached)
    {
        int64       node = queue.ids[head++];
        int64      *nbrs;
        int32       n;
        int32       i;
        int32       depth;

        CHECK_FOR_INTERRUPTS();
        entry = (TravVisit *) hash_search(visited, &node, HASH_FIND, &found);
        depth = entry->depth;
        nbrs = trav_neighbours(&reader, node, true, &n);
        for (i = 0; i < n; i++)
        {
            entry = (TravVisit *) hash_search(visited, &nbrs[i], HASH_ENTER, &found);
            if (found)
                continue;
            entry->parent = node;
            entry->depth = depth + 1;
            if (nbrs[i] == target_node)
            {
                reached = true;
                break;
            }
            idlist_push(&queue, nbrs[i]);
        }
        if (nbrs)
            pfree(nbrs);
    }
    trav_close(&reader);

    if (reached)
    {
        /* walk the target's parents back to the start */
        int64       at = target_node;
        int32       k;

        entry = (TravVisit *) hash_search(visited, &target_node, HASH_FIND, &found);
        *path_length = entry->depth + 1;
        path = palloc_extended((Size) *path_length * sizeof(int64), MCXT_ALLOC_HUGE);
        for (k = *path_length - 1; k >= 0; k--)
        {
            path[k] = at;
            at = ((TravVisit *) hash_search(visited, &at, HASH_FIND, &found))->parent;
        }
    }
    hash_destroy(visited);
    pfree(queue.ids);
    return path;
}

/*
 * The answer as a bigint[] built in the caller's context: the arrays above
 * live in the SPI connection's memory, which SPI_finish frees.
 */
static ArrayType *
traversal_result(int64 *nodes, int32 count)
{
    Datum      *elements;
    ArrayType  *result;
    int32       i;

    if (nodes == NULL || count == 0)
    {
        SPI_finish();
        return construct_empty_array(INT8OID);
    }
    elements = pdb_spi_palloc_huge(count * sizeof(Datum));
    for (i = 0; i < count; i++)
        elements[i] = Int64GetDatum(nodes[i]);
    SPI_finish();
    result = construct_array(elements, count, INT8OID,
                             sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
    pfree(elements);
    return result;
}

/* pdb_dfs_traversal(start_node, max_depth) -> bigint[] */
PG_FUNCTION_INFO_V1(dfs_traversal_pg);
Datum
dfs_traversal_pg(PG_FUNCTION_ARGS)
{
    int64       start_node = PG_GETARG_INT64(0);
    int32       max_depth = PG_GETARG_INT32(1);
    int64      *nodes;
    int32       count;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "dfs_traversal_pg: SPI_connect failed");
    nodes = dfs_traversal(start_node, max_depth, &count);
    PG_RETURN_ARRAYTYPE_P(traversal_result(nodes, count));
}

/* pdb_bfs_traversal_original(start_node, max_depth) -> bigint[]: both directions */
PG_FUNCTION_INFO_V1(bfs_traversal_pg);
Datum
bfs_traversal_pg(PG_FUNCTION_ARGS)
{
    int64       start_node = PG_GETARG_INT64(0);
    int32       max_depth = PG_GETARG_INT32(1);
    int64      *nodes;
    int32       count;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "bfs_traversal_pg: SPI_connect failed");
    nodes = bfs_traversal_batched(start_node, max_depth, "both", &count);
    PG_RETURN_ARRAYTYPE_P(traversal_result(nodes, count));
}

/* pdb_find_shortest_path(start_node, target_node) -> bigint[] */
PG_FUNCTION_INFO_V1(find_shortest_path_pg);
Datum
find_shortest_path_pg(PG_FUNCTION_ARGS)
{
    int64       start_node = PG_GETARG_INT64(0);
    int64       target_node = PG_GETARG_INT64(1);
    int64      *nodes;
    int32       count;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "find_shortest_path_pg: SPI_connect failed");
    nodes = find_shortest_path(start_node, target_node, &count);
    PG_RETURN_ARRAYTYPE_P(traversal_result(nodes, count));
}

/* pdb_bfs_traversal(start_node, max_depth, direction DEFAULT 'both') -> bigint[] */
PG_FUNCTION_INFO_V1(bfs_traversal_batched_pg);
Datum
bfs_traversal_batched_pg(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "start_node", 1, "max_depth");
    int64       start_node = PG_GETARG_INT64(0);
    int32       max_depth = PG_GETARG_INT32(1);
    char       *direction = "both";
    int64      *nodes;
    int32       count;

    if (PG_NARGS() > 2 && !PG_ARGISNULL(2))
        direction = pdb_direction_text(PG_GETARG_TEXT_PP(2), PDB_DIRECTION_WORDS_LONG);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "bfs_traversal_batched_pg: SPI_connect failed");
    nodes = bfs_traversal_batched(start_node, max_depth, direction, &count);
    PG_RETURN_ARRAYTYPE_P(traversal_result(nodes, count));
}
