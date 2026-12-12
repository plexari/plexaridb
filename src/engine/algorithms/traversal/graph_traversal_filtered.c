/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Traversal with Depth-Aware Label Filtering (vertexCollections)
 * ====================================================================
 *
 * Implements breadth-first (BFS) and depth-first (DFS) traversal with
 * per-depth vertex label filtering, inspired by ArangoDB's
 * vertexCollections option.  A node's label here is its node_type column.
 *
 * The caller specifies a JSONB mapping of depth → allowed labels:
 *   {"1": ["Person"], "2": ["Company"], "*": ["City"]}
 *
 * At each depth level, only nodes whose label matches the allowed set
 * are added to the frontier. This avoids full traversal + post-filter
 * and enables early pruning on heterogeneous multi-label graphs.
 *
 * Also includes JSONB path-based weight extraction for Dijkstra, allowing
 * edge weights to come from JSONB properties instead of the weight column.
 *
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/hsearch.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <string.h>
#include <float.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_neighbours.h"
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_bfs_filtered_pg);
PG_FUNCTION_INFO_V1(pdb_dfs_filtered_pg);
PG_FUNCTION_INFO_V1(pdb_dijkstra_jsonb_weight);

/*
 * Fixed caps, past which nodes are dropped without an error: a BFS reads at
 * most MAX_FILTERED_NODES neighbour rows per level and keeps at most that
 * many in its next frontier; a DFS emits at most that many nodes and holds
 * at most that many on its stack.  A depth's filter keeps at most
 * MAX_LABELS_PER_DEPTH labels.
 */
#define MAX_FILTERED_NODES 10000
#define MAX_LABELS_PER_DEPTH 64

/*
 * Get label filter for a specific depth from vertex_collections JSONB.
 *
 * Looks up the depth key (e.g. "1", "2") first, then falls back to "*".
 * Returns an array of allowed label strings, or NULL if no filter.
 */
static char **
get_depth_labels(Jsonb *vc, int depth, int *label_count)
{
	char depth_key[16];
	JsonbValue key_val, *result;
	JsonbIterator *it;
	JsonbValue elem;
	JsonbIteratorToken type;
	char **labels;
	int count = 0;

	*label_count = 0;
	if (vc == NULL)
		return NULL;

	/* Try specific depth key first */
	snprintf(depth_key, sizeof(depth_key), "%d", depth);

	key_val.type = jbvString;
	key_val.val.string.val = depth_key;
	key_val.val.string.len = strlen(depth_key);

	result = findJsonbValueFromContainer(&vc->root, JB_FOBJECT, &key_val);

	if (result == NULL)
	{
		/* Try wildcard "*" */
		key_val.val.string.val = "*";
		key_val.val.string.len = 1;
		result = findJsonbValueFromContainer(&vc->root, JB_FOBJECT, &key_val);
	}

	if (result == NULL)
		return NULL;

	/* result should be a binary (nested array) */
	if (result->type != jbvBinary)
		return NULL;

	labels = palloc(MAX_LABELS_PER_DEPTH * sizeof(char *));

	it = JsonbIteratorInit((JsonbContainer *) result->val.binary.data);

	while ((type = JsonbIteratorNext(&it, &elem, false)) != WJB_DONE)
	{
		if (type == WJB_ELEM && elem.type == jbvString && count < MAX_LABELS_PER_DEPTH)
		{
			labels[count] = pnstrdup(elem.val.string.val, elem.val.string.len);
			count++;
		}
	}

	*label_count = count;
	if (count == 0)
	{
		pfree(labels);
		return NULL;
	}

	return labels;
}

/*
 * Check vertex_collections before a traversal reads it.  It is a map from
 * a depth ("1", "2", ...) or "*" to a list of one to MAX_LABELS_PER_DEPTH
 * label strings.  get_depth_labels reads any other shape as "no filter":
 * a map that is not one, a label given bare rather than in a list, an
 * empty list, a key that is not a depth.  The traversal would then visit
 * every label as though no filter had been asked for, so each of these is
 * refused here.
 */
static void
check_vertex_collections(Jsonb *vc)
{
	JsonbIterator *it;
	JsonbValue	v;
	JsonbIteratorToken tok;

	if (!JB_ROOT_IS_OBJECT(vc))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("vertex_collections must be a JSON object of depth to labels")));

	it = JsonbIteratorInit(&vc->root);
	while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
	{
		if (tok == WJB_KEY)
		{
			int		i;
			bool	depth = v.val.string.len > 0 && v.val.string.len < 10;

			for (i = 0; depth && i < v.val.string.len; i++)
				depth = v.val.string.val[i] >= '0' && v.val.string.val[i] <= '9';
			if (!depth && !(v.val.string.len == 1 && v.val.string.val[0] == '*'))
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("vertex_collections key \"%.*s\" is not a depth or \"*\"",
								v.val.string.len, v.val.string.val)));
		}
		else if (tok == WJB_VALUE)
		{
			JsonbIterator *eit;
			JsonbValue	e;
			JsonbIteratorToken etok;
			int			n = 0;

			if (v.type != jbvBinary || !JsonContainerIsArray(v.val.binary.data))
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("a vertex_collections entry must be a list of labels")));
			eit = JsonbIteratorInit((JsonbContainer *) v.val.binary.data);
			while ((etok = JsonbIteratorNext(&eit, &e, true)) != WJB_DONE)
			{
				CHECK_FOR_INTERRUPTS();
				if (etok != WJB_ELEM)
					continue;
				if (e.type != jbvString)
					ereport(ERROR,
							(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
							 errmsg("a vertex_collections label must be a string")));
				n++;
			}
			if (n < 1 || n > MAX_LABELS_PER_DEPTH)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("a vertex_collections entry lists 1 to %d labels, not %d",
								MAX_LABELS_PER_DEPTH, n)));
		}
	}
}

