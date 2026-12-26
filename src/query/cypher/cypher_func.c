/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_func.c - Built-in Cypher function implementations
 *
 * Implements scalar functions (id, labels, type, toLower, size, etc.)
 * and aggregation state management (count, sum, avg, min, max, collect).
 */

#include "postgres.h"
#include "utils/builtins.h"
#include "utils/json.h"
#include "utils/jsonb.h"
#include "utils/numeric.h"
#include "common/int.h"
#include "utils/memutils.h"
#include "utils/timestamp.h"
#include "utils/datum.h"
#include "mb/pg_wchar.h"
#include "utils/formatting.h"
#include "catalog/pg_collation_d.h"

#include "executor/spi.h"
#include "access/xact.h"
#include "catalog/pg_language.h"
#include "catalog/pg_proc.h"
#include "nodes/makefuncs.h"
#include "parser/parse_func.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"
#include "utils/catcache.h"      /* the scope gate: every overload of a name */
#include "utils/acl.h"           /* the readers: SELECT on the store source tables */
#include "utils/array.h"
#include "commands/proclang.h"   /* get_language_oid */
#include "catalog/pg_type.h"
#include "utils/resowner.h"
#include "miscadmin.h"
#include "utils/hsearch.h"
#include "common/hashfn.h"

#include "lib/stringinfo.h"

#include "cypher_ast.h"
#include "cypher_plan.h"
#include "cypher_exec.h"
#include "plexaridb.h"
#include "cypher_exec_helpers.h"
#include "pdb_error_codes.h"

#include <string.h>
#include <ctype.h>
#include <math.h>
#include <limits.h>

/* External: apoc_coll_flatten from apoc/apoc_coll.c */
extern Datum apoc_coll_flatten(PG_FUNCTION_ARGS);

/* Window function support: static context pointer for single-threaded PG backend */
static CypherExecContext *window_ctx = NULL;
/* Current execution context — set just before each cypher_call_func invocation
 * so func_* bodies can consult per-query state (e.g., deleted-entity
 * tombstones) without threading ctx through every signature.  Stack-saved
 * by cypher_call_func to handle nested expression evaluation correctly. */
static CypherExecContext *current_func_ctx = NULL;

void
cypher_set_window_context(CypherExecContext *ctx)
{
    window_ctx = ctx;
}

CypherExecContext *
cypher_get_window_context(void)
{
    return window_ctx;
}

void
cypher_set_current_func_context(CypherExecContext *ctx)
{
    current_func_ctx = ctx;
}

CypherExecContext *
cypher_get_current_func_context(void)
{
    return current_func_ctx;
}

/* The statement's context for a function that reads the graph by ids it
 * was given (they can come from a map, not a scoped read).  Outside a
 * statement there is none, and that is refused while any scoping setting
 * is set: the read would apply none of them. */
static CypherExecContext *
func_scope_context(const char *fn)
{
    CypherExecContext *ctx = current_func_ctx;

    if (ctx == NULL && cypher_exec_scope_settings_set())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("%s ran outside a statement while a scoping setting is set",
                        fn)));
    return ctx;
}
#include <stdlib.h>   /* random() — available on all PG versions */

/* GUC variables from plexaridb.c */
extern int plexaridb_cypher_max_expansion_depth;
extern int plexaridb_cypher_max_list_size;
extern int plexaridb_max_memory_mb;
extern int plexaridb_cypher_max_visited_nodes;
extern int plexaridb_cypher_max_datum_size_mb;

/* Forward declarations for list conversion helpers */
static Datum func_toboolean(Datum *args, bool *arg_nulls, int nargs);
static Datum func_tobooleanornull(Datum *args, bool *arg_nulls, int nargs);
static bool jsonb_datum_is_integer(Datum val);

/* From cypher_expr.c — classifies a Cypher value as
 * "NULL"/"BOOLEAN"/"NUMBER"/"STRING"/"LIST"/"MAP"/"NODE"/"RELATIONSHIP". */
extern const char *cypher_jsonb_type_name(Datum jb_datum);

/* True when the Cypher type bucket is one of LIST/MAP/NODE/RELATIONSHIP/PATH —
 * complex types that are universally invalid as input to toX() conversions. */
static inline bool
cypher_jsonb_is_complex_or_graph(Datum jb_datum)
{
    const char *t;
    if (DatumGetPointer(jb_datum) == NULL)
        return false;
    t = cypher_jsonb_type_name(jb_datum);
    return (strcmp(t, "LIST") == 0 ||
            strcmp(t, "MAP") == 0 ||
            strcmp(t, "NODE") == 0 ||
            strcmp(t, "RELATIONSHIP") == 0 ||
            strcmp(t, "PATH") == 0);
}

/* Julian-day-number helpers — used by temporal arithmetic and accessors.
 * Defined alongside cypher_temporal_add but forward-declared so the
 * date.truncate week branch and epoch accessors above can reach them. */
static int64 ymd_to_jdn(int y, int m, int d);
static Datum make_temporal_duration(int years, int months, int days,
                                    int hours, int minutes, int seconds);
static void jdn_to_ymd(int64 jdn, int *y, int *m, int *d);

/* Temporal map resolvers — forward decls so func_date / func_datetime /
 * func_localdatetime can call them.  Definitions live just below
 * func_date, near the date-construction logic they share. */
static void resolve_date_from_map(Datum map_d,
                                   int *out_year, int *out_month, int *out_day);

/* Normalize a compressed ISO 8601 datetime/time string into the
 * canonical form PG's timestamp parser accepts.  Handles:
 *
 *   - "YYYY"               -> "YYYY-01-01"      (year only)
 *   - "YYYYDDD"            -> "YYYY-MM-DD" via ordinal day 1..366
 *   - "YYYY-Www-d"         -> "YYYY-MM-DD" via ISO week
 *   - "YYYY-Www"           -> "YYYY-MM-DD" via ISO week (Monday)
 *   - "YYYYMMDD"           -> "YYYY-MM-DD"
 *   - "<date>THHMMSS"      -> "<date>THH:MM:SS"
 *   - "<date>THHMM"        -> "<date>THH:MM"
 *   - "<date>THH"          -> "<date>THH:00"
 *
 * out_buf must be at least 64 bytes.  Returns true on success and
 * writes to out_buf; returns false if the input doesn't look like a
 * Cypher temporal literal (caller falls back to PG's stricter parser).
 */
static bool cypher_normalize_iso_datetime(const char *src, int src_len,
                                          char *out_buf, int out_cap);
static void resolve_time_from_map_full(Datum map_d,
                                   int *out_hour, int *out_minute, int *out_second,
                                   int64 *out_nanosecond, char **out_timezone);

static Datum func_tointeger(Datum *args, bool *arg_nulls, int nargs);
static Datum func_tofloat(Datum *args, bool *arg_nulls, int nargs);
static Datum func_tointegerornull(Datum *args, bool *arg_nulls, int nargs);
static Datum to_integer(Datum *args, bool *arg_nulls, int nargs, bool raise_range);
static Datum func_tofloatornull(Datum *args, bool *arg_nulls, int nargs);
static Datum func_tostring(Datum *args, bool *arg_nulls, int nargs);
static int temporal_get_int_field(Datum map, const char *field, int default_val);

/* ============================================================================
 * Scalar Function Implementations
 * ============================================================================ */

/* id(node_or_edge) -> integer */
static Datum
func_id(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    return cypher_jsonb_get_field(args[0], PDB_KEY_SYS_ID);
}

/* Check whether the entity passed to a function has been DELETEd in
 * this query; if so, raise EntityNotFound (DeletedEntityAccess).
 * is_node=true checks the node tombstone set, false checks edges. */
static void
check_deleted_entity_access(Datum entity, bool is_node, const char *func_label)
{
    CypherExecContext *ctx;
    Datum id_datum;
    int64 entity_id;
    bool deleted;

    ctx = cypher_get_current_func_context();
    if (ctx == NULL || !ctx->check_deleted_access)
        return;

    id_datum = cypher_jsonb_get_field(entity, PDB_KEY_SYS_ID);
    if (DatumGetPointer(id_datum) == NULL)
        return;
    entity_id = cypher_jsonb_to_int64(id_datum);

    if (is_node)
        deleted = cypher_deleted_set_contains_node(&ctx->deleted, entity_id);
    else
        deleted = cypher_deleted_set_contains_edge(&ctx->deleted, entity_id);

    if (deleted)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("EntityNotFound: DeletedEntityAccess — %s() called "
                        "on deleted %s %ld",
                        func_label,
                        is_node ? "node" : "relationship",
                        (long) entity_id),
                 PDB_ERRDETAIL("PDB.EntityNotFound.DeletedEntityAccess")));
}

/* labels(node) -> list of strings */
static Datum
func_labels(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* Per Cypher spec labels() requires a NODE.  Anything else is a
     * runtime TypeError InvalidArgumentValue. */
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "NODE") != 0 && strcmp(tn, "NULL") != 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "labels() requires a NODE, got %s", tn),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
        }
    }

    check_deleted_entity_access(args[0], true, "labels");

    {
        Datum field = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_LABELS);
        if (DatumGetPointer(field) != NULL)
            return field;
    }

    return cypher_make_jsonb_null();
}

/* label(node) -> first label as string (convenience alias for head(labels(n))) */
static Datum
func_label(Datum *args, bool *arg_nulls, int nargs)
{
    Datum labels_val;
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken tok;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    labels_val = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_LABELS);
    if (DatumGetPointer(labels_val) == NULL)
        return cypher_make_jsonb_null();

    /* Extract first element from the labels array */
    jb = DatumGetJsonbP(labels_val);
    if (!JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((tok = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
    {
        if (tok == WJB_ELEM)
        {
            /* A node's labels are strings; a map a caller built may hold
             * anything under the same key, and has no label then. */
            if (v.type != jbvString)
                return cypher_make_jsonb_null();
            return cypher_make_jsonb_string(pnstrdup(v.val.string.val, v.val.string.len));
        }
    }

    return cypher_make_jsonb_null();
}

/* type(relationship) -> string; type(rel_list) -> list of strings */
static Datum
func_type(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* Per Cypher spec, type() requires a RELATIONSHIP (or a list of
     * relationships).  Anything else — number, boolean, string, plain
     * map, node — is a runtime TypeError InvalidArgumentValue. */
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "RELATIONSHIP") != 0 &&
            strcmp(tn, "LIST")         != 0 &&
            strcmp(tn, "NULL")         != 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "type() requires a RELATIONSHIP, got %s",
                            tn),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
        }
    }

    jb = DatumGetJsonbP(args[0]);

    /* If argument is a list (e.g. from variable-length path [e*..2]),
     * apply type() element-wise and return a list of type strings.
     * Empty list — and non-relationship elements — are TypeError per
     * Cypher spec (Graph4 [6]: type([]) is invalid). */
    if (JsonContainerIsArray(&jb->root))
    {
        JsonbIterator      *it;
        JsonbValue          elem;
        JsonbIteratorToken   tok;
        JsonbParseState    *state = NULL;
        JsonbValue         *result;
        JsonbValue          type_key;
        int                 elem_count = 0;

        type_key.type = jbvString;
        type_key.val.string.val = PDB_KEY_SYS_TYPE;
        type_key.val.string.len = 5;

        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

        it = JsonbIteratorInit(&jb->root);
        while ((tok = JsonbIteratorNext(&it, &elem, true)) != WJB_DONE)
        {
            if (tok == WJB_ELEM)
            {
                elem_count++;
                if (elem.type == jbvBinary)
                {
                    /* Each element should be a relationship — verify
                     * it has _type field. */
                    JsonbValue *found = findJsonbValueFromContainer(
                        elem.val.binary.data, JB_FOBJECT, &type_key);
                    if (found != NULL && found->type == jbvString)
                        pushJsonbValue(&state, WJB_ELEM, found);
                    else
                        ereport(ERROR,
                                (errcode(ERRCODE_DATATYPE_MISMATCH),
                                 errmsg("TypeError: InvalidArgumentValue "
                                        "— type() requires a RELATIONSHIP, "
                                        "got list element with no _type"),
                                 PDB_ERRDETAIL(
                                    "PDB.TypeError.InvalidArgumentValue")));
                }
                else if (elem.type == jbvNull)
                {
                    JsonbValue null_val;
                    null_val.type = jbvNull;
                    pushJsonbValue(&state, WJB_ELEM, &null_val);
                }
                else
                {
                    /* Scalar element (number/string/bool) — not a rel */
                    ereport(ERROR,
                            (errcode(ERRCODE_DATATYPE_MISMATCH),
                             errmsg("TypeError: InvalidArgumentValue — "
                                    "type() requires a RELATIONSHIP, "
                                    "got scalar list element"),
                             PDB_ERRDETAIL(
                                "PDB.TypeError.InvalidArgumentValue")));
                }
            }
        }

        if (elem_count == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "type() requires a RELATIONSHIP, got empty list"),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));

        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    return cypher_jsonb_get_field(args[0], PDB_KEY_SYS_TYPE);
}

/* exists(expr) -> boolean: true if value is not null */
static Datum
func_exists(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_bool(false);

    if (cypher_jsonb_is_null_value(args[0]))
        return cypher_make_jsonb_bool(false);

    return cypher_make_jsonb_bool(true);
}

/* keys() and values() take a map, a node or a relationship; a path is a
 * type error (as in Neo4j), never the keys of its internal wrapper. */
static void
keys_values_reject_path(const char *fn)
{
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("SyntaxError: InvalidArgumentType — "
                    "%s() requires a NODE, RELATIONSHIP, or MAP, got PATH", fn),
             PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
}

/* properties(node_or_edge) -> map */
static Datum
func_properties(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb              *jb;
    JsonbIterator      *it;
    JsonbValue          v;
    JsonbIteratorToken  r;
    JsonbParseState    *state = NULL;
    JsonbValue         *result;
    bool                skip_value = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* Per Cypher spec, properties() requires a NODE / RELATIONSHIP /
     * MAP.  Anything else (number, boolean, string, list) raises
     * SyntaxError InvalidArgumentType (Graph9 [5][6][7]). */
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "NODE")         != 0 &&
            strcmp(tn, "RELATIONSHIP") != 0 &&
            strcmp(tn, "MAP")          != 0 &&
            strcmp(tn, "NULL")         != 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("SyntaxError: InvalidArgumentType — "
                            "properties() requires a NODE, "
                            "RELATIONSHIP, or MAP, got %s", tn),
                     PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
        }
        if (strcmp(tn, "NODE") == 0)
            check_deleted_entity_access(args[0], true, "properties");
        else if (strcmp(tn, "RELATIONSHIP") == 0)
            check_deleted_entity_access(args[0], false, "properties");
    }

    jb = DatumGetJsonbP(args[0]);
    /* For non-objects (already-extracted maps, nulls, scalars), pass
     * through unchanged.  For an object, leave out exactly the engine's
     * own keys (pdb_is_engine_key); every key a user wrote stays. */
    if (!JsonContainerIsObject(&jb->root))
        return args[0];

    pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);

    /* skipNested=true keeps nested objects/arrays as a single binary
     * value rather than emitting their structure event-by-event. */
    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            if (pdb_is_engine_key(v.val.string.val, v.val.string.len))
            {
                skip_value = true;
                continue;
            }
            skip_value = false;
            pushJsonbValue(&state, WJB_KEY, &v);
        }
        else if (r == WJB_VALUE)
        {
            if (skip_value)
            {
                skip_value = false;
                continue;
            }
            pushJsonbValue(&state, WJB_VALUE, &v);
        }
    }

    result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* keys(map_or_node) -> list of strings */
static Datum
func_keys(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb              *jb;
    JsonbIterator      *it;
    JsonbValue          v;
    JsonbIteratorToken   r;
    JsonbParseState    *state = NULL;
    JsonbValue         *result;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "NODE") == 0)
            check_deleted_entity_access(args[0], true, "keys");
        else if (strcmp(tn, "RELATIONSHIP") == 0)
            check_deleted_entity_access(args[0], false, "keys");
        else if (strcmp(tn, "PATH") == 0)
            keys_values_reject_path("keys");
    }

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsObject(&jb->root))
        return cypher_make_jsonb_null();

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            /* Every key but the engine's own (pdb_is_engine_key) */
            if (!pdb_is_engine_key(v.val.string.val, v.val.string.len))
                pushJsonbValue(&state, WJB_ELEM, &v);
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* values(map) -> list of property values (every key but the engine's own) */
static Datum
func_values(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb              *jb;
    JsonbIterator      *it;
    JsonbValue          v;
    JsonbIteratorToken   r;
    JsonbParseState    *state = NULL;
    JsonbValue         *result;
    bool                next_is_value = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    if (strcmp(cypher_jsonb_type_name(args[0]), "PATH") == 0)
        keys_values_reject_path("values");

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsObject(&jb->root))
        return cypher_make_jsonb_null();

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_KEY)
        {
            /* Every key but the engine's own (the same set as keys()) */
            next_is_value = !pdb_is_engine_key(v.val.string.val,
                                               v.val.string.len);
        }
        else if (r == WJB_VALUE && next_is_value)
        {
            pushJsonbValue(&state, WJB_ELEM, &v);
            next_is_value = false;
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* toLower(string) -> string */
static Datum
func_tolower(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    char *result;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL)
        return cypher_make_jsonb_null();

    /* str_tolower is locale/encoding-aware: "héllo" -> "héllo",
     * "HÉLLO" -> "héllo".  ASCII-only loops would lower the H and
     * leave É unchanged, breaking non-English strings. */
    result = str_tolower(str, strlen(str), DEFAULT_COLLATION_OID);
    pfree(str);

    {
        Datum d = cypher_make_jsonb_string(result);
        pfree(result);
        return d;
    }
}

/* toUpper(string) -> string */
static Datum
func_toupper(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    char *result;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL)
        return cypher_make_jsonb_null();

    result = str_toupper(str, strlen(str), DEFAULT_COLLATION_OID);
    pfree(str);

    {
        Datum d = cypher_make_jsonb_string(result);
        pfree(result);
        return d;
    }
}

/* trim(string) -> string */
static Datum
func_trim(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    char *start;
    char *end;
    char *result;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL)
        return cypher_make_jsonb_null();

    /* Two-arg form — trim(s, chars) / btrim(s, chars) — strips any of
     * the given characters from both ends (Neo4j 5 semantics).  Use
     * PostgreSQL's multibyte-aware btrim rather than a byte loop. */
    if (nargs >= 2 && !arg_nulls[1])
    {
        char *chars = cypher_jsonb_to_cstring(args[1]);

        if (chars != NULL)
        {
            text *trimmed = DatumGetTextPP(DirectFunctionCall2(btrim,
                CStringGetTextDatum(str), CStringGetTextDatum(chars)));
            char *out = text_to_cstring(trimmed);
            Datum d = cypher_make_jsonb_string(out);

            pfree(out);
            pfree(chars);
            pfree(str);
            return d;
        }
    }

    start = str;
    while (*start && isspace((unsigned char) *start))
        start++;

    if (*start == '\0')
    {
        /* Empty or all-whitespace string */
        result = pstrdup("");
    }
    else
    {
        end = str + strlen(str) - 1;
        while (end > start && isspace((unsigned char) *end))
            end--;

        {
            int len = end - start + 1;
            result = palloc(len + 1);
            memcpy(result, start, len);
            result[len] = '\0';
        }
    }

    pfree(str);

    {
        Datum d = cypher_make_jsonb_string(result);
        pfree(result);
        return d;
    }
}

/* A one-row SQL expression over text arguments: its first column copied
 * out of SPI, or (Datum) 0 when it is null or raises (a pattern the regex
 * engine refuses).  The error is caught inside a subtransaction, whose
 * rollback releases what SPI and the executor held: caught bare, they
 * would leak and the caller's state would stay as the error left it. */
static Datum
apoc_text_sql_or_null(const char *sql, int nargs, const char *const *cargs)
{
    MemoryContext oldcontext = CurrentMemoryContext;
    ResourceOwner oldowner = CurrentResourceOwner;
    volatile Datum out = (Datum) 0;

    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(oldcontext);
    PG_TRY();
    {
        Datum       args[3];
        Oid         types[3];
        int         i;
        int         ret;
        bool        isnull;

        for (i = 0; i < nargs && i < 3; i++)
        {
            args[i] = CStringGetTextDatum(cargs[i]);
            types[i] = TEXTOID;
        }
        SPI_connect();
        ret = SPI_execute_with_args(sql, nargs, types, args, NULL, true, 1);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            Datum       d = SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull);

            /* out of SPI's memory, which SPI_finish frees */
            if (!isnull)
                out = SPI_datumTransfer(d, false, -1);
        }
        SPI_finish();
        ReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcontext);
        CurrentResourceOwner = oldowner;
    }
    PG_CATCH();
    {
        ErrorData  *edata;

        MemoryContextSwitchTo(oldcontext);
        edata = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(oldcontext);
        CurrentResourceOwner = oldowner;
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        FreeErrorData(edata);
        out = (Datum) 0;
    }
    PG_END_TRY();
    return out;
}

/* The offset suffix "+hh:mm[Zone]" (with seconds when the zone's offset
 * has them) of a local date-time in a named zone, written to buf; false
 * when the zone does not resolve.  The lookup's error is caught in this
 * frame of its own, which nothing else lives in. */
static bool
tostring_zone_offset(const char *ts_in, const char *tz, char *buf, size_t buflen)
{
    MemoryContext cxt = CurrentMemoryContext;
    volatile bool computed = false;

    PG_TRY();
    {
        text *zone_text = cstring_to_text(tz);
        Timestamp ts = DatumGetTimestamp(
            DirectFunctionCall3(timestamp_in,
                CStringGetDatum(ts_in),
                ObjectIdGetDatum(InvalidOid),
                Int32GetDatum(-1)));
        TimestampTz tstz = DatumGetTimestampTz(
            DirectFunctionCall2(timestamp_zone,
                PointerGetDatum(zone_text),
                TimestampGetDatum(ts)));
        /* timestamp_zone returns the UTC
         * timestamp; offset = ts - tstz
         * (in seconds).  ts is local-naive,
         * tstz is UTC, so offset =
         * local_naive - utc.  The wanted
         * value is zone offset =
         * local - utc; that's
         * exactly ts - tstz interpreted as
         * a duration. */
        int64 ts_us = (int64) ts;
        int64 tstz_us = (int64) tstz;
        int64 off_sec = (ts_us - tstz_us)
                        / 1000000;
        int off_h = (int) (off_sec / 3600);
        int off_m = (int) ((off_sec % 3600)
                           / 60);
        int off_s = (int) (off_sec % 60);
        if (off_s != 0)
            snprintf(buf, buflen,
                "%+03d:%02d:%02d[%s]",
                off_h,
                off_m < 0 ? -off_m : off_m,
                off_s < 0 ? -off_s : off_s,
                tz);
        else
            snprintf(buf, buflen,
                "%+03d:%02d[%s]",
                off_h,
                off_m < 0 ? -off_m : off_m,
                tz);
        computed = true;
    }
    PG_CATCH();
    {
        ErrorData  *edata;

        /* out of the error's memory, which the flush resets */
        MemoryContextSwitchTo(cxt);
        edata = CopyErrorData();
        FlushErrorState();
        if (pdb_error_never_swallowed(edata->sqlerrcode))
            ReThrowError(edata);
        FreeErrorData(edata);
    }
    PG_END_TRY();
    return computed;
}

static const char *point_system_name(double srid);

/*
 * Whether a map has numeric coordinates, as every map that point() makes
 * does: x and y, or longitude and latitude, and a third that is a number
 * where there is one.  Sets the coordinates, longitude first, and z to
 * a null pointer where the point has two.
 */
static bool
point_coordinates(Datum map, Datum *x, Datum *y, Datum *z)
{
    *x = cypher_jsonb_get_field(map, "x");
    *y = cypher_jsonb_get_field(map, "y");
    *z = cypher_jsonb_get_field(map, "z");
    if (DatumGetPointer(*x) == NULL || DatumGetPointer(*y) == NULL)
    {
        *x = cypher_jsonb_get_field(map, "longitude");
        *y = cypher_jsonb_get_field(map, "latitude");
        *z = cypher_jsonb_get_field(map, "height");
        if (DatumGetPointer(*x) == NULL || DatumGetPointer(*y) == NULL)
            return false;
    }
    return strcmp(cypher_jsonb_type_name(*x), "NUMBER") == 0 &&
           strcmp(cypher_jsonb_type_name(*y), "NUMBER") == 0 &&
           (DatumGetPointer(*z) == NULL || strcmp(cypher_jsonb_type_name(*z), "NUMBER") == 0);
}

/*
 * Whether toString takes a value: a number, a string, a boolean, or a
 * temporal value or point.  Those last are stored as maps and known by
 * their fields; any other map, and a list, node, relationship or path, is
 * refused.
 */
static bool
tostring_takes(Datum value)
{
    static const char *const fields[] = {"year", "years", "days", "hour"};
    const char *tn = cypher_jsonb_type_name(value);
    Datum x, y, z;
    int i;

    if (strcmp(tn, "LIST") == 0 || strcmp(tn, "NODE") == 0 || strcmp(tn, "RELATIONSHIP") == 0 ||
        strcmp(tn, "PATH") == 0)
        return false;
    if (strcmp(tn, "MAP") != 0)
        return true;
    for (i = 0; i < (int)lengthof(fields); i++)
        if (DatumGetPointer(cypher_jsonb_get_field(value, fields[i])) != NULL)
            return true;
    return point_coordinates(value, &x, &y, &z);
}

/*
 * The text Neo4j's toString gives a point, or NULL where the map is not
 * one: point({x: 13.4, y: 52.5, crs: 'wgs-84'}).  The coordinates are
 * named x, y and z in every reference system, so a geographic point's
 * longitude comes first, and each is written as toString writes a float.
 * A map with no srid, or one that Cypher has no name for, gets no crs.
 */
static char *
point_text(Datum map)
{
    Datum x, y, z;
    Datum srid = cypher_jsonb_get_field(map, "srid");
    StringInfoData s;

    if (!point_coordinates(map, &x, &y, &z))
        return NULL;

    initStringInfo(&s);
    appendStringInfo(&s, "point({x: %s, y: %s",
                     cypher_float_display_text(cypher_jsonb_to_float8(x)),
                     cypher_float_display_text(cypher_jsonb_to_float8(y)));
    if (DatumGetPointer(z) != NULL)
        appendStringInfo(&s, ", z: %s", cypher_float_display_text(cypher_jsonb_to_float8(z)));
    if (DatumGetPointer(srid) != NULL)
    {
        /* As a double, which takes an integer beyond int64: a client's map
         * can hold one here. */
        double id = cypher_jsonb_to_float8(srid);
        const char *crs = point_system_name(id);

        if (crs != NULL)
            appendStringInfo(&s, ", crs: '%s'", crs);
    }
    appendStringInfoString(&s, "})");
    return s.data;
}

/* toString(value) -> string */
static Datum
func_tostring(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    if (!tostring_takes(args[0]))
    {
        const char *tn = cypher_jsonb_type_name(args[0]);

        if (strcmp(tn, "MAP") == 0)
            ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                            errmsg("TypeError: InvalidArgumentValue — "
                                   "toString() does not support generic MAP"),
                            PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                        errmsg("TypeError: InvalidArgumentValue — "
                               "toString() requires NUMBER, STRING, "
                               "BOOLEAN, or temporal/point, got %s",
                               tn),
                        PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
    }

    /* toString(value, precision) — optional precision for floats */
    if (nargs >= 2 && !arg_nulls[1])
    {
        int precision = (int) cypher_jsonb_to_float8(args[1]);
        double dval = cypher_jsonb_to_float8(args[0]);
        char buf[128];

        if (precision < 0) precision = 0;
        if (precision > 20) precision = 20;
        snprintf(buf, sizeof(buf), "%.*f", precision, dval);
        return cypher_make_jsonb_string(buf);
    }

    /* Temporal objects render as ISO strings, not raw JSON.  date()
     * returns {year, month, day}; datetime() adds {hour, minute, second};
     * duration() has {years, months, days, hours, minutes, seconds}. */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsObject(&jb->root))
        {
            Datum yr_d  = cypher_jsonb_get_field(args[0], "year");
            Datum mon_d = cypher_jsonb_get_field(args[0], "month");
            Datum day_d = cypher_jsonb_get_field(args[0], "day");
            Datum dur_y = cypher_jsonb_get_field(args[0], "years");
            Datum dur_d = cypher_jsonb_get_field(args[0], "days");
            char buf[64];

            /* duration: ISO 8601-ish, e.g. "P1Y2M3DT4H5M6S".  Render
             * the non-zero components (libm pow available; build
             * directly).  Short form for the common cases. */
            if (DatumGetPointer(dur_y) != NULL ||
                DatumGetPointer(dur_d) != NULL)
            {
                Datum mons  = cypher_jsonb_get_field(args[0], "months");
                Datum hrs   = cypher_jsonb_get_field(args[0], "hours");
                Datum mins  = cypher_jsonb_get_field(args[0], "minutes");
                Datum secs  = cypher_jsonb_get_field(args[0], "seconds");
                Datum nanos = cypher_jsonb_get_field(args[0],
                                                      "nanosecondsOfSecond");
                int64 yi = DatumGetPointer(dur_y) != NULL
                    ? cypher_jsonb_to_int64(dur_y) : 0;
                int64 mi = DatumGetPointer(mons) != NULL
                    ? cypher_jsonb_to_int64(mons) : 0;
                int64 di = DatumGetPointer(dur_d) != NULL
                    ? cypher_jsonb_to_int64(dur_d) : 0;
                int64 hi = DatumGetPointer(hrs) != NULL
                    ? cypher_jsonb_to_int64(hrs) : 0;
                int64 mni = DatumGetPointer(mins) != NULL
                    ? cypher_jsonb_to_int64(mins) : 0;
                int64 si = DatumGetPointer(secs) != NULL
                    ? cypher_jsonb_to_int64(secs) : 0;
                int64 nsi = DatumGetPointer(nanos) != NULL
                    ? cypher_jsonb_to_int64(nanos) : 0;
                StringInfoData s;
                initStringInfo(&s);
                appendStringInfoChar(&s, 'P');
                if (yi) appendStringInfo(&s, "%ldY", (long) yi);
                if (mi) appendStringInfo(&s, "%ldM", (long) mi);
                if (di) appendStringInfo(&s, "%ldD", (long) di);
                if (hi || mni || si || nsi)
                {
                    appendStringInfoChar(&s, 'T');
                    if (hi)  appendStringInfo(&s, "%ldH", (long) hi);
                    if (mni) appendStringInfo(&s, "%ldM", (long) mni);
                    if (si || nsi)
                    {
                        if (nsi)
                        {
                            /* Render seconds + fractional part with the
                             * shortest precision that loses no info.
                             * Use minimum-width form: P0.75M → .5 not
                             * .500 (Temporal2 [7]). */
                            char frac[16] = "";
                            int64 abs_ns = nsi < 0 ? -nsi : nsi;
                            int width = 9;
                            int64 v = abs_ns;
                            while (width > 1 && v % 10 == 0)
                            { v /= 10; width--; }
                            snprintf(frac, sizeof(frac), ".%0*ld",
                                     width, (long) v);
                            if (si)
                                appendStringInfo(&s, "%ld%sS",
                                                 (long) si, frac);
                            else
                                /* si=0 but nsi != 0: explicit "-0.NNN"
                                 * vs "0.NNN" so the renderer carries
                                 * the sub-second sign (Temporal6 [6]). */
                                appendStringInfo(&s, "%s0%sS",
                                                 nsi < 0 ? "-" : "",
                                                 frac);
                        }
                        else
                            appendStringInfo(&s, "%ldS", (long) si);
                    }
                }
                if (s.len == 1) appendStringInfoString(&s, "T0S");
                {
                    Datum d = cypher_make_jsonb_string(s.data);
                    pfree(s.data);
                    return d;
                }
            }

            /* date / datetime: detect via {year, month, day} */
            if (DatumGetPointer(yr_d) != NULL &&
                DatumGetPointer(mon_d) != NULL &&
                DatumGetPointer(day_d) != NULL)
            {
                int yi = (int) cypher_jsonb_to_float8(yr_d);
                int mi = (int) cypher_jsonb_to_float8(mon_d);
                int di = (int) cypher_jsonb_to_float8(day_d);
                Datum hr_d = cypher_jsonb_get_field(args[0], "hour");
                if (DatumGetPointer(hr_d) != NULL)
                {
                    Datum mn_d = cypher_jsonb_get_field(args[0], "minute");
                    Datum sc_d = cypher_jsonb_get_field(args[0], "second");
                    Datum ns_d = cypher_jsonb_get_field(args[0], "nanosecond");
                    Datum tz_d = cypher_jsonb_get_field(args[0], "timezone");
                    int hi = (int) cypher_jsonb_to_float8(hr_d);
                    int mni = DatumGetPointer(mn_d) != NULL
                        ? (int) cypher_jsonb_to_float8(mn_d) : 0;
                    int si = DatumGetPointer(sc_d) != NULL
                        ? (int) cypher_jsonb_to_float8(sc_d) : 0;
                    int64 ns = (DatumGetPointer(ns_d) != NULL &&
                                !cypher_jsonb_is_null_value(ns_d))
                        ? cypher_jsonb_to_int64(ns_d) : 0;
                    char frac[16] = "";
                    char tzbuf[64] = "";
                    if (ns > 0)
                    {
                        if (ns % 1000000 == 0)
                            snprintf(frac, sizeof(frac), ".%03d",
                                     (int)(ns / 1000000));
                        else if (ns % 1000 == 0)
                            snprintf(frac, sizeof(frac), ".%06d",
                                     (int)(ns / 1000));
                        else
                            snprintf(frac, sizeof(frac), ".%09d",
                                     (int) ns);
                    }
                    if (DatumGetPointer(tz_d) != NULL &&
                        !cypher_jsonb_is_null_value(tz_d))
                    {
                        char *tz = cypher_jsonb_to_cstring(tz_d);
                        if (tz)
                        {
                            /* If timezone is a numeric offset like
                             * "+02:00" or "Z", emit as-is.  If it's a
                             * named zone like "Europe/Stockholm",
                             * compute its offset for the given datetime
                             * and emit "+offset[Zone]". */
                            bool is_offset = (tz[0] == 'Z' ||
                                              tz[0] == '+' ||
                                              tz[0] == '-');
                            if (is_offset)
                                snprintf(tzbuf, sizeof(tzbuf), "%s", tz);
                            else
                            {
                                /* Use PG's timestamptz arithmetic to
                                 * compute the offset.  Build a
                                 * timestamp string with the naive
                                 * components and ask PG to interpret it
                                 * in the named zone, then read back the
                                 * offset.  Fall back to bare zone name
                                 * if the lookup fails. */
                                char ts_in[80];

                                snprintf(ts_in, sizeof(ts_in),
                                         "%04d-%02d-%02d %02d:%02d:%02d",
                                         yi, mi, di, hi, mni, si);
                                if (!tostring_zone_offset(ts_in, tz, tzbuf,
                                                          sizeof(tzbuf)))
                                    snprintf(tzbuf, sizeof(tzbuf), "[%s]",
                                             tz);
                            }
                            pfree(tz);
                        }
                    }
                    snprintf(buf, sizeof(buf),
                             "%04d-%02d-%02dT%02d:%02d:%02d%s%s",
                             yi, mi, di, hi, mni, si, frac, tzbuf);
                }
                else
                    snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
                             yi, mi, di);
                return cypher_make_jsonb_string(buf);
            }

            /* time / localtime: {hour, minute, second [, timezone]} but no year. */
            {
                Datum hr2 = cypher_jsonb_get_field(args[0], "hour");
                Datum mn2 = cypher_jsonb_get_field(args[0], "minute");
                Datum sc2 = cypher_jsonb_get_field(args[0], "second");
                if (DatumGetPointer(yr_d) == NULL &&
                    DatumGetPointer(hr2) != NULL &&
                    DatumGetPointer(mn2) != NULL &&
                    DatumGetPointer(sc2) != NULL)
                {
                    Datum tz_d = cypher_jsonb_get_field(args[0], "timezone");
                    Datum ns_d = cypher_jsonb_get_field(args[0], "nanosecond");
                    int hi = (int) cypher_jsonb_to_float8(hr2);
                    int mni = (int) cypher_jsonb_to_float8(mn2);
                    int si = (int) cypher_jsonb_to_float8(sc2);
                    int64 ns = (DatumGetPointer(ns_d) != NULL &&
                                !cypher_jsonb_is_null_value(ns_d))
                        ? cypher_jsonb_to_int64(ns_d) : 0;
                    char frac[16] = "";
                    char tzbuf[64] = "";
                    if (ns > 0)
                    {
                        if (ns % 1000000 == 0)
                            snprintf(frac, sizeof(frac), ".%03d",
                                     (int)(ns / 1000000));
                        else if (ns % 1000 == 0)
                            snprintf(frac, sizeof(frac), ".%06d",
                                     (int)(ns / 1000));
                        else
                            snprintf(frac, sizeof(frac), ".%09d",
                                     (int) ns);
                    }
                    if (DatumGetPointer(tz_d) != NULL &&
                        !cypher_jsonb_is_null_value(tz_d))
                    {
                        char *tz = cypher_jsonb_to_cstring(tz_d);
                        if (tz)
                        {
                            /* Trim trailing ":00" seconds component
                             * from numeric offsets like "+02:05:00"
                             * → "+02:05" per Cypher canonical form
                             * (Temporal1 [13]). */
                            int tz_len = (int) strlen(tz);
                            if (tz_len >= 9 &&
                                (tz[0] == '+' || tz[0] == '-') &&
                                tz[3] == ':' && tz[6] == ':' &&
                                tz[7] == '0' && tz[8] == '0')
                            {
                                tz[6] = '\0';  /* drop ':00' */
                            }
                            snprintf(tzbuf, sizeof(tzbuf), "%s", tz);
                            pfree(tz);
                        }
                    }
                    snprintf(buf, sizeof(buf), "%02d:%02d:%02d%s%s",
                             hi, mni, si, frac, tzbuf);
                    return cypher_make_jsonb_string(buf);
                }
            }

            {
                char *text = point_text(args[0]);

                if (text != NULL)
                {
                    Datum d = cypher_make_jsonb_string(text);

                    pfree(text);
                    return d;
                }
            }
        }
    }

    str = cypher_jsonb_to_display_cstring(args[0]);
    if (str == NULL)
        return cypher_make_jsonb_null();

    {
        Datum d = cypher_make_jsonb_string(str);
        pfree(str);
        return d;
    }
}

/* toInteger(value) -> integer */
static Datum
func_tointeger(Datum *args, bool *arg_nulls, int nargs)
{
    /* Spec TypeError on list/map/node/rel/path. */
    if (nargs >= 1 && !arg_nulls[0] &&
        cypher_jsonb_is_complex_or_graph(args[0]))
    {
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("TypeError: InvalidArgumentValue — "
                        "toInteger() requires NUMBER, BOOLEAN, or "
                        "STRING, got %s",
                        cypher_jsonb_type_name(args[0])),
                 PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
    }
    /* Cypher spec: toInteger() returns null for non-numeric strings
     * (or anything else unconvertible), not 0; a number past int64 raises. */
    return to_integer(args, arg_nulls, nargs, true);
}

/* toFloat(value) -> float; null for a string that names no number. */
static Datum
func_tofloat(Datum *args, bool *arg_nulls, int nargs)
{
    /* Spec TypeError on boolean/list/map/node/rel/path. */
    if (nargs >= 1 && !arg_nulls[0])
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "NUMBER") != 0 &&
            strcmp(tn, "STRING") != 0 &&
            strcmp(tn, "NULL")   != 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "toFloat() requires NUMBER or STRING, "
                            "got %s", tn),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
        }
    }
    return func_tofloatornull(args, arg_nulls, nargs);
}

/*
 * toInteger and toIntegerOrNull: a number or a numeric string as an
 * integer (an integer exactly, a float truncated toward zero), a boolean
 * as 1 or 0; anything else null.  A number outside int64 converts as
 * Neo4j's does, by Java's (long) cast: the nearest int64 bound, NaN 0.  A
 * string naming a number outside int64 has no integer: toInteger raises
 * the overflow, toIntegerOrNull answers null.
 */
static Datum
to_integer(Datum *args, bool *arg_nulls, int nargs, bool raise_range)
{
    Jsonb      *jb;
    JsonbValue  scalar;
    int64       iv = 0;
    CypherIntConv r = CYPHER_INT_NOT_A_NUMBER;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    JsonbExtractScalar(&jb->root, &scalar);

    if (scalar.type == jbvBool)
        return cypher_make_jsonb_int(scalar.val.boolean ? 1 : 0);
    if (scalar.type == jbvNumeric)
    {
        r = cypher_numeric_to_int64_checked(scalar.val.numeric, &iv);
        if (r == CYPHER_INT_RANGE)
        {
            iv = cypher_float8_to_int64(cypher_numeric_to_float8(scalar.val.numeric));
            r = CYPHER_INT_OK;
        }
    }
    else if (scalar.type == jbvString)
    {
        char *str = pnstrdup(scalar.val.string.val, scalar.val.string.len);

        r = cypher_cstring_to_int64(str, &iv);
        pfree(str);
    }
    if (r == CYPHER_INT_OK)
        return cypher_make_jsonb_int(iv);
    if (r == CYPHER_INT_RANGE && raise_range)
        cypher_integer_overflow();
    return cypher_make_jsonb_null();
}

/* toIntegerOrNull(value) -> integer or null (to_integer) */
static Datum
func_tointegerornull(Datum *args, bool *arg_nulls, int nargs)
{
    return to_integer(args, arg_nulls, nargs, false);
}

/*
 * Whether a string strtod read as val names that value as Java's
 * Double.parseDouble would, which is how Neo4j's toFloat reads it.  A
 * finite value, or an infinity from a number too large for a double
 * (1e400), always does.  Otherwise strtod took a word, and Java takes only
 * "NaN" and "Infinity", spelled so, after an optional sign; strtod also
 * takes "nan", "inf" and "infinity" in any case, which Java refuses.
 */
static bool
float_word_is_java(const char *str, double val)
{
    const char *p = str;

    if (!isnan(val) && !isinf(val))
        return true;
    while (*p == ' ' || *p == '\t')
        p++;
    if (*p == '+' || *p == '-')
        p++;
    if (isdigit((unsigned char) *p) || *p == '.')
        return true;            /* a number past the double range */
    if (strncmp(p, isnan(val) ? "NaN" : "Infinity", isnan(val) ? 3 : 8) != 0)
        return false;
    p += isnan(val) ? 3 : 8;
    while (*p == ' ' || *p == '\t')
        p++;
    return *p == '\0';
}

/* toFloatOrNull(value) -> float or null: a number or a numeric string as a
 * float, anything else null, a boolean included, as in Neo4j. */
static Datum
func_tofloatornull(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    JsonbExtractScalar(&jb->root, &scalar);

    if (scalar.type == jbvNumeric)
        return cypher_make_jsonb_float(cypher_numeric_to_float8(scalar.val.numeric));
    if (scalar.type == jbvString)
    {
        char *str = pnstrdup(scalar.val.string.val, scalar.val.string.len);
        char *endptr;
        double val;

        val = strtod(str, &endptr);
        while (*endptr == ' ' || *endptr == '\t')
            endptr++;
        if (endptr != str && *endptr == '\0' && !float_word_is_java(str, val))
        {
            pfree(str);
            return cypher_make_jsonb_null();
        }
        if (endptr != str && *endptr == '\0')
        {
            pfree(str);
            return cypher_make_jsonb_float(val);
        }
        pfree(str);
        return cypher_make_jsonb_null();
    }

    return cypher_make_jsonb_null();
}

/* toStringOrNull(expr) -> what toString gives, or null for a value toString
 * refuses. */
static Datum
func_tostringornull(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0] || !tostring_takes(args[0]))
        return cypher_make_jsonb_null();
    return func_tostring(args, arg_nulls, 1);
}

/* Convert each element of a list with a converter function.  A nested list
 * or map is one element, handed to the converter whole, so the result always
 * has the length of the list. */
static Datum
func_convert_list(Datum *args, bool *arg_nulls, int nargs,
                  Datum (*converter)(Datum *, bool *, int))
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    Datum *elems;
    int count = 0;
    int cap = 32;
    Datum result;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    elems = palloc(sizeof(Datum) * cap);
    it = JsonbIteratorInit(&jb->root);

    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            Datum elem;
            JsonbValue *elem_val = &v;
            Datum elem_datum;
            bool elem_null;

            /* Build a JSONB value from the iterator value */
            {
                JsonbValue jbv;
                Jsonb *elem_jb;

                jbv = *elem_val;
                elem_jb = JsonbValueToJsonb(&jbv);
                elem_datum = PointerGetDatum(elem_jb);
            }

            elem_null = (v.type == jbvNull);
            elem = converter(&elem_datum, &elem_null, 1);

            if (count >= cap)
            {
                if (cap > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("list too large")));
                cap *= 2;
                elems = repalloc(elems, sizeof(Datum) * cap);
            }
            elems[count++] = elem;
        }
    }

    result = make_jsonb_list(elems, count);
    pfree(elems);
    return result;
}

/* toBooleanList(list) -> list of booleans.  An element toBoolean would
 * refuse (a float, a list, a map) becomes null, as in Neo4j. */
static Datum
func_tobooleanlist(Datum *args, bool *arg_nulls, int nargs)
{
    return func_convert_list(args, arg_nulls, nargs, func_tobooleanornull);
}

/* toFloatList(list) -> list of floats.  Uses the OrNull variant: an
 * element toFloat would refuse (a boolean, a list, a map) converts to
 * null instead of raising, as in Neo4j. */
static Datum
func_tofloatlist(Datum *args, bool *arg_nulls, int nargs)
{
    return func_convert_list(args, arg_nulls, nargs, func_tofloatornull);
}

/* toIntegerList(list) -> list of integers.  Uses the OrNull variant: an
 * element toInteger would refuse (a list, a map, a string past int64)
 * converts to null instead of raising, as in Neo4j. */
static Datum
func_tointegerlist(Datum *args, bool *arg_nulls, int nargs)
{
    return func_convert_list(args, arg_nulls, nargs, func_tointegerornull);
}

/* toStringList(list) -> list of strings.  An element toString would refuse
 * (a list, a map) becomes null, as in Neo4j. */
static Datum
func_tostringlist(Datum *args, bool *arg_nulls, int nargs)
{
    return func_convert_list(args, arg_nulls, nargs, func_tostringornull);
}

/* Resolve the numeric UTC offset (in seconds, east-positive) for a
 * Cypher temporal value's timezone field.  Handles both:
 *   - numeric "+HH:MM" / "-HH:MM" / "Z" (parsed directly)
 *   - named "Region/City" (resolved via PG's AT TIME ZONE at the
 *     value's wall-clock instant, which accounts for DST).
 * Returns true and writes *out_offset on success.  Returns false when
 * no timezone field is present (caller treats as naive). */
static bool
resolve_temporal_tz_offset(Datum value, int *out_offset)
{
    Datum tz_d;
    char *tz;
    bool result = false;

    *out_offset = 0;
    tz_d = cypher_jsonb_get_field(value, "timezone");
    if (DatumGetPointer(tz_d) == NULL || cypher_jsonb_is_null_value(tz_d))
        return false;

    tz = cypher_jsonb_to_cstring(tz_d);
    if (tz == NULL)
        return false;

    if (tz[0] == '+' || tz[0] == '-')
    {
        int hh = 0, mm = 0;
        int sgn = (tz[0] == '-') ? -1 : 1;
        sscanf(tz + 1, "%d:%d", &hh, &mm);
        *out_offset = sgn * (hh * 3600 + mm * 60);
        result = true;
    }
    else if (tz[0] == 'Z' && tz[1] == '\0')
    {
        *out_offset = 0;
        result = true;
    }
    else
    {
        /* Named zone — resolve at the value's instant.
         *
         * SECURITY: `tz` comes from a Cypher temporal literal's
         * `timezone` field — fully attacker-controlled.  Interpolating
         * raw into 'AT TIME ZONE '%s'' lets an attacker break out with
         * a single quote and inject arbitrary SPI statements (DROP
         * TABLE, etc.) running with the caller's privileges. */
        int yr = temporal_get_int_field(value, "year", -1);
        int mo = temporal_get_int_field(value, "month", 1);
        int dy = temporal_get_int_field(value, "day", 1);
        int hr = temporal_get_int_field(value, "hour", 0);
        int mn = temporal_get_int_field(value, "minute", 0);
        int sc = temporal_get_int_field(value, "second", 0);
        if (yr != -1)
        {
            StringInfoData sql;
            int ret;
            bool isnull;
            char *tz_quoted;
            initStringInfo(&sql);
            tz_quoted = quote_literal_cstr(tz);
            appendStringInfo(&sql,
                "SELECT (EXTRACT(epoch FROM "
                "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp)) - "
                "EXTRACT(epoch FROM "
                "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp "
                "AT TIME ZONE %s)))::int",
                yr, mo, dy, hr, mn, sc,
                yr, mo, dy, hr, mn, sc, tz_quoted);
            pfree(tz_quoted);
            ret = SPI_execute(sql.data, true, 1);
            pfree(sql.data);
            if (ret == SPI_OK_SELECT && SPI_processed > 0)
            {
                int32 off = DatumGetInt32(SPI_getbinval(
                    SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
                if (!isnull)
                {
                    *out_offset = off;
                    result = true;
                }
            }
            SPI_freetuptable(SPI_tuptable);
        }
    }
    pfree(tz);
    return result;
}

/* duration.inDays(d1, d2) -> total days between two dates  (PlexariDB extension)
 * duration.inDays(d)      -> total days inside a duration value  (canonical Cypher) */
static Datum
func_duration_indays(Datum *args, bool *arg_nulls, int nargs)
{
    int y1, m1, d1_val, y2, m2, d2_val;
    int days;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* 1-arg form: extract total days from a duration map.
     * Approximate year=365d, month=30d (matches APOC convention). */
    if (nargs == 1)
    {
        int years   = temporal_get_int_field(args[0], "years",   0);
        int months  = temporal_get_int_field(args[0], "months",  0);
        int d_days  = temporal_get_int_field(args[0], "days",    0);
        int hours   = temporal_get_int_field(args[0], "hours",   0);
        int mins    = temporal_get_int_field(args[0], "minutes", 0);
        int secs    = temporal_get_int_field(args[0], "seconds", 0);
        int64 total_secs = ((int64) years * 365 + (int64) months * 30 + d_days)
                           * 86400 + (int64) hours * 3600
                           + (int64) mins * 60 + secs;
        return cypher_make_jsonb_int(total_secs / 86400);
    }

    if (arg_nulls[1])
        return cypher_make_jsonb_null();

    /* TCK rule: inDays between mixed temporal types (e.g. date and
     * localtime) returns PT0S — only meaningful when both have a
     * date component. */
    if (temporal_get_int_field(args[0], "year", -1) == -1 ||
        temporal_get_int_field(args[1], "year", -1) == -1)
        return make_temporal_duration(0, 0, 0, 0, 0, 0);

    y1 = temporal_get_int_field(args[0], "year", 1970);
    m1 = temporal_get_int_field(args[0], "month", 1);
    d1_val = temporal_get_int_field(args[0], "day", 1);

    y2 = temporal_get_int_field(args[1], "year", 1970);
    m2 = temporal_get_int_field(args[1], "month", 1);
    d2_val = temporal_get_int_field(args[1], "day", 1);

    /* Approximate: use Julian day numbers for conversion */
    {
        /* Simplified Julian Day Number calculation */
        int jdn1 = (1461 * (y1 + 4800 + (m1 - 14) / 12)) / 4
                  + (367 * (m1 - 2 - 12 * ((m1 - 14) / 12))) / 12
                  - (3 * ((y1 + 4900 + (m1 - 14) / 12) / 100)) / 4
                  + d1_val - 32075;
        int jdn2 = (1461 * (y2 + 4800 + (m2 - 14) / 12)) / 4
                  + (367 * (m2 - 2 - 12 * ((m2 - 14) / 12))) / 12
                  - (3 * ((y2 + 4900 + (m2 - 14) / 12) / 100)) / 4
                  + d2_val - 32075;
        days = jdn2 - jdn1;
    }

    /* Day truncation by time-of-day: only complete days count. */
    {
        int64 t1_sod = (int64) temporal_get_int_field(args[0], "hour", 0) * 3600
                     + (int64) temporal_get_int_field(args[0], "minute", 0) * 60
                     +         temporal_get_int_field(args[0], "second", 0);
        int64 t2_sod = (int64) temporal_get_int_field(args[1], "hour", 0) * 3600
                     + (int64) temporal_get_int_field(args[1], "minute", 0) * 60
                     +         temporal_get_int_field(args[1], "second", 0);
        /* Apply numeric tz offsets to normalize to UTC seconds-of-day. */
        Datum t1tz = cypher_jsonb_get_field(args[0], "timezone");
        Datum t2tz = cypher_jsonb_get_field(args[1], "timezone");
        if (DatumGetPointer(t1tz) != NULL && !cypher_jsonb_is_null_value(t1tz))
        {
            char *tz = cypher_jsonb_to_cstring(t1tz);
            if (tz && (tz[0] == '+' || tz[0] == '-'))
            {
                int hh = 0, mm = 0;
                int sgn = (tz[0] == '-') ? -1 : 1;
                sscanf(tz + 1, "%d:%d", &hh, &mm);
                t1_sod -= sgn * (hh * 3600 + mm * 60);
            }
            if (tz) pfree(tz);
        }
        if (DatumGetPointer(t2tz) != NULL && !cypher_jsonb_is_null_value(t2tz))
        {
            char *tz = cypher_jsonb_to_cstring(t2tz);
            if (tz && (tz[0] == '+' || tz[0] == '-'))
            {
                int hh = 0, mm = 0;
                int sgn = (tz[0] == '-') ? -1 : 1;
                sscanf(tz + 1, "%d:%d", &hh, &mm);
                t2_sod -= sgn * (hh * 3600 + mm * 60);
            }
            if (tz) pfree(tz);
        }
        /* If lhs's time-of-day is past rhs's, the last day going
         * forward is not yet complete.  Symmetric for backward. */
        if (days > 0 && t2_sod < t1_sod) days--;
        else if (days < 0 && t2_sod > t1_sod) days++;
    }

    /* Canonical: return a Cypher duration (a map) where the days field
     * holds the whole-day count, with all other fields zero.  Renders
     * as 'P<N>D'. */
    return make_temporal_duration(0, 0, days, 0, 0, 0);
}

/* duration.inMonths(d1, d2) -> total months between two dates,
 * returned as a duration where months is normalized into years/months
 * (so 368 months -> P30Y8M).  Uses Java Period.between truncation:
 * months count only complete months, taking into account day-of-month
 * and (when present) time-of-day. */
static Datum
func_duration_inmonths(Datum *args, bool *arg_nulls, int nargs)
{
    int y1, m1, d1, y2, m2, d2;
    int total_months;
    int64 t1_sod, t2_sod;       /* time-of-day in seconds, [0, 86400) */
    bool dir_forward;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    /* Mixed types -> PT0S. */
    if (temporal_get_int_field(args[0], "year", -1) == -1 ||
        temporal_get_int_field(args[1], "year", -1) == -1)
        return make_temporal_duration(0, 0, 0, 0, 0, 0);

    y1 = temporal_get_int_field(args[0], "year", 1970);
    m1 = temporal_get_int_field(args[0], "month", 1);
    d1 = temporal_get_int_field(args[0], "day", 1);
    y2 = temporal_get_int_field(args[1], "year", 1970);
    m2 = temporal_get_int_field(args[1], "month", 1);
    d2 = temporal_get_int_field(args[1], "day", 1);

    /* Time-of-day component: only counts when present.  date() reads
     * as 00:00:00. */
    t1_sod = (int64) temporal_get_int_field(args[0], "hour", 0) * 3600
           + (int64) temporal_get_int_field(args[0], "minute", 0) * 60
           +         temporal_get_int_field(args[0], "second", 0);
    t2_sod = (int64) temporal_get_int_field(args[1], "hour", 0) * 3600
           + (int64) temporal_get_int_field(args[1], "minute", 0) * 60
           +         temporal_get_int_field(args[1], "second", 0);

    /* Apply numeric tz offsets to normalize to UTC seconds-of-day
     * (so cross-zone diffs respect the actual instant).  Only when
     * BOTH sides are zoned — mixed zoned/local pairs use wall-clock
     * comparison (Temporal10 [7]). */
    {
        Datum t1tz = cypher_jsonb_get_field(args[0], "timezone");
        Datum t2tz = cypher_jsonb_get_field(args[1], "timezone");
        bool t1_zoned = DatumGetPointer(t1tz) != NULL &&
                        !cypher_jsonb_is_null_value(t1tz);
        bool t2_zoned = DatumGetPointer(t2tz) != NULL &&
                        !cypher_jsonb_is_null_value(t2tz);
        if (t1_zoned && t2_zoned)
        {
            char *tz1 = cypher_jsonb_to_cstring(t1tz);
            char *tz2 = cypher_jsonb_to_cstring(t2tz);
            if (tz1 && (tz1[0] == '+' || tz1[0] == '-'))
            {
                int hh = 0, mm = 0;
                int sgn = (tz1[0] == '-') ? -1 : 1;
                sscanf(tz1 + 1, "%d:%d", &hh, &mm);
                t1_sod -= sgn * (hh * 3600 + mm * 60);
            }
            if (tz2 && (tz2[0] == '+' || tz2[0] == '-'))
            {
                int hh = 0, mm = 0;
                int sgn = (tz2[0] == '-') ? -1 : 1;
                sscanf(tz2 + 1, "%d:%d", &hh, &mm);
                t2_sod -= sgn * (hh * 3600 + mm * 60);
            }
            if (tz1) pfree(tz1);
            if (tz2) pfree(tz2);
        }
    }

    total_months = (y2 - y1) * 12 + (m2 - m1);

    /* Day/time-of-day truncation: completed-months semantics. */
    dir_forward = (total_months > 0) ||
                  (total_months == 0 && (d2 > d1 ||
                                         (d2 == d1 && t2_sod >= t1_sod)));
    if (dir_forward)
    {
        /* Moving forward: if rhs hasn't reached lhs's day-of-month
         * (or same day but earlier time-of-day), the last partial
         * month doesn't count. */
        if (d2 < d1 || (d2 == d1 && t2_sod < t1_sod))
            total_months--;
    }
    else
    {
        /* Moving backward: if rhs is past lhs's day-of-month (or
         * same day but later time-of-day), the count has overshot —
         * the "last" partial month doesn't count, so move toward
         * zero. */
        if (d2 > d1 || (d2 == d1 && t2_sod > t1_sod))
            total_months++;
    }

    return make_temporal_duration(total_months / 12,
                                  total_months % 12,
                                  0, 0, 0, 0);
}

/* duration.inSeconds(d1, d2) -> total seconds between two dates */
static Datum
func_duration_inseconds(Datum *args, bool *arg_nulls, int nargs)
{
    int y1, m1, d1_val, h1, min1, s1;
    int y2, m2, d2_val, h2, min2, s2;
    int64 total_seconds;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    y1 = temporal_get_int_field(args[0], "year", 1970);
    m1 = temporal_get_int_field(args[0], "month", 1);
    d1_val = temporal_get_int_field(args[0], "day", 1);
    h1 = temporal_get_int_field(args[0], "hour", 0);
    min1 = temporal_get_int_field(args[0], "minute", 0);
    s1 = temporal_get_int_field(args[0], "second", 0);

    y2 = temporal_get_int_field(args[1], "year", 1970);
    m2 = temporal_get_int_field(args[1], "month", 1);
    d2_val = temporal_get_int_field(args[1], "day", 1);
    h2 = temporal_get_int_field(args[1], "hour", 0);
    min2 = temporal_get_int_field(args[1], "minute", 0);
    s2 = temporal_get_int_field(args[1], "second", 0);
    {
        int64 ns1 = (int64) temporal_get_int_field(args[0], "nanosecond", 0);
        int64 ns2 = (int64) temporal_get_int_field(args[1], "nanosecond", 0);
        int64 ns_diff = ns2 - ns1;
        bool d1_has_date = (temporal_get_int_field(args[0], "year", -1) != -1);
        bool d2_has_date = (temporal_get_int_field(args[1], "year", -1) != -1);
        int64 jdn1, jdn2;

        /* If either side lacks a date component, use 0 day difference.
         * Use the standard ymd_to_jdn helper so extreme years
         * (Temporal10 [10] uses ±999999999) follow the same
         * Fliegel-Van Flandern path the rest of the temporal code uses
         * and produce results consistent with C integer truncation. */
        if (d1_has_date && d2_has_date)
        {
            jdn1 = ymd_to_jdn(y1, m1, d1_val);
            jdn2 = ymd_to_jdn(y2, m2, d2_val);
        }
        else
        {
            jdn1 = jdn2 = 0;
        }

        total_seconds = (jdn2 - jdn1) * 86400
                      + (int64)(h2 - h1) * 3600
                      + (int64)(min2 - min1) * 60
                      + (int64)(s2 - s1);

        /* Apply timezone offsets (UTC normalization).  Named zones
         * resolve via PG's AT TIME ZONE so DST transitions are
         * honored (Temporal10 [8]).  Convention:
         *   - both sides have tz: convert each to UTC, take diff
         *   - only one side has tz: the naive side adopts the same
         *     zone at its own wall-clock (DST-aware)
         *   - neither has tz: no normalization (wall-time diff) */
        {
            int tz1_sec = 0, tz2_sec = 0;
            bool tz1_ok = resolve_temporal_tz_offset(args[0], &tz1_sec);
            bool tz2_ok = resolve_temporal_tz_offset(args[1], &tz2_sec);
            if (tz1_ok && tz2_ok)
                total_seconds += (tz1_sec - tz2_sec);
            else if (tz1_ok)
            {
                /* lhs has tz; resolve naive rhs in that same zone.
                 * When rhs has no date of its own (it's a localtime),
                 * borrow lhs's date so DST-aware resolution can probe
                 * the correct day's offset (Temporal10 [8]). */
                Datum tz_d = cypher_jsonb_get_field(args[0], "timezone");
                char *tz = (DatumGetPointer(tz_d) != NULL &&
                            !cypher_jsonb_is_null_value(tz_d))
                    ? cypher_jsonb_to_cstring(tz_d) : NULL;
                if (tz && tz[0] != '+' && tz[0] != '-' && tz[0] != 'Z'
                    && (d2_has_date || d1_has_date))
                {
                    /* Build a synthetic value with rhs's wall-clock
                     * but lhs's named timezone, look up its offset. */
                    int probe_y  = d2_has_date ? y2  : y1;
                    int probe_m  = d2_has_date ? m2  : m1;
                    int probe_d  = d2_has_date ? d2_val : d1_val;
                    StringInfoData sql;
                    int ret;
                    bool isnull;
                    char *tz_quoted;
                    initStringInfo(&sql);
                    tz_quoted = quote_literal_cstr(tz);
                    appendStringInfo(&sql,
                        "SELECT (EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp)) - "
                        "EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp "
                        "AT TIME ZONE %s)))::int",
                        probe_y, probe_m, probe_d, h2, min2, s2,
                        probe_y, probe_m, probe_d, h2, min2, s2, tz_quoted);
                    pfree(tz_quoted);
                    ret = SPI_execute(sql.data, true, 1);
                    pfree(sql.data);
                    if (ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        int32 off = DatumGetInt32(SPI_getbinval(
                            SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                        if (!isnull)
                            total_seconds += (tz1_sec - off);
                    }
                    SPI_freetuptable(SPI_tuptable);
                }
                if (tz) pfree(tz);
            }
            else if (tz2_ok)
            {
                /* rhs has tz; resolve naive lhs in that same zone.
                 * Same date-borrowing as the tz1_ok branch. */
                Datum tz_d = cypher_jsonb_get_field(args[1], "timezone");
                char *tz = (DatumGetPointer(tz_d) != NULL &&
                            !cypher_jsonb_is_null_value(tz_d))
                    ? cypher_jsonb_to_cstring(tz_d) : NULL;
                if (tz && tz[0] != '+' && tz[0] != '-' && tz[0] != 'Z'
                    && (d1_has_date || d2_has_date))
                {
                    int probe_y  = d1_has_date ? y1  : y2;
                    int probe_m  = d1_has_date ? m1  : m2;
                    int probe_d  = d1_has_date ? d1_val : d2_val;
                    StringInfoData sql;
                    int ret;
                    bool isnull;
                    char *tz_quoted;
                    initStringInfo(&sql);
                    tz_quoted = quote_literal_cstr(tz);
                    appendStringInfo(&sql,
                        "SELECT (EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp)) - "
                        "EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp "
                        "AT TIME ZONE %s)))::int",
                        probe_y, probe_m, probe_d, h1, min1, s1,
                        probe_y, probe_m, probe_d, h1, min1, s1, tz_quoted);
                    pfree(tz_quoted);
                    ret = SPI_execute(sql.data, true, 1);
                    pfree(sql.data);
                    if (ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        int32 off = DatumGetInt32(SPI_getbinval(
                            SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                        if (!isnull)
                            total_seconds += (off - tz2_sec);
                    }
                    SPI_freetuptable(SPI_tuptable);
                }
                if (tz) pfree(tz);
            }
        }

        /* Sub-second carry: ns_diff must share sign with total_seconds.
         * If they differ, borrow / lend 1s.  TCK examples: 1s + (-400ms)
         * normalizes to 0s + 600ms.  -1s + 400ms normalizes to 0s -
         * 600ms. */
        if (ns_diff != 0 && total_seconds != 0 &&
            ((ns_diff > 0) != (total_seconds > 0)))
        {
            if (ns_diff > 0) { ns_diff -= 1000000000; total_seconds += 1; }
            else             { ns_diff += 1000000000; total_seconds -= 1; }
        }

        /* Return a duration where hours/minutes/seconds collectively
         * represent total_seconds + sub-second nanos.  When ns_diff
         * is non-zero, emit nanosecondsOfSecond. */
        {
            int64 abs_secs = total_seconds < 0 ? -total_seconds : total_seconds;
            int sign = total_seconds < 0 ? -1 : 1;
            /* Use int64 throughout — for extreme spans
             * (Temporal10 [10] is ~1.75e13 hours) the int32 cast
             * would overflow. */
            int64 hh = abs_secs / 3600;
            int64 mm = (abs_secs % 3600) / 60;
            int64 ss = abs_secs % 60;
            const char *keys[7];
            Datum values[7];
            int n = 6;
            keys[0] = "years";   values[0] = cypher_make_jsonb_int(0);
            keys[1] = "months";  values[1] = cypher_make_jsonb_int(0);
            keys[2] = "days";    values[2] = cypher_make_jsonb_int(0);
            keys[3] = "hours";   values[3] = cypher_make_jsonb_int(sign * hh);
            keys[4] = "minutes"; values[4] = cypher_make_jsonb_int(sign * mm);
            keys[5] = "seconds"; values[5] = cypher_make_jsonb_int(sign * ss);
            if (ns_diff != 0)
            {
                keys[n] = "nanosecondsOfSecond";
                values[n] = cypher_make_jsonb_int(ns_diff);
                n++;
            }
            return make_jsonb_map(keys, values, n);
        }
    }
}

/* length(path_or_string) -> integer
 * For paths (alternating [node, edge, node, ...] arrays), returns the number
 * of relationships (edges), matching OpenCypher semantics.
 * For strings, returns string length. For other arrays, returns element count.
 * Paths are detected by checking if the first element is a JSONB object with
 * a "_labels" key (node indicator). */
static Datum
func_length(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* length() requires a PATH or STRING per Cypher spec.  Reject
     * NODE / RELATIONSHIP / MAP at runtime as InvalidArgumentType
     * (Path3 [2][3]). */
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "NODE")         == 0 ||
            strcmp(tn, "RELATIONSHIP") == 0 ||
            strcmp(tn, "MAP")          == 0 ||
            strcmp(tn, "BOOLEAN")      == 0 ||
            strcmp(tn, "NUMBER")       == 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("SyntaxError: InvalidArgumentType — "
                            "length() requires a PATH or STRING, "
                            "got %s", tn),
                     PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
        }
    }

    jb = DatumGetJsonbP(args[0]);

    /* Wrapped single-node path: {"_path": [node]}.  length() is 0. */
    if (JsonContainerIsObject(&jb->root))
    {
        Datum inner = cypher_jsonb_get_field(args[0], "_path");
        if (DatumGetPointer(inner) != NULL)
        {
            Jsonb *inner_jb = DatumGetJsonbP(inner);
            if (JsonContainerIsArray(&inner_jb->root))
            {
                int sz = JsonContainerSize(&inner_jb->root);
                return cypher_make_jsonb_int(sz >= 1 ? (sz - 1) / 2 : 0);
            }
        }
    }

    if (JsonContainerIsScalar(&jb->root))
    {
        /* String length, in Unicode code points (not bytes). */
        char *str = cypher_jsonb_to_cstring(args[0]);
        if (str)
        {
            int len = pg_mbstrlen(str);
            pfree(str);
            return cypher_make_jsonb_int(len);
        }
        return cypher_make_jsonb_null();
    }
    else if (JsonContainerIsArray(&jb->root))
    {
        /* Count array elements */
        int count = 0;
        bool is_path = false;
        bool first_elem = true;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;

        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
            {
                count++;
                /* Check if first element is a node object (has _labels key) */
                if (first_elem && v.type == jbvBinary)
                {
                    JsonbContainer *sub = v.val.binary.data;
                    if (JsonContainerIsObject(sub))
                    {
                        JsonbValue key;
                        key.type = jbvString;
                        key.val.string.val = PDB_KEY_SYS_LABELS;
                        key.val.string.len = 7;
                        if (findJsonbValueFromContainer(sub, JB_FOBJECT, &key) != NULL)
                            is_path = true;
                    }
                }
                first_elem = false;
            }
        }

        if (is_path && count >= 1)
            return cypher_make_jsonb_int((count - 1) / 2);
        return cypher_make_jsonb_int(count);
    }

    return cypher_make_jsonb_null();
}

/* size(list_or_string) -> integer */
static Datum
func_size(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* Reject paths: size() is for LIST and STRING per Cypher spec.
     * length() is the right primitive for paths.  A path JSONB is a
     * non-scalar array whose first element is a node-shaped object
     * (matches the type-precedence detection in cypher_jsonb_compare). */
    {
        const char *tn = cypher_jsonb_type_name(args[0]);
        if (strcmp(tn, "PATH") == 0)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("SyntaxError: InvalidArgumentType — size() "
                            "is not defined for paths; use length()"),
                     PDB_ERRDETAIL("PDB.SyntaxError.InvalidArgumentType")));
        }
    }

    jb = DatumGetJsonbP(args[0]);

    /* Check scalar BEFORE array — JSONB scalars are stored as single-element
     * arrays, so JsonContainerIsArray would match strings too */
    if (JsonContainerIsScalar(&jb->root))
    {
        /* String length, in Unicode code points (not bytes).
         * "héllo" is 5 chars / 6 UTF-8 bytes; Neo4j and the openCypher
         * spec define size() over the character count. */
        char *str = cypher_jsonb_to_cstring(args[0]);
        if (str)
        {
            int len = pg_mbstrlen(str);
            pfree(str);
            return cypher_make_jsonb_int(len);
        }
        /* Non-string scalar (number, bool) — return null like Neo4j */
        return cypher_make_jsonb_null();
    }
    else if (JsonContainerIsArray(&jb->root))
    {
        /* Count array elements */
        int count = 0;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;

        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
                count++;
        }
        return cypher_make_jsonb_int(count);
    }

    return cypher_make_jsonb_null();
}

/*
 * List aggregate helpers: avg/sum/min/max on list arguments.
 * e.g., avg([3,6,8,9]) → 6.5, sum([1,2,3]) → 6
 * Returns null for non-list or empty list.
 * Null elements are skipped (standard aggregate null-skip behavior).
 */

typedef enum { LIST_AGG_AVG, LIST_AGG_SUM, LIST_AGG_MIN, LIST_AGG_MAX } ListAggOp;

static Datum
func_list_agg(Datum *args, bool *arg_nulls, int nargs, ListAggOp op)
{
    Jsonb          *jb;
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken r;
    double          accum = 0.0;
    int             count = 0;
    bool            first = true;
    /* sum: exact while every element is an integer (read from its numeric,
     * not a double), checked for overflow */
    bool            all_int = true;
    int64           isum = 0;
    /* min/max: the element itself, not its double */
    JsonbValue      best;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);

    /* Must be a non-scalar array */
    if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        double dval;

        if (r != WJB_ELEM)
            continue;

        /* Skip nulls */
        if (v.type == jbvNull)
            continue;

        if (v.type == jbvNumeric)
            dval = cypher_numeric_to_float8(v.val.numeric);
        else if (v.type == jbvBool)
            dval = v.val.boolean ? 1.0 : 0.0;
        else
            continue;  /* skip non-numeric elements */

        switch (op)
        {
            case LIST_AGG_AVG:
                accum += dval;
                break;
            case LIST_AGG_SUM:
                accum += dval;
                if (all_int)
                {
                    int64       iv;

                    if (v.type != jbvNumeric ||
                        !cypher_jsonb_exact_int64(JsonbPGetDatum(JsonbValueToJsonb(&v)), &iv))
                        all_int = false;
                    else if (pg_add_s64_overflow(isum, iv, &isum))
                        cypher_integer_overflow();
                }
                break;
            case LIST_AGG_MIN:
            case LIST_AGG_MAX:
                {
                    int         c = 0;

                    if (!first)
                    {
                        if (v.type == jbvNumeric && best.type == jbvNumeric)
                            c = DatumGetInt32(DirectFunctionCall2(numeric_cmp,
                                                NumericGetDatum(v.val.numeric),
                                                NumericGetDatum(best.val.numeric)));
                        else
                            c = (dval > accum) - (dval < accum);
                    }
                    if (first || (op == LIST_AGG_MIN ? c < 0 : c > 0))
                    {
                        accum = dval;
                        best = v;
                    }
                }
                break;
        }
        first = false;
        count++;
    }

    if (count == 0)
        return cypher_make_jsonb_null();

    if (op == LIST_AGG_AVG)
        return cypher_make_jsonb_float(accum / count);
    if (op == LIST_AGG_SUM)
        return all_int ? cypher_make_jsonb_int(isum) : cypher_make_jsonb_float(accum);

    /* min/max: the element (an integer stays one, a float keeps its
     * scale); a boolean counts as 1 or 0 */
    if (best.type == jbvNumeric)
        return JsonbPGetDatum(JsonbValueToJsonb(&best));
    return cypher_make_jsonb_int(best.val.boolean ? 1 : 0);
}

/* head(list) -> first element */
static Datum
func_head(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
            return JsonbPGetDatum(JsonbValueToJsonb(&v));
    }

    return cypher_make_jsonb_null();
}

/* last(list) -> last element */
static Datum
func_last(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    Datum last_val = (Datum) 0;
    bool found = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            last_val = JsonbPGetDatum(JsonbValueToJsonb(&v));
            found = true;
        }
    }

    return found ? last_val : cypher_make_jsonb_null();
}

/* coalesce(val1, val2, ...) -> first non-null */
static Datum
func_coalesce(Datum *args, bool *arg_nulls, int nargs)
{
    int i;

    for (i = 0; i < nargs; i++)
    {
        if (!arg_nulls[i])
            return args[i];
    }
    return cypher_make_jsonb_null();
}

/* nullif(expr1, expr2) -> null if equal, else expr1 */
static Datum
func_nullif(Datum *args, bool *arg_nulls, int nargs)
{
    char *ls, *rs;
    bool eq;

    if (nargs < 2)
        return cypher_make_jsonb_null();

    /* If first arg is null, return null */
    if (arg_nulls[0])
        return cypher_make_jsonb_null();

    /* If second arg is null, they're not equal — return first */
    if (arg_nulls[1])
        return args[0];

    ls = cypher_jsonb_to_cstring(args[0]);
    rs = cypher_jsonb_to_cstring(args[1]);
    eq = (ls && rs) ? (strcmp(ls, rs) == 0) : false;
    if (ls) pfree(ls);
    if (rs) pfree(rs);

    return eq ? cypher_make_jsonb_null() : args[0];
}

/* abs(number) -> number; preserves integer type per Cypher spec */
static Datum
func_abs(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    {
        /* An integer's absolute value, exact; the smallest integer's is
         * past int64. */
        int64       v;

        if (cypher_jsonb_exact_int64(args[0], &v))
        {
            if (v == PG_INT64_MIN)
                cypher_integer_overflow();
            return cypher_make_jsonb_int(v < 0 ? -v : v);
        }
    }
    return cypher_make_jsonb_float(fabs(cypher_jsonb_to_float8(args[0])));
}

/* ceil(number) -> number */
static Datum
func_ceil(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(ceil(cypher_jsonb_to_float8(args[0])));
}

/* floor(number) -> number */
static Datum
func_floor(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(floor(cypher_jsonb_to_float8(args[0])));
}

/* round(number) -> number */
static Datum
func_round(Datum *args, bool *arg_nulls, int nargs)
{
    double x;
    int precision = 0;
    double scale;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    x = cypher_jsonb_to_float8(args[0]);

    /* round(x, precision) — number of decimal places.  Negative
     * precision rounds left of the decimal (e.g. precision=-2 rounds
     * to nearest 100). */
    if (nargs >= 2 && !arg_nulls[1])
        precision = (int) cypher_jsonb_to_float8(args[1]);

    /* round(x, precision, mode) — Neo4j accepts strings like "HALF_UP",
     * "HALF_DOWN", "HALF_EVEN", "UP", "DOWN", "CEILING", "FLOOR".  Only
     * the default HALF_UP is implemented: any other mode is accepted and
     * ignored, with a NOTICE saying so. */
    if (nargs >= 3 && !arg_nulls[2])
    {
        Jsonb *mjb = DatumGetJsonbP(args[2]);
        if (JsonContainerIsScalar(&mjb->root))
        {
            JsonbValue mv;
            JsonbExtractScalar(&mjb->root, &mv);
            if (mv.type == jbvString &&
                !(mv.val.string.len == 7 &&
                  memcmp(mv.val.string.val, "HALF_UP", 7) == 0))
                ereport(NOTICE,
                    (errmsg("round() rounding mode '%.*s' not implemented; "
                            "using HALF_UP",
                            mv.val.string.len, mv.val.string.val)));
        }
    }

    /* Neo4j HALF_UP rounds equidistant values toward positive infinity
     * (Java Math.round): round(-1.5) = -1.  libm round() is
     * half-away-from-zero and would give -2. */
    if (precision == 0)
        return cypher_make_jsonb_float(floor(x + 0.5));

    scale = pow(10.0, precision);
    return cypher_make_jsonb_float(floor(x * scale + 0.5) / scale);
}

/* sqrt(number) -> number */
static Datum
func_sqrt(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(sqrt(cypher_jsonb_to_float8(args[0])));
}

/* range(start, end [, step]) -> list */
static Datum
func_range(Datum *args, bool *arg_nulls, int nargs)
{
    int64 start_val;
    int64 end_val;
    int64 step;
    int64 i;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue elem;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    /* Type-check: range() takes integers.  TCK rejects non-numeric
     * AND non-integer (e.g. -1.1) values with ArgumentError. */
    if (!cypher_jsonb_is_numeric(args[0]) ||
        !cypher_jsonb_is_numeric(args[1]) ||
        (nargs >= 3 && !arg_nulls[2] && !cypher_jsonb_is_numeric(args[2])))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("ArgumentError: range() requires integer arguments"),
                 PDB_ERRDETAIL("PDB.Argument.InvalidType")));

    {
        double sf = cypher_jsonb_to_float8(args[0]);
        double ef = cypher_jsonb_to_float8(args[1]);
        double tf = (nargs >= 3 && !arg_nulls[2])
                    ? cypher_jsonb_to_float8(args[2]) : 1.0;
        if (sf != (double) cypher_float8_to_int64(sf) ||
            ef != (double) cypher_float8_to_int64(ef) ||
            tf != (double) cypher_float8_to_int64(tf))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("ArgumentError: range() requires integer arguments, got non-integer"),
                     PDB_ERRDETAIL("PDB.Argument.InvalidType")));
    }

    start_val = cypher_jsonb_to_int64(args[0]);
    end_val = cypher_jsonb_to_int64(args[1]);
    step = (nargs >= 3 && !arg_nulls[2])
        ? cypher_jsonb_to_int64(args[2])
        : 1;

    if (step == 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("ArgumentError: range() step cannot be zero"),
                 PDB_ERRDETAIL("PDB.Argument.Numeric.OutOfRange")));

    /* Guard against memory explosion from huge range() */
    if (plexaridb_cypher_max_list_size > 0)
    {
        int64 range_size;

        if (step > 0 && end_val >= start_val)
            range_size = (end_val - start_val) / step + 1;
        else if (step < 0 && start_val >= end_val)
            range_size = (start_val - end_val) / (-step) + 1;
        else
            range_size = 0;

        if (range_size > plexaridb_cypher_max_list_size)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("range() would produce " INT64_FORMAT " elements, "
                            "exceeding limit of %d",
                            range_size, plexaridb_cypher_max_list_size),
                     PDB_ERRDETAIL(PDB_ERR_LIMIT_LIST_SIZE),
                     errhint("Reduce range size or increase "
                             "plexaridb.cypher_max_list_size.")));
    }

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    if (step > 0)
    {
        for (i = start_val; i <= end_val; i += step)
        {
            elem.type = jbvNumeric;
            elem.val.numeric = int64_to_numeric(i);
            pushJsonbValue(&state, WJB_ELEM, &elem);
        }
    }
    else
    {
        for (i = start_val; i >= end_val; i += step)
        {
            elem.type = jbvNumeric;
            elem.val.numeric = int64_to_numeric(i);
            pushJsonbValue(&state, WJB_ELEM, &elem);
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* ============================================================================
 * Extended String Functions
 * ============================================================================ */

/* split(string, delimiter) -> list of strings */
static Datum
func_split(Datum *args, bool *arg_nulls, int nargs)
{
    char *str, *delim, *copy, *token, *saveptr;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue elem;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    delim = cypher_jsonb_to_cstring(args[1]);
    if (str == NULL || delim == NULL)
        return cypher_make_jsonb_null();

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    /* Empty delimiter: split into single-character strings.  Walk by
     * code point (pg_mblen) so multi-byte UTF-8 characters stay
     * intact. */
    if (delim[0] == '\0')
    {
        char *p = str;
        while (*p)
        {
            int char_len = pg_mblen(p);
            char *dup;
            if (char_len <= 0) char_len = 1;
            dup = palloc(char_len + 1);
            memcpy(dup, p, char_len);
            dup[char_len] = '\0';
            elem.type = jbvString;
            elem.val.string.val = dup;
            elem.val.string.len = char_len;
            pushJsonbValue(&state, WJB_ELEM, &elem);
            p += char_len;
        }
        copy = NULL;  /* no strtok work */
    }
    else
    {
        copy = pstrdup(str);
        token = strtok_r(copy, delim, &saveptr);
        while (token != NULL)
        {
            char *dup = pstrdup(token);
            elem.type = jbvString;
            elem.val.string.val = dup;
            elem.val.string.len = strlen(dup);
            pushJsonbValue(&state, WJB_ELEM, &elem);
            token = strtok_r(NULL, delim, &saveptr);
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    {
        Datum d = JsonbPGetDatum(JsonbValueToJsonb(result));
        if (copy) pfree(copy);
        pfree(str);
        pfree(delim);
        return d;
    }
}

/* substring(string, start [, length]) -> string */
static Datum
func_substring(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    double start_raw, len_raw;
    int64 start_cp, len_cp;
    int total_cp;
    int byte_start, byte_end, byte_len;
    char *result;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL)
        return cypher_make_jsonb_null();

    total_cp = pg_mbstrlen(str);

    /* Validate start parameter - reject NaN, Infinity, out-of-range */
    start_raw = cypher_jsonb_to_float8(args[1]);
    if (isnan(start_raw) || isinf(start_raw))
        elog(ERROR, "substring() start value is out of range");
    start_cp = cypher_float8_to_int64(start_raw);

    /* Clamp start (in code points) */
    if (start_cp < 0) start_cp = 0;
    if (start_cp > total_cp) start_cp = total_cp;

    if (nargs >= 3 && !arg_nulls[2])
    {
        len_raw = cypher_jsonb_to_float8(args[2]);
        if (isnan(len_raw) || isinf(len_raw))
            elog(ERROR, "substring() length value is out of range");
        len_cp = cypher_float8_to_int64(len_raw);
        if (len_cp < 0)
            elog(ERROR, "substring() negative values are not supported for length");
        /* start_cp is at most total_cp, so the right side cannot wrap; the
         * sum start_cp + len_cp could. */
        if (len_cp > total_cp - start_cp)
            len_cp = total_cp - start_cp;
    }
    else
    {
        len_cp = total_cp - start_cp;
    }

    /* Convert code-point offsets to byte offsets.  pg_mbcharcliplen
     * returns the byte length of the first N code points. */
    {
        int slen = strlen(str);
        byte_start = pg_mbcharcliplen(str, slen, (int) start_cp);
        byte_end = pg_mbcharcliplen(str, slen, (int) (start_cp + len_cp));
        byte_len = byte_end - byte_start;
    }

    result = palloc(byte_len + 1);
    memcpy(result, str + byte_start, byte_len);
    result[byte_len] = '\0';
    pfree(str);
    {
        Datum d = cypher_make_jsonb_string(result);
        pfree(result);
        return d;
    }
}

/* replace(original, search, replacement) -> string */
static Datum
func_replace(Datum *args, bool *arg_nulls, int nargs)
{
    char *str, *search, *repl, *pos;
    StringInfoData buf;
    int search_len;

    if (nargs < 3 || arg_nulls[0] || arg_nulls[1] || arg_nulls[2])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    search = cypher_jsonb_to_cstring(args[1]);
    repl = cypher_jsonb_to_cstring(args[2]);
    if (str == NULL || search == NULL || repl == NULL)
        return cypher_make_jsonb_null();

    search_len = strlen(search);
    if (search_len == 0)
    {
        Datum d = cypher_make_jsonb_string(str);
        pfree(str); pfree(search); pfree(repl);
        return d;
    }

    initStringInfo(&buf);
    pos = str;
    while (*pos)
    {
        char *found = strstr(pos, search);
        if (found)
        {
            appendBinaryStringInfo(&buf, pos, found - pos);
            appendStringInfoString(&buf, repl);
            pos = found + search_len;
        }
        else
        {
            appendStringInfoString(&buf, pos);
            break;
        }
    }

    pfree(str); pfree(search); pfree(repl);
    {
        Datum d = cypher_make_jsonb_string(buf.data);
        pfree(buf.data);
        return d;
    }
}

/* left(string, n) -> first n characters (Unicode code points, not bytes) */
static Datum
func_left(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    double n_raw;
    int64 n_cp;
    int total_cp, byte_len, slen;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL) return cypher_make_jsonb_null();

    n_raw = cypher_jsonb_to_float8(args[1]);
    if (isnan(n_raw) || isinf(n_raw))
        elog(ERROR, "left() length value is out of range");
    n_cp = cypher_float8_to_int64(n_raw);
    if (n_cp < 0)
        elog(ERROR, "left() negative values are not supported for length");

    slen = strlen(str);
    total_cp = pg_mbstrlen(str);
    if (n_cp > total_cp) n_cp = total_cp;

    byte_len = pg_mbcharcliplen(str, slen, (int) n_cp);

    {
        char *result = palloc(byte_len + 1);
        memcpy(result, str, byte_len);
        result[byte_len] = '\0';
        pfree(str);
        {
            Datum d = cypher_make_jsonb_string(result);
            pfree(result);
            return d;
        }
    }
}

/* right(string, n) -> last n characters (Unicode code points, not bytes) */
static Datum
func_right(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    double n_raw;
    int64 n_cp;
    int total_cp, slen, skip_cp, skip_bytes;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL) return cypher_make_jsonb_null();

    n_raw = cypher_jsonb_to_float8(args[1]);
    if (isnan(n_raw) || isinf(n_raw))
        elog(ERROR, "right() length value is out of range");
    n_cp = cypher_float8_to_int64(n_raw);
    if (n_cp < 0)
        elog(ERROR, "right() negative values are not supported for length");

    slen = strlen(str);
    total_cp = pg_mbstrlen(str);
    if (n_cp > total_cp) n_cp = total_cp;

    /* Skip the first (total - n) code points, return the rest. */
    skip_cp = total_cp - (int) n_cp;
    skip_bytes = pg_mbcharcliplen(str, slen, skip_cp);

    {
        Datum d = cypher_make_jsonb_string(str + skip_bytes);
        pfree(str);
        return d;
    }
}

/* ltrim(string) -> string with leading whitespace removed */
static Datum
func_ltrim(Datum *args, bool *arg_nulls, int nargs)
{
    char *str, *start;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL) return cypher_make_jsonb_null();

    /* ltrim(s, chars): strip the given characters (Neo4j 5) */
    if (nargs >= 2 && !arg_nulls[1])
    {
        char *chars = cypher_jsonb_to_cstring(args[1]);

        if (chars != NULL)
        {
            text *trimmed = DatumGetTextPP(DirectFunctionCall2(ltrim,
                CStringGetTextDatum(str), CStringGetTextDatum(chars)));
            char *out = text_to_cstring(trimmed);
            Datum d = cypher_make_jsonb_string(out);

            pfree(out);
            pfree(chars);
            pfree(str);
            return d;
        }
    }

    start = str;
    while (*start && isspace((unsigned char) *start))
        start++;

    {
        Datum d = cypher_make_jsonb_string(start);
        pfree(str);
        return d;
    }
}

/* rtrim(string[, chars]) -> string with trailing whitespace (or any of
 * the given characters) removed */
static Datum
func_rtrim(Datum *args, bool *arg_nulls, int nargs)
{
    char *str;
    int len;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    str = cypher_jsonb_to_cstring(args[0]);
    if (str == NULL) return cypher_make_jsonb_null();

    /* rtrim(s, chars): strip the given characters (Neo4j 5) */
    if (nargs >= 2 && !arg_nulls[1])
    {
        char *chars = cypher_jsonb_to_cstring(args[1]);

        if (chars != NULL)
        {
            text *trimmed = DatumGetTextPP(DirectFunctionCall2(rtrim,
                CStringGetTextDatum(str), CStringGetTextDatum(chars)));
            char *out = text_to_cstring(trimmed);
            Datum d = cypher_make_jsonb_string(out);

            pfree(out);
            pfree(chars);
            pfree(str);
            return d;
        }
    }

    len = strlen(str);
    while (len > 0 && isspace((unsigned char) str[len - 1]))
        len--;
    str[len] = '\0';

    {
        Datum d = cypher_make_jsonb_string(str);
        pfree(str);
        return d;
    }
}

/* reverse(string_or_list) -> reversed string or list */
static Datum
func_reverse(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);

    /* Check scalar first - JSONB scalars are stored as scalar arrays */
    if (JsonContainerIsScalar(&jb->root))
    {
        /* Reverse a string by code point, not byte — multi-byte UTF-8
         * sequences must stay intact. */
        char *str = cypher_jsonb_to_cstring(args[0]);
        if (str == NULL) return cypher_make_jsonb_null();

        {
            int len = strlen(str);
            char *rev = palloc(len + 1);
            int write_pos = len;
            const char *p = str;
            const char *end = str + len;
            rev[len] = '\0';

            while (p < end)
            {
                int char_len = pg_mblen(p);
                if (char_len <= 0 || p + char_len > end)
                    char_len = 1;  /* malformed — copy the byte */
                write_pos -= char_len;
                memcpy(rev + write_pos, p, char_len);
                p += char_len;
            }
            pfree(str);
            {
                Datum d = cypher_make_jsonb_string(rev);
                pfree(rev);
                return d;
            }
        }
    }
    else if (JsonContainerIsArray(&jb->root))
    {
        /* Reverse a list */
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;
        Datum *elems = NULL;
        int count = 0, cap = 16;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        int i;

        elems = palloc(cap * sizeof(Datum));
        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
            {
                if (count >= cap)
                {
                    if (cap > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("list too large")));
                    cap *= 2;
                    elems = repalloc(elems, cap * sizeof(Datum));
                }
                elems[count++] = JsonbPGetDatum(JsonbValueToJsonb(&v));
            }
        }

        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        for (i = count - 1; i >= 0; i--)
        {
            Jsonb *ejb = DatumGetJsonbP(elems[i]);

            if (JsonContainerIsScalar(&ejb->root))
            {
                /* Scalar (number, string, bool, null) wrapped in
                 * a 1-element scalar-array container — extract it
                 * and push as WJB_ELEM. */
                JsonbIterator *eit = JsonbIteratorInit(&ejb->root);
                JsonbValue ev;
                JsonbIteratorToken er;
                while ((er = JsonbIteratorNext(&eit, &ev, true)) != WJB_DONE)
                {
                    if (er == WJB_ELEM)
                    {
                        pushJsonbValue(&state, WJB_ELEM, &ev);
                        break;
                    }
                }
            }
            else
            {
                /* Object or array element: push it as a binary
                 * payload so its full structure is preserved. */
                JsonbValue wrap;
                wrap.type = jbvBinary;
                wrap.val.binary.len = VARSIZE_ANY_EXHDR(ejb);
                wrap.val.binary.data = &ejb->root;
                pushJsonbValue(&state, WJB_ELEM, &wrap);
            }
        }
        pfree(elems);

        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
    else
    {
        /* Non-array, non-scalar (object) - return null */
        return cypher_make_jsonb_null();
    }
}

/* ============================================================================
 * Extended Math Functions
 * ============================================================================ */

/* log(number) -> natural logarithm */
static Datum
func_log(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(log(cypher_jsonb_to_float8(args[0])));
}

/* log10(number) -> base-10 logarithm */
static Datum
func_log10(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(log10(cypher_jsonb_to_float8(args[0])));
}

/* exp(number) -> e^x */
static Datum
func_exp(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(exp(cypher_jsonb_to_float8(args[0])));
}

/* sin(number) -> sine */
static Datum
func_sin(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(sin(cypher_jsonb_to_float8(args[0])));
}

/* cos(number) -> cosine */
static Datum
func_cos(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(cos(cypher_jsonb_to_float8(args[0])));
}

/* tan(number) -> tangent */
static Datum
func_tan(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(tan(cypher_jsonb_to_float8(args[0])));
}

/* asin(number) -> arcsine */
static Datum
func_asin(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(asin(cypher_jsonb_to_float8(args[0])));
}

/* acos(number) -> arccosine */
static Datum
func_acos(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(acos(cypher_jsonb_to_float8(args[0])));
}

/* atan(number) -> arctangent */
static Datum
func_atan(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(atan(cypher_jsonb_to_float8(args[0])));
}

/* atan2(y, x) -> arctangent of y/x */
static Datum
func_atan2(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(atan2(cypher_jsonb_to_float8(args[0]),
                                        cypher_jsonb_to_float8(args[1])));
}

/* pi() -> 3.141592653589793 */
static Datum
func_pi(Datum *args pg_attribute_unused(),
        bool *arg_nulls pg_attribute_unused(),
        int nargs pg_attribute_unused())
{
    return cypher_make_jsonb_float(M_PI);
}

/* e() -> 2.718281828459045 */
static Datum
func_e(Datum *args pg_attribute_unused(),
       bool *arg_nulls pg_attribute_unused(),
       int nargs pg_attribute_unused())
{
    return cypher_make_jsonb_float(M_E);
}

/* rand() -> random float in [0, 1)
 *
 * Uses `random()` (POSIX).  Not cryptographically secure, which Cypher's
 * `rand()` does not promise. */
static Datum
func_rand(Datum *args pg_attribute_unused(),
          bool *arg_nulls pg_attribute_unused(),
          int nargs pg_attribute_unused())
{
    return cypher_make_jsonb_float((double)random() / (double)PG_INT32_MAX);
}

/* sign(number) -> -1, 0, or 1 */
static Datum
func_sign(Datum *args, bool *arg_nulls, int nargs)
{
    double val;
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    val = cypher_jsonb_to_float8(args[0]);
    if (val > 0) return cypher_make_jsonb_int(1);
    if (val < 0) return cypher_make_jsonb_int(-1);
    return cypher_make_jsonb_int(0);
}

/* isNaN(number) -> boolean */
static Datum
func_isnan(Datum *args, bool *arg_nulls, int nargs)
{
    double val;
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    val = cypher_jsonb_to_float8(args[0]);
    return cypher_make_jsonb_bool(isnan(val));
}

/* haversin(x) -> half versine: (1 - cos(x)) / 2 */
static Datum
func_haversin(Datum *args, bool *arg_nulls, int nargs)
{
    double val;
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    val = cypher_jsonb_to_float8(args[0]);
    return cypher_make_jsonb_float((1.0 - cos(val)) / 2.0);
}

/* cosh(x) -> hyperbolic cosine */
static Datum
func_cosh(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(cosh(cypher_jsonb_to_float8(args[0])));
}

/* sinh(x) -> hyperbolic sine */
static Datum
func_sinh(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(sinh(cypher_jsonb_to_float8(args[0])));
}

/* tanh(x) -> hyperbolic tangent */
static Datum
func_tanh(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(tanh(cypher_jsonb_to_float8(args[0])));
}

/* cot(x) -> cotangent: 1/tan(x) */
static Datum
func_cot(Datum *args, bool *arg_nulls, int nargs)
{
    double val;
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    val = tan(cypher_jsonb_to_float8(args[0]));
    if (val == 0.0)
        return cypher_make_jsonb_float(INFINITY);
    return cypher_make_jsonb_float(1.0 / val);
}

/* coth(x) -> hyperbolic cotangent: cosh(x)/sinh(x) */
static Datum
func_coth(Datum *args, bool *arg_nulls, int nargs)
{
    double val;
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    val = sinh(cypher_jsonb_to_float8(args[0]));
    if (val == 0.0)
        return cypher_make_jsonb_float(INFINITY);
    return cypher_make_jsonb_float(cosh(cypher_jsonb_to_float8(args[0])) / val);
}

/* degrees(radians) -> converts radians to degrees */
static Datum
func_degrees(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(cypher_jsonb_to_float8(args[0]) * 180.0 / M_PI);
}

/* radians(degrees) -> converts degrees to radians */
static Datum
func_radians(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(cypher_jsonb_to_float8(args[0]) * M_PI / 180.0);
}

/* timestamp() -> current epoch milliseconds */
static Datum
func_timestamp(Datum *args, bool *arg_nulls, int nargs)
{
    int ret;
    bool isnull;
    Datum val;

    (void) args;
    (void) arg_nulls;
    (void) nargs;

    SPI_connect();
    ret = SPI_execute("SELECT (EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint", true, 1);
    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        val = SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull);
        if (!isnull)
        {
            int64 ms = DatumGetInt64(val);
            SPI_finish();
            return cypher_make_jsonb_int(ms);
        }
    }
    SPI_finish();
    return cypher_make_jsonb_null();
}

/* isEmpty(list/string/map) -> true if empty */
static Datum
func_isempty(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);

    if (JsonContainerIsScalar(&jb->root))
    {
        /* String: empty if length 0 */
        char *str = cypher_jsonb_to_cstring(args[0]);
        if (str)
        {
            bool empty = (strlen(str) == 0);
            pfree(str);
            return cypher_make_jsonb_bool(empty);
        }
        return cypher_make_jsonb_null();
    }
    else if (JsonContainerIsArray(&jb->root))
    {
        /* List: count elements */
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue v;
        JsonbIteratorToken r;
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
                return cypher_make_jsonb_bool(false);
        }
        return cypher_make_jsonb_bool(true);
    }
    else if (JsonContainerIsObject(&jb->root))
    {
        /* Map: empty if no keys */
        JsonbIterator *it = JsonbIteratorInit(&jb->root);
        JsonbValue v;
        JsonbIteratorToken r;
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_KEY)
                return cypher_make_jsonb_bool(false);
        }
        return cypher_make_jsonb_bool(true);
    }

    return cypher_make_jsonb_null();
}

/* Fetch a node by id via SPI and build its node-jsonb representation.
 * Used by startNode/endNode and any other helper that turns a node id
 * into a full node value.  Returns null jsonb if the node isn't found, or
 * the statement's scope hides it: the id comes from a relationship value,
 * which a map can stand in for. */
static Datum
fetch_node_by_id(int64 node_id)
{
    CypherExecContext *ctx = func_scope_context("startNode/endNode");
    StringInfoData sql;
    int ret;
    Datum result = cypher_make_jsonb_null();

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT node_id, array_to_string(node_labels, ','), properties "
        "FROM pdb_nodes WHERE node_id = %ld",
        (long) node_id);
    if (ctx != NULL)
        cypher_scope_clause(&sql, "pdb_nodes", PDB_SCOPE_NODE, ctx);

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);

    if (ret == SPI_OK_SELECT && SPI_processed > 0)
    {
        bool isnull;
        char *labels;
        Datum props;
        bool props_null;

        (void) SPI_getbinval(SPI_tuptable->vals[0],
                             SPI_tuptable->tupdesc, 1, &isnull);
        labels = SPI_getvalue(SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 2);
        props = SPI_getbinval(SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 3, &props_null);

        result = cypher_build_node_jsonb(node_id,
                                         labels ? labels : "",
                                         props, props_null);
        if (labels) pfree(labels);
    }

    if (SPI_tuptable) SPI_freetuptable(SPI_tuptable);
    return result;
}

/* startNode(relationship) -> start node (full node value, not just id) */
static Datum
func_startnode(Datum *args, bool *arg_nulls, int nargs)
{
    Datum id_val;
    int64 nid;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    id_val = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_START);
    if (DatumGetPointer(id_val) == NULL ||
        cypher_jsonb_is_null_value(id_val))
        return cypher_make_jsonb_null();

    nid = cypher_jsonb_to_int64(id_val);
    return fetch_node_by_id(nid);
}

/* endNode(relationship) -> end node (full node value, not just id) */
static Datum
func_endnode(Datum *args, bool *arg_nulls, int nargs)
{
    Datum id_val;
    int64 nid;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    id_val = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_END);
    if (DatumGetPointer(id_val) == NULL ||
        cypher_jsonb_is_null_value(id_val))
        return cypher_make_jsonb_null();

    nid = cypher_jsonb_to_int64(id_val);
    return fetch_node_by_id(nid);
}

/* elementId(node_or_rel) -> element ID as string (Neo4j compat alias) */
static Datum
func_elementid(Datum *args, bool *arg_nulls, int nargs)
{
    Datum id_val;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    id_val = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_ID);
    if (DatumGetPointer(id_val) == NULL)
        return cypher_make_jsonb_null();

    /* Convert numeric ID to string representation */
    {
        char *id_str = cypher_jsonb_to_cstring(id_val);
        if (id_str)
        {
            Datum result = cypher_make_jsonb_string(id_str);
            pfree(id_str);
            return result;
        }
    }
    return cypher_make_jsonb_null();
}

/* ============================================================================
 * Extended Collection Functions
 * ============================================================================ */

/* tail(list) -> list without first element */
static Datum
func_tail(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    bool skipped_first = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            if (!skipped_first)
            {
                skipped_first = true;
                continue;
            }
            pushJsonbValue(&state, WJB_ELEM, &v);
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* enumerate(list) -> [[0, elem0], [1, elem1], ...]
 * Returns a list of [index, value] pairs, providing positional access
 * in list comprehensions.  A PlexariDB function, not part of openCypher. */
static Datum
func_enumerate(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    int idx = 0;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_null();

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            JsonbParseState *pair_state = NULL;
            JsonbValue idx_val;
            JsonbValue *pair;
            JsonbValue pair_elem;

            /* Build [index, element] pair */
            pushJsonbValue(&pair_state, WJB_BEGIN_ARRAY, NULL);

            idx_val.type = jbvNumeric;
            idx_val.val.numeric = int64_to_numeric((int64) idx);
            pushJsonbValue(&pair_state, WJB_ELEM, &idx_val);

            pushJsonbValue(&pair_state, WJB_ELEM, &v);

            pair = pushJsonbValue(&pair_state, WJB_END_ARRAY, NULL);

            /* Add [index, elem] as element of outer array */
            pair_elem.type = jbvBinary;
            pair_elem.val.binary.data = &JsonbValueToJsonb(pair)->root;
            pair_elem.val.binary.len = VARSIZE_ANY_EXHDR(
                JsonbValueToJsonb(pair));
            pushJsonbValue(&state, WJB_ELEM, &pair_elem);

            idx++;
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* ============================================================================
 * Collection utility functions: coll.*
 * ============================================================================ */

/* Helper: compare two JsonbValues for sorting/min/max.
 * Returns <0, 0, >0 like strcmp. Compares by type then value. */
static int
jsonb_value_compare(const JsonbValue *a, const JsonbValue *b)
{
    /* Different types: order by type enum value */
    if (a->type != b->type)
        return (int)a->type - (int)b->type;

    switch (a->type)
    {
        case jbvNull:
            return 0;
        case jbvBool:
            return (int)a->val.boolean - (int)b->val.boolean;
        case jbvNumeric:
        {
            Datum res = DirectFunctionCall2(numeric_cmp,
                NumericGetDatum(a->val.numeric),
                NumericGetDatum(b->val.numeric));
            return DatumGetInt32(res);
        }
        case jbvString:
        {
            int len = a->val.string.len < b->val.string.len
                    ? a->val.string.len : b->val.string.len;
            int cmp = memcmp(a->val.string.val, b->val.string.val, len);
            if (cmp != 0) return cmp;
            return a->val.string.len - b->val.string.len;
        }
        case jbvBinary:
            /* Object or array container: structural comparison.
             * Without this, every object/array compared equal, so
             * coll.distinct/coll.indexOf over lists of nodes or
             * relationships collapsed everything to one element. */
            return compareJsonbContainers(
                (JsonbContainer *) a->val.binary.data,
                (JsonbContainer *) b->val.binary.data);
        default:
            return 0;
    }
}

/*
 * Element equality for the collection functions
 *
 * The coll.* and apoc.coll.* functions compare elements as Cypher does, and
 * as their SQL twins in sql/extension/007_apoc.sql do through jsonb
 * equality:
 *   - a membership test (contains, indexOf) matches an element when
 *     Cypher's = is true: 1 and 1.0 match at any depth of a list or map,
 *     the string '1' and the number 1 do not, and a null matches nothing;
 *   - a set operation (toSet, distinct, union, intersection, subtract)
 *     keeps the first of each value under DISTINCT's equivalence, a null
 *     being one value.
 * Both read the canonical key (cypher_value_canonical_key), so a test is a
 * hash lookup of that key, never a comparison of serialized text.
 */

/* The canonical key of a list element: the empty string for a null, which
 * no other value's key is. */
static char *
coll_elem_key(JsonbValue *v)
{
    StringInfoData key;

    initStringInfo(&key);
    if (v->type != jbvNull)
        cypher_value_canonical_key(&key, JsonbPGetDatum(JsonbValueToJsonb(v)));
    return key.data;
}

/* True when a value argument is Cypher's null (a jsonb null scalar). */
static bool
coll_value_is_null(Datum value)
{
    Jsonb      *jb = DatumGetJsonbP(value);
    JsonbValue  sc;

    if (!JB_ROOT_IS_SCALAR(jb))
        return false;
    JsonbExtractScalar(&jb->root, &sc);
    return sc.type == jbvNull;
}

/* The canonical key of a value argument that is not null. */
static char *
coll_value_key(Datum value)
{
    StringInfoData key;

    initStringInfo(&key);
    cypher_value_canonical_key(&key, value);
    return key.data;
}

static uint32
coll_key_hash(const void *key, Size keysize)
{
    const char *s = *(char *const *) key;

    (void) keysize;
    return hash_bytes((const unsigned char *) s, (int) strlen(s));
}

static int
coll_key_match(const void *key1, const void *key2, Size keysize)
{
    (void) keysize;
    return strcmp(*(char *const *) key1, *(char *const *) key2);
}

/* A set of canonical keys; each entry is the key's pointer, which stays
 * valid in the caller's context. */
static HTAB *
coll_keyset_create(void)
{
    HASHCTL     ctl;

    memset(&ctl, 0, sizeof(ctl));
    ctl.keysize = sizeof(char *);
    ctl.entrysize = sizeof(char *);
    ctl.hash = coll_key_hash;
    ctl.match = coll_key_match;
    ctl.hcxt = CurrentMemoryContext;
    return hash_create("collection element keys", 64, &ctl,
                       HASH_ELEM | HASH_FUNCTION | HASH_COMPARE | HASH_CONTEXT);
}

/* Add a key; true when the set did not hold it yet. */
static bool
coll_keyset_add(HTAB *set, char *key)
{
    bool        found;

    hash_search(set, &key, HASH_ENTER, &found);
    return !found;
}

static bool
coll_keyset_has(HTAB *set, char *key)
{
    bool        found;

    hash_search(set, &key, HASH_FIND, &found);
    return found;
}

/* The keys of every element of a jsonb array. */
static HTAB *
coll_keyset_of(Jsonb *list)
{
    HTAB       *set = coll_keyset_create();
    JsonbIterator *it = JsonbIteratorInit(&list->root);
    JsonbValue  v;
    JsonbIteratorToken r;

    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        if (r == WJB_ELEM)
            coll_keyset_add(set, coll_elem_key(&v));
    return set;
}

/* coll.distinct(list) — each value once, the first of each kept */
static Datum
func_coll_distinct(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    HTAB *seen;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    seen = coll_keyset_create();
    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && coll_keyset_add(seen, coll_elem_key(&v)))
            pushJsonbValue(&state, WJB_ELEM, &v);
    }
    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    hash_destroy(seen);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* coll.flatten(list, depth?) — flatten nested lists */
static Datum
func_coll_flatten(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    int depth = 1;  /* APOC flattens one level by default */

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    if (nargs >= 2 && !arg_nulls[1])
        depth = (int) cypher_jsonb_to_float8(args[1]);

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    /* Use the existing apoc flatten logic inline */
    {
        Datum result = DirectFunctionCall2(apoc_coll_flatten,
                                           JsonbPGetDatum(jb),
                                           Int32GetDatum(depth));
        return result;
    }
}

/* coll.indexOf(list, value) — the first index of an element = value, -1
 * when none is; null for a null value, as Cypher's IN answers it. */
static Datum
func_coll_indexof(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    char *needle;
    int idx = 0;

    if (nargs < 2 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();
    if (arg_nulls[1] || coll_value_is_null(args[1]))
        return cypher_make_jsonb_null();

    needle = coll_value_key(args[1]);
    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            if (strcmp(coll_elem_key(&v), needle) == 0)
                return cypher_make_jsonb_int(idx);
            idx++;
        }
    }

    return cypher_make_jsonb_int(-1);
}

/* coll.insert(list, index, value) — insert value at position */
static Datum
func_coll_insert(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    int insert_idx;
    int cur_idx = 0;
    bool inserted = false;

    if (nargs < 3 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    insert_idx = (int) cypher_jsonb_to_float8(args[1]);

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            if (cur_idx == insert_idx && !inserted)
            {
                /* Insert the new value */
                Jsonb *new_jb = DatumGetJsonbP(args[2]);
                JsonbValue new_v;
                if (JsonContainerIsScalar(&new_jb->root))
                    JsonbExtractScalar(&new_jb->root, &new_v);
                else
                {
                    new_v.type = jbvBinary;
                    new_v.val.binary.data = &new_jb->root;
                    new_v.val.binary.len = VARSIZE_ANY_EXHDR(new_jb);
                }
                pushJsonbValue(&state, WJB_ELEM, &new_v);
                inserted = true;
            }
            pushJsonbValue(&state, WJB_ELEM, &v);
            cur_idx++;
        }
    }

    /* Insert at end if index >= size */
    if (!inserted)
    {
        Jsonb *new_jb = DatumGetJsonbP(args[2]);
        JsonbValue new_v;
        if (JsonContainerIsScalar(&new_jb->root))
            JsonbExtractScalar(&new_jb->root, &new_v);
        else
        {
            new_v.type = jbvBinary;
            new_v.val.binary.data = &new_jb->root;
            new_v.val.binary.len = VARSIZE_ANY_EXHDR(new_jb);
        }
        pushJsonbValue(&state, WJB_ELEM, &new_v);
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* coll.max(list) — return largest element */
static Datum
func_coll_max(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbValue best;
    bool found = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && v.type != jbvNull)
        {
            if (!found || jsonb_value_compare(&v, &best) > 0)
            {
                best = v;
                found = true;
            }
        }
    }

    if (!found)
        return cypher_make_jsonb_null();

    return JsonbPGetDatum(JsonbValueToJsonb(&best));
}

/* coll.min(list) — return smallest element */
static Datum
func_coll_min(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbValue best;
    bool found = false;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && v.type != jbvNull)
        {
            if (!found || jsonb_value_compare(&v, &best) < 0)
            {
                best = v;
                found = true;
            }
        }
    }

    if (!found)
        return cypher_make_jsonb_null();

    return JsonbPGetDatum(JsonbValueToJsonb(&best));
}

/* coll.remove(list, index) — remove element at index */
static Datum
func_coll_remove(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    int remove_idx;
    int cur_idx = 0;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    remove_idx = (int) cypher_jsonb_to_float8(args[1]);

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            if (cur_idx != remove_idx)
                pushJsonbValue(&state, WJB_ELEM, &v);
            cur_idx++;
        }
    }

    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* coll.sort(list) — sort in ascending order */
static Datum
func_coll_sort(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    JsonbParseState *state = NULL;
    JsonbValue *result;
    JsonbValue *elems;
    int elem_count = 0;
    int capacity = 64;
    int i, j;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
        return cypher_make_jsonb_null();

    elems = palloc(capacity * sizeof(JsonbValue));

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM)
        {
            if (elem_count >= capacity)
            {
                if (capacity > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("array too large")));
                capacity *= 2;
                elems = repalloc(elems, capacity * sizeof(JsonbValue));
            }
            elems[elem_count++] = v;
        }
    }

    /* Insertion sort (stable, simple, fine for typical list sizes) */
    for (i = 1; i < elem_count; i++)
    {
        JsonbValue key = elems[i];
        j = i - 1;
        while (j >= 0 && jsonb_value_compare(&elems[j], &key) > 0)
        {
            elems[j + 1] = elems[j];
            j--;
        }
        elems[j + 1] = key;
    }

    pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
    for (i = 0; i < elem_count; i++)
        pushJsonbValue(&state, WJB_ELEM, &elems[i]);
    result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);

    pfree(elems);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/*
 * toBoolean(value) and toBooleanOrNull(value), read as Neo4j 5 reads them:
 *
 *   - a boolean is returned as it is, null as null;
 *   - an integer is false when it is zero and true otherwise;
 *   - a string is true or false when, with leading and trailing white
 *     space removed, it spells "true" or "false" in any case, and null
 *     otherwise.  Other strings, "1" and "0" among them, are null.
 *
 * Any other value (a float, a list, a map, a node, a relationship, a path)
 * is a type error for toBoolean and null for toBooleanOrNull.
 */
static Datum
to_boolean(Datum *args, bool *arg_nulls, int nargs, bool or_null)
{
    Jsonb      *jb;
    JsonbValue  scalar;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    jb = DatumGetJsonbP(args[0]);
    if (JsonContainerIsScalar(&jb->root))
    {
        JsonbExtractScalar(&jb->root, &scalar);

        if (scalar.type == jbvNull)
            return cypher_make_jsonb_null();
        if (scalar.type == jbvBool)
            return cypher_make_jsonb_bool(scalar.val.boolean);
        if (scalar.type == jbvNumeric && jsonb_datum_is_integer(args[0]))
        {
            int64       iv = 0;

            /* An integer past the 64-bit range is not zero. */
            if (cypher_numeric_to_int64_checked(scalar.val.numeric, &iv)
                != CYPHER_INT_OK)
                return cypher_make_jsonb_bool(true);
            return cypher_make_jsonb_bool(iv != 0);
        }
        if (scalar.type == jbvString)
        {
            const char *p = scalar.val.string.val;
            int         len = scalar.val.string.len;

            /* Java's String.trim: every character up to the space. */
            while (len > 0 && (unsigned char) p[0] <= ' ')
            {
                p++;
                len--;
            }
            while (len > 0 && (unsigned char) p[len - 1] <= ' ')
                len--;
            if (len == 4 && pg_strncasecmp(p, "true", 4) == 0)
                return cypher_make_jsonb_bool(true);
            if (len == 5 && pg_strncasecmp(p, "false", 5) == 0)
                return cypher_make_jsonb_bool(false);
            return cypher_make_jsonb_null();
        }
    }

    if (or_null)
        return cypher_make_jsonb_null();
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("TypeError: InvalidArgumentValue — "
                    "toBoolean() requires BOOLEAN, INTEGER or STRING, "
                    "got %s", cypher_jsonb_type_name(args[0])),
             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
    return cypher_make_jsonb_null();    /* unreachable */
}

/* toBoolean(value) -> boolean; see to_boolean. */
static Datum
func_toboolean(Datum *args, bool *arg_nulls, int nargs)
{
    return to_boolean(args, arg_nulls, nargs, false);
}

/* toBooleanOrNull(value) -> boolean or null; see to_boolean. */
static Datum
func_tobooleanornull(Datum *args, bool *arg_nulls, int nargs)
{
    return to_boolean(args, arg_nulls, nargs, true);
}

/* shortestPath(node_a, node_b) -> list of node IDs in path
 * Uses BFS via SPI to find the shortest undirected path between two nodes.
 * Visited set uses O(1) hash table. Queue size bounded by GUC.  The walk
 * reads the statement's graph and scope: both ends visible (a map can
 * stand in for a node), and only visible edges between visible nodes. */
static Datum
func_shortest_path(Datum *args, bool *arg_nulls, int nargs)
{
    CypherExecContext *ctx = func_scope_context("shortestPath");
    int64 start_id, end_id;
    Datum id_a, id_b;

    /* Queue for BFS */
    int64 *queue = NULL;
    int64 *parent_ids = NULL;
    int queue_head = 0, queue_tail = 0, queue_cap = 0;
    bool found = false;

    /* Visited tracking - O(1) hash table */
    HASHCTL hash_ctl;
    HTAB *visited_htab = NULL;
    int max_visited;

    JsonbParseState *jb_state = NULL;
    JsonbValue *result;
    JsonbValue elem;
    int i;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    id_a = cypher_jsonb_get_field(args[0], PDB_KEY_SYS_ID);
    id_b = cypher_jsonb_get_field(args[1], PDB_KEY_SYS_ID);
    if (DatumGetPointer(id_a) == NULL || DatumGetPointer(id_b) == NULL)
        return cypher_make_jsonb_null();

    start_id = cypher_jsonb_to_int64(id_a);
    end_id = cypher_jsonb_to_int64(id_b);

    if (ctx != NULL)
    {
        StringInfoData vsql;
        uint64      want = (start_id == end_id) ? 1 : 2;
        uint64      got = 0;

        initStringInfo(&vsql);
        appendStringInfo(&vsql,
            "SELECT node_id FROM pdb_nodes WHERE node_id IN (%ld, %ld)",
            (long) start_id, (long) end_id);
        cypher_scope_clause(&vsql, "pdb_nodes", PDB_SCOPE_NODE, ctx);
        if (SPI_execute(vsql.data, true, 0) == SPI_OK_SELECT)
            got = SPI_processed;
        if (SPI_tuptable)
            SPI_freetuptable(SPI_tuptable);
        pfree(vsql.data);
        if (got < want)
            return cypher_make_jsonb_null();
    }

    if (start_id == end_id)
    {
        /* Trivial path: just the node itself */
        pushJsonbValue(&jb_state, WJB_BEGIN_ARRAY, NULL);
        elem.type = jbvNumeric;
        elem.val.numeric = int64_to_numeric(start_id);
        pushJsonbValue(&jb_state, WJB_ELEM, &elem);
        result = pushJsonbValue(&jb_state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    /* The visited limit is plexaridb.cypher_max_visited_nodes, or 500K
     * when that setting is 0 (disabled). */
    max_visited = plexaridb_cypher_max_visited_nodes > 0
                  ? plexaridb_cypher_max_visited_nodes : 500000;

    /* Initialize O(1) hash table for visited nodes */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(int64);
    hash_ctl.hcxt = CurrentMemoryContext;
    visited_htab = hash_create("shortestpath_visited", 256,
                               &hash_ctl,
                               HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    hash_search(visited_htab, &start_id, HASH_ENTER, NULL);

    /* Initialize BFS queue */
    queue_cap = 256;
    queue = palloc(queue_cap * sizeof(int64));
    parent_ids = palloc(queue_cap * sizeof(int64));
    queue[0] = start_id;
    parent_ids[0] = -1;
    queue_tail = 1;

    while (queue_head < queue_tail && !found)
    {
        int64 current = queue[queue_head];
        StringInfoData sql;
        int ret, j;

        CHECK_FOR_INTERRUPTS();

        /* Safety limit on BFS expansion (GUC-based) */
        if (hash_get_num_entries(visited_htab) > (long) max_visited)
        {
            /* Refuse rather than warn and stop: "no path" for a path
             * that exists beyond the cap would be a wrong answer, and a
             * warning is a notice most clients never read. */
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("shortestPath visited %ld nodes without "
                            "finding the target (cap: %d); a longer path "
                            "may exist and \"no path\" would be wrong",
                            hash_get_num_entries(visited_htab),
                            max_visited),
                     PDB_ERRDETAIL(PDB_ERR_LIMIT_VISITED_NODES),
                     errhint("Raise plexaridb.cypher_max_visited_nodes or "
                             "bound the pattern's depth.")));
        }

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT CASE WHEN e.from_node = %ld THEN e.to_node "
            "ELSE e.from_node END AS neighbor "
            "FROM pdb_edges e WHERE (e.from_node = %ld OR e.to_node = %ld)",
            (long) current, (long) current, (long) current);
        if (ctx != NULL)
            cypher_scope_clause(&sql, "e", PDB_SCOPE_EDGE, ctx);

        ret = SPI_execute(sql.data, true, 0);
        pfree(sql.data);

        if (ret != SPI_OK_SELECT)
        {
            queue_head++;
            continue;
        }

        for (j = 0; j < (int) SPI_processed; j++)
        {
            bool isnull;
            int64 neighbor;
            bool hash_found;

            if (j % 1000 == 0)
                CHECK_FOR_INTERRUPTS();

            neighbor = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[j],
                              SPI_tuptable->tupdesc, 1, &isnull));
            if (isnull) continue;

            /* Check visited via hash table — O(1) */
            hash_search(visited_htab, &neighbor, HASH_FIND, &hash_found);
            if (hash_found) continue;

            /* Add to visited */
            hash_search(visited_htab, &neighbor, HASH_ENTER, NULL);

            /* Enqueue */
            if (queue_tail >= queue_cap)
            {
                int new_cap = queue_cap * 2;
                int64 *new_q = palloc(new_cap * sizeof(int64));
                int64 *new_p = palloc(new_cap * sizeof(int64));
                memcpy(new_q, queue, queue_tail * sizeof(int64));
                memcpy(new_p, parent_ids, queue_tail * sizeof(int64));
                queue = new_q;
                parent_ids = new_p;
                queue_cap = new_cap;
            }
            queue[queue_tail] = neighbor;
            parent_ids[queue_tail] = queue_head;
            queue_tail++;

            if (neighbor == end_id)
            {
                found = true;
                break;
            }
        }

        queue_head++;
    }

    hash_destroy(visited_htab);

    if (!found)
        return cypher_make_jsonb_null();

    /* Reconstruct path backwards from end to start */
    {
        int path_len = 0;
        int64 *path = palloc(queue_tail * sizeof(int64));
        int idx = queue_tail - 1;  /* Last enqueued was the target */

        /* Find the target in queue */
        for (i = queue_tail - 1; i >= 0; i--)
        {
            if (queue[i] == end_id)
            {
                idx = i;
                break;
            }
        }

        /* Walk back via parent pointers */
        while (idx >= 0)
        {
            path[path_len++] = queue[idx];
            idx = (int) parent_ids[idx];
        }

        /* Build JSONB array in correct (forward) order */
        pushJsonbValue(&jb_state, WJB_BEGIN_ARRAY, NULL);
        for (i = path_len - 1; i >= 0; i--)
        {
            elem.type = jbvNumeric;
            elem.val.numeric = int64_to_numeric(path[i]);
            pushJsonbValue(&jb_state, WJB_ELEM, &elem);
        }
        result = pushJsonbValue(&jb_state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
}

/* ============================================================================
 * Vector Functions
 * ============================================================================ */

/*
 * Helper: extract a JSONB array of numbers into a double array.
 * Returns count of elements, or -1 on failure.
 */
static int
jsonb_array_to_doubles(Datum jb_datum, double **out)
{
    Jsonb *jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    int capacity = 16;
    int count = 0;
    double *arr;

    if (DatumGetPointer(jb_datum) == NULL)
        return -1;

    jb = DatumGetJsonbP(jb_datum);
    if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
        return -1;

    arr = palloc(capacity * sizeof(double));
    it = JsonbIteratorInit(&jb->root);
    r = JsonbIteratorNext(&it, &v, true);   /* WJB_BEGIN_ARRAY */

    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_END_ARRAY)
    {
        if (r != WJB_ELEM)
            continue;

        if (count >= capacity)
        {
            if (capacity > INT_MAX / 2)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("array too large")));
            capacity *= 2;
            arr = repalloc(arr, capacity * sizeof(double));
        }

        if (v.type == jbvNumeric)
            arr[count++] = cypher_numeric_to_float8(v.val.numeric);
        else if (v.type == jbvNull)
            arr[count++] = 0.0;
        else
            arr[count++] = 0.0;
    }

    *out = arr;
    return count;
}

/*
 * The vector functions' arguments: true when one is null (the answer is
 * null); an argument that is neither null nor a list is a TypeError naming
 * the function, not a null that a WHERE then drops every row on.
 */
static bool
vector_args_null(const char *fn, Datum *args, bool *nulls, int nargs)
{
    int i;

    for (i = 0; i < nargs; i++)
        if (nulls[i] || cypher_jsonb_is_null_value(args[i]))
            return true;
    for (i = 0; i < nargs; i++)
    {
        Jsonb *jb = DatumGetJsonbP(args[i]);

        if (JsonContainerIsScalar(&jb->root) || !JsonContainerIsArray(&jb->root))
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "%s expects lists of numbers, got %s", fn,
                            cypher_jsonb_type_name(args[i])),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
    }
    return false;
}

/*
 * cosineSimilarity(list1, list2)
 * Computes cosine similarity between two JSONB arrays of numbers.
 */
static Datum
func_cosine_similarity(Datum *args, bool *nulls, int nargs)
{
    double *v1, *v2;
    int n1, n2, i, n;
    double dot = 0.0, mag1 = 0.0, mag2 = 0.0;

    if (nargs < 2 || vector_args_null("cosineSimilarity", args, nulls, 2))
        return cypher_make_jsonb_null();

    n1 = jsonb_array_to_doubles(args[0], &v1);
    n2 = jsonb_array_to_doubles(args[1], &v2);

    if (n1 <= 0 || n2 <= 0)
        return cypher_make_jsonb_null();

    n = (n1 < n2) ? n1 : n2;

    for (i = 0; i < n; i++)
    {
        dot  += v1[i] * v2[i];
        mag1 += v1[i] * v1[i];
        mag2 += v2[i] * v2[i];
    }

    pfree(v1);
    pfree(v2);

    if (mag1 == 0.0 || mag2 == 0.0)
        return cypher_make_jsonb_float(0.0);

    return cypher_make_jsonb_float(dot / (sqrt(mag1) * sqrt(mag2)));
}

/*
 * euclideanDistance(list1, list2)
 * Computes L2 (Euclidean) distance between two JSONB arrays of numbers.
 */
static Datum
func_euclidean_distance(Datum *args, bool *nulls, int nargs)
{
    double *v1, *v2;
    int n1, n2, i, n;
    double sum = 0.0, diff;

    if (nargs < 2 || vector_args_null("euclideanDistance", args, nulls, 2))
        return cypher_make_jsonb_null();

    n1 = jsonb_array_to_doubles(args[0], &v1);
    n2 = jsonb_array_to_doubles(args[1], &v2);

    if (n1 <= 0 || n2 <= 0)
        return cypher_make_jsonb_null();

    n = (n1 < n2) ? n1 : n2;

    for (i = 0; i < n; i++)
    {
        diff = v1[i] - v2[i];
        sum += diff * diff;
    }

    pfree(v1);
    pfree(v2);

    return cypher_make_jsonb_float(sqrt(sum));
}

/*
 * dotProduct(list1, list2)
 * Computes dot product of two JSONB arrays of numbers.
 */
static Datum
func_dot_product(Datum *args, bool *nulls, int nargs)
{
    double *v1, *v2;
    int n1, n2, i, n;
    double dot = 0.0;

    if (nargs < 2 || vector_args_null("dotProduct", args, nulls, 2))
        return cypher_make_jsonb_null();

    n1 = jsonb_array_to_doubles(args[0], &v1);
    n2 = jsonb_array_to_doubles(args[1], &v2);

    if (n1 <= 0 || n2 <= 0)
        return cypher_make_jsonb_null();

    n = (n1 < n2) ? n1 : n2;

    for (i = 0; i < n; i++)
        dot += v1[i] * v2[i];

    pfree(v1);
    pfree(v2);

    return cypher_make_jsonb_float(dot);
}

/*
 * l2Norm(list)
 * Computes L2 norm (magnitude) of a JSONB array of numbers.
 */
static Datum
func_l2_norm(Datum *args, bool *nulls, int nargs)
{
    double *v;
    int n, i;
    double sum = 0.0;

    if (nargs < 1 || vector_args_null("l2Norm", args, nulls, 1))
        return cypher_make_jsonb_null();

    n = jsonb_array_to_doubles(args[0], &v);
    if (n <= 0)
        return cypher_make_jsonb_null();

    for (i = 0; i < n; i++)
        sum += v[i] * v[i];

    pfree(v);

    return cypher_make_jsonb_float(sqrt(sum));
}

/* ============================================================================
 * Geospatial Functions
 *
 * point({latitude: X, longitude: Y}) → JSONB map (WGS-84)
 * point({x: X, y: Y}) → JSONB map (Cartesian)
 * distance(point1, point2) → distance in meters (WGS-84) or Euclidean (Cartesian)
 * point.withinBBox(point, lowerLeft, upperRight) → boolean
 * point.withinDistance(point, center, distance) → boolean
 * bearing(point1, point2) → initial bearing in degrees
 * ============================================================================ */

/* The coordinate reference systems Cypher names, and the numbers of their
 * spatial reference identifiers. */
static const struct
{
    const char *name;
    int srid;
} point_systems[] = {
    {"cartesian", POINT_SRID_CARTESIAN},
    {"cartesian-3d", POINT_SRID_CARTESIAN_3D},
    {"wgs-84", POINT_SRID_WGS84},
    {"wgs-84-3d", POINT_SRID_WGS84_3D},
};

/* The identifier of a system by its name, in any case; 0 for a name Cypher
 * does not have. */
int
cypher_point_srid_by_name(const char *name, int len)
{
    int i;

    for (i = 0; i < (int)lengthof(point_systems); i++)
        if (len == (int)strlen(point_systems[i].name) &&
            pg_strncasecmp(name, point_systems[i].name, len) == 0)
            return point_systems[i].srid;
    return 0;
}

/* The name of a system by its identifier, or NULL. */
static const char *
point_system_name(double srid)
{
    int i;

    for (i = 0; i < (int)lengthof(point_systems); i++)
        if (srid == point_systems[i].srid)
            return point_systems[i].name;
    return NULL;
}

/*
 * The members of a map that name its coordinate reference system: crs, a
 * name, and srid, a number.  Cypher takes both keys in any case.  *crs and
 * *srid have type jbvNull with *has_crs and *has_srid set where the map
 * holds a null.
 */
static void
point_system_members(Datum map, JsonbValue *crs, bool *has_crs, JsonbValue *srid, bool *has_srid)
{
    Jsonb *jb = DatumGetJsonbP(map);
    JsonbIterator *it;
    JsonbIteratorToken r;
    JsonbValue v;

    *has_crs = *has_srid = false;
    if (!JsonContainerIsObject(&jb->root))
        return;
    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        bool is_crs, is_srid;

        if (r != WJB_KEY)
            continue;
        is_crs = v.val.string.len == 3 && pg_strncasecmp(v.val.string.val, "crs", 3) == 0;
        is_srid = v.val.string.len == 4 && pg_strncasecmp(v.val.string.val, "srid", 4) == 0;
        (void)JsonbIteratorNext(&it, &v, true);
        if (is_crs)
        {
            *crs = v;
            *has_crs = true;
        }
        else if (is_srid)
        {
            *srid = v;
            *has_srid = true;
        }
    }
}

/*
 * Whether a map with x and y holds a longitude and a latitude: its crs or
 * srid names a WGS-84 system.  point() writes such a point with longitude
 * and latitude; a stored value or a parameter that point() did not make can
 * hold x and y.
 */
static bool
point_xy_is_wgs84(Datum map)
{
    JsonbValue crs, srid;
    bool has_crs, has_srid;
    int id = 0;

    point_system_members(map, &crs, &has_crs, &srid, &has_srid);
    if (has_crs && crs.type == jbvString)
        id = cypher_point_srid_by_name(crs.val.string.val, crs.val.string.len);
    else if (has_srid && srid.type == jbvNumeric)
    {
        double d = cypher_numeric_to_float8(srid.val.numeric);

        return d == POINT_SRID_WGS84 || d == POINT_SRID_WGS84_3D;
    }
    return id == POINT_SRID_WGS84 || id == POINT_SRID_WGS84_3D;
}

/* The coordinates of a point, longitude or x first, and its system. */
typedef struct PointCoords
{
    double x;
    double y;
    double z; /* 0 where the point has two coordinates */
    bool has_z;
    bool wgs84;
} PointCoords;

/* One coordinate, which is not null, as a double.  A value that is not a
 * finite number is an error. */
static double
point_coordinate(Datum value)
{
    double d;

    if (strcmp(cypher_jsonb_type_name(value), "NUMBER") != 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("a coordinate of a point must be a number, not a %s",
                               cypher_jsonb_type_name(value))));
    d = cypher_jsonb_to_float8(value);
    if (isnan(d) || isinf(d))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("a coordinate of a point must be finite")));
    return d;
}

/* A longitude in degrees as the same meridian's from -180 to 180.  The ends
 * stay as they are written. */
static double
point_wrap_longitude(double lon)
{
    if (fabs(lon) <= 180.0)
        return lon;
    lon = fmod(lon, 360.0);
    if (lon > 180.0)
        return lon - 360.0;
    if (lon < -180.0)
        return lon + 360.0;
    return lon;
}

/*
 * Reads the coordinates a map holds under the keys of a point: x, y and z,
 * or longitude, latitude and z or height.  *geographic says which keys.
 * Returns false where one is null.
 */
static bool
point_read_coordinates(Datum map, PointCoords *p, bool *geographic)
{
    Datum x, y, z;

    x = cypher_jsonb_get_field(map, "x");
    y = cypher_jsonb_get_field(map, "y");
    z = cypher_jsonb_get_field(map, "z");
    *geographic = (x == (Datum)0 || y == (Datum)0);
    if (*geographic)
    {
        x = cypher_jsonb_get_field(map, "longitude");
        y = cypher_jsonb_get_field(map, "latitude");
        if (z == (Datum)0)
            z = cypher_jsonb_get_field(map, "height");
        if (x == (Datum)0 || y == (Datum)0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("point() requires latitude/longitude or x/y keys")));
    }
    p->has_z = (z != (Datum)0);

    /* A null anywhere makes the point null, whatever the others hold. */
    if (cypher_jsonb_is_null_value(x) || cypher_jsonb_is_null_value(y) ||
        (p->has_z && cypher_jsonb_is_null_value(z)))
        return false;
    p->x = point_coordinate(x);
    p->y = point_coordinate(y);
    p->z = p->has_z ? point_coordinate(z) : 0.0;
    return true;
}

/*
 * The coordinates and system of a point, or of a map a function on points
 * takes for one.  Returns false where a coordinate is null, as the point
 * would be.  A longitude past the antimeridian, which a map can hold, stays
 * as it is: the corners of a polygon across it are read in the plane.
 */
static bool
point_extract(Datum point, PointCoords *p)
{
    bool geographic;

    if (!point_read_coordinates(point, p, &geographic))
        return false;
    p->wgs84 = geographic || point_xy_is_wgs84(point);
    return true;
}

/* Whether two points are in one coordinate reference system. */
static bool
point_same_system(const PointCoords *a, const PointCoords *b)
{
    return a->wgs84 == b->wgs84 && a->has_z == b->has_z;
}

/*
 * point(map)
 *
 * The coordinates are x and y, with z for a third, or longitude and
 * latitude, with height or z.  crs or srid names the coordinate reference
 * system; without one, x and y are Cartesian.  As in Neo4j, a system Cypher
 * does not have, one with another number of dimensions than the
 * coordinates, a Cartesian one for a longitude and latitude, and both keys
 * at once are errors.  A null coordinate, crs or srid gives null, a
 * coordinate that is not a finite number and a latitude past a pole are
 * errors, and a longitude past the antimeridian is taken as the same
 * meridian's from -180 to 180.
 *
 * A WGS-84 point is stored with longitude and latitude however it was
 * written, so that two equal points are equal maps.
 */
static Datum
func_point(Datum *args, bool *nulls, int nargs)
{
    PointCoords p;
    JsonbValue crs, srid;
    bool has_crs, has_srid, geographic;
    int id;
    const char *keys[4];
    Datum values[4];
    int n = 0;

    if (nargs < 1 || nulls[0])
        return cypher_make_jsonb_null();
    if (!point_read_coordinates(args[0], &p, &geographic))
        return cypher_make_jsonb_null();

    point_system_members(args[0], &crs, &has_crs, &srid, &has_srid);
    if ((has_crs && crs.type == jbvNull) || (has_srid && srid.type == jbvNull))
        return cypher_make_jsonb_null();
    if (has_crs && has_srid)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("point() takes crs or srid, not both")));
    if (has_crs)
    {
        if (crs.type != jbvString)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("point() requires crs to be a string")));
        id = cypher_point_srid_by_name(crs.val.string.val, crs.val.string.len);
        if (id == 0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("unknown coordinate reference system: %s",
                                   pnstrdup(crs.val.string.val, crs.val.string.len)),
                            errhint("Cypher has cartesian, cartesian-3d, wgs-84 and wgs-84-3d.")));
    }
    else if (has_srid)
    {
        double d;

        if (srid.type != jbvNumeric)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("point() requires srid to be an integer")));
        d = cypher_numeric_to_float8(srid.val.numeric);
        if (point_system_name(d) == NULL)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("unknown coordinate reference system: srid %s",
                                   DatumGetCString(DirectFunctionCall1(
                                       numeric_out, NumericGetDatum(srid.val.numeric)))),
                            errhint("Cypher has 7203 (cartesian), 9157 (cartesian-3d), 4326 "
                                    "(wgs-84) and 4979 (wgs-84-3d).")));
        id = (int)d;
    }
    else if (geographic)
        id = p.has_z ? POINT_SRID_WGS84_3D : POINT_SRID_WGS84;
    else
        id = p.has_z ? POINT_SRID_CARTESIAN_3D : POINT_SRID_CARTESIAN;

    p.wgs84 = (id == POINT_SRID_WGS84 || id == POINT_SRID_WGS84_3D);
    if (geographic && !p.wgs84)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("a point with longitude and latitude cannot have the coordinate "
                               "reference system %s",
                               point_system_name(id))));
    if (p.has_z != (id == POINT_SRID_WGS84_3D || id == POINT_SRID_CARTESIAN_3D))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("the coordinate reference system %s does not take %d coordinates",
                               point_system_name(id), p.has_z ? 3 : 2)));

    if (p.wgs84)
    {
        if (fabs(p.y) > 90.0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("the latitude of a point must be from -90 to 90")));
        p.x = point_wrap_longitude(p.x);
    }

    keys[n] = p.wgs84 ? "latitude" : "x";
    values[n++] = cypher_make_jsonb_float(p.wgs84 ? p.y : p.x);
    keys[n] = p.wgs84 ? "longitude" : "y";
    values[n++] = cypher_make_jsonb_float(p.wgs84 ? p.x : p.y);
    if (p.has_z)
    {
        keys[n] = p.wgs84 ? "height" : "z";
        values[n++] = cypher_make_jsonb_float(p.z);
    }
    keys[n] = "srid";
    values[n++] = cypher_make_jsonb_int(id);
    return make_jsonb_map(keys, values, n);
}

/*
 * The fields a point has beside those its map holds: crs in every system,
 * and x, y and z of a WGS-84 point, whose map holds longitude, latitude and
 * height.  Returns (Datum) 0 for another field, and for a map that is not
 * exactly a point's: coordinates and a srid Cypher has, and nothing else.
 */
Datum
cypher_point_computed_accessor(Datum map, const char *prop)
{
    Jsonb *jb = DatumGetJsonbP(map);
    Datum x, y, z, srid;
    const char *crs;
    bool is_crs = strcmp(prop, "crs") == 0;

    if (!is_crs && strcmp(prop, "x") != 0 && strcmp(prop, "y") != 0 && strcmp(prop, "z") != 0)
        return (Datum)0;
    if (!JsonContainerIsObject(&jb->root) || !point_coordinates(map, &x, &y, &z) ||
        JsonContainerSize(&jb->root) != (DatumGetPointer(z) != NULL ? 4 : 3))
        return (Datum)0;
    srid = cypher_jsonb_get_field(map, "srid");
    if (DatumGetPointer(srid) == NULL || strcmp(cypher_jsonb_type_name(srid), "NUMBER") != 0)
        return (Datum)0;
    crs = point_system_name(cypher_jsonb_to_float8(srid));
    if (crs == NULL)
        return (Datum)0;
    if (is_crs)
        return cypher_make_jsonb_string(crs);
    return prop[0] == 'x' ? x : prop[0] == 'y' ? y : z;
}

/*
 * The distance between two points of one system: Euclidean for Cartesian
 * ones, and in meters for WGS-84 ones, by the haversine on a sphere.  With
 * heights the arc is taken at their mean height, and the difference in
 * height is the other side of a right triangle, as in Neo4j.
 */
static double
point_measure(const PointCoords *a, const PointCoords *b)
{
    const double R = 6371000.0;
    double dz = b->z - a->z;
    double lat1, lat2, dlat, dlon, h, arc;

    if (!a->wgs84)
    {
        double dx = b->x - a->x;
        double dy = b->y - a->y;

        return sqrt(dx * dx + dy * dy + dz * dz);
    }

    lat1 = a->y * M_PI / 180.0;
    lat2 = b->y * M_PI / 180.0;
    dlat = lat2 - lat1;
    dlon = b->x * M_PI / 180.0 - a->x * M_PI / 180.0;
    h = sin(dlat / 2.0) * sin(dlat / 2.0) +
        cos(lat1) * cos(lat2) * sin(dlon / 2.0) * sin(dlon / 2.0);
    arc = 2.0 * atan2(sqrt(h), sqrt(1.0 - h));
    if (!a->has_z)
        return R * arc;
    arc *= R + (a->z + b->z) / 2.0;
    return sqrt(arc * arc + dz * dz);
}

/*
 * distance(point1, point2)
 * Null where a point is null or the two are not in one system.
 */
static Datum
func_distance(Datum *args, bool *nulls, int nargs)
{
    PointCoords a, b;

    if (nargs < 2 || nulls[0] || nulls[1])
        return cypher_make_jsonb_null();
    if (!point_extract(args[0], &a) || !point_extract(args[1], &b) || !point_same_system(&a, &b))
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_float(point_measure(&a, &b));
}

/*
 * point.withinBBox(point, lowerLeft, upperRight)
 * Whether each coordinate of the point lies between the corners'.  Null
 * where a point is null or the three are not in one system.
 */
static Datum
func_point_within_bbox(Datum *args, bool *nulls, int nargs)
{
    PointCoords p, ll, ur;
    bool x_ok;

    if (nargs < 3 || nulls[0] || nulls[1] || nulls[2])
        return cypher_make_jsonb_null();
    if (!point_extract(args[0], &p) || !point_extract(args[1], &ll) ||
        !point_extract(args[2], &ur) || !point_same_system(&p, &ll) || !point_same_system(&p, &ur))
        return cypher_make_jsonb_null();

    if (p.wgs84)
    {
        p.x = point_wrap_longitude(p.x);
        ll.x = point_wrap_longitude(ll.x);
        ur.x = point_wrap_longitude(ur.x);
    }

    /* A WGS-84 box whose lower corner lies east of its upper one crosses
     * the antimeridian: from 170 to -170, say. */
    if (p.wgs84 && ll.x > ur.x)
        x_ok = (p.x >= ll.x || p.x <= ur.x);
    else
        x_ok = (p.x >= ll.x && p.x <= ur.x);
    return cypher_make_jsonb_bool(x_ok && p.y >= ll.y && p.y <= ur.y && p.z >= ll.z && p.z <= ur.z);
}

/*
 * point.withinDistance(point, center, distanceValue)
 * Whether the distance between the two is at most distanceValue; null where
 * distance() is.
 */
static Datum
func_point_within_distance(Datum *args, bool *nulls, int nargs)
{
    PointCoords a, b;

    if (nargs < 3 || nulls[0] || nulls[1] || nulls[2])
        return cypher_make_jsonb_null();
    if (!point_extract(args[0], &a) || !point_extract(args[1], &b) || !point_same_system(&a, &b))
        return cypher_make_jsonb_null();
    return cypher_make_jsonb_bool(point_measure(&a, &b) <= cypher_jsonb_to_float8(args[2]));
}

/*
 * bearing(point1, point2)
 * Computes initial bearing (forward azimuth) from point1 to point2 in degrees [0, 360).
 * Only works with WGS-84 points.
 */
static Datum
func_bearing(Datum *args, bool *nulls, int nargs)
{
    PointCoords a, b;
    double lat1, lon1, lat2, lon2;
    double dlon, x, y, bearing;

    if (nargs < 2 || nulls[0] || nulls[1])
        return cypher_make_jsonb_null();

    if (!point_extract(args[0], &a) || !point_extract(args[1], &b))
        return cypher_make_jsonb_null();

    if (!a.wgs84 || !b.wgs84)
    {
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("bearing() requires WGS-84 points (latitude/longitude)")));
    }

    lat1 = a.y * M_PI / 180.0;
    lon1 = a.x * M_PI / 180.0;
    lat2 = b.y * M_PI / 180.0;
    lon2 = b.x * M_PI / 180.0;

    dlon = lon2 - lon1;
    x = sin(dlon) * cos(lat2);
    y = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dlon);
    bearing = atan2(x, y) * 180.0 / M_PI;

    /* Normalize to [0, 360) */
    if (bearing < 0)
        bearing += 360.0;

    return cypher_make_jsonb_float(bearing);
}

/*
 * toGeoJSON(point)
 * Converts a PlexariDB point to GeoJSON format.
 * WGS-84: {"type": "Point", "coordinates": [longitude, latitude]}
 * Cartesian: {"type": "Point", "coordinates": [x, y]}
 */
static Datum
func_togeojson(Datum *args, bool *nulls, int nargs)
{
    PointCoords p;
    const char *keys[] = {"type", "coordinates"};
    Datum values[2];
    Datum coords[2];

    if (nargs < 1 || nulls[0] || !point_extract(args[0], &p))
        return cypher_make_jsonb_null();

    /* GeoJSON writes the longitude first, as PointCoords holds it. */
    coords[0] = cypher_make_jsonb_float(p.x);
    coords[1] = cypher_make_jsonb_float(p.y);

    values[0] = cypher_make_jsonb_string("Point");
    values[1] = make_jsonb_list(coords, 2);

    return make_jsonb_map(keys, values, 2);
}

/*
 * fromGeoJSON(geojson)
 * Converts a GeoJSON Point to a PlexariDB point.
 * Input: {"type": "Point", "coordinates": [longitude, latitude]}
 * Output: {"latitude": Y, "longitude": X, "srid": 4326}
 */
static Datum
func_fromgeojson(Datum *args, bool *nulls, int nargs)
{
    Datum coords_d;
    Jsonb *coords_jb;
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    double vals[2];
    int idx = 0;
    const char *keys[] = {"latitude", "longitude", "srid"};
    Datum values[3];

    if (nargs < 1 || nulls[0])
        return cypher_make_jsonb_null();

    /* Extract "coordinates" array */
    coords_d = cypher_jsonb_get_field(args[0], "coordinates");
    if (coords_d == (Datum) 0)
    {
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("fromGeoJSON() requires a 'coordinates' array")));
    }

    coords_jb = DatumGetJsonbP(coords_d);
    it = JsonbIteratorInit(&coords_jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && idx < 2)
        {
            if (v.type == jbvNumeric)
                vals[idx++] = cypher_numeric_to_float8(v.val.numeric);
        }
    }

    if (idx < 2)
    {
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("fromGeoJSON() coordinates must have at least 2 values")));
    }

    /* GeoJSON is [longitude, latitude], convert to PlexariDB point */
    values[0] = cypher_make_jsonb_float(vals[1]);  /* latitude */
    values[1] = cypher_make_jsonb_float(vals[0]);  /* longitude */
    values[2] = cypher_make_jsonb_int(4326);

    return make_jsonb_map(keys, values, 3);
}

/*
 * Helper: extract polygon ring coordinates from a JSONB list of points.
 * Returns count of points, fills x[] and y[] arrays.
 * Sets *is_wgs84 to coordinate system of first point; errors if mixed.
 * Caller must pfree the arrays.
 */
static int
polygon_extract(Datum polygon_datum, double **x_out, double **y_out,
                bool *poly_wgs84)
{
    Jsonb *jb = DatumGetJsonbP(polygon_datum);
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    int count = 0, capacity = 16;
    double *x, *y;
    bool first_crs_set = false;

    x = palloc(capacity * sizeof(double));
    y = palloc(capacity * sizeof(double));

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && v.type == jbvBinary)
        {
            /* Each element is a point map */
            Jsonb *pt_jb = (Jsonb *) palloc(VARHDRSZ + v.val.binary.len);
            PointCoords p;
            Datum pt_datum;

            SET_VARSIZE(pt_jb, VARHDRSZ + v.val.binary.len);
            memcpy(VARDATA(pt_jb), v.val.binary.data, v.val.binary.len);
            pt_datum = JsonbPGetDatum(pt_jb);

            if (!point_extract(pt_datum, &p))
                ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                errmsg("a point of a polygon has a null coordinate")));

            /* Validate consistent coordinate system */
            if (!first_crs_set)
            {
                *poly_wgs84 = p.wgs84;
                first_crs_set = true;
            }
            else if (p.wgs84 != *poly_wgs84)
            {
                pfree(x);
                pfree(y);
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("polygon contains mixed coordinate systems (WGS-84 and Cartesian)")));
            }

            if (count >= capacity)
            {
                if (capacity > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("polygon has too many points")));
                capacity *= 2;
                x = repalloc(x, capacity * sizeof(double));
                y = repalloc(y, capacity * sizeof(double));
            }
            x[count] = p.x;
            y[count] = p.y;
            count++;
        }
    }

    if (!first_crs_set)
        *poly_wgs84 = false;

    *x_out = x;
    *y_out = y;
    return count;
}

/*
 * Helper: test if two line segments (p1-p2) and (p3-p4) intersect.
 * Uses the cross-product orientation test.
 */
static bool
segments_intersect(double p1x, double p1y, double p2x, double p2y,
                   double p3x, double p3y, double p4x, double p4y)
{
    double d1, d2, d3, d4;

    /* Cross products for orientation */
    d1 = (p4x - p3x) * (p1y - p3y) - (p4y - p3y) * (p1x - p3x);
    d2 = (p4x - p3x) * (p2y - p3y) - (p4y - p3y) * (p2x - p3x);
    d3 = (p2x - p1x) * (p3y - p1y) - (p2y - p1y) * (p3x - p1x);
    d4 = (p2x - p1x) * (p4y - p1y) - (p2y - p1y) * (p4x - p1x);

    if (((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) &&
        ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)))
        return true;

    /* Collinear cases: check if endpoint lies on the other segment */
    if (d1 == 0.0)
    {
        if (fmin(p3x, p4x) <= p1x && p1x <= fmax(p3x, p4x) &&
            fmin(p3y, p4y) <= p1y && p1y <= fmax(p3y, p4y))
            return true;
    }
    if (d2 == 0.0)
    {
        if (fmin(p3x, p4x) <= p2x && p2x <= fmax(p3x, p4x) &&
            fmin(p3y, p4y) <= p2y && p2y <= fmax(p3y, p4y))
            return true;
    }
    if (d3 == 0.0)
    {
        if (fmin(p1x, p2x) <= p3x && p3x <= fmax(p1x, p2x) &&
            fmin(p1y, p2y) <= p3y && p3y <= fmax(p1y, p2y))
            return true;
    }
    if (d4 == 0.0)
    {
        if (fmin(p1x, p2x) <= p4x && p4x <= fmax(p1x, p2x) &&
            fmin(p1y, p2y) <= p4y && p4y <= fmax(p1y, p2y))
            return true;
    }

    return false;
}

/*
 * Helper: extract a GeoJSON coordinate ring from a JSONB array of [lon, lat] pairs.
 * Returns count of points; fills x[] and y[] arrays (x=lon, y=lat for WGS-84).
 * Caller must pfree the arrays.
 */
static int
geojson_ring_extract(Datum ring_datum, double **x_out, double **y_out)
{
    Jsonb *jb = DatumGetJsonbP(ring_datum);
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    int count = 0, capacity = 16;
    double *x, *y;

    x = palloc(capacity * sizeof(double));
    y = palloc(capacity * sizeof(double));

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && v.type == jbvBinary)
        {
            /* Each element is a [lon, lat] array */
            Jsonb *coord_jb = (Jsonb *) palloc(VARHDRSZ + v.val.binary.len);
            JsonbIterator *cit;
            JsonbValue cv;
            JsonbIteratorToken cr;
            double vals[2];
            int idx = 0;

            SET_VARSIZE(coord_jb, VARHDRSZ + v.val.binary.len);
            memcpy(VARDATA(coord_jb), v.val.binary.data, v.val.binary.len);

            cit = JsonbIteratorInit(&coord_jb->root);
            while ((cr = JsonbIteratorNext(&cit, &cv, true)) != WJB_DONE)
            {
                if (cr == WJB_ELEM && cv.type == jbvNumeric && idx < 2)
                {
                    vals[idx++] = cypher_numeric_to_float8(cv.val.numeric);
                }
            }
            pfree(coord_jb);

            if (idx >= 2)
            {
                if (count >= capacity)
                {
                    if (capacity > INT_MAX / 2)
                        ereport(ERROR,
                                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                 errmsg("geometry ring has too many points")));
                    capacity *= 2;
                    x = repalloc(x, capacity * sizeof(double));
                    y = repalloc(y, capacity * sizeof(double));
                }
                x[count] = vals[0];  /* longitude */
                y[count] = vals[1];  /* latitude */
                count++;
            }
        }
    }

    *x_out = x;
    *y_out = y;
    return count;
}

/*
 * Helper: ray-casting point-in-polygon test on pre-extracted arrays.
 * Returns true if (ptx, pty) is inside the polygon defined by px[], py[].
 */
static bool
point_in_ring(double ptx, double pty, double *px, double *py, int n)
{
    bool inside = false;
    int i, j;

    for (i = 0, j = n - 1; i < n; j = i++)
    {
        if (((py[i] > pty) != (py[j] > pty)) &&
            (ptx < (px[j] - px[i]) * (pty - py[i]) / (py[j] - py[i]) + px[i]))
        {
            inside = !inside;
        }
    }
    return inside;
}

/*
 * The longitude of a point as a ring in the plane writes it.  A ring across
 * the antimeridian holds longitudes past 180, from 170 to 190, say, and the
 * same meridian is 185 there and -175 in a point: where the longitude lies
 * outside the ring's, one a full turn away that lies within them is taken.
 */
static double
ring_longitude(double lon, const double *ring_lon, int n)
{
    double lo, hi;
    int i;

    if (n < 1)
        return lon;
    lo = hi = ring_lon[0];
    for (i = 1; i < n; i++)
    {
        lo = Min(lo, ring_lon[i]);
        hi = Max(hi, ring_lon[i]);
    }
    if (lon < lo && lon + 360.0 <= hi && lon + 360.0 >= lo)
        return lon + 360.0;
    if (lon > hi && lon - 360.0 >= lo && lon - 360.0 <= hi)
        return lon - 360.0;
    return lon;
}

/*
 * Helper: detect if a JSONB value is a GeoJSON geometry object.
 * Returns the geometry type string if so, NULL if not.
 * Caller must NOT pfree the returned pointer (it's from JSONB internals).
 */
static const char *
detect_geojson_type(Datum geom)
{
    Datum type_d;

    type_d = cypher_jsonb_get_field(geom, "type");
    if (type_d == (Datum) 0)
        return NULL;

    /* Check for recognized geometry types */
    {
        Jsonb *tjb = DatumGetJsonbP(type_d);
        JsonbIterator *it;
        JsonbValue tv;
        JsonbIteratorToken r;

        it = JsonbIteratorInit(&tjb->root);
        while ((r = JsonbIteratorNext(&it, &tv, true)) != WJB_DONE)
        {
            if (tv.type == jbvString)
            {
                /* Return matching type - compare against known types */
                if (tv.val.string.len == 7 &&
                    strncmp(tv.val.string.val, "Polygon", 7) == 0)
                    return "Polygon";
                if (tv.val.string.len == 12 &&
                    strncmp(tv.val.string.val, "MultiPolygon", 12) == 0)
                    return "MultiPolygon";
                if (tv.val.string.len == 5 &&
                    strncmp(tv.val.string.val, "Point", 5) == 0)
                    return "Point";
            }
        }
    }
    return NULL;
}

/*
 * Helper: test if a point (lon, lat, or x, y where wgs84 is false) is inside
 * a GeoJSON Polygon.
 * Handles holes: point must be in exterior ring AND not in any hole.
 * coordinates is the "coordinates" field of the GeoJSON Polygon.
 */
static bool
geojson_polygon_contains_point(Datum coordinates, double ptx, double pty, bool wgs84)
{
    Jsonb *jb = DatumGetJsonbP(coordinates);
    JsonbIterator *it;
    JsonbValue v;
    JsonbIteratorToken r;
    int ring_idx = 0;
    bool in_exterior = false;

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r == WJB_ELEM && v.type == jbvBinary)
        {
            /* Each element is a ring (array of coordinate pairs) */
            Jsonb *ring_jb = (Jsonb *) palloc(VARHDRSZ + v.val.binary.len);
            double *rx, *ry;
            int rn;

            SET_VARSIZE(ring_jb, VARHDRSZ + v.val.binary.len);
            memcpy(VARDATA(ring_jb), v.val.binary.data, v.val.binary.len);

            rn = geojson_ring_extract(JsonbPGetDatum(ring_jb), &rx, &ry);
            pfree(ring_jb);

            if (rn >= 3)
            {
                bool inside;

                if (ring_idx == 0 && wgs84)
                    ptx = ring_longitude(ptx, rx, rn);
                inside = point_in_ring(ptx, pty, rx, ry, rn);
                if (ring_idx == 0)
                {
                    /* Exterior ring */
                    in_exterior = inside;
                    if (!in_exterior)
                    {
                        pfree(rx);
                        pfree(ry);
                        return false;  /* Not in exterior → done */
                    }
                }
                else
                {
                    /* Hole ring — if point is inside hole, it's outside polygon */
                    if (inside)
                    {
                        pfree(rx);
                        pfree(ry);
                        return false;
                    }
                }
            }
            pfree(rx);
            pfree(ry);
            ring_idx++;
        }
    }

    return in_exterior;
}

/*
 * A polygon geometry read whole: every polygon of a MultiPolygon, and
 * every ring of each polygon, the first ring its exterior and the rest
 * its holes.  geo.area, geo.centroid, geo.perimeter and geo.intersects
 * read their argument through this, so a hole or a second polygon counts
 * in the answer instead of being skipped.
 */
typedef struct GeoRing
{
    double     *x;
    double     *y;
    int         n;
} GeoRing;

typedef struct GeoPolygon
{
    GeoRing    *rings;
    int         nrings;
} GeoPolygon;

typedef struct GeoPolygonSet
{
    GeoPolygon *polys;
    int         npolys;
    bool        wgs84;
} GeoPolygonSet;

/* Copy a binary JSONB container (an array element) into its own Jsonb. */
static Jsonb *
geo_container_copy(JsonbValue *v)
{
    Jsonb      *jb = (Jsonb *) palloc(VARHDRSZ + v->val.binary.len);

    SET_VARSIZE(jb, VARHDRSZ + v->val.binary.len);
    memcpy(VARDATA(jb), v->val.binary.data, v->val.binary.len);
    return jb;
}

/* Read the rings of one GeoJSON Polygon's coordinates array. */
static void
geo_polygon_read(Jsonb *coords, GeoPolygon *poly)
{
    JsonbIterator *it = JsonbIteratorInit(&coords->root);
    JsonbValue  v;
    JsonbIteratorToken r;
    int         cap = 4;

    poly->rings = palloc(cap * sizeof(GeoRing));
    poly->nrings = 0;
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        Jsonb      *ring_jb;

        CHECK_FOR_INTERRUPTS();
        if (r != WJB_ELEM || v.type != jbvBinary)
            continue;
        if (poly->nrings >= cap)
        {
            cap *= 2;
            poly->rings = repalloc(poly->rings, cap * sizeof(GeoRing));
        }
        ring_jb = geo_container_copy(&v);
        poly->rings[poly->nrings].n =
            geojson_ring_extract(JsonbPGetDatum(ring_jb),
                                 &poly->rings[poly->nrings].x,
                                 &poly->rings[poly->nrings].y);
        pfree(ring_jb);
        poly->nrings++;
    }
}

/*
 * Read a polygon argument: a GeoJSON Polygon or MultiPolygon, or a list of
 * points (one ring).  Any other GeoJSON geometry is refused, naming the
 * function, rather than read as an empty polygon.
 */
static void
geo_polygon_set_read(Datum geom, const char *fname, GeoPolygonSet *set)
{
    const char *type = detect_geojson_type(geom);

    set->npolys = 0;
    set->wgs84 = true;
    if (type == NULL)
    {
        set->polys = palloc(sizeof(GeoPolygon));
        set->polys[0].rings = palloc(sizeof(GeoRing));
        set->polys[0].nrings = 1;
        set->polys[0].rings[0].n =
            polygon_extract(geom, &set->polys[0].rings[0].x,
                            &set->polys[0].rings[0].y, &set->wgs84);
        set->npolys = 1;
        return;
    }
    if (strcmp(type, "Polygon") != 0 && strcmp(type, "MultiPolygon") != 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("%s() takes a polygon, not a GeoJSON %s", fname, type)));
    {
        Datum       coords_d = cypher_jsonb_get_field(geom, "coordinates");
        Jsonb      *coords;

        if (coords_d == (Datum) 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("%s() GeoJSON %s requires 'coordinates' field",
                            fname, type)));
        coords = DatumGetJsonbP(coords_d);
        if (strcmp(type, "Polygon") == 0)
        {
            set->polys = palloc(sizeof(GeoPolygon));
            geo_polygon_read(coords, &set->polys[0]);
            set->npolys = 1;
        }
        else
        {
            JsonbIterator *it = JsonbIteratorInit(&coords->root);
            JsonbValue  v;
            JsonbIteratorToken r;
            int         cap = 4;

            set->polys = palloc(cap * sizeof(GeoPolygon));
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                Jsonb      *poly_jb;

                CHECK_FOR_INTERRUPTS();
                if (r != WJB_ELEM || v.type != jbvBinary)
                    continue;
                if (set->npolys >= cap)
                {
                    cap *= 2;
                    set->polys = repalloc(set->polys, cap * sizeof(GeoPolygon));
                }
                poly_jb = geo_container_copy(&v);
                geo_polygon_read(poly_jb, &set->polys[set->npolys]);
                pfree(poly_jb);
                set->npolys++;
            }
        }
    }
}

static void
geo_polygon_set_free(GeoPolygonSet *set)
{
    int         p,
                k;

    for (p = 0; p < set->npolys; p++)
    {
        for (k = 0; k < set->polys[p].nrings; k++)
        {
            pfree(set->polys[p].rings[k].x);
            pfree(set->polys[p].rings[k].y);
        }
        pfree(set->polys[p].rings);
    }
    if (set->polys)
        pfree(set->polys);
}

/* Twice the signed area of a ring (shoelace), in coordinate units. */
static double
geo_ring_area2(const GeoRing *ring)
{
    double      a = 0.0;
    int         i;

    for (i = 0; i < ring->n; i++)
    {
        int         j = (i + 1) % ring->n;

        a += ring->x[i] * ring->y[j] - ring->x[j] * ring->y[i];
    }
    return a;
}

/*
 * True when the point lies in the polygon: inside its exterior ring and
 * outside each of its holes.
 */
static bool
geo_polygon_has_point(const GeoPolygon *poly, double x, double y)
{
    int         k;

    if (poly->nrings < 1 || poly->rings[0].n < 3 ||
        !point_in_ring(x, y, poly->rings[0].x, poly->rings[0].y, poly->rings[0].n))
        return false;
    for (k = 1; k < poly->nrings; k++)
        if (poly->rings[k].n >= 3 &&
            point_in_ring(x, y, poly->rings[k].x, poly->rings[k].y, poly->rings[k].n))
            return false;
    return true;
}

/*
 * True when two polygons share a point: a vertex of either lies in the
 * other (holes excluded), or an edge of any ring of one crosses an edge of
 * any ring of the other.
 */
static bool
geo_polygons_meet(const GeoPolygon *a, const GeoPolygon *b)
{
    int         ka,
                kb,
                i,
                j;

    for (ka = 0; ka < a->nrings; ka++)
        for (i = 0; i < a->rings[ka].n; i++)
            if (geo_polygon_has_point(b, a->rings[ka].x[i], a->rings[ka].y[i]))
                return true;
    for (kb = 0; kb < b->nrings; kb++)
        for (j = 0; j < b->rings[kb].n; j++)
            if (geo_polygon_has_point(a, b->rings[kb].x[j], b->rings[kb].y[j]))
                return true;
    for (ka = 0; ka < a->nrings; ka++)
    {
        const GeoRing *ra = &a->rings[ka];

        for (i = 0; i < ra->n; i++)
        {
            int         ni = (i + 1) % ra->n;

            CHECK_FOR_INTERRUPTS();
            for (kb = 0; kb < b->nrings; kb++)
            {
                const GeoRing *rb = &b->rings[kb];

                for (j = 0; j < rb->n; j++)
                {
                    int         nj = (j + 1) % rb->n;

                    if (segments_intersect(ra->x[i], ra->y[i], ra->x[ni], ra->y[ni],
                                           rb->x[j], rb->y[j], rb->x[nj], rb->y[nj]))
                        return true;
                }
            }
        }
    }
    return false;
}

/*
 * geo.contains(geometry, point)
 *
 * Accepts three input formats for the geometry argument:
 * 1. List of points — simple polygon ring
 * 2. GeoJSON Polygon: {type: "Polygon", coordinates: [[[lon,lat],...], ...]}
 *    Supports holes (interior rings).
 * 3. GeoJSON MultiPolygon: {type: "MultiPolygon", coordinates: [[[[lon,lat],...]]]}
 *    Returns true if point is inside ANY constituent polygon.
 *
 * The point argument can be a PlexariDB point or a GeoJSON Point.
 */
static Datum
func_geo_contains(Datum *args, bool *nulls, int nargs)
{
    double ptx, pty;
    bool pt_wgs84;
    const char *geom_type;

    if (nargs < 2 || nulls[0] || nulls[1])
        return cypher_make_jsonb_null();

    /* Detect if first arg is a GeoJSON geometry */
    geom_type = detect_geojson_type(args[0]);

    /* Extract test point — handle GeoJSON Point too */
    {
        const char *pt_type = detect_geojson_type(args[1]);
        if (pt_type && strcmp(pt_type, "Point") == 0)
        {
            /* GeoJSON Point: extract from coordinates [lon, lat] */
            Datum coords_d = cypher_jsonb_get_field(args[1], "coordinates");
            if (coords_d != (Datum) 0)
            {
                Jsonb *cjb = DatumGetJsonbP(coords_d);
                JsonbIterator *cit;
                JsonbValue cv;
                JsonbIteratorToken cr;
                double vals[2];
                int idx = 0;

                cit = JsonbIteratorInit(&cjb->root);
                while ((cr = JsonbIteratorNext(&cit, &cv, true)) != WJB_DONE)
                {
                    if (cr == WJB_ELEM && cv.type == jbvNumeric && idx < 2)
                        vals[idx++] = cypher_numeric_to_float8(cv.val.numeric);
                }
                if (idx >= 2)
                {
                    ptx = vals[0];  /* longitude */
                    pty = vals[1];  /* latitude */
                    pt_wgs84 = true;
                }
                else
                {
                    ereport(ERROR,
                            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                             errmsg("geo.contains() GeoJSON Point needs [lon, lat] coordinates")));
                }
            }
            else
            {
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("geo.contains() GeoJSON Point requires 'coordinates' field")));
            }
        }
        else
        {
            /* Standard PlexariDB point */
            PointCoords p;

            if (!point_extract(args[1], &p))
                return cypher_make_jsonb_null();
            ptx = p.x;
            pty = p.y;
            pt_wgs84 = p.wgs84;
        }
    }

    if (geom_type && strcmp(geom_type, "Polygon") == 0)
    {
        /* GeoJSON Polygon with holes support */
        Datum coords_d = cypher_jsonb_get_field(args[0], "coordinates");
        if (coords_d == (Datum) 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("geo.contains() GeoJSON Polygon requires 'coordinates' field")));

        return cypher_make_jsonb_bool(geojson_polygon_contains_point(coords_d, ptx, pty, pt_wgs84));
    }
    else if (geom_type && strcmp(geom_type, "MultiPolygon") == 0)
    {
        /* GeoJSON MultiPolygon — true if in ANY polygon */
        Datum coords_d = cypher_jsonb_get_field(args[0], "coordinates");
        Jsonb *jb;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;

        if (coords_d == (Datum) 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("geo.contains() GeoJSON MultiPolygon requires 'coordinates' field")));

        jb = DatumGetJsonbP(coords_d);
        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM && v.type == jbvBinary)
            {
                /* Each element is a Polygon's coordinates array */
                Jsonb *poly_jb = (Jsonb *) palloc(VARHDRSZ + v.val.binary.len);
                SET_VARSIZE(poly_jb, VARHDRSZ + v.val.binary.len);
                memcpy(VARDATA(poly_jb), v.val.binary.data, v.val.binary.len);

                if (geojson_polygon_contains_point(JsonbPGetDatum(poly_jb), ptx, pty, pt_wgs84))
                {
                    pfree(poly_jb);
                    return cypher_make_jsonb_bool(true);
                }
                pfree(poly_jb);
            }
        }
        return cypher_make_jsonb_bool(false);
    }
    else
    {
        /* A list of points (simple polygon ring, no holes) */
        double *px, *py;
        int n;
        bool poly_wgs84;

        n = polygon_extract(args[0], &px, &py, &poly_wgs84);
        if (n < 3)
        {
            pfree(px);
            pfree(py);
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("geo.contains() requires a polygon with at least 3 points")));
        }

        /* For a list of points, polygon_extract already handles the
     * coordinate system swap */
        {
            bool inside;

            /* Re-extract the point in the list-of-points coordinate space */
            if (pt_wgs84 != poly_wgs84)
            {
                pfree(px);
                pfree(py);
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("geo.contains() requires point and polygon in the same coordinate system")));
            }

            if (poly_wgs84)
                ptx = ring_longitude(ptx, px, n);
            inside = point_in_ring(ptx, pty, px, py, n);
            pfree(px);
            pfree(py);
            return cypher_make_jsonb_bool(inside);
        }
    }
}

/*
 * geo.intersects(geometry1, geometry2)
 * Accepts GeoJSON Polygon and MultiPolygon geometries, and lists of
 * points (simple polygon rings).  True when any polygon of one meets any
 * polygon of the other; a geometry lying wholly in a hole does not meet.
 */
static Datum
func_geo_intersects(Datum *args, bool *nulls, int nargs)
{
    GeoPolygonSet s1,
                s2;
    bool        result = false;
    int         p,
                q;

    if (nargs < 2 || nulls[0] || nulls[1])
        return cypher_make_jsonb_null();

    geo_polygon_set_read(args[0], "geo.intersects", &s1);
    geo_polygon_set_read(args[1], "geo.intersects", &s2);

    for (p = 0; p < s1.npolys; p++)
        if (s1.polys[p].nrings < 1 || s1.polys[p].rings[0].n < 3)
            break;
    for (q = 0; q < s2.npolys; q++)
        if (s2.polys[q].nrings < 1 || s2.polys[q].rings[0].n < 3)
            break;
    if (s1.npolys == 0 || s2.npolys == 0 || p < s1.npolys || q < s2.npolys)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("geo.intersects() requires polygons with at least 3 points")));
    if (s1.wgs84 != s2.wgs84)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("geo.intersects() requires both polygons in the same coordinate system")));

    for (p = 0; p < s1.npolys && !result; p++)
        for (q = 0; q < s2.npolys && !result; q++)
            result = geo_polygons_meet(&s1.polys[p], &s2.polys[q]);

    geo_polygon_set_free(&s1);
    geo_polygon_set_free(&s2);
    return cypher_make_jsonb_bool(result);
}

/*
 * geo.area(polygon)
 * Computes the area of a polygon: each polygon's exterior ring less its
 * holes, summed over a MultiPolygon.
 * Accepts: list of points, GeoJSON Polygon, or GeoJSON MultiPolygon.
 * Cartesian: Shoelace formula (in coordinate units squared).
 * WGS-84 (GeoJSON is always WGS-84): the degree-squared area scaled to
 * square meters at the polygon's mean latitude, an approximation that
 * holds for polygons small against the Earth.
 */
static Datum
func_geo_area(Datum *args, bool *nulls, int nargs)
{
    GeoPolygonSet set;
    double      total = 0.0;
    int         p,
                k,
                i;

    if (nargs < 1 || nulls[0])
        return cypher_make_jsonb_null();

    geo_polygon_set_read(args[0], "geo.area", &set);
    for (p = 0; p < set.npolys; p++)
    {
        const GeoPolygon *poly = &set.polys[p];
        double      area = 0.0;

        if (poly->nrings < 1 || poly->rings[0].n < 3)
            continue;
        area = fabs(geo_ring_area2(&poly->rings[0])) / 2.0;
        for (k = 1; k < poly->nrings; k++)
            if (poly->rings[k].n >= 3)
                area -= fabs(geo_ring_area2(&poly->rings[k])) / 2.0;
        if (set.wgs84)
        {
            double      mid_lat = 0.0;

            for (i = 0; i < poly->rings[0].n; i++)
                mid_lat += poly->rings[0].y[i];
            mid_lat = (mid_lat / poly->rings[0].n) * M_PI / 180.0;
            area *= 111320.0 * 111320.0 * cos(mid_lat);
        }
        total += area;
    }
    geo_polygon_set_free(&set);
    return cypher_make_jsonb_float(total);
}

/*
 * geo.centroid(polygon)
 * Computes the centroid of a polygon: the area-weighted centroid of every
 * polygon's exterior ring less its holes.  Returns a point (PlexariDB
 * format), or null for a polygon of no area.
 */
static Datum
func_geo_centroid(Datum *args, bool *nulls, int nargs)
{
    GeoPolygonSet set;
    double      area = 0.0,
                mx = 0.0,
                my = 0.0,
                cx,
                cy;
    bool        wgs84;
    int         p,
                k,
                i;

    if (nargs < 1 || nulls[0])
        return cypher_make_jsonb_null();

    geo_polygon_set_read(args[0], "geo.centroid", &set);
    wgs84 = set.wgs84;
    for (p = 0; p < set.npolys; p++)
    {
        const GeoPolygon *poly = &set.polys[p];

        for (k = 0; k < poly->nrings; k++)
        {
            const GeoRing *ring = &poly->rings[k];
            double      a2 = 0.0,
                        rx = 0.0,
                        ry = 0.0,
                        sign;

            if (ring->n < 3)
                continue;
            for (i = 0; i < ring->n; i++)
            {
                int         j = (i + 1) % ring->n;
                double      cross = ring->x[i] * ring->y[j] - ring->x[j] * ring->y[i];

                a2 += cross;
                rx += (ring->x[i] + ring->x[j]) * cross;
                ry += (ring->y[i] + ring->y[j]) * cross;
            }
            /* The exterior ring adds its area and a hole takes its own
             * away, whichever way each ring winds. */
            sign = ((a2 < 0) ? -1.0 : 1.0) * (k == 0 ? 1.0 : -1.0);
            area += sign * a2 / 2.0;
            mx += sign * rx / 6.0;
            my += sign * ry / 6.0;
        }
    }
    geo_polygon_set_free(&set);

    if (fabs(area) < 1e-15)
        return cypher_make_jsonb_null();
    cx = mx / area;
    cy = my / area;

    if (wgs84)
    {
        /* cx=longitude, cy=latitude */
        const char *keys[] = {"latitude", "longitude", "srid"};
        Datum values[3];
        values[0] = cypher_make_jsonb_float(cy);
        values[1] = cypher_make_jsonb_float(cx);
        values[2] = cypher_make_jsonb_int(4326);
        return make_jsonb_map(keys, values, 3);
    }
    else
    {
        const char *keys[] = {"x", "y", "srid"};
        Datum values[3];
        values[0] = cypher_make_jsonb_float(cx);
        values[1] = cypher_make_jsonb_float(cy);
        values[2] = cypher_make_jsonb_int(7203);
        return make_jsonb_map(keys, values, 3);
    }
}

/*
 * geo.perimeter(polygon)
 * Computes the perimeter of a polygon: the length of every ring, holes
 * included, of every polygon.
 * WGS-84: Haversine distance in meters.
 * Cartesian: Euclidean distance in coordinate units.
 */
static Datum
func_geo_perimeter(Datum *args, bool *nulls, int nargs)
{
    GeoPolygonSet set;
    double      perimeter = 0.0;
    int         p,
                k,
                i;

    if (nargs < 1 || nulls[0])
        return cypher_make_jsonb_null();

    geo_polygon_set_read(args[0], "geo.perimeter", &set);
    for (p = 0; p < set.npolys; p++)
    {
        for (k = 0; k < set.polys[p].nrings; k++)
        {
            const GeoRing *ring = &set.polys[p].rings[k];

            if (ring->n < 3)
                continue;
            for (i = 0; i < ring->n; i++)
            {
                int         j = (i + 1) % ring->n;

                if (set.wgs84)
                {
                    double      lat1 = ring->y[i] * M_PI / 180.0;
                    double      lon1 = ring->x[i] * M_PI / 180.0;
                    double      lat2 = ring->y[j] * M_PI / 180.0;
                    double      lon2 = ring->x[j] * M_PI / 180.0;
                    double      dlat = lat2 - lat1;
                    double      dlon = lon2 - lon1;
                    double      a = sin(dlat / 2.0) * sin(dlat / 2.0) +
                        cos(lat1) * cos(lat2) * sin(dlon / 2.0) * sin(dlon / 2.0);

                    perimeter += 6371000.0 * 2.0 * atan2(sqrt(a), sqrt(1.0 - a));
                }
                else
                {
                    double      dx = ring->x[j] - ring->x[i];
                    double      dy = ring->y[j] - ring->y[i];

                    perimeter += sqrt(dx * dx + dy * dy);
                }
            }
        }
    }
    geo_polygon_set_free(&set);
    return cypher_make_jsonb_float(perimeter);
}

/* ============================================================================
 * Temporal Functions
 *
 * date(), datetime(), localtime(), duration()
 * Return JSONB maps with year/month/day/hour/minute/second fields.
 * Property access (.year, .month, etc.) works via standard JSONB field access.
 * ============================================================================ */

#include "utils/timestamp.h"
#include "utils/datetime.h"
#include "utils/date.h"

/* Helper: build a date map from year/month/day */
static Datum
make_temporal_date(int year, int month, int day)
{
    const char *keys[] = {"year", "month", "day"};
    Datum values[3];

    values[0] = cypher_make_jsonb_int(year);
    values[1] = cypher_make_jsonb_int(month);
    values[2] = cypher_make_jsonb_int(day);

    return make_jsonb_map(keys, values, 3);
}

/* Helper: build a datetime map from year/month/day/hour/minute/second */
static Datum
make_temporal_datetime(int year, int month, int day,
                       int hour, int minute, int second)
{
    const char *keys[] = {"year", "month", "day",
                          "hour", "minute", "second"};
    Datum values[6];

    values[0] = cypher_make_jsonb_int(year);
    values[1] = cypher_make_jsonb_int(month);
    values[2] = cypher_make_jsonb_int(day);
    values[3] = cypher_make_jsonb_int(hour);
    values[4] = cypher_make_jsonb_int(minute);
    values[5] = cypher_make_jsonb_int(second);

    return make_jsonb_map(keys, values, 6);
}

/* Like make_temporal_datetime but also stores sub-second precision and
 * optional timezone.  Both are emitted ONLY when non-zero / non-NULL,
 * so a value without them keeps the six-key shape that
 * make_temporal_datetime builds.
 *
 *   nanosecond — nanos within the second [0..999_999_999]; emit when > 0
 *   timezone   — string like "+00:15", "Z", "Europe/Berlin"; emit when non-NULL
 *
 * The runner normalizer pulls these to produce TCK-style output:
 *   1984-10-11T12:31:14.123456789+00:15
 *   1984-10-11T12:31:14.645        (millisecond precision)
 *   1984-10-11T12:31:14Z           (UTC sentinel) */
static Datum
make_temporal_datetime_full(int year, int month, int day,
                            int hour, int minute, int second,
                            int64 nanosecond, const char *timezone)
{
    int n_keys = 6;
    const char *keys[8];
    Datum values[8];

    keys[0] = "year";   values[0] = cypher_make_jsonb_int(year);
    keys[1] = "month";  values[1] = cypher_make_jsonb_int(month);
    keys[2] = "day";    values[2] = cypher_make_jsonb_int(day);
    keys[3] = "hour";   values[3] = cypher_make_jsonb_int(hour);
    keys[4] = "minute"; values[4] = cypher_make_jsonb_int(minute);
    keys[5] = "second"; values[5] = cypher_make_jsonb_int(second);

    if (nanosecond > 0)
    {
        keys[n_keys]   = "nanosecond";
        values[n_keys] = cypher_make_jsonb_int(nanosecond);
        n_keys++;
    }
    if (timezone != NULL && timezone[0] != '\0')
    {
        keys[n_keys]   = "timezone";
        values[n_keys] = cypher_make_jsonb_string(timezone);
        n_keys++;
    }
    return make_jsonb_map(keys, values, n_keys);
}

/* Helper: extract integer field from JSONB map arg */
static int
temporal_get_int_field(Datum map, const char *field, int default_val)
{
    Datum val;

    if (DatumGetPointer(map) == NULL || cypher_jsonb_is_null_value(map))
        return default_val;

    val = cypher_jsonb_get_field(map, field);
    if (DatumGetPointer(val) == NULL || cypher_jsonb_is_null_value(val))
        return default_val;

    return (int) cypher_jsonb_to_float8(val);
}

/* Helper: extract string field from JSONB map arg */
static __attribute__((unused)) const char *
temporal_get_str_field(Datum map, const char *field)
{
    Datum val;

    if (DatumGetPointer(map) == NULL || cypher_jsonb_is_null_value(map))
        return NULL;

    val = cypher_jsonb_get_field(map, field);
    if (DatumGetPointer(val) == NULL || cypher_jsonb_is_null_value(val))
        return NULL;

    return cypher_jsonb_to_cstring(val);
}

/* ============================================================================
 * Neo4j Compatibility Functions
 * ============================================================================ */

/* randomUUID() -> string
 * Returns a v4 UUID via PostgreSQL's gen_random_uuid(). */
static Datum
func_random_uuid(Datum *args pg_attribute_unused(),
                 bool *arg_nulls pg_attribute_unused(),
                 int nargs pg_attribute_unused())
{
    int     ret;
    Datum   val;
    bool    isnull;

    ret = SPI_exec("SELECT gen_random_uuid()::text", 1);
    if (ret != SPI_OK_SELECT || SPI_processed < 1)
        return cypher_make_jsonb_null();

    val = SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 1, &isnull);
    if (isnull)
        return cypher_make_jsonb_null();

    return cypher_make_jsonb_string(TextDatumGetCString(val));
}

/* char(code) -> string
 * Returns the character for a Unicode code point. */
static Datum
func_char(Datum *args, bool *arg_nulls, int nargs)
{
    JsonbValue  scalar;
    int         code;
    char        buf[5];  /* max 4 bytes UTF-8 + null */
    int         len;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    {
        Jsonb *_jb = DatumGetJsonbP(args[0]);
        if (!JB_ROOT_IS_SCALAR(_jb))
            return cypher_make_jsonb_null();
        JsonbExtractScalar(&_jb->root, &scalar);
    }
    if (scalar.type != jbvNumeric)
        return cypher_make_jsonb_null();

    code = (int) cypher_numeric_to_float8(scalar.val.numeric);

    /* Encode UTF-8 */
    if (code < 0x80)
    {
        buf[0] = (char) code;
        len = 1;
    }
    else if (code < 0x800)
    {
        buf[0] = 0xC0 | (code >> 6);
        buf[1] = 0x80 | (code & 0x3F);
        len = 2;
    }
    else if (code < 0x10000)
    {
        buf[0] = 0xE0 | (code >> 12);
        buf[1] = 0x80 | ((code >> 6) & 0x3F);
        buf[2] = 0x80 | (code & 0x3F);
        len = 3;
    }
    else
    {
        buf[0] = 0xF0 | (code >> 18);
        buf[1] = 0x80 | ((code >> 12) & 0x3F);
        buf[2] = 0x80 | ((code >> 6) & 0x3F);
        buf[3] = 0x80 | (code & 0x3F);
        len = 4;
    }
    buf[len] = '\0';

    return cypher_make_jsonb_string(buf);
}

/* characterLength(string) -> integer
 * Returns the number of characters in a string (alias for size). */
static Datum
func_character_length(Datum *args, bool *arg_nulls, int nargs)
{
    JsonbValue  scalar;
    int         len;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    {
        Jsonb *_jb = DatumGetJsonbP(args[0]);
        if (!JB_ROOT_IS_SCALAR(_jb))
            return cypher_make_jsonb_null();
        JsonbExtractScalar(&_jb->root, &scalar);
    }
    if (scalar.type != jbvString)
        return cypher_make_jsonb_null();

    /* val.string.len is bytes; Cypher characterLength() counts characters
     * (multibyte-aware, like size()/length()). */
    len = pg_mbstrlen_with_len(scalar.val.string.val, scalar.val.string.len);
    return cypher_make_jsonb_int(len);
}

/* valueType(expr) -> string
 * Returns the Cypher type name of a value. */
static Datum
func_value_type(Datum *args, bool *arg_nulls, int nargs)
{
    JsonbValue  scalar;
    Jsonb      *jb;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_string("NULL");

    jb = DatumGetJsonbP(args[0]);
    if (JB_ROOT_IS_SCALAR(jb))
    {
        JsonbExtractScalar(&jb->root, &scalar);
        /* Neo4j appends a nullability qualifier to concrete values. */
        switch (scalar.type)
        {
            case jbvNull:    return cypher_make_jsonb_string("NULL");
            case jbvBool:    return cypher_make_jsonb_string("BOOLEAN NOT NULL");
            case jbvNumeric:
            {
                /* Distinguish INTEGER vs FLOAT */
                char *str = DatumGetCString(
                    DirectFunctionCall1(numeric_out,
                                       NumericGetDatum(scalar.val.numeric)));
                if (strchr(str, '.') != NULL)
                    return cypher_make_jsonb_string("FLOAT NOT NULL");
                return cypher_make_jsonb_string("INTEGER NOT NULL");
            }
            case jbvString:  return cypher_make_jsonb_string("STRING NOT NULL");
            default:         return cypher_make_jsonb_string("ANY NOT NULL");
        }
    }

    if (!JsonContainerIsScalar(&jb->root) && JsonContainerIsArray(&jb->root))
        return cypher_make_jsonb_string("LIST");
    if (!JsonContainerIsScalar(&jb->root) && JsonContainerIsObject(&jb->root))
        return cypher_make_jsonb_string("MAP");

    return cypher_make_jsonb_string("ANY");
}

/* normalize(string) -> string
 * Returns NFC-normalized Unicode string via PostgreSQL normalize(). */
static Datum
func_normalize(Datum *args, bool *arg_nulls, int nargs)
{
    JsonbValue  scalar;
    int         ret;
    Datum       val;
    bool        isnull;
    char       *str;
    StringInfoData sql;

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    {
        Jsonb *_jb = DatumGetJsonbP(args[0]);
        if (!JB_ROOT_IS_SCALAR(_jb))
            return cypher_make_jsonb_null();
        JsonbExtractScalar(&_jb->root, &scalar);
    }
    if (scalar.type != jbvString)
        return cypher_make_jsonb_null();

    str = pnstrdup(scalar.val.string.val, scalar.val.string.len);

    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT normalize(%s, NFC)",
                     quote_literal_cstr(str));
    pfree(str);

    ret = SPI_exec(sql.data, 1);
    pfree(sql.data);
    if (ret != SPI_OK_SELECT || SPI_processed < 1)
        return cypher_make_jsonb_null();

    val = SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 1, &isnull);
    if (isnull)
        return cypher_make_jsonb_null();

    return cypher_make_jsonb_string(TextDatumGetCString(val));
}

/* ============================================================================
 * Temporal Date/Time Functions
 * ============================================================================ */

/* date() -> current date
 * date({year: 2024, month: 3, day: 15}) -> specific date
 * date('2024-03-15') -> parse ISO date string
 */
/*
 * A temporal constructor given a map holding only a timezone answers the
 * current instant in that zone, as Neo4j does: datetime({timezone: 'UTC'})
 * is now in UTC, date({timezone: '+14:00'}) today in that offset.  This
 * returns a map of that instant's fields, the ones `fields` asks for
 * (NOW_DATE, NOW_TIME, NOW_ZONE), for the constructor to build from in
 * place of its argument; any other argument comes back as it is.  The
 * clock is the one the constructors read without an argument (now()).
 * An offset ("+01:00", "Z") is applied to UTC directly, since PostgreSQL
 * reads a bare offset in AT TIME ZONE with the POSIX sign; a named zone is
 * resolved by PostgreSQL, which refuses a name it does not know.
 */
#define NOW_DATE 1
#define NOW_TIME 2
#define NOW_ZONE 4

static Datum
temporal_now_in_zone_map(Datum map, int fields)
{
    Jsonb      *jb;
    Datum       tz_d;
    char       *tz;
    int         offset = 0;
    Oid         types[2] = {TEXTOID, INT4OID};
    Datum       vals[2];
    const char *keys[8];
    Datum       out[8];
    int         n = 0;
    int         ret;
    bool        isnull;
    int         i;
    int32       f[6];
    int64       nano;

    if (DatumGetPointer(map) == NULL)
        return map;
    jb = DatumGetJsonbP(map);
    if (!JsonContainerIsObject(&jb->root) || JsonContainerSize(&jb->root) != 1)
        return map;
    tz_d = cypher_jsonb_get_field(map, "timezone");
    if (DatumGetPointer(tz_d) == NULL || cypher_jsonb_is_null_value(tz_d))
        return map;
    tz = cypher_jsonb_to_cstring(tz_d);
    if (tz == NULL)
        return map;
    if (tz[0] == '+' || tz[0] == '-')
    {
        /* +HH:MM, +HHMM or +HH. */
        int         hh = 0;
        int         mm = 0;

        if (strchr(tz, ':') != NULL)
            sscanf(tz + 1, "%d:%d", &hh, &mm);
        else if (strlen(tz + 1) == 4)
            sscanf(tz + 1, "%2d%2d", &hh, &mm);
        else
            sscanf(tz + 1, "%d", &hh);
        offset = (tz[0] == '-' ? -1 : 1) * (hh * 3600 + mm * 60);
    }

    vals[0] = CStringGetTextDatum(tz);
    vals[1] = Int32GetDatum(offset);
    ret = SPI_execute_with_args(
        "SELECT EXTRACT(year FROM t)::int, EXTRACT(month FROM t)::int, "
        "EXTRACT(day FROM t)::int, EXTRACT(hour FROM t)::int, "
        "EXTRACT(minute FROM t)::int, floor(EXTRACT(second FROM t))::int, "
        "(EXTRACT(microseconds FROM t)::bigint % 1000000) * 1000 "
        "FROM (SELECT CASE WHEN $1 = 'Z' OR $1 ~ '^[+-]' "
        "THEN (now() AT TIME ZONE 'UTC') + make_interval(secs => $2) "
        "ELSE now() AT TIME ZONE $1 END AS t) s",
        2, types, vals, NULL, true, 1);
    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return map;
    for (i = 0; i < 6; i++)
        f[i] = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, i + 1, &isnull));
    nano = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                       SPI_tuptable->tupdesc, 7, &isnull));
    SPI_freetuptable(SPI_tuptable);

    if (fields & NOW_DATE)
    {
        keys[n] = "year";   out[n++] = cypher_make_jsonb_int(f[0]);
        keys[n] = "month";  out[n++] = cypher_make_jsonb_int(f[1]);
        keys[n] = "day";    out[n++] = cypher_make_jsonb_int(f[2]);
    }
    if (fields & NOW_TIME)
    {
        keys[n] = "hour";   out[n++] = cypher_make_jsonb_int(f[3]);
        keys[n] = "minute"; out[n++] = cypher_make_jsonb_int(f[4]);
        keys[n] = "second"; out[n++] = cypher_make_jsonb_int(f[5]);
        keys[n] = "nanosecond"; out[n++] = cypher_make_jsonb_int(nano);
    }
    if (fields & NOW_ZONE)
    {
        keys[n] = "timezone"; out[n++] = cypher_make_jsonb_string(tz);
    }
    return make_jsonb_map(keys, out, n);
}

static Datum
func_date(Datum *args, bool *arg_nulls, int nargs)
{
    /* date(null) -> null (per spec); date() with no arg -> today. */
    if (nargs >= 1 && arg_nulls[0])
        return cypher_make_jsonb_null();

    /* A map with only a timezone: the current instant in that zone.  The
     * caller's argument array is left as it is. */
    if (nargs == 1)
    {
        Datum       now_map = temporal_now_in_zone_map(args[0], NOW_DATE);

        if (now_map != args[0])
        {
            Datum      *now_args = palloc(sizeof(Datum));

            now_args[0] = now_map;
            args = now_args;
        }
    }

    if (nargs == 0)
    {
        /* Return current date via SPI */
        int ret;
        bool isnull;
        int32 year, month, day;

        ret = SPI_execute("SELECT EXTRACT(year FROM CURRENT_DATE)::int, "
                          "EXTRACT(month FROM CURRENT_DATE)::int, "
                          "EXTRACT(day FROM CURRENT_DATE)::int", true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return cypher_make_jsonb_null();

        year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 2, &isnull));
        day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 3, &isnull));

        return make_temporal_date(year, month, day);
    }

    /* Check if argument is a string (ISO date) */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                /* Parse ISO date string.  Cypher accepts shorter forms
                 * than PG's ::date does:
                 *   YYYY            -> Jan 1 of year
                 *   YYYY-MM         -> 1st of month
                 *   YYYYMM          -> compact form
                 *   YYYYMMDD        -> compact form
                 *   YYYY-Www[-D]    -> ISO week date
                 *   YYYYWww[D]      -> compact ISO week
                 *   YYYY-DDD        -> ordinal day
                 *   YYYY-MM-DD      -> standard
                 * Pre-process before handing to ::date for the
                 * non-standard shapes; let PG do the rest. */
                StringInfoData sql;
                int ret;
                bool isnull;
                int32 year, month, day;
                int slen = scalar.val.string.len;
                const char *sv = scalar.val.string.val;
                int len = slen < 100 ? slen : 100;
                char buf[128];
                bool handled = false;

                memcpy(buf, sv, len);
                buf[len] = '\0';

                /* ISO week date forms: YYYY-Www[-D] or YYYYWww[D].
                 * Pick the appropriate to_date pattern based on shape. */
                if (len >= 6 && (buf[4] == 'W' || buf[4] == 'w' ||
                                 (buf[4] == '-' && (buf[5] == 'W' || buf[5] == 'w'))))
                {
                    const char *pattern = NULL;
                    if (buf[4] == '-')
                    {
                        if (len == 8)      pattern = "IYYY-\"W\"IW";       /* YYYY-Www */
                        else if (len == 10) pattern = "IYYY-\"W\"IW-ID";    /* YYYY-Www-D */
                    }
                    else
                    {
                        if (len == 7)      pattern = "IYYY\"W\"IW";        /* YYYYWww */
                        else if (len == 8) pattern = "IYYY\"W\"IWID";      /* YYYYWwwD */
                    }
                    if (pattern)
                    {
                        initStringInfo(&sql);
                        {
                            char *q = quote_literal_cstr(buf);

                            appendStringInfo(&sql,
                                "SELECT EXTRACT(year FROM d)::int, "
                                "EXTRACT(month FROM d)::int, "
                                "EXTRACT(day FROM d)::int "
                                "FROM (SELECT to_date(%s, '%s') AS d) sub",
                                q, pattern);
                            pfree(q);
                        }
                        ret = SPI_execute(sql.data, true, 1);
                        pfree(sql.data);
                        if (ret == SPI_OK_SELECT && SPI_processed > 0)
                        {
                            year = DatumGetInt32(SPI_getbinval(
                                SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 1, &isnull));
                            if (!isnull)
                            {
                                month = DatumGetInt32(SPI_getbinval(
                                    SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 2, &isnull));
                                day = DatumGetInt32(SPI_getbinval(
                                    SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 3, &isnull));
                                return make_temporal_date(year, month, day);
                            }
                        }
                    }
                }

                /* YYYY (4 digits) / YYYYMM (6 digits) / YYYYDDD (7 digits,
                 * ordinal day) / YYYYMMDD (8 digits) — compact forms.
                 * Expand to YYYY-MM-DD. */
                if (!handled && len >= 4 && len <= 8)
                {
                    bool all_digits = true;
                    int di;
                    for (di = 0; di < len; di++)
                        if (!isdigit((unsigned char) buf[di]))
                        { all_digits = false; break; }
                    if (all_digits)
                    {
                        char expanded[16];
                        if (len == 4)
                        {
                            snprintf(expanded, sizeof(expanded),
                                     "%c%c%c%c-01-01",
                                     buf[0], buf[1], buf[2], buf[3]);
                        }
                        else if (len == 6)
                        {
                            snprintf(expanded, sizeof(expanded),
                                     "%c%c%c%c-%c%c-01",
                                     buf[0], buf[1], buf[2], buf[3],
                                     buf[4], buf[5]);
                        }
                        else if (len == 7)
                        {
                            /* YYYYDDD ordinal day form: route through
                             * to_date with YYYYDDD pattern.  Compute
                             * here and short-circuit. */
                            initStringInfo(&sql);
                            {
                                char *q = quote_literal_cstr(buf);

                                appendStringInfo(&sql,
                                    "SELECT EXTRACT(year FROM d)::int, "
                                    "EXTRACT(month FROM d)::int, "
                                    "EXTRACT(day FROM d)::int "
                                    "FROM (SELECT to_date(%s, 'YYYYDDD') AS d) sub",
                                    q);
                                pfree(q);
                            }
                            ret = SPI_execute(sql.data, true, 1);
                            pfree(sql.data);
                            if (ret == SPI_OK_SELECT && SPI_processed > 0)
                            {
                                year = DatumGetInt32(SPI_getbinval(
                                    SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 1, &isnull));
                                if (!isnull)
                                {
                                    month = DatumGetInt32(SPI_getbinval(
                                        SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 2, &isnull));
                                    day = DatumGetInt32(SPI_getbinval(
                                        SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 3, &isnull));
                                    return make_temporal_date(year, month, day);
                                }
                            }
                            expanded[0] = '\0';
                        }
                        else if (len == 8)
                        {
                            snprintf(expanded, sizeof(expanded),
                                     "%c%c%c%c-%c%c-%c%c",
                                     buf[0], buf[1], buf[2], buf[3],
                                     buf[4], buf[5],
                                     buf[6], buf[7]);
                        }
                        else
                        {
                            expanded[0] = '\0';
                        }
                        if (expanded[0] != '\0')
                        {
                            memcpy(buf, expanded, strlen(expanded) + 1);
                            len = strlen(buf);
                        }
                    }
                }

                /* YYYY-DDD ordinal day (8 chars: 4 + 1 + 3) — route via
                 * to_date with YYYY-DDD pattern. */
                if (!handled && len == 8 && buf[4] == '-' &&
                    isdigit((unsigned char) buf[5]) &&
                    isdigit((unsigned char) buf[6]) &&
                    isdigit((unsigned char) buf[7]))
                {
                    initStringInfo(&sql);
                    {
                        char *q = quote_literal_cstr(buf);

                        appendStringInfo(&sql,
                            "SELECT EXTRACT(year FROM d)::int, "
                            "EXTRACT(month FROM d)::int, "
                            "EXTRACT(day FROM d)::int "
                            "FROM (SELECT to_date(%s, 'YYYY-DDD') AS d) sub",
                            q);
                        pfree(q);
                    }
                    ret = SPI_execute(sql.data, true, 1);
                    pfree(sql.data);
                    if (ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        year = DatumGetInt32(SPI_getbinval(
                            SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                        if (!isnull)
                        {
                            month = DatumGetInt32(SPI_getbinval(
                                SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 2, &isnull));
                            day = DatumGetInt32(SPI_getbinval(
                                SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 3, &isnull));
                            return make_temporal_date(year, month, day);
                        }
                    }
                }

                /* YYYY-MM (7 chars, with dash) -> YYYY-MM-01 */
                if (!handled && len == 7 && buf[4] == '-')
                {
                    buf[7] = '-';
                    buf[8] = '0';
                    buf[9] = '1';
                    buf[10] = '\0';
                    len = 10;
                }

                /* Manual parse for extreme years that PG's date type
                 * can't represent (Temporal10 [9] uses ±999999999).
                 * Format: [+-]YYYYYY..-MM-DD where year part can be
                 * up to 10 digits with optional sign. */
                {
                    int y_neg = 0;
                    int y_start = 0;
                    int p = 0;
                    int p_end = len;
                    int y_end;
                    if (p < p_end && (buf[p] == '+' || buf[p] == '-'))
                    {
                        if (buf[p] == '-') y_neg = 1;
                        p++;
                    }
                    y_start = p;
                    while (p < p_end && buf[p] >= '0' && buf[p] <= '9')
                        p++;
                    y_end = p;
                    if (y_end - y_start > 4 && p < p_end && buf[p] == '-')
                    {
                        /* Big-year form — parse manually. */
                        int64 y_val = 0;
                        int i;
                        int parse_m = 1, parse_d = 1;
                        for (i = y_start; i < y_end; i++)
                            y_val = y_val * 10 + (buf[i] - '0');
                        if (y_neg) y_val = -y_val;
                        /* Parse -MM-DD if present. */
                        if (p < p_end && buf[p] == '-')
                            p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_m = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                            p += 2;
                        }
                        if (p < p_end && buf[p] == '-')
                            p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_d = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                        }
                        return make_temporal_date((int) y_val,
                                                   parse_m, parse_d);
                    }
                }

                initStringInfo(&sql);
                {
                    char *q = quote_literal_cstr(buf);

                    appendStringInfo(&sql,
                        "SELECT EXTRACT(year FROM %s::date)::int, "
                        "EXTRACT(month FROM %s::date)::int, "
                        "EXTRACT(day FROM %s::date)::int",
                        q, q, q);
                    pfree(q);
                }

                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT || SPI_processed == 0)
                    return cypher_make_jsonb_null();

                year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 2, &isnull));
                day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 3, &isnull));

                return make_temporal_date(year, month, day);
            }
        }
    }

    /* Map argument.  Delegate to the shared resolver. */
    {
        int year, month, day;
        resolve_date_from_map(args[0], &year, &month, &day);
        return make_temporal_date(year, month, day);
    }
}

/* Resolve the {year, month, day} components from a date-map.  Cypher
 * accepts several shapes:
 *
 *   {year, month, day}         — direct calendar form
 *   {year, week [, dayOfWeek]} — ISO week date (default dow=1 Mon)
 *   {year, ordinalDay}         — day-of-year
 *   {year, quarter [, day]}    — calendar quarter
 *   {date: <other>}            — copy y/m/d from another temporal,
 *                                then apply field overrides above
 *
 * Used by date(), datetime(), localdatetime() — anything that has a
 * date component. */
static void
resolve_date_from_map(Datum map_d, int *out_year, int *out_month, int *out_day)
{
    int year, month = 1, day = 1;
    int week     = temporal_get_int_field(map_d, "week",        -1);
    bool have_dow = (temporal_get_int_field(map_d, "dayOfWeek", -1) != -1);
    int week_dow = temporal_get_int_field(map_d, "dayOfWeek",    1);
    int ord_day  = temporal_get_int_field(map_d, "ordinalDay",  -1);
    int quarter  = temporal_get_int_field(map_d, "quarter",     -1);
    /* Accept either {date: other} or {datetime: other} as the base
     * for the date portion — TCK fixtures use both. */
    Datum base   = cypher_jsonb_get_field(map_d, "date");
    bool have_base = (DatumGetPointer(base) != NULL &&
                      !cypher_jsonb_is_null_value(base));
    if (!have_base)
    {
        base = cypher_jsonb_get_field(map_d, "datetime");
        have_base = (DatumGetPointer(base) != NULL &&
                     !cypher_jsonb_is_null_value(base));
    }
    bool have_year = (temporal_get_int_field(map_d, "year", -1) != -1);
    bool have_month = (temporal_get_int_field(map_d, "month", -1) != -1);
    bool have_day = (temporal_get_int_field(map_d, "day", -1) != -1);

    if (have_base)
    {
        year  = temporal_get_int_field(base, "year",  1970);
        month = temporal_get_int_field(base, "month", 1);
        day   = temporal_get_int_field(base, "day",   1);
    }
    else
    {
        year = 1970;
    }

    if (have_year)
        year = temporal_get_int_field(map_d, "year", year);

    /* When week-based fields are applied to a {date: <base>} input,
     * inherit base's iso-dow when dayOfWeek isn't explicit, and use
     * base's iso-year when year isn't explicit.  E.g.
     *   {date: date('1816-12-31'), week: 2}      -> 1817-W02-Tue
     *     (iso-year 1817 from base; iso-dow Tue from base)
     *   {date: date('1816-12-31'), year: 1817, week: 2} -> 1817-W02-Tue
     *     (year explicit; iso-dow still inherited Tue) */
    if (have_base && week >= 0 && (!have_year || !have_dow))
    {
        StringInfoData sql;
        bool isnull;
        int ret;
        /* Use BASE's date (not post-year-override) so the inherited
         * isodow/isoyear reflects the actual base date. */
        int orig_year = temporal_get_int_field(base, "year", 1970);
        int orig_month = temporal_get_int_field(base, "month", 1);
        int orig_day = temporal_get_int_field(base, "day", 1);
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isoyear FROM make_date(%d, %d, %d))::int, "
            "EXTRACT(isodow FROM make_date(%d, %d, %d))::int",
            orig_year, orig_month, orig_day,
            orig_year, orig_month, orig_day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            if (!have_year)
                year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                           SPI_tuptable->tupdesc, 1, &isnull));
            if (!have_dow)
                week_dow = DatumGetInt32(SPI_getbinval(
                              SPI_tuptable->vals[0],
                              SPI_tuptable->tupdesc, 2, &isnull));
        }
    }

    if (week >= 0)
    {
        StringInfoData sql;
        int isodow_jan4 = 1;
        int ret;
        bool isnull;
        int64 jan4_jdn, week1_mon_jdn, target_jdn;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isodow FROM make_date(%d, 1, 4))::int", year);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            isodow_jan4 = DatumGetInt32(SPI_getbinval(
                SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }
        jan4_jdn = ymd_to_jdn(year, 1, 4);
        week1_mon_jdn = jan4_jdn - (isodow_jan4 - 1);
        target_jdn = week1_mon_jdn + (int64)(week - 1) * 7
                     + (week_dow - 1);
        jdn_to_ymd(target_jdn, &year, &month, &day);
    }
    else if (ord_day >= 0)
    {
        int64 jan1 = ymd_to_jdn(year, 1, 1);
        jdn_to_ymd(jan1 + (ord_day - 1), &year, &month, &day);
    }
    else if (quarter >= 0)
    {
        int day_of_quarter = temporal_get_int_field(map_d,
                                  "dayOfQuarter", -1);
        /* When a base date is provided, `{quarter: N}` preserves the
         * month-within-quarter (1st/2nd/3rd) and the day.  E.g. base
         * Nov-11 (3rd month of Q4) with quarter=3 -> 3rd month of Q3
         * (Sep), but TCK convention is 0-indexed slot inside the
         * quarter: Nov-11 is in slot 1 of Q4, so quarter=3 yields
         * slot 1 of Q3 = Aug.  Without a base, default month is the
         * quarter's first. */
        if (have_base)
        {
            int month_in_q = (month - 1) % 3;
            month = (quarter - 1) * 3 + 1 + month_in_q;
        }
        else
        {
            month = (quarter - 1) * 3 + 1;
        }
        if (day_of_quarter >= 0)
        {
            /* dayOfQuarter overrides month/day: walk forward from
             * Q-start by (dayOfQuarter - 1) days. */
            int qstart_month = (quarter - 1) * 3 + 1;
            int64 jdn = ymd_to_jdn(year, qstart_month, 1)
                        + (day_of_quarter - 1);
            jdn_to_ymd(jdn, &year, &month, &day);
        }
        else if (have_day)
            day = temporal_get_int_field(map_d, "day", 1);
        else if (!have_base)
            day = 1;
    }
    else
    {
        if (have_month)
            month = temporal_get_int_field(map_d, "month", 1);
        else if (!have_base)
            month = 1;
        if (have_day)
            day = temporal_get_int_field(map_d, "day", 1);
        else if (!have_base)
            day = 1;
    }

    *out_year = year;
    *out_month = month;
    *out_day = day;
}

/* Resolve time fields from a time-bearing map.  Supports {time:<other>}
 * copy-from with sub-field overrides.  Sub-second precision is
 * normalized to nanoseconds: the millisecond, microsecond and nanosecond
 * keys present are summed (see below).  A timezone in the map replaces
 * the base's, shifting the wall-clock time when both are known. */
static void
resolve_time_from_map_full(Datum map_d,
                           int *out_hour, int *out_minute, int *out_second,
                           int64 *out_nanosecond, char **out_timezone)
{
    int hour = 0, minute = 0, second = 0;
    int64 nano = 0;
    char *tz = NULL;
    /* Accept either {time: other} or {datetime: other} as the base
     * for the time portion. */
    Datum base = cypher_jsonb_get_field(map_d, "time");
    bool have_base = (DatumGetPointer(base) != NULL &&
                      !cypher_jsonb_is_null_value(base));
    if (!have_base)
    {
        base = cypher_jsonb_get_field(map_d, "datetime");
        have_base = (DatumGetPointer(base) != NULL &&
                     !cypher_jsonb_is_null_value(base));
    }

    if (have_base)
    {
        hour   = temporal_get_int_field(base, "hour",   0);
        minute = temporal_get_int_field(base, "minute", 0);
        second = temporal_get_int_field(base, "second", 0);
        nano   = (int64) temporal_get_int_field(base, "nanosecond", 0);
        {
            Datum tz_d = cypher_jsonb_get_field(base, "timezone");
            if (DatumGetPointer(tz_d) != NULL &&
                !cypher_jsonb_is_null_value(tz_d))
                tz = cypher_jsonb_to_cstring(tz_d);
        }
    }

    if (temporal_get_int_field(map_d, "hour", -1) != -1)
        hour   = temporal_get_int_field(map_d, "hour",   hour);
    if (temporal_get_int_field(map_d, "minute", -1) != -1)
        minute = temporal_get_int_field(map_d, "minute", minute);
    if (temporal_get_int_field(map_d, "second", -1) != -1)
        second = temporal_get_int_field(map_d, "second", second);

    /* Sub-second precision.  Cypher TCK semantics: when multiple
     * sub-second keys are present, sum them all into nanoseconds:
     * `{millisecond:123, microsecond:456, nanosecond:789}` -> 123ms +
     * 456us + 789ns = 123_456_789 ns.  When only one is set it is
     * converted directly.  Each component is independent, not
     * "largest wins". */
    {
        int64 sum_ns = 0;
        bool any = false;
        if (temporal_get_int_field(map_d, "millisecond", -1) != -1)
        {
            sum_ns += (int64) temporal_get_int_field(map_d,
                              "millisecond", 0) * 1000000;
            any = true;
        }
        if (temporal_get_int_field(map_d, "microsecond", -1) != -1)
        {
            sum_ns += (int64) temporal_get_int_field(map_d,
                              "microsecond", 0) * 1000;
            any = true;
        }
        if (temporal_get_int_field(map_d, "nanosecond", -1) != -1)
        {
            sum_ns += (int64) temporal_get_int_field(map_d,
                              "nanosecond", 0);
            any = true;
        }
        if (any) nano = sum_ns;
    }

    /* Timezone override.  When base has a timezone AND the map
     * specifies a different one, Cypher converts the wall-time to
     * preserve the absolute instant: `{time: t@+01:00, timezone:
     * '+05:00'}` shifts h:m by +4 hours.  A named zone's offset is
     * looked up through PostgreSQL at the target date. */
    {
        Datum tz_d = cypher_jsonb_get_field(map_d, "timezone");
        if (DatumGetPointer(tz_d) != NULL &&
            !cypher_jsonb_is_null_value(tz_d))
        {
            char *new_tz = cypher_jsonb_to_cstring(tz_d);
            if (have_base && tz != NULL && new_tz != NULL)
            {
                /* Parse +HH:MM into minutes.  For named zones, look
                 * up the offset at this date via PG. */
                int old_off = 0, new_off = 0;
                int hh = 0, mm = 0, sgn = 1;
                if (tz[0] == '+' || tz[0] == '-')
                {
                    sgn = (tz[0] == '-') ? -1 : 1;
                    sscanf(tz + 1, "%d:%d", &hh, &mm);
                    old_off = sgn * (hh * 60 + mm);
                }
                else
                {
                    /* Named zone — look up offset at the *effective*
                     * target date, not at the base's stored date.
                     * When the caller projects a time-with-zone onto a
                     * new date (Temporal3 [10]: otherTime is Oct 11
                     * Stockholm but the result date is March 28), the
                     * historical DST status at the target date is what
                     * matters for the wall-clock conversion.  Resolve
                     * the target date the same way new_off does below:
                     * map.year/month/day → map.date sub-field → base. */
                    int yr = temporal_get_int_field(map_d, "year", -1);
                    int mo = temporal_get_int_field(map_d, "month", 1);
                    int dy = temporal_get_int_field(map_d, "day", 1);
                    if (yr < 0)
                    {
                        Datum date_field = cypher_jsonb_get_field(map_d, "date");
                        if (DatumGetPointer(date_field) != NULL &&
                            !cypher_jsonb_is_null_value(date_field))
                        {
                            int y2 = temporal_get_int_field(date_field, "year", -1);
                            if (y2 >= 0)
                            {
                                int dy2;
                                yr = y2;
                                mo = temporal_get_int_field(date_field, "month", 1);
                                dy2 = temporal_get_int_field(date_field, "day", -1);
                                /* Preserve any explicit map.day override —
                                 * the date sub-field doesn't overwrite it. */
                                if (temporal_get_int_field(map_d, "day", -1) == -1)
                                    dy = (dy2 >= 0) ? dy2 : 1;
                            }
                        }
                    }
                    if (yr < 0)
                    {
                        yr = temporal_get_int_field(base, "year", -1);
                        mo = temporal_get_int_field(base, "month", 1);
                        dy = temporal_get_int_field(base, "day", 1);
                    }
                    if (yr >= 0)
                    {
                        StringInfoData sql;
                        int ret;
                        bool isnull;
                        char *tz_quoted;
                        initStringInfo(&sql);
                        tz_quoted = quote_literal_cstr(tz);
                        appendStringInfo(&sql,
                            "SELECT (EXTRACT(epoch FROM "
                            "'%04d-%02d-%02dT00:00:00'::timestamp) - "
                            "EXTRACT(epoch FROM "
                            "'%04d-%02d-%02dT00:00:00'::timestamp "
                            "AT TIME ZONE %s))::int",
                            yr, mo, dy, yr, mo, dy, tz_quoted);
                        pfree(tz_quoted);
                        ret = SPI_execute(sql.data, true, 1);
                        pfree(sql.data);
                        if (ret == SPI_OK_SELECT && SPI_processed > 0)
                        {
                            int32 off_sec = DatumGetInt32(
                                SPI_getbinval(SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 1, &isnull));
                            if (!isnull)
                                old_off = off_sec / 60;
                        }
                    }
                }
                hh = mm = 0; sgn = 1;
                if (new_tz[0] == '+' || new_tz[0] == '-')
                {
                    sgn = (new_tz[0] == '-') ? -1 : 1;
                    sscanf(new_tz + 1, "%d:%d", &hh, &mm);
                    new_off = sgn * (hh * 60 + mm);
                }
                else
                {
                    /* Named zone — look up offset via PG SPI.  Resolve
                     * the date in order of: map's own year/month/day,
                     * map's {date: <other>} sub-field, base's
                     * year/month/day.  Preserve explicit map.day /
                     * map.month overrides so they aren't shadowed by
                     * the date sub-field (Temporal3 [10]). */
                    int yr = temporal_get_int_field(map_d, "year", -1);
                    int mo = temporal_get_int_field(map_d, "month", 1);
                    int dy = temporal_get_int_field(map_d, "day", 1);
                    bool have_map_day   = (temporal_get_int_field(map_d, "day", -1) != -1);
                    bool have_map_month = (temporal_get_int_field(map_d, "month", -1) != -1);
                    if (yr < 0)
                    {
                        Datum date_field = cypher_jsonb_get_field(map_d, "date");
                        if (DatumGetPointer(date_field) != NULL &&
                            !cypher_jsonb_is_null_value(date_field))
                        {
                            int y2 = temporal_get_int_field(date_field, "year", -1);
                            if (y2 >= 0)
                            {
                                yr = y2;
                                if (!have_map_month)
                                    mo = temporal_get_int_field(date_field, "month", 1);
                                if (!have_map_day)
                                    dy = temporal_get_int_field(date_field, "day", 1);
                            }
                        }
                    }
                    if (yr < 0)
                    {
                        yr = temporal_get_int_field(base, "year", -1);
                        if (!have_map_month)
                            mo = temporal_get_int_field(base, "month", 1);
                        if (!have_map_day)
                            dy = temporal_get_int_field(base, "day", 1);
                    }
                    if (yr >= 0)
                    {
                        StringInfoData sql;
                        int ret;
                        bool isnull;
                        char *tz_quoted;
                        initStringInfo(&sql);
                        tz_quoted = quote_literal_cstr(new_tz);
                        appendStringInfo(&sql,
                            "SELECT (EXTRACT(epoch FROM "
                            "'%04d-%02d-%02dT00:00:00'::timestamp) - "
                            "EXTRACT(epoch FROM "
                            "'%04d-%02d-%02dT00:00:00'::timestamp "
                            "AT TIME ZONE %s))::int",
                            yr, mo, dy, yr, mo, dy, tz_quoted);
                        pfree(tz_quoted);
                        ret = SPI_execute(sql.data, true, 1);
                        pfree(sql.data);
                        if (ret == SPI_OK_SELECT && SPI_processed > 0)
                        {
                            int32 off_sec = DatumGetInt32(
                                SPI_getbinval(SPI_tuptable->vals[0],
                                    SPI_tuptable->tupdesc, 1, &isnull));
                            if (!isnull)
                                new_off = off_sec / 60;
                        }
                    }
                }
                if (old_off != new_off)
                {
                    /* Shift wall-time by the delta. */
                    int delta_min = new_off - old_off;
                    int total_min = hour * 60 + minute + delta_min;
                    /* Wrap into [0, 1440). */
                    total_min = ((total_min % 1440) + 1440) % 1440;
                    hour = total_min / 60;
                    minute = total_min % 60;
                }
            }
            if (tz != NULL) pfree(tz);
            tz = new_tz;
        }
    }

    /* Trim trailing ":00" seconds component from numeric tz offsets
     * ("+02:05:00" → "+02:05") per Cypher canonical form.
     * (Temporal1 [13]) */
    if (tz != NULL)
    {
        int tz_len = (int) strlen(tz);
        if (tz_len >= 9 &&
            (tz[0] == '+' || tz[0] == '-') &&
            tz[3] == ':' && tz[6] == ':' &&
            tz[7] == '0' && tz[8] == '0')
        {
            tz[6] = '\0';
        }
    }

    *out_hour = hour;
    *out_minute = minute;
    *out_second = second;
    if (out_nanosecond) *out_nanosecond = nano;
    if (out_timezone)   *out_timezone = tz;
    else if (tz)        pfree(tz);
}

static int64 epoch_datetimes_direct = 0;
/* the last epoch datetime built, with its instant and time zone */
static Jsonb *epoch_memo_val = NULL;
static double epoch_memo_secs = 0;
static const pg_tz *epoch_memo_tz = NULL;

/*
 * datetime() - returns current datetime or parses from map/string
 */
static Datum
func_datetime(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs >= 1 && arg_nulls[0])
        return cypher_make_jsonb_null();

    /* A map with only a timezone: the current instant in that zone.  The
     * caller's argument array is left as it is. */
    if (nargs == 1)
    {
        Datum       now_map = temporal_now_in_zone_map(args[0], NOW_DATE | NOW_TIME | NOW_ZONE);

        if (now_map != args[0])
        {
            Datum      *now_args = palloc(sizeof(Datum));

            now_args[0] = now_map;
            args = now_args;
        }
    }

    if (nargs == 0)
    {
        int ret;
        bool isnull;
        int32 year, month, day, hour, minute, second;

        ret = SPI_execute(
            "SELECT EXTRACT(year FROM NOW())::int, "
            "EXTRACT(month FROM NOW())::int, "
            "EXTRACT(day FROM NOW())::int, "
            "EXTRACT(hour FROM NOW())::int, "
            "EXTRACT(minute FROM NOW())::int, "
            "FLOOR(EXTRACT(second FROM NOW()))::int", true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return cypher_make_jsonb_null();

        year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 2, &isnull));
        day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 3, &isnull));
        hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 4, &isnull));
        minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 5, &isnull));
        second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 6, &isnull));

        return make_temporal_datetime(year, month, day, hour, minute, second);
    }

    /* Check if argument is a string (ISO datetime) */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                StringInfoData sql;
                int ret;
                bool isnull;
                int32 year, month, day, hour, minute, second;
                int len = scalar.val.string.len < 200 ? scalar.val.string.len : 200;
                char buf[256];
                const char *ts_str;
                bool is_iso_week = false;

                /* Copy string to null-terminated buffer */
                if (len > 255) len = 255;
                memcpy(buf, scalar.val.string.val, len);
                buf[len] = '\0';
                ts_str = buf;

                /* Try the compressed-ISO normalizer first.  If it
                 * succeeds, use the canonical YYYY-MM-DDTHH:MM:SS form
                 * for the rest of the datetime parsing path
                 * (Temporal2 [4][5]). */
                {
                    char norm_dt[128];
                    if (cypher_normalize_iso_datetime(scalar.val.string.val,
                                                      scalar.val.string.len,
                                                      norm_dt, sizeof(norm_dt)))
                    {
                        int nlen = (int) strlen(norm_dt);
                        if (nlen < (int) sizeof(buf))
                        {
                            memcpy(buf, norm_dt, nlen);
                            buf[nlen] = '\0';
                            len = nlen;
                            ts_str = buf;
                        }
                    }
                }

                /* Detect ISO week date format: YYYY-Www or YYYY-Www-D */
                if (len >= 8 && buf[4] == '-' &&
                    (buf[5] == 'W' || buf[5] == 'w'))
                    is_iso_week = true;

                initStringInfo(&sql);
                if (is_iso_week)
                {
                    /* ISO week dates: use to_date for the date part.
                     * The time portion is not read here: the result is
                     * tz-naive midnight. */
                    {
                        char *q = quote_literal_cstr(ts_str);

                        appendStringInfo(&sql,
                            "SELECT EXTRACT(year FROM "
                            "(CASE WHEN %s ~ '-W[0-9]+-[0-9]' "
                            " THEN to_date(%s, 'IYYY-\"W\"IW-ID') "
                            " ELSE to_date(%s, 'IYYY-\"W\"IW') END)"
                            "::timestamp)::int, "
                            "EXTRACT(month FROM "
                            "(CASE WHEN %s ~ '-W[0-9]+-[0-9]' "
                            " THEN to_date(%s, 'IYYY-\"W\"IW-ID') "
                            " ELSE to_date(%s, 'IYYY-\"W\"IW') END)"
                            "::timestamp)::int, "
                            "EXTRACT(day FROM "
                            "(CASE WHEN %s ~ '-W[0-9]+-[0-9]' "
                            " THEN to_date(%s, 'IYYY-\"W\"IW-ID') "
                            " ELSE to_date(%s, 'IYYY-\"W\"IW') END)"
                            "::timestamp)::int, "
                            "0, 0, 0",
                            q, q, q, q, q, q, q, q, q);
                        pfree(q);
                    }
                    ret = SPI_execute(sql.data, true, 1);
                    pfree(sql.data);
                    if (ret != SPI_OK_SELECT || SPI_processed == 0)
                        return cypher_make_jsonb_null();
                    year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 1, &isnull));
                    month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 2, &isnull));
                    day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                SPI_tuptable->tupdesc, 3, &isnull));
                    return make_temporal_datetime_full(
                        year, month, day, 0, 0, 0, 0, "Z");
                }
                else
                {
                    /* Detect a timezone suffix in the input so it can
                     * be preserved verbatim instead of letting PG
                     * normalize to UTC.  Suffix forms supported:
                     *   Z                           (UTC)
                     *   +HH:MM / -HH:MM             (offset, colon)
                     *   +HHMM / -HHMM               (offset, compact)
                     *   +HH / -HH                   (offset, hour-only)
                     *   [Region/Name]               (named zone, with prior offset)
                     * The naive datetime portion is everything before
                     * the suffix; it is parsed as a tz-naive timestamp
                     * and the explicit zone string is re-attached. */
                    char tz_buf[64] = "";
                    char naive_buf[256];
                    int blen = (int) strlen(buf);
                    int suffix_start = blen;
                    int j;

                    /* Scan for a `[...]` named-zone suffix first. */
                    for (j = blen - 1; j > 0; j--)
                    {
                        if (buf[j] == ']')
                        {
                            int k;
                            for (k = j - 1; k > 0; k--)
                                if (buf[k] == '[') break;
                            if (k > 0 && buf[k] == '[')
                            {
                                /* tz_buf gets the content between [ and ]. */
                                int n = j - k - 1;
                                if (n > 0 && n < (int) sizeof(tz_buf))
                                {
                                    memcpy(tz_buf, buf + k + 1, n);
                                    tz_buf[n] = '\0';
                                }
                                suffix_start = k;
                                break;
                            }
                        }
                        if (!isdigit((unsigned char) buf[j]) &&
                            buf[j] != ':' && buf[j] != '-' &&
                            buf[j] != '+' && buf[j] != 'T' &&
                            buf[j] != '.' && buf[j] != 'Z' &&
                            buf[j] != 'W')
                            break;
                    }
                    /* If no [zone], find an offset / Z prefix in the
                     * tail of the time portion. */
                    if (tz_buf[0] == '\0')
                    {
                        /* Find last 'T' to bound time portion. */
                        int tpos = -1;
                        int k;
                        for (k = 0; k < suffix_start; k++)
                            if (buf[k] == 'T') { tpos = k; break; }
                        if (tpos >= 0)
                        {
                            /* Look for Z, +, or - in [tpos+1, suffix_start). */
                            for (k = tpos + 1; k < suffix_start; k++)
                            {
                                if (buf[k] == 'Z')
                                {
                                    strcpy(tz_buf, "Z");
                                    suffix_start = k;
                                    break;
                                }
                                if ((buf[k] == '+' || buf[k] == '-')
                                    && k + 2 < blen
                                    && isdigit((unsigned char) buf[k + 1]))
                                {
                                    int hh = 0, mm = 0;
                                    char sgn = buf[k];
                                    /* Peek two digits, optional :MM
                                     * or compact MM. */
                                    hh = (buf[k + 1] - '0') * 10 +
                                         (buf[k + 2] - '0');
                                    if (k + 4 < blen &&
                                        buf[k + 3] == ':' &&
                                        isdigit((unsigned char) buf[k + 4]))
                                    {
                                        mm = (buf[k + 4] - '0') * 10 +
                                             (buf[k + 5] - '0');
                                    }
                                    else if (k + 4 < blen &&
                                             isdigit((unsigned char) buf[k + 3]) &&
                                             isdigit((unsigned char) buf[k + 4]))
                                    {
                                        mm = (buf[k + 3] - '0') * 10 +
                                             (buf[k + 4] - '0');
                                    }
                                    snprintf(tz_buf, sizeof(tz_buf),
                                             "%c%02d:%02d", sgn, hh, mm);
                                    suffix_start = k;
                                    break;
                                }
                            }
                        }
                    }

                    /* naive_buf = input without the tz suffix. */
                    {
                        int n = suffix_start;
                        if (n > (int) sizeof(naive_buf) - 1)
                            n = sizeof(naive_buf) - 1;
                        memcpy(naive_buf, buf, n);
                        naive_buf[n] = '\0';
                    }

                    {
                        char *q = quote_literal_cstr(naive_buf);

                        appendStringInfo(&sql,
                            "SELECT EXTRACT(year FROM %s::timestamp)::int, "
                            "EXTRACT(month FROM %s::timestamp)::int, "
                            "EXTRACT(day FROM %s::timestamp)::int, "
                            "EXTRACT(hour FROM %s::timestamp)::int, "
                            "EXTRACT(minute FROM %s::timestamp)::int, "
                            "FLOOR(EXTRACT(second FROM %s::timestamp))::int",
                            q, q, q, q, q, q);
                        pfree(q);
                    }

                    ret = SPI_execute(sql.data, true, 1);
                    pfree(sql.data);
                    if (ret != SPI_OK_SELECT || SPI_processed == 0)
                        return cypher_make_jsonb_null();

                    year = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
                    month = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2, &isnull));
                    day = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3, &isnull));
                    hour = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4, &isnull));
                    minute = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 5, &isnull));
                    second = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 6, &isnull));
                    {
                        /* Parse nanos directly from the input string
                         * (preceding the tz suffix) so full
                         * sub-microsecond precision is preserved. */
                        int64 nano = 0;
                        {
                            const char *src = scalar.val.string.val;
                            int slen = scalar.val.string.len;
                            int j;
                            for (j = 0; j < slen; j++)
                            {
                                if (src[j] == '.')
                                {
                                    int k;
                                    int digits[9] = {0,0,0,0,0,0,0,0,0};
                                    int n_digits = 0;
                                    for (k = j + 1;
                                         k < slen && n_digits < 9 &&
                                         src[k] >= '0' && src[k] <= '9';
                                         k++)
                                        digits[n_digits++] = src[k] - '0';
                                    for (k = 0; k < 9; k++)
                                        nano = nano * 10 + digits[k];
                                    break;
                                }
                            }
                        }
                        const char *tz_use = tz_buf[0] != '\0' ? tz_buf : "Z";
                        return make_temporal_datetime_full(
                            year, month, day, hour, minute, second,
                            nano, tz_use);
                    }
                }
            }
        }
    }

    /* Map argument — check for epochMillis / epochSeconds first */
    {
        Datum em_val = cypher_jsonb_get_field(args[0], "epochMillis");
        Datum es_val;
        double epoch_secs = 0;
        bool have_epoch = false;

        /* Try camelCase first, then lowercase */
        if (DatumGetPointer(em_val) == NULL ||
            cypher_jsonb_is_null_value(em_val))
            em_val = cypher_jsonb_get_field(args[0], "epochmillis");

        if (DatumGetPointer(em_val) != NULL &&
            !cypher_jsonb_is_null_value(em_val))
        {
            epoch_secs = cypher_jsonb_to_float8(em_val) / 1000.0;
            have_epoch = true;
        }

        if (!have_epoch)
        {
            es_val = cypher_jsonb_get_field(args[0], "epochSeconds");
            if (DatumGetPointer(es_val) == NULL ||
                cypher_jsonb_is_null_value(es_val))
                es_val = cypher_jsonb_get_field(args[0], "epochseconds");

            if (DatumGetPointer(es_val) != NULL &&
                !cypher_jsonb_is_null_value(es_val))
            {
                epoch_secs = cypher_jsonb_to_float8(es_val);
                have_epoch = true;
            }
        }

        if (have_epoch && isfinite(epoch_secs))
        {
            /* The fields the statement below gives, from the functions it
             * calls, in-process: its %f literal read as the literal is
             * (numeric to float8, the text's exact value), to_timestamp's
             * float8_timestamptz, each field's extract_timestamptz under
             * the session's time zone, the second's FLOOR, and the ::int
             * cast's numeric_int4.
             * A non-finite epoch keeps the statement, and its error. */
            static const char *const fields[6] = {
                "year", "month", "day", "hour", "minute", "second"
            };
            char        lit[400];
            Datum       ts;
            int32       f[6];
            int         i;
            Datum       result;

            /* the same instant under the same time zone gives the same
             * value: a filter reading .month and .day of one birthday
             * evaluates it once for each */
            if (epoch_memo_val != NULL && epoch_memo_secs == epoch_secs &&
                epoch_memo_tz == session_timezone)
            {
                epoch_datetimes_direct++;
                return datumCopy(PointerGetDatum(epoch_memo_val), false, -1);
            }
            snprintf(lit, sizeof(lit), "%f", epoch_secs);
            ts = DirectFunctionCall1(float8_timestamptz,
                                     Float8GetDatum(strtod(lit, NULL)));
            for (i = 0; i < 6; i++)
            {
                Datum       field = DirectFunctionCall2(extract_timestamptz,
                                        CStringGetTextDatum(fields[i]), ts);

                /* The second carries its fraction; the cast alone would
                 * round 19.6 up to 20, so it is floored first, as the
                 * statement floors it. */
                if (i == 5)
                    field = DirectFunctionCall1(numeric_floor, field);
                f[i] = DatumGetInt32(DirectFunctionCall1(numeric_int4, field));
            }
            epoch_datetimes_direct++;
            result = make_temporal_datetime(f[0], f[1], f[2], f[3], f[4], f[5]);
            if (epoch_memo_val != NULL)
                pfree(epoch_memo_val);
            epoch_memo_val = (Jsonb *) MemoryContextAlloc(TopMemoryContext,
                                                          VARSIZE_ANY(DatumGetPointer(result)));
            memcpy(epoch_memo_val, DatumGetPointer(result), VARSIZE_ANY(DatumGetPointer(result)));
            epoch_memo_secs = epoch_secs;
            epoch_memo_tz = session_timezone;
            return result;
        }
        if (have_epoch)
        {
            StringInfoData sql;
            int ret;
            bool isnull;
            int32 year, month, day, hour, minute, second;

            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT EXTRACT(year FROM to_timestamp(%f))::int, "
                "EXTRACT(month FROM to_timestamp(%f))::int, "
                "EXTRACT(day FROM to_timestamp(%f))::int, "
                "EXTRACT(hour FROM to_timestamp(%f))::int, "
                "EXTRACT(minute FROM to_timestamp(%f))::int, "
                "FLOOR(EXTRACT(second FROM to_timestamp(%f)))::int",
                epoch_secs, epoch_secs, epoch_secs,
                epoch_secs, epoch_secs, epoch_secs);

            ret = SPI_execute(sql.data, true, 1);
            pfree(sql.data);
            if (ret != SPI_OK_SELECT || SPI_processed == 0)
                return cypher_make_jsonb_null();

            year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 1, &isnull));
            month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 2, &isnull));
            day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 3, &isnull));
            hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 4, &isnull));
            minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 5, &isnull));
            second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 6, &isnull));

            return make_temporal_datetime(year, month, day,
                                          hour, minute, second);
        }
    }

    /* Map argument: dispatch through resolve_date_from_map (handles
     * {date:other}, {week, dayOfWeek}, {ordinalDay}, {quarter}) and
     * resolve_time_from_map_full ({time:other}, hour/minute/second,
     * nanosecond / microsecond / millisecond, timezone).  Default
     * timezone for datetime() is "Z" (UTC) when none is supplied —
     * matches Cypher's default-time-zone behavior. */
    {
        int year, month, day, hour, minute, second;
        int64 nano = 0;
        char *tz = NULL;
        Datum result;

        resolve_date_from_map(args[0], &year, &month, &day);
        resolve_time_from_map_full(args[0], &hour, &minute, &second,
                                   &nano, &tz);
        if (tz == NULL || tz[0] == '\0')
            tz = pstrdup("Z");
        result = make_temporal_datetime_full(year, month, day,
                                             hour, minute, second,
                                             nano, tz);
        pfree(tz);
        return result;
    }
}

/* Session-local: datetime({epochMillis | epochSeconds}) values built
 * without the statement. */
int64
cypher_epoch_datetimes_direct(void)
{
    return epoch_datetimes_direct;
}

/*
 * localtime() - returns current local time as {hour, minute, second}
 */
static Datum
func_localtime(Datum *args, bool *arg_nulls, int nargs)
{
    int ret;
    bool isnull;
    int32 hour = 0, minute = 0, second = 0;

    if (nargs >= 1 && arg_nulls[0])
        return cypher_make_jsonb_null();

    /* A map with only a timezone: the current instant in that zone.  The
     * caller's argument array is left as it is. */
    if (nargs == 1)
    {
        Datum       now_map = temporal_now_in_zone_map(args[0], NOW_TIME);

        if (now_map != args[0])
        {
            Datum      *now_args = palloc(sizeof(Datum));

            now_args[0] = now_map;
            args = now_args;
        }
    }

    /* No-arg form: current local time. */
    if (nargs == 0)
    {
        ret = SPI_execute(
            "SELECT EXTRACT(hour FROM LOCALTIME)::int, "
            "EXTRACT(minute FROM LOCALTIME)::int, "
            "FLOOR(EXTRACT(second FROM LOCALTIME))::int", true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return cypher_make_jsonb_null();

        hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 2, &isnull));
        second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 3, &isnull));
    }
    else
    {
        /* String form: ISO time like "12:34:56" or "12:34:56.123456".
         * Parse via PG's time type, extracting sub-second microseconds
         * which are widened to nanoseconds for storage. */
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                StringInfoData sql;
                int len = scalar.val.string.len < 100
                          ? scalar.val.string.len : 100;
                int64 nano = 0;
                char buf[128];
                const char *parse_src;
                int parse_len;
                char norm[128];

                /* Normalize compressed forms (e.g. '21' -> '21:00',
                 * '2140' -> '21:40').  A 'T' is prepended so the
                 * shared datetime normalizer treats the input as a
                 * time-only suffix; then the date portion is
                 * stripped. */
                if (len > 0 && len < (int) sizeof(buf) - 2)
                {
                    char tbuf[128];
                    char tnorm[128];
                    int n;
                    /* Build "T<input>" so the normalizer recognises
                     * everything after T as the time portion. */
                    tbuf[0] = 'T';
                    memcpy(tbuf + 1, scalar.val.string.val, len);
                    tbuf[len + 1] = '\0';
                    if (cypher_normalize_iso_datetime(tbuf, len + 1,
                                                      tnorm, sizeof(tnorm)) &&
                        tnorm[0] == 'T')
                    {
                        n = (int) strlen(tnorm + 1);
                        if (n > 0 && n < (int) sizeof(norm))
                        {
                            memcpy(norm, tnorm + 1, n);
                            norm[n] = '\0';
                            parse_src = norm;
                            parse_len = n;
                        }
                        else
                        {
                            parse_src = scalar.val.string.val;
                            parse_len = scalar.val.string.len;
                        }
                    }
                    else
                    {
                        parse_src = scalar.val.string.val;
                        parse_len = scalar.val.string.len;
                    }
                }
                else
                {
                    parse_src = scalar.val.string.val;
                    parse_len = scalar.val.string.len;
                }

                /* Parse sub-second nanos directly from the (possibly
                 * normalized) string so precision is not lost
                 * through PG's microsecond `time` type. */
                {
                    int j;
                    for (j = 0; j < parse_len; j++)
                    {
                        if (parse_src[j] == '.')
                        {
                            int k;
                            int digits[9] = {0,0,0,0,0,0,0,0,0};
                            int n_digits = 0;
                            for (k = j + 1;
                                 k < parse_len && n_digits < 9 &&
                                 parse_src[k] >= '0' &&
                                 parse_src[k] <= '9';
                                 k++)
                            {
                                digits[n_digits++] = parse_src[k] - '0';
                            }
                            for (k = 0; k < 9; k++)
                                nano = nano * 10 + digits[k];
                            break;
                        }
                    }
                }

                len = parse_len < 100 ? parse_len : 100;
                memcpy(buf, parse_src, len);
                buf[len] = '\0';

                /* PG time still supplies hour/minute/second; nano
                 * is computed above. */
                initStringInfo(&sql);
                {
                    char *q = quote_literal_cstr(buf);

                    appendStringInfo(&sql,
                        "SELECT EXTRACT(hour   FROM %s::time)::int, "
                        "EXTRACT(minute FROM %s::time)::int, "
                        "FLOOR(EXTRACT(second FROM %s::time))::int",
                        q, q, q);
                    pfree(q);
                }
                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT || SPI_processed == 0)
                    return cypher_make_jsonb_null();
                hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 2, &isnull));
                second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 3, &isnull));
                if (nano > 0)
                {
                    const char *keys[] = {"hour", "minute", "second",
                                          "nanosecond"};
                    Datum values[4];
                    values[0] = cypher_make_jsonb_int(hour);
                    values[1] = cypher_make_jsonb_int(minute);
                    values[2] = cypher_make_jsonb_int(second);
                    values[3] = cypher_make_jsonb_int((int) nano);
                    return make_jsonb_map(keys, values, 4);
                }
            }
            else
                return cypher_make_jsonb_null();
        }
        else
        {
            /* Map form: {hour, minute, second [, nanosecond/microsecond/
             * millisecond]} or {time: other [, ...]}.  localtime has no
             * timezone, but it does carry sub-second precision. */
            int64 nano = 0;
            char *tz = NULL;

            resolve_time_from_map_full(args[0], &hour, &minute, &second,
                                       &nano, &tz);
            if (tz != NULL) pfree(tz);

            if (nano > 0)
            {
                const char *keys[] = {"hour", "minute", "second",
                                      "nanosecond"};
                Datum values[4];
                values[0] = cypher_make_jsonb_int(hour);
                values[1] = cypher_make_jsonb_int(minute);
                values[2] = cypher_make_jsonb_int(second);
                values[3] = cypher_make_jsonb_int((int) nano);
                return make_jsonb_map(keys, values, 4);
            }
        }
    }

    {
        const char *keys[] = {"hour", "minute", "second"};
        Datum values[3];

        values[0] = cypher_make_jsonb_int(hour);
        values[1] = cypher_make_jsonb_int(minute);
        values[2] = cypher_make_jsonb_int(second);

        return make_jsonb_map(keys, values, 3);
    }
}

/*
 * time() - returns current zoned time or parses from string/map
 * Returns {hour, minute, second, timezone} with timezone offset string
 */
static Datum
func_time(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs >= 1 && arg_nulls[0])
        return cypher_make_jsonb_null();

    /* A map with only a timezone: the current instant in that zone.  The
     * caller's argument array is left as it is. */
    if (nargs == 1)
    {
        Datum       now_map = temporal_now_in_zone_map(args[0], NOW_TIME | NOW_ZONE);

        if (now_map != args[0])
        {
            Datum      *now_args = palloc(sizeof(Datum));

            now_args[0] = now_map;
            args = now_args;
        }
    }

    if (nargs == 0)
    {
        /* Return current zoned time via SPI */
        int ret;
        bool isnull;
        int32 hour, minute, second, tz_hour, tz_min;

        ret = SPI_execute(
            "SELECT EXTRACT(hour FROM CURRENT_TIME)::int, "
            "EXTRACT(minute FROM CURRENT_TIME)::int, "
            "FLOOR(EXTRACT(second FROM CURRENT_TIME))::int, "
            "EXTRACT(timezone_hour FROM CURRENT_TIME)::int, "
            "EXTRACT(timezone_minute FROM CURRENT_TIME)::int", true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return cypher_make_jsonb_null();

        hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 2, &isnull));
        second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 3, &isnull));
        tz_hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 4, &isnull));
        tz_min = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 5, &isnull));

        {
            const char *keys[] = {"hour", "minute", "second", "timezone"};
            Datum values[4];
            char tz_buf[16];

            snprintf(tz_buf, sizeof(tz_buf), "%+03d:%02d",
                     tz_hour, tz_min < 0 ? -tz_min : tz_min);

            values[0] = cypher_make_jsonb_int(hour);
            values[1] = cypher_make_jsonb_int(minute);
            values[2] = cypher_make_jsonb_int(second);
            values[3] = cypher_make_jsonb_string(tz_buf);

            return make_jsonb_map(keys, values, 4);
        }
    }

    /* Check if argument is a string (ISO time) */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                StringInfoData sql;
                int ret;
                bool isnull;
                int32 hour, minute, second, tz_hour, tz_min;
                int len = scalar.val.string.len < 100 ? scalar.val.string.len : 100;
                int64 nano = 0;
                char tbuf[128];
                char tnorm[128];
                char buf[128];
                const char *parse_src = scalar.val.string.val;
                int parse_len = scalar.val.string.len;

                /* Normalize compressed forms ('21+18:00', '2140Z',
                 * '214032.142+0100', etc.) by routing through the
                 * shared ISO-datetime normalizer with a synthesized
                 * 'T' prefix. */
                if (parse_len > 0 && parse_len < (int) sizeof(tbuf) - 2)
                {
                    int n;
                    tbuf[0] = 'T';
                    memcpy(tbuf + 1, parse_src, parse_len);
                    tbuf[parse_len + 1] = '\0';
                    if (cypher_normalize_iso_datetime(tbuf, parse_len + 1,
                                                      tnorm, sizeof(tnorm)) &&
                        tnorm[0] == 'T')
                    {
                        n = (int) strlen(tnorm + 1);
                        if (n > 0 && n < (int) sizeof(buf))
                        {
                            memcpy(buf, tnorm + 1, n);
                            buf[n] = '\0';
                            parse_src = buf;
                            parse_len = n;
                            len = n < 100 ? n : 100;
                        }
                    }
                }

                /* Cypher allows offsets up to ±18:00 but PG's timetz
                 * type caps at ±14:59.  When the normalized string has
                 * an out-of-range offset, parse it manually and skip
                 * the SPI call (Temporal2 [3]). */
                {
                    int off_hh = 0, off_mm = 0;
                    int off_sign = 0;
                    /* Find offset start (last '+' or '-' not in time
                     * position, or 'Z'). */
                    int oi;
                    for (oi = parse_len - 1; oi > 0; oi--)
                    {
                        char c = parse_src[oi];
                        if (c == '+' || c == '-')
                        {
                            /* Make sure this is the offset sign and not
                             * a date separator (there's no date here). */
                            off_sign = (c == '-') ? -1 : 1;
                            break;
                        }
                        if (c == 'Z' || c == 'z')
                        {
                            off_sign = 0;
                            oi = -1;
                            break;
                        }
                    }
                    if (off_sign != 0 && oi > 0)
                    {
                        /* Parse HH:MM or HHMM after sign.  When the
                         * offset is HHMM with no colon (e.g. '+0100')
                         * sscanf with '%d:%d' reads the whole HHMM as
                         * a 4-digit int — split it apart. */
                        const char *off_str = parse_src + oi + 1;
                        if (sscanf(off_str, "%d:%d", &off_hh, &off_mm) < 2)
                        {
                            int packed = 0;
                            if (sscanf(off_str, "%d", &packed) == 1)
                            {
                                if (packed >= 100)
                                {
                                    off_hh = packed / 100;
                                    off_mm = packed % 100;
                                }
                                else
                                {
                                    off_hh = packed;
                                    off_mm = 0;
                                }
                            }
                        }
                        else if (off_hh >= 100)
                        {
                            /* Got HHMM into off_hh.  Split. */
                            off_mm = off_hh % 100;
                            off_hh = off_hh / 100;
                        }
                        if (off_hh > 14 || off_hh < -14 ||
                            (off_hh == 14 && off_mm > 0))
                        {
                            /* PG would reject; parse manually. */
                            int t_hh = 0, t_mm = 0, t_ss = 0;
                            int parsed = sscanf(parse_src, "%d:%d:%d",
                                                &t_hh, &t_mm, &t_ss);
                            (void) parsed;
                            {
                                const char *keys[] = {"hour", "minute",
                                                       "second", "timezone"};
                                Datum values[4];
                                char tz_buf[16];
                                snprintf(tz_buf, sizeof(tz_buf),
                                         "%c%02d:%02d",
                                         off_sign < 0 ? '-' : '+',
                                         off_hh < 0 ? -off_hh : off_hh,
                                         off_mm);
                                values[0] = cypher_make_jsonb_int(t_hh);
                                values[1] = cypher_make_jsonb_int(t_mm);
                                values[2] = cypher_make_jsonb_int(t_ss);
                                values[3] = cypher_make_jsonb_string(tz_buf);
                                return make_jsonb_map(keys, values, 4);
                            }
                        }
                    }
                }

                initStringInfo(&sql);
                {
                    char *raw = pnstrdup(parse_src, len);
                    char *q = quote_literal_cstr(raw);

                    appendStringInfo(&sql,
                        "SELECT EXTRACT(hour FROM %s::timetz)::int, "
                        "EXTRACT(minute FROM %s::timetz)::int, "
                        "FLOOR(EXTRACT(second FROM %s::timetz))::int, "
                        "EXTRACT(timezone_hour FROM %s::timetz)::int, "
                        "EXTRACT(timezone_minute FROM %s::timetz)::int",
                        q, q, q, q, q);
                    pfree(q);
                    pfree(raw);
                }

                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT || SPI_processed == 0)
                    return cypher_make_jsonb_null();

                hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 2, &isnull));
                second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 3, &isnull));
                tz_hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 4, &isnull));
                tz_min = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 5, &isnull));

                /* Parse nanos directly from the (possibly normalized)
                 * string so full sub-microsecond precision is preserved
                 * (PG's timetz only carries microseconds). */
                {
                    int j;
                    for (j = 0; j < parse_len; j++)
                    {
                        if (parse_src[j] == '.')
                        {
                            int k;
                            int digits[9] = {0,0,0,0,0,0,0,0,0};
                            int n_digits = 0;
                            for (k = j + 1;
                                 k < parse_len && n_digits < 9 &&
                                 parse_src[k] >= '0' &&
                                 parse_src[k] <= '9';
                                 k++)
                                digits[n_digits++] = parse_src[k] - '0';
                            for (k = 0; k < 9; k++)
                                nano = nano * 10 + digits[k];
                            break;
                        }
                    }
                }

                {
                    const char *keys[5];
                    Datum values[5];
                    int n = 4;
                    char tz_buf[16];

                    snprintf(tz_buf, sizeof(tz_buf), "%+03d:%02d",
                             tz_hour, tz_min < 0 ? -tz_min : tz_min);

                    keys[0] = "hour";     values[0] = cypher_make_jsonb_int(hour);
                    keys[1] = "minute";   values[1] = cypher_make_jsonb_int(minute);
                    keys[2] = "second";   values[2] = cypher_make_jsonb_int(second);
                    keys[3] = "timezone"; values[3] = cypher_make_jsonb_string(tz_buf);
                    if (nano > 0)
                    {
                        keys[4]   = "nanosecond";
                        values[4] = cypher_make_jsonb_int((int) nano);
                        n = 5;
                    }
                    return make_jsonb_map(keys, values, n);
                }
            }
        }
    }

    /* Map argument: dispatch through resolve_time_from_map_full so
     * {time:other} with sub-field overrides + sub-second + timezone all
     * work uniformly.  Defaults to "+00:00" when no timezone supplied. */
    {
        int hour, minute, second;
        int64 nano = 0;
        char *tz = NULL;
        const char *keys[5];
        Datum values[5];
        int n = 4;

        resolve_time_from_map_full(args[0], &hour, &minute, &second,
                                   &nano, &tz);
        if (tz == NULL || tz[0] == '\0')
        {
            if (tz) pfree(tz);
            tz = pstrdup("+00:00");
        }

        /* If the source carries a named zone AND a date, compute the
         * numeric offset at that instant via PG's `timestamptz`
         * machinery and replace the named zone with the offset string.
         * Cypher TCK renders time() extracted from a zoned datetime
         * as a numeric offset for that exact moment.  (Temporal3 [3]) */
        if (tz[0] != '+' && tz[0] != '-' && tz[0] != 'Z')
        {
            /* Try to read year/month/day from the input map (works for
             * a datetime).  If not present at the top level, also look
             * inside `.time` or `.datetime` for {time: other} form.
             * Falls through if any field is missing. */
            Datum y_d = cypher_jsonb_get_field(args[0], "year");
            Datum mo_d = cypher_jsonb_get_field(args[0], "month");
            Datum d_d = cypher_jsonb_get_field(args[0], "day");
            if (DatumGetPointer(y_d) == NULL ||
                DatumGetPointer(mo_d) == NULL ||
                DatumGetPointer(d_d) == NULL)
            {
                Datum inner = cypher_jsonb_get_field(args[0], "time");
                if (DatumGetPointer(inner) == NULL)
                    inner = cypher_jsonb_get_field(args[0], "datetime");
                if (DatumGetPointer(inner) != NULL)
                {
                    y_d = cypher_jsonb_get_field(inner, "year");
                    mo_d = cypher_jsonb_get_field(inner, "month");
                    d_d = cypher_jsonb_get_field(inner, "day");
                }
            }
            if (DatumGetPointer(y_d) != NULL &&
                DatumGetPointer(mo_d) != NULL &&
                DatumGetPointer(d_d) != NULL)
            {
                int yr = (int) cypher_jsonb_to_float8(y_d);
                int mo = (int) cypher_jsonb_to_float8(mo_d);
                int dy = (int) cypher_jsonb_to_float8(d_d);
                StringInfoData sql;
                int ret;
                bool isnull;

                initStringInfo(&sql);
                /* Compute the zone's UTC offset at this instant via
                 * epoch arithmetic: a naive timestamp in UTC vs the
                 * same wall-clock interpreted in the zone differ by
                 * the zone's offset.  Positive offset → zone is east
                 * of UTC. */
                {
                    char *tz_quoted = quote_literal_cstr(tz);
                    appendStringInfo(&sql,
                        "SELECT (EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp)) - "
                        "EXTRACT(epoch FROM "
                        "('%04d-%02d-%02dT%02d:%02d:%02d'::timestamp "
                        "AT TIME ZONE %s)))::int",
                        yr, mo, dy, hour, minute, second,
                        yr, mo, dy, hour, minute, second, tz_quoted);
                    pfree(tz_quoted);
                }
                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret == SPI_OK_SELECT && SPI_processed > 0)
                {
                    int32 off_sec = DatumGetInt32(SPI_getbinval(
                        SPI_tuptable->vals[0],
                        SPI_tuptable->tupdesc, 1, &isnull));
                    if (!isnull)
                    {
                        int32 abs_off = off_sec < 0 ? -off_sec : off_sec;
                        int32 hh = abs_off / 3600;
                        int32 mm = (abs_off % 3600) / 60;
                        int32 ss = abs_off % 60;
                        char tz_buf[16];
                        if (ss != 0)
                            snprintf(tz_buf, sizeof(tz_buf),
                                     "%c%02d:%02d:%02d",
                                     off_sec < 0 ? '-' : '+',
                                     hh, mm, ss);
                        else
                            snprintf(tz_buf, sizeof(tz_buf),
                                     "%c%02d:%02d",
                                     off_sec < 0 ? '-' : '+',
                                     hh, mm);
                        pfree(tz);
                        tz = pstrdup(tz_buf);
                    }
                }
            }
        }

        keys[0] = "hour";     values[0] = cypher_make_jsonb_int(hour);
        keys[1] = "minute";   values[1] = cypher_make_jsonb_int(minute);
        keys[2] = "second";   values[2] = cypher_make_jsonb_int(second);
        keys[3] = "timezone"; values[3] = cypher_make_jsonb_string(tz);
        if (nano > 0)
        {
            keys[4]   = "nanosecond";
            values[4] = cypher_make_jsonb_int((int) nano);
            n = 5;
        }
        pfree(tz);
        return make_jsonb_map(keys, values, n);
    }
}

/* See declaration above for normalizer contract. */
static bool
cypher_normalize_iso_datetime(const char *src, int src_len,
                              char *out_buf, int out_cap)
{
    /* Find optional 'T' separator splitting date and time. */
    int t_pos = -1;
    int i;
    char date_part[32];
    char time_part[64];
    int date_len, time_len;
    char date_norm[16];
    char time_norm[40];

    if (src_len <= 0 || src_len >= 200)
        return false;

    for (i = 0; i < src_len; i++)
    {
        if (src[i] == 'T' || src[i] == 't')
        {
            t_pos = i;
            break;
        }
    }

    if (t_pos < 0)
    {
        date_len = src_len;
        time_len = 0;
    }
    else
    {
        date_len = t_pos;
        time_len = src_len - t_pos - 1;
        if (time_len < 0) time_len = 0;
    }

    if (date_len < 0 || date_len >= (int) sizeof(date_part))
        return false;
    memcpy(date_part, src, date_len);
    date_part[date_len] = '\0';

    if (time_len > 0)
    {
        if (time_len >= (int) sizeof(time_part))
            return false;
        memcpy(time_part, src + t_pos + 1, time_len);
        time_part[time_len] = '\0';
    }
    else
    {
        time_part[0] = '\0';
    }

    /* Normalize date_part to YYYY-MM-DD.  Empty date (T-prefix-only
     * input like "T21") leaves date_norm empty. */
    if (date_len == 0)
    {
        date_norm[0] = '\0';
    }
    else
    {
        int dy = 0, dm = 1, dd = 1;
        bool ok = false;
        int dlen = (int) strlen(date_part);

        /* "YYYY" — year only */
        if (dlen == 4 &&
            isdigit((unsigned char) date_part[0]) &&
            isdigit((unsigned char) date_part[1]) &&
            isdigit((unsigned char) date_part[2]) &&
            isdigit((unsigned char) date_part[3]))
        {
            dy = atoi(date_part);
            ok = true;
        }
        /* "YYYYDDD" — ordinal day */
        else if (dlen == 7 && date_part[0] != '-' &&
                 date_part[4] != '-')
        {
            char yb[5], db[4];
            int doy;
            int j;
            for (j = 0; j < 7; j++)
                if (!isdigit((unsigned char) date_part[j]))
                    break;
            if (j == 7)
            {
                memcpy(yb, date_part, 4); yb[4] = '\0';
                memcpy(db, date_part + 4, 3); db[3] = '\0';
                dy = atoi(yb);
                doy = atoi(db);
                /* Translate ordinal day via PG. */
                {
                    StringInfoData s;
                    int ret;
                    bool isnull;
                    initStringInfo(&s);
                    appendStringInfo(&s,
                        "SELECT EXTRACT(month FROM (date '%04d-01-01' "
                        "+ make_interval(days => %d)))::int, "
                        "EXTRACT(day FROM (date '%04d-01-01' "
                        "+ make_interval(days => %d)))::int",
                        dy, doy - 1, dy, doy - 1);
                    ret = SPI_execute(s.data, true, 1);
                    pfree(s.data);
                    if (ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        dm = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                        dd = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 2, &isnull));
                        ok = true;
                    }
                }
            }
        }
        /* "YYYY-Www-d" or "YYYY-Www" — ISO week date.  Checked
         * before the YYYYMMDD branch because date_part="2015-W30" is
         * 8 chars long but contains non-digits. */
        else if (dlen >= 8 && date_part[4] == '-' &&
                 (date_part[5] == 'W' || date_part[5] == 'w'))
        {
            int yi = 0, wi = 0, di = 1;
            int rest_len = dlen - 6;  /* after "YYYY-W" */
            const char *rest = date_part + 6;
            char yb[5];
            memcpy(yb, date_part, 4); yb[4] = '\0';
            yi = atoi(yb);
            if (rest_len == 2 || (rest_len == 4 && rest[2] == '-'))
            {
                char wb[3], db2[2];
                memcpy(wb, rest, 2); wb[2] = '\0';
                wi = atoi(wb);
                if (rest_len == 4)
                {
                    db2[0] = rest[3]; db2[1] = '\0';
                    di = atoi(db2);
                }
                /* Use PG to_date with IYYY-IW-ID format. */
                {
                    StringInfoData s;
                    int ret;
                    bool isnull;
                    initStringInfo(&s);
                    appendStringInfo(&s,
                        "SELECT EXTRACT(year FROM "
                        "to_date('%04d-%02d-%d', 'IYYY-IW-ID'))::int, "
                        "EXTRACT(month FROM "
                        "to_date('%04d-%02d-%d', 'IYYY-IW-ID'))::int, "
                        "EXTRACT(day FROM "
                        "to_date('%04d-%02d-%d', 'IYYY-IW-ID'))::int",
                        yi, wi, di, yi, wi, di, yi, wi, di);
                    ret = SPI_execute(s.data, true, 1);
                    pfree(s.data);
                    if (ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        dy = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                        dm = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 2, &isnull));
                        dd = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 3, &isnull));
                        ok = true;
                    }
                }
            }
        }
        /* "YYYYMMDD" — basic 8-digit form (all digits, no separators) */
        else if (dlen == 8)
        {
            char yb[5], mb[3], db[3];
            int j;
            for (j = 0; j < 8; j++)
                if (!isdigit((unsigned char) date_part[j]))
                    break;
            if (j == 8)
            {
                memcpy(yb, date_part, 4); yb[4] = '\0';
                memcpy(mb, date_part + 4, 2); mb[2] = '\0';
                memcpy(db, date_part + 6, 2); db[2] = '\0';
                dy = atoi(yb); dm = atoi(mb); dd = atoi(db);
                ok = true;
            }
        }

        if (!ok)
        {
            /* Pass-through: hyphenated/standard format PG already
             * accepts.  Bail to caller (return false → caller uses the
             * raw input string) when the date_part wouldn't fit in
             * date_norm: extreme-year strings like
             * "+999999999-12-31" are 16+ chars and would be truncated
             * here, silently corrupting the day/time portion when the
             * upstream parser tries to re-read the buf. */
            if (dlen >= (int) sizeof(date_norm))
                return false;
            memcpy(date_norm, date_part, dlen);
            date_norm[dlen] = '\0';
        }
        else
        {
            snprintf(date_norm, sizeof(date_norm),
                     "%04d-%02d-%02d", dy, dm, dd);
        }
    }

    /* Normalize time_part: insert ":" between HH/MM/SS if compressed. */
    if (time_part[0] == '\0')
    {
        time_norm[0] = '\0';
    }
    else
    {
        /* Find the end of HH(MM(SS(.fff)?)?)? prefix and the
         * timezone tail (if any).  Compressed forms have no ':' before
         * the tz.  Normalize by inserting colons in the time prefix.
         *
         * The time prefix is the leading digit run (with optional
         * fractional seconds); the tz is anything after it.  The
         * code always re-processes — even for inputs that already
         * contain ':'
         * in the timezone (e.g. "21+18:00"), so a bare HH still gets
         * expanded to HH:00. */
        const char *p = time_part;
        char hb[3] = {0}, mb[3] = {0}, sb[3] = {0}, frac[32] = {0}, tz[64] = {0};
        int hh = 0, mm = 0, ss = 0;
        bool have_hh = false, have_mm = false, have_ss = false;
        const char *tail;

        /* Compressed: HH[MM[SS[.fff]]][tz]
         * Colon-separated: HH[:MM[:SS[.fff]]][tz]
         * Read 1-2 digits for HH, then optionally a ':' separator,
         * then 2 digits for MM, then optional ':' + SS, etc. */
        tail = p;
        if (isdigit((unsigned char) p[0]) && isdigit((unsigned char) p[1]))
        {
            hb[0] = p[0]; hb[1] = p[1]; hb[2] = '\0';
            hh = atoi(hb); have_hh = true;
            p += 2; tail = p;
            if (*p == ':') p++;
            if (isdigit((unsigned char) p[0]) &&
                isdigit((unsigned char) p[1]))
            {
                mb[0] = p[0]; mb[1] = p[1]; mb[2] = '\0';
                mm = atoi(mb); have_mm = true;
                p += 2; tail = p;
                if (*p == ':') p++;
                if (isdigit((unsigned char) p[0]) &&
                    isdigit((unsigned char) p[1]))
                {
                    sb[0] = p[0]; sb[1] = p[1]; sb[2] = '\0';
                    ss = atoi(sb); have_ss = true;
                    p += 2; tail = p;
                }
            }
            if (*p == '.')
            {
                int k = 0;
                frac[k++] = '.';
                p++;
                while (*p && isdigit((unsigned char) *p) &&
                       k < (int)sizeof(frac) - 1)
                    frac[k++] = *p++;
                frac[k] = '\0';
                tail = p;
            }
            /* Tail is timezone: '+...', '-...', 'Z', or named */
            {
                int tail_len = (int) strlen(tail);
                if (tail_len > 0 && tail_len < (int)sizeof(tz))
                {
                    memcpy(tz, tail, tail_len);
                    tz[tail_len] = '\0';
                }
            }
            if (have_ss)
                snprintf(time_norm, sizeof(time_norm),
                         "%02d:%02d:%02d%s%s", hh, mm, ss, frac, tz);
            else if (have_mm)
                snprintf(time_norm, sizeof(time_norm),
                         "%02d:%02d%s%s", hh, mm, frac, tz);
            else if (have_hh)
                snprintf(time_norm, sizeof(time_norm),
                         "%02d:00%s%s", hh, frac, tz);
            else
                return false;
        }
        else
            return false;
    }

    /* Compose. */
    if (date_norm[0] == '\0' && time_norm[0] != '\0')
        snprintf(out_buf, out_cap, "T%s", time_norm);
    else if (time_norm[0] == '\0')
        snprintf(out_buf, out_cap, "%s", date_norm);
    else
        snprintf(out_buf, out_cap, "%sT%s", date_norm, time_norm);

    return true;
}

/*
 * localdatetime() - returns current local datetime or parses from string/map
 * Returns {year, month, day, hour, minute, second} without timezone
 */
static Datum
func_localdatetime(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs >= 1 && arg_nulls[0])
        return cypher_make_jsonb_null();

    /* A map with only a timezone: the current instant in that zone.  The
     * caller's argument array is left as it is. */
    if (nargs == 1)
    {
        Datum       now_map = temporal_now_in_zone_map(args[0], NOW_DATE | NOW_TIME);

        if (now_map != args[0])
        {
            Datum      *now_args = palloc(sizeof(Datum));

            now_args[0] = now_map;
            args = now_args;
        }
    }

    if (nargs == 0)
    {
        int ret;
        bool isnull;
        int32 year, month, day, hour, minute, second;

        ret = SPI_execute(
            "SELECT EXTRACT(year FROM LOCALTIMESTAMP)::int, "
            "EXTRACT(month FROM LOCALTIMESTAMP)::int, "
            "EXTRACT(day FROM LOCALTIMESTAMP)::int, "
            "EXTRACT(hour FROM LOCALTIMESTAMP)::int, "
            "EXTRACT(minute FROM LOCALTIMESTAMP)::int, "
            "FLOOR(EXTRACT(second FROM LOCALTIMESTAMP))::int", true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return cypher_make_jsonb_null();

        year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 2, &isnull));
        day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 3, &isnull));
        hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 4, &isnull));
        minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 5, &isnull));
        second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 6, &isnull));

        return make_temporal_datetime(year, month, day, hour, minute, second);
    }

    /* Check if argument is a string (ISO datetime) */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                StringInfoData sql;
                int ret;
                bool isnull;
                int32 year, month, day, hour, minute, second;
                int len = scalar.val.string.len < 200 ? scalar.val.string.len : 200;
                char buf[256];
                char norm[128];

                if (len > 255) len = 255;
                memcpy(buf, scalar.val.string.val, len);
                buf[len] = '\0';

                /* Normalize compressed ISO forms (e.g. 2015T214032,
                 * 2015-W30T2140, 2015202T21) into canonical
                 * YYYY-MM-DDTHH:MM:SS that PG's timestamp parser
                 * accepts.  Falls through to the raw string if the
                 * form is already canonical. */
                if (cypher_normalize_iso_datetime(scalar.val.string.val,
                                                  scalar.val.string.len,
                                                  norm, sizeof(norm)))
                {
                    int nlen = (int) strlen(norm);
                    if (nlen < (int) sizeof(buf))
                    {
                        memcpy(buf, norm, nlen);
                        buf[nlen] = '\0';
                    }
                }

                /* Manual parse for extreme years that PG's timestamp
                 * type can't represent (Temporal10 [10] uses
                 * ±999999999).  Format:
                 * [+-]YYYYYY..-MM-DD[THH:MM:SS] */
                {
                    int y_neg = 0;
                    int y_start = 0;
                    int p = 0;
                    int p_end = (int) strlen(buf);
                    int y_end;
                    if (p < p_end && (buf[p] == '+' || buf[p] == '-'))
                    {
                        if (buf[p] == '-') y_neg = 1;
                        p++;
                    }
                    y_start = p;
                    while (p < p_end && buf[p] >= '0' && buf[p] <= '9')
                        p++;
                    y_end = p;
                    if (y_end - y_start > 4 && p < p_end && buf[p] == '-')
                    {
                        int64 y_val = 0;
                        int i;
                        int parse_m = 1, parse_d = 1;
                        int parse_h = 0, parse_mi = 0, parse_s = 0;
                        for (i = y_start; i < y_end; i++)
                            y_val = y_val * 10 + (buf[i] - '0');
                        if (y_neg) y_val = -y_val;
                        if (p < p_end && buf[p] == '-') p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_m = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                            p += 2;
                        }
                        if (p < p_end && buf[p] == '-') p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_d = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                            p += 2;
                        }
                        if (p < p_end && (buf[p] == 'T' || buf[p] == 't')) p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_h = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                            p += 2;
                        }
                        if (p < p_end && buf[p] == ':') p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_mi = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                            p += 2;
                        }
                        if (p < p_end && buf[p] == ':') p++;
                        if (p + 1 < p_end &&
                            buf[p] >= '0' && buf[p] <= '9' &&
                            buf[p+1] >= '0' && buf[p+1] <= '9')
                        {
                            parse_s = (buf[p] - '0') * 10 + (buf[p+1] - '0');
                        }
                        return make_temporal_datetime(
                            (int) y_val, parse_m, parse_d,
                            parse_h, parse_mi, parse_s);
                    }
                }

                initStringInfo(&sql);
                /* Use timestamp (not timestamptz) — no timezone conversion */
                {
                    char *q = quote_literal_cstr(buf);

                    appendStringInfo(&sql,
                        "SELECT EXTRACT(year FROM %s::timestamp)::int, "
                        "EXTRACT(month FROM %s::timestamp)::int, "
                        "EXTRACT(day FROM %s::timestamp)::int, "
                        "EXTRACT(hour FROM %s::timestamp)::int, "
                        "EXTRACT(minute FROM %s::timestamp)::int, "
                        /* FLOOR avoids EXTRACT(second)::int rounding 14.6
                         * up to 15 — the integer second is needed
                         * separately from the sub-second nano fraction. */
                        "FLOOR(EXTRACT(second FROM %s::timestamp))::int",
                        q, q, q, q, q, q);
                    pfree(q);
                }

                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT || SPI_processed == 0)
                    return cypher_make_jsonb_null();

                year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                month = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 2, &isnull));
                day = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 3, &isnull));
                hour = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 4, &isnull));
                minute = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 5, &isnull));
                second = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 6, &isnull));
                {
                    /* Parse nanos directly from the input string to
                     * preserve sub-microsecond precision (PG's
                     * timestamp type only carries microseconds). */
                    int64 nano = 0;
                    {
                        const char *src = scalar.val.string.val;
                        int slen = scalar.val.string.len;
                        int j;
                        for (j = 0; j < slen; j++)
                        {
                            if (src[j] == '.')
                            {
                                int k;
                                int digits[9] = {0,0,0,0,0,0,0,0,0};
                                int n_digits = 0;
                                for (k = j + 1;
                                     k < slen && n_digits < 9 &&
                                     src[k] >= '0' && src[k] <= '9';
                                     k++)
                                    digits[n_digits++] = src[k] - '0';
                                for (k = 0; k < 9; k++)
                                    nano = nano * 10 + digits[k];
                                break;
                            }
                        }
                    }
                    return make_temporal_datetime_full(
                              year, month, day, hour, minute, second,
                              nano, NULL);
                }
            }
        }
    }

    /* Map argument: dispatch through the shared resolvers, capturing
     * sub-second precision.  Localdatetime has no timezone, so any tz
     * resolved off the source map is discarded. */
    {
        int year, month, day, hour, minute, second;
        int64 nano = 0;
        char *tz = NULL;

        resolve_date_from_map(args[0], &year, &month, &day);
        resolve_time_from_map_full(args[0], &hour, &minute, &second,
                                   &nano, &tz);
        if (tz != NULL) pfree(tz);
        return make_temporal_datetime_full(year, month, day,
                                           hour, minute, second,
                                           nano, NULL);
    }
}

/*
 * duration({years: N, months: N, days: N, hours: N, minutes: N, seconds: N})
 * Returns a map representing a duration.
 */
static Datum
func_duration(Datum *args, bool *arg_nulls, int nargs)
{
    const char *keys[] = {"years", "months", "days",
                          "hours", "minutes", "seconds"};
    Datum values[6];

    check_stack_depth();

    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();

    /* Check for string input like 'P1Y2M3D' */
    {
        Jsonb *jb = DatumGetJsonbP(args[0]);
        if (JsonContainerIsScalar(&jb->root))
        {
            JsonbValue scalar;
            JsonbExtractScalar(&jb->root, &scalar);
            if (scalar.type == jbvString)
            {
                /* Fractional Y/M/W/D components need Cypher's 365.2425/12
                 * days-per-month redistribution which PG's interval parser
                 * doesn't do.  When one appears, parse manually into a
                 * map and recurse so the map-path's frac-distribution
                 * code
                 * applies (Temporal2 [7] P0.75M = P22DT19H51M49.5S). */
                const char *str = scalar.val.string.val;
                int slen = scalar.val.string.len;
                int dot_pos;
                bool frac_date_unit = false;
                for (dot_pos = 0; dot_pos < slen; dot_pos++)
                {
                    if (str[dot_pos] != '.') continue;
                    /* Walk past digit run to find the unit letter. */
                    int k;
                    for (k = dot_pos + 1;
                         k < slen && str[k] >= '0' && str[k] <= '9'; k++) ;
                    if (k >= slen) break;
                    char u = str[k];
                    if (u == 'Y' || u == 'M' || u == 'W' || u == 'D' ||
                        u == 'y' || u == 'm' || u == 'w' || u == 'd')
                    {
                        /* But 'M' inside the time portion (after 'T') is
                         * minutes — that's not a date unit and PG handles
                         * fractional minutes fine.  Look back for 'T'. */
                        int t;
                        bool after_T = false;
                        for (t = dot_pos - 1; t >= 0; t--)
                            if (str[t] == 'T' || str[t] == 't')
                            { after_T = true; break; }
                        if (!after_T)
                        {
                            frac_date_unit = true;
                            break;
                        }
                    }
                }
                if (frac_date_unit)
                {
                    /* Parse Y/M/W/D/h/m/s components into doubles and
                     * dispatch through the map-path by constructing a
                     * literal map and recursing. */
                    StringInfoData mp;
                    Datum new_args[1];
                    bool new_nulls[1] = {false};
                    Datum result;
                    int p = 0;
                    bool in_time = false;
                    int sign = 1;
                    /* skip leading P / -P */
                    if (p < slen && str[p] == '-') { sign = -1; p++; }
                    if (p < slen && (str[p] == 'P' || str[p] == 'p'))
                        p++;
                    initStringInfo(&mp);
                    appendStringInfoChar(&mp, '{');
                    bool first = true;
                    while (p < slen)
                    {
                        if (str[p] == 'T' || str[p] == 't')
                        { in_time = true; p++; continue; }
                        /* Read signed decimal. */
                        int num_start = p;
                        if (p < slen && (str[p] == '+' || str[p] == '-'))
                            p++;
                        while (p < slen &&
                               ((str[p] >= '0' && str[p] <= '9') ||
                                str[p] == '.'))
                            p++;
                        if (p == num_start) { p++; continue; }
                        if (p >= slen) break;
                        char unit = str[p++];
                        char *num_buf = pnstrdup(str + num_start,
                                                 p - 1 - num_start);
                        const char *key = NULL;
                        switch (unit) {
                        case 'Y': case 'y': key = "years"; break;
                        case 'M': case 'm':
                            key = in_time ? "minutes" : "months"; break;
                        case 'W': case 'w': key = "weeks"; break;
                        case 'D': case 'd': key = "days"; break;
                        case 'H': case 'h': key = "hours"; break;
                        case 'S': case 's': key = "seconds"; break;
                        }
                        if (key)
                        {
                            if (!first) appendStringInfoChar(&mp, ',');
                            appendStringInfo(&mp,
                                "\"%s\": %s%s", key,
                                sign < 0 ? "-" : "", num_buf);
                            first = false;
                        }
                        pfree(num_buf);
                    }
                    appendStringInfoChar(&mp, '}');
                    new_args[0] = DirectFunctionCall1(jsonb_in,
                                       CStringGetDatum(mp.data));
                    pfree(mp.data);
                    result = func_duration(new_args, new_nulls, 1);
                    return result;
                }

                /* Parse ISO 8601 duration via SPI */
                StringInfoData sql;
                int ret;
                bool isnull;
                int32 years, months, days, hours, minutes, seconds;
                int64 nano = 0;
                int len = scalar.val.string.len < 200 ? scalar.val.string.len : 200;

                initStringInfo(&sql);
                {
                    char *raw = pnstrdup(scalar.val.string.val, len);
                    char *q = quote_literal_cstr(raw);

                    appendStringInfo(&sql,
                        "SELECT EXTRACT(year FROM %s::interval)::int, "
                        "EXTRACT(month FROM %s::interval)::int, "
                        "EXTRACT(day FROM %s::interval)::int, "
                        "EXTRACT(hour FROM %s::interval)::int, "
                        "EXTRACT(minute FROM %s::interval)::int, "
                        "FLOOR(EXTRACT(second FROM %s::interval))::int, "
                        "(EXTRACT(second FROM %s::interval) - "
                        "FLOOR(EXTRACT(second FROM %s::interval)))::numeric",
                        q, q, q, q, q, q, q, q);
                    pfree(q);
                    pfree(raw);
                }

                ret = SPI_execute(sql.data, true, 1);
                pfree(sql.data);
                if (ret != SPI_OK_SELECT || SPI_processed == 0)
                    return cypher_make_jsonb_null();

                years = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
                months = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 2, &isnull));
                days = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 3, &isnull));
                hours = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 4, &isnull));
                minutes = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 5, &isnull));
                seconds = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 6, &isnull));

                /* PG-derived fractional second as fallback for
                 * non-canonical forms like "P2012-02-02T14:37:21.545"
                 * where the `.` digit run isn't followed by 'S' but
                 * PG's interval parser still resolves the fractional
                 * second.  Read into nano and let the manual walk
                 * below override if the canonical PT...S form has it. */
                {
                    Datum frac_d = SPI_getbinval(SPI_tuptable->vals[0],
                                                  SPI_tuptable->tupdesc,
                                                  7, &isnull);
                    if (!isnull)
                    {
                        double frac = DatumGetFloat8(DirectFunctionCall1(
                            numeric_float8, frac_d));
                        if (frac < 0) frac = -frac;
                        nano = cypher_float8_to_int64(frac * 1e9 + 0.5);
                        if (seconds < 0)
                            nano = -nano;
                    }
                }

                /* Parse fractional-seconds digits directly from the
                 * duration string so sub-microsecond precision is
                 * preserved.  Walk back from the 'S' or end to find
                 * the seconds field with sign, then split into
                 * seconds + nano so that:
                 *   "PT1.999S"  -> seconds= 1, nano= 999_000_000
                 *   "PT-1.999S" -> seconds=-1, nano=-999_000_000
                 *   "PT-2.001S" -> seconds=-2, nano=-  1_000_000
                 *
                 * That matches the canonical Cypher form where the
                 * sub-second component carries the same sign as the
                 * total. */
                {
                    const char *src = scalar.val.string.val;
                    int slen = scalar.val.string.len;
                    int j;
                    for (j = 0; j < slen; j++)
                    {
                        if (src[j] == '.')
                        {
                            int k;
                            int digits[9] = {0,0,0,0,0,0,0,0,0};
                            int n_digits = 0;
                            int unit_pos;
                            char unit;

                            /* Only treat this `.` as seconds-fraction
                             * when the digit run is followed by 'S'.
                             * Otherwise the `.` belongs to a fractional
                             * year/month/week/day/hour/minute and PG's
                             * interval parser already redistributed it
                             * across the canonical fields. */
                            for (k = j + 1;
                                 k < slen && n_digits < 9 &&
                                 src[k] >= '0' && src[k] <= '9';
                                 k++)
                                digits[n_digits++] = src[k] - '0';
                            unit_pos = k;
                            /* Skip remaining (non-truncated) digits */
                            while (unit_pos < slen &&
                                   src[unit_pos] >= '0' &&
                                   src[unit_pos] <= '9')
                                unit_pos++;
                            unit = unit_pos < slen ? src[unit_pos] : '\0';
                            if (unit != 'S' && unit != 's')
                                break;  /* not a seconds-fraction */

                            nano = 0;  /* override any PG-derived fallback */
                            for (k = 0; k < 9; k++)
                                nano = nano * 10 + digits[k];

                            /* The seconds value PG reported is the
                             * floor, so for negative -1.999 it yielded
                             * -2.  Recover the canonical (-1, -999*)
                             * split: if the fractional digits are
                             * non-zero AND the floor disagrees in
                             * sign with the source's sign, reroll. */
                            {
                                /* Look for a leading '-' on the
                                 * seconds field (right before the
                                 * digit run that ends at j). */
                                int s_end = j;
                                int s_start = s_end;
                                bool neg = false;
                                while (s_start > 0 &&
                                       (src[s_start - 1] >= '0' &&
                                        src[s_start - 1] <= '9'))
                                    s_start--;
                                if (s_start > 0 && src[s_start - 1] == '-')
                                    neg = true;
                                if (neg && nano > 0)
                                {
                                    /* PG floored: seconds=-2 for
                                     * source "-1.999".  Add 1 back
                                     * and negate nano. */
                                    seconds += 1;
                                    nano = -nano;
                                }
                            }
                            break;
                        }
                    }
                }

                values[0] = cypher_make_jsonb_int(years);
                values[1] = cypher_make_jsonb_int(months);
                values[2] = cypher_make_jsonb_int(days);
                values[3] = cypher_make_jsonb_int(hours);
                values[4] = cypher_make_jsonb_int(minutes);
                values[5] = cypher_make_jsonb_int(seconds);

                if (nano != 0)
                {
                    const char *full_keys[7];
                    Datum full_values[7];
                    int i;
                    for (i = 0; i < 6; i++)
                    {
                        full_keys[i] = keys[i];
                        full_values[i] = values[i];
                    }
                    full_keys[6] = "nanosecondsOfSecond";
                    full_values[6] = cypher_make_jsonb_int((int) nano);
                    return make_jsonb_map(full_keys, full_values, 7);
                }
                return make_jsonb_map(keys, values, 6);
            }
        }
    }

    /* Map argument.  Read components as floats so fractional values
     * (months: 0.75, weeks: 2.5, days: 1.5) decompose into smaller
     * units, and propagate seconds/minutes overflow into the next
     * unit.  Sub-second components (nanoseconds / microseconds /
     * milliseconds) sum into nanosecondsOfSecond. */
    {
        const char *full_keys[8];
        Datum full_values[8];
        int n_full = 6;

        /* Helper: read a numeric field as double, returning a
         * provided default if missing/null.  Inline: */
        Datum f_years   = cypher_jsonb_get_field(args[0], "years");
        Datum f_months  = cypher_jsonb_get_field(args[0], "months");
        Datum f_weeks   = cypher_jsonb_get_field(args[0], "weeks");
        Datum f_days    = cypher_jsonb_get_field(args[0], "days");
        Datum f_hours   = cypher_jsonb_get_field(args[0], "hours");
        Datum f_minutes = cypher_jsonb_get_field(args[0], "minutes");
        Datum f_seconds = cypher_jsonb_get_field(args[0], "seconds");
        Datum f_ms      = cypher_jsonb_get_field(args[0], "milliseconds");
        Datum f_us      = cypher_jsonb_get_field(args[0], "microseconds");
        Datum f_ns      = cypher_jsonb_get_field(args[0], "nanoseconds");

        double years_f   = (DatumGetPointer(f_years)   != NULL &&
                            !cypher_jsonb_is_null_value(f_years))
                           ? cypher_jsonb_to_float8(f_years)   : 0.0;
        double months_f  = (DatumGetPointer(f_months)  != NULL &&
                            !cypher_jsonb_is_null_value(f_months))
                           ? cypher_jsonb_to_float8(f_months)  : 0.0;
        double weeks_f   = (DatumGetPointer(f_weeks)   != NULL &&
                            !cypher_jsonb_is_null_value(f_weeks))
                           ? cypher_jsonb_to_float8(f_weeks)   : 0.0;
        double days_f    = (DatumGetPointer(f_days)    != NULL &&
                            !cypher_jsonb_is_null_value(f_days))
                           ? cypher_jsonb_to_float8(f_days)    : 0.0;
        double hours_f   = (DatumGetPointer(f_hours)   != NULL &&
                            !cypher_jsonb_is_null_value(f_hours))
                           ? cypher_jsonb_to_float8(f_hours)   : 0.0;
        double minutes_f = (DatumGetPointer(f_minutes) != NULL &&
                            !cypher_jsonb_is_null_value(f_minutes))
                           ? cypher_jsonb_to_float8(f_minutes) : 0.0;
        double seconds_f = (DatumGetPointer(f_seconds) != NULL &&
                            !cypher_jsonb_is_null_value(f_seconds))
                           ? cypher_jsonb_to_float8(f_seconds) : 0.0;
        int64 ms_v       = (DatumGetPointer(f_ms) != NULL &&
                            !cypher_jsonb_is_null_value(f_ms))
                           ? cypher_jsonb_to_int64(f_ms) : 0;
        int64 us_v       = (DatumGetPointer(f_us) != NULL &&
                            !cypher_jsonb_is_null_value(f_us))
                           ? cypher_jsonb_to_int64(f_us) : 0;
        int64 ns_v       = (DatumGetPointer(f_ns) != NULL &&
                            !cypher_jsonb_is_null_value(f_ns))
                           ? cypher_jsonb_to_int64(f_ns) : 0;

        int years_i   = (int) years_f;
        double year_frac = years_f - years_i;
        /* Fractional years expand into months (12 months/year) — a
         * year is exactly 12 months in Cypher's calendar bucket. */
        double total_months_f = months_f + year_frac * 12.0;
        int months_i  = (int) total_months_f;
        double month_frac = total_months_f - months_i;
        /* Fractional months expand into days using
         * 365.2425 / 12 ≈ 30.43687 days / month (Gregorian calendar
         * average year, matching openCypher TCK fixtures:
         * {months: 0.75} -> 22d 19h 51m 49.5s). */
        double extra_days_from_months = month_frac * (365.2425 / 12.0);
        double total_days_f = days_f + weeks_f * 7.0 + extra_days_from_months;
        int days_i = (int) total_days_f;
        double day_frac = total_days_f - days_i;

        /* Carry the day-fraction into hours, the hour-fraction into
         * minutes, etc. */
        double total_hours_f = hours_f + day_frac * 24.0;
        int hours_i = (int) total_hours_f;
        double hour_frac = total_hours_f - hours_i;

        double total_minutes_f = minutes_f + hour_frac * 60.0;
        int minutes_i = (int) total_minutes_f;
        double minute_frac = total_minutes_f - minutes_i;

        double total_seconds_f = seconds_f + minute_frac * 60.0;
        int seconds_i = (int) total_seconds_f;
        double second_frac = total_seconds_f - seconds_i;

        int64 nano = ms_v * 1000000 + us_v * 1000 + ns_v +
                     cypher_float8_to_int64(second_frac * 1000000000.0 + 0.5);

        /* Sign-aware normalization within the time-portion: collapse
         * h/m/s/nano into one signed total, then re-split with all
         * components carrying the same sign.  Days are a separate
         * calendar bucket. */
        {
            int64 total_ns =
                (int64) hours_i   * 3600LL * 1000000000LL +
                (int64) minutes_i * 60LL   * 1000000000LL +
                (int64) seconds_i * 1000000000LL +
                nano;
            int sign;
            int64 abs_ns;
            if (total_ns < 0) { sign = -1; abs_ns = -total_ns; }
            else              { sign = 1;  abs_ns = total_ns;  }
            nano       = (abs_ns % 1000000000LL) * sign;
            abs_ns    /= 1000000000LL;
            seconds_i  = (int) (abs_ns % 60LL) * sign;
            abs_ns    /= 60LL;
            minutes_i  = (int) (abs_ns % 60LL) * sign;
            abs_ns    /= 60LL;
            hours_i    = (int) abs_ns * sign;
        }

        full_keys[0] = "years";   full_values[0] = cypher_make_jsonb_int(years_i);
        full_keys[1] = "months";  full_values[1] = cypher_make_jsonb_int(months_i);
        full_keys[2] = "days";    full_values[2] = cypher_make_jsonb_int(days_i);
        full_keys[3] = "hours";   full_values[3] = cypher_make_jsonb_int(hours_i);
        full_keys[4] = "minutes"; full_values[4] = cypher_make_jsonb_int(minutes_i);
        full_keys[5] = "seconds"; full_values[5] = cypher_make_jsonb_int(seconds_i);
        if (nano != 0)
        {
            full_keys[n_full] = "nanosecondsOfSecond";
            full_values[n_full] = cypher_make_jsonb_int((int) nano);
            n_full++;
        }
        return make_jsonb_map(full_keys, full_values, n_full);
    }
    /* Unreachable; suppress unused-variable warning. */
    (void) keys; (void) values;
}

/* Helper: construct a duration JSONB from components */
static Datum
make_temporal_duration(int years, int months, int days,
                       int hours, int minutes, int seconds)
{
    const char *keys[] = {"years", "months", "days",
                          "hours", "minutes", "seconds"};
    Datum values[6];
    values[0] = cypher_make_jsonb_int(years);
    values[1] = cypher_make_jsonb_int(months);
    values[2] = cypher_make_jsonb_int(days);
    values[3] = cypher_make_jsonb_int(hours);
    values[4] = cypher_make_jsonb_int(minutes);
    values[5] = cypher_make_jsonb_int(seconds);
    return make_jsonb_map(keys, values, 6);
}

/* duration + duration → combined duration */
Datum
cypher_temporal_duration_add(Datum d1, Datum d2)
{
    int years   = temporal_get_int_field(d1, "years",   0) +
                  temporal_get_int_field(d2, "years",   0);
    int months  = temporal_get_int_field(d1, "months",  0) +
                  temporal_get_int_field(d2, "months",  0);
    int days    = temporal_get_int_field(d1, "days",    0) +
                  temporal_get_int_field(d2, "days",    0);
    int hours   = temporal_get_int_field(d1, "hours",   0) +
                  temporal_get_int_field(d2, "hours",   0);
    int minutes = temporal_get_int_field(d1, "minutes", 0) +
                  temporal_get_int_field(d2, "minutes", 0);
    int seconds = temporal_get_int_field(d1, "seconds", 0) +
                  temporal_get_int_field(d2, "seconds", 0);
    int64 nano  = (int64) temporal_get_int_field(d1, "nanosecondsOfSecond", 0) +
                  (int64) temporal_get_int_field(d2, "nanosecondsOfSecond", 0);
    /* Cypher canonical duration form: components stay in their
     * natural ranges (0..59 for sub-day units) and within the
     * "time portion" (hours/minutes/seconds/nanos) all carry up
     * uniformly so 1H -36M normalizes to 0H 24M (not 1H -36M).
     * Years/months and days are kept as separate calendar
     * buckets (calendar arithmetic is non-uniform). */
    {
        int64 total_ns =
            (int64) hours * 3600LL * 1000000000LL +
            (int64) minutes * 60LL * 1000000000LL +
            (int64) seconds * 1000000000LL +
            nano;
        int sign;
        int64 abs_ns;
        if (total_ns < 0) { sign = -1; abs_ns = -total_ns; }
        else              { sign = 1;  abs_ns = total_ns;  }
        nano    = (abs_ns % 1000000000LL) * sign;
        abs_ns  /= 1000000000LL;
        seconds = (int) (abs_ns % 60LL) * sign;
        abs_ns  /= 60LL;
        minutes = (int) (abs_ns % 60LL) * sign;
        abs_ns  /= 60LL;
        hours   = (int) abs_ns * sign;
    }
    /* Months: same sign-aware reduction inside the
     * years/months bucket. */
    {
        int64 total_m = (int64) years * 12LL + (int64) months;
        int sign;
        int64 abs_m;
        if (total_m < 0) { sign = -1; abs_m = -total_m; }
        else             { sign = 1;  abs_m = total_m;  }
        months = (int) (abs_m % 12LL) * sign;
        years  = (int) (abs_m / 12LL) * sign;
    }
    {
        const char *keys[7];
        Datum values[7];
        int n = 6;
        keys[0] = "years";   values[0] = cypher_make_jsonb_int(years);
        keys[1] = "months";  values[1] = cypher_make_jsonb_int(months);
        keys[2] = "days";    values[2] = cypher_make_jsonb_int(days);
        keys[3] = "hours";   values[3] = cypher_make_jsonb_int(hours);
        keys[4] = "minutes"; values[4] = cypher_make_jsonb_int(minutes);
        keys[5] = "seconds"; values[5] = cypher_make_jsonb_int(seconds);
        if (nano != 0)
        {
            keys[n]   = "nanosecondsOfSecond";
            values[n] = cypher_make_jsonb_int((int) nano);
            n++;
        }
        return make_jsonb_map(keys, values, n);
    }
}

/* duration * number → scaled duration */
/* Helper: build a duration from fractional component doubles, doing
 * Cypher's canonical fractional cascade (year_frac → months,
 * month_frac → days @ 365.2425/12, day_frac → hours, etc.).  Mirrors
 * func_duration's map-path handling so multiplication and division
 * results follow the same redistribution as the constructor. */
static Datum
duration_from_frac(double years_f, double months_f, double days_f,
                   double hours_f, double minutes_f, double seconds_f,
                   double nanos_f)
{
    int years_i   = (int) years_f;
    double year_frac = years_f - years_i;
    double total_months_f = months_f + year_frac * 12.0;
    int months_i  = (int) total_months_f;
    double month_frac = total_months_f - months_i;
    double extra_days_from_months = month_frac * (365.2425 / 12.0);
    double total_days_f = days_f + extra_days_from_months;
    int days_i = (int) total_days_f;
    double day_frac = total_days_f - days_i;

    double total_hours_f = hours_f + day_frac * 24.0;
    int hours_i = (int) total_hours_f;
    double hour_frac = total_hours_f - hours_i;

    double total_minutes_f = minutes_f + hour_frac * 60.0;
    int minutes_i = (int) total_minutes_f;
    double minute_frac = total_minutes_f - minutes_i;

    double total_seconds_f = seconds_f + minute_frac * 60.0;
    int seconds_i = (int) total_seconds_f;
    double second_frac = total_seconds_f - seconds_i;

    /* Truncate, don't round, to match Cypher semantics: dividing a
     * 1-nanosecond duration by 2 yields 0 ns, not 1 ns (Temporal8 [7]).
     * second_frac contribution goes through rounding so a 0.4-second
     * remainder still maps to 400000000 ns correctly. */
    int64 nano = cypher_float8_to_int64(second_frac * 1000000000.0
                                        + (second_frac >= 0 ? 0.5 : -0.5))
                 + cypher_float8_to_int64(nanos_f);

    /* Sign-align time portion: collapse h/m/s/ns into one signed total,
     * then re-split.  Days/months/years stay separate buckets. */
    {
        int64 total_ns =
            (int64) hours_i   * 3600LL * 1000000000LL +
            (int64) minutes_i * 60LL   * 1000000000LL +
            (int64) seconds_i * 1000000000LL +
            nano;
        int sign;
        int64 abs_ns;
        if (total_ns < 0) { sign = -1; abs_ns = -total_ns; }
        else              { sign = 1;  abs_ns = total_ns;  }
        nano       = (abs_ns % 1000000000LL) * sign;
        abs_ns    /= 1000000000LL;
        seconds_i  = (int) (abs_ns % 60LL) * sign;
        abs_ns    /= 60LL;
        minutes_i  = (int) (abs_ns % 60LL) * sign;
        abs_ns    /= 60LL;
        hours_i    = (int) abs_ns * sign;
    }

    if (nano == 0)
        return make_temporal_duration(years_i, months_i, days_i,
                                       hours_i, minutes_i, seconds_i);
    {
        const char *keys[7] = {"years", "months", "days", "hours",
                               "minutes", "seconds",
                               "nanosecondsOfSecond"};
        Datum values[7];
        values[0] = cypher_make_jsonb_int(years_i);
        values[1] = cypher_make_jsonb_int(months_i);
        values[2] = cypher_make_jsonb_int(days_i);
        values[3] = cypher_make_jsonb_int(hours_i);
        values[4] = cypher_make_jsonb_int(minutes_i);
        values[5] = cypher_make_jsonb_int(seconds_i);
        values[6] = cypher_make_jsonb_int((int) nano);
        return make_jsonb_map(keys, values, 7);
    }
}

Datum
cypher_temporal_duration_mul(Datum dur, Datum num)
{
    double factor = cypher_jsonb_to_float8(num);
    int64 ns_in = (int64) temporal_get_int_field(dur,
                            "nanosecondsOfSecond", 0);
    /* Multiply each component as a double so fractional remainders
     * can cascade through duration_from_frac (Temporal8 [7]:
     * {12y 5mo 14d ...} × 0.5 must yield 6y 2mo 22d 13h 21m 8s, not
     * just naive per-field truncation). */
    return duration_from_frac(
        (double) temporal_get_int_field(dur, "years", 0)   * factor,
        (double) temporal_get_int_field(dur, "months", 0)  * factor,
        (double) temporal_get_int_field(dur, "days", 0)    * factor,
        (double) temporal_get_int_field(dur, "hours", 0)   * factor,
        (double) temporal_get_int_field(dur, "minutes", 0) * factor,
        (double) temporal_get_int_field(dur, "seconds", 0) * factor,
        (double) ns_in * factor);
}

/* duration / number → scaled duration */
Datum
cypher_temporal_duration_div(Datum dur, Datum num)
{
    double divisor = cypher_jsonb_to_float8(num);
    int64 ns_in;
    if (divisor == 0.0)
        return cypher_make_jsonb_null();
    ns_in = (int64) temporal_get_int_field(dur,
                            "nanosecondsOfSecond", 0);
    return duration_from_frac(
        (double) temporal_get_int_field(dur, "years", 0)   / divisor,
        (double) temporal_get_int_field(dur, "months", 0)  / divisor,
        (double) temporal_get_int_field(dur, "days", 0)    / divisor,
        (double) temporal_get_int_field(dur, "hours", 0)   / divisor,
        (double) temporal_get_int_field(dur, "minutes", 0) / divisor,
        (double) temporal_get_int_field(dur, "seconds", 0) / divisor,
        (double) ns_in / divisor);
}

/* The days of month m (1 to 12) of year y, for the calendar borrow of a
 * date difference.  The month comes from a temporal map, which a caller
 * can build by hand, so one outside 1 to 12 is refused here. */
static int
temporal_diff_month_days(int y, int m)
{
    static const int dim[] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};

    if (m < 1 || m > 12)
        ereport(ERROR, (errcode(ERRCODE_DATETIME_FIELD_OVERFLOW),
                        errmsg("month %d is not a month of the year", m)));
    if (m == 2 && ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0))
        return 29;
    return dim[m - 1];
}

/* datetime - datetime → duration (for duration.between)
 *
 * Cypher canonical duration is (months, days, seconds, nanosecondsOfSecond).
 * Components are computed honoring carry/borrow, and emit a richer map
 * that carries both the calendar decomposition (years/months/days/hours/
 * minutes/seconds) and the canonical sub-second.  The
 * `nanosecondsOfSecond` key is set when input nanosecond fields are
 * present so duration.between picks up sub-second precision. */
Datum
cypher_temporal_date_diff(Datum d1, Datum d2)
{
    /* Cypher duration.between rules:
     *   date - date           -> P_Y_M_D    (calendar units)
     *   datetime - datetime   -> P_Y_M_D + PT_H_M_S.NNN (calendar + time)
     *   localdatetime - same  -> same
     *   time - time           -> PT_H_M_S.NNN (no calendar)
     *   localtime - localtime -> same
     *   mixed types (date - localtime, etc.) -> PT0S
     *
     * For datetime values with timezones, normalize to UTC before
     * computing the diff so wall-time differences across zones don't
     * introduce phantom hours. */
    bool d1_has_date = (temporal_get_int_field(d1, "year", -1) != -1);
    bool d2_has_date = (temporal_get_int_field(d2, "year", -1) != -1);
    bool d1_has_time = (temporal_get_int_field(d1, "hour", -1) != -1);
    bool d2_has_time = (temporal_get_int_field(d2, "hour", -1) != -1);
    int y = 0, m = 0, d = 0, h = 0, min = 0, s = 0;
    int64 ns = 0;

    /* Different temporal kinds: don't short-circuit to PT0S — the
     * TCK rule is that `duration.between(date, localtime)` returns
     * the time portion (the date side reads as 00:00 wall-time);
     * `duration.between(localtime, datetime)` similar.  PT0S is
     * only the right answer for sub-functions that strictly extract
     * one calendar dimension (inMonths, inDays). */

    /* Compute h/m/s/ns delta when at least one side has time.  The
     * absent side reads as 00:00:00.000. */
    if (d1_has_time || d2_has_time)
    {
        h = temporal_get_int_field(d2, "hour", 0) -
            temporal_get_int_field(d1, "hour", 0);
        min = temporal_get_int_field(d2, "minute", 0) -
              temporal_get_int_field(d1, "minute", 0);
        s = temporal_get_int_field(d2, "second", 0) -
            temporal_get_int_field(d1, "second", 0);
        ns = (int64) temporal_get_int_field(d2, "nanosecond", 0) -
             (int64) temporal_get_int_field(d1, "nanosecond", 0);

        /* Apply timezone offsets: convert wall-time to UTC for
         * cross-zone diffs.  Only when *both* sides have a zone
         * (numeric +/- or named) — mixing tz-aware with tz-naive
         * compares wall-times directly per TCK.  Named zones resolve
         * via PG's AT TIME ZONE so DST transitions are honored
         * (Temporal10 [1]). */
        {
            int tz1_sec = 0, tz2_sec = 0;
            bool tz1_ok = resolve_temporal_tz_offset(d1, &tz1_sec);
            bool tz2_ok = resolve_temporal_tz_offset(d2, &tz2_sec);
            if (tz1_ok && tz2_ok)
            {
                /* UTC = local - offset.  Diff (d2 - d1) shifts by
                 * (tz1_sec - tz2_sec) because UTC normalization
                 * subtracts each side's offset. */
                s += (tz1_sec - tz2_sec);
            }
        }
    }

    /* Compute calendar diff when both have date.  Even when one side
     * has time and the other doesn't, the TCK expects the calendar
     * portion to decompose into Y/M/D and the time-bearing side's
     * wall-time becomes the time portion of the resulting duration. */
    if (d1_has_date && d2_has_date)
    {
        /* Either side may be a map built by hand: its month is checked
         * before the borrows below use it. */
        (void)temporal_diff_month_days(1970, temporal_get_int_field(d1, "month", 1));
        (void)temporal_diff_month_days(1970, temporal_get_int_field(d2, "month", 1));
        y = temporal_get_int_field(d2, "year", 0) -
            temporal_get_int_field(d1, "year", 0);
        m = temporal_get_int_field(d2, "month", 0) -
            temporal_get_int_field(d1, "month", 0);
        d = temporal_get_int_field(d2, "day", 0) -
            temporal_get_int_field(d1, "day", 0);
        /* Sign-align m and y: if y > 0 and m < 0, borrow one year. */
        if (y > 0 && m < 0) { y--; m += 12; }
        if (y < 0 && m > 0) { y++; m -= 12; }
        /* Sign-align d and m: if m > 0 and d < 0, borrow one month
         * worth of days from start-month length. */
        if (m > 0 && d < 0)
        {
            int sm = temporal_get_int_field(d1, "month", 1);
            int sy = temporal_get_int_field(d1, "year", 1970);
            int last_day = temporal_diff_month_days(sy, sm);
            d += last_day;
            m--;
            if (m < 0) { m += 12; y--; }
        }
        if (m < 0 && d > 0)
        {
            /* Calendar going backward by less than a month: convert
             * the -1 month into +last_day days (of the prior month
             * relative to d1), so d ends up negative net (Temporal10
             * [2]: 2015-07-21 → 2015-06-24 = -27 days, not -1M+3D). */
            int sm = temporal_get_int_field(d1, "month", 1);
            int sy = temporal_get_int_field(d1, "year", 1970);
            int prev_m = sm - 1;
            int prev_y = sy;
            if (prev_m < 1) { prev_m = 12; prev_y--; }
            int last_day = temporal_diff_month_days(prev_y, prev_m);
            d -= last_day;
            m++;
            if (m == 0 && y > 0)
            {
                /* m was -1, now 0 — net -1 year carries no extra */
            }
            if (m < 0) { m += 12; y--; }
        }
    }
    else if (d1_has_date && d2_has_date)
    {
        /* Mixed time-bearing: total day diff via JDN. */
        int y1c = temporal_get_int_field(d1, "year", 1970);
        int m1c = temporal_get_int_field(d1, "month", 1);
        int d1c = temporal_get_int_field(d1, "day", 1);
        int y2c = temporal_get_int_field(d2, "year", 1970);
        int m2c = temporal_get_int_field(d2, "month", 1);
        int d2c = temporal_get_int_field(d2, "day", 1);
        d = (int)(ymd_to_jdn(y2c, m2c, d2c) -
                  ymd_to_jdn(y1c, m1c, d1c));
        y = m = 0;
    }

    /* Sub-second carry: nanos in [0, 1e9). */
    while (ns < 0) { ns += 1000000000; s--; }
    while (ns >= 1000000000) { ns -= 1000000000; s++; }

    /* Cypher canonical duration is (months, days, seconds, nanos):
     * the time portion is one signed seconds count, NOT split across
     * day boundaries.  '2018-01-02T10:00 - 2018-01-01T12:00' has
     * days=0, seconds=-79200 (PT-22H), not days=-1, hours=22.
     *
     * Roll any year/month into months, leave days alone.  If date
     * components are zero (datetime - datetime where calendar parts
     * align), absorb day*86400 into seconds — but skip when there's
     * a real calendar gap (different y/m/d). */
    {
        /* Cypher canonical duration: when y == m == 0 (no real
         * calendar gap), fold the day count into seconds so the
         * time portion is one signed value.  Otherwise keep
         * y/m/d in calendar form and only sign-align d against
         * time. */
        int64 total_t_secs = (int64) h * 3600 + (int64) min * 60 + s;
        bool no_calendar = (y == 0 && m == 0);

        if (no_calendar)
        {
            total_t_secs += (int64) d * 86400;
            d = 0;
            /* Sign-align ns with total_t_secs.  TCK wants both
             * components to share a sign: -33s + 858_000_000ns
             * normalizes to -32s + -142_000_000ns. */
            if (ns != 0 && total_t_secs != 0 &&
                ((ns > 0) != (total_t_secs > 0)))
            {
                if (ns > 0) { ns -= 1000000000; total_t_secs += 1; }
                else        { ns += 1000000000; total_t_secs -= 1; }
            }
            /* If the total magnitude exceeds one day, peel days back
             * out into the days component.  Time portion stays
             * in [0, 86400) magnitude.  TCK convention for diffs
             * across day boundaries.  But: if total < 86400, days
             * stays 0 even with non-zero seconds (e.g. PT-22H). */
            if (total_t_secs >= 86400 || total_t_secs <= -86400)
            {
                d = (int)(total_t_secs / 86400);
                total_t_secs -= (int64) d * 86400;
            }
            h = (int)(total_t_secs / 3600);
            total_t_secs -= (int64) h * 3600;
            min = (int)(total_t_secs / 60);
            s = (int)(total_t_secs - (int64) min * 60);
        }
        else
        {
            /* Calendar diff: sign-align time vs calendar.  If
             * calendar positive and time negative, borrow one day. */
            if (d != 0 && total_t_secs != 0 &&
                ((d > 0) != (total_t_secs > 0)))
            {
                if (total_t_secs < 0)
                {
                    total_t_secs += 86400;
                    d--;
                }
                else
                {
                    total_t_secs -= 86400;
                    d++;
                }
            }
            /* Sign-align ns with seconds portion. */
            if (ns != 0 && total_t_secs != 0 &&
                ((ns > 0) != (total_t_secs > 0)))
            {
                if (ns > 0) { ns -= 1000000000; total_t_secs += 1; }
                else        { ns += 1000000000; total_t_secs -= 1; }
            }
            h = (int)(total_t_secs / 3600);
            total_t_secs -= (int64) h * 3600;
            min = (int)(total_t_secs / 60);
            s = (int)(total_t_secs - (int64) min * 60);
        }
    }

    /* Build a richer duration map: the six calendar keys +
     * nanosecondsOfSecond. */
    {
        const char *keys[7];
        Datum values[7];
        int n = 6;
        keys[0] = "years";   values[0] = cypher_make_jsonb_int(y);
        keys[1] = "months";  values[1] = cypher_make_jsonb_int(m);
        keys[2] = "days";    values[2] = cypher_make_jsonb_int(d);
        keys[3] = "hours";   values[3] = cypher_make_jsonb_int(h);
        keys[4] = "minutes"; values[4] = cypher_make_jsonb_int(min);
        keys[5] = "seconds"; values[5] = cypher_make_jsonb_int(s);
        if (ns != 0)
        {
            keys[6]   = "nanosecondsOfSecond";
            values[6] = cypher_make_jsonb_int((int) ns);
            n = 7;
        }
        return make_jsonb_map(keys, values, n);
    }
}

/*
 * Computed temporal property accessors for properties not stored
 * directly in the JSONB map (.quarter, .week, .weekYear, .ordinalDay,
 * .dayOfWeek, .dayOfQuarter).
 *
 * Returns (Datum)0 if the property is not a known computed accessor.
 */
Datum
cypher_temporal_computed_accessor(Datum temporal, const char *prop)
{
    int year, month, day;
    StringInfoData sql;
    int ret;
    bool isnull;
    int32 result;

    /* Duration-shaped values get their own accessors.  In Cypher, a
     * duration's `seconds` is the total of (hours*3600 + minutes*60 +
     * seconds-component) within the time portion (NOT total elapsed
     * seconds — months/days remain as separate canonical components).
     * Same for `minutes` and `hours`. */
    if (cypher_temporal_is_duration(temporal))
    {
        int years   = temporal_get_int_field(temporal, "years",   0);
        int months  = temporal_get_int_field(temporal, "months",  0);
        int d_days  = temporal_get_int_field(temporal, "days",    0);
        int hours   = temporal_get_int_field(temporal, "hours",   0);
        int mins    = temporal_get_int_field(temporal, "minutes", 0);
        int secs    = temporal_get_int_field(temporal, "seconds", 0);
        int nanos   = temporal_get_int_field(temporal, "nanosecondsOfSecond", 0);

        int64 total_seconds = (int64) hours * 3600 +
                              (int64) mins * 60 + secs;

        /* Java-style accessor normalization for .seconds and
         * .nanosecondsOfSecond.  Internal storage uses "sign-share"
         * (all time components share a sign) for clean string
         * rendering, but the .seconds and .nanosecondsOfSecond
         * accessors return Java's convention: nanos in [0, 1e9),
         * seconds carries the integer sign.  Temporal10 [1] checks
         * for seconds=-86400, nanos=+100M (not -86399, -900M).  Days
         * are included so the diff `localdatetime - localdatetime`
         * which keeps the day boundary as days=-1 still gives a
         * proper seconds total. */
        if (strcmp(prop, "seconds") == 0 ||
            strcmp(prop, "nanosecondsOfSecond") == 0 ||
            strcmp(prop, "nanosecondsofsecond") == 0)
        {
            int64 norm_secs = total_seconds;
            int64 norm_nanos = nanos;
            if (norm_nanos < 0)
            {
                int64 borrow = (-norm_nanos + 999999999LL) / 1000000000LL;
                norm_secs -= borrow;
                norm_nanos += borrow * 1000000000LL;
            }
            else if (norm_nanos >= 1000000000LL)
            {
                int64 carry = norm_nanos / 1000000000LL;
                norm_secs += carry;
                norm_nanos -= carry * 1000000000LL;
            }
            if (strcmp(prop, "seconds") == 0)
                return cypher_make_jsonb_int(norm_secs);
            return cypher_make_jsonb_int(norm_nanos);
        }
        if (strcmp(prop, "minutes") == 0)
            return cypher_make_jsonb_int((int64) hours * 60 + mins);
        if (strcmp(prop, "hours") == 0)
            return cypher_make_jsonb_int(hours);
        if (strcmp(prop, "days") == 0)
            return cypher_make_jsonb_int(d_days);
        if (strcmp(prop, "weeks") == 0)
            return cypher_make_jsonb_int(d_days / 7);
        if (strcmp(prop, "months") == 0)
            return cypher_make_jsonb_int((int64) years * 12 + months);
        if (strcmp(prop, "quarters") == 0)
            return cypher_make_jsonb_int(
                       (int64) years * 4 + months / 3);
        if (strcmp(prop, "years") == 0)
            return cypher_make_jsonb_int(years);
        if (strcmp(prop, "milliseconds") == 0)
            return cypher_make_jsonb_int(
                       total_seconds * 1000LL + nanos / 1000000);
        if (strcmp(prop, "microseconds") == 0)
            return cypher_make_jsonb_int(
                       total_seconds * 1000000LL + nanos / 1000);
        if (strcmp(prop, "nanoseconds") == 0)
            return cypher_make_jsonb_int(
                       total_seconds * 1000000000LL + nanos);
        if (strcmp(prop, "quartersOfYear") == 0 ||
            strcmp(prop, "quartersofyear") == 0)
            return cypher_make_jsonb_int(months / 3);
        if (strcmp(prop, "monthsOfQuarter") == 0 ||
            strcmp(prop, "monthsofquarter") == 0)
            return cypher_make_jsonb_int(months % 3);
        if (strcmp(prop, "monthsOfYear") == 0 ||
            strcmp(prop, "monthsofyear") == 0)
            return cypher_make_jsonb_int(months);
        if (strcmp(prop, "daysOfWeek") == 0 ||
            strcmp(prop, "daysofweek") == 0)
            return cypher_make_jsonb_int(d_days % 7);
        if (strcmp(prop, "hoursOfDay") == 0 ||
            strcmp(prop, "hoursofday") == 0)
            return cypher_make_jsonb_int(hours);
        if (strcmp(prop, "minutesOfHour") == 0 ||
            strcmp(prop, "minutesofhour") == 0)
            return cypher_make_jsonb_int(mins);
        if (strcmp(prop, "secondsOfMinute") == 0 ||
            strcmp(prop, "secondsofminute") == 0)
            return cypher_make_jsonb_int(secs);
        if (strcmp(prop, "nanosecondsOfSecond") == 0 ||
            strcmp(prop, "nanosecondsofsecond") == 0)
            return cypher_make_jsonb_int(nanos);
        if (strcmp(prop, "millisecondsOfSecond") == 0 ||
            strcmp(prop, "millisecondsofsecond") == 0)
            return cypher_make_jsonb_int(nanos / 1000000);
        if (strcmp(prop, "microsecondsOfSecond") == 0 ||
            strcmp(prop, "microsecondsofsecond") == 0)
            return cypher_make_jsonb_int(nanos / 1000);
        return (Datum) 0;
    }

    /* Timezone-derived accessors: .offset ("+HH:MM" form),
     * .offsetMinutes (signed minutes from UTC), .offsetSeconds
     * (signed seconds).  For numeric zones parse "+HH:MM" / "-HH:MM"
     * / "Z" directly; for named zones resolve via PG's AT TIME ZONE
     * at the temporal value's instant (Temporal5 [6]). */
    {
        Datum tz_d = cypher_jsonb_get_field(temporal, "timezone");
        if (DatumGetPointer(tz_d) != NULL &&
            !cypher_jsonb_is_null_value(tz_d))
        {
            char *tz_str = cypher_jsonb_to_cstring(tz_d);
            if (tz_str)
            {
                bool is_offset_prop =
                    strcmp(prop, "offset") == 0 ||
                    strcmp(prop, "offsetMinutes") == 0 ||
                    strcmp(prop, "offsetminutes") == 0 ||
                    strcmp(prop, "offsetSeconds") == 0 ||
                    strcmp(prop, "offsetseconds") == 0;
                if (is_offset_prop)
                {
                    int total_seconds = 0;
                    bool have_offset = false;
                    if (tz_str[0] == 'Z' || tz_str[0] == 'z')
                    {
                        total_seconds = 0;
                        have_offset = true;
                    }
                    else if (tz_str[0] == '+' || tz_str[0] == '-')
                    {
                        int hh = 0, mm = 0;
                        int sign = (tz_str[0] == '-') ? -1 : 1;
                        sscanf(tz_str + 1, "%d:%d", &hh, &mm);
                        total_seconds = sign * (hh * 3600 + mm * 60);
                        have_offset = true;
                    }
                    else
                    {
                        /* Named zone — resolve at the value's instant. */
                        have_offset =
                            resolve_temporal_tz_offset(temporal,
                                                       &total_seconds);
                    }
                    pfree(tz_str);
                    if (!have_offset)
                        return (Datum) 0;
                    if (strcmp(prop, "offset") == 0)
                    {
                        char buf[16];
                        int abs_s = total_seconds < 0
                            ? -total_seconds : total_seconds;
                        snprintf(buf, sizeof(buf), "%c%02d:%02d",
                                 total_seconds < 0 ? '-' : '+',
                                 abs_s / 3600,
                                 (abs_s % 3600) / 60);
                        return cypher_make_jsonb_string(buf);
                    }
                    if (strcmp(prop, "offsetMinutes") == 0 ||
                        strcmp(prop, "offsetminutes") == 0)
                        return cypher_make_jsonb_int(total_seconds / 60);
                    return cypher_make_jsonb_int(total_seconds);
                }
                pfree(tz_str);
            }
        }
    }

    /* Sub-second accessors derived from the canonical `nanosecond`
     * field on time/localtime/datetime/localdatetime maps.  These
     * are time-only and don't depend on date components. */
    {
        Datum ns_d = cypher_jsonb_get_field(temporal, "nanosecond");
        if (DatumGetPointer(ns_d) != NULL &&
            !cypher_jsonb_is_null_value(ns_d))
        {
            int64 nano = cypher_jsonb_to_int64(ns_d);
            if (strcmp(prop, "millisecond") == 0)
                return cypher_make_jsonb_int(nano / 1000000);
            if (strcmp(prop, "microsecond") == 0)
                return cypher_make_jsonb_int(nano / 1000);
            /* nanosecond is the raw stored value — stored in the map
             * directly so prop-access already returns it. */
        }
        else
        {
            /* No nanosecond field: millisecond/microsecond default to
             * 0 when the temporal is at-second precision. */
            Datum hr_d = cypher_jsonb_get_field(temporal, "hour");
            if (DatumGetPointer(hr_d) != NULL &&
                !cypher_jsonb_is_null_value(hr_d))
            {
                if (strcmp(prop, "millisecond") == 0)
                    return cypher_make_jsonb_int(0);
                if (strcmp(prop, "microsecond") == 0)
                    return cypher_make_jsonb_int(0);
                if (strcmp(prop, "nanosecond") == 0)
                    return cypher_make_jsonb_int(0);
            }
        }
    }

    /* Only applies to date/datetime maps with year/month/day */
    if (!cypher_temporal_is_date(temporal))
        return (Datum) 0;

    year = temporal_get_int_field(temporal, "year", 1970);
    month = temporal_get_int_field(temporal, "month", 1);
    day = temporal_get_int_field(temporal, "day", 1);

    if (strcmp(prop, "quarter") == 0)
    {
        return cypher_make_jsonb_int((month - 1) / 3 + 1);
    }

    if (strcmp(prop, "ordinalDay") == 0 ||
        strcmp(prop, "ordinalday") == 0)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(doy FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return (Datum) 0;
        result = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        return cypher_make_jsonb_int(result);
    }

    if (strcmp(prop, "dayOfWeek") == 0 ||
        strcmp(prop, "dayofweek") == 0 ||
        strcmp(prop, "weekDay") == 0 ||
        strcmp(prop, "weekday") == 0)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isodow FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return (Datum) 0;
        result = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        return cypher_make_jsonb_int(result);
    }

    if (strcmp(prop, "week") == 0)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(week FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return (Datum) 0;
        result = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        return cypher_make_jsonb_int(result);
    }

    if (strcmp(prop, "weekYear") == 0 ||
        strcmp(prop, "weekyear") == 0)
    {
        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isoyear FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return (Datum) 0;
        result = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        return cypher_make_jsonb_int(result);
    }

    if (strcmp(prop, "dayOfQuarter") == 0 ||
        strcmp(prop, "dayofquarter") == 0)
    {
        /* Day within the quarter: ordinalDay - first day of quarter */
        int quarter_start_month = ((month - 1) / 3) * 3 + 1;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT (EXTRACT(doy FROM make_date(%d, %d, %d)) - "
            "EXTRACT(doy FROM make_date(%d, %d, 1)) + 1)::int",
            year, month, day, year, quarter_start_month);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret != SPI_OK_SELECT || SPI_processed == 0)
            return (Datum) 0;
        result = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                    SPI_tuptable->tupdesc, 1, &isnull));
        return cypher_make_jsonb_int(result);
    }

    /* Unix epoch accessors.  epochSeconds = total seconds since
     * 1970-01-01T00:00:00 UTC; epochMillis = same * 1000.  Available
     * on both date (where time is 00:00) and datetime values.
     * For zoned datetimes the stored Y/M/D h:m:s is local; subtract
     * the zone offset to get the UTC instant (Temporal5 [6]).  Also
     * include the sub-second nanosecond fraction in the millis
     * computation. */
    if (strcmp(prop, "epochSeconds") == 0 ||
        strcmp(prop, "epochseconds") == 0 ||
        strcmp(prop, "epochMillis") == 0 ||
        strcmp(prop, "epochmillis") == 0)
    {
        bool is_millis = (strcasecmp(prop, "epochMillis") == 0);
        int hour = temporal_get_int_field(temporal, "hour", 0);
        int minute = temporal_get_int_field(temporal, "minute", 0);
        int second = temporal_get_int_field(temporal, "second", 0);
        int64 nano = temporal_get_int_field(temporal, "nanosecond", 0);
        int64 jdn = ymd_to_jdn(year, month, day);
        int64 days_since_epoch = jdn - 2440588;  /* JDN of 1970-01-01 */
        int64 epoch_seconds = days_since_epoch * 86400
                              + (int64) hour * 3600
                              + (int64) minute * 60
                              + (int64) second;
        int tz_off = 0;
        if (resolve_temporal_tz_offset(temporal, &tz_off))
            epoch_seconds -= tz_off;
        if (is_millis)
            return cypher_make_jsonb_int(
                epoch_seconds * 1000 + nano / 1000000);
        return cypher_make_jsonb_int(epoch_seconds);
    }

    return (Datum) 0;
}

/* X.truncate output type.  The dispatch in cypher_call_func() chooses
 * which TruncOut to pass based on the function name (date.truncate
 * always returns a date regardless of input type, datetime.truncate
 * always returns a datetime, etc.). */
typedef enum {
    TRUNC_OUT_FROM_INPUT,   /* derive from the input's shape */
    TRUNC_OUT_DATE,         /* date.truncate */
    TRUNC_OUT_DATETIME,     /* datetime.truncate */
    TRUNC_OUT_LOCALDATETIME,/* localdatetime.truncate */
    TRUNC_OUT_TIME,         /* time.truncate */
    TRUNC_OUT_LOCALTIME,    /* localtime.truncate */
} TruncOut;

static Datum
func_date_truncate_impl(Datum *args, bool *arg_nulls, int nargs,
                        TruncOut out_type)
{
    const char *unit;
    int year, month, day, hour, minute, second;
    int64 nanosecond = 0;
    char *timezone = NULL;
    bool input_has_time;
    /* Truncation level — what got zeroed.  Used to know whether the
     * override map's nanosecond/timezone should be honored (it should
     * always be — overrides are applied after truncation). */
    int trunc_level;
    enum {
        TL_MILLENNIUM = 1, TL_CENTURY, TL_DECADE, TL_YEAR, TL_WEEKYEAR,
        TL_QUARTER, TL_MONTH, TL_WEEK, TL_DAY,
        TL_HOUR, TL_MINUTE, TL_SECOND,
        TL_MILLISECOND, TL_MICROSECOND, TL_NANOSECOND
    };

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    unit = cypher_jsonb_to_cstring(args[0]);
    if (unit == NULL)
        return cypher_make_jsonb_null();

    year   = temporal_get_int_field(args[1], "year",   1970);
    month  = temporal_get_int_field(args[1], "month",  1);
    day    = temporal_get_int_field(args[1], "day",    1);
    /* Detect time-bearing input: hour key present (datetime) vs not (date). */
    input_has_time = (temporal_get_int_field(args[1], "hour", -1) != -1);
    hour   = input_has_time ? temporal_get_int_field(args[1], "hour",   0) : 0;
    minute = input_has_time ? temporal_get_int_field(args[1], "minute", 0) : 0;
    second = input_has_time ? temporal_get_int_field(args[1], "second", 0) : 0;
    /* Carry through sub-second + timezone if present on input. */
    nanosecond = (int64) temporal_get_int_field(args[1], "nanosecond", 0);
    {
        Datum tz_d = cypher_jsonb_get_field(args[1], "timezone");
        if (DatumGetPointer(tz_d) != NULL &&
            !cypher_jsonb_is_null_value(tz_d))
            timezone = cypher_jsonb_to_cstring(tz_d);
    }

    /* Apply truncation by unit.  Larger units zero everything below. */
    if (strcmp(unit, "millennium") == 0)
    {
        year = (year / 1000) * 1000;
        month = 1; day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_MILLENNIUM;
    }
    else if (strcmp(unit, "century") == 0)
    {
        year = (year / 100) * 100;
        month = 1; day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_CENTURY;
    }
    else if (strcmp(unit, "decade") == 0)
    {
        year = (year / 10) * 10;
        month = 1; day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_DECADE;
    }
    else if (strcmp(unit, "year") == 0)
    {
        month = 1; day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_YEAR;
    }
    else if (strcmp(unit, "weekYear") == 0)
    {
        /* ISO week-year: truncate to Monday of ISO week 1.
         * ISO week 1 of year Y is the week containing Jan 4 of Y, but
         * the year a date *belongs to* in ISO terms can differ from
         * the calendar year (e.g. Jan 1 1984 is in ISO 1983-W52).
         * Strategy: ask PG for the iso-year and iso-week, then walk
         * back via Jan 4 of that iso-year to find Mon of W1. */
        StringInfoData sql;
        bool isnull;
        int iso_year, jan4_isodow;
        int ret;
        int64 jdn_jan4, jdn_mon_w1;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isoyear FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            iso_year = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                           SPI_tuptable->tupdesc, 1, &isnull));
            initStringInfo(&sql);
            appendStringInfo(&sql,
                "SELECT EXTRACT(isodow FROM make_date(%d, 1, 4))::int",
                iso_year);
            ret = SPI_execute(sql.data, true, 1);
            pfree(sql.data);
            if (ret == SPI_OK_SELECT && SPI_processed > 0)
            {
                jan4_isodow = DatumGetInt32(SPI_getbinval(
                                  SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                jdn_jan4 = ymd_to_jdn(iso_year, 1, 4);
                jdn_mon_w1 = jdn_jan4 - (jan4_isodow - 1);
                jdn_to_ymd(jdn_mon_w1, &year, &month, &day);
            }
        }
        hour = 0; minute = 0; second = 0; nanosecond = 0;
        trunc_level = TL_WEEKYEAR;
    }
    else if (strcmp(unit, "quarter") == 0)
    {
        month = ((month - 1) / 3) * 3 + 1;
        day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_QUARTER;
    }
    else if (strcmp(unit, "month") == 0)
    {
        day = 1; hour = 0; minute = 0; second = 0;
        nanosecond = 0;
        trunc_level = TL_MONTH;
    }
    else if (strcmp(unit, "week") == 0)
    {
        /* ISO week: truncate to Monday via EXTRACT(isodow) + JDN walk-back. */
        StringInfoData sql;
        bool isnull;
        int isodow;
        int ret;
        int64 jdn;

        initStringInfo(&sql);
        appendStringInfo(&sql,
            "SELECT EXTRACT(isodow FROM make_date(%d, %d, %d))::int",
            year, month, day);
        ret = SPI_execute(sql.data, true, 1);
        pfree(sql.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0)
        {
            isodow = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                           SPI_tuptable->tupdesc, 1, &isnull));
            jdn = ymd_to_jdn(year, month, day) - (isodow - 1);
            jdn_to_ymd(jdn, &year, &month, &day);
        }
        hour = 0; minute = 0; second = 0; nanosecond = 0;
        trunc_level = TL_WEEK;
    }
    else if (strcmp(unit, "day") == 0)
    {
        hour = 0; minute = 0; second = 0; nanosecond = 0;
        trunc_level = TL_DAY;
    }
    else if (strcmp(unit, "hour") == 0)
    {
        minute = 0; second = 0; nanosecond = 0;
        trunc_level = TL_HOUR;
    }
    else if (strcmp(unit, "minute") == 0)
    {
        second = 0; nanosecond = 0;
        trunc_level = TL_MINUTE;
    }
    else if (strcmp(unit, "second") == 0)
    {
        nanosecond = 0;
        trunc_level = TL_SECOND;
    }
    else if (strcmp(unit, "millisecond") == 0)
    {
        /* Zero out nanos below the millisecond boundary. */
        nanosecond = (nanosecond / 1000000) * 1000000;
        trunc_level = TL_MILLISECOND;
    }
    else if (strcmp(unit, "microsecond") == 0)
    {
        nanosecond = (nanosecond / 1000) * 1000;
        trunc_level = TL_MICROSECOND;
    }
    else
    {
        /* "nanosecond" or unknown: pass everything through. */
        trunc_level = TL_NANOSECOND;
    }

    /* Apply override map (3rd arg) if present.  This lets the caller
     * inject specific fields after truncation, e.g. {day: 2} on a
     * millennium-truncated date produces yyyy-01-02.  Sub-second and
     * timezone overrides also apply. */
    if (nargs >= 3 && !arg_nulls[2])
    {
        if (temporal_get_int_field(args[2], "year",   -1) != -1)
            year   = temporal_get_int_field(args[2], "year",   year);
        if (temporal_get_int_field(args[2], "month",  -1) != -1)
            month  = temporal_get_int_field(args[2], "month",  month);
        if (temporal_get_int_field(args[2], "day",    -1) != -1)
            day    = temporal_get_int_field(args[2], "day",    day);
        /* dayOfWeek override on a week truncation: shift forward to the
         * specified ISO day-of-week (1=Mon..7=Sun). */
        if (temporal_get_int_field(args[2], "dayOfWeek", -1) != -1 &&
            (trunc_level == TL_WEEK || trunc_level == TL_WEEKYEAR))
        {
            int dow = temporal_get_int_field(args[2], "dayOfWeek", 1);
            if (dow >= 1 && dow <= 7)
            {
                int64 jdn = ymd_to_jdn(year, month, day) + (dow - 1);
                jdn_to_ymd(jdn, &year, &month, &day);
            }
        }
        /* ordinalDay override: replace day-of-year (1..366). */
        if (temporal_get_int_field(args[2], "ordinalDay", -1) != -1)
        {
            int od = temporal_get_int_field(args[2], "ordinalDay", 1);
            int64 jdn = ymd_to_jdn(year, 1, 1) + (od - 1);
            jdn_to_ymd(jdn, &year, &month, &day);
        }
        if (temporal_get_int_field(args[2], "hour",   -1) != -1)
        {
            hour = temporal_get_int_field(args[2], "hour", hour);
            input_has_time = true;
        }
        if (temporal_get_int_field(args[2], "minute", -1) != -1)
        {
            minute = temporal_get_int_field(args[2], "minute", minute);
            input_has_time = true;
        }
        if (temporal_get_int_field(args[2], "second", -1) != -1)
        {
            second = temporal_get_int_field(args[2], "second", second);
            input_has_time = true;
        }
        /* Sub-second override sums millisecond + microsecond +
         * nanosecond keys onto the already-truncated nano value.
         * Example: truncate to millisecond keeps .645000000, then
         * override {nanosecond: 2} -> .645000002.  When the override
         * specifies the same unit as the truncation (e.g. millisecond
         * override on a millisecond-truncated value), it replaces
         * that component cleanly because the truncate already zeroed
         * the lower bits. */
        if (temporal_get_int_field(args[2], "millisecond", -1) != -1)
            nanosecond += (int64) temporal_get_int_field(args[2],
                                  "millisecond", 0) * 1000000;
        if (temporal_get_int_field(args[2], "microsecond", -1) != -1)
            nanosecond += (int64) temporal_get_int_field(args[2],
                                  "microsecond", 0) * 1000;
        if (temporal_get_int_field(args[2], "nanosecond", -1) != -1)
            nanosecond += (int64) temporal_get_int_field(args[2],
                                  "nanosecond", 0);
        {
            Datum tz_d = cypher_jsonb_get_field(args[2], "timezone");
            if (DatumGetPointer(tz_d) != NULL &&
                !cypher_jsonb_is_null_value(tz_d))
            {
                if (timezone) pfree(timezone);
                timezone = cypher_jsonb_to_cstring(tz_d);
            }
        }
    }

    /* Output type per dispatcher: date.truncate always emits a date,
     * datetime.truncate always emits a datetime, etc.  A caller that
     * passes TRUNC_OUT_FROM_INPUT gets the input's shape. */
    switch (out_type)
    {
        case TRUNC_OUT_DATE:
            if (timezone) pfree(timezone);
            return make_temporal_date(year, month, day);
        case TRUNC_OUT_DATETIME:
        {
            /* Default tz to "Z" when none — matches func_datetime. */
            Datum result;
            const char *use_tz = (timezone && timezone[0] != '\0')
                                 ? timezone : "Z";
            result = make_temporal_datetime_full(year, month, day,
                                                 hour, minute, second,
                                                 nanosecond, use_tz);
            if (timezone) pfree(timezone);
            return result;
        }
        case TRUNC_OUT_LOCALDATETIME:
        {
            Datum result = make_temporal_datetime_full(year, month, day,
                                                       hour, minute, second,
                                                       nanosecond, NULL);
            if (timezone) pfree(timezone);
            return result;
        }
        case TRUNC_OUT_TIME:
        {
            const char *keys[5];
            Datum values[5];
            int n = 4;
            const char *use_tz = (timezone && timezone[0] != '\0')
                                 ? timezone : "+00:00";
            keys[0] = "hour";     values[0] = cypher_make_jsonb_int(hour);
            keys[1] = "minute";   values[1] = cypher_make_jsonb_int(minute);
            keys[2] = "second";   values[2] = cypher_make_jsonb_int(second);
            keys[3] = "timezone"; values[3] = cypher_make_jsonb_string(use_tz);
            if (nanosecond > 0)
            {
                keys[4]   = "nanosecond";
                values[4] = cypher_make_jsonb_int((int) nanosecond);
                n = 5;
            }
            if (timezone) pfree(timezone);
            return make_jsonb_map(keys, values, n);
        }
        case TRUNC_OUT_LOCALTIME:
        {
            const char *keys[4];
            Datum values[4];
            int n = 3;
            keys[0] = "hour";   values[0] = cypher_make_jsonb_int(hour);
            keys[1] = "minute"; values[1] = cypher_make_jsonb_int(minute);
            keys[2] = "second"; values[2] = cypher_make_jsonb_int(second);
            if (nanosecond > 0)
            {
                keys[3]   = "nanosecond";
                values[3] = cypher_make_jsonb_int((int) nanosecond);
                n = 4;
            }
            if (timezone) pfree(timezone);
            return make_jsonb_map(keys, values, n);
        }
        case TRUNC_OUT_FROM_INPUT:
        default:
            if (input_has_time)
            {
                Datum result = make_temporal_datetime_full(
                                  year, month, day, hour, minute, second,
                                  nanosecond, timezone);
                if (timezone) pfree(timezone);
                return result;
            }
            if (timezone) pfree(timezone);
            return make_temporal_date(year, month, day);
    }
}

/* ============================================================================
 * Temporal Arithmetic: date +/- duration
 *
 * cypher_temporal_is_date(d)     — check for {year,month,day} map
 * cypher_temporal_is_duration(d) — check for {years,...} or {days,...} map
 * cypher_temporal_add(date, dur) — date + duration
 * cypher_temporal_sub(date, dur) — date - duration
 * ============================================================================ */

bool
cypher_temporal_is_date(Datum d)
{
    Datum y = cypher_jsonb_get_field(d, "year");
    return (DatumGetPointer(y) != NULL && !cypher_jsonb_is_null_value(y));
}

int
cypher_temporal_int_field(Datum map, const char *field, int default_val)
{
    return temporal_get_int_field(map, field, default_val);
}

int64
cypher_temporal_ymd_to_jdn(int y, int m, int d)
{
    return ymd_to_jdn(y, m, d);
}

bool
cypher_temporal_is_duration(Datum d)
{
    /* An object holding a non-null years, days or months: each key is
     * looked up in place, nothing allocated -- every property access asks
     * this of its base, a node or relationship almost always. */
    static const char *const keys[3] = {"years", "days", "months"};
    Jsonb      *jb;
    int         i;

    if (DatumGetPointer(d) == NULL)
        return false;
    jb = DatumGetJsonbP(d);
    if (!JsonContainerIsObject(&jb->root))
        return false;
    for (i = 0; i < 3; i++)
    {
        JsonbValue  found;

        if (getKeyJsonValueFromContainer(&jb->root, keys[i], strlen(keys[i]),
                                         &found) != NULL &&
            found.type != jbvNull)
            return true;
    }
    return false;
}

/* Julian Day Number conversion — proleptic Gregorian.
 * Round-trips dates via integer days, which lets day arithmetic carry
 * properly into months and years (unlike naive day += dd that leaves
 * day=32 invalid). */
static int64
ymd_to_jdn(int y, int m, int d)
{
    /* All multiplications widened to int64 — y can be extreme
     * (Temporal10 [10] uses ±999999999, so y2 ≈ ±1e9 and 365*y2
     * exceeds int32 range). */
    int64 a  = (14 - m) / 12;
    int64 y2 = (int64) y + 4800 - a;
    int64 m2 = (int64) m + 12 * a - 3;
    return (int64) d + (153 * m2 + 2) / 5 + 365 * y2
           + y2 / 4 - y2 / 100 + y2 / 400 - 32045;
}

static void
jdn_to_ymd(int64 jdn, int *y, int *m, int *d)
{
    int64 a = jdn + 32044;
    int64 b = (4 * a + 3) / 146097;
    int64 c = a - (146097 * b) / 4;
    int64 d_ = (4 * c + 3) / 1461;
    int64 e = c - (1461 * d_) / 4;
    int64 mo = (5 * e + 2) / 153;
    *d = (int)(e - (153 * mo + 2) / 5 + 1);
    *m = (int)(mo + 3 - 12 * (mo / 10));
    *y = (int)(100 * b + d_ - 4800 + mo / 10);
}

Datum
cypher_temporal_add(Datum date_val, Datum dur_val)
{
    int year = temporal_get_int_field(date_val, "year", 1970);
    int month = temporal_get_int_field(date_val, "month", 1);
    int day = temporal_get_int_field(date_val, "day", 1);
    int hour = temporal_get_int_field(date_val, "hour", 0);
    int minute = temporal_get_int_field(date_val, "minute", 0);
    int second = temporal_get_int_field(date_val, "second", 0);
    int64 nano = (int64) temporal_get_int_field(date_val, "nanosecond", 0);

    int dy = temporal_get_int_field(dur_val, "years", 0);
    int dm = temporal_get_int_field(dur_val, "months", 0);
    int dd = temporal_get_int_field(dur_val, "days", 0);
    int dh = temporal_get_int_field(dur_val, "hours", 0);
    int dmin = temporal_get_int_field(dur_val, "minutes", 0);
    int ds = temporal_get_int_field(dur_val, "seconds", 0);
    int64 dnano = (int64) temporal_get_int_field(dur_val,
                            "nanosecondsOfSecond", 0);

    /* Detect time-only base: hour present but year absent.  Output
     * shape mirrors input: time-only inputs return time-only maps. */
    bool input_has_date = (temporal_get_int_field(date_val, "year", -1) != -1);
    bool input_has_time = (temporal_get_int_field(date_val, "hour", -1) != -1);
    char *tz_in = NULL;
    {
        Datum tz_d = cypher_jsonb_get_field(date_val, "timezone");
        if (DatumGetPointer(tz_d) != NULL &&
            !cypher_jsonb_is_null_value(tz_d))
            tz_in = cypher_jsonb_to_cstring(tz_d);
    }

    int64 jdn;

    /* Step 1: years and months are calendar-aware (apply BEFORE day add
     * because months have variable length).  Cypher follows the convention
     * that adding 1 month to Jan 31 lands on Feb 28/29 — clamp the day. */
    year += dy;
    month += dm;
    while (month > 12) { month -= 12; year++; }
    while (month < 1)  { month += 12; year--; }

    /* Clamp day to month length to avoid invalid intermediate dates. */
    {
        static const int dim[] = {31,28,31,30,31,30,31,31,30,31,30,31};
        int last_day = dim[month - 1];
        if (month == 2 &&
            ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0))
            last_day = 29;
        if (day > last_day) day = last_day;
    }

    /* Step 2a: for date-only input, the duration's time portion
     * doesn't appear in the result, but any whole-day overflow from
     * h/m/s/nano carries into the date.  Temporal8 [1] fixture:
     * date(1984-10-11) + {hours:16.5 ...} ends up needing the
     * 33h 58m 13.5s overflow within the canonicalized duration to
     * push 1997-10-10 -> 1997-10-11; the symmetric subtract case
     * needs 1971-11-11 -> 1971-10-12, which requires truncation
     * toward zero (-33h carries -1 day, not -2). */
    if (!input_has_time)
    {
        int64 t_ns =
            (int64) dh   * 3600LL * 1000000000LL +
            (int64) dmin * 60LL   * 1000000000LL +
            (int64) ds   * 1000000000LL +
            dnano;
        int64 day_carry = t_ns / (86400LL * 1000000000LL);  /* C: truncate toward 0 */
        dd += (int) day_carry;
    }

    /* Step 2: add hours/minutes/seconds and nanos.  For date-only
     * input (no time component), the time portion's whole-day overflow
     * was added to dd above; the sub-day remainder is silently
     * truncated (the result is a Date, not a DateTime). */
    if (input_has_time)
    {
        second += ds;
        nano += dnano;
        if (nano >= 1000000000) { second += (int)(nano / 1000000000); nano %= 1000000000; }
        if (nano < 0)
        {
            int64 borrow = (-nano + 999999999) / 1000000000;
            nano += borrow * 1000000000;
            second -= (int) borrow;
        }
        minute += second / 60; second %= 60;
        if (second < 0) { second += 60; minute--; }
        hour += minute / 60; minute %= 60;
        if (minute < 0) { minute += 60; hour--; }
        {
            int day_carry = hour / 24;
            hour %= 24;
            if (hour < 0) { hour += 24; day_carry--; }
            dd += day_carry;
        }

        hour += dh;
        minute += dmin;
        minute += second / 60; second %= 60;
        if (second < 0) { second += 60; minute--; }
        hour += minute / 60; minute %= 60;
        if (minute < 0) { minute += 60; hour--; }
        {
            int day_carry = hour / 24;
            hour %= 24;
            if (hour < 0) { hour += 24; day_carry--; }
            dd += day_carry;
        }
    }
    /* Date-only input: zero out hours/minutes/seconds — they don't
     * affect the result. */

    /* Time-only input: skip the date-arithmetic; just wrap modulo 24h.
     * Cypher time + duration discards day overflow (the result stays
     * in [00:00, 24:00)). */
    if (!input_has_date && input_has_time)
    {
        int total_min = hour * 60 + minute;
        total_min = ((total_min % 1440) + 1440) % 1440;
        hour = total_min / 60;
        minute = total_min % 60;
        {
            const char *keys[5];
            Datum values[5];
            int n = 3;
            keys[0] = "hour";   values[0] = cypher_make_jsonb_int(hour);
            keys[1] = "minute"; values[1] = cypher_make_jsonb_int(minute);
            keys[2] = "second"; values[2] = cypher_make_jsonb_int(second);
            if (tz_in)
            {
                keys[n]   = "timezone";
                values[n] = cypher_make_jsonb_string(tz_in);
                n++;
            }
            if (nano > 0)
            {
                keys[n]   = "nanosecond";
                values[n] = cypher_make_jsonb_int((int) nano);
                n++;
            }
            if (tz_in) pfree(tz_in);
            return make_jsonb_map(keys, values, n);
        }
    }

    /* Now apply the day delta via Julian Day Numbers — this carries
     * properly across month and year boundaries. */
    jdn = ymd_to_jdn(year, month, day);
    jdn += dd;
    jdn_to_ymd(jdn, &year, &month, &day);

    /* Cypher rule: result type matches the base type, not the operands.
     * date + duration -> date (time portion truncated even when the
     * duration carried hours/minutes/seconds — the day-carry was
     * already applied above).  datetime + duration -> datetime,
     * preserving nanoseconds and timezone. */
    if (input_has_time)
    {
        Datum result = make_temporal_datetime_full(
                          year, month, day, hour, minute, second,
                          nano, tz_in);
        if (tz_in) pfree(tz_in);
        return result;
    }
    if (tz_in) pfree(tz_in);
    return make_temporal_date(year, month, day);
}

Datum
cypher_temporal_sub(Datum date_val, Datum dur_val)
{
    /* Build a negated duration map and dispatch to the add path so
     * all the sub-second / time-only / nano-carry handling lives in
     * one place.  Keys not read default to 0; keys present
     * become negated. */
    const char *neg_keys[7];
    Datum neg_vals[7];
    int n = 0;
    int v;
    int64 v64;
    Datum neg_dur;

    v = -temporal_get_int_field(dur_val, "years", 0);
    if (v != 0) { neg_keys[n] = "years";   neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v = -temporal_get_int_field(dur_val, "months", 0);
    if (v != 0) { neg_keys[n] = "months";  neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v = -temporal_get_int_field(dur_val, "days", 0);
    if (v != 0) { neg_keys[n] = "days";    neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v = -temporal_get_int_field(dur_val, "hours", 0);
    if (v != 0) { neg_keys[n] = "hours";   neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v = -temporal_get_int_field(dur_val, "minutes", 0);
    if (v != 0) { neg_keys[n] = "minutes"; neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v = -temporal_get_int_field(dur_val, "seconds", 0);
    if (v != 0) { neg_keys[n] = "seconds"; neg_vals[n] = cypher_make_jsonb_int(v); n++; }
    v64 = -(int64) temporal_get_int_field(dur_val, "nanosecondsOfSecond", 0);
    if (v64 != 0)
    {
        neg_keys[n] = "nanosecondsOfSecond";
        neg_vals[n] = cypher_make_jsonb_int((int) v64); n++;
    }
    /* Ensure cypher_temporal_is_duration sees at least one of
     * years/months/days — those are the only keys it inspects.  When
     * the input duration was time-only (just hours/minutes/seconds),
     * the negated map ends up without any of those, which would make
     * the next dispatch via temporal_add miscategorize it.  Insert a
     * harmless years=0. */
    {
        bool has_top = false;
        int i;
        for (i = 0; i < n; i++)
            if (strcmp(neg_keys[i], "years") == 0 ||
                strcmp(neg_keys[i], "months") == 0 ||
                strcmp(neg_keys[i], "days") == 0)
            { has_top = true; break; }
        if (!has_top)
        {
            neg_keys[n] = "years";
            neg_vals[n] = cypher_make_jsonb_int(0);
            n++;
        }
    }
    neg_dur = make_jsonb_map(neg_keys, neg_vals, n);
    return cypher_temporal_add(date_val, neg_dur);
}

/*
 * format(temporal, pattern) - format temporal value as string
 * Supports: yyyy, MM, dd, HH, mm, ss for date/datetime
 *           yyyy, MM, dd, HH, mm, ss for duration (years/months/days/hours/minutes/seconds)
 */
static Datum
func_format(Datum *args, bool *arg_nulls, int nargs)
{
    Jsonb *temporal_jb, *pattern_jb;
    char *pattern;
    StringInfoData result;
    int i, patlen;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    temporal_jb = DatumGetJsonbP(args[0]);
    if (!JsonContainerIsObject(&temporal_jb->root))
        return cypher_make_jsonb_null();

    pattern_jb = DatumGetJsonbP(args[1]);
    pattern = cypher_jsonb_to_cstring(args[1]);
    if (!pattern)
        return cypher_make_jsonb_null();
    (void)pattern_jb;

    patlen = strlen(pattern);
    initStringInfo(&result);

    for (i = 0; i < patlen; )
    {
        /* yyyy - 4-digit year */
        if (i + 3 < patlen && strncmp(pattern + i, "yyyy", 4) == 0)
        {
            /* Try "year" (date/datetime) then "years" (duration) */
            int val = temporal_get_int_field(args[0], "year", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "years", 0);
            appendStringInfo(&result, "%04d", val);
            i += 4;
        }
        /* MM - 2-digit month */
        else if (i + 1 < patlen && pattern[i] == 'M' && pattern[i+1] == 'M')
        {
            int val = temporal_get_int_field(args[0], "month", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "months", 0);
            appendStringInfo(&result, "%02d", val);
            i += 2;
        }
        /* dd - 2-digit day */
        else if (i + 1 < patlen && pattern[i] == 'd' && pattern[i+1] == 'd')
        {
            int val = temporal_get_int_field(args[0], "day", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "days", 0);
            appendStringInfo(&result, "%02d", val);
            i += 2;
        }
        /* HH - 2-digit hour */
        else if (i + 1 < patlen && pattern[i] == 'H' && pattern[i+1] == 'H')
        {
            int val = temporal_get_int_field(args[0], "hour", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "hours", 0);
            appendStringInfo(&result, "%02d", val);
            i += 2;
        }
        /* mm - 2-digit minute (only after a non-M context) */
        else if (i + 1 < patlen && pattern[i] == 'm' && pattern[i+1] == 'm')
        {
            int val = temporal_get_int_field(args[0], "minute", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "minutes", 0);
            appendStringInfo(&result, "%02d", val);
            i += 2;
        }
        /* ss - 2-digit second */
        else if (i + 1 < patlen && pattern[i] == 's' && pattern[i+1] == 's')
        {
            int val = temporal_get_int_field(args[0], "second", -999999);
            if (val == -999999)
                val = temporal_get_int_field(args[0], "seconds", 0);
            appendStringInfo(&result, "%02d", val);
            i += 2;
        }
        else
        {
            appendStringInfoChar(&result, pattern[i]);
            i++;
        }
    }

    pfree(pattern);

    {
        Datum ret = cypher_make_jsonb_string(result.data);
        pfree(result.data);
        return ret;
    }
}

/* ============================================================================
 * Path Functions: nodes(path), relationships(path)
 *
 * Path is a JSONB array: [node, edge, node, edge, node, ...]
 * nodes() returns even-indexed elements (0, 2, 4, ...)
 * relationships() returns odd-indexed elements (1, 3, 5, ...)
 * ============================================================================ */

/* Helper: extract alternating elements from a path JSONB array.
 * parity=0 → even-indexed (nodes), parity=1 → odd-indexed (relationships) */
static Datum
path_extract_alternating(Datum path_datum, int parity)
{
    Jsonb          *path_jb;
    JsonbContainer *root;
    int             total, i;
    Datum          *elems;
    int             elem_count = 0;

    path_jb = DatumGetJsonbP(path_datum);

    /* Single-node path wrapper: {"_path": [node, edge, node, ...]}.
     * Unwrap the inner array before extracting. */
    if (JsonContainerIsObject(&path_jb->root))
    {
        Datum inner = cypher_jsonb_get_field(path_datum, "_path");
        if (DatumGetPointer(inner) == NULL)
            return cypher_make_jsonb_null();
        path_jb = DatumGetJsonbP(inner);
    }

    if (!JsonContainerIsArray(&path_jb->root))
        return cypher_make_jsonb_null();

    root = &path_jb->root;
    total = JsonContainerSize(root);

    elems = palloc(((total / 2) + 1) * sizeof(Datum));

    for (i = parity; i < total; i += 2)
    {
        JsonbValue *jbv = getIthJsonbValueFromContainer(root, i);

        if (jbv == NULL)
        {
            elems[elem_count++] = cypher_make_jsonb_null();
        }
        else
        {
            elems[elem_count++] = JsonbPGetDatum(JsonbValueToJsonb(jbv));
        }
    }

    return make_jsonb_list(elems, elem_count);
}

/* nodes(path) -> list of nodes (even-indexed elements from path array) */
static Datum
func_nodes(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return path_extract_alternating(args[0], 0);
}

/* relationships(path) -> list of edges (odd-indexed elements from path array) */
static Datum
func_relationships(Datum *args, bool *arg_nulls, int nargs)
{
    if (nargs < 1 || arg_nulls[0])
        return cypher_make_jsonb_null();
    return path_extract_alternating(args[0], 1);
}

/* ============================================================================
 * Full-Text Search Functions
 *
 * Expose PostgreSQL's tsvector/tsquery FTS and pg_trgm fuzzy matching
 * as Cypher-accessible functions.
 * ============================================================================ */

/*
 * textSearch(text, query [, config]) -> boolean
 *
 * Full-text search using PostgreSQL's to_tsvector/plainto_tsquery.
 * Returns true if the text matches the search query.
 *   textSearch(n.title, 'graph database')
 *   textSearch(n.content, 'search & query', 'english')
 */
static Datum
func_text_search(Datum *args, bool *arg_nulls, int nargs)
{
    char *text;
    char *query;
    char *config = NULL;
    StringInfoData sql;
    int ret;
    bool isnull;
    bool result;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    text = cypher_jsonb_to_cstring(args[0]);
    query = cypher_jsonb_to_cstring(args[1]);

    if (text == NULL || query == NULL)
    {
        if (text) pfree(text);
        if (query) pfree(query);
        return cypher_make_jsonb_null();
    }

    if (nargs >= 3 && !arg_nulls[2])
        config = cypher_jsonb_to_cstring(args[2]);

    initStringInfo(&sql);
    if (config)
        appendStringInfo(&sql,
            "SELECT to_tsvector(%s, %s) @@ plainto_tsquery(%s, %s)",
            quote_literal_cstr(config),
            quote_literal_cstr(text),
            quote_literal_cstr(config),
            quote_literal_cstr(query));
    else
        appendStringInfo(&sql,
            "SELECT to_tsvector('english', %s) @@ plainto_tsquery('english', %s)",
            quote_literal_cstr(text),
            quote_literal_cstr(query));

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);
    pfree(text);
    pfree(query);
    if (config) pfree(config);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return cypher_make_jsonb_bool(false);

    result = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull)
        return cypher_make_jsonb_bool(false);

    return cypher_make_jsonb_bool(result);
}

/*
 * textSearchScore(text, query [, config]) -> float
 *
 * Returns ts_rank relevance score for the given text and query.
 *   textSearchScore(n.content, 'graph database')
 */
static Datum
func_text_search_score(Datum *args, bool *arg_nulls, int nargs)
{
    char *text;
    char *query;
    char *config = NULL;
    StringInfoData sql;
    int ret;
    bool isnull;
    float4 score;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    text = cypher_jsonb_to_cstring(args[0]);
    query = cypher_jsonb_to_cstring(args[1]);

    if (text == NULL || query == NULL)
    {
        if (text) pfree(text);
        if (query) pfree(query);
        return cypher_make_jsonb_null();
    }

    if (nargs >= 3 && !arg_nulls[2])
        config = cypher_jsonb_to_cstring(args[2]);

    initStringInfo(&sql);
    if (config)
        appendStringInfo(&sql,
            "SELECT ts_rank(to_tsvector(%s, %s), plainto_tsquery(%s, %s))",
            quote_literal_cstr(config),
            quote_literal_cstr(text),
            quote_literal_cstr(config),
            quote_literal_cstr(query));
    else
        appendStringInfo(&sql,
            "SELECT ts_rank(to_tsvector('english', %s), plainto_tsquery('english', %s))",
            quote_literal_cstr(text),
            quote_literal_cstr(query));

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);
    pfree(text);
    pfree(query);
    if (config) pfree(config);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return cypher_make_jsonb_float(0.0);

    score = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull)
        return cypher_make_jsonb_float(0.0);

    return cypher_make_jsonb_float4(score);
}

/*
 * fuzzyMatch(text, pattern [, threshold]) -> boolean
 *
 * Fuzzy string matching using pg_trgm similarity.
 * Returns true if similarity(text, pattern) >= threshold (default 0.3).
 *   fuzzyMatch(n.name, 'Alic')
 *   fuzzyMatch(n.name, 'Alic', 0.5)
 */
static Datum
func_fuzzy_match(Datum *args, bool *arg_nulls, int nargs)
{
    char *text;
    char *pattern;
    double threshold = 0.3;
    StringInfoData sql;
    int ret;
    bool isnull;
    float4 sim;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    text = cypher_jsonb_to_cstring(args[0]);
    pattern = cypher_jsonb_to_cstring(args[1]);

    if (text == NULL || pattern == NULL)
    {
        if (text) pfree(text);
        if (pattern) pfree(pattern);
        return cypher_make_jsonb_null();
    }

    if (nargs >= 3 && !arg_nulls[2])
        threshold = cypher_jsonb_to_float8(args[2]);

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT similarity(%s, %s)",
        quote_literal_cstr(text),
        quote_literal_cstr(pattern));

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);
    pfree(text);
    pfree(pattern);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return cypher_make_jsonb_bool(false);

    sim = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull)
        return cypher_make_jsonb_bool(false);

    return cypher_make_jsonb_bool((double) sim >= threshold);
}

/*
 * fuzzyScore(text, pattern) -> float
 *
 * Returns pg_trgm similarity score (0.0 to 1.0).
 *   fuzzyScore(n.name, 'Alic')
 */
static Datum
func_fuzzy_score(Datum *args, bool *arg_nulls, int nargs)
{
    char *text;
    char *pattern;
    StringInfoData sql;
    int ret;
    bool isnull;
    float4 sim;

    if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
        return cypher_make_jsonb_null();

    text = cypher_jsonb_to_cstring(args[0]);
    pattern = cypher_jsonb_to_cstring(args[1]);

    if (text == NULL || pattern == NULL)
    {
        if (text) pfree(text);
        if (pattern) pfree(pattern);
        return cypher_make_jsonb_null();
    }

    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT similarity(%s, %s)",
        quote_literal_cstr(text),
        quote_literal_cstr(pattern));

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);
    pfree(text);
    pfree(pattern);

    if (ret != SPI_OK_SELECT || SPI_processed == 0)
        return cypher_make_jsonb_float(0.0);

    sim = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[0],
                                        SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull)
        return cypher_make_jsonb_float(0.0);

    return cypher_make_jsonb_float4(sim);
}

/* ============================================================================
 * Function Dispatcher
 * ============================================================================ */

/* Lowercased registry of every built-in function name accepted by
 * cypher_call_func.  Used at analysis time to raise
 * SyntaxError:UnknownFunction when a query calls a name that the
 * dispatcher would otherwise only reject at runtime — and only when
 * the query happens to execute the call.  Sorted purely for grep-
 * ability; lookup is linear (~200 entries, called only on FUNC_CALL
 * AST nodes, fine in analysis time). */
static const char *cypher_builtin_func_names[] = {
    /* aggregates */
    "count", "sum", "avg", "min", "max", "collect",
    "stdev", "stdevp", "percentiledisc", "percentilecont",
    /* generated via grep — keep in sync with the strcmp(lower, ...)
     * dispatch entries below */
#include "cypher_func_names.inc"
#include "plexaridb.h"
    NULL
};

bool
cypher_func_is_known(const char *name)
{
    char lower[64];
    int i, len;
    const char **p;
    if (name == NULL)
        return false;
    len = strlen(name);
    if (len >= 64)
        return false;
    for (i = 0; i < len; i++)
        lower[i] = (name[i] >= 'A' && name[i] <= 'Z')
                    ? name[i] + ('a' - 'A')
                    : name[i];
    lower[len] = '\0';
    for (p = cypher_builtin_func_names; *p != NULL; p++)
        if (strcmp(lower, *p) == 0)
            return true;
    return false;
}

/* ============================================================================
 * The function policy
 *
 * An expression can reach SQL that writes: the APOC bridge below calls the
 * extension's apoc_* SQL functions by name, and a VOLATILE function writes
 * whatever the read-only SPI call around it says.  allowed_operations
 * classifies plan nodes; a function call in an expression is none, so the
 * bridge asks this policy before it calls anything.  The bridge is the one
 * route an expression takes into the extension's SQL functions: a user
 * function's body, an EXISTS or COUNT residual, a comprehension and a CASE
 * arm all evaluate their calls through cypher_call_func.
 *
 * What a function may do is decided from the function the call resolves
 * to (fn_policy_required_ops):
 *   - a reviewed family by name: apoc.create.node and its kin need CREATE,
 *     the property and label setters SET, the removers REMOVE,
 *     apoc.nodes.delete DELETE, apoc.nodes.link CREATE, apoc.atomic.* and
 *     apoc.refactor.normalizeAsBoolean SET; apoc.merge.* needs MERGE and SET
 *     (its on-match properties are a MERGE's ON MATCH SET), and the property
 *     renames SET and REMOVE (the old key goes, as a REMOVE would take it);
 *     the other refactors (labels, types, structure) fall to the catalog
 *     below: VOLATILE, so every write;
 *   - the functions that run SQL text (apoc.periodic.*, apoc.do.*) need
 *     every write: the text cannot be classified;
 *   - apoc.cypher.* and apoc.case run Cypher through pdb_cypher, whose
 *     statement is checked itself: they read;
 *   - a short reviewed list of VOLATILE functions that write nothing (a
 *     uuid, a random choice, the clock, a virtual node) reads;
 *   - any other VOLATILE function needs every write;
 *   - a C function reads only when it is on the reviewed list (PostgreSQL
 *     does not enforce a C function's volatility label); any other needs
 *     every write;
 *   - an IMMUTABLE or STABLE SQL or PL/pgSQL function reads (PostgreSQL
 *     refuses a write inside one; scripts/check-function-volatility.sh holds
 *     the labels honest: none calls a volatile function or runs EXECUTE).
 *
 * The decision is made on every call: plexaridb.allowed_operations is not
 * part of any cache key.  Only what PostgreSQL itself caches per function
 * (its volatility and language, in the syscache) is reused.
 * ============================================================================ */

typedef struct FnPolicyEntry
{
    const char *name;       /* proname, or a prefix when prefix is true */
    bool        prefix;
    uint32      ops;        /* CYP_PLAN_OP_* the function may perform */
} FnPolicyEntry;

/* First match wins: exact names before the prefixes that cover them. */
static const FnPolicyEntry fn_policy_table[] = {
    /* VOLATILE, and reviewed: they write nothing */
    {"apoc_create_uuid", false, 0},
    {"apoc_create_uuids", false, 0},
    {"apoc_create_uuidbase64", false, 0},
    {"apoc_create_vnode", false, 0},
    {"apoc_create_vedge", false, 0},
    {"apoc_coll_randomitem", false, 0},
    {"apoc_coll_randomitems", false, 0},
    {"apoc_coll_shuffle", false, 0},
    {"apoc_text_random", false, 0},
    {"apoc_date_currenttimestamp", false, 0},
    {"apoc_math_regr", false, 0},
    {"apoc_stats_degrees", false, 0},
    {"apoc_collapse_nodes", false, 0},     /* advances a sequence for virtual ids */
    /* Cypher run through pdb_cypher: the nested statement is checked */
    {"apoc_cypher_", true, 0},
    {"apoc_case", false, 0},
    /* writes, by family */
    {"apoc_create_node", false, CYP_PLAN_OP_CREATE},
    {"apoc_create_nodes", false, CYP_PLAN_OP_CREATE},
    {"apoc_create_relationship", false, CYP_PLAN_OP_CREATE},
    {"apoc_create_setproperty", false, CYP_PLAN_OP_SET},
    {"apoc_create_setproperties", false, CYP_PLAN_OP_SET},
    {"apoc_create_setrelproperty", false, CYP_PLAN_OP_SET},
    {"apoc_create_setrelproperties", false, CYP_PLAN_OP_SET},
    {"apoc_create_addlabels", false, CYP_PLAN_OP_SET},
    {"apoc_create_setlabels", false, CYP_PLAN_OP_SET},
    {"apoc_create_removeproperties", false, CYP_PLAN_OP_REMOVE},
    {"apoc_create_removerelproperties", false, CYP_PLAN_OP_REMOVE},
    {"apoc_create_removelabels", false, CYP_PLAN_OP_REMOVE},
    {"apoc_merge_", true, CYP_PLAN_OP_MERGE | CYP_PLAN_OP_SET},
    {"apoc_nodes_delete", false, CYP_PLAN_OP_DELETE},
    {"apoc_nodes_link", false, CYP_PLAN_OP_CREATE},
    {"apoc_atomic_", true, CYP_PLAN_OP_SET},
    {"apoc_refactor_rename_nodeproperty", false, CYP_PLAN_OP_SET | CYP_PLAN_OP_REMOVE},
    {"apoc_refactor_rename_typeproperty", false, CYP_PLAN_OP_SET | CYP_PLAN_OP_REMOVE},
    {"apoc_refactor_normalizeasboolean", false, CYP_PLAN_OP_SET},
    /* SQL text, which cannot be classified */
    {"apoc_periodic_", true, CYP_PLAN_OP_EVERY_WRITE},
    {"apoc_do_", true, CYP_PLAN_OP_EVERY_WRITE},
};

/* C functions reviewed to write nothing (their bodies only compute, or run
 * a read-only SELECT).  Any other C function needs every write. */
static const char *const fn_policy_c_reviewed[] = {
    "apoc_coll_flatten",
    "apoc_map_fromlists",
    "apoc_map_frompairs",
    "apoc_path_expand",
    "apoc_path_expandconfig",
    "apoc_path_subgraphnodes",
    /* the engine's scope parsers for the row-security policies */
    "pdb_scope_names",
    "pdb_scope_operations",
    "pdb_scope_unset",
};

/* A function's language, from its catalog row. */
static Oid
fn_policy_lang(Oid fnoid)
{
    HeapTuple   tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(fnoid));
    Oid         lang;

    if (!HeapTupleIsValid(tup))
        return InvalidOid;
    lang = ((Form_pg_proc) GETSTRUCT(tup))->prolang;
    ReleaseSysCache(tup);
    return lang;
}

/* The CYP_PLAN_OP_* a function may perform. */
static uint32
fn_policy_required_ops(Oid fnoid)
{
    char       *name = get_func_name(fnoid);
    int         i;
    uint32      ops = CYP_PLAN_OP_EVERY_WRITE;

    if (name == NULL)
        return CYP_PLAN_OP_EVERY_WRITE;
    for (i = 0; i < (int) lengthof(fn_policy_table); i++)
    {
        const FnPolicyEntry *e = &fn_policy_table[i];

        if (e->prefix ? strncmp(name, e->name, strlen(e->name)) == 0
                      : strcmp(name, e->name) == 0)
        {
            pfree(name);
            return e->ops;
        }
    }
    if (fn_policy_lang(fnoid) == ClanguageId)
    {
        for (i = 0; i < (int) lengthof(fn_policy_c_reviewed); i++)
            if (strcmp(name, fn_policy_c_reviewed[i]) == 0)
                ops = 0;
    }
    else if (func_volatile(fnoid) != PROVOLATILE_VOLATILE)
        ops = 0;
    pfree(name);
    return ops;
}

uint32
cypher_fn_policy_required_ops(Oid fnoid)
{
    return fn_policy_required_ops(fnoid);
}

/* The operations in ops, named for a message ("MERGE and SET"), or "every
 * write operation". */
static char *
fn_policy_op_names(uint32 ops)
{
    static const struct
    {
        uint32      op;
        const char *name;
    }           names[] = {
        {CYP_PLAN_OP_CREATE, "CREATE"},
        {CYP_PLAN_OP_MERGE, "MERGE"},
        {CYP_PLAN_OP_SET, "SET"},
        {CYP_PLAN_OP_REMOVE, "REMOVE"},
        {CYP_PLAN_OP_DELETE, "DELETE"},
    };
    StringInfoData buf;
    int         n = 0;
    int         i;

    if ((ops & CYP_PLAN_OP_EVERY_WRITE) == CYP_PLAN_OP_EVERY_WRITE)
        return pstrdup("every write operation");
    initStringInfo(&buf);
    for (i = 0; i < (int) lengthof(names); i++)
    {
        if ((ops & names[i].op) == 0)
            continue;
        if (n > 0)
            appendStringInfoString(&buf, " and ");
        appendStringInfoString(&buf, names[i].name);
        n++;
    }
    return buf.data;
}

/* Refuse a call to fnoid that allowed_operations does not allow. */
static void
fn_policy_check(Oid fnoid, const char *cypher_name)
{
    uint32      allowed;
    uint32      needs;

    if (!cypher_allowed_operations(&allowed))
        return;
    needs = fn_policy_required_ops(fnoid);
    if ((needs & ~allowed) == 0)
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("Cypher function %s not allowed", cypher_name),
             errdetail("It needs %s, and plexaridb.allowed_operations lacks %s.",
                       fn_policy_op_names(needs),
                       fn_policy_op_names(needs & ~allowed))));
}

/*
 * What a procedure CALL or the APOC bridge may run in a restricted session
 * (pdb_session_restricted).  The scope holds only where
 * the engine renders it; every other function reads the graph without it,
 * runs SQL text, or has not been reviewed, and is refused.  Built-in
 * clauses, functions and the db.* procedures never come here, and
 * apoc.node.degree / degree.in / degree.out, apoc.rel.startNode / endNode
 * and apoc.node.labels are answered inline under the scope
 * (func_apoc_scoped) before the bridge is reached.
 *
 * Nested Cypher: each runs its statement through pdb_cypher, whose context
 * is built from the same session settings and whose statement is checked
 * again.  Sorted (bsearch).
 */
static const char *const scope_nested_cypher[] = {
    "apoc_case", "apoc_cypher_doit", "apoc_cypher_run",
    "apoc_cypher_runfirstcolumnmany", "apoc_cypher_runfirstcolumnsingle",
    "apoc_cypher_runmany", "apoc_cypher_runmanyreadonly",
    "apoc_cypher_runschema", "apoc_cypher_runwrite",
    "pdb_cypher", "pdb_graph_table",
};

/*
 * Pure apoc functions, computed from their arguments alone: every overload
 * in the extension's schema is IMMUTABLE and not SECURITY DEFINER, and its
 * body, and every body it calls, names no relation and runs no dynamic
 * SQL.  check-cypher-sql-scope.sh holds each entry to that against the SQL
 * sources; the gate checks the catalog attributes of what it runs.  An
 * entry that stops being pure is refused, never run.  Sorted (bsearch).
 */
static const char *const scope_pure_apoc[] = {
    "apoc_any_properties", "apoc_any_property", "apoc_bitwise_op",
    "apoc_coll_avg", "apoc_coll_combinations", "apoc_coll_contains",
    "apoc_coll_containsall", "apoc_coll_containsallsorted",
    "apoc_coll_containsduplicates", "apoc_coll_containssorted",
    "apoc_coll_different", "apoc_coll_disjunction",
    "apoc_coll_dropduplicateneighbors", "apoc_coll_duplicates",
    "apoc_coll_duplicateswithcount", "apoc_coll_elements", "apoc_coll_fill",
    "apoc_coll_flatten", "apoc_coll_frequencies",
    "apoc_coll_frequenciesasmap", "apoc_coll_indexof", "apoc_coll_insertall",
    "apoc_coll_intersection", "apoc_coll_isequalcollection", "apoc_coll_max",
    "apoc_coll_min", "apoc_coll_occurrences", "apoc_coll_pairs",
    "apoc_coll_pairsmin", "apoc_coll_pairwithoffset", "apoc_coll_partition",
    "apoc_coll_removeall", "apoc_coll_reverse", "apoc_coll_runningtotal",
    "apoc_coll_set", "apoc_coll_sort", "apoc_coll_sortmaps",
    "apoc_coll_sortmulti", "apoc_coll_sorttext", "apoc_coll_split",
    "apoc_coll_stdev", "apoc_coll_subtract", "apoc_coll_sum",
    "apoc_coll_sumlongs", "apoc_coll_toset", "apoc_coll_union",
    "apoc_coll_unionall", "apoc_coll_zip", "apoc_coll_ziptorows",
    "apoc_convert_fromjsonlist", "apoc_convert_fromjsonmap",
    "apoc_convert_getjsonproperty", "apoc_convert_getjsonpropertymap",
    "apoc_convert_tojson", "apoc_convert_tolist", "apoc_convert_tomap",
    "apoc_convert_toset", "apoc_convert_tosortedjsonmap",
    "apoc_create_uuidbase64tohex", "apoc_create_uuidhextobase64",
    "apoc_data_url", "apoc_date_add", "apoc_date_convert",
    "apoc_date_convertformat", "apoc_date_field", "apoc_date_fields",
    "apoc_date_format", "apoc_date_fromiso8601", "apoc_date_parse",
    "apoc_date_toiso8601", "apoc_date_toyears", "apoc_hashing_fingerprint",
    "apoc_json_path", "apoc_map_clean", "apoc_map_flatten",
    "apoc_map_fromlists", "apoc_map_frompairs", "apoc_map_fromvalues",
    "apoc_map_get", "apoc_map_groupby", "apoc_map_groupbymulti",
    "apoc_map_keys", "apoc_map_merge", "apoc_map_mergelist", "apoc_map_mget",
    "apoc_map_removekey", "apoc_map_removekeys", "apoc_map_setentry",
    "apoc_map_setkey", "apoc_map_setlists", "apoc_map_setpairs",
    "apoc_map_setvalues", "apoc_map_sortedproperties", "apoc_map_submap",
    "apoc_map_unflatten", "apoc_map_updatetree", "apoc_map_values",
    "apoc_math_cosh", "apoc_math_coth", "apoc_math_csch", "apoc_math_maxbyte",
    "apoc_math_maxdouble", "apoc_math_maxint", "apoc_math_maxlong",
    "apoc_math_minbyte", "apoc_math_mindouble", "apoc_math_minint",
    "apoc_math_minlong", "apoc_math_round", "apoc_math_sech",
    "apoc_math_sigmoid", "apoc_math_sigmoidprime", "apoc_math_sinh",
    "apoc_math_tanh", "apoc_meta_cypher_istype", "apoc_meta_cypher_type",
    "apoc_meta_cypher_types", "apoc_meta_type", "apoc_node_id",
    "apoc_number_arabictoroman", "apoc_number_exact_add",
    "apoc_number_exact_div", "apoc_number_exact_mul", "apoc_number_exact_sub",
    "apoc_number_exact_toexact", "apoc_number_exact_tofloat",
    "apoc_number_exact_tointeger", "apoc_number_format", "apoc_number_parse",
    "apoc_number_parsefloat", "apoc_number_parseint",
    "apoc_number_romantoarabic", "apoc_rel_id", "apoc_scoring_existence",
    "apoc_scoring_pareto", "apoc_temporal_format",
    "apoc_temporal_formatduration", "apoc_temporal_tozonedtemporal",
    "apoc_text_base64decode", "apoc_text_base64encode",
    "apoc_text_base64urldecode", "apoc_text_base64urlencode",
    "apoc_text_bytecount", "apoc_text_bytes", "apoc_text_camelcase",
    "apoc_text_capitalize", "apoc_text_capitalizeall", "apoc_text_charat",
    "apoc_text_clean", "apoc_text_code", "apoc_text_comparecleaned",
    "apoc_text_decapitalize", "apoc_text_decapitalizeall",
    "apoc_text_doublemetaphone", "apoc_text_format", "apoc_text_fuzzymatch",
    "apoc_text_hammingdistance", "apoc_text_hexcharat", "apoc_text_hexvalue",
    "apoc_text_indexesof", "apoc_text_indexof", "apoc_text_isempty",
    "apoc_text_jarowinklerdistance", "apoc_text_join",
    "apoc_text_levenshteindistance", "apoc_text_levenshteinsimilarity",
    "apoc_text_lpad", "apoc_text_phonetic", "apoc_text_phoneticdelta",
    "apoc_text_regexgroups", "apoc_text_regreplace", "apoc_text_replace",
    "apoc_text_rpad", "apoc_text_slug", "apoc_text_snakecase",
    "apoc_text_sorensendicesimilarity", "apoc_text_split",
    "apoc_text_swapcase", "apoc_text_tocypher", "apoc_text_touppercase",
    "apoc_text_uppercamelcase", "apoc_text_urldecode", "apoc_text_urlencode",
    "apoc_util_md5", "apoc_util_sha1", "apoc_util_sha256", "apoc_util_sha384",
    "apoc_util_sha512", "apoc_util_validate", "apoc_util_validatepredicate",
    "apoc_version",
};

static bool
scope_list_has(const char *const *list, int n, const char *name)
{
    int         lo = 0;
    int         hi = n - 1;

    while (lo <= hi)
    {
        int         mid = (lo + hi) / 2;
        int         c = strcmp(name, list[mid]);

        if (c == 0)
            return true;
        if (c < 0)
            hi = mid - 1;
        else
            lo = mid + 1;
    }
    return false;
}

/* One function's catalog attributes: in the schema, IMMUTABLE, not
 * SECURITY DEFINER. */
static bool
scope_proc_pure(HeapTuple tup, Oid nsp)
{
    Form_pg_proc p = (Form_pg_proc) GETSTRUCT(tup);

    return p->pronamespace == nsp && p->provolatile == PROVOLATILE_IMMUTABLE &&
        !p->prosecdef;
}

/* The function the bridge resolved, or (fnoid invalid, a CALL that runs
 * the name) every overload of the name in the schema: pure by the catalog,
 * and at least one. */
static bool
scope_fn_pure(Oid nsp, const char *name, Oid fnoid)
{
    bool        pure = true;
    int         seen = 0;

    if (OidIsValid(fnoid))
    {
        HeapTuple   tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(fnoid));

        if (!HeapTupleIsValid(tup))
            return false;
        pure = scope_proc_pure(tup, nsp);
        ReleaseSysCache(tup);
        return pure;
    }
    {
        CatCList   *procs = SearchSysCacheList1(PROCNAMEARGSNSP,
                                                CStringGetDatum(name));
        int         k;

        for (k = 0; k < procs->n_members; k++)
        {
            HeapTuple   tup = &procs->members[k]->tuple;

            if (((Form_pg_proc) GETSTRUCT(tup))->pronamespace != nsp)
                continue;
            seen++;
            if (!scope_proc_pure(tup, nsp))
                pure = false;
        }
        ReleaseSysCacheList(procs);
    }
    return pure && seen > 0;
}

/* Where to go instead, by the refused function's family. */
static const char *
scope_refusal_hint(const char *sqlname)
{
    if (strstr(sqlname, "vector_search") != NULL ||
        strstr(sqlname, "ann_search") != NULL ||
        strstr(sqlname, "hybrid_search") != NULL ||
        strncmp(sqlname, "pdb_knn", 7) == 0)
        return "Rank in the statement instead: MATCH (n:Label) RETURN n "
            "ORDER BY cosineSimilarity(n.embedding, $q) DESC LIMIT k "
            "runs under the scope.";
    if (strncmp(sqlname, "apoc_meta", 9) == 0)
        return "db.labels(), db.relationshipTypes(), db.propertyKeys() and "
            "db.schema.visualization() answer under the scope.";
    if (strncmp(sqlname, "apoc_node", 9) == 0 ||
        strncmp(sqlname, "apoc_nodes", 10) == 0 ||
        strncmp(sqlname, "apoc_rel", 8) == 0 ||
        strncmp(sqlname, "apoc_neighbors", 14) == 0 ||
        strncmp(sqlname, "apoc_path", 9) == 0)
        return "Match the pattern instead: MATCH (n)-[r]-(m) reads under the "
            "scope.";
    return "In a restricted session, CALL and the apoc functions run the db.* "
        "procedures, nested Cypher (apoc.cypher.*, apoc.case), and functions "
        "computed from their arguments alone.";
}

/* cypher_exec.h */
void
cypher_scope_admit_function(const char *sqlname, Oid fnoid,
                            const char *cypher_name)
{
    Oid         nsp;

    if (!pdb_session_restricted())
        return;
    if (scope_list_has(scope_nested_cypher, lengthof(scope_nested_cypher),
                       sqlname))
        return;
    nsp = pdb_extension_namespace();
    if (OidIsValid(nsp) &&
        scope_list_has(scope_pure_apoc, lengthof(scope_pure_apoc), sqlname) &&
        scope_fn_pure(nsp, sqlname, fnoid))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("%s is not available in a restricted session", cypher_name),
             errdetail(PDB_RESTRICTED_DETAIL "  This function reads the graph "
                       "without the scope, runs SQL text or reaches the "
                       "session's state, or is not one computed from its "
                       "arguments alone."),
             errhint("%s", scope_refusal_hint(sqlname))));
}

/*
 * Graph readers a procedure CALL -- never the bridge -- may run in a
 * session confined by row security or an identity switch alone, with no
 * engine scope input: each reads as the caller, through SPI or a store
 * gate that refuses where a policy or a missing privilege applies, so it
 * reads exactly what the same SQL call would.  Under an engine scope
 * setting (tenant_id, allowed labels or types, an ACL predicate, the
 * user) it is refused as before: SQL applies none of them.
 *
 * Each entry pins the number of its overloads in the extension's schema;
 * the gate checks, at every call, that it finds exactly that many and that
 * each is a plain function (prokind 'f'), not SECURITY DEFINER, in C, SQL
 * or PL/pgSQL, with no setting but search_path.  The caller must hold
 * SELECT on every store source table.  check-restricted-procedures.sh
 * holds each entry's code, transitively, to reading as the caller: no
 * identity switch, no write, no SPI outside the graph tables, no store
 * read past its gate, no backend memory kept across calls, no unquoted
 * argument text in SQL.  The parallel loops of betweenness, closeness
 * and the typed triangle count poll for a cancel or a statement timeout,
 * so a tenant cannot start graph work no one can stop.  Sorted (bsearch).
 */
typedef struct ScopeReader
{
    const char *name;
    int         overloads;
} ScopeReader;

static const ScopeReader scope_rls_readers[] = {
    {"pdb_betweenness_centrality", 1},
    {"pdb_closeness_centrality", 1},
    {"pdb_clustering_coefficient", 1},
    {"pdb_connected_components", 1},
    {"pdb_global_clustering_coefficient", 1},
    {"pdb_node_triangle_count", 1},
    {"pdb_triangle_count", 1},
    {"pdb_triangle_count_typed", 1},
};

static int
scope_reader_cmp(const void *key, const void *elem)
{
    return strcmp((const char *) key, ((const ScopeReader *) elem)->name);
}

/* One overload: a plain function of the schema, not SECURITY DEFINER, in
 * C, SQL or PL/pgSQL, setting nothing but search_path. */
static bool
scope_reader_proc_ok(HeapTuple tup, Oid nsp, Oid plpgsql)
{
    Form_pg_proc p = (Form_pg_proc) GETSTRUCT(tup);
    bool        isnull;
    Datum       cfg;

    if (p->pronamespace != nsp || p->prokind != PROKIND_FUNCTION || p->prosecdef)
        return false;
    if (p->prolang != ClanguageId && p->prolang != SQLlanguageId &&
        (!OidIsValid(plpgsql) || p->prolang != plpgsql))
        return false;
    cfg = SysCacheGetAttr(PROCOID, tup, Anum_pg_proc_proconfig, &isnull);
    if (!isnull)
    {
        ArrayType  *arr = DatumGetArrayTypeP(cfg);
        Datum      *elems;
        bool       *nulls;
        int         n, i;

        deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT, &elems, &nulls, &n);
        for (i = 0; i < n; i++)
            if (nulls[i] ||
                strncmp(TextDatumGetCString(elems[i]), "search_path=", 12) != 0)
                return false;
    }
    return true;
}

/* A listed reader the caller may run here: no engine scope input, SELECT
 * on every store source table, and exactly the pinned overloads, each
 * plain. */
static bool
scope_reader_admitted(const char *sqlname)
{
    const ScopeReader *r;
    Oid         nsp;
    Oid         plpgsql;
    CatCList   *procs;
    int         k, seen = 0;
    bool        ok = true;

    r = bsearch(sqlname, scope_rls_readers, lengthof(scope_rls_readers),
                sizeof(ScopeReader), scope_reader_cmp);
    if (r == NULL || pdb_engine_scope_set())
        return false;
    for (k = 0; k < PDB_STORE_SOURCE_REL_COUNT; k++)
    {
        Oid         relid = pdb_relid(pdb_store_source_rels[k]);

        if (!OidIsValid(relid) ||
            pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)
            return false;
    }
    nsp = pdb_extension_namespace();
    if (!OidIsValid(nsp))
        return false;
    plpgsql = get_language_oid("plpgsql", true);
    procs = SearchSysCacheList1(PROCNAMEARGSNSP, CStringGetDatum(sqlname));
    for (k = 0; k < procs->n_members; k++)
    {
        HeapTuple   tup = &procs->members[k]->tuple;

        if (((Form_pg_proc) GETSTRUCT(tup))->pronamespace != nsp)
            continue;
        seen++;
        if (!scope_reader_proc_ok(tup, nsp, plpgsql))
            ok = false;
    }
    ReleaseSysCacheList(procs);
    return ok && seen == r->overloads;
}

/* cypher_exec.h: a procedure CALL's admission -- the readers above, then
 * whatever cypher_scope_admit_function admits. */
void
cypher_scope_admit_call(const char *sqlname, const char *cypher_name)
{
    if (!pdb_session_restricted())
        return;
    if (scope_reader_admitted(sqlname))
        return;
    cypher_scope_admit_function(sqlname, InvalidOid, cypher_name);
}

/* The SQL name a bridged apoc.* call maps to: dots to underscores, and an
 * identifier, or the call is no function of the extension's. */
static bool
fn_bridge_name(const char *lower, char *out, int outlen)
{
    int         ai;

    if (lower[0] < 'a' || lower[0] > 'z' || (int) strlen(lower) >= outlen)
        return false;
    for (ai = 0; lower[ai] != '\0'; ai++)
    {
        char        c = (lower[ai] == '.') ? '_' : lower[ai];

        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'))
            return false;
        out[ai] = c;
    }
    out[ai] = '\0';
    return true;
}

/* The type the bridge renders an argument as in a mode (see the modes in
 * cypher_call_func): a string literal is unknown until the call resolves,
 * as the parser types it; a number is int4, int8 or numeric by its text. */
static Oid
fn_bridge_arg_type(Datum arg, bool isnull, int mode)
{
    Jsonb      *jb;
    JsonbValue  sc;

    if (isnull || DatumGetPointer(arg) == NULL)
        return UNKNOWNOID;
    if (mode == 1)
        return JSONBOID;
    jb = DatumGetJsonbP(arg);
    if (!JB_ROOT_IS_SCALAR(jb))
    {
        if (mode == 2 && JsonContainerIsObject(&jb->root))
        {
            int64       ent_id;

            if (cypher_jsonb_get_field_int64(arg, PDB_KEY_SYS_ID, &ent_id))
                return INT8OID;
        }
        return JSONBOID;
    }
    JsonbExtractScalar(&jb->root, &sc);
    if (sc.type == jbvString)
        return UNKNOWNOID;
    if (mode == 3)
        return JSONBOID;
    if (sc.type == jbvBool)
        return BOOLOID;
    if (sc.type == jbvNumeric)
    {
        char       *num = DatumGetCString(DirectFunctionCall1(numeric_out,
                                          NumericGetDatum(sc.val.numeric)));
        Oid         t = NUMERICOID;

        if (strpbrk(num, ".eE") == NULL)
        {
            char       *end;
            long long   v;

            errno = 0;
            v = strtoll(num, &end, 10);
            if (errno == 0 && *end == '\0')
                t = (v >= PG_INT32_MIN && v <= PG_INT32_MAX) ? INT4OID : INT8OID;
        }
        pfree(num);
        return t;
    }
    return UNKNOWNOID;
}

/* The function of the extension's a bridged call resolves to in a mode, as
 * the parser would resolve the rendered call, or InvalidOid; *types gets
 * the parameter types the call is rendered with (each argument cast to
 * one), so the call runs exactly the function classified. */
static Oid
fn_bridge_resolve(const char *nspname, const char *fn_sql, Datum *args,
                  bool *arg_nulls, int nargs, int mode, Oid **types)
{
    Oid        *argtypes = palloc(sizeof(Oid) * Max(nargs, 1));
    List       *fargs = NIL;
    Oid         funcid, rettype, vatype;
    bool        retset;
    int         nvargs, i;
    Oid        *true_typeids = NULL;
    List       *argdefaults = NIL;
    FuncDetailCode fd;

    for (i = 0; i < nargs; i++)
    {
        argtypes[i] = fn_bridge_arg_type(args[i], arg_nulls[i], mode);
        fargs = lappend(fargs, makeNullConst(argtypes[i], -1, InvalidOid));
    }
    fd = func_get_detail(list_make2(makeString(pstrdup(nspname)),
                                    makeString(pstrdup(fn_sql))),
                         fargs, NIL, nargs, argtypes, true, true, false,
                         &funcid, &rettype, &retset, &nvargs, &vatype,
                         &true_typeids, &argdefaults);
    if (fd != FUNCDETAIL_NORMAL || nvargs > 0)
        return InvalidOid;
    *types = true_typeids;
    return funcid;
}

/* The id an apoc.node / apoc.rel function is given as a number; anything
 * else that is not a node or relationship value is a type error. */
static int64
apoc_scoped_number(const char *fn, Datum arg)
{
    Jsonb      *jb = DatumGetJsonbP(arg);

    if (JB_ROOT_IS_SCALAR(jb))
    {
        JsonbValue  sc;

        JsonbExtractScalar(&jb->root, &sc);
        if (sc.type == jbvNumeric)
            return DatumGetInt64(DirectFunctionCall1(numeric_int8,
                                                     NumericGetDatum(sc.val.numeric)));
    }
    ereport(ERROR,
            (errcode(ERRCODE_DATATYPE_MISMATCH),
             errmsg("TypeError: InvalidArgumentValue — "
                    "%s requires a NODE, a RELATIONSHIP or an id, got %s",
                    fn, cypher_jsonb_type_name(arg)),
             PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
    return 0;                   /* unreachable */
}

/* One end of the degree condition on the relationship row `e` for node
 * `id`: out (from), in (to) or both. */
static void
apoc_degree_end(StringInfo sql, int64 id, char dir)
{
    if (dir == '>')
        appendStringInfo(sql, "e.from_node = " INT64_FORMAT, id);
    else if (dir == '<')
        appendStringInfo(sql, "e.to_node = " INT64_FORMAT, id);
    else
        appendStringInfo(sql, "(e.from_node = " INT64_FORMAT
                         " OR e.to_node = " INT64_FORMAT ")", id, id);
}

/*
 * The degree condition: `types` as apoc.node.degree reads it -- "T", "T>"
 * (outgoing), "<T" (incoming), joined by '|'; a bare '>' or '<' is every
 * type that way -- or, for degree.in / degree.out (`fixed` '<' or '>'), one
 * type name.  Null or empty: every type, in `fixed`'s direction or both.
 */
static void
apoc_degree_cond(StringInfo sql, int64 id, const char *types, char fixed)
{
    const char *p = types;
    bool        first = true;

    if (types == NULL || types[0] == '\0')
    {
        apoc_degree_end(sql, id, fixed);
        return;
    }
    if (fixed != '\0')
    {
        char       *q = quote_literal_cstr(types);

        apoc_degree_end(sql, id, fixed);
        appendStringInfo(sql, " AND e.edge_type = %s", q);
        pfree(q);
        return;
    }
    appendStringInfoChar(sql, '(');
    for (;;)
    {
        const char *end = strchr(p, '|');
        int         len = end ? (int) (end - p) : (int) strlen(p);
        char        dir = '\0';
        char       *name;

        if (len > 0 && p[0] == '<')
        {
            dir = '<';
            p++;
            len--;
        }
        else if (len > 0 && p[len - 1] == '>')
        {
            dir = '>';
            len--;
        }
        if (!first)
            appendStringInfoString(sql, " OR ");
        first = false;
        appendStringInfoChar(sql, '(');
        apoc_degree_end(sql, id, dir);
        if (len > 0)
        {
            name = pnstrdup(p, len);
            appendStringInfo(sql, " AND e.edge_type = %s",
                             quote_literal_cstr(name));
            pfree(name);
        }
        appendStringInfoChar(sql, ')');
        if (end == NULL)
            break;
        p = end + 1;
    }
    appendStringInfoChar(sql, ')');
}

/*
 * apoc.node.degree / degree.in / degree.out, apoc.rel.startNode / endNode
 * and apoc.node.labels, answered over the rows the statement's scope
 * admits: the bridged SQL functions read every row of every graph.  Ahead
 * of a user function by the name and of the bridge.  False when `lower` is
 * none of them, or the argument count fits none (the bridge then finds
 * nothing either).
 */
static bool
func_apoc_scoped(const char *lower, const char *func_name, Datum *args,
                 bool *arg_nulls, int nargs, Datum *result)
{
    enum { DEGREE, START_NODE, END_NODE, LABELS } kind;
    char        fixed = '\0';
    CypherExecContext *ctx;
    StringInfoData sql;
    char       *types = NULL;
    int64       id;
    int         ret;

    if (strcmp(lower, "apoc.node.degree") == 0)
        kind = DEGREE;
    else if (strcmp(lower, "apoc.node.degree.in") == 0 ||
             strcmp(lower, "apoc.node.degreein") == 0)
    {
        kind = DEGREE;
        fixed = '<';
    }
    else if (strcmp(lower, "apoc.node.degree.out") == 0 ||
             strcmp(lower, "apoc.node.degreeout") == 0)
    {
        kind = DEGREE;
        fixed = '>';
    }
    else if (strcmp(lower, "apoc.rel.startnode") == 0)
        kind = START_NODE;
    else if (strcmp(lower, "apoc.rel.endnode") == 0)
        kind = END_NODE;
    else if (strcmp(lower, "apoc.node.labels") == 0)
        kind = LABELS;
    else
        return false;
    if (nargs < 1 || nargs > (kind == DEGREE ? 2 : 1))
        return false;

    ctx = func_scope_context(func_name);

    if (arg_nulls[0] || DatumGetPointer(args[0]) == NULL ||
        cypher_jsonb_is_null_value(args[0]))
    {
        *result = cypher_make_jsonb_null();
        return true;
    }
    /* A node or relationship value's id, or a number. */
    if (!cypher_jsonb_get_field_int64(args[0], PDB_KEY_SYS_ID, &id))
        id = apoc_scoped_number(func_name, args[0]);
    if (kind == DEGREE && nargs == 2 && !arg_nulls[1] &&
        DatumGetPointer(args[1]) != NULL && !cypher_jsonb_is_null_value(args[1]))
    {
        Jsonb      *tj = DatumGetJsonbP(args[1]);
        JsonbValue  sc;

        sc.type = jbvNull;
        if (JB_ROOT_IS_SCALAR(tj))
            JsonbExtractScalar(&tj->root, &sc);
        if (sc.type != jbvString)
            ereport(ERROR,
                    (errcode(ERRCODE_DATATYPE_MISMATCH),
                     errmsg("TypeError: InvalidArgumentValue — "
                            "%s takes the relationship types as a STRING, got %s",
                            func_name, cypher_jsonb_type_name(args[1])),
                     PDB_ERRDETAIL("PDB.TypeError.InvalidArgumentValue")));
        types = pnstrdup(sc.val.string.val, sc.val.string.len);
    }

    initStringInfo(&sql);
    if (kind == DEGREE)
    {
        appendStringInfoString(&sql, "SELECT count(*) FROM pdb_edges e WHERE ");
        apoc_degree_cond(&sql, id, types, fixed);
    }
    else if (kind == LABELS)
        appendStringInfo(&sql,
                         "SELECT COALESCE(to_jsonb(node_labels), '[]'::jsonb) "
                         "FROM pdb_nodes WHERE node_id = " INT64_FORMAT, id);
    else
        appendStringInfo(&sql, "SELECT e.%s FROM pdb_edges e WHERE e.edge_id = " INT64_FORMAT,
                         kind == START_NODE ? "from_node" : "to_node", id);
    if (ctx != NULL)
        cypher_scope_clause(&sql, kind == LABELS ? "pdb_nodes" : "e",
                            kind == LABELS ? PDB_SCOPE_NODE : PDB_SCOPE_EDGE, ctx);
    /* A relationship is in the graph only when both its ends are: unless
     * the junction fast path holds, a degree or an end read probes each
     * end with its membership and scope (cypher_hop_end_join_required). */
    if (ctx != NULL && kind != LABELS && cypher_hop_end_join_required())
    {
        appendStringInfoString(&sql,
            " AND EXISTS (SELECT 1 FROM pdb_nodes fe WHERE fe.node_id = e.from_node");
        cypher_scope_clause(&sql, "fe", PDB_SCOPE_NODE, ctx);
        appendStringInfoString(&sql,
            ") AND EXISTS (SELECT 1 FROM pdb_nodes te WHERE te.node_id = e.to_node");
        cypher_scope_clause(&sql, "te", PDB_SCOPE_NODE, ctx);
        appendStringInfoChar(&sql, ')');
    }

    ret = SPI_execute(sql.data, true, 1);
    pfree(sql.data);
    *result = cypher_make_jsonb_null();
    if (ret == SPI_OK_SELECT && SPI_processed == 1)
    {
        bool        isnull;
        Datum       d = SPI_getbinval(SPI_tuptable->vals[0],
                                      SPI_tuptable->tupdesc, 1, &isnull);

        if (!isnull)
            *result = (kind == LABELS)
                ? PointerGetDatum(DatumGetJsonbPCopy(d))
                : cypher_make_jsonb_int(DatumGetInt64(d));
    }
    if (SPI_tuptable)
        SPI_freetuptable(SPI_tuptable);
    if (types != NULL)
        pfree(types);
    return true;
}

Datum
cypher_call_func(const char *func_name, Datum *args, bool *arg_nulls,
                 int nargs, bool distinct)
{
    char lower[64];
    int i;
    int len;

    (void) distinct;  /* Used at aggregate level, not here */

    if (func_name == NULL)
        return cypher_make_jsonb_null();

    len = strlen(func_name);
    if (len >= 64)
        len = 63;

    for (i = 0; i < len; i++)
        lower[i] = tolower((unsigned char) func_name[i]);
    lower[len] = '\0';

    /* Node/edge functions */
    if (strcmp(lower, "id") == 0)
        return func_id(args, arg_nulls, nargs);
    if (strcmp(lower, "labels") == 0)
        return func_labels(args, arg_nulls, nargs);
    if (strcmp(lower, "label") == 0)
        return func_label(args, arg_nulls, nargs);
    if (strcmp(lower, "type") == 0)
        return func_type(args, arg_nulls, nargs);
    if (strcmp(lower, "exists") == 0)
        return func_exists(args, arg_nulls, nargs);
    if (strcmp(lower, "properties") == 0)
        return func_properties(args, arg_nulls, nargs);
    if (strcmp(lower, "keys") == 0)
        return func_keys(args, arg_nulls, nargs);
    if (strcmp(lower, "values") == 0)
        return func_values(args, arg_nulls, nargs);
    if (strcmp(lower, "startnode") == 0)
        return func_startnode(args, arg_nulls, nargs);
    if (strcmp(lower, "endnode") == 0)
        return func_endnode(args, arg_nulls, nargs);
    if (strcmp(lower, "elementid") == 0)
        return func_elementid(args, arg_nulls, nargs);

    /* Path functions */
    if (strcmp(lower, "nodes") == 0)
        return func_nodes(args, arg_nulls, nargs);
    if (strcmp(lower, "relationships") == 0 || strcmp(lower, "rels") == 0)
        return func_relationships(args, arg_nulls, nargs);

    /* String functions.  Cypher 5 also accepts "lower"/"upper"/"btrim"
     * as aliases of toLower/toUpper/trim for SQL/GQL compatibility. */
    if (strcmp(lower, "tolower") == 0 || strcmp(lower, "lower") == 0)
        return func_tolower(args, arg_nulls, nargs);
    if (strcmp(lower, "toupper") == 0 || strcmp(lower, "upper") == 0)
        return func_toupper(args, arg_nulls, nargs);
    if (strcmp(lower, "trim") == 0 || strcmp(lower, "btrim") == 0)
        return func_trim(args, arg_nulls, nargs);
    if (strcmp(lower, "tostring") == 0)
        return func_tostring(args, arg_nulls, nargs);
    if (strcmp(lower, "split") == 0)
        return func_split(args, arg_nulls, nargs);
    if (strcmp(lower, "substring") == 0)
        return func_substring(args, arg_nulls, nargs);
    if (strcmp(lower, "replace") == 0)
        return func_replace(args, arg_nulls, nargs);
    if (strcmp(lower, "left") == 0)
        return func_left(args, arg_nulls, nargs);
    if (strcmp(lower, "right") == 0)
        return func_right(args, arg_nulls, nargs);
    if (strcmp(lower, "ltrim") == 0)
        return func_ltrim(args, arg_nulls, nargs);
    if (strcmp(lower, "rtrim") == 0)
        return func_rtrim(args, arg_nulls, nargs);
    if (strcmp(lower, "reverse") == 0)
        return func_reverse(args, arg_nulls, nargs);

    /* Conversion functions */
    if (strcmp(lower, "tointeger") == 0)
        return func_tointeger(args, arg_nulls, nargs);
    if (strcmp(lower, "tofloat") == 0)
        return func_tofloat(args, arg_nulls, nargs);
    if (strcmp(lower, "toboolean") == 0)
        return func_toboolean(args, arg_nulls, nargs);
    if (strcmp(lower, "tointegerornull") == 0)
        return func_tointegerornull(args, arg_nulls, nargs);
    if (strcmp(lower, "tofloatornull") == 0)
        return func_tofloatornull(args, arg_nulls, nargs);
    if (strcmp(lower, "tobooleanornull") == 0)
        return func_tobooleanornull(args, arg_nulls, nargs);
    if (strcmp(lower, "todate") == 0)
        return func_date(args, arg_nulls, nargs);
    if (strcmp(lower, "todatetime") == 0)
        return func_datetime(args, arg_nulls, nargs);
    if (strcmp(lower, "toduration") == 0)
        return func_duration(args, arg_nulls, nargs);
    if (strcmp(lower, "tostringornull") == 0)
        return func_tostringornull(args, arg_nulls, nargs);
    if (strcmp(lower, "tobooleanlist") == 0)
        return func_tobooleanlist(args, arg_nulls, nargs);
    if (strcmp(lower, "tofloatlist") == 0)
        return func_tofloatlist(args, arg_nulls, nargs);
    if (strcmp(lower, "tointegerlist") == 0)
        return func_tointegerlist(args, arg_nulls, nargs);
    if (strcmp(lower, "tostringlist") == 0)
        return func_tostringlist(args, arg_nulls, nargs);

    /* Temporal format */
    if (strcmp(lower, "format") == 0)
        return func_format(args, arg_nulls, nargs);

    /* Collection functions */
    if (strcmp(lower, "size") == 0)
        return func_size(args, arg_nulls, nargs);
    if (strcmp(lower, "length") == 0)
        return func_length(args, arg_nulls, nargs);
    if (strcmp(lower, "path_length") == 0)
        return func_length(args, arg_nulls, nargs);
    if (strcmp(lower, "char_length") == 0 ||
        strcmp(lower, "character_length") == 0)
        return func_size(args, arg_nulls, nargs);
    if (strcmp(lower, "array_length") == 0)
        return func_length(args, arg_nulls, nargs);
    if (strcmp(lower, "head") == 0)
        return func_head(args, arg_nulls, nargs);
    if (strcmp(lower, "last") == 0)
        return func_last(args, arg_nulls, nargs);
    if (strcmp(lower, "tail") == 0)
        return func_tail(args, arg_nulls, nargs);
    if (strcmp(lower, "enumerate") == 0)
        return func_enumerate(args, arg_nulls, nargs);

    /* coll.* collection utility functions.  apoc.coll.* names are
     * accepted as APOC-compat aliases to the same implementations. */
    if (strcmp(lower, "coll.distinct") == 0 ||
        strcmp(lower, "apoc.coll.distinct") == 0)
        return func_coll_distinct(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.flatten") == 0 ||
        strcmp(lower, "apoc.coll.flatten") == 0)
        return func_coll_flatten(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.indexof") == 0 ||
        strcmp(lower, "apoc.coll.indexof") == 0)
        return func_coll_indexof(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.insert") == 0 ||
        strcmp(lower, "apoc.coll.insert") == 0)
        return func_coll_insert(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.max") == 0 ||
        strcmp(lower, "apoc.coll.max") == 0)
        return func_coll_max(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.min") == 0 ||
        strcmp(lower, "apoc.coll.min") == 0)
        return func_coll_min(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.remove") == 0 ||
        strcmp(lower, "apoc.coll.remove") == 0)
        return func_coll_remove(args, arg_nulls, nargs);
    if (strcmp(lower, "coll.sort") == 0 ||
        strcmp(lower, "apoc.coll.sort") == 0)
        return func_coll_sort(args, arg_nulls, nargs);

    /* apoc.coll.* — additional list utilities (zip / union / intersection /
     * subtract / contains / toSet / reverse / sum / avg).  All operate on
     * jsonb arrays. */
    if (strcmp(lower, "apoc.coll.contains") == 0 ||
        strcmp(lower, "coll.contains") == 0)
    {
        /* An element = value (see "Element equality" above); null for a
         * null value, as Cypher's IN answers it. */
        Jsonb *jb;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;
        char *needle;

        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
            return cypher_make_jsonb_bool(false);
        if (coll_value_is_null(args[1]))
            return cypher_make_jsonb_null();
        needle = coll_value_key(args[1]);
        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM && strcmp(coll_elem_key(&v), needle) == 0)
                return cypher_make_jsonb_bool(true);
        }
        return cypher_make_jsonb_bool(false);
    }
    if (strcmp(lower, "apoc.coll.toset") == 0 ||
        strcmp(lower, "coll.toset") == 0)
    {
        /* Equivalent to distinct */
        return func_coll_distinct(args, arg_nulls, nargs);
    }
    if (strcmp(lower, "apoc.coll.reverse") == 0 ||
        strcmp(lower, "coll.reverse") == 0)
    {
        Jsonb *jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        Datum *elems;
        int n_elems = 0, cap = 16, i;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
            return cypher_make_jsonb_null();
        elems = palloc(cap * sizeof(Datum));
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_ELEM)
                {
                    if (n_elems >= cap)
                    {
                        if (cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("list too large")));
                        cap *= 2;
                        elems = repalloc(elems, cap * sizeof(Datum));
                    }
                    elems[n_elems++] = JsonbPGetDatum(JsonbValueToJsonb(&v));
                }
            }
        }
        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        for (i = n_elems - 1; i >= 0; i--)
        {
            Jsonb *e = DatumGetJsonbP(elems[i]);
            JsonbValue ev;
            JsonbIterator *it2 = JsonbIteratorInit(&e->root);
            JsonbIteratorToken r;
            r = JsonbIteratorNext(&it2, &ev, true);
            if (r == WJB_VALUE || r == WJB_ELEM)
                pushJsonbValue(&state, WJB_ELEM, &ev);
            else if (ev.type == jbvArray || ev.type == jbvObject)
            {
                /* Container: re-serialize via JsonbValue */
                JsonbValue cv;
                cv.type = jbvBinary;
                cv.val.binary.data = &e->root;
                cv.val.binary.len  = VARSIZE_ANY_EXHDR(e);
                pushJsonbValue(&state, WJB_ELEM, &cv);
            }
        }
        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        pfree(elems);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
    if (strcmp(lower, "apoc.coll.sum") == 0 ||
        strcmp(lower, "coll.sum") == 0 ||
        strcmp(lower, "apoc.coll.avg") == 0 ||
        strcmp(lower, "coll.avg") == 0)
    {
        bool is_avg = (strcmp(lower, "apoc.coll.avg") == 0 ||
                       strcmp(lower, "coll.avg") == 0);
        Jsonb *jb;
        double sum = 0;
        int count = 0;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
            return cypher_make_jsonb_null();
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_ELEM && v.type == jbvNumeric)
                {
                    sum += cypher_numeric_to_float8(v.val.numeric);
                    count++;
                }
            }
        }
        if (is_avg)
        {
            if (count == 0) return cypher_make_jsonb_null();
            return cypher_make_jsonb_float(sum / count);
        }
        return cypher_make_jsonb_float(sum);
    }
    if (strcmp(lower, "apoc.coll.zip") == 0 ||
        strcmp(lower, "coll.zip") == 0)
    {
        /* zip([a,b,c], [1,2,3]) -> [[a,1],[b,2],[c,3]].  Truncates to the
         * shorter input. */
        Jsonb *a_jb, *b_jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        Datum *a_elems, *b_elems;
        int n_a = 0, n_b = 0, cap = 16, i, n_min;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        a_jb = DatumGetJsonbP(args[0]);
        b_jb = DatumGetJsonbP(args[1]);
        if (!JsonContainerIsArray(&a_jb->root) || JsonContainerIsScalar(&a_jb->root) ||
            !JsonContainerIsArray(&b_jb->root) || JsonContainerIsScalar(&b_jb->root))
            return cypher_make_jsonb_null();
        a_elems = palloc(cap * sizeof(Datum));
        b_elems = palloc(cap * sizeof(Datum));
        {
            JsonbIterator *it = JsonbIteratorInit(&a_jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                if (r == WJB_ELEM)
                {
                    if (n_a >= cap) {
                        if (cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("list too large")));
                        cap *= 2;
                        a_elems = repalloc(a_elems, cap * sizeof(Datum));
                        b_elems = repalloc(b_elems, cap * sizeof(Datum)); }
                    a_elems[n_a++] = JsonbPGetDatum(JsonbValueToJsonb(&v));
                }
            it = JsonbIteratorInit(&b_jb->root);
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                if (r == WJB_ELEM)
                {
                    if (n_b >= cap) {
                        if (cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("list too large")));
                        cap *= 2;
                        a_elems = repalloc(a_elems, cap * sizeof(Datum));
                        b_elems = repalloc(b_elems, cap * sizeof(Datum)); }
                    b_elems[n_b++] = JsonbPGetDatum(JsonbValueToJsonb(&v));
                }
        }
        n_min = (n_a < n_b) ? n_a : n_b;
        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        for (i = 0; i < n_min; i++)
        {
            JsonbValue cv;
            Jsonb *ea = DatumGetJsonbP(a_elems[i]);
            Jsonb *eb = DatumGetJsonbP(b_elems[i]);
            pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
            cv.type = jbvBinary;
            cv.val.binary.data = &ea->root;
            cv.val.binary.len  = VARSIZE_ANY_EXHDR(ea);
            pushJsonbValue(&state, WJB_ELEM, &cv);
            cv.val.binary.data = &eb->root;
            cv.val.binary.len  = VARSIZE_ANY_EXHDR(eb);
            pushJsonbValue(&state, WJB_ELEM, &cv);
            pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        }
        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        pfree(a_elems); pfree(b_elems);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
    if (strcmp(lower, "apoc.coll.union") == 0 ||
        strcmp(lower, "coll.union") == 0 ||
        strcmp(lower, "apoc.coll.intersection") == 0 ||
        strcmp(lower, "coll.intersection") == 0 ||
        strcmp(lower, "apoc.coll.subtract") == 0 ||
        strcmp(lower, "coll.subtract") == 0)
    {
        bool is_intersect = (strcmp(lower, "apoc.coll.intersection") == 0 ||
                             strcmp(lower, "coll.intersection") == 0);
        bool is_subtract = (strcmp(lower, "apoc.coll.subtract") == 0 ||
                            strcmp(lower, "coll.subtract") == 0);
        Jsonb *a_jb, *b_jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        a_jb = DatumGetJsonbP(args[0]);
        b_jb = DatumGetJsonbP(args[1]);
        if (!JsonContainerIsArray(&a_jb->root) || JsonContainerIsScalar(&a_jb->root) ||
            !JsonContainerIsArray(&b_jb->root) || JsonContainerIsScalar(&b_jb->root))
            return cypher_make_jsonb_null();
        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        {
            /* The first of each value of A (then of B, for union), under
             * the equivalence above; intersection and subtract keep those
             * of A whose value B holds, or does not. */
            HTAB *seen = coll_keyset_create();
            HTAB *in_b = (is_intersect || is_subtract) ? coll_keyset_of(b_jb) : NULL;
            JsonbIterator *it = JsonbIteratorInit(&a_jb->root);
            JsonbValue v;
            JsonbIteratorToken r;

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                char *key;

                if (r != WJB_ELEM)
                    continue;
                key = coll_elem_key(&v);
                if (in_b != NULL && coll_keyset_has(in_b, key) != is_intersect)
                    continue;
                if (coll_keyset_add(seen, key))
                    pushJsonbValue(&state, WJB_ELEM, &v);
            }
            if (in_b == NULL)
            {
                it = JsonbIteratorInit(&b_jb->root);
                while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
                {
                    if (r == WJB_ELEM && coll_keyset_add(seen, coll_elem_key(&v)))
                        pushJsonbValue(&state, WJB_ELEM, &v);
                }
            }
            else
                hash_destroy(in_b);
            hash_destroy(seen);
        }
        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    /* apoc.create.uuid() — generate a new UUID v4 (alias for randomUUID). */
    if (strcmp(lower, "apoc.create.uuid") == 0)
        return func_random_uuid(args, arg_nulls, nargs);

    /* apoc.convert.* — JSON conversion helpers */
    if (strcmp(lower, "apoc.convert.tojson") == 0)
    {
        char *txt;
        Datum result;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        txt = DatumGetCString(DirectFunctionCall1(jsonb_out, args[0]));
        result = cypher_make_jsonb_string(txt);
        pfree(txt);
        return result;
    }
    if (strcmp(lower, "apoc.convert.fromjson") == 0 ||
        strcmp(lower, "apoc.convert.fromjsonmap") == 0 ||
        strcmp(lower, "apoc.convert.fromjsonlist") == 0)
    {
        /* fromJson: parse any JSON (PlexariDB extension, not in upstream APOC).
         * fromJsonMap: parse JSON, must be an object — else null.
         * fromJsonList: parse JSON, must be an array — else null. */
        bool require_object = (strcmp(lower, "apoc.convert.fromjsonmap") == 0);
        bool require_array  = (strcmp(lower, "apoc.convert.fromjsonlist") == 0);
        char *txt;
        Datum result;
        MemoryContext json_cxt;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        txt = cypher_jsonb_to_cstring(args[0]);
        if (txt == NULL) return cypher_make_jsonb_null();
        result = cypher_make_jsonb_null();
        json_cxt = CurrentMemoryContext;
        PG_TRY();
        {
            Datum parsed = DirectFunctionCall1(jsonb_in, CStringGetDatum(txt));
            Jsonb *jb = DatumGetJsonbP(parsed);
            if (require_object && !JsonContainerIsObject(&jb->root))
                result = cypher_make_jsonb_null();
            else if (require_array &&
                     (!JsonContainerIsArray(&jb->root) ||
                      JsonContainerIsScalar(&jb->root)))
                result = cypher_make_jsonb_null();
            else
                result = parsed;
        }
        PG_CATCH();
        {
            ErrorData  *edata;

            /* out of the error's memory, which the flush resets, before
             * the null is made */
            MemoryContextSwitchTo(json_cxt);
            edata = CopyErrorData();
            FlushErrorState();
            if (pdb_error_never_swallowed(edata->sqlerrcode))
                ReThrowError(edata);
            FreeErrorData(edata);
            result = cypher_make_jsonb_null();
        }
        PG_END_TRY();
        pfree(txt);
        return result;
    }

    /* apoc.text.* — common APOC string helpers.  These are thin
     * wrappers over existing primitives where possible. */
    if (strcmp(lower, "apoc.text.join") == 0)
    {
        Jsonb *jb;
        char *sep;
        StringInfoData buf;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;
        bool first = true;
        Datum result;

        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsArray(&jb->root) ||
            JsonContainerIsScalar(&jb->root))
            return cypher_make_jsonb_null();
        sep = cypher_jsonb_to_cstring(args[1]);
        if (sep == NULL) sep = pstrdup("");

        initStringInfo(&buf);
        it = JsonbIteratorInit(&jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_ELEM)
            {
                Datum elem_d = JsonbPGetDatum(JsonbValueToJsonb(&v));
                char *txt = cypher_jsonb_to_cstring(elem_d);
                if (!first)
                    appendStringInfoString(&buf, sep);
                if (txt) { appendStringInfoString(&buf, txt); pfree(txt); }
                first = false;
            }
        }
        result = cypher_make_jsonb_string(buf.data);
        pfree(buf.data);
        pfree(sep);
        return result;
    }
    if (strcmp(lower, "apoc.text.lpad") == 0 ||
        strcmp(lower, "apoc.text.rpad") == 0)
    {
        char *str, *padchar = NULL;
        int target_len, cur_cp, pad_cp_len;
        bool is_left = (strcmp(lower, "apoc.text.lpad") == 0);
        StringInfoData buf;
        Datum result;

        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        str = cypher_jsonb_to_cstring(args[0]);
        if (str == NULL) return cypher_make_jsonb_null();
        target_len = (int) cypher_jsonb_to_float8(args[1]);
        if (nargs >= 3 && !arg_nulls[2])
            padchar = cypher_jsonb_to_cstring(args[2]);
        if (padchar == NULL || padchar[0] == '\0')
        {
            if (padchar) pfree(padchar);
            padchar = pstrdup(" ");
        }
        cur_cp = pg_mbstrlen(str);
        pad_cp_len = pg_mbstrlen(padchar);

        initStringInfo(&buf);
        if (cur_cp >= target_len)
        {
            int byte_len = pg_mbcharcliplen(str, strlen(str), target_len);
            appendBinaryStringInfo(&buf, str, byte_len);
        }
        else
        {
            int need = target_len - cur_cp;
            int i;
            if (is_left)
                for (i = 0; i < need; i++)
                    appendStringInfoString(&buf,
                        pad_cp_len > 0 ? padchar : " ");
            appendStringInfoString(&buf, str);
            if (!is_left)
                for (i = 0; i < need; i++)
                    appendStringInfoString(&buf,
                        pad_cp_len > 0 ? padchar : " ");
        }
        result = cypher_make_jsonb_string(buf.data);
        pfree(buf.data); pfree(str); pfree(padchar);
        return result;
    }
    if (strcmp(lower, "apoc.text.capitalize") == 0)
    {
        char *str, *up_first;
        int first_len;
        StringInfoData buf;
        Datum result;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        str = cypher_jsonb_to_cstring(args[0]);
        if (str == NULL) return cypher_make_jsonb_null();
        if (str[0] == '\0')
            return cypher_make_jsonb_string("");
        first_len = pg_mblen(str);
        up_first = str_toupper(str, first_len, DEFAULT_COLLATION_OID);
        initStringInfo(&buf);
        appendStringInfoString(&buf, up_first);
        appendStringInfoString(&buf, str + first_len);
        result = cypher_make_jsonb_string(buf.data);
        pfree(buf.data); pfree(up_first); pfree(str);
        return result;
    }
    if (strcmp(lower, "apoc.text.repeat") == 0)
    {
        char *str;
        int times, i;
        StringInfoData buf;
        Datum result;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        str = cypher_jsonb_to_cstring(args[0]);
        if (str == NULL) return cypher_make_jsonb_null();
        times = (int) cypher_jsonb_to_float8(args[1]);
        if (times < 0) times = 0;
        initStringInfo(&buf);
        for (i = 0; i < times; i++)
            appendStringInfoString(&buf, str);
        result = cypher_make_jsonb_string(buf.data);
        pfree(buf.data); pfree(str);
        return result;
    }
    if (strcmp(lower, "apoc.text.replace") == 0)
    {
        /* apoc.text.replace(text, regex, replacement) — regex replacement
         * with global flag.  Use SPI to invoke regexp_replace since
         * textregexreplace is not exported as a C symbol. */
        char *src, *pat, *repl;
        Datum result;
        if (nargs < 3 || arg_nulls[0] || arg_nulls[1] || arg_nulls[2])
            return cypher_make_jsonb_null();
        src = cypher_jsonb_to_cstring(args[0]);
        pat = cypher_jsonb_to_cstring(args[1]);
        repl = cypher_jsonb_to_cstring(args[2]);
        if (src == NULL || pat == NULL || repl == NULL)
        {
            if (src) pfree(src);
            if (pat) pfree(pat);
            if (repl) pfree(repl);
            return cypher_make_jsonb_null();
        }
        result = cypher_make_jsonb_null();
        {
            const char *sargs[3] = {src, pat, repl};
            Datum       out_d = apoc_text_sql_or_null(
                "SELECT regexp_replace($1, $2, $3, 'g')", 3, sargs);

            if (DatumGetPointer(out_d) != NULL)
            {
                char *out_str = TextDatumGetCString(out_d);

                result = cypher_make_jsonb_string(out_str);
                pfree(out_str);
            }
        }
        pfree(src); pfree(pat); pfree(repl);
        return result;
    }
    if (strcmp(lower, "apoc.text.indexof") == 0)
    {
        /* apoc.text.indexOf(text, lookup [, from=0 [, to=-1]]) — return 0-based
         * codepoint offset of first occurrence within [from, to), or -1 if not
         * found.  to=-1 means end of string.  Matches upstream APOC. */
        char *str, *needle;
        int from = 0;
        int to = -1;
        int idx;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        str = cypher_jsonb_to_cstring(args[0]);
        needle = cypher_jsonb_to_cstring(args[1]);
        if (str == NULL || needle == NULL)
        {
            if (str) pfree(str);
            if (needle) pfree(needle);
            return cypher_make_jsonb_null();
        }
        if (nargs >= 3 && !arg_nulls[2])
            from = (int) cypher_jsonb_to_float8(args[2]);
        if (nargs >= 4 && !arg_nulls[3])
            to = (int) cypher_jsonb_to_float8(args[3]);
        if (from < 0) from = 0;
        {
            /* Translate codepoint offsets → byte offsets. */
            int total_cp = pg_mbstrlen(str);
            int byte_from, byte_to;
            int effective_to = (to < 0 || to > total_cp) ? total_cp : to;
            char *found;
            if (from > total_cp || from >= effective_to)
            {
                pfree(str); pfree(needle);
                return cypher_make_jsonb_int(-1);
            }
            byte_from = (from > 0)
                ? pg_mbcharcliplen(str, strlen(str), from)
                : 0;
            byte_to = (effective_to >= total_cp)
                ? (int) strlen(str)
                : pg_mbcharcliplen(str, strlen(str), effective_to);
            {
                /* Search only within [byte_from, byte_to).  Build a temp
                 * NUL-terminated slice. */
                int slice_len = byte_to - byte_from;
                char *slice = palloc(slice_len + 1);
                int needle_len = (int) strlen(needle);
                memcpy(slice, str + byte_from, slice_len);
                slice[slice_len] = '\0';
                found = strstr(slice, needle);
                if (found == NULL ||
                    (int)(found - slice) + needle_len > slice_len)
                    idx = -1;
                else
                {
                    int found_byte = byte_from + (int)(found - slice);
                    idx = pg_mbstrlen_with_len(str, found_byte);
                }
                pfree(slice);
            }
        }
        pfree(str); pfree(needle);
        return cypher_make_jsonb_int(idx);
    }
    if (strcmp(lower, "apoc.text.distance") == 0)
    {
        /* Levenshtein edit distance between two strings (codepoint-based
         * via PG's contrib/fuzzystrmatch is not available here, so a
         * simple DP is implemented). */
        char *a, *b;
        int la, lb, i, j;
        int *prev, *cur;
        int dist;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        a = cypher_jsonb_to_cstring(args[0]);
        b = cypher_jsonb_to_cstring(args[1]);
        if (a == NULL || b == NULL)
        {
            if (a) pfree(a);
            if (b) pfree(b);
            return cypher_make_jsonb_null();
        }
        la = (int) strlen(a);
        lb = (int) strlen(b);
        if (la == 0) { dist = lb; pfree(a); pfree(b); return cypher_make_jsonb_int(dist); }
        if (lb == 0) { dist = la; pfree(a); pfree(b); return cypher_make_jsonb_int(dist); }
        prev = palloc((lb + 1) * sizeof(int));
        cur = palloc((lb + 1) * sizeof(int));
        for (j = 0; j <= lb; j++) prev[j] = j;
        for (i = 1; i <= la; i++)
        {
            cur[0] = i;
            for (j = 1; j <= lb; j++)
            {
                int del = prev[j] + 1;
                int ins = cur[j - 1] + 1;
                int sub = prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
                int m = del < ins ? del : ins;
                cur[j] = m < sub ? m : sub;
            }
            { int *t = prev; prev = cur; cur = t; }
        }
        dist = prev[lb];
        pfree(prev); pfree(cur); pfree(a); pfree(b);
        return cypher_make_jsonb_int(dist);
    }
    if (strcmp(lower, "apoc.text.regexgroups") == 0)
    {
        /* apoc.text.regexGroups(text, regex) -> list of lists of capture groups.
         * Use SPI to call array_to_json on each match, then concatenate into
         * a single JSON array string and parse the whole thing back to jsonb. */
        char *src, *pat;
        Datum result;
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        src = cypher_jsonb_to_cstring(args[0]);
        pat = cypher_jsonb_to_cstring(args[1]);
        if (src == NULL || pat == NULL)
        {
            if (src) pfree(src);
            if (pat) pfree(pat);
            return cypher_make_jsonb_null();
        }
        result = cypher_make_jsonb_null();
        {
            const char *sargs[2] = {src, pat};
            Datum       found = apoc_text_sql_or_null(
                "SELECT COALESCE(jsonb_agg(to_jsonb(m)), '[]'::jsonb) "
                "FROM regexp_matches($1, '(' || $2 || ')', 'g') AS m", 2, sargs);

            if (DatumGetPointer(found) != NULL)
                result = found;
        }
        pfree(src); pfree(pat);
        return result;
    }

    /* apoc.map.* */
    if (strcmp(lower, "apoc.map.merge") == 0)
    {
        Jsonb *a_jb, *b_jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        JsonbIterator *it;
        JsonbValue v;
        JsonbIteratorToken r;
        bool skip_a_value = false;

        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        a_jb = DatumGetJsonbP(args[0]);
        b_jb = DatumGetJsonbP(args[1]);
        if (!JsonContainerIsObject(&a_jb->root) ||
            !JsonContainerIsObject(&b_jb->root))
            return cypher_make_jsonb_null();

        pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
        /* Emit keys from a that are NOT overridden by b. */
        it = JsonbIteratorInit(&a_jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_KEY)
            {
                JsonbValue lookup;
                lookup.type = jbvString;
                lookup.val.string.val = v.val.string.val;
                lookup.val.string.len = v.val.string.len;
                if (findJsonbValueFromContainer(&b_jb->root,
                                                JB_FOBJECT, &lookup) != NULL)
                {
                    skip_a_value = true;
                    continue;
                }
                skip_a_value = false;
                pushJsonbValue(&state, WJB_KEY, &v);
            }
            else if (r == WJB_VALUE)
            {
                if (skip_a_value) { skip_a_value = false; continue; }
                pushJsonbValue(&state, WJB_VALUE, &v);
            }
        }
        /* Append all of b. */
        it = JsonbIteratorInit(&b_jb->root);
        while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            if (r == WJB_KEY || r == WJB_VALUE)
                pushJsonbValue(&state, r, &v);
        }
        result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
    if (strcmp(lower, "apoc.map.frompairs") == 0)
    {
        /* apoc.map.fromPairs([[k1,v1],[k2,v2],...]) -> {k1:v1, k2:v2} */
        Jsonb *jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsArray(&jb->root) || JsonContainerIsScalar(&jb->root))
            return cypher_make_jsonb_null();
        pushJsonbValue(&state, WJB_BEGIN_OBJECT, NULL);
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_ELEM && v.type == jbvBinary)
                {
                    JsonbContainer *pair = (JsonbContainer *) v.val.binary.data;
                    if (JsonContainerIsArray(pair) && !JsonContainerIsScalar(pair))
                    {
                        JsonbIterator *pit = JsonbIteratorInit(pair);
                        JsonbValue kv, vv;
                        JsonbIteratorToken pr;
                        bool got_k = false, got_v = false;
                        pr = JsonbIteratorNext(&pit, &kv, true); /* BEGIN_ARRAY */
                        if (pr == WJB_BEGIN_ARRAY)
                        {
                            pr = JsonbIteratorNext(&pit, &kv, true);
                            if (pr == WJB_ELEM) got_k = true;
                            pr = JsonbIteratorNext(&pit, &vv, true);
                            if (pr == WJB_ELEM) got_v = true;
                        }
                        if (got_k && got_v && kv.type == jbvString)
                        {
                            pushJsonbValue(&state, WJB_KEY, &kv);
                            pushJsonbValue(&state, WJB_VALUE, &vv);
                        }
                    }
                }
            }
        }
        result = pushJsonbValue(&state, WJB_END_OBJECT, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }
    if (strcmp(lower, "apoc.map.values") == 0)
    {
        /* apoc.map.values(map, keys = [], addNullsForMissing = false): the
         * values of the named keys in the keys' order, as APOC answers and
         * as the SQL form apoc_map_values does.  No keys answers an empty
         * list; a key the map lacks gives a null entry only when the flag
         * is true.  An engine key (pdb_is_engine_key) of a node or
         * relationship is not one of its properties.  Keys that are not a
         * list answer null; only a list's strings name keys. */
        Jsonb *map_jb, *keys_jb;
        JsonbParseState *state = NULL;
        JsonbValue *result;
        bool        entity;
        bool        add_nulls = false;

        if (nargs < 2 || arg_nulls[1])
            return DirectFunctionCall1(jsonb_in, CStringGetDatum("[]"));
        keys_jb = DatumGetJsonbP(args[1]);
        if (!JsonContainerIsArray(&keys_jb->root) ||
            JsonContainerIsScalar(&keys_jb->root))
            return cypher_make_jsonb_null();
        if (JsonContainerSize(&keys_jb->root) == 0)
            return DirectFunctionCall1(jsonb_in, CStringGetDatum("[]"));
        if (arg_nulls[0])
            return cypher_make_jsonb_null();
        map_jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsObject(&map_jb->root))
            return cypher_make_jsonb_null();
        if (nargs >= 3 && !arg_nulls[2])
        {
            Jsonb      *flag_jb = DatumGetJsonbP(args[2]);
            JsonbValue  fv;

            add_nulls = JB_ROOT_IS_SCALAR(flag_jb) &&
                JsonbExtractScalar(&flag_jb->root, &fv) &&
                fv.type == jbvBool && fv.val.boolean;
        }
        entity = (strcmp(cypher_jsonb_type_name(args[0]), "NODE") == 0 ||
                  strcmp(cypher_jsonb_type_name(args[0]), "RELATIONSHIP") == 0);
        pushJsonbValue(&state, WJB_BEGIN_ARRAY, NULL);
        {
            JsonbIterator *it = JsonbIteratorInit(&keys_jb->root);
            JsonbValue v;
            JsonbIteratorToken r;
            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_ELEM && v.type == jbvString)
                {
                    JsonbValue lookup;
                    JsonbValue *found;
                    lookup.type = jbvString;
                    lookup.val.string.val = v.val.string.val;
                    lookup.val.string.len = v.val.string.len;
                    found = (entity && pdb_is_engine_key(v.val.string.val,
                                                         v.val.string.len))
                        ? NULL
                        : findJsonbValueFromContainer(&map_jb->root,
                                                      JB_FOBJECT, &lookup);
                    if (found != NULL)
                        pushJsonbValue(&state, WJB_ELEM, found);
                    else if (add_nulls)
                    {
                        JsonbValue nv;
                        nv.type = jbvNull;
                        pushJsonbValue(&state, WJB_ELEM, &nv);
                    }
                }
            }
        }
        result = pushJsonbValue(&state, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    /* Utility functions */
    if (strcmp(lower, "coalesce") == 0)
        return func_coalesce(args, arg_nulls, nargs);
    if (strcmp(lower, "nullif") == 0)
        return func_nullif(args, arg_nulls, nargs);

    /* Graph functions */
    if (strcmp(lower, "shortestpath") == 0)
        return func_shortest_path(args, arg_nulls, nargs);

    /* Math functions */
    if (strcmp(lower, "abs") == 0)
        return func_abs(args, arg_nulls, nargs);
    if (strcmp(lower, "ceil") == 0 || strcmp(lower, "ceiling") == 0)
        return func_ceil(args, arg_nulls, nargs);
    if (strcmp(lower, "floor") == 0)
        return func_floor(args, arg_nulls, nargs);
    if (strcmp(lower, "round") == 0)
        return func_round(args, arg_nulls, nargs);
    if (strcmp(lower, "sqrt") == 0)
        return func_sqrt(args, arg_nulls, nargs);
    if (strcmp(lower, "pow") == 0 ||
        strcmp(lower, "power") == 0)
    {
        if (nargs < 2 || arg_nulls[0] || arg_nulls[1])
            return cypher_make_jsonb_null();
        return cypher_make_jsonb_float(
            pow(cypher_jsonb_to_float8(args[0]),
                cypher_jsonb_to_float8(args[1])));
    }
    if (strcmp(lower, "range") == 0)
        return func_range(args, arg_nulls, nargs);
    if (strcmp(lower, "log") == 0 || strcmp(lower, "ln") == 0)
        return func_log(args, arg_nulls, nargs);
    if (strcmp(lower, "log10") == 0)
        return func_log10(args, arg_nulls, nargs);
    if (strcmp(lower, "exp") == 0)
        return func_exp(args, arg_nulls, nargs);
    if (strcmp(lower, "sin") == 0)
        return func_sin(args, arg_nulls, nargs);
    if (strcmp(lower, "cos") == 0)
        return func_cos(args, arg_nulls, nargs);
    if (strcmp(lower, "tan") == 0)
        return func_tan(args, arg_nulls, nargs);
    if (strcmp(lower, "asin") == 0)
        return func_asin(args, arg_nulls, nargs);
    if (strcmp(lower, "acos") == 0)
        return func_acos(args, arg_nulls, nargs);
    if (strcmp(lower, "atan") == 0)
        return func_atan(args, arg_nulls, nargs);
    if (strcmp(lower, "atan2") == 0)
        return func_atan2(args, arg_nulls, nargs);
    if (strcmp(lower, "pi") == 0)
        return func_pi(args, arg_nulls, nargs);
    if (strcmp(lower, "e") == 0)
        return func_e(args, arg_nulls, nargs);
    if (strcmp(lower, "rand") == 0)
        return func_rand(args, arg_nulls, nargs);
    if (strcmp(lower, "sign") == 0)
        return func_sign(args, arg_nulls, nargs);
    if (strcmp(lower, "isnan") == 0)
        return func_isnan(args, arg_nulls, nargs);
    if (strcmp(lower, "haversin") == 0)
        return func_haversin(args, arg_nulls, nargs);
    if (strcmp(lower, "cosh") == 0)
        return func_cosh(args, arg_nulls, nargs);
    if (strcmp(lower, "sinh") == 0)
        return func_sinh(args, arg_nulls, nargs);
    if (strcmp(lower, "tanh") == 0)
        return func_tanh(args, arg_nulls, nargs);
    if (strcmp(lower, "cot") == 0)
        return func_cot(args, arg_nulls, nargs);
    if (strcmp(lower, "coth") == 0)
        return func_coth(args, arg_nulls, nargs);
    if (strcmp(lower, "degrees") == 0)
        return func_degrees(args, arg_nulls, nargs);
    if (strcmp(lower, "radians") == 0)
        return func_radians(args, arg_nulls, nargs);

    /* Vector/similarity functions */
    if (strcmp(lower, "cosinesimilarity") == 0)
        return func_cosine_similarity(args, arg_nulls, nargs);
    if (strcmp(lower, "euclideandistance") == 0)
        return func_euclidean_distance(args, arg_nulls, nargs);
    if (strcmp(lower, "dotproduct") == 0)
        return func_dot_product(args, arg_nulls, nargs);
    if (strcmp(lower, "l2norm") == 0)
        return func_l2_norm(args, arg_nulls, nargs);

    /* Full-text search functions */
    if (strcmp(lower, "textsearch") == 0)
        return func_text_search(args, arg_nulls, nargs);
    if (strcmp(lower, "textsearchscore") == 0)
        return func_text_search_score(args, arg_nulls, nargs);
    if (strcmp(lower, "fuzzymatch") == 0)
        return func_fuzzy_match(args, arg_nulls, nargs);
    if (strcmp(lower, "fuzzyscore") == 0)
        return func_fuzzy_score(args, arg_nulls, nargs);

    /* Geospatial functions */
    if (strcmp(lower, "point") == 0)
        return func_point(args, arg_nulls, nargs);
    if (strcmp(lower, "distance") == 0)
        return func_distance(args, arg_nulls, nargs);
    if (strcmp(lower, "point.distance") == 0)
        return func_distance(args, arg_nulls, nargs);
    if (strcmp(lower, "point.withinbbox") == 0)
        return func_point_within_bbox(args, arg_nulls, nargs);
    if (strcmp(lower, "point.withindistance") == 0)
        return func_point_within_distance(args, arg_nulls, nargs);
    if (strcmp(lower, "bearing") == 0)
        return func_bearing(args, arg_nulls, nargs);
    if (strcmp(lower, "togeojson") == 0)
        return func_togeojson(args, arg_nulls, nargs);
    if (strcmp(lower, "fromgeojson") == 0)
        return func_fromgeojson(args, arg_nulls, nargs);
    if (strcmp(lower, "geo.contains") == 0)
        return func_geo_contains(args, arg_nulls, nargs);
    if (strcmp(lower, "geo.intersects") == 0)
        return func_geo_intersects(args, arg_nulls, nargs);
    if (strcmp(lower, "geo.area") == 0)
        return func_geo_area(args, arg_nulls, nargs);
    if (strcmp(lower, "geo.centroid") == 0)
        return func_geo_centroid(args, arg_nulls, nargs);
    if (strcmp(lower, "geo.perimeter") == 0)
        return func_geo_perimeter(args, arg_nulls, nargs);

    /* Neo4j compatibility functions */
    if (strcmp(lower, "randomuuid") == 0)
        return func_random_uuid(args, arg_nulls, nargs);
    if (strcmp(lower, "char") == 0)
        return func_char(args, arg_nulls, nargs);
    if (strcmp(lower, "characterlength") == 0)
        return func_character_length(args, arg_nulls, nargs);
    if (strcmp(lower, "valuetype") == 0)
        return func_value_type(args, arg_nulls, nargs);
    if (strcmp(lower, "normalize") == 0)
        return func_normalize(args, arg_nulls, nargs);
    if (strcmp(lower, "timestamp") == 0)
        return func_timestamp(args, arg_nulls, nargs);
    if (strcmp(lower, "isempty") == 0)
        return func_isempty(args, arg_nulls, nargs);

    /* Temporal functions.  Cypher 5 / GQL provide several "clock"
     * variants on each instant type:
     *   X.realtime()    — current wall clock
     *   X.statement()   — fixed at statement start
     *   X.transaction() — fixed at transaction start
     * The executor does not track statement/transaction boundaries,
     * so all three behave like the bare X() (now) — close enough for
     * the common case where the caller just wants "the current time". */
    if (strcmp(lower, "date") == 0 ||
        strcmp(lower, "date.realtime") == 0 ||
        strcmp(lower, "date.statement") == 0 ||
        strcmp(lower, "date.transaction") == 0)
        return func_date(args, arg_nulls, nargs);
    if (strcmp(lower, "datetime") == 0 ||
        strcmp(lower, "datetime.realtime") == 0 ||
        strcmp(lower, "datetime.statement") == 0 ||
        strcmp(lower, "datetime.transaction") == 0)
        return func_datetime(args, arg_nulls, nargs);
    if (strcmp(lower, "localtime") == 0 ||
        strcmp(lower, "localtime.realtime") == 0 ||
        strcmp(lower, "localtime.statement") == 0 ||
        strcmp(lower, "localtime.transaction") == 0)
        return func_localtime(args, arg_nulls, nargs);
    if (strcmp(lower, "time") == 0 ||
        strcmp(lower, "time.realtime") == 0 ||
        strcmp(lower, "time.statement") == 0 ||
        strcmp(lower, "time.transaction") == 0)
        return func_time(args, arg_nulls, nargs);
    if (strcmp(lower, "localdatetime") == 0 ||
        strcmp(lower, "localdatetime.realtime") == 0 ||
        strcmp(lower, "localdatetime.statement") == 0 ||
        strcmp(lower, "localdatetime.transaction") == 0)
        return func_localdatetime(args, arg_nulls, nargs);
    if (strcmp(lower, "duration") == 0)
        return func_duration(args, arg_nulls, nargs);
    /* X.truncate(unit, temporal): the truncate impl is type-agnostic
     * (just zeroes time fields below the unit), so all four temporal
     * types share it. */
    /* X.truncate(unit, temporal [, override_map]).  Output type is
     * dictated by the function name: date.truncate ALWAYS returns a
     * date even when given a datetime input, datetime.truncate
     * always returns a datetime, etc. */
    if (strcmp(lower, "date.truncate") == 0)
        return func_date_truncate_impl(args, arg_nulls, nargs,
                                        TRUNC_OUT_DATE);
    if (strcmp(lower, "datetime.truncate") == 0)
        return func_date_truncate_impl(args, arg_nulls, nargs,
                                        TRUNC_OUT_DATETIME);
    if (strcmp(lower, "localdatetime.truncate") == 0)
        return func_date_truncate_impl(args, arg_nulls, nargs,
                                        TRUNC_OUT_LOCALDATETIME);
    if (strcmp(lower, "time.truncate") == 0)
        return func_date_truncate_impl(args, arg_nulls, nargs,
                                        TRUNC_OUT_TIME);
    if (strcmp(lower, "localtime.truncate") == 0)
        return func_date_truncate_impl(args, arg_nulls, nargs,
                                        TRUNC_OUT_LOCALTIME);
    if (strcmp(lower, "duration.between") == 0)
    {
        if (nargs >= 2 && !arg_nulls[0] && !arg_nulls[1])
            return cypher_temporal_date_diff(args[0], args[1]);
        return cypher_make_jsonb_null();
    }
    if (strcmp(lower, "datetime.fromepoch") == 0 ||
        strcmp(lower, "datetime.fromepochmillis") == 0)
    {
        /* datetime.fromEpoch(seconds [, nanos])
         * datetime.fromEpochMillis(millis)
         * Convert unix epoch to a datetime map.  Result is UTC ("Z"). */
        bool is_millis = (strcmp(lower, "datetime.fromepochmillis") == 0);
        int64 total_seconds;
        int64 nano = 0;
        int64 jdn;
        int year, month, day;
        int hour, minute, second;

        if (nargs < 1 || arg_nulls[0])
            return cypher_make_jsonb_null();
        if (is_millis)
        {
            int64 ms = cypher_jsonb_to_int64(args[0]);
            total_seconds = ms / 1000;
            nano = (ms % 1000) * 1000000;
            if (nano < 0) { nano += 1000000000; total_seconds--; }
        }
        else
        {
            total_seconds = cypher_jsonb_to_int64(args[0]);
            if (nargs >= 2 && !arg_nulls[1])
                nano = cypher_jsonb_to_int64(args[1]);
        }

        /* Unix epoch starts at JDN 2440588 (1970-01-01). */
        jdn = 2440588 + total_seconds / 86400;
        {
            int64 day_secs = total_seconds % 86400;
            if (day_secs < 0) { day_secs += 86400; jdn--; }
            hour = (int)(day_secs / 3600);
            minute = (int)((day_secs % 3600) / 60);
            second = (int)(day_secs % 60);
        }
        jdn_to_ymd(jdn, &year, &month, &day);
        return make_temporal_datetime_full(year, month, day,
                                            hour, minute, second,
                                            nano, "Z");
    }
    if (strcmp(lower, "duration.indays") == 0)
        return func_duration_indays(args, arg_nulls, nargs);
    if (strcmp(lower, "duration.inmonths") == 0)
        return func_duration_inmonths(args, arg_nulls, nargs);
    if (strcmp(lower, "duration.inseconds") == 0)
        return func_duration_inseconds(args, arg_nulls, nargs);

    /* Window functions: row_number, rank, dense_rank */
    if (strcmp(lower, "row_number") == 0 ||
        strcmp(lower, "rownumber") == 0)
    {
        if (window_ctx && window_ctx->window_active)
            return cypher_make_jsonb_int(window_ctx->window_row_number);
        return cypher_make_jsonb_null();
    }
    if (strcmp(lower, "rank") == 0)
    {
        if (window_ctx && window_ctx->window_active)
            return cypher_make_jsonb_int(window_ctx->window_rank);
        return cypher_make_jsonb_null();
    }
    if (strcmp(lower, "dense_rank") == 0 ||
        strcmp(lower, "denserank") == 0)
    {
        if (window_ctx && window_ctx->window_active)
            return cypher_make_jsonb_int(window_ctx->window_dense_rank);
        return cypher_make_jsonb_null();
    }

    /* List aggregate functions: avg/sum/min/max on a list argument.
     * e.g., avg([3,6,8,9]) → 6.5, sum([1,2,3]) → 6
     * When called with a single list argument, compute inline.
     * Otherwise, fall through to the aggregate error. */
    if (nargs == 1 && !arg_nulls[0])
    {
        Jsonb *test_jb = DatumGetJsonbP(args[0]);
        if (!JsonContainerIsScalar(&test_jb->root) &&
            JsonContainerIsArray(&test_jb->root))
        {
            if (strcmp(lower, "avg") == 0)
                return func_list_agg(args, arg_nulls, nargs, LIST_AGG_AVG);
            if (strcmp(lower, "sum") == 0)
                return func_list_agg(args, arg_nulls, nargs, LIST_AGG_SUM);
            if (strcmp(lower, "min") == 0)
                return func_list_agg(args, arg_nulls, nargs, LIST_AGG_MIN);
            if (strcmp(lower, "max") == 0)
                return func_list_agg(args, arg_nulls, nargs, LIST_AGG_MAX);
        }
    }

    /* Aggregate functions called in scalar context (e.g., inside list
     * comprehension) should raise an error, not silently return null.
     * Legitimate aggregates are handled by exec_aggregate, not here. */
    if (strcmp(lower, "count") == 0 ||
        strcmp(lower, "sum") == 0 ||
        strcmp(lower, "avg") == 0 ||
        strcmp(lower, "min") == 0 ||
        strcmp(lower, "max") == 0 ||
        strcmp(lower, "collect") == 0)
    {
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("SyntaxError: aggregate function '%s' cannot be used in scalar context", func_name)));
    }

    /* apoc.node.degree and its kin, under the statement's scope: ahead of a
     * user function by the name and of the bridge. */
    {
        Datum       scoped;

        if (func_apoc_scoped(lower, func_name, args, arg_nulls, nargs, &scoped))
            return scoped;
    }

    /* Try user-defined function lookup before erroring */
    {
        Datum udf_result;
        if (cypher_call_udf(func_name, args, arg_nulls, nargs, &udf_result))
            return udf_result;
    }

    /* Generic expression-position APOC bridge: any apoc.ns.fn(args) not
     * handled by the inline implementations above maps to the SQL function
     * apoc_ns_fn via SPI.  Argument rendering preserves Cypher types
     * (string -> text literal, number -> bare literal, bool -> bare,
     * list/map -> jsonb literal) so PostgreSQL's overload resolution picks
     * the registered signature; to_jsonb() canonicalizes the result.  On
     * any failure (no such function, cast mismatch) fall through to the
     * unknown-function error below. */
    if (strncmp(lower, "apoc.", 5) == 0 && strlen(lower) < 100)
    {
        char fn_sql[128];
        int ai;
        volatile int mode;
        volatile Datum bridge_result = (Datum) 0;
        volatile bool bridge_ok = false;
        Oid  nsp = pdb_extension_namespace();
        char *nspname;
        Oid  mode_fn[4];
        Oid *mode_types[4];
        bool resolved = false;

        /* The SQL name: dots to underscores, and an identifier -- any
         * other text (a quoted or backticked segment) names no function
         * of the extension's and never reaches SQL. */
        if (!OidIsValid(nsp) || !fn_bridge_name(lower, fn_sql, sizeof(fn_sql)))
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_FUNCTION),
                     errmsg("cypher: unknown function '%s'", func_name)));

        nspname = get_namespace_name(nsp);

        /* The function each rendering mode resolves to, in the extension's
         * schema alone, and the policy's verdict on each -- before any
         * runs, outside the loop's error handling, so a refusal reads as a
         * refusal. */
        for (mode = 0; mode < 4; mode++)
        {
            mode_types[mode] = NULL;
            mode_fn[mode] = fn_bridge_resolve(nspname, fn_sql, args, arg_nulls,
                                              nargs, mode, &mode_types[mode]);
            if (OidIsValid(mode_fn[mode]))
            {
                fn_policy_check(mode_fn[mode], func_name);
                /* What it may write, above; what it may read under a
                 * scope, here -- its own check, since the policy returns
                 * early while allowed_operations is unset. */
                cypher_scope_admit_function(fn_sql, mode_fn[mode], func_name);
                resolved = true;
            }
        }
        if (!resolved)
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_FUNCTION),
                     errmsg("cypher: unknown function '%s'", func_name)));

        for (mode = 0; mode < 4 && !bridge_ok; mode++)
        {
            StringInfoData q;
            StringInfoData a;

            if (!OidIsValid(mode_fn[mode]))
                continue;
            initStringInfo(&q);
            initStringInfo(&a);
            /* The schema-qualified name, each argument cast to the type of
             * the parameter it resolved to: the call runs the function the
             * policy classified. */
            appendStringInfo(&q, "SELECT to_jsonb(%s.%s(",
                             quote_identifier(nspname), quote_identifier(fn_sql));
            for (ai = 0; ai < nargs; ai++)
            {
                if (ai > 0)
                    appendStringInfoString(&q, ", ");
                resetStringInfo(&a);
                if (arg_nulls[ai] || DatumGetPointer(args[ai]) == NULL)
                    appendStringInfoString(&a, "NULL");
                else
                {
                    Jsonb *ajb = DatumGetJsonbP(args[ai]);

                    bool as_jsonb = (mode == 1);
                    if (mode == 3)
                    {
                        /* strings stay text; numbers/bools/containers
                         * render as jsonb — matches mixed signatures
                         * like apoc_map_setkey(jsonb, text, jsonb). */
                        bool is_string = false;
                        if (JB_ROOT_IS_SCALAR(ajb))
                        {
                            JsonbValue probe;
                            JsonbExtractScalar(&ajb->root, &probe);
                            is_string = (probe.type == jbvString);
                        }
                        as_jsonb = !is_string;
                    }
                    if (as_jsonb)
                    {
                        char *jtxt = DatumGetCString(DirectFunctionCall1(
                            jsonb_out, args[ai]));
                        char *qj = quote_literal_cstr(jtxt);
                        appendStringInfo(&a, "%s::jsonb", qj);
                        pfree(qj);
                        pfree(jtxt);
                        goto bridge_arg_done;
                    }

                    if (mode == 2 && !JB_ROOT_IS_SCALAR(ajb) &&
                        JsonContainerIsObject(&ajb->root))
                    {
                        int64 ent_id;
                        if (cypher_jsonb_get_field_int64(args[ai], PDB_KEY_SYS_ID,
                                                         &ent_id))
                        {
                            appendStringInfo(&a, "%ld::bigint",
                                             (long) ent_id);
                            goto bridge_arg_done;
                        }
                    }

                    if (JB_ROOT_IS_SCALAR(ajb))
                    {
                        JsonbValue sc;
                        JsonbExtractScalar(&ajb->root, &sc);
                        if (sc.type == jbvString)
                        {
                            char *txt = pnstrdup(sc.val.string.val,
                                                 sc.val.string.len);
                            char *qs = quote_literal_cstr(txt);
                            appendStringInfoString(&a, qs);
                            pfree(qs);
                            pfree(txt);
                        }
                        else if (sc.type == jbvNumeric)
                        {
                            char *num = DatumGetCString(DirectFunctionCall1(
                                numeric_out,
                                NumericGetDatum(sc.val.numeric)));
                            appendStringInfoString(&a, num);
                            pfree(num);
                        }
                        else if (sc.type == jbvBool)
                            appendStringInfoString(&a,
                                sc.val.boolean ? "true" : "false");
                        else
                            appendStringInfoString(&a, "NULL");
                    }
                    else
                    {
                        char *jtxt = DatumGetCString(DirectFunctionCall1(
                            jsonb_out, args[ai]));
                        char *qj = quote_literal_cstr(jtxt);
                        appendStringInfo(&a, "%s::jsonb", qj);
                        pfree(qj);
                        pfree(jtxt);
                    }
                }
bridge_arg_done:
                appendStringInfo(&q, "(%s)::%s", a.data,
                                 format_type_be(mode_types[mode][ai]));
            }
            appendStringInfoString(&q, "))");

            /* Each attempt runs in its own subtransaction: a failed
             * SPI_execute must be rolled back properly or it leaks
             * catalog cache references ("cache reference leak: cache
             * pg_type" warnings) — FlushErrorState alone is not a
             * recovery. */
            {
                MemoryContext oldcontext = CurrentMemoryContext;
                ResourceOwner oldowner = CurrentResourceOwner;

                BeginInternalSubTransaction(NULL);
                MemoryContextSwitchTo(oldcontext);
                PG_TRY();
                {
                    int spi_ret;
                    SPI_connect();
                    spi_ret = SPI_execute(q.data, true, 1);
                    if (spi_ret == SPI_OK_SELECT && SPI_processed > 0)
                    {
                        bool isn;
                        Datum jb_d = SPI_getbinval(SPI_tuptable->vals[0],
                                                   SPI_tuptable->tupdesc,
                                                   1, &isn);
                        /* Both results outlive SPI_finish: the null is
                         * made in the caller's context, as
                         * SPI_datumTransfer copies the value there. */
                        if (isn)
                        {
                            MemoryContext spi_ctx =
                                MemoryContextSwitchTo(oldcontext);

                            bridge_result = cypher_make_jsonb_null();
                            MemoryContextSwitchTo(spi_ctx);
                        }
                        else
                            bridge_result = SPI_datumTransfer(jb_d, false, -1);
                        bridge_ok = true;
                    }
                    SPI_finish();
                    ReleaseCurrentSubTransaction();
                    MemoryContextSwitchTo(oldcontext);
                    CurrentResourceOwner = oldowner;
                }
                PG_CATCH();
                {
                    ErrorData *edata;

                    MemoryContextSwitchTo(oldcontext);
                    edata = CopyErrorData();
                    FlushErrorState();
                    RollbackAndReleaseCurrentSubTransaction();
                    MemoryContextSwitchTo(oldcontext);
                    CurrentResourceOwner = oldowner;
                    bridge_ok = false;

                    /* a privilege refusal or a cancel is the answer, not a
                     * render mode that does not fit */
                    if (pdb_error_never_swallowed(edata->sqlerrcode))
                    {
                        pfree(q.data);
                        ReThrowError(edata);
                    }

                    /* Decide: try the next render mode, or surface this
                     * error?  A missing function (42883) means wrong
                     * signature — try the next mode.  A call-site
                     * coercion failure (no context frame, cursor inside
                     * the engine's SELECT: e.g. text literal failing
                     * the ::jsonb param coercion) also just means this
                     * render mode
                     * doesn't fit.  Anything raised INSIDE the function
                     * (context frame present) is the caller's answer —
                     * apoc.number.exact.add('abc','1') must surface the
                     * invalid-numeric error, not "unknown function". */
                    {
                        bool fn_missing =
                            (edata->sqlerrcode == ERRCODE_UNDEFINED_FUNCTION);
                        /* An error raised INSIDE the resolved function
                         * carries a function frame in its context
                         * ('SQL function "..."' / 'PL/pgSQL function ...');
                         * that error is the caller's answer and must
                         * surface.  Everything else (42883 wrong
                         * signature, call-site literal coercion like
                         * 'plain'::jsonb whose context is the JSON
                         * parser's) just means this render mode does not
                         * fit — try the next one. */
                        bool in_function =
                            (edata->context != NULL &&
                             strstr(edata->context, "function ") != NULL);

                        if (!fn_missing && in_function)
                        {
                            pfree(q.data);
                            ReThrowError(edata);
                        }
                    }
                    FreeErrorData(edata);
                }
                PG_END_TRY();
            }
            pfree(q.data);
            pfree(a.data);
        }

        if (bridge_ok)
            return bridge_result;
    }

    /* pdb_sql is a planner-side syntactic marker — it's "called" at runtime
     * only when the planner couldn't push it into a ScanNodes / Expand SQL
     * slot (e.g. VarExpand dst, multi-hop patterns the pushdown doesn't
     * cover).  Raise a clear error that names the unpushable shape
     * rather than the cryptic "unknown function". */
    if (pg_strcasecmp(func_name, "pdb_sql") == 0)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_sql() could not be pushed into the Cypher plan "
                        "and is not callable from a Filter at runtime"),
                 errdetail("The planner pushes pdb_sql(...) IN-subqueries into "
                           "ScanNodes (when LHS is `id(n)` or `n.<prop>` on a "
                           "scanned variable) or single-hop Expand (when LHS "
                           "references the destination of -[r:T]->). Other "
                           "positions — varlength expansion `-[*N..M]->`, "
                           "shortestPath / allShortestPaths destinations, and "
                           "RETURN-clause uses — are not yet pushable, so the "
                           "predicate falls through to the residual Filter "
                           "which has no way to execute SQL."),
                 errhint("Rewrite the query so the pdb_sql() IN-predicate "
                         "applies at a ScanNodes or single-hop Expand, e.g. "
                         "MATCH (a) WHERE id(a) IN pdb_sql(...) "
                         "MATCH (a)-[:KNOWS*1..2]->(b) RETURN ... — or use "
                         "a SQL subquery outside pdb_cypher().")));

    ereport(ERROR,
            (errcode(ERRCODE_UNDEFINED_FUNCTION),
             errmsg("cypher: unknown function '%s'", func_name)));
    return cypher_make_jsonb_null();  /* unreachable */
}

/* ============================================================================
 * Aggregation State Management
 * ============================================================================ */

/* True when a jsonb datum is a numeric scalar with no fractional part
 * textually (i.e. arrived as a Cypher INTEGER, not FLOAT). */
static bool
jsonb_datum_is_integer(Datum val)
{
    Jsonb *jb = DatumGetJsonbP(val);
    JsonbValue sc;
    char *txt;
    bool is_int;

    if (!JB_ROOT_IS_SCALAR(jb))
        return false;
    JsonbExtractScalar(&jb->root, &sc);
    if (sc.type != jbvNumeric)
        return false;
    txt = DatumGetCString(DirectFunctionCall1(numeric_out,
                                              NumericGetDatum(sc.val.numeric)));
    is_int = (strchr(txt, '.') == NULL && strchr(txt, 'e') == NULL &&
              strchr(txt, 'E') == NULL);
    pfree(txt);
    return is_int;
}

/* Build a jsonb array from an array of jsonb datums (collect-style). */
static Datum
agg_datums_to_jsonb_array(Datum *items, int n)
{
    JsonbParseState *ps = NULL;
    JsonbValue *result;
    int i;

    pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);
    for (i = 0; i < n; i++)
    {
        Jsonb      *elem = DatumGetJsonbP(items[i]);
        JsonbValue  scalar;

        if (JsonContainerIsScalar(&elem->root))
        {
            JsonbExtractScalar(&elem->root, &scalar);
            pushJsonbValue(&ps, WJB_ELEM, &scalar);
        }
        else
        {
            JsonbValue bval;
            bval.type = jbvBinary;
            bval.val.binary.data = &elem->root;
            bval.val.binary.len = VARSIZE(elem) - VARHDRSZ;
            pushJsonbValue(&ps, WJB_ELEM, &bval);
        }
    }
    result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
    return JsonbPGetDatum(JsonbValueToJsonb(result));
}

/* qsort comparator for double */
static int
agg_double_cmp(const void *a, const void *b)
{
    double da = *(const double *) a, db = *(const double *) b;
    return (da > db) - (da < db);
}

/* APOC nearest-rank percentile over a SORTED double array:
 * value at index ceil(p*n)-1, clamped. */
static double
agg_nearest_rank(const double *sorted, int n, double p)
{
    int idx = (int) ceil(p * n) - 1;
    if (idx < 0) idx = 0;
    if (idx >= n) idx = n - 1;
    return sorted[idx];
}

/* Read the percentile list captured for percentiles()/statistics();
 * falls back to APOC's default [0.5, 0.75, 0.9, 0.95, 0.99]. */
static int
agg_percentile_list(CypherAggState *state, double *out, int cap)
{
    static const double defaults[5] = {0.5, 0.75, 0.9, 0.95, 0.99};
    int n = 0;

    if (state->pct_list_set && DatumGetPointer(state->pct_list) != NULL)
    {
        Jsonb *jb = DatumGetJsonbP(state->pct_list);
        if (!JsonContainerIsScalar(&jb->root) &&
            JsonContainerIsArray(&jb->root))
        {
            JsonbIterator *it = JsonbIteratorInit(&jb->root);
            JsonbValue v;
            JsonbIteratorToken r;

            while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
            {
                if (r == WJB_ELEM && v.type == jbvNumeric && n < cap)
                    out[n++] = cypher_numeric_to_float8(v.val.numeric);
            }
            return n;
        }
    }
    for (n = 0; n < 5 && n < cap; n++)
        out[n] = defaults[n];
    return n;
}

void
cypher_agg_init(CypherAggState *state, const char *func_name)
{
    memset(state, 0, sizeof(CypherAggState));
    state->func_name = func_name;
    state->has_min = false;
    state->has_max = false;
    state->all_int = true;  /* flips to false on first non-int value */

    /* Pre-compute dispatch kind so the per-row accumulate loop avoids
     * 6+ strcmp() calls per row.  Names always arrive lowercase from
     * get_agg_func_name. */
    if (func_name == NULL)
        state->kind = CYPHER_AGG_UNKNOWN;
    else if (strcmp(func_name, "count") == 0)
        state->kind = CYPHER_AGG_COUNT;
    else if (strcmp(func_name, "sum") == 0)
        state->kind = CYPHER_AGG_SUM;
    else if (strcmp(func_name, "avg") == 0)
        state->kind = CYPHER_AGG_AVG;
    else if (strcmp(func_name, "min") == 0)
        state->kind = CYPHER_AGG_MIN;
    else if (strcmp(func_name, "max") == 0)
        state->kind = CYPHER_AGG_MAX;
    else if (strcmp(func_name, "stdev") == 0)
        state->kind = CYPHER_AGG_STDEV;
    else if (strcmp(func_name, "stdevp") == 0)
        state->kind = CYPHER_AGG_STDEVP;
    else if (strcmp(func_name, "percentilecont") == 0)
        state->kind = CYPHER_AGG_PERCENTILE_CONT;
    else if (strcmp(func_name, "percentiledisc") == 0)
        state->kind = CYPHER_AGG_PERCENTILE_DISC;
    else if (strcmp(func_name, "collect") == 0)
        state->kind = CYPHER_AGG_COLLECT;
    else if (strcmp(func_name, "apoc.agg.first") == 0)
        state->kind = CYPHER_AGG_APOC_FIRST;
    else if (strcmp(func_name, "apoc.agg.last") == 0)
        state->kind = CYPHER_AGG_APOC_LAST;
    else if (strcmp(func_name, "apoc.agg.nth") == 0)
        state->kind = CYPHER_AGG_APOC_NTH;
    else if (strcmp(func_name, "apoc.agg.slice") == 0)
        state->kind = CYPHER_AGG_APOC_SLICE;
    else if (strcmp(func_name, "apoc.agg.median") == 0)
        state->kind = CYPHER_AGG_APOC_MEDIAN;
    else if (strcmp(func_name, "apoc.agg.product") == 0)
        state->kind = CYPHER_AGG_APOC_PRODUCT;
    else if (strcmp(func_name, "apoc.agg.percentiles") == 0)
        state->kind = CYPHER_AGG_APOC_PERCENTILES;
    else if (strcmp(func_name, "apoc.agg.statistics") == 0)
        state->kind = CYPHER_AGG_APOC_STATISTICS;
    else if (strcmp(func_name, "apoc.agg.maxitems") == 0)
        state->kind = CYPHER_AGG_APOC_MAXITEMS;
    else if (strcmp(func_name, "apoc.agg.minitems") == 0)
        state->kind = CYPHER_AGG_APOC_MINITEMS;
    else
        state->kind = CYPHER_AGG_UNKNOWN;

    /* apoc.agg defaults: slice length unbounded, *Items unlimited group */
    state->agg_p2 = -1;
    state->agg_p1 = (state->kind == CYPHER_AGG_APOC_MAXITEMS ||
                     state->kind == CYPHER_AGG_APOC_MINITEMS) ? -1 : 0;
    state->prod_int = 1;
    state->prod = 1.0;
}

void
cypher_agg_set_percentile(CypherAggState *state, double pct)
{
    /* Cypher spec: percentileCont/percentileDisc require the
     * percentile to be in [0, 1].  Out-of-range values raise an
     * ArgumentError per TCK fixtures. */
    if (pct < 0.0 || pct > 1.0 || pct != pct)  /* NaN check via != */
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("ArgumentError: percentile must be in [0, 1], got %g",
                        pct),
                 PDB_ERRDETAIL("PDB.Argument.Numeric.OutOfRange")));
    state->percentile = pct;
    state->percentile_set = true;
}

/* Helper: deep-copy a JSONB datum with OOM size guard */
static Datum
copy_jsonb_datum(Datum val)
{
    Jsonb *jb = DatumGetJsonbP(val);
    Size   sz = VARSIZE(jb);
    Jsonb *copy;

    if (plexaridb_cypher_max_datum_size_mb > 0 &&
        sz > (Size) plexaridb_cypher_max_datum_size_mb * 1024UL * 1024UL)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("property value size (%zu MB) exceeds "
                        "plexaridb.cypher_max_datum_size_mb (%d MB)",
                        sz / (1024 * 1024),
                        plexaridb_cypher_max_datum_size_mb),
                 PDB_ERRDETAIL(PDB_ERR_LIMIT_DATUM_SIZE),
                 errhint("Reduce property size or increase "
                         "plexaridb.cypher_max_datum_size_mb.")));

    copy = (Jsonb *) palloc(sz);
    memcpy(copy, jb, sz);
    return JsonbPGetDatum(copy);
}

/*
 * Helper: check if a JSONB datum is a non-scalar array (i.e., a list).
 * Returns the Jsonb pointer if it is, NULL otherwise.
 */
static Jsonb *
jsonb_as_list(Datum val)
{
    Jsonb *jb = DatumGetJsonbP(val);
    if (!JsonContainerIsScalar(&jb->root) && JsonContainerIsArray(&jb->root))
        return jb;
    return NULL;
}

/*
 * Helper: expand a JSONB list and accumulate each element into the aggregate
 * state, calling cypher_agg_accumulate recursively for each element.
 */
static void
agg_accumulate_list(CypherAggState *state, Jsonb *jb)
{
    JsonbIterator  *it;
    JsonbValue      v;
    JsonbIteratorToken r;

    it = JsonbIteratorInit(&jb->root);
    while ((r = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        if (r != WJB_ELEM)
            continue;
        if (v.type == jbvNull)
            continue;  /* skip nulls like standard aggregation */
        cypher_agg_accumulate(state,
                              JsonbPGetDatum(JsonbValueToJsonb(&v)),
                              false);
    }
}

void
cypher_agg_accumulate(CypherAggState *state, Datum val, bool is_null)
{
    double dval;

    check_stack_depth();

    /* count always increments (count(*) includes nulls) */
    if (state->kind == CYPHER_AGG_COUNT)
    {
        if (!is_null)
            state->count++;
        return;
    }

    /* All other aggregates skip nulls */
    if (is_null)
        return;

    /* List expansion: avg/sum on a list argument expands elements.
     * e.g., avg([3,6,8,9]) → average of 3,6,8,9 = 6.5.
     * min/max compare lists element-wise per Cypher spec, so they
     * receive the list as a single value rather than expanding. */
    if (state->kind == CYPHER_AGG_SUM || state->kind == CYPHER_AGG_AVG)
    {
        Jsonb *list = jsonb_as_list(val);
        if (list)
        {
            agg_accumulate_list(state, list);
            return;
        }
    }

    switch (state->kind)
    {
    case CYPHER_AGG_SUM:
    case CYPHER_AGG_AVG:
        dval = cypher_jsonb_to_float8(val);
        state->sum += dval;
        /* Track integer-ness to preserve int output for sum() of
         * pure int values: TCK expects `sum([1,2,3])` -> 6, not 6.0.
         * An integer is read exactly (past 2^53 a double is another
         * integer) and the sum checked: an INTEGER sum past int64 is
         * an overflow.  A float (3.0 keeps its scale) makes it FLOAT. */
        if (state->all_int)
        {
            int64       iv;

            if (!cypher_jsonb_exact_int64(val, &iv))
                state->all_int = false;
            else if (pg_add_s64_overflow(state->sum_int, iv, &state->sum_int))
            {
                if (state->kind == CYPHER_AGG_SUM)
                    cypher_integer_overflow();
                state->all_int = false;
            }
        }
        state->count++;
        return;

    case CYPHER_AGG_STDEV:
    case CYPHER_AGG_STDEVP:
        dval = cypher_jsonb_to_float8(val);
        state->sum += dval;
        state->sum_sq += dval * dval;
        state->count++;
        return;

    case CYPHER_AGG_MIN:
        if (!state->has_min ||
            cypher_jsonb_compare(val, state->min_datum) < 0)
        {
            state->min_datum = copy_jsonb_datum(val);
            state->has_min = true;
        }
        state->count++;
        return;

    case CYPHER_AGG_MAX:
        if (!state->has_max ||
            cypher_jsonb_compare(val, state->max_datum) > 0)
        {
            state->max_datum = copy_jsonb_datum(val);
            state->has_max = true;
        }
        state->count++;
        return;

    case CYPHER_AGG_PERCENTILE_CONT:
    case CYPHER_AGG_PERCENTILE_DISC:
        /* Collect numeric values for percentile computation in finalize */
        dval = cypher_jsonb_to_float8(val);

        if (state->pct_count >= state->pct_cap)
        {
            double *new_arr;
            int new_cap = state->pct_cap == 0 ? 64 : state->pct_cap * 2;
            if (new_cap <= state->pct_cap)
                new_cap = state->pct_cap + 1024;
            new_arr = palloc(new_cap * sizeof(double));
            if (state->pct_values)
            {
                memcpy(new_arr, state->pct_values,
                       state->pct_count * sizeof(double));
                pfree(state->pct_values);
            }
            state->pct_values = new_arr;
            state->pct_cap = new_cap;
        }
        state->pct_values[state->pct_count++] = dval;
        state->count++;
        return;

    case CYPHER_AGG_APOC_FIRST:
        if (!state->has_first)
        {
            state->first_val = copy_jsonb_datum(val);
            state->has_first = true;
        }
        state->count++;
        return;

    case CYPHER_AGG_APOC_LAST:
        state->last_val = copy_jsonb_datum(val);
        state->has_last = true;
        state->count++;
        return;

    case CYPHER_AGG_APOC_MEDIAN:
        /* numeric stream, interpolated at finalize (percentileCont 0.5) */
        if (state->pct_count >= state->pct_cap)
        {
            state->pct_cap = (state->pct_cap == 0) ? 64 : state->pct_cap * 2;
            state->pct_values = state->pct_values
                ? repalloc(state->pct_values, state->pct_cap * sizeof(double))
                : palloc(state->pct_cap * sizeof(double));
        }
        state->pct_values[state->pct_count++] = cypher_jsonb_to_float8(val);
        state->count++;
        return;

    case CYPHER_AGG_APOC_PERCENTILES:
    case CYPHER_AGG_APOC_STATISTICS:
    {
        double dv = cypher_jsonb_to_float8(val);

        if (state->pct_count >= state->pct_cap)
        {
            state->pct_cap = (state->pct_cap == 0) ? 64 : state->pct_cap * 2;
            state->pct_values = state->pct_values
                ? repalloc(state->pct_values, state->pct_cap * sizeof(double))
                : palloc(state->pct_cap * sizeof(double));
        }
        state->pct_values[state->pct_count++] = dv;
        if (dv != floor(dv) || !jsonb_datum_is_integer(val))
            state->all_int = false;
        state->sum += dv;
        state->sum_sq += dv * dv;
        if (!state->has_min || dv < state->min_val)
        {
            state->min_val = dv;
            state->has_min = true;
        }
        if (!state->has_max || dv > state->max_val)
        {
            state->max_val = dv;
            state->has_max = true;
        }
        state->count++;
        return;
    }

    case CYPHER_AGG_APOC_PRODUCT:
    {
        double dv = cypher_jsonb_to_float8(val);

        if (state->all_int && jsonb_datum_is_integer(val))
        {
            int64 iv = cypher_float8_to_int64(dv);
            int64 res;
            if (__builtin_mul_overflow(state->prod_int, iv, &res))
            {
                state->all_int = false;
                state->prod = (double) state->prod_int * dv;
            }
            else
                state->prod_int = res;
        }
        else
        {
            if (state->all_int)
            {
                state->prod = (double) state->prod_int;
                state->all_int = false;
            }
            state->prod *= dv;
        }
        state->count++;
        return;
    }

    case CYPHER_AGG_APOC_NTH:
    case CYPHER_AGG_APOC_SLICE:
    case CYPHER_AGG_APOC_MAXITEMS:
    case CYPHER_AGG_APOC_MINITEMS:
        /* nth/slice keep every value; *Items receive a packed
         * [item, value] pair and keep items matching the running best. */
        if (state->kind == CYPHER_AGG_APOC_MAXITEMS ||
            state->kind == CYPHER_AGG_APOC_MINITEMS)
        {
            Jsonb *pair = DatumGetJsonbP(val);
            Datum  item, pval;
            JsonbValue *jv0, *jv1;
            int cmp;

            if (JsonContainerIsScalar(&pair->root) ||
                !JsonContainerIsArray(&pair->root))
                return;
            jv0 = getIthJsonbValueFromContainer(&pair->root, 0);
            jv1 = getIthJsonbValueFromContainer(&pair->root, 1);
            if (jv0 == NULL || jv1 == NULL || jv1->type == jbvNull)
                return;
            item = JsonbPGetDatum(JsonbValueToJsonb(jv0));
            pval = JsonbPGetDatum(JsonbValueToJsonb(jv1));

            if (state->has_best)
            {
                double a = cypher_jsonb_to_float8(pval);
                double b = cypher_jsonb_to_float8(state->best_val);
                cmp = (a > b) - (a < b);
            }
            else
                cmp = (state->kind == CYPHER_AGG_APOC_MAXITEMS) ? 1 : -1;

            if ((state->kind == CYPHER_AGG_APOC_MAXITEMS && cmp > 0) ||
                (state->kind == CYPHER_AGG_APOC_MINITEMS && cmp < 0))
            {
                state->best_val = copy_jsonb_datum(pval);
                state->has_best = true;
                state->collected_count = 0;  /* reset item list */
            }
            else if (cmp != 0)
                return;  /* worse than best — drop */

            if (state->agg_p1 >= 0 &&
                state->collected_count >= state->agg_p1)
                return;  /* groupLimit reached */
            val = item;
        }

        if (state->collected_count >= state->collected_cap)
        {
            state->collected_cap = (state->collected_cap == 0)
                ? 64 : state->collected_cap * 2;
            state->collected = state->collected
                ? repalloc(state->collected,
                           state->collected_cap * sizeof(Datum))
                : palloc(state->collected_cap * sizeof(Datum));
        }
        state->collected[state->collected_count++] = copy_jsonb_datum(val);
        state->count++;
        return;

    case CYPHER_AGG_COLLECT:
    {
        /* Bounds check against max list size GUC */
        if (plexaridb_cypher_max_list_size > 0 &&
            state->collected_count >= plexaridb_cypher_max_list_size)
        {
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("collect() result exceeds maximum list size (%d)",
                            plexaridb_cypher_max_list_size),
                     errhint("Increase plexaridb.cypher_max_list_size or add a LIMIT clause.")));
        }

        /* Memory-byte guard: every 1024 elements, check total context usage */
        if ((state->collected_count & 0x3FF) == 0 &&
            state->collected_count > 0)
        {
            int  budget_mb = pdb_effective_memory_budget_mb();
            Size mem_used = MemoryContextMemAllocated(CurrentMemoryContext, true);
            Size mem_limit = (Size) budget_mb * 1024UL * 1024UL;

            if (mem_used > mem_limit)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("collect() memory usage (%zu MB) exceeds "
                                "the memory budget (%d MB)",
                                mem_used / (1024 * 1024), budget_mb),
                         errhint("Add LIMIT or use WITH to reduce cardinality. "
                                 "The budget is plexaridb.max_memory_mb, or "
                                 "auto-detected when 0.")));
        }

        if (state->collected_count >= state->collected_cap)
        {
            Datum *old_arr = state->collected;
            Datum *new_arr;
            int new_cap = state->collected_cap == 0 ? 16
                          : state->collected_cap * 2;
            /* Guard against integer overflow on capacity doubling */
            if (new_cap <= state->collected_cap)
                new_cap = state->collected_cap + 1024;
            new_arr = palloc(new_cap * sizeof(Datum));
            if (old_arr)
            {
                memcpy(new_arr, old_arr,
                       state->collected_count * sizeof(Datum));
                pfree(old_arr);
            }
            state->collected = new_arr;
            state->collected_cap = new_cap;
        }
        /* Copy the JSONB datum with per-element size guard */
        {
            Jsonb *jb = DatumGetJsonbP(val);
            Size   sz = VARSIZE(jb);

            if (plexaridb_cypher_max_datum_size_mb > 0 &&
                sz > (Size) plexaridb_cypher_max_datum_size_mb * 1024UL * 1024UL)
                ereport(ERROR,
                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                         errmsg("collect(): element size (%zu MB) exceeds "
                                "plexaridb.cypher_max_datum_size_mb (%d MB)",
                                sz / (1024 * 1024),
                                plexaridb_cypher_max_datum_size_mb),
                         PDB_ERRDETAIL(PDB_ERR_LIMIT_DATUM_SIZE),
                         errhint("Filter large properties before collect() or "
                                 "increase plexaridb.cypher_max_datum_size_mb.")));

            {
                Jsonb *copy = (Jsonb *) palloc(sz);
                memcpy(copy, jb, sz);
                state->collected[state->collected_count++] = JsonbPGetDatum(copy);
            }
        }
        return;
    }   /* end CYPHER_AGG_COLLECT case */

    case CYPHER_AGG_COUNT:
    case CYPHER_AGG_UNKNOWN:
    default:
        return;
    }
}

/* qsort comparator for double values (percentile computation) */
static int
cypher_double_cmp(const void *a, const void *b)
{
    double da = *(const double *) a;
    double db = *(const double *) b;
    if (da < db) return -1;
    if (da > db) return 1;
    return 0;
}

Datum
cypher_agg_finalize(CypherAggState *state)
{
    if (strcmp(state->func_name, "count") == 0)
        return cypher_make_jsonb_int(state->count);

    if (strcmp(state->func_name, "sum") == 0)
    {
        if (state->count == 0)
            return cypher_make_jsonb_int(0);
        /* If every accumulated value was an integer, return an
         * integer; otherwise return a float.  TCK fixtures rely on
         * `sum([1,2,3])` -> 6 (int), not 6.0 (float). */
        if (state->all_int)
            return cypher_make_jsonb_int(state->sum_int);
        return cypher_make_jsonb_float(state->sum);
    }

    if (strcmp(state->func_name, "avg") == 0)
    {
        if (state->count == 0)
            return cypher_make_jsonb_null();
        return cypher_make_jsonb_float(state->sum / state->count);
    }

    if (strcmp(state->func_name, "min") == 0)
    {
        if (!state->has_min)
            return cypher_make_jsonb_null();
        return state->min_datum;
    }

    if (strcmp(state->func_name, "max") == 0)
    {
        if (!state->has_max)
            return cypher_make_jsonb_null();
        return state->max_datum;
    }

    if (strcmp(state->func_name, "stdev") == 0)
    {
        /* Sample standard deviation (N-1 denominator) */
        if (state->count < 2)
            return cypher_make_jsonb_float(0.0);
        {
            double mean = state->sum / state->count;
            double variance = (state->sum_sq - state->count * mean * mean)
                              / (state->count - 1);
            if (variance < 0.0) variance = 0.0;  /* guard floating-point */
            return cypher_make_jsonb_float(sqrt(variance));
        }
    }

    if (strcmp(state->func_name, "stdevp") == 0)
    {
        /* Population standard deviation (N denominator) */
        if (state->count == 0)
            return cypher_make_jsonb_float(0.0);
        {
            double mean = state->sum / state->count;
            double variance = (state->sum_sq / state->count) - mean * mean;
            if (variance < 0.0) variance = 0.0;
            return cypher_make_jsonb_float(sqrt(variance));
        }
    }

    if (strcmp(state->func_name, "percentilecont") == 0)
    {
        double pct, idx, frac, lo, hi;
        int lo_idx, hi_idx;

        if (state->pct_count == 0)
            return cypher_make_jsonb_null();

        pct = state->percentile;
        if (pct < 0.0) pct = 0.0;
        if (pct > 1.0) pct = 1.0;

        /* Sort values ascending */
        qsort(state->pct_values, state->pct_count, sizeof(double),
              cypher_double_cmp);

        /* Linear interpolation */
        idx = pct * (state->pct_count - 1);
        lo_idx = (int) floor(idx);
        hi_idx = (int) ceil(idx);
        frac = idx - lo_idx;

        if (lo_idx == hi_idx || hi_idx >= state->pct_count)
            return cypher_make_jsonb_float(state->pct_values[lo_idx]);

        lo = state->pct_values[lo_idx];
        hi = state->pct_values[hi_idx];
        return cypher_make_jsonb_float(lo + frac * (hi - lo));
    }

    if (strcmp(state->func_name, "percentiledisc") == 0)
    {
        double pct;
        int idx;

        if (state->pct_count == 0)
            return cypher_make_jsonb_null();

        pct = state->percentile;
        if (pct < 0.0) pct = 0.0;
        if (pct > 1.0) pct = 1.0;

        /* Sort values ascending */
        qsort(state->pct_values, state->pct_count, sizeof(double),
              cypher_double_cmp);

        /* Nearest rank: ceil(pct * N) - 1, clamped */
        idx = (int) ceil(pct * state->pct_count) - 1;
        if (idx < 0) idx = 0;
        if (idx >= state->pct_count) idx = state->pct_count - 1;
        return cypher_make_jsonb_float(state->pct_values[idx]);
    }

    switch (state->kind)
    {
    case CYPHER_AGG_APOC_FIRST:
        return state->has_first ? state->first_val : cypher_make_jsonb_null();

    case CYPHER_AGG_APOC_LAST:
        return state->has_last ? state->last_val : cypher_make_jsonb_null();

    case CYPHER_AGG_APOC_NTH:
    {
        int64 off = state->agg_p1;
        if (off == -1)
            off = state->collected_count - 1;
        if (off < 0 || off >= state->collected_count)
            return cypher_make_jsonb_null();
        return state->collected[off];
    }

    case CYPHER_AGG_APOC_SLICE:
    {
        int64 from = state->agg_p1;
        int64 len  = state->agg_p2;
        int64 end;
        if (from < 0) from = 0;
        if (from > state->collected_count) from = state->collected_count;
        end = (len < 0) ? state->collected_count : from + len;
        if (end > state->collected_count) end = state->collected_count;
        return agg_datums_to_jsonb_array(state->collected + from,
                                         (int) (end - from));
    }

    case CYPHER_AGG_APOC_MEDIAN:
    {
        double pos, frac, med;
        int    lo;
        if (state->pct_count == 0)
            return cypher_make_jsonb_null();
        qsort(state->pct_values, state->pct_count, sizeof(double),
              agg_double_cmp);
        /* interpolated (percentileCont 0.5): APOC median([1,2,3,4]) = 2.5 */
        pos = 0.5 * (state->pct_count - 1);
        lo = (int) floor(pos);
        frac = pos - lo;
        med = (lo + 1 < state->pct_count)
            ? state->pct_values[lo] * (1.0 - frac) +
              state->pct_values[lo + 1] * frac
            : state->pct_values[lo];
        return cypher_make_jsonb_float(med);
    }

    case CYPHER_AGG_APOC_PRODUCT:
        /* APOC quirk: empty group yields float 0.0, not 1 */
        if (state->count == 0)
            return cypher_make_jsonb_float(0.0);
        return state->all_int
            ? cypher_make_jsonb_int(state->prod_int)
            : cypher_make_jsonb_float(state->prod);

    case CYPHER_AGG_APOC_PERCENTILES:
    {
        double plist[32];
        int    np = agg_percentile_list(state, plist, 32);
        JsonbParseState *ps = NULL;
        JsonbValue *result;
        int i;

        if (state->pct_count > 0)
            qsort(state->pct_values, state->pct_count, sizeof(double),
                  agg_double_cmp);
        pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);
        for (i = 0; i < np; i++)
        {
            JsonbValue ev;
            if (state->pct_count == 0)
                ev.type = jbvNull;
            else
            {
                double v = agg_nearest_rank(state->pct_values,
                                            state->pct_count, plist[i]);
                ev.type = jbvNumeric;
                if (state->all_int)
                    ev.val.numeric = DatumGetNumeric(DirectFunctionCall1(
                        int8_numeric, Int64GetDatum(cypher_float8_to_int64(v))));
                else
                    ev.val.numeric = cypher_float_numeric(v);
            }
            pushJsonbValue(&ps, WJB_ELEM, &ev);
        }
        result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    case CYPHER_AGG_APOC_STATISTICS:
    {
        double plist[32];
        int    np = agg_percentile_list(state, plist, 32);
        JsonbParseState *ps = NULL;
        JsonbValue *result;
        JsonbValue kv;
        char keybuf[32];
        int i;
        double mean = (state->count > 0)
            ? state->sum / state->count : 0.0;
        double variance = (state->count > 0)
            ? (state->sum_sq / state->count) - mean * mean : 0.0;
        double minnz = 0.0;

        if (variance < 0.0) variance = 0.0;
        if (state->pct_count > 0)
            qsort(state->pct_values, state->pct_count, sizeof(double),
                  agg_double_cmp);
        for (i = 0; i < state->pct_count; i++)
            if (state->pct_values[i] > 0.0) { minnz = state->pct_values[i]; break; }

#define STAT_KEY(name_) \
        do { kv.type = jbvString; kv.val.string.val = (char *) (name_); \
             kv.val.string.len = strlen(name_); \
             pushJsonbValue(&ps, WJB_KEY, &kv); } while (0)
#define STAT_NUM_INT(v_) \
        do { kv.type = jbvNumeric; kv.val.numeric = DatumGetNumeric( \
                 DirectFunctionCall1(int8_numeric, Int64GetDatum((int64)(v_)))); \
             pushJsonbValue(&ps, WJB_VALUE, &kv); } while (0)
#define STAT_NUM_F(v_) \
        do { kv.type = jbvNumeric; kv.val.numeric = cypher_float_numeric(v_); \
             pushJsonbValue(&ps, WJB_VALUE, &kv); } while (0)

        pushJsonbValue(&ps, WJB_BEGIN_OBJECT, NULL);
        STAT_KEY("total");  STAT_NUM_INT(state->count);
        STAT_KEY("min");
        if (state->all_int) STAT_NUM_INT(state->has_min ? state->min_val : 0);
        else STAT_NUM_F(state->has_min ? state->min_val : 0.0);
        STAT_KEY("max");
        if (state->all_int) STAT_NUM_INT(state->has_max ? state->max_val : 0);
        else STAT_NUM_F(state->has_max ? state->max_val : 0.0);
        STAT_KEY("minNonZero"); STAT_NUM_F(minnz);
        STAT_KEY("mean");   STAT_NUM_F(mean);
        STAT_KEY("stdev");  STAT_NUM_F(sqrt(variance));  /* population */
        for (i = 0; i < np; i++)
        {
            /* pushJsonbValue keeps the key POINTER until WJB_END_OBJECT —
             * a reused buffer would collapse every percentile key. */
            snprintf(keybuf, sizeof(keybuf), "%g", plist[i]);
            STAT_KEY(pstrdup(keybuf));
            if (state->pct_count == 0)
            {
                kv.type = jbvNull;
                pushJsonbValue(&ps, WJB_VALUE, &kv);
            }
            else
            {
                double v = agg_nearest_rank(state->pct_values,
                                            state->pct_count, plist[i]);
                if (state->all_int) STAT_NUM_INT(v);
                else STAT_NUM_F(v);
            }
        }
        result = pushJsonbValue(&ps, WJB_END_OBJECT, NULL);
#undef STAT_KEY
#undef STAT_NUM_INT
#undef STAT_NUM_F
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    case CYPHER_AGG_APOC_MAXITEMS:
    case CYPHER_AGG_APOC_MINITEMS:
    {
        JsonbParseState *ps = NULL;
        JsonbValue *result;
        JsonbValue kv;
        Datum items_arr = agg_datums_to_jsonb_array(state->collected,
                                                    state->collected_count);
        Jsonb *items_jb = DatumGetJsonbP(items_arr);
        JsonbValue bin;

        pushJsonbValue(&ps, WJB_BEGIN_OBJECT, NULL);
        kv.type = jbvString;
        kv.val.string.val = "items"; kv.val.string.len = 5;
        pushJsonbValue(&ps, WJB_KEY, &kv);
        bin.type = jbvBinary;
        bin.val.binary.data = &items_jb->root;
        bin.val.binary.len = VARSIZE(items_jb) - VARHDRSZ;
        pushJsonbValue(&ps, WJB_VALUE, &bin);
        kv.type = jbvString;
        kv.val.string.val = "value"; kv.val.string.len = 5;
        pushJsonbValue(&ps, WJB_KEY, &kv);
        if (state->has_best)
        {
            Jsonb *bv = DatumGetJsonbP(state->best_val);
            JsonbValue sc;
            if (JsonContainerIsScalar(&bv->root))
            {
                JsonbExtractScalar(&bv->root, &sc);
                pushJsonbValue(&ps, WJB_VALUE, &sc);
            }
            else
            {
                JsonbValue b2;
                b2.type = jbvBinary;
                b2.val.binary.data = &bv->root;
                b2.val.binary.len = VARSIZE(bv) - VARHDRSZ;
                pushJsonbValue(&ps, WJB_VALUE, &b2);
            }
        }
        else
        {
            kv.type = jbvNull;
            pushJsonbValue(&ps, WJB_VALUE, &kv);
        }
        result = pushJsonbValue(&ps, WJB_END_OBJECT, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    default:
        break;
    }

    if (strcmp(state->func_name, "collect") == 0)
    {
        JsonbParseState *ps = NULL;
        JsonbValue *result;
        int i;

        pushJsonbValue(&ps, WJB_BEGIN_ARRAY, NULL);

        for (i = 0; i < state->collected_count; i++)
        {
            Jsonb      *elem = DatumGetJsonbP(state->collected[i]);
            JsonbValue  scalar;

            if (JsonContainerIsScalar(&elem->root))
            {
                JsonbExtractScalar(&elem->root, &scalar);
                pushJsonbValue(&ps, WJB_ELEM, &scalar);
            }
            else
            {
                JsonbValue bval;
                bval.type = jbvBinary;
                bval.val.binary.data = &elem->root;
                bval.val.binary.len = VARSIZE(elem) - VARHDRSZ;
                pushJsonbValue(&ps, WJB_ELEM, &bval);
            }
        }

        result = pushJsonbValue(&ps, WJB_END_ARRAY, NULL);
        return JsonbPGetDatum(JsonbValueToJsonb(result));
    }

    return cypher_make_jsonb_null();
}

/* The names cypher_call_func matches in a branch that does nothing but
 * call one function, with that function.  Each name occurs once there,
 * so a call site that keeps the function calls what the walk would.  A
 * function whose result can differ between calls (rand, timestamp) is
 * left to the walk, so the verify mode can compare the two. */
static const struct
{
    const char *name;
    CypherFuncImpl fn;
}           cypher_direct_funcs[] = {
    {"abs", func_abs},
    {"ceil", func_ceil},
    {"coalesce", func_coalesce},
    {"elementid", func_elementid},
    {"endnode", func_endnode},
    {"exists", func_exists},
    {"exp", func_exp},
    {"floor", func_floor},
    {"head", func_head},
    {"id", func_id},
    {"keys", func_keys},
    {"labels", func_labels},
    {"last", func_last},
    {"left", func_left},
    {"length", func_length},
    {"log", func_log},
    {"nodes", func_nodes},
    {"properties", func_properties},
    {"range", func_range},
    {"relationships", func_relationships},
    {"replace", func_replace},
    {"reverse", func_reverse},
    {"right", func_right},
    {"round", func_round},
    {"sign", func_sign},
    {"size", func_size},
    {"split", func_split},
    {"sqrt", func_sqrt},
    {"startnode", func_startnode},
    {"substring", func_substring},
    {"toboolean", func_toboolean},
    {"tofloat", func_tofloat},
    {"tofloatornull", func_tofloatornull},
    {"tointeger", func_tointeger},
    {"tointegerornull", func_tointegerornull},
    {"tolower", func_tolower},
    {"tostring", func_tostring},
    {"toupper", func_toupper},
    {"trim", func_trim},
    {"type", func_type},
};

CypherFuncImpl
cypher_func_direct(const char *func_name)
{
    char        lower[64];
    int         len, i;

    if (func_name == NULL)
        return NULL;
    len = strlen(func_name);
    if (len >= 64)
        return NULL;
    for (i = 0; i < len; i++)
        lower[i] = tolower((unsigned char) func_name[i]);
    lower[len] = '\0';
    for (i = 0; i < (int) lengthof(cypher_direct_funcs); i++)
        if (strcmp(lower, cypher_direct_funcs[i].name) == 0)
            return cypher_direct_funcs[i].fn;
    return NULL;
}
