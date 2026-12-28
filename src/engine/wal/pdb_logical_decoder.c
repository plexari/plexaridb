/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_logical_decoder.c — PlexariDB logical decoding output plugin
 *
 * The plugin turns committed row changes into a stream of JSON lines, so
 * a mapped graph can follow its source tables without triggers on
 * them.  PostgreSQL calls the callbacks below as it decodes WAL for a
 * slot created with this plugin (pdb_logical); the WAL apply worker
 * (pdb_wal_apply_worker.c) reads the slot and applies the changes.
 *
 * Why a decoder plus a background worker, rather than a decoder that
 * applies the changes itself: decoding callbacks run in a walsender, or
 * in the backend that consumes the slot, under a historic catalog
 * snapshot.  SPI cannot run there, since its own snapshot handling
 * conflicts with the decoder's, so an INSERT into pdb_mapped_change_log
 * from a callback fails.  The work splits in two:
 *   - The decoder (this file) writes one JSON line per event: a begin, a
 *     commit, or a row change with its action, schema, table, table OID
 *     and every column of the row.  It runs no SPI and reads the catalogs
 *     only through syscache lookups that are safe in decoding
 *     (get_namespace_name, getTypeOutputInfo).
 *   - The WAL apply worker reads the slot, matches each change to its
 *     mapping through SPI in an ordinary backend, writes the change log,
 *     and refreshes the graphs.
 *
 * Reference: PG docs / "Logical Decoding Output Plugins"
 *   https://www.postgresql.org/docs/16/logicaldecoding-output-plugin.html
 */

#include "postgres.h"

#include "access/htup_details.h"
#include "access/relation.h"

/*
 * PG version compatibility for ReorderBufferChange tuple access.
 *
 * PG15-16: change->data.tp.newtuple is `ReorderBufferTupleBuf *` — wrapper
 *          with an embedded HeapTupleData; deref with `->tuple`.
 * PG17+:   PostgreSQL 17 commit ce6a71fa53 collapsed the wrapper; the field
 *          is now `HeapTuple` directly. No `->tuple` member.
 *
 * PDB_TUPLE_FROM_CHANGE returns a HeapTuple (a pointer to HeapTupleData)
 * for either form, so the callers read the same on every version.
 */
#if PG_VERSION_NUM >= 170000
#define PDB_TUPLE_FROM_CHANGE(p) ((p) ? (p) : NULL)
#else
#define PDB_TUPLE_FROM_CHANGE(p) ((p) ? &((p)->tuple) : NULL)
#endif
#include "access/xact.h"
#include "catalog/pg_class.h"
#include "catalog/pg_namespace.h"
#include "replication/logical.h"
#include "replication/output_plugin.h"
#include "replication/reorderbuffer.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"

/* No PG_MODULE_MAGIC here — built into plexaridb.so which already has one. */

/* Forward declarations */
static void pdb_decoder_startup(LogicalDecodingContext *ctx,
                                OutputPluginOptions *opt,
                                bool is_init);
static void pdb_decoder_begin_txn(LogicalDecodingContext *ctx,
                                  ReorderBufferTXN *txn);
static void pdb_decoder_change(LogicalDecodingContext *ctx,
                               ReorderBufferTXN *txn,
                               Relation rel,
                               ReorderBufferChange *change);
static void pdb_decoder_commit_txn(LogicalDecodingContext *ctx,
                                   ReorderBufferTXN *txn,
                                   XLogRecPtr commit_lsn);
static void pdb_decoder_shutdown(LogicalDecodingContext *ctx);

typedef struct
{
    int64 changes_seen;
    int64 commits_seen;
} PDBDecoderState;

/* ============================================================================
 * Row extraction: emit a JSON object with every column of the row and its
 * value as text.  The consumer joins the change to
 * pdb_mapped_graph_mappings to find the graph and the row's source key.
 *
 * Why ALL columns of the table are emitted (not just the key): the decoder
 * doesn't know which columns are id_columns for a given mapping. Different
 * mappings could register different sets of columns. Emitting them all lets
 * the consumer pick. The cost is one OidOutputFunctionCall per column —
 * fine for typical OLTP table widths.
 * ============================================================================ */