/*
 * Build SQL fragment for label filtering.
 *
 * Generates: AND n.node_type = ANY(ARRAY['Label1','Label2'])
 */
static void
append_label_sql_filter(StringInfo sql, char **labels, int label_count)
{
	int i;

	if (labels == NULL || label_count == 0)
		return;

	appendStringInfo(sql, " AND n.node_type = ANY(ARRAY[");
	for (i = 0; i < label_count; i++)
	{
		char *q;
		if (i > 0)
			appendStringInfoChar(sql, ',');
		/* quote_literal_cstr quotes the label correctly whatever
		 * standard_conforming_strings is set to. */
		q = quote_literal_cstr(labels[i]);
		appendStringInfoString(sql, q);
		pfree(q);
	}
	appendStringInfo(sql, "])");
}

/*
 * Build SQL fragment for edge type filtering.
 *
 * Generates: AND e.edge_type = ANY(ARRAY['TYPE1','TYPE2'])
 */
static void
append_edge_type_sql_filter(StringInfo sql, ArrayType *edge_types)
{
	Datum *elems;
	bool *nulls;
	int nelems;
	int i;
	bool first = true;

	if (edge_types == NULL)
		return;

	deconstruct_array(edge_types, TEXTOID, -1, false, TYPALIGN_INT,
					  &elems, &nulls, &nelems);

	if (nelems == 0)
		return;

	/*
	 * A NULL element names no type and is skipped.  The cast keeps an
	 * all-NULL array a valid empty text[], which matches no edge.
	 */
	appendStringInfo(sql, " AND e.edge_type = ANY(ARRAY[");
	for (i = 0; i < nelems; i++)
	{
		char *s, *q;
		if (nulls[i])
			continue;
		if (!first)
			appendStringInfoChar(sql, ',');
		first = false;
		s = TextDatumGetCString(elems[i]);
		q = quote_literal_cstr(s);
		appendStringInfoString(sql, q);
		pfree(q);
		pfree(s);
	}
	appendStringInfo(sql, "]::text[])");
}

/*
 * ============================================================================
 * Filtered BFS Traversal
 * ============================================================================
 */

/*
 * pdb_bfs_filtered_pg - BFS with per-depth vertex label filtering
 *
 * Parameters:
 *   start_node BIGINT            - Starting node ID
 *   max_depth INTEGER            - Maximum traversal depth (default 5)
 *   vertex_collections JSONB     - Per-depth label filters
 *   direction TEXT               - 'outgoing', 'incoming', or 'both'
 *   edge_types TEXT[]            - Optional edge type filter
 *
 * Returns:
 *   TABLE (node_id BIGINT, depth INTEGER, labels TEXT)
 */
