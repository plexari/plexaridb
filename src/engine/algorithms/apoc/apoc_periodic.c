/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * apoc_periodic.c - APOC periodic/batch execution functions
 *
 * Implements:
 * - apoc.periodic.iterate: Execute action query in batches with parameter
 *   substitution and per-row error isolation via subtransactions.
 *
 * Parameter passing: outer_query column names become $column_name tokens
 * in action_query. E.g., outer returns "id", action uses "$id".
 *
 * Subtransactions: each row's action executes in a subtransaction so that
 * a failure (including nested CALL/procedure errors) doesn't abort the
 * entire batch. Failed rows are counted and their error messages collected.
 */

#include "postgres.h"
#include "funcapi.h"
#include "fmgr.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/fmgrprotos.h"
#include "utils/memutils.h"
#include "access/xact.h"
#include "miscadmin.h"
#include "plexaridb.h"   /* pdb_refuse_sql_text_under_scope */
#include "pdb_error_codes.h"   /* pdb_error_never_swallowed */
#include <time.h>
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(apoc_periodic_iterate);

/* Check if character can continue an identifier */
static bool
is_ident_char(char c)
{
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
		   (c >= '0' && c <= '9') || c == '_';
}

/*
 * Append a JSON-escaped string to buf (without surrounding quotes).
 */
static void
append_json_escaped(StringInfo buf, const char *str)
{
	for (const char *p = str; *p; p++)
	{
		if (*p == '"' || *p == '\\')
			appendStringInfoChar(buf, '\\');
		appendStringInfoChar(buf, *p);
	}
}

/*
 * Substitute $column_name references in action_query with literal values
 * from the current row. Returns a palloc'd string.
 *
 * Columns are matched longest-first to avoid ambiguity (e.g. $id vs $id2).
 * Values are quoted with quote_literal_cstr for safety; NULLs become NULL.
 */
static char *
substitute_row_params(const char *action_query, HeapTuple tuple,
					  TupleDesc tupdesc, int ncols,
					  int *col_order, int *col_name_lens)
{
	StringInfoData buf;
	const char *p = action_query;

	initStringInfo(&buf);

	while (*p)
	{
		CHECK_FOR_INTERRUPTS();
		if (*p == '$')
		{
			bool matched = false;
			int c_idx;

			/* Try columns in longest-name-first order */
			for (c_idx = 0; c_idx < ncols; c_idx++)
			{
				int c = col_order[c_idx];
				const char *colname = NameStr(TupleDescAttr(tupdesc, c)->attname);
				int len = col_name_lens[c_idx];

				if (strncmp(p + 1, colname, len) == 0 &&
					!is_ident_char(p[1 + len]))
				{
					char *val = SPI_getvalue(tuple, tupdesc, c + 1);

					if (val == NULL)
					{
						appendStringInfoString(&buf, "NULL");
					}
					else
					{
						char *quoted = quote_literal_cstr(val);
						appendStringInfoString(&buf, quoted);
						pfree(quoted);
						pfree(val);
					}

					p += 1 + len; /* skip $ + column name */
					matched = true;
					break;
				}
			}

			if (!matched)
			{
				appendStringInfoChar(&buf, *p);
				p++;
			}
		}
		else
		{
			appendStringInfoChar(&buf, *p);
			p++;
		}
	}

	return buf.data;
}

/* Compare column name lengths for qsort (descending) */
typedef struct {
	int index;
	int name_len;
} ColSortEntry;

static int
col_sort_cmp(const void *a, const void *b)
{
	return ((const ColSortEntry *)b)->name_len -
		   ((const ColSortEntry *)a)->name_len;
}

/*
 * apoc_periodic_iterate(outer_query, action_query, config)
 * RETURNS TABLE (batches BIGINT, total BIGINT, errors BIGINT, errorMessages JSONB)
 *
 * Runs outer_query to get rows, then applies action_query to each row.
 * $column_name tokens in action_query are replaced with values from each row.
 *
 * Config: { "batchSize": 1000 }
 *
 * Each row executes in a subtransaction for error isolation, allowing
 * nested procedure calls (CALL), SPI-using functions, and complex queries
 * to fail individually without aborting the entire batch.
 */