/* Append a JSON-escaped string to buf */
static void
append_json_string(StringInfo buf, const char *s)
{
    appendStringInfoChar(buf, '"');
    while (*s)
    {
        switch (*s)
        {
            case '"':  appendStringInfoString(buf, "\\\""); break;
            case '\\': appendStringInfoString(buf, "\\\\"); break;
            case '\n': appendStringInfoString(buf, "\\n");  break;
            case '\r': appendStringInfoString(buf, "\\r");  break;
            case '\t': appendStringInfoString(buf, "\\t");  break;
            default:
                if ((unsigned char) *s < 0x20)
                    appendStringInfo(buf, "\\u%04x", (unsigned char) *s);
                else
                    appendStringInfoChar(buf, *s);
        }
        s++;
    }
    appendStringInfoChar(buf, '"');
}

/* Emit the columns of a HeapTuple as a JSON object.
 * Skips dropped columns. System columns are not included.
 * Output: {"col1":"val1","col2":"val2",...}
 *
 * An UPDATE that leaves a value stored out of line (TOAST) unchanged
 * writes no copy of it to the WAL: the new tuple holds only a pointer to
 * the old chunks, which decoding cannot read (the fetch fails, and every
 * later read of the slot fails with it).  Such a column is left out of the
 * object, as test_decoding marks it unchanged; a consumer that needs it
 * reads the row from the table.
 */
static void
emit_tuple_as_json(StringInfo out, Relation rel, HeapTuple tuple)
{
    TupleDesc   tupdesc = RelationGetDescr(rel);
    int         i;
    bool        first = true;

    appendStringInfoChar(out, '{');

    for (i = 0; i < tupdesc->natts; i++)
    {
        Form_pg_attribute attr = TupleDescAttr(tupdesc, i);
        Datum       d;
        bool        isnull;
        Oid         typoutput;
        bool        typvarlena;

        if (attr->attisdropped || attr->attnum < 0)
            continue;

        d = heap_getattr(tuple, attr->attnum, tupdesc, &isnull);
        if (!isnull && attr->attlen == -1 &&
            VARATT_IS_EXTERNAL_ONDISK(DatumGetPointer(d)))
            continue;

        if (!first)
            appendStringInfoChar(out, ',');
        first = false;

        append_json_string(out, NameStr(attr->attname));
        appendStringInfoChar(out, ':');

        if (isnull)
        {
            appendStringInfoString(out, "null");
        }
        else
        {
            char *val;
            getTypeOutputInfo(attr->atttypid, &typoutput, &typvarlena);
            val = OidOutputFunctionCall(typoutput, d);
            append_json_string(out, val);
        }
    }

    appendStringInfoChar(out, '}');
}

/* ============================================================================
 * Plugin entry point
 * ============================================================================ */

void
_PG_output_plugin_init(OutputPluginCallbacks *cb)
{
    AssertVariableIsOfType(&_PG_output_plugin_init, LogicalOutputPluginInit);

    cb->startup_cb        = pdb_decoder_startup;
    cb->begin_cb          = pdb_decoder_begin_txn;
    cb->change_cb         = pdb_decoder_change;
    cb->commit_cb         = pdb_decoder_commit_txn;
    cb->shutdown_cb       = pdb_decoder_shutdown;

    cb->filter_by_origin_cb = NULL;
    cb->message_cb          = NULL;
    cb->truncate_cb         = NULL;
}

/* ============================================================================
 * Callbacks.  They run no SPI: only syscache lookups that are safe in
 * decoding (get_namespace_name, getTypeOutputInfo) and
 * OutputPluginPrepareWrite/OutputPluginWrite.
 * ============================================================================ */

static void
pdb_decoder_startup(LogicalDecodingContext *ctx,
                    OutputPluginOptions *opt,
                    bool is_init)
{
    PDBDecoderState *state = palloc0(sizeof(PDBDecoderState));

    ctx->output_plugin_private = state;

    opt->output_type   = OUTPUT_PLUGIN_TEXTUAL_OUTPUT;
    opt->receive_rewrites = false;

    elog(DEBUG1, "pdb_logical_decoder: startup (is_init=%s)",
         is_init ? "true" : "false");
}