Datum
pdb_bfs_filtered_pg(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "start_node");
	int64 start_node;
	int32 max_depth;
	Jsonb *vertex_collections = NULL;
	char *direction = "outgoing";
	ArrayType *edge_types = NULL;

	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	TupleDesc tupdesc;
	Tuplestorestate *tupstore;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;

	HTAB *visited_table;
	HASHCTL hash_ctl;

	int64 *current_level;
	int64 *next_level;
	int32 current_level_count = 0;
	int32 next_level_count = 0;
	int32 current_depth;

	typedef struct {
		int64 node_id;
		bool visited;
	} FilteredVisitedEntry;

	FilteredVisitedEntry *entry;
	bool found;

	/* Get parameters */
	start_node = PG_GETARG_INT64(0);

	max_depth = PG_ARGISNULL(1) ? 5 : PG_GETARG_INT32(1);

	if (!PG_ARGISNULL(2))
	{
		vertex_collections = PG_GETARG_JSONB_P(2);
		check_vertex_collections(vertex_collections);
	}

	if (!PG_ARGISNULL(3))
	{
		direction = pdb_direction_text(PG_GETARG_TEXT_PP(3), PDB_DIRECTION_WORDS_LONG);
	}

	if (!PG_ARGISNULL(4))
		edge_types = PG_GETARG_ARRAYTYPE_P(4);

	/* Set up SRF return */
	if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that cannot accept a set")));

	rsinfo->returnMode = SFRM_Materialize;

	per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);

	tupdesc = CreateTemplateTupleDesc(3);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "depth", INT4OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 3, "labels", TEXTOID, -1, 0);

	rsinfo->setDesc = tupdesc;
	tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
	rsinfo->setResult = tupstore;

	MemoryContextSwitchTo(oldcontext);

	/* Connect to SPI */
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pdb_bfs_filtered_pg: SPI_connect failed");

	/* Check start node exists and get its label */
	{
		StringInfoData check_query;
		int ret;

		initStringInfo(&check_query);
		appendStringInfoString(&check_query,
		    "SELECT n.node_type FROM pdb_nodes n ");
		pdb_scope_join(&check_query, "n", PDB_SCOPE_NODE, get_current_graph_id());
		appendStringInfo(&check_query,
		    "WHERE n.node_id = " INT64_FORMAT,
		    start_node);

		ret = SPI_execute(check_query.data, true, 1);
		pfree(check_query.data);

		if (ret != SPI_OK_SELECT || SPI_processed == 0)
		{
			SPI_finish();
			PG_RETURN_VOID();
		}

		/* Emit start node */
		{
			char *start_label = SPI_getvalue(SPI_tuptable->vals[0],
											  SPI_tuptable->tupdesc, 1);
			Datum values[3];
			bool nulls[3] = {false, false, false};

			values[0] = Int64GetDatum(start_node);
			values[1] = Int32GetDatum(0);  /* depth 0 */
			values[2] = CStringGetTextDatum(start_label ? start_label : "");

			tuplestore_putvalues(tupstore, tupdesc, values, nulls);
		}
	}

	/* Setup visited hash table */
	MemSet(&hash_ctl, 0, sizeof(hash_ctl));
	hash_ctl.keysize = sizeof(int64);
	hash_ctl.entrysize = sizeof(FilteredVisitedEntry);
	visited_table = hash_create("BFS Filtered Visited", 128, &hash_ctl,
								HASH_ELEM | HASH_BLOBS);

	/* Mark start node visited */
	entry = (FilteredVisitedEntry *) hash_search(visited_table, &start_node,
												  HASH_ENTER, &found);
	entry->visited = true;

	/* Allocate level buffers */
	current_level = palloc(MAX_FILTERED_NODES * sizeof(int64));
	next_level = palloc(MAX_FILTERED_NODES * sizeof(int64));

	current_level[current_level_count++] = start_node;

	/* Level-by-level BFS with filtered neighbor lookup */
	for (current_depth = 0; current_depth < max_depth && current_level_count > 0;
		 current_depth++)
	{
		StringInfoData query;
		int ret;
		int idx;
		int next_depth = current_depth + 1;
		char **depth_labels = NULL;
		int depth_label_count = 0;
		const char *src_col;
		const char *dst_col;

		/* Get label filter for next depth level */
		if (vertex_collections)
			depth_labels = get_depth_labels(vertex_collections, next_depth,
											&depth_label_count);

		CHECK_FOR_INTERRUPTS();

		next_level_count = 0;

		/* Build batched neighbor query with label filtering */
		initStringInfo(&query);

		if (strcmp(direction, "both") == 0)
		{
			int gid = get_current_graph_id();
			/* Both directions: UNION of outgoing and incoming */
			appendStringInfoString(&query,
			    "SELECT DISTINCT sub.neighbor, n.node_type FROM ("
			    "  SELECT e.to_node AS neighbor FROM pdb_edges e");
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfoString(&query,
			    "  WHERE e.from_node = ANY(ARRAY[");

			for (idx = 0; idx < current_level_count; idx++)
			{
				if (idx > 0) appendStringInfoChar(&query, ',');
				appendStringInfo(&query, INT64_FORMAT, current_level[idx]);
			}
			appendStringInfo(&query, "])");
			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			appendStringInfoString(&query,
			    "  UNION SELECT e.from_node AS neighbor FROM pdb_edges e");
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfoString(&query,
			    "  WHERE e.to_node = ANY(ARRAY[");

			for (idx = 0; idx < current_level_count; idx++)
			{
				if (idx > 0) appendStringInfoChar(&query, ',');
				appendStringInfo(&query, INT64_FORMAT, current_level[idx]);
			}
			appendStringInfo(&query, "])");
			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			appendStringInfoString(&query,
			    ") sub JOIN pdb_nodes n ON sub.neighbor = n.node_id ");
			pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);

			/* Apply label filter for this depth */
			if (depth_labels && depth_label_count > 0)
			{
				appendStringInfo(&query, " WHERE n.node_type = ANY(ARRAY[");
				for (idx = 0; idx < depth_label_count; idx++)
				{
					char *q;
					if (idx > 0) appendStringInfoChar(&query, ',');
					/* Quoted as append_label_sql_filter() quotes it. */
					q = quote_literal_cstr(depth_labels[idx]);
					appendStringInfoString(&query, q);
					pfree(q);
				}
				appendStringInfo(&query, "])");
			}
		}
		else
		{
			int gid = get_current_graph_id();
			/* Single direction */
			src_col = (strcmp(direction, "outgoing") == 0) ? "from_node" : "to_node";
			dst_col = (strcmp(direction, "outgoing") == 0) ? "to_node" : "from_node";

			appendStringInfo(&query,
			    "SELECT DISTINCT e.%s AS neighbor, n.node_type"
			    " FROM pdb_edges e",
			    dst_col);
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfo(&query,
			    " JOIN pdb_nodes n ON e.%s = n.node_id",
			    dst_col);
			pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);
			appendStringInfo(&query,
			    " WHERE e.%s = ANY(ARRAY[",
			    src_col);

			for (idx = 0; idx < current_level_count; idx++)
			{
				if (idx > 0) appendStringInfoChar(&query, ',');
				appendStringInfo(&query, INT64_FORMAT, current_level[idx]);
			}
			appendStringInfo(&query, "])");

			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			/* Apply label filter */
			if (depth_labels && depth_label_count > 0)
				append_label_sql_filter(&query, depth_labels, depth_label_count);
		}

		/* Execute query */
		ret = SPI_execute(query.data, true, 0);
		pfree(query.data);

		if (ret == SPI_OK_SELECT && SPI_processed > 0)
		{
			int nrows = (int) SPI_processed;
			int ri;
			if (nrows > MAX_FILTERED_NODES)
				nrows = MAX_FILTERED_NODES;

			for (ri = 0; ri < nrows; ri++)
			{
				bool isnull;
				int64 neighbor = DatumGetInt64(
					SPI_getbinval(SPI_tuptable->vals[ri],
								  SPI_tuptable->tupdesc, 1, &isnull));
				char *label = SPI_getvalue(SPI_tuptable->vals[ri],
										   SPI_tuptable->tupdesc, 2);

				/* Check visited */
				entry = (FilteredVisitedEntry *) hash_search(visited_table,
					&neighbor, HASH_ENTER, &found);
				if (found)
					continue;

				entry->visited = true;

				/* Add to next level frontier */
				if (next_level_count < MAX_FILTERED_NODES)
					next_level[next_level_count++] = neighbor;

				/* Emit result row */
				{
					Datum values[3];
					bool nulls[3] = {false, false, false};

					values[0] = Int64GetDatum(neighbor);
					values[1] = Int32GetDatum(next_depth);
					values[2] = CStringGetTextDatum(label ? label : "");

					tuplestore_putvalues(tupstore, tupdesc, values, nulls);
				}
			}
		}

		/* Free depth labels */
		if (depth_labels)
		{
			for (idx = 0; idx < depth_label_count; idx++)
				pfree(depth_labels[idx]);
			pfree(depth_labels);
		}

		/* Swap levels */
		{
			int64 *temp = current_level;
			current_level = next_level;
			next_level = temp;
			current_level_count = next_level_count;
		}
	}

	/* Cleanup */
	hash_destroy(visited_table);
	pfree(current_level);
	pfree(next_level);
	SPI_finish();

	PG_RETURN_VOID();
}