Datum
apoc_periodic_iterate(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "outer_query", 1, "action_query");
	char	   *outer_query = text_to_cstring(PG_GETARG_TEXT_PP(0));
	char	   *action_query = text_to_cstring(PG_GETARG_TEXT_PP(1));
	Jsonb	   *config = PG_ARGISNULL(2) ? NULL : PG_GETARG_JSONB_P(2);
	int			batch_size = 1000;
	int64		total_rows = 0;
	int64		total_batches = 0;
	int64		total_errors = 0;
	TupleDesc	result_desc;
	Datum		values[4];
	bool		nulls[4] = {false, false, false, false};
	HeapTuple	result_tuple;
	MemoryContext caller_context = CurrentMemoryContext;
	StringInfoData error_json;
	bool		first_error = true;
	bool		has_params;

	pdb_refuse_sql_text_under_scope("apoc.periodic.iterate");
	initStringInfo(&error_json);
	appendStringInfoChar(&error_json, '[');

	has_params = (strchr(action_query, '$') != NULL);

	/* Extract batchSize from config */
	if (config)
	{
		JsonbValue	key_val,
				   *found;

		key_val.type = jbvString;
		key_val.val.string.val = "batchSize";
		key_val.val.string.len = strlen("batchSize");
		found = findJsonbValueFromContainer(&config->root, JB_FOBJECT, &key_val);
		if (found && found->type == jbvNumeric)
		{
			batch_size = DatumGetInt32(DirectFunctionCall1(numeric_int4,
					NumericGetDatum(found->val.numeric)));
			if (batch_size < 1)
				batch_size = 1;
		}
	}

	SPI_connect();

	/* Execute the outer query to get rows */
	if (SPI_execute(outer_query, true, 0) == SPI_OK_SELECT && SPI_processed > 0)
	{
		int			total = (int) SPI_processed;
		int			processed = 0;
		TupleDesc	outer_desc;
		HeapTuple  *saved_tuples;
		int			ncols;
		int		   *col_order = NULL;
		int		   *col_name_lens = NULL;

		/*
		 * Save outer query results in caller's memory context.
		 * SPI_execute below will clobber SPI_tuptable.
		 */
		{
			MemoryContext oldcxt = MemoryContextSwitchTo(caller_context);

			outer_desc = CreateTupleDescCopy(SPI_tuptable->tupdesc);
			ncols = outer_desc->natts;
			saved_tuples = palloc_extended(total * sizeof(HeapTuple), MCXT_ALLOC_HUGE);
			for (int i = 0; i < total; i++)
				saved_tuples[i] = SPI_copytuple(SPI_tuptable->vals[i]);

			/* Build column sort order (longest name first) for substitution */
			if (has_params && ncols > 0)
			{
				ColSortEntry *entries = palloc_extended(ncols * sizeof(ColSortEntry), MCXT_ALLOC_HUGE);

				col_order = palloc_extended(ncols * sizeof(int), MCXT_ALLOC_HUGE);
				col_name_lens = palloc_extended(ncols * sizeof(int), MCXT_ALLOC_HUGE);

				for (int c = 0; c < ncols; c++)
				{
					entries[c].index = c;
					entries[c].name_len = strlen(NameStr(TupleDescAttr(outer_desc, c)->attname));
				}
				qsort(entries, ncols, sizeof(ColSortEntry), col_sort_cmp);
				for (int c = 0; c < ncols; c++)
				{
					col_order[c] = entries[c].index;
					col_name_lens[c] = entries[c].name_len;
				}
				pfree(entries);
			}

			MemoryContextSwitchTo(oldcxt);
		}

		total_rows = total;

		/* Process rows in batches */
		while (processed < total)
		{
			int			batch_end = processed + batch_size;

			if (batch_end > total)
				batch_end = total;

			for (int i = processed; i < batch_end; i++)
			{
				char	   *exec_query;
				MemoryContext before_subxact;
				ResourceOwner before_owner;

				CHECK_FOR_INTERRUPTS();

				/* Build query with parameter substitution if needed */
				if (has_params)
				{
					exec_query = substitute_row_params(action_query,
													   saved_tuples[i],
													   outer_desc, ncols,
													   col_order,
													   col_name_lens);
				}
				else
				{
					exec_query = action_query;
				}

				/*
				 * Execute in a subtransaction for error isolation.
				 * This allows nested CALL/procedure invocations and
				 * SPI-using functions to fail without aborting the batch.
				 */
				before_subxact = CurrentMemoryContext;
				before_owner = CurrentResourceOwner;

				BeginInternalSubTransaction(NULL);
				/* Restore memory context — subtransaction changes it */
				MemoryContextSwitchTo(before_subxact);

				PG_TRY();
				{
					int ret = SPI_execute(exec_query, false, 0);

					if (ret < 0)
					{
						total_errors++;
						MemoryContextSwitchTo(caller_context);
						if (!first_error)
							appendStringInfoChar(&error_json, ',');
						appendStringInfo(&error_json, "\"SPI error %d\"", ret);
						first_error = false;
						MemoryContextSwitchTo(before_subxact);
					}

					ReleaseCurrentSubTransaction();
					MemoryContextSwitchTo(before_subxact);
					CurrentResourceOwner = before_owner;
				}
				PG_CATCH();
				{
					ErrorData  *edata;

					MemoryContextSwitchTo(caller_context);
					edata = CopyErrorData();
					FlushErrorState();

					RollbackAndReleaseCurrentSubTransaction();
					MemoryContextSwitchTo(caller_context);
					CurrentResourceOwner = before_owner;

					/* A privilege refusal or a cancel is re-raised and ends
					 * the loop; it never counts as one failed row. */
					if (pdb_error_never_swallowed(edata->sqlerrcode))
						ReThrowError(edata);

					total_errors++;
					if (!first_error)
						appendStringInfoChar(&error_json, ',');
					appendStringInfoChar(&error_json, '"');
					append_json_escaped(&error_json,
										edata->message ? edata->message : "unknown error");
					appendStringInfoChar(&error_json, '"');
					first_error = false;

					FreeErrorData(edata);
				}
				PG_END_TRY();

				if (has_params && exec_query != action_query)
					pfree(exec_query);
			}

			total_batches++;
			processed = batch_end;
		}

		pfree(saved_tuples);
		FreeTupleDesc(outer_desc);
	}

	SPI_finish();

	appendStringInfoChar(&error_json, ']');

	/* Build result tuple */
	if (get_call_result_type(fcinfo, NULL, &result_desc) != TYPEFUNC_COMPOSITE)
		ereport(ERROR, (errmsg("return type must be a row type")));
	result_desc = BlessTupleDesc(result_desc);

	values[0] = Int64GetDatum(total_batches);
	values[1] = Int64GetDatum(total_rows);
	values[2] = Int64GetDatum(total_errors);
	values[3] = DirectFunctionCall1(jsonb_in, CStringGetDatum(error_json.data));

	result_tuple = heap_form_tuple(result_desc, values, nulls);
	PG_RETURN_DATUM(HeapTupleGetDatum(result_tuple));
}