static void
pdb_decoder_begin_txn(LogicalDecodingContext *ctx, ReorderBufferTXN *txn)
{
    OutputPluginPrepareWrite(ctx, true);
    appendStringInfo(ctx->out, "{\"event\":\"begin\",\"xid\":%u}",
                     txn->xid);
    OutputPluginWrite(ctx, true);
}

static void
pdb_decoder_change(LogicalDecodingContext *ctx,
                   ReorderBufferTXN *txn,
                   Relation rel,
                   ReorderBufferChange *change)
{
    PDBDecoderState *state = (PDBDecoderState *) ctx->output_plugin_private;
    char        op = '?';
    HeapTuple   tuple = NULL;
    const char *nsp;
    const char *relname;

    state->changes_seen++;

    switch (change->action)
    {
        case REORDER_BUFFER_CHANGE_INSERT:
            op = 'I';
            tuple = PDB_TUPLE_FROM_CHANGE(change->data.tp.newtuple);
            break;
        case REORDER_BUFFER_CHANGE_UPDATE:
            op = 'U';
            tuple = PDB_TUPLE_FROM_CHANGE(change->data.tp.newtuple);
            break;
        case REORDER_BUFFER_CHANGE_DELETE:
            op = 'D';
            tuple = PDB_TUPLE_FROM_CHANGE(change->data.tp.oldtuple);
            break;
        default:
            return;
    }

    if (tuple == NULL)
    {
        /* No tuple: typically a DELETE from a table whose replica identity
         * carries no old row (REPLICA IDENTITY NOTHING, or DEFAULT without
         * a primary key).  The change is still emitted, with "row": null;
         * pdb_wal_apply_worker.c decides what a change without a row logs. */
    }

    nsp = get_namespace_name(RelationGetNamespace(rel));
    relname = RelationGetRelationName(rel);

    OutputPluginPrepareWrite(ctx, true);
    appendStringInfoChar(ctx->out, '{');
    appendStringInfoString(ctx->out, "\"event\":\"change\",");
    appendStringInfo(ctx->out, "\"action\":\"%c\",", op);
    appendStringInfoString(ctx->out, "\"schema\":");
    append_json_string(ctx->out, nsp ? nsp : "?");
    appendStringInfoString(ctx->out, ",\"table\":");
    append_json_string(ctx->out, relname);
    /* The table's OID: a consumer matches the change to its mapping by
     * this, since the name is whatever the table is called now. */
    appendStringInfo(ctx->out, ",\"relid\":%u", RelationGetRelid(rel));
    appendStringInfoString(ctx->out, ",\"row\":");
    if (tuple)
        emit_tuple_as_json(ctx->out, rel, tuple);
    else
        appendStringInfoString(ctx->out, "null");
    appendStringInfoChar(ctx->out, '}');
    OutputPluginWrite(ctx, true);
}

static void
pdb_decoder_commit_txn(LogicalDecodingContext *ctx,
                       ReorderBufferTXN *txn,
                       XLogRecPtr commit_lsn)
{
    PDBDecoderState *state = (PDBDecoderState *) ctx->output_plugin_private;

    state->commits_seen++;

    OutputPluginPrepareWrite(ctx, true);
    appendStringInfo(ctx->out,
        "{\"event\":\"commit\",\"xid\":%u,\"lsn\":\"%X/%X\"}",
        txn->xid,
        LSN_FORMAT_ARGS(commit_lsn));
    OutputPluginWrite(ctx, true);
}

static void
pdb_decoder_shutdown(LogicalDecodingContext *ctx)
{
    PDBDecoderState *state = (PDBDecoderState *) ctx->output_plugin_private;

    elog(DEBUG1,
         "pdb_logical_decoder: shutdown (session totals: "
         "%ld changes / %ld commits)",
         (long)state->changes_seen, (long)state->commits_seen);

    pfree(state);
}