/*
 * ============================================================================
 * Filtered DFS Traversal
 * ============================================================================
 */

/*
 * pdb_dfs_filtered_pg - DFS with per-depth vertex label filtering
 *
 * Same parameters and semantics as pdb_bfs_filtered_pg but uses DFS order.
 */
Datum
pdb_dfs_filtered_pg(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "start_node");
	int64 start_node;
	int32 max_depth;
	Jsonb *vertex_collections = NULL;
	char *direction = "outgoing";
	ArrayType *edge_types = NULL;

	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	TupleDesc tupdesc;
	Tuplestorestate *tupstore;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;

	HTAB *visited_table;
	HASHCTL hash_ctl;

	/* DFS stack */
	int64 *stack_nodes;
	int32 *stack_depths;
	int32 stack_top = -1;
	int32 result_count = 0;

	typedef struct {
		int64 node_id;
		bool visited;
	} DFSFilteredEntry;

	DFSFilteredEntry *entry;
	bool found;

	/* Get parameters */
	start_node = PG_GETARG_INT64(0);
	max_depth = PG_ARGISNULL(1) ? 5 : PG_GETARG_INT32(1);

	if (!PG_ARGISNULL(2))
	{
		vertex_collections = PG_GETARG_JSONB_P(2);
		check_vertex_collections(vertex_collections);
	}

	if (!PG_ARGISNULL(3))
	{
		direction = pdb_direction_text(PG_GETARG_TEXT_PP(3), PDB_DIRECTION_WORDS_LONG);
	}

	if (!PG_ARGISNULL(4))
		edge_types = PG_GETARG_ARRAYTYPE_P(4);

	/* Set up SRF return */
	if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that cannot accept a set")));

	rsinfo->returnMode = SFRM_Materialize;

	per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);

	tupdesc = CreateTemplateTupleDesc(3);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "depth", INT4OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 3, "labels", TEXTOID, -1, 0);

	rsinfo->setDesc = tupdesc;
	tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
	rsinfo->setResult = tupstore;

	MemoryContextSwitchTo(oldcontext);

	/* Connect to SPI */
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pdb_dfs_filtered_pg: SPI_connect failed");

	/* Check start node exists and get its label */
	{
		StringInfoData check_query;
		int ret;

		initStringInfo(&check_query);
		appendStringInfoString(&check_query,
		    "SELECT n.node_type FROM pdb_nodes n ");
		pdb_scope_join(&check_query, "n", PDB_SCOPE_NODE, get_current_graph_id());
		appendStringInfo(&check_query,
		    "WHERE n.node_id = " INT64_FORMAT,
		    start_node);

		ret = SPI_execute(check_query.data, true, 1);
		pfree(check_query.data);

		if (ret != SPI_OK_SELECT || SPI_processed == 0)
		{
			SPI_finish();
			PG_RETURN_VOID();
		}
	}

	/* Setup visited hash table */
	MemSet(&hash_ctl, 0, sizeof(hash_ctl));
	hash_ctl.keysize = sizeof(int64);
	hash_ctl.entrysize = sizeof(DFSFilteredEntry);
	visited_table = hash_create("DFS Filtered Visited", 128, &hash_ctl,
								HASH_ELEM | HASH_BLOBS);

	/* Allocate stacks */
	stack_nodes = palloc(MAX_FILTERED_NODES * sizeof(int64));
	stack_depths = palloc(MAX_FILTERED_NODES * sizeof(int32));

	/* Push start node */
	stack_nodes[++stack_top] = start_node;
	stack_depths[stack_top] = 0;

	/* DFS traversal */
	while (stack_top >= 0 && result_count < MAX_FILTERED_NODES)
	{
		int64 current_node;
		int32 current_depth;
		int next_depth;
		StringInfoData query;
		StringInfoData label_query;
		int ret;
		int idx;
		char **depth_labels = NULL;
		int depth_label_count = 0;
		const char *src_col;
		const char *dst_col;

		CHECK_FOR_INTERRUPTS();

		current_node = stack_nodes[stack_top];
		current_depth = stack_depths[stack_top];
		stack_top--;

		/* Check if visited */
		entry = (DFSFilteredEntry *) hash_search(visited_table, &current_node,
												  HASH_ENTER, &found);
		if (found)
			continue;

		entry->visited = true;
		result_count++;

		/* Get label for this node and emit */
		initStringInfo(&label_query);
		appendStringInfoString(&label_query,
		    "SELECT n.node_type FROM pdb_nodes n ");
		pdb_scope_join(&label_query, "n", PDB_SCOPE_NODE, get_current_graph_id());
		appendStringInfo(&label_query,
		    "WHERE n.node_id = " INT64_FORMAT,
		    current_node);

		ret = SPI_execute(label_query.data, true, 1);
		pfree(label_query.data);

		if (ret == SPI_OK_SELECT && SPI_processed > 0)
		{
			char *label = SPI_getvalue(SPI_tuptable->vals[0],
									   SPI_tuptable->tupdesc, 1);
			Datum values[3];
			bool nulls[3] = {false, false, false};

			values[0] = Int64GetDatum(current_node);
			values[1] = Int32GetDatum(current_depth);
			values[2] = CStringGetTextDatum(label ? label : "");

			tuplestore_putvalues(tupstore, tupdesc, values, nulls);
		}

		/* Don't expand beyond max depth */
		if (current_depth >= max_depth)
			continue;

		/* Get label filter for next depth */
		next_depth = current_depth + 1;

		if (vertex_collections)
			depth_labels = get_depth_labels(vertex_collections, next_depth,
											&depth_label_count);

		/* Build neighbor query with filtering */
		initStringInfo(&query);

		if (strcmp(direction, "both") == 0)
		{
			int gid = get_current_graph_id();
			appendStringInfoString(&query,
			    "SELECT DISTINCT sub.neighbor, n.node_type FROM ("
			    "  SELECT e.to_node AS neighbor FROM pdb_edges e");
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfo(&query,
			    "  WHERE e.from_node = " INT64_FORMAT,
			    current_node);
			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			appendStringInfoString(&query,
			    "  UNION SELECT e.from_node AS neighbor FROM pdb_edges e");
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfo(&query,
			    "  WHERE e.to_node = " INT64_FORMAT,
			    current_node);
			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			appendStringInfoString(&query,
			    ") sub JOIN pdb_nodes n ON sub.neighbor = n.node_id ");
			pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);

			if (depth_labels && depth_label_count > 0)
			{
				char *q;
				appendStringInfo(&query, " WHERE n.node_type = ANY(ARRAY[");
				for (idx = 0; idx < depth_label_count; idx++)
				{
					if (idx > 0) appendStringInfoChar(&query, ',');
					q = quote_literal_cstr(depth_labels[idx]);
					appendStringInfoString(&query, q);
					pfree(q);
				}
				appendStringInfo(&query, "])");
			}
		}
		else
		{
			int gid = get_current_graph_id();
			src_col = (strcmp(direction, "outgoing") == 0) ? "from_node" : "to_node";
			dst_col = (strcmp(direction, "outgoing") == 0) ? "to_node" : "from_node";

			appendStringInfo(&query,
			    "SELECT DISTINCT e.%s AS neighbor, n.node_type"
			    " FROM pdb_edges e",
			    dst_col);
			pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
			appendStringInfo(&query,
			    " JOIN pdb_nodes n ON e.%s = n.node_id",
			    dst_col);
			pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);
			appendStringInfo(&query,
			    " WHERE e.%s = " INT64_FORMAT,
			    src_col,
			    current_node);

			if (edge_types)
				append_edge_type_sql_filter(&query, edge_types);

			if (depth_labels && depth_label_count > 0)
				append_label_sql_filter(&query, depth_labels, depth_label_count);
		}

		ret = SPI_execute(query.data, true, 0);
		pfree(query.data);

		if (ret == SPI_OK_SELECT && SPI_processed > 0)
		{
			int ri;
			int nrows = (int) SPI_processed;
			/* Push neighbors onto stack in reverse order for consistent DFS ordering */
			for (ri = nrows - 1; ri >= 0; ri--)
			{
				bool isnull;
				int64 neighbor = DatumGetInt64(
					SPI_getbinval(SPI_tuptable->vals[ri],
								  SPI_tuptable->tupdesc, 1, &isnull));

				if (stack_top < MAX_FILTERED_NODES - 1)
				{
					stack_nodes[++stack_top] = neighbor;
					stack_depths[stack_top] = next_depth;
				}
			}
		}

		/* Free depth labels */
		if (depth_labels)
		{
			for (idx = 0; idx < depth_label_count; idx++)
				pfree(depth_labels[idx]);
			pfree(depth_labels);
		}
	}

	/* Cleanup */
	hash_destroy(visited_table);
	pfree(stack_nodes);
	pfree(stack_depths);
	SPI_finish();

	PG_RETURN_VOID();
}