PG_FUNCTION_INFO_V1(apoc_periodic_commit);

/*
 * apoc_periodic_commit(statement, config)
 * RETURNS TABLE (updates BIGINT, executions BIGINT, runtime FLOAT8,
 *                batches BIGINT, failedBatches BIGINT, batchErrors JSONB)
 *
 * Repeatedly executes `statement` until it returns 0 rows (or a single-column
 * result with value 0). This implements the "batch-until-zero" pattern for
 * large-scale data mutations.
 *
 * The statement must self-limit via a subquery with LIMIT to control batch size:
 *
 *   UPDATE pdb_nodes SET properties = properties || '{"done":true}'
 *   WHERE node_id IN (
 *     SELECT node_id FROM pdb_nodes WHERE NOT (properties ? 'done') LIMIT 1000
 *   )
 *
 * Or via CTE returning a count:
 *   WITH batch AS (
 *     DELETE FROM temp_queue ORDER BY id LIMIT 500 RETURNING 1
 *   ) SELECT count(*)::bigint FROM batch
 *
 * Config: {} (reserved for future options)
 * Safety: max 100,000 iterations to prevent infinite loops.
 */
Datum
apoc_periodic_commit(PG_FUNCTION_ARGS)
{
	char	   *statement = text_to_cstring(PG_GETARG_TEXT_PP(0));
	int64		total_updates = 0;
	int64		total_executions = 0;
	int64		total_batches = 0;
	int64		failed_batches = 0;
	TupleDesc	result_desc;
	Datum		values[6];
	bool		nulls[6] = {false, false, false, false, false, false};
	HeapTuple	result_tuple;
	MemoryContext caller_context = CurrentMemoryContext;
	StringInfoData error_json;
	bool		first_error = true;
	struct timespec start_time, end_time;
	int			max_iterations = 100000;

	/* config arg (index 1) reserved for future use */

	pdb_refuse_sql_text_under_scope("apoc.periodic.commit");
	initStringInfo(&error_json);
	appendStringInfoChar(&error_json, '[');

	clock_gettime(CLOCK_MONOTONIC, &start_time);

	SPI_connect();

	/* Loop: execute statement until it returns 0 affected rows */
	for (;;)
	{
		MemoryContext before_subxact;
		ResourceOwner before_owner;
		int64		batch_affected = 0;
		bool		batch_failed = false;

		CHECK_FOR_INTERRUPTS();

		if (total_executions >= max_iterations)
		{
			elog(WARNING, "apoc_periodic_commit: hit max iteration limit (%d)", max_iterations);
			break;
		}

		before_subxact = CurrentMemoryContext;
		before_owner = CurrentResourceOwner;

		BeginInternalSubTransaction(NULL);
		MemoryContextSwitchTo(before_subxact);

		PG_TRY();
		{
			int ret = SPI_execute(statement, false, 0);

			if (ret < 0)
			{
				batch_failed = true;
			}
			else if (ret == SPI_OK_SELECT)
			{
				/*
				 * SELECT mode: check if first column of first row is 0.
				 * This handles "RETURN count(*)" style queries.
				 */
				if (SPI_processed == 0)
				{
					batch_affected = 0;
				}
				else if (SPI_tuptable && SPI_tuptable->tupdesc->natts >= 1)
				{
					bool		isnull;
					Datum		val;

					val = SPI_getbinval(SPI_tuptable->vals[0],
										SPI_tuptable->tupdesc, 1, &isnull);
					if (isnull)
						batch_affected = 0;
					else
						batch_affected = DatumGetInt64(val);
				}
			}
			else
			{
				/* DML mode: use SPI_processed (rows affected by UPDATE/DELETE) */
				batch_affected = (int64) SPI_processed;
			}

			ReleaseCurrentSubTransaction();
			MemoryContextSwitchTo(before_subxact);
			CurrentResourceOwner = before_owner;
		}
		PG_CATCH();
		{
			ErrorData  *edata;

			MemoryContextSwitchTo(caller_context);
			edata = CopyErrorData();
			FlushErrorState();

			RollbackAndReleaseCurrentSubTransaction();
			MemoryContextSwitchTo(caller_context);
			CurrentResourceOwner = before_owner;

			/* A privilege refusal or a cancel is re-raised and ends the
			 * loop; it never counts as one failed batch. */
			if (pdb_error_never_swallowed(edata->sqlerrcode))
				ReThrowError(edata);

			batch_failed = true;
			if (!first_error)
				appendStringInfoChar(&error_json, ',');
			appendStringInfoChar(&error_json, '"');
			append_json_escaped(&error_json,
								edata->message ? edata->message : "unknown error");
			appendStringInfoChar(&error_json, '"');
			first_error = false;

			FreeErrorData(edata);
		}
		PG_END_TRY();

		total_executions++;

		if (batch_failed)
		{
			failed_batches++;
			break; /* Stop on error — no point retrying the same statement */
		}

		total_updates += batch_affected;
		total_batches++;

		if (batch_affected == 0)
			break; /* Done — no more rows to process */
	}

	SPI_finish();

	clock_gettime(CLOCK_MONOTONIC, &end_time);
	double runtime = (end_time.tv_sec - start_time.tv_sec) +
					 (end_time.tv_nsec - start_time.tv_nsec) / 1e9;

	appendStringInfoChar(&error_json, ']');

	/* Build result tuple */
	if (get_call_result_type(fcinfo, NULL, &result_desc) != TYPEFUNC_COMPOSITE)
		ereport(ERROR, (errmsg("return type must be a row type")));
	result_desc = BlessTupleDesc(result_desc);

	values[0] = Int64GetDatum(total_updates);
	values[1] = Int64GetDatum(total_executions);
	values[2] = Float8GetDatum(runtime);
	values[3] = Int64GetDatum(total_batches);
	values[4] = Int64GetDatum(failed_batches);
	values[5] = DirectFunctionCall1(jsonb_in, CStringGetDatum(error_json.data));

	result_tuple = heap_form_tuple(result_desc, values, nulls);
	PG_RETURN_DATUM(HeapTupleGetDatum(result_tuple));
}