/*
 * ============================================================================
 * Dijkstra with JSONB Path-Based Weight Extraction
 * ============================================================================
 */

/* Priority queue for JSONB weight Dijkstra (same as dijkstra.c) */
typedef struct JWPQNode {
	int32 node_idx;
	float8 distance;
} JWPQNode;

typedef struct JWPriorityQueue {
	JWPQNode *nodes;
	int32 *positions;
	int32 size;
	int32 capacity;
} JWPriorityQueue;

static JWPriorityQueue *
jw_create_pq(int32 capacity)
{
	JWPriorityQueue *pq;
	int i;

	pq = palloc(sizeof(JWPriorityQueue));
	pq->nodes = palloc_extended(capacity * sizeof(JWPQNode), MCXT_ALLOC_HUGE);
	pq->positions = palloc_extended(capacity * sizeof(int32), MCXT_ALLOC_HUGE);
	pq->size = 0;
	pq->capacity = capacity;

	for (i = 0; i < capacity; i++)
		pq->positions[i] = -1;

	return pq;
}

static void
jw_pq_swap(JWPriorityQueue *pq, int32 i, int32 j)
{
	JWPQNode temp;

	pq->positions[pq->nodes[i].node_idx] = j;
	pq->positions[pq->nodes[j].node_idx] = i;

	temp = pq->nodes[i];
	pq->nodes[i] = pq->nodes[j];
	pq->nodes[j] = temp;
}

static void
jw_pq_heapify_up(JWPriorityQueue *pq, int32 idx)
{
	int32 parent;

	while (idx > 0)
	{
		parent = (idx - 1) / 2;
		if (pq->nodes[idx].distance >= pq->nodes[parent].distance)
			break;
		jw_pq_swap(pq, idx, parent);
		idx = parent;
	}
}

static void
jw_pq_heapify_down(JWPriorityQueue *pq, int32 idx)
{
	int32 left, right, smallest;

	while (true)
	{
		left = 2 * idx + 1;
		right = 2 * idx + 2;
		smallest = idx;

		if (left < pq->size && pq->nodes[left].distance < pq->nodes[smallest].distance)
			smallest = left;
		if (right < pq->size && pq->nodes[right].distance < pq->nodes[smallest].distance)
			smallest = right;

		if (smallest == idx)
			break;

		jw_pq_swap(pq, idx, smallest);
		idx = smallest;
	}
}

static void
jw_pq_insert_or_update(JWPriorityQueue *pq, int32 node_idx, float8 distance)
{
	int32 pos = pq->positions[node_idx];

	if (pos == -1)
	{
		pos = pq->size++;
		pq->nodes[pos].node_idx = node_idx;
		pq->nodes[pos].distance = distance;
		pq->positions[node_idx] = pos;
		jw_pq_heapify_up(pq, pos);
	}
	else if (distance < pq->nodes[pos].distance)
	{
		pq->nodes[pos].distance = distance;
		jw_pq_heapify_up(pq, pos);
	}
}

static JWPQNode
jw_pq_extract_min(JWPriorityQueue *pq)
{
	JWPQNode min_node;

	if (pq->size == 0)
		elog(ERROR, "Priority queue is empty");

	min_node = pq->nodes[0];
	pq->positions[min_node.node_idx] = -1;

	pq->size--;
	if (pq->size > 0)
	{
		pq->nodes[0] = pq->nodes[pq->size];
		pq->positions[pq->nodes[0].node_idx] = 0;
		jw_pq_heapify_down(pq, 0);
	}

	return min_node;
}

/* Append one key of a weight path as a SQL literal. */
static void
append_weight_key(StringInfo sql, const char *key)
{
	char	   *quoted = quote_literal_cstr(key);

	appendStringInfoString(sql, quoted);
	pfree(quoted);
}

/*
 * Build a SQL weight expression from a JSONB path.
 *
 * "weight" → COALESCE(weight, 1.0)
 * "cost"   → COALESCE((properties->>'cost')::float8, 1.0)
 * "meta.cost" → COALESCE((properties->'meta'->>'cost')::float8, 1.0)
 *
 * Each key is a SQL literal (quote_literal_cstr), whatever it holds.
 */
static void
build_weight_expression(StringInfo sql, const char *weight_path)
{
	char	   *path_copy;
	char	   *rest;
	char	   *token;
	char	   *next;

	/* Special case: plain "weight" uses the weight column (REAL→float8 cast) */
	if (strcmp(weight_path, "weight") == 0)
	{
		appendStringInfo(sql, "CAST(COALESCE(weight, 1.0) AS DOUBLE PRECISION)");
		return;
	}

	/* properties->'a'->'b'->>'c': every key but the last through ->, the
	 * last through ->> for text */
	appendStringInfoString(sql, "COALESCE((properties");
	path_copy = pstrdup(weight_path);
	rest = path_copy;
	token = strsep(&rest, ".");
	while (token != NULL)
	{
		next = strsep(&rest, ".");
		appendStringInfoString(sql, next != NULL ? "->" : "->>");
		append_weight_key(sql, token);
		token = next;
	}
	appendStringInfoString(sql, ")::float8, 1.0)");
	pfree(path_copy);
}

/*
 * Get weighted neighbors using JSONB property path for weight extraction.
 * A negative weight is an error.
 */
static void
get_jsonb_weighted_neighbors(PdbNbrSource *src, int64 node_id,
							  int64 **neighbors, float8 **weights,
							  int32 *neighbor_count)
{
	int			i;

	/* One keyed read, on the plan the source prepared when it opened */
	*neighbor_count = pdb_nbr_get(src, node_id, neighbors, weights);

	for (i = 0; i < *neighbor_count; i++)
	{
		if ((*weights)[i] < 0.0)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("Dijkstra requires non-negative weights, got %f at edge to node " INT64_FORMAT,
							(*weights)[i], (*neighbors)[i])));
	}
}

/*
 * pdb_dijkstra_jsonb_weight
 *
 * Dijkstra's algorithm with JSONB path-based weight extraction.
 *
 * Parameters:
 *   source_id BIGINT           - Source node ID
 *   weight_path TEXT           - JSONB path for weight (e.g. 'cost', 'meta.travel_time')
 *   node_ids BIGINT[]          - Node subset (NULL = all)
 *   direction TEXT             - 'both', 'outgoing', 'incoming'
 *
 * Returns:
 *   TABLE (node_id BIGINT, distance DOUBLE PRECISION, predecessor BIGINT)
 */
Datum
pdb_dijkstra_jsonb_weight(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id");
	int64 source_id;
	char *weight_path = "weight";
	ArrayType *node_array = NULL;
	int64 *node_ids = NULL;
	int32 node_count;
	char *direction = "both";
	bool outgoing = true;
	bool incoming = true;

	float8 *distances;
	int64 *predecessors;
	JWPriorityQueue *pq;
	PdbNbrSource *src;
	PdbIdIndex *by_id;
	int i;

	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	TupleDesc tupdesc;
	Tuplestorestate *tupstore;
	MemoryContext per_query_ctx;
	MemoryContext oldcontext;

	/* Get parameters */
	source_id = PG_GETARG_INT64(0);

	if (!PG_ARGISNULL(1))
		weight_path = text_to_cstring(PG_GETARG_TEXT_PP(1));

	/* Connect to SPI early */
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	if (!PG_ARGISNULL(2))
	{
		Datum	   *elems;
		bool	   *elem_nulls;

		node_array = PG_GETARG_ARRAYTYPE_P(2);
		if (ARR_ELEMTYPE(node_array) != INT8OID)
			ereport(ERROR,
					(errcode(ERRCODE_DATATYPE_MISMATCH),
					 errmsg("node_ids must be a BIGINT array")));
		deconstruct_array(node_array, INT8OID, sizeof(int64), FLOAT8PASSBYVAL,
						  TYPALIGN_DOUBLE, &elems, &elem_nulls, &node_count);
		node_ids = palloc_extended(Max(node_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
		for (i = 0; i < node_count; i++)
		{
			if (elem_nulls[i])
				ereport(ERROR,
						(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
						 errmsg("node_ids must not contain NULL")));
			node_ids[i] = DatumGetInt64(elems[i]);
		}
	}
	else
	{
		int ret;
		StringInfoData nq;
		int gid = get_current_graph_id();
		initStringInfo(&nq);
		appendStringInfoString(&nq,
		    "SELECT n.node_id FROM pdb_nodes n ");
		pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
		appendStringInfoString(&nq,
		    "ORDER BY n.node_id");
		ret = SPI_execute(nq.data, true, 0);
		pfree(nq.data);
		if (ret != SPI_OK_SELECT)
			elog(ERROR, "Failed to fetch nodes");

		node_count = SPI_processed;
		if (node_count > 0)
		{
			node_ids = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
			for (i = 0; i < node_count; i++)
			{
				bool isnull;
				node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
					SPI_tuptable->tupdesc, 1, &isnull));
			}
		}
	}

	if (node_count == 0)
	{
		SPI_finish();
		PDB_SRF_RETURN_EMPTY();
	}

	/* Get direction */
	if (!PG_ARGISNULL(3))
	{
		direction = pdb_direction_text(PG_GETARG_TEXT_PP(3), PDB_DIRECTION_WORDS_LONG);
		if (strcmp(direction, "outgoing") == 0)
		{
			outgoing = true;
			incoming = false;
		}
		else if (strcmp(direction, "incoming") == 0)
		{
			outgoing = false;
			incoming = true;
		}
		else if (strcmp(direction, "both") != 0)
		{
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
		}
	}

	/* Set up SRF return */
	if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("set-valued function called in context that cannot accept a set")));

	rsinfo->returnMode = SFRM_Materialize;

	per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
	oldcontext = MemoryContextSwitchTo(per_query_ctx);

	tupdesc = CreateTemplateTupleDesc(3);
	TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 2, "distance", FLOAT8OID, -1, 0);
	TupleDescInitEntry(tupdesc, (AttrNumber) 3, "predecessor", INT8OID, -1, 0);

	rsinfo->setDesc = tupdesc;
	tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
	rsinfo->setResult = tupstore;

	MemoryContextSwitchTo(oldcontext);

	/* Initialize distances and predecessors */
	distances = palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
	predecessors = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);

	for (i = 0; i < node_count; i++)
	{
		distances[i] = INFINITY;
		predecessors[i] = -1;
	}

	/* Find source index */
	by_id = pdb_id_index_build(node_ids, node_count);
	{
		int32 source_idx = pdb_id_index_find(by_id, source_id);


		if (source_idx == -1)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("source node " INT64_FORMAT " not found in node set", source_id)));

		distances[source_idx] = 0.0;

		/* Create priority queue */
		pq = jw_create_pq(node_count);
		jw_pq_insert_or_update(pq, source_idx, 0.0);
	}

	/* Dijkstra with JSONB weights: the weight expression is planned once,
	 * in the source's prepared plan, and each settled node is one keyed
	 * read. */
	{
		StringInfoData wexpr;

		initStringInfo(&wexpr);
		build_weight_expression(&wexpr, weight_path);
		src = pdb_nbr_open_weight_expr(pdb_adj_mode(outgoing, incoming), wexpr.data);
		pfree(wexpr.data);
	}
	while (pq->size > 0)
	{
		JWPQNode current;
		int32 current_idx;
		float8 current_dist;
		int64 *neighbors;
		float8 *weights;
		int32 neighbor_count;

		CHECK_FOR_INTERRUPTS();

		current = jw_pq_extract_min(pq);
		current_idx = current.node_idx;
		current_dist = current.distance;

		if (current_dist > distances[current_idx])
			continue;

		get_jsonb_weighted_neighbors(src, node_ids[current_idx],
									  &neighbors, &weights, &neighbor_count);

		for (i = 0; i < neighbor_count; i++)
		{
			int32 neighbor_idx;
			float8 new_dist;
			CHECK_FOR_INTERRUPTS();

			neighbor_idx = pdb_id_index_find(by_id, neighbors[i]);

			if (neighbor_idx == -1)
				continue;

			new_dist = current_dist + weights[i];

			if (new_dist < distances[neighbor_idx])
			{
				distances[neighbor_idx] = new_dist;
				predecessors[neighbor_idx] = node_ids[current_idx];
				jw_pq_insert_or_update(pq, neighbor_idx, new_dist);
			}
		}

		if (neighbors)
			pfree(neighbors);
		if (weights)
			pfree(weights);
	}

	/* Output results */
	for (i = 0; i < node_count; i++)
	{
		Datum values[3];
		bool nulls[3] = {false, false, false};

		values[0] = Int64GetDatum(node_ids[i]);
		values[1] = Float8GetDatum(distances[i]);

		if (predecessors[i] == -1)
			nulls[2] = true;
		else
			values[2] = Int64GetDatum(predecessors[i]);

		tuplestore_putvalues(tupstore, tupdesc, values, nulls);
	}

	/* Cleanup */
	pdb_nbr_close(src);
	pdb_id_index_free(by_id);
	pfree(pq->nodes);
	pfree(pq->positions);
	pfree(pq);
	pfree(distances);
	pfree(predecessors);
	SPI_finish();

	PG_RETURN_VOID();
}
