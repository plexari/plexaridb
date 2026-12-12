/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * tam_external.c - the values of a node that lives in its source table
 *
 * A topology graph is a registered graph whose nodes keep an id, a label
 * and a graph in the store, and leave their values in the table they were
 * registered from.  The access method's row builders call this file when a
 * running execution asks for such a node's properties.  A read that no
 * execution asked for gets an empty container (graph_tam.c): ANALYZE, a
 * foreign-key probe, a store build and any caller added later read nothing
 * from the source, so a source value cannot reach pg_statistic or the store
 * by way of a reader nobody thought of.
 *
 * A read has two halves, under the snapshot of the scan that asked:
 *
 *   - the node's key, from pdb_mapped_node_map, as the map's owner.  The
 *     map holds every graph's keys and tenants hold no grant on it.  There
 *     is no SQL entry point to this half, so nobody can ask for a key of a
 *     node they were not already reading.
 *
 *   - the row, from the source, by ordinary SQL with the expression the sync
 *     uses for a copying graph.  The source's privileges apply because nothing
 *     here goes around them, and they apply to two roles.  The caller, the role
 *     behind any SECURITY DEFINER function on the stack: a definer that reads a
 *     node's properties and hands them back must not lift a reader past the
 *     source's grants.  And the role the statement runs as, when that differs:
 *     a definer, or the owner of a materialized view an administrator
 *     refreshes, is code that can keep what it reads, so the caller's rights
 *     must not lift it either.
 *
 * Row security on a source hides nodes, not only values.  For a role a
 * policy restricts on a source (pdb_topology_restricts), a node whose row
 * the policy hides is no node: the access method asks the source whether
 * the row is there for every node of that source it produces, wanted values
 * or not, and for both ends of every relationship of the graph, and every
 * store reader that would answer without asking declines (returns no result,
 * so its caller reads through the access method).  The question is
 * the same two halves, the second reading only the key.  When the two roles
 * differ and either is restricted the read raises: one role's policies are
 * applied, never an intersection built here.
 *
 * The source is named by its OID, taken at registration, so a rename follows
 * it and a table recreated under the old name is not read by accident.  The
 * SQL names every function and operator by schema: a kept plan outlives the
 * search_path it was made under.
 *
 * A filter on the key narrows a scan to the nodes the map names
 * (pdb_external_key_ids), and the filter stays to read each of them.  The
 * rights a value read needs are checked first, so a role the source refuses
 * learns nothing from the map, not even whether a key is there.
 */
#include "postgres.h"

#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/genam.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/index.h"
#include "catalog/namespace.h"
#include "catalog/pg_am.h"
#include "catalog/pg_index.h"
#include "catalog/pg_attribute.h"
#include "catalog/indexing.h"
#include "catalog/pg_class.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "storage/lmgr.h"
#include "storage/proc.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"
#include "tenant_guard.h"

typedef struct ExtMapping
{
    int32       graph_id;
    Oid         source;
    char       *schema;         /* the source as the map names it */
    char       *table;
    char       *label;
    int         nkeys;
    char      **key_cols;
    Oid         key_type;       /* a single key's type at registration */
    int         nprops;         /* -1: every column but the keys */
    char      **prop_cols;      /* the listed properties, by the names Cypher reads */
    char      **prop_srcs;      /* the column each reads now */
    Oid         anchor;         /* the view holding the source's columns */
    bool        verified;       /* false for a registration a restore brought back */
    SPIPlanPtr  plan;           /* the source read, made at the first read */
    SPIPlanPtr  xplan;          /* the same, reading the key and no value */
    bool        restricts;      /* row security restricts a reader (the verdict) */
    char       *plan_nsp;       /* the names it was made with */
    char       *plan_rel;
    Oid         plan_key_types[PDB_EXTERNAL_MAX_KEYS];  /* and its keys' types */
    AttrNumber *plan_atts;      /* and the numbers of its keys' and properties' columns */
} ExtMapping;

static void ext_append_vector_props(StringInfo q, ExtMapping *m);
static Oid ext_vector_namespace(void);
static bool ext_is_vector_type(Oid typ, Oid vnsp);

static MemoryContext ext_cxt = NULL;
static ExtMapping *ext_maps = NULL;
static int  ext_nmaps = 0;
static bool ext_valid = false;
static bool ext_changed = false;        /* an invalidation since the load began */
static bool ext_callback_set = false;
static Oid  ext_relid = InvalidOid;     /* pdb_mapped_graph_mappings */
static SPIPlanPtr ext_keys_plan = NULL;
static SPIPlanPtr ext_key_plan = NULL;
static SPIPlanPtr ext_keys_any_plan = NULL;
static int  ext_depth = 0;
static int64 ext_key_lookups = 0;       /* session-local */

/* A join table of a topology graph: its rows are the relationships of one
 * type, with no map from a relationship to its row. */
typedef struct ExtJoin
{
    int32       graph_id;
    char       *schema;
    char       *table;
    char       *edge_type;
    bool        restricts;
} ExtJoin;

static ExtJoin *ext_joins = NULL;
static int  ext_njoins = 0;

/* The verdict of pdb_topology_restricts, for one (user, outer user,
 * statement, command, transaction) and one load of the mappings. */
/*
 * While set, a node's values are not read from its source: the scan gives
 * the row with an empty properties container.  The dump carrier sets it
 * around its reads (graph_dump.c), since a topology graph's values stay in
 * the source table and a dump carries the source table itself.
 */
bool pdb_external_values_withheld = false;

static bool ext_v_valid = false;
static bool ext_v_any = false;
static bool ext_v_owner = false;
static Oid  ext_v_user = InvalidOid;
static Oid  ext_v_outer = InvalidOid;
static TimestampTz ext_v_stmt = 0;
static CommandId ext_v_cid = InvalidCommandId;
static LocalTransactionId ext_v_lxid = InvalidLocalTransactionId;

static void
ext_relcache_callback(Datum arg, Oid relid)
{
    /* A plan in use is not freed here: only a reload frees one, and a reload
     * waits for the read in progress (ext_ensure_loaded). */
    if (relid == InvalidOid || relid == ext_relid || !OidIsValid(ext_relid))
    {
        ext_valid = false;
        ext_changed = true;
    }
}

static void
ext_reset(void)
{
    int     i;

    for (i = 0; i < ext_nmaps; i++)
    {
        if (ext_maps[i].plan != NULL)
            SPI_freeplan(ext_maps[i].plan);
        if (ext_maps[i].xplan != NULL)
            SPI_freeplan(ext_maps[i].xplan);
    }
    if (ext_keys_plan != NULL)
        SPI_freeplan(ext_keys_plan);
    ext_keys_plan = NULL;
    if (ext_keys_any_plan != NULL)
        SPI_freeplan(ext_keys_any_plan);
    ext_keys_any_plan = NULL;
    ext_joins = NULL;
    ext_njoins = 0;
    ext_v_valid = false;
    if (ext_key_plan != NULL)
        SPI_freeplan(ext_key_plan);
    ext_key_plan = NULL;
    ext_maps = NULL;
    ext_nmaps = 0;
    if (ext_cxt != NULL)
        MemoryContextReset(ext_cxt);
    else
        ext_cxt = AllocSetContextCreate(CacheMemoryContext, "PlexariDB topology graphs",
                                        ALLOCSET_SMALL_SIZES);
}

/* A text[] column as C strings in ext_cxt; -1 when the value is null. */
static int
ext_text_array(Datum d, bool isnull, char ***out)
{
    Datum  *elems;
    bool   *nulls;
    int     n, i, kept = 0;

    *out = NULL;
    if (isnull)
        return -1;
    deconstruct_array(DatumGetArrayTypeP(d), TEXTOID, -1, false, TYPALIGN_INT,
                      &elems, &nulls, &n);
    *out = MemoryContextAllocExtended(ext_cxt, sizeof(char *) * Max(n, 1),
                                      MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++)
        if (!nulls[i])
            (*out)[kept++] = MemoryContextStrdup(ext_cxt, TextDatumGetCString(elems[i]));
    return kept;
}

/*
 * The topology mappings, read straight from the table: a tenant holds no
 * grant on it, and the read must see this transaction's own registration at
 * the current command, which a new snapshot does.  A parallel worker cannot
 * take one and reads under the snapshot it was handed.  A mappings table
 * without the storage or source_oid column holds no topology graphs.
 */
static void
ext_load(void)
{
    Relation    rel;
    TableScanDesc scan;
    HeapTuple   tup;
    Snapshot    snap;
    TupleDesc   td;
    AttrNumber  a_storage, a_type, a_graph, a_oid, a_schema, a_table, a_ids, a_props, a_label,
                a_key_type, a_from_table, a_edge_type, a_anchor, a_psrcs, a_verified;
    MemoryContext old;
    int         cap = 8;
    int         jcap = 4;
    int         i, j, kept;

    ext_reset();
    if (!ext_callback_set)
    {
        CacheRegisterRelcacheCallback(ext_relcache_callback, (Datum) 0);
        ext_callback_set = true;
    }
    ext_relid = pdb_relid("pdb_mapped_graph_mappings");
    ext_changed = false;
    if (!OidIsValid(ext_relid))
    {
        ext_valid = true;
        return;
    }
    a_storage = get_attnum(ext_relid, "storage");
    a_oid = get_attnum(ext_relid, "source_oid");
    if (a_storage == InvalidAttrNumber || a_oid == InvalidAttrNumber)
    {
        ext_valid = true;
        return;
    }
    a_type = get_attnum(ext_relid, "mapping_type");
    a_graph = get_attnum(ext_relid, "graph_id");
    a_schema = get_attnum(ext_relid, "source_schema");
    a_table = get_attnum(ext_relid, "source_table");
    a_ids = get_attnum(ext_relid, "id_columns");
    a_props = get_attnum(ext_relid, "properties_columns");
    a_label = get_attnum(ext_relid, "label_expr");
    a_key_type = get_attnum(ext_relid, "key_type");
    a_from_table = get_attnum(ext_relid, "from_table");
    a_edge_type = get_attnum(ext_relid, "edge_type");
    a_anchor = get_attnum(ext_relid, "anchor_oid");
    a_psrcs = get_attnum(ext_relid, "properties_sources");
    a_verified = get_attnum(ext_relid, "verified");

    rel = table_open(ext_relid, AccessShareLock);
    td = RelationGetDescr(rel);
    if (!IsInParallelMode())
        snap = RegisterSnapshot(GetLatestSnapshot());
    else
        snap = RegisterSnapshot(ActiveSnapshotSet() ? GetActiveSnapshot()
                                : GetTransactionSnapshot());
    scan = table_beginscan(rel, snap, 0, NULL);
    old = MemoryContextSwitchTo(ext_cxt);
    ext_maps = palloc_extended(sizeof(ExtMapping) * cap, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    ext_joins = palloc_extended(sizeof(ExtJoin) * jcap, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    while ((tup = heap_getnext(scan, ForwardScanDirection)) != NULL)
    {
        bool    n1, n2;
        Datum   storage = heap_getattr(tup, a_storage, td, &n1);
        Datum   mtype = heap_getattr(tup, a_type, td, &n2);
        ExtMapping *m;
        bool    isnull;
        Datum   d;
        char   *s, *t;

        if (n1 || n2)
            continue;
        s = TextDatumGetCString(storage);
        t = TextDatumGetCString(mtype);
        if (strcmp(t, "edge") == 0 && a_from_table != InvalidAttrNumber &&
            a_edge_type != InvalidAttrNumber)
        {
            /* A join table, kept whatever its graph: the topology ones are
             * picked out below, once every node mapping is in. */
            ExtJoin *jn;

            (void) heap_getattr(tup, a_from_table, td, &isnull);
            if (isnull)
                continue;
            if (ext_njoins == jcap)
            {
                jcap *= 2;
                ext_joins = repalloc_huge(ext_joins, sizeof(ExtJoin) * jcap);
            }
            jn = &ext_joins[ext_njoins++];
            memset(jn, 0, sizeof(*jn));
            jn->graph_id = DatumGetInt32(heap_getattr(tup, a_graph, td, &isnull));
            jn->schema = TextDatumGetCString(heap_getattr(tup, a_schema, td, &isnull));
            jn->table = TextDatumGetCString(heap_getattr(tup, a_table, td, &isnull));
            d = heap_getattr(tup, a_edge_type, td, &isnull);
            jn->edge_type = isnull ? pstrdup("") : TextDatumGetCString(d);
            continue;
        }
        if (strcmp(s, "topology") != 0 || strcmp(t, "node") != 0)
            continue;
        if (ext_nmaps == cap)
        {
            cap *= 2;
            ext_maps = repalloc_huge(ext_maps, sizeof(ExtMapping) * cap);
        }
        m = &ext_maps[ext_nmaps++];
        memset(m, 0, sizeof(*m));
        m->graph_id = DatumGetInt32(heap_getattr(tup, a_graph, td, &isnull));
        d = heap_getattr(tup, a_oid, td, &isnull);
        m->source = isnull ? InvalidOid : DatumGetObjectId(d);
        m->schema = TextDatumGetCString(heap_getattr(tup, a_schema, td, &isnull));
        m->table = TextDatumGetCString(heap_getattr(tup, a_table, td, &isnull));
        m->label = TextDatumGetCString(heap_getattr(tup, a_label, td, &isnull));
        d = heap_getattr(tup, a_ids, td, &isnull);
        m->nkeys = ext_text_array(d, isnull, &m->key_cols);
        if (a_key_type != InvalidAttrNumber)
        {
            d = heap_getattr(tup, a_key_type, td, &isnull);
            m->key_type = isnull ? InvalidOid : DatumGetObjectId(d);
        }
        d = heap_getattr(tup, a_props, td, &isnull);
        m->nprops = ext_text_array(d, isnull, &m->prop_cols);
        m->prop_srcs = m->prop_cols;
        if (a_psrcs != InvalidAttrNumber && m->nprops > 0)
        {
            char      **srcs;

            d = heap_getattr(tup, a_psrcs, td, &isnull);
            if (ext_text_array(d, isnull, &srcs) == m->nprops)
                m->prop_srcs = srcs;
        }
        if (a_anchor != InvalidAttrNumber)
        {
            d = heap_getattr(tup, a_anchor, td, &isnull);
            m->anchor = isnull ? InvalidOid : DatumGetObjectId(d);
        }
        /* Fails closed: a mapping reads its source only when marked verified. */
        m->verified = false;
        if (a_verified != InvalidAttrNumber)
        {
            d = heap_getattr(tup, a_verified, td, &isnull);
            m->verified = !isnull && DatumGetBool(d);
        }
        m->plan_atts = palloc_extended(sizeof(AttrNumber) * (m->nkeys + Max(m->nprops, 0) + 1),
                                       MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    }
    MemoryContextSwitchTo(old);
    table_endscan(scan);
    UnregisterSnapshot(snap);
    table_close(rel, AccessShareLock);

    /* The join tables of topology graphs. */
    kept = 0;
    for (j = 0; j < ext_njoins; j++)
        for (i = 0; i < ext_nmaps; i++)
            if (ext_maps[i].graph_id == ext_joins[j].graph_id)
            {
                ext_joins[kept++] = ext_joins[j];
                break;
            }
    ext_njoins = kept;

    /* Valid only now: a load an error stopped leaves a short list, and a
     * short list reads as "this node holds its own values", a null with no
     * error.  An invalidation that arrived meanwhile reloads at the next ask. */
    ext_valid = !ext_changed;
}

/* Reload between reads, never inside one: a source read can run code that
 * builds a node row, and a reload would free the plan and the mapping that
 * read is using.  The list in hand stays good for the read. */
static inline void
ext_ensure_loaded(void)
{
    if (!ext_valid && ext_depth == 0)
        ext_load();
}

/* Does any graph here keep its values in a source table? */
bool
pdb_external_any(void)
{
    ext_ensure_loaded();
    return ext_nmaps > 0;
}

/* Is gid a topology graph?  The test every node row pays: with no such
 * graph, one integer comparison. */
bool
pdb_external_graph(int32 gid)
{
    int     i;

    ext_ensure_loaded();
    for (i = 0; i < ext_nmaps; i++)
        if (ext_maps[i].graph_id == gid)
            return true;
    return false;
}

/* The owner of pdb_mapped_node_map: the role the key half reads as. */
static Oid
ext_map_owner(void)
{
    HeapTuple   tp;
    Oid         owner;

    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(pdb_relid("pdb_mapped_node_map")));
    if (!HeapTupleIsValid(tp))
        elog(ERROR, "pdb_mapped_node_map not found");
    owner = ((Form_pg_class) GETSTRUCT(tp))->relowner;
    ReleaseSysCache(tp);
    return owner;
}

/* Do rel's policies apply to role?  As PostgreSQL decides it for a query
 * that role runs: a superuser, a BYPASSRLS role and the owner (unless FORCE)
 * are not restricted, and with row_security off a restricted role's query
 * raises, so it counts as restricted. */
static bool
ext_rls_applies(Oid rel, Oid role)
{
    return OidIsValid(rel) && check_enable_rls(rel, role, true) == RLS_ENABLED;
}

static Oid
ext_join_relid(const ExtJoin *jn)
{
    Oid     nsp = get_namespace_oid(jn->schema, true);

    return OidIsValid(nsp) ? get_relname_relid(jn->table, nsp) : InvalidOid;
}

/*
 * pdb_topology_restricts - Does row security restrict this read on a source
 * of a topology graph?  True when, for the role the statement runs as or
 * for the caller behind it, the policies of a node source or a join table
 * apply.  Each mapping keeps its own answer (restricts), which the access
 * method asks per node.  Cached for one (user, outer user, statement,
 * command, transaction): a SET ROLE or a definer call changes a user, and a
 * policy change is DDL, which advances the command id.  With no topology
 * graph it is one integer test.
 */
bool
pdb_topology_restricts(void)
{
    Oid         user, outer, owner;
    TimestampTz stmt;
    CommandId   cid;
    LocalTransactionId lxid;
    bool        any = false;
    bool        by_owner = false;
    int         i;

    ext_ensure_loaded();
    if (ext_nmaps == 0)
        return false;
    user = GetUserId();
    outer = GetOuterUserId();
    stmt = GetCurrentStatementStartTimestamp();
    cid = GetCurrentCommandId(false);
#if PG_VERSION_NUM >= 170000
    lxid = MyProc->vxid.lxid;
#else
    lxid = MyProc->lxid;
#endif
    if (ext_v_valid && ext_v_user == user && ext_v_outer == outer && ext_v_stmt == stmt &&
        ext_v_cid == cid && ext_v_lxid == lxid)
        return ext_v_any;

    owner = ext_map_owner();
    for (i = 0; i < ext_nmaps; i++)
    {
        ExtMapping *m = &ext_maps[i];

        m->restricts = ext_rls_applies(m->source, user) ||
            (outer != user && ext_rls_applies(m->source, outer));
        any = any || m->restricts;
        by_owner = by_owner || ext_rls_applies(m->source, owner);
    }
    for (i = 0; i < ext_njoins; i++)
    {
        ExtJoin    *jn = &ext_joins[i];
        Oid         rel = ext_join_relid(jn);

        jn->restricts = ext_rls_applies(rel, user) ||
            (outer != user && ext_rls_applies(rel, outer));
        any = any || jn->restricts;
    }
    ext_v_user = user;
    ext_v_outer = outer;
    ext_v_stmt = stmt;
    ext_v_cid = cid;
    ext_v_lxid = lxid;
    ext_v_any = any;
    ext_v_owner = by_owner;
    ext_v_valid = true;
    return any;
}

/* Does row security restrict this read on the source of graph gid's label?
 * The access method's question for a node it is about to produce. */
bool
pdb_external_restricted(int32 gid, const char *label)
{
    int     i;

    if (!pdb_topology_restricts())
        return false;
    for (i = 0; i < ext_nmaps; i++)
        if (ext_maps[i].restricts && ext_maps[i].graph_id == gid &&
            strcmp(ext_maps[i].label, label) == 0)
            return true;
    return false;
}

/*
 * A relationship of graph gid and this type, under a restricting policy on
 * the join table it comes from, raises: no map ties a relationship to its
 * row, so the policy cannot be applied to it.
 */
void
pdb_external_join_check(int32 gid, const char *edge_type)
{
    int     i;

    if (edge_type == NULL || !pdb_topology_restricts())
        return;
    for (i = 0; i < ext_njoins; i++)
        if (ext_joins[i].restricts && ext_joins[i].graph_id == gid &&
            strcmp(ext_joins[i].edge_type, edge_type) == 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("row security on \"%s\" applies to this role, and a topology "
                            "graph cannot apply it to a join table's relationships",
                            ext_joins[i].table),
                     errdetail("Each row of the table is a %s relationship, and the graph "
                               "keeps no map from a relationship to its row.",
                               ext_joins[i].edge_type)));
}

/* Is the source's anchor there?  A mapping read from a table without the
 * column holds no anchor to check. */
static bool
ext_anchor_present(ExtMapping *m)
{
    bool    found;

    if (get_attnum(ext_relid, "anchor_oid") == InvalidAttrNumber)
        return true;
    (void) pdb_mapped_anchor_attnum(m->anchor, "", &found);
    return found;
}

/*
 * Before a read is planned: each column it names is the one the anchor holds
 * under that name.  The rename handler keeps the two in step, so they differ
 * only after a rename the event triggers did not see -- two columns swapping
 * names would otherwise swap two properties.
 */
static void
ext_anchor_check(ExtMapping *m, const AttrNumber *atts, const char *rel)
{
    int     i;
    int     natts = m->nkeys + Max(m->nprops, 0);

    if (get_attnum(ext_relid, "anchor_oid") == InvalidAttrNumber)
        return;
    for (i = 0; i < natts; i++)
    {
        const char *name = i < m->nkeys ? m->key_cols[i] : m->prop_cols[i - m->nkeys];
        const char *col = i < m->nkeys ? m->key_cols[i] : m->prop_srcs[i - m->nkeys];
        bool        found;
        AttrNumber  held = pdb_mapped_anchor_attnum(m->anchor, name, &found);

        /* A property that is also a key is held under the key's name. */
        if (held == InvalidAttrNumber)
            held = pdb_mapped_anchor_attnum(m->anchor, col, &found);
        if (held != atts[i])
            ereport(ERROR,
                    (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                     errmsg("column \"%s\" of \"%s\" is not the column its topology graph "
                            "registered as \"%s\"", col, rel, name),
                     errdetail("The table's columns were renamed while event triggers did "
                               "not fire."),
                     errhint("Rename them back, or bind the source again with "
                             "pdb_mapped_source_bind() to read the columns as now named.")));
    }
}

/* The column a listed property reads now; the name itself for a mapping
 * that reads every column. */
static const char *
ext_prop_source(ExtMapping *m, const char *name)
{
    int     i;

    for (i = 0; i < m->nprops; i++)
        if (strcmp(m->prop_cols[i], name) == 0)
            return m->prop_srcs[i];
    return name;
}

/* The source read of one mapping.  A kept plan is re-analyzed by the name in
 * its text, so a rename, and a new table under the old name, would read the
 * wrong table: the OID is the truth, its lock holds the name still for the
 * read, and a name that moved makes the plan again.  So does a key's new type,
 * which the plan's cast would still name the old one of, and raise.
 *
 *   SELECT k.node_id, <properties>
 *     FROM ROWS FROM (unnest($1), unnest($2) ...) AS k (node_id, k1 ...)
 *     JOIN <source> s ON s.<key> = k.k1::<key type> ...
 *
 * so the source's key index serves it. */
static SPIPlanPtr
ext_source_plan(ExtMapping *m, bool values)
{
    StringInfoData q;
    Oid     argtypes[PDB_EXTERNAL_MAX_KEYS + 1];
    Oid     key_types[PDB_EXTERNAL_MAX_KEYS];
    char   *nsp, *rel;
    char    relkind;
    int     i, natts;
    AttrNumber *atts;
    SPIPlanPtr plan;

    if (OidIsValid(m->source))
        LockRelationOid(m->source, AccessShareLock);
    rel = OidIsValid(m->source) ? get_rel_name(m->source) : NULL;
    if (rel == NULL)
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_TABLE),
                 errmsg("the source table of a topology graph, %s.%s, no longer exists",
                        m->schema, m->table),
                 errhint("Remove it with pdb_mapped_source_unregister().")));
    relkind = get_rel_relkind(m->source);
    if (relkind != RELKIND_RELATION && relkind != RELKIND_PARTITIONED_TABLE)
        ereport(ERROR,
                (errcode(ERRCODE_WRONG_OBJECT_TYPE),
                 errmsg("the source of a topology graph, \"%s\", is no longer a table", rel)));
    if (m->nkeys < 1 || m->nkeys > PDB_EXTERNAL_MAX_KEYS)
        elog(ERROR, "a topology mapping of \"%s\" has %d key columns", rel, m->nkeys);
    if (!ext_anchor_present(m))
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("the source %s.%s of a topology graph has no anchor",
                        m->schema, m->table),
                 errdetail("It was released and not bound again, or its anchor was dropped "
                           "while event triggers did not fire, so a change to the columns "
                           "the graph reads may have gone unseen."),
                 errhint("Bind it again with pdb_mapped_source_bind(), or remove it with "
                         "pdb_mapped_source_unregister().")));
    nsp = get_namespace_name(get_rel_namespace(m->source));
    natts = m->nkeys + Max(m->nprops, 0);
    atts = palloc_extended(sizeof(AttrNumber) * (natts + 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < natts; i++)
    {
        const char *col = i < m->nkeys ? m->key_cols[i] : m->prop_srcs[i - m->nkeys];

        atts[i] = get_attnum(m->source, col);
        if (atts[i] == InvalidAttrNumber)
            ereport(ERROR,
                    (errcode(ERRCODE_UNDEFINED_COLUMN),
                     errmsg("the %s column \"%s\" of a topology graph's source \"%s\" "
                            "no longer exists", i < m->nkeys ? "key" : "property", col, rel),
                     errhint("Bind the source again with pdb_mapped_source_bind().")));
        if (i < m->nkeys)
            key_types[i] = get_atttype(m->source, atts[i]);
    }
    if (m->plan_rel != NULL &&
        (strcmp(m->plan_rel, rel) != 0 || strcmp(m->plan_nsp, nsp) != 0 ||
         memcmp(m->plan_key_types, key_types, sizeof(Oid) * m->nkeys) != 0 ||
         memcmp(m->plan_atts, atts, sizeof(AttrNumber) * natts) != 0))
    {
        if (m->plan != NULL)
            SPI_freeplan(m->plan);
        if (m->xplan != NULL)
            SPI_freeplan(m->xplan);
        m->plan = m->xplan = NULL;
    }
    if (values && m->plan != NULL)
        return m->plan;
    if (!values && m->xplan != NULL)
        return m->xplan;
    ext_anchor_check(m, atts, rel);

    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT k.node_id, ");
    if (!values)
        appendStringInfoString(&q, "'{}'::pg_catalog.jsonb");
    else if (m->nprops >= 0)
    {
        appendStringInfoString(&q, "pg_catalog.jsonb_build_object(");
        for (i = 0; i < m->nprops; i++)
            appendStringInfo(&q, "%s%s::pg_catalog.text, s.%s", i > 0 ? ", " : "",
                             quote_literal_cstr(m->prop_cols[i]),
                             quote_identifier(m->prop_srcs[i]));
        appendStringInfoChar(&q, ')');
    }
    else
    {
        appendStringInfoString(&q, "pg_catalog.to_jsonb(s.*)");
        for (i = 0; i < m->nkeys; i++)
            appendStringInfo(&q, " OPERATOR(pg_catalog.-) %s::pg_catalog.text",
                             quote_literal_cstr(m->key_cols[i]));
    }
    if (values)
        ext_append_vector_props(&q, m);
    appendStringInfoString(&q, " FROM ROWS FROM (pg_catalog.unnest($1::pg_catalog.int8[])");
    for (i = 0; i < m->nkeys; i++)
        appendStringInfo(&q, ", pg_catalog.unnest($%d::pg_catalog.text[])", i + 2);
    appendStringInfoString(&q, ") AS k (node_id");
    for (i = 0; i < m->nkeys; i++)
        appendStringInfo(&q, ", k%d", i + 1);
    appendStringInfo(&q, ") JOIN %s s ON ", quote_qualified_identifier(nsp, rel));
    for (i = 0; i < m->nkeys; i++)
        appendStringInfo(&q, "%ss.%s OPERATOR(pg_catalog.=) k.k%d::%s", i > 0 ? " AND " : "",
                         quote_identifier(m->key_cols[i]), i + 1,
                         format_type_be_qualified(key_types[i]));

    argtypes[0] = INT8ARRAYOID;
    for (i = 0; i < m->nkeys; i++)
        argtypes[i + 1] = TEXTARRAYOID;
    /* No parallel plan: this runs inside a scan, perhaps in a worker.  The
     * plan is always generic: its shape does not depend on the arrays, and
     * a custom plan would be planned afresh for every read. */
    plan = SPI_prepare_cursor(q.data, m->nkeys + 1, argtypes, CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL)
        elog(ERROR, "the source read of \"%s\" could not be prepared: %s",
             rel, SPI_result_code_string(SPI_result));
    SPI_keepplan(plan);
    pfree(q.data);
    if (values)
        m->plan = plan;
    else
        m->xplan = plan;
    m->plan_nsp = MemoryContextStrdup(ext_cxt, nsp);
    m->plan_rel = MemoryContextStrdup(ext_cxt, rel);
    memcpy(m->plan_key_types, key_types, sizeof(Oid) * m->nkeys);
    memcpy(m->plan_atts, atts, sizeof(AttrNumber) * natts);
    return plan;
}

static SPIPlanPtr
ext_keys_read_plan(void)
{
    Oid     maprel = pdb_relid("pdb_mapped_node_map");
    Oid     argtypes[2] = {INT4OID, INT8ARRAYOID};
    char   *q;

    if (ext_keys_plan != NULL)
        return ext_keys_plan;
    if (!OidIsValid(maprel))
        elog(ERROR, "pdb_mapped_node_map not found");
    q = psprintf("SELECT node_id, source_schema, source_table, source_pk FROM %s "
                 "WHERE graph_id OPERATOR(pg_catalog.=) $1 "
                 "AND node_id OPERATOR(pg_catalog.=) ANY ($2) AND deleted_at IS NULL",
                 quote_qualified_identifier(get_namespace_name(get_rel_namespace(maprel)),
                                            "pdb_mapped_node_map"));
    ext_keys_plan = SPI_prepare_cursor(q, 2, argtypes, CURSOR_OPT_GENERIC_PLAN);
    if (ext_keys_plan == NULL)
        elog(ERROR, "the key read of a topology graph could not be prepared: %s",
             SPI_result_code_string(SPI_result));
    SPI_keepplan(ext_keys_plan);
    pfree(q);
    return ext_keys_plan;
}

static SPIPlanPtr
ext_key_lookup_plan(void)
{
    Oid     maprel = pdb_relid("pdb_mapped_node_map");
    Oid     argtypes[4] = {INT4OID, TEXTOID, TEXTOID, TEXTARRAYOID};
    char   *q;

    if (ext_key_plan != NULL)
        return ext_key_plan;
    if (!OidIsValid(maprel))
        elog(ERROR, "pdb_mapped_node_map not found");
    q = psprintf("SELECT node_id FROM %s "
                 "WHERE graph_id OPERATOR(pg_catalog.=) $1 "
                 "AND source_schema OPERATOR(pg_catalog.=) $2 "
                 "AND source_table OPERATOR(pg_catalog.=) $3 "
                 "AND source_pk OPERATOR(pg_catalog.=) $4 AND deleted_at IS NULL",
                 quote_qualified_identifier(get_namespace_name(get_rel_namespace(maprel)),
                                            "pdb_mapped_node_map"));
    ext_key_plan = SPI_prepare_cursor(q, 4, argtypes, CURSOR_OPT_GENERIC_PLAN);
    if (ext_key_plan == NULL)
        elog(ERROR, "the key lookup of a topology graph could not be prepared: %s",
             SPI_result_code_string(SPI_result));
    SPI_keepplan(ext_key_plan);
    pfree(q);
    return ext_key_plan;
}

/* The keys of nodes of any graph, with each one's graph: for the ends of a
 * relationship, whose nodes are named by id alone. */
static SPIPlanPtr
ext_keys_any_read_plan(void)
{
    Oid     maprel = pdb_relid("pdb_mapped_node_map");
    Oid     argtypes[1] = {INT8ARRAYOID};
    char   *q;

    if (ext_keys_any_plan != NULL)
        return ext_keys_any_plan;
    if (!OidIsValid(maprel))
        elog(ERROR, "pdb_mapped_node_map not found");
    q = psprintf("SELECT node_id, source_schema, source_table, source_pk, graph_id FROM %s "
                 "WHERE node_id OPERATOR(pg_catalog.=) ANY ($1) AND deleted_at IS NULL",
                 quote_qualified_identifier(get_namespace_name(get_rel_namespace(maprel)),
                                            "pdb_mapped_node_map"));
    ext_keys_any_plan = SPI_prepare_cursor(q, 1, argtypes, CURSOR_OPT_GENERIC_PLAN);
    if (ext_keys_any_plan == NULL)
        elog(ERROR, "the key read of a topology graph could not be prepared: %s",
             SPI_result_code_string(SPI_result));
    SPI_keepplan(ext_keys_any_plan);
    pfree(q);
    return ext_keys_any_plan;
}

/* A read of the map, as its owner.  The plan is made under that role too. */
static int
ext_map_run(SPIPlanPtr (*plan_of) (void), Datum *vals, Snapshot snap)
{
    Oid     save_userid;
    int     save_sec;
    int     nest;
    Oid     owner = ext_map_owner();
    int     ret;

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_snapshot(plan_of(), vals, NULL, snap, InvalidSnapshot,
                                   true, false, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

static ExtMapping *
ext_mapping_of(int32 gid, const char *schema, const char *table)
{
    int     i;

    for (i = 0; i < ext_nmaps; i++)
        if (ext_maps[i].graph_id == gid && strcmp(ext_maps[i].schema, schema) == 0 &&
            strcmp(ext_maps[i].table, table) == 0)
            return &ext_maps[i];
    return NULL;
}

/* The ids of one read, grouped by the mapping that holds them. */
typedef struct ExtGroup
{
    int     n, cap;
    Datum  *ids;
    Datum  *keys[PDB_EXTERNAL_MAX_KEYS];
} ExtGroup;

static void
ext_group_add(ExtGroup *g, const ExtMapping *m, int64 id, ArrayType *pk)
{
    Datum  *elems;
    bool   *nulls;
    int     n, i;

    deconstruct_array(pk, TEXTOID, -1, false, TYPALIGN_INT, &elems, &nulls, &n);
    if (n != m->nkeys)
        elog(ERROR, "node %lld holds %d key values for %d key columns",
             (long long) id, n, m->nkeys);
    if (g->n == g->cap)
    {
        g->cap = g->cap > 0 ? g->cap * 2 : 16;
        g->ids = g->ids ? repalloc_huge(g->ids, sizeof(Datum) * g->cap)
            : palloc_extended(sizeof(Datum) * g->cap, MCXT_ALLOC_HUGE);
        for (i = 0; i < m->nkeys; i++)
            g->keys[i] = g->keys[i] ? repalloc_huge(g->keys[i], sizeof(Datum) * g->cap)
                : palloc_extended(sizeof(Datum) * g->cap, MCXT_ALLOC_HUGE);
    }
    g->ids[g->n] = Int64GetDatum(id);
    for (i = 0; i < m->nkeys; i++)
        g->keys[i][g->n] = nulls[i] ? CStringGetTextDatum("") : elems[i];
    g->n++;
}

/* The key half, as the map's owner: fills groups[], one per mapping. */
static void
ext_read_keys(int32 gid, const char *label, const int64 *ids, int n, Snapshot snap,
              ExtGroup *groups)
{
    Datum  *idd = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
    Datum   vals[2];
    int     i, ret;
    uint64  r;

    for (i = 0; i < n; i++)
        idd[i] = Int64GetDatum(ids[i]);
    vals[0] = Int32GetDatum(gid);
    vals[1] = PointerGetDatum(construct_array(idd, n, INT8OID, sizeof(int64), true,
                                              TYPALIGN_DOUBLE));

    ret = ext_map_run(ext_keys_read_plan, vals, snap);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the key read of a topology graph failed: %s",
             SPI_result_code_string(ret));

    for (r = 0; r < SPI_processed; r++)
    {
        HeapTuple   row = SPI_tuptable->vals[r];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        isnull;
        int64       id = DatumGetInt64(SPI_getbinval(row, td, 1, &isnull));
        char       *schema = SPI_getvalue(row, td, 2);
        char       *table = SPI_getvalue(row, td, 3);
        Datum       pk = SPI_getbinval(row, td, 4, &isnull);
        ExtMapping *m = ext_mapping_of(gid, schema, table);

        if (m == NULL || (label != NULL && strcmp(m->label, label) != 0))
            continue;           /* a mapping since dropped, or another label's */
        ext_group_add(&groups[m - ext_maps], m, id, DatumGetArrayTypePCopy(pk));
    }
}

/*
 * A registration a restore brought back reads and writes no source until
 * pdb_mapped_graph_verify has checked it against the restored tables: the
 * restore resolved its source by name and could not judge the owner's
 * privileges or the rows.  Asked before every read of a source row and every
 * write to one.
 */
static void
ext_require_verified(ExtMapping *m)
{
    if (m->verified)
        return;
    ereport(ERROR,
            (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
             errmsg("graph %d reads its values from %s.%s, a registration a restore brought "
                    "back and nothing has verified yet", m->graph_id, m->schema, m->table),
             errhint("A superuser runs pdb_mapped_graph_verify() for the graph.")));
}

/* The source read under role's own rights, with no way to change them from a
 * value's output function. */
static int
ext_source_run(ExtMapping *m, Oid role, Datum *vals, Snapshot snap, bool values)
{
    Oid     save_userid;
    int     save_sec, nest, ret;

    ext_require_verified(m);

    /* Bring m->restricts and the owner's answer up to date for this
     * statement. */
    (void) pdb_topology_restricts();
    if (m->restricts && GetUserId() != GetOuterUserId())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("row security on \"%s\" applies here, and a topology graph "
                        "applies it only when the statement runs as its caller", m->table),
                 errdetail("A SECURITY DEFINER function, or a role set inside one, runs "
                           "as a role other than the caller, and the graph does not "
                           "combine two roles' policies.")));
    if (ext_v_owner)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("row security on a topology graph's source applies to the owner "
                        "of the graph's tables"),
                 errdetail("The owner reads the graph's keys and keeps it in step; a "
                           "policy on it would hide nodes from the graph itself."),
                 errhint("Exempt that role from the policies (BYPASSRLS, or its own "
                         "policy), or drop the graph.")));
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(role, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_snapshot(ext_source_plan(m, values), vals, NULL, snap,
                                   InvalidSnapshot, true, false, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    return ret;
}

/*
 * The role the statement runs as, when it is not the caller, must be allowed
 * too (see the top of the file).  The plan run over no keys reads nothing, and
 * the executor checks the table and column privileges at its start, the check
 * a read would get.
 */
static void
ext_check_running_role(ExtMapping *m, Oid role, Snapshot snap, bool values)
{
    Datum   none[PDB_EXTERNAL_MAX_KEYS + 1];
    int     i, ret;

    none[0] = PointerGetDatum(construct_empty_array(INT8OID));
    for (i = 0; i < m->nkeys; i++)
        none[i + 1] = PointerGetDatum(construct_empty_array(TEXTOID));
    ret = ext_source_run(m, role, none, snap, values);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the source check of \"%s\" failed: %s", m->table,
             SPI_result_code_string(ret));
}

/*
 * May the role read the source's keys?  Under row security a node exists for
 * a role when the role's read of its row shows it, and a role that may not
 * read the keys at all sees none of them: what the policy gives a role it
 * names nothing for, where SQL on the table would raise.  The judge meets
 * every node a scan emits, of any label and any graph, before the scan's
 * quals and the graph's membership join; raising there would refuse every
 * statement of a role not granted some other graph's source.
 */
static bool
ext_keys_readable(ExtMapping *m, Oid role)
{
    int     i;

    if (pg_class_aclcheck(m->source, role, ACL_SELECT) == ACLCHECK_OK)
        return true;
    for (i = 0; i < m->nkeys; i++)
    {
        AttrNumber  a = get_attnum(m->source, m->key_cols[i]);

        if (a == InvalidAttrNumber)
            return true;            /* the read itself raises the missing
                                     * column's error */
        if (pg_attribute_aclcheck(m->source, a, role, ACL_SELECT) != ACLCHECK_OK)
            return false;
    }
    return true;
}

/* The row half, as the caller.  props[] takes each id's container, in
 * outer; an id the source does not show stays NULL. */
static void
ext_read_rows(ExtMapping *m, const ExtGroup *g, Snapshot snap, HTAB *where,
              const int64 *ids, int n, Jsonb **props, MemoryContext outer, bool values)
{
    Datum   vals[PDB_EXTERNAL_MAX_KEYS + 1];
    Oid     caller = GetOuterUserId();
    int     i, ret;
    uint64  r;

    if (GetUserId() != caller)
        ext_check_running_role(m, GetUserId(), snap, values);
    /* m->restricts for this statement: GRANT and REVOKE advance the command
     * id the verdict is cached under, so it is never older than the grants
     * read below.  The plan first, so a source gone or changed still raises. */
    (void) pdb_topology_restricts();
    (void) ext_source_plan(m, values);
    if (m->restricts && !ext_keys_readable(m, caller))
        return;
    vals[0] = PointerGetDatum(construct_array(g->ids, g->n, INT8OID, sizeof(int64), true,
                                              TYPALIGN_DOUBLE));
    for (i = 0; i < m->nkeys; i++)
        vals[i + 1] = PointerGetDatum(construct_array(g->keys[i], g->n, TEXTOID, -1, false,
                                                      TYPALIGN_INT));

    ret = ext_source_run(m, caller, vals, snap, values);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the source read of \"%s\" failed: %s", m->table,
             SPI_result_code_string(ret));

    for (r = 0; r < SPI_processed; r++)
    {
        HeapTuple   row = SPI_tuptable->vals[r];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        isnull;
        int64       id = DatumGetInt64(SPI_getbinval(row, td, 1, &isnull));
        Datum       d = SPI_getbinval(row, td, 2, &isnull);
        int         at = -1;

        if (where != NULL)
        {
            int32  *e = hash_search(where, &id, HASH_FIND, NULL);

            if (e != NULL)
                at = e[2];      /* after the 8-byte key */
        }
        else
            for (i = 0; i < n && at < 0; i++)
                if (ids[i] == id)
                    at = i;
        if (at < 0 || isnull)
            continue;
        if (props[at] != NULL)
            ereport(ERROR,
                    (errcode(ERRCODE_UNIQUE_VIOLATION),
                     errmsg("a node's key matches more than one row of \"%s\"", m->table),
                     errhint("Registration requires a unique index on the key columns; "
                             "it has been dropped.")));
        {
            MemoryContext old = MemoryContextSwitchTo(outer);

            /* A column that is null is a property not set, as the store
             * keeps one: keys(n) and properties(n) leave it out.  A null
             * inside a list or map value stays. */
            props[at] = DatumGetJsonbPCopy(pdb_props_drop_nulls(d));
            MemoryContextSwitchTo(old);
        }
    }
}

/* Above this many ids a read looks each result up by hash. */
#define EXT_LINEAR_IDS 8

/*
 * The properties of the nodes of graph gid and this label among n ids, under
 * snap, in props[]: NULL for a node the source does not show this snapshot,
 * which is no row at all, and for an id of anything else.  The containers
 * live in the caller's context.  With values false the source is asked
 * whether each row is there and no value is read: a shown node gets {}.
 */
void
pdb_external_read(int32 gid, const char *label, const int64 *ids, int n, Snapshot snap,
                  Jsonb **props, bool values)
{
    MemoryContext outer = CurrentMemoryContext;
    HTAB   *where = NULL;
    int     i;

    memset(props, 0, sizeof(Jsonb *) * n);
    ext_ensure_loaded();
    if (ext_depth > 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_RECURSION),
                 errmsg("the source of a topology graph reads a topology graph")));
    ext_depth++;
    PG_TRY();
    {
        ExtGroup   *groups;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed reading a topology graph");
        groups = palloc_extended(sizeof(ExtGroup) * Max(ext_nmaps, 1),
                                 MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        if (n > EXT_LINEAR_IDS)
        {
            HASHCTL ctl;

            memset(&ctl, 0, sizeof(ctl));
            ctl.keysize = sizeof(int64);
            ctl.entrysize = sizeof(int64) + sizeof(int32) * 2;
            ctl.hcxt = CurrentMemoryContext;
            where = hash_create("topology graph read", n, &ctl,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                int32  *e = hash_search(where, &ids[i], HASH_ENTER, NULL);

                e[2] = i;
            }
        }
        ext_read_keys(gid, label, ids, n, snap, groups);
        for (i = 0; i < ext_nmaps; i++)
            if (groups[i].n > 0)
                ext_read_rows(&ext_maps[i], &groups[i], snap, where, ids, n, props, outer,
                              values);
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
}

/*
 * May this read see the nodes ids[] name, as the ends of relationships?
 * visible[i] is false for a node of a topology graph whose source a policy
 * restricts this read on, and whose row the source does not show under
 * snap, and for an id in_topology says is such a node but the map does not
 * name (fail closed).  Every other id is true.  Keys from the map as its
 * owner, rows from the source as the caller, as a value read.  The ids are
 * distinct.
 */
void
pdb_external_judge(const int64 *ids, int n, Snapshot snap, bool in_topology, bool *visible)
{
    int     i;

    for (i = 0; i < n; i++)
        visible[i] = true;
    if (n == 0 || !pdb_topology_restricts())
        return;
    if (ext_depth > 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_RECURSION),
                 errmsg("the source of a topology graph reads a topology graph")));
    ext_depth++;
    PG_TRY();
    {
        ExtGroup   *groups;
        bool       *named;
        bool       *asked;
        Jsonb     **shown;
        Datum       vals[1];
        Datum      *idd;
        HTAB       *where = NULL;
        int         ret;
        uint64      r;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed judging a topology graph's relationships");
        groups = palloc_extended(sizeof(ExtGroup) * Max(ext_nmaps, 1),
                                 MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        named = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        asked = palloc_extended(sizeof(bool) * n, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        shown = palloc_extended(sizeof(Jsonb *) * n, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        idd = palloc_extended(sizeof(Datum) * n, MCXT_ALLOC_HUGE);
        {
            HASHCTL ctl;

            memset(&ctl, 0, sizeof(ctl));
            ctl.keysize = sizeof(int64);
            ctl.entrysize = sizeof(int64) + sizeof(int32) * 2;
            ctl.hcxt = CurrentMemoryContext;
            where = hash_create("topology graph judgement", n, &ctl,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        }
        for (i = 0; i < n; i++)
        {
            int32  *e = hash_search(where, &ids[i], HASH_ENTER, NULL);

            e[2] = i;
            idd[i] = Int64GetDatum(ids[i]);
        }
        vals[0] = PointerGetDatum(construct_array(idd, n, INT8OID, sizeof(int64), true,
                                                  TYPALIGN_DOUBLE));
        ret = ext_map_run(ext_keys_any_read_plan, vals, snap);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "the key read of a topology graph failed: %s",
                 SPI_result_code_string(ret));
        for (r = 0; r < SPI_processed; r++)
        {
            HeapTuple   row = SPI_tuptable->vals[r];
            TupleDesc   td = SPI_tuptable->tupdesc;
            bool        isnull;
            int64       id = DatumGetInt64(SPI_getbinval(row, td, 1, &isnull));
            int32       gid = DatumGetInt32(SPI_getbinval(row, td, 5, &isnull));
            ExtMapping *m = ext_mapping_of(gid, SPI_getvalue(row, td, 2),
                                           SPI_getvalue(row, td, 3));
            int32      *e = hash_search(where, &id, HASH_FIND, NULL);

            if (m == NULL || e == NULL)
                continue;
            named[e[2]] = true;
            if (m->restricts)
            {
                asked[e[2]] = true;
                ext_group_add(&groups[m - ext_maps], m, id,
                              DatumGetArrayTypePCopy(SPI_getbinval(row, td, 4, &isnull)));
            }
        }
        for (i = 0; i < ext_nmaps; i++)
            if (groups[i].n > 0)
                ext_read_rows(&ext_maps[i], &groups[i], snap, where, ids, n, shown,
                              CurrentMemoryContext, false);
        for (i = 0; i < n; i++)
        {
            if (!named[i])
                visible[i] = !in_topology;
            else if (asked[i])
                visible[i] = shown[i] != NULL;
        }
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
}

static inline bool
ext_mapping_holds(const ExtMapping *m, int32 gid, const char *label)
{
    return m->graph_id == gid && strcmp(m->label, label) == 0;
}

/*
 * Does the map's text for this mapping's key stand for this value?  The map
 * holds col::text, and only a type whose text is the value's own can be
 * looked up by it.  numeric is not one (1 finds no '1.0'), nor bpchar (the
 * cast drops the blanks a value keeps).  Nor is a column whose type changed
 * since registration, as the map still holds the old type's text.  The
 * value's kind must match the column's too: a text key holding '05' can
 * equal the number 5 by a predicate's cast.
 */
static bool
ext_key_fits(const ExtMapping *m, const char *key, bool is_str)
{
    AttrNumber  att;
    Oid         type;

    if (m->nkeys != 1 || strcmp(m->key_cols[0], key) != 0 || !OidIsValid(m->source))
        return false;
    att = get_attnum(m->source, key);
    if (att == InvalidAttrNumber)
        return false;
    type = get_atttype(m->source, att);
    if (type != m->key_type)
        return false;
    if (is_str)
        return type == TEXTOID || type == VARCHAROID || type == UUIDOID;
    return type == INT2OID || type == INT4OID || type == INT8OID;
}

/* Most source rows one value lookup takes; past it the scan reads the label. */
#define EXT_VALUE_LOOKUP_MAX 1000

static bool ext_is_key(ExtMapping *m, const char *col);
static int  ext_prop_columns(ExtMapping *m, char ***out);

/*
 * Can the source's own index find the rows whose property `col` is this value?
 * The column is one of the mapping's property columns (not a key: that is the
 * map's), of a type whose equality with the literal is the predicate's -- text
 * or varchar for a string, an integer type for an integer -- and a plain btree
 * index, whole and not partial, leads with it.  *type_out is its type.
 */
static Oid
ext_rel_am(Oid relid)
{
    HeapTuple   t = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    Oid         am = InvalidOid;

    if (HeapTupleIsValid(t))
    {
        am = ((Form_pg_class) GETSTRUCT(t))->relam;
        ReleaseSysCache(t);
    }
    return am;
}

static bool
ext_value_fits(ExtMapping *m, const char *col, bool is_str, Oid *type_out)
{
    char      **cols;
    int         ncols, i;
    bool        listed = false;
    AttrNumber  att;
    Oid         type;
    Relation    rel;
    List       *idx;
    ListCell   *lc;
    bool        found = false;

    if (!OidIsValid(m->source) || ext_is_key(m, col))
        return false;
    ncols = ext_prop_columns(m, &cols);
    for (i = 0; i < ncols; i++)
        if (strcmp(cols[i], col) == 0)
            listed = true;
    if (!listed)
        return false;
    att = get_attnum(m->source, col);
    if (att == InvalidAttrNumber)
        return false;
    type = get_atttype(m->source, att);
    if (is_str ? !(type == TEXTOID || type == VARCHAROID)
               : !(type == INT2OID || type == INT4OID || type == INT8OID))
        return false;
    rel = table_open(m->source, AccessShareLock);
    idx = RelationGetIndexList(rel);
    foreach(lc, idx)
    {
        HeapTuple   it = SearchSysCache1(INDEXRELID, ObjectIdGetDatum(lfirst_oid(lc)));
        Form_pg_index ix;

        if (!HeapTupleIsValid(it))
            continue;
        ix = (Form_pg_index) GETSTRUCT(it);
        if (ix->indisvalid && ix->indnatts >= 1 && ix->indkey.values[0] == att &&
            heap_attisnull(it, Anum_pg_index_indpred, NULL) &&
            heap_attisnull(it, Anum_pg_index_indexprs, NULL) &&
            ext_rel_am(ix->indexrelid) == BTREE_AM_OID)
            found = true;
        ReleaseSysCache(it);
    }
    list_free(idx);
    table_close(rel, AccessShareLock);
    *type_out = type;
    return found;
}

/*
 * The keys, as the map's text[], of the source rows whose `col` is this value:
 * a read of the source as the caller, in a restricted operation, through the
 * column's index.  -1 when more than EXT_VALUE_LOOKUP_MAX match.
 */
static int
ext_value_keys(ExtMapping *m, const char *col, Oid type, const char *text_val,
               Datum **keys_out)
{
    StringInfoData q;
    Oid         save_userid;
    int         save_sec, nest, ret, k, n;
    Oid         argtypes[1] = {TEXTOID};
    Datum       args[1];
    Datum      *keys;
    MemoryContext caller_cxt = CurrentMemoryContext;

    ext_require_verified(m);
    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT ARRAY[");
    for (k = 0; k < m->nkeys; k++)
        appendStringInfo(&q, "%ss.%s::pg_catalog.text", k > 0 ? ", " : "",
                         quote_identifier(m->key_cols[k]));
    appendStringInfo(&q, "]::pg_catalog.text[] FROM %s s WHERE s.%s OPERATOR(pg_catalog.=) "
                     "$1::%s LIMIT %d",
                     quote_qualified_identifier(get_namespace_name(get_rel_namespace(m->source)),
                                                get_rel_name(m->source)),
                     quote_identifier(col), format_type_be_qualified(type),
                     EXT_VALUE_LOOKUP_MAX + 1);
    args[0] = CStringGetTextDatum(text_val);
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(GetOuterUserId(), save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_with_args(q.data, 1, argtypes, args, NULL, true, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the value lookup of a topology graph failed: %s",
             SPI_result_code_string(ret));
    if (SPI_processed > EXT_VALUE_LOOKUP_MAX)
        return -1;
    n = (int) SPI_processed;
    keys = MemoryContextAllocExtended(caller_cxt, sizeof(Datum) * Max(n, 1), MCXT_ALLOC_HUGE);
    for (k = 0; k < n; k++)
    {
        bool    isnull;
        Datum   d = SPI_getbinval(SPI_tuptable->vals[k], SPI_tuptable->tupdesc, 1, &isnull);

        keys[k] = isnull ? (Datum) 0 : datumCopy(d, false, -1);
    }
    *keys_out = keys;
    return n;
}

/*
 * The nodes of graph gid and this label whose key is this value, for a scan
 * that keeps its predicate.  The predicate decides every row, through the
 * ordinary value read, so this list can only drop rows.  It answers false,
 * and the scan reads the whole label, unless every mapping of the label can
 * find the value: through the map, when the key is the mapping's whole key
 * and the map's text can stand for the value (ext_key_fits), or through a
 * btree index on a property column of the source (ext_value_fits).  A key
 * the engine reserves (pdb_is_engine_key) answers false too: a predicate
 * reads _id as the node id, which is not the map's key.
 *
 * Every mapping's source read is run over no keys before any lookup, for the
 * caller and the role the statement runs as: the check a value read gets, with
 * its error, so a role the source refuses stops before the map, and cannot
 * tell a key that exists from one that does not.
 *
 * The lookup makes the scan's own SPI call, read-only with no snapshot given,
 * so it sees what the scan will.  ids is the caller's, for pfree.
 */
bool
pdb_external_key_ids(int32 gid, const char *label, const char *key, bool is_str,
                     const char *sval, int64 ival, int64 **ids_out, int *n_out)
{
    Snapshot    snap;
    Datum       vals[4];
    Datum       elem;
    int64      *ids;
    int         nmaps = 0;
    int         n = 0;
    int         cap;
    int         i;
    bool       *by_value;
    Oid        *value_type;
    bool        declined = false;

    *ids_out = NULL;
    *n_out = 0;
    if (!plexaridb_scan_topology_key || pdb_is_engine_key(key, strlen(key)) ||
        !ActiveSnapshotSet())
        return false;
    ext_ensure_loaded();
    if (ext_depth > 0)
        return false;
    /* Under a policy the scan asks the source for every node itself. */
    if (pdb_topology_restricts())
        return false;
    snap = GetActiveSnapshot();
    if (!IsMVCCSnapshot(snap))
        return false;
    /* Each mapping by its key through the map, or by an indexed property
     * column through the source's index (ext_value_fits); else none. */
    by_value = palloc_extended(sizeof(bool) * Max(ext_nmaps, 1), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    value_type = palloc_extended(sizeof(Oid) * Max(ext_nmaps, 1), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < ext_nmaps; i++)
    {
        if (!ext_mapping_holds(&ext_maps[i], gid, label))
            continue;
        if (!ext_key_fits(&ext_maps[i], key, is_str))
        {
            if (!ext_value_fits(&ext_maps[i], key, is_str, &value_type[i]))
                return false;
            by_value[i] = true;
        }
        nmaps++;
    }
    if (nmaps == 0)
        return false;

    cap = nmaps;
    ids = palloc_extended(sizeof(int64) * cap, MCXT_ALLOC_HUGE);
    elem = CStringGetTextDatum(is_str ? sval : psprintf(INT64_FORMAT, ival));
    vals[0] = Int32GetDatum(gid);
    vals[3] = PointerGetDatum(construct_array(&elem, 1, TEXTOID, -1, false, TYPALIGN_INT));
    ext_depth++;
    PG_TRY();
    {
        Oid     caller = GetOuterUserId();
        int     ret;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed reading a topology graph");
        for (i = 0; i < ext_nmaps; i++)
        {
            if (!ext_mapping_holds(&ext_maps[i], gid, label))
                continue;
            if (GetUserId() != caller)
                ext_check_running_role(&ext_maps[i], GetUserId(), snap, true);
            ext_check_running_role(&ext_maps[i], caller, snap, true);
        }
        for (i = 0; i < ext_nmaps; i++)
        {
            ExtMapping *m = &ext_maps[i];

            if (!ext_mapping_holds(m, gid, label))
                continue;
            vals[1] = CStringGetTextDatum(m->schema);
            vals[2] = CStringGetTextDatum(m->table);
            if (by_value[i])
            {
                Datum  *keys = NULL;
                int     nk = ext_value_keys(m, key, value_type[i],
                                            is_str ? sval : psprintf(INT64_FORMAT, ival), &keys);
                int     k;

                if (nk < 0)
                {
                    declined = true;
                    break;
                }
                for (k = 0; k < nk; k++)
                {
                    if (keys[k] == (Datum) 0)
                        continue;
                    vals[3] = keys[k];
                    ret = ext_map_run(ext_key_lookup_plan, vals, InvalidSnapshot);
                    if (ret != SPI_OK_SELECT)
                        elog(ERROR, "the key lookup of a topology graph failed: %s",
                             SPI_result_code_string(ret));
                    if (SPI_processed > 0)
                    {
                        bool    isnull;

                        if (n == cap)
                        {
                            cap *= 2;
                            ids = repalloc_huge(ids, sizeof(int64) * cap);
                        }
                        ids[n++] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                               SPI_tuptable->tupdesc, 1, &isnull));
                    }
                }
                continue;
            }
            vals[3] = PointerGetDatum(construct_array(&elem, 1, TEXTOID, -1, false, TYPALIGN_INT));
            ret = ext_map_run(ext_key_lookup_plan, vals, InvalidSnapshot);
            if (ret != SPI_OK_SELECT)
                elog(ERROR, "the key lookup of a topology graph failed: %s",
                     SPI_result_code_string(ret));
            if (SPI_processed > 0)
            {
                bool    isnull;

                if (n == cap)
                {
                    cap *= 2;
                    ids = repalloc_huge(ids, sizeof(int64) * cap);
                }
                ids[n++] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                                       SPI_tuptable->tupdesc, 1, &isnull));
            }
        }
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
    if (declined)
    {
        pfree(ids);
        return false;
    }
    ext_key_lookups++;
    *ids_out = ids;
    *n_out = n;
    return true;
}

/*
 * A write to a topology node's values goes to its source row.
 *
 * Both roles a read checks must hold the grants the statement needs: the
 * caller and the role the statement runs as.  The check reads the catalogs
 * and runs nothing, since a statement run over no rows still fires its
 * statement triggers.  The statement then runs as the table's owner, under
 * the restricted flag, as PostgreSQL's maintenance commands run: the owner's
 * triggers, defaults and checks are the owner's code, and an administrator
 * whose Cypher reached this graph must not run them with its own rights.
 * A source with row security on is refused (ext_write_target): the owner's
 * write would not be bound by the policies the writer is.
 */
static bool
ext_role_may(Oid relid, AttrNumber att, Oid role, AclMode mode)
{
    if (pg_class_aclcheck(relid, role, mode) == ACLCHECK_OK)
        return true;
    return att != InvalidAttrNumber && pg_attribute_aclcheck(relid, att, role, mode) == ACLCHECK_OK;
}

static void
ext_write_may(ExtMapping *m, AttrNumber att, const char *col, AclMode mode, const char *what)
{
    Oid     roles[2] = {GetUserId(), GetOuterUserId()};
    int     i;

    for (i = 0; i < 2; i++)
        if (!ext_role_may(m->source, att, roles[i], mode))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("permission denied to %s column \"%s\" of \"%s\"", what, col, m->table),
                     errdetail("A write to a topology graph's node is a write to its source "
                               "table, and role \"%s\" may not make it.",
                               GetUserNameFromId(roles[i], false))));
}

/* The property columns of a mapping, as names: those it lists, or every
 * live column but its keys. */
static int
ext_prop_columns(ExtMapping *m, char ***out)
{
    Relation    rel;
    TupleDesc   td;
    char      **cols;
    int         n = 0, i, k;

    if (m->nprops >= 0)
    {
        *out = m->prop_cols;
        return m->nprops;
    }
    rel = table_open(m->source, AccessShareLock);
    td = RelationGetDescr(rel);
    cols = palloc_extended(sizeof(char *) * Max(td->natts, 1), MCXT_ALLOC_HUGE);
    for (i = 0; i < td->natts; i++)
    {
        Form_pg_attribute a = TupleDescAttr(td, i);
        bool    key = false;

        if (a->attisdropped)
            continue;
        for (k = 0; k < m->nkeys; k++)
            if (strcmp(NameStr(a->attname), m->key_cols[k]) == 0)
                key = true;
        if (!key)
            cols[n++] = pstrdup(NameStr(a->attname));
    }
    table_close(rel, AccessShareLock);
    *out = cols;
    return n;
}

static bool
ext_is_key(ExtMapping *m, const char *col)
{
    int     k;

    for (k = 0; k < m->nkeys; k++)
        if (strcmp(m->key_cols[k], col) == 0)
            return true;
    return false;
}

/* The column a written property names, refused unless the graph reads it
 * as a property and a write can set it. */
static AttrNumber
ext_write_column(ExtMapping *m, char **props, int nprops, const char *col, JsonbValue *v,
                 bool key_ok)
{
    HeapTuple   tp;
    Form_pg_attribute a;
    AttrNumber  att;
    Oid         base;
    bool        listed = false;
    int         i;

    if (ext_is_key(m, col) && !key_ok)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("\"%s\" is a key of \"%s\", and a node's key is its identity", col, m->table),
                 errhint("Change the key in the source table.")));
    listed = ext_is_key(m, col);
    for (i = 0; i < nprops; i++)
        if (strcmp(props[i], col) == 0)
            listed = true;
    tp = SearchSysCacheAttName(m->source, ext_prop_source(m, col));
    if (!listed || !HeapTupleIsValid(tp))
    {
        if (HeapTupleIsValid(tp))
            ReleaseSysCache(tp);
        ereport(ERROR,
                (errcode(ERRCODE_UNDEFINED_COLUMN),
                 errmsg("graph %d keeps its values in \"%s\", and it has no property column \"%s\"",
                        m->graph_id, m->table, col),
                 errhint("A topology graph's properties are its source table's columns.")));
    }
    a = (Form_pg_attribute) GETSTRUCT(tp);
    att = a->attnum;
    if (a->attgenerated != '\0' || a->attidentity == ATTRIBUTE_IDENTITY_ALWAYS)
    {
        ReleaseSysCache(tp);
        ereport(ERROR,
                (errcode(ERRCODE_GENERATED_ALWAYS),
                 errmsg("column \"%s\" of \"%s\" is generated, and cannot be written", col, m->table)));
    }
    base = getBaseType(a->atttypid);
    ReleaseSysCache(tp);
    /* A list or a map into a column that holds neither would be stored as
     * its JSON text and read back as a string.  A list into a pgvector
     * column is its vector: the list's text is the type's input, and the
     * read gives the column back as a list (ext_append_vector_props). */
    if (v != NULL && v->type == jbvBinary && base != JSONOID && base != JSONBOID &&
        get_element_type(base) == InvalidOid && get_typtype(base) != TYPTYPE_COMPOSITE &&
        !(JsonContainerIsArray(v->val.binary.data) &&
          ext_is_vector_type(base, ext_vector_namespace())))
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("column \"%s\" of \"%s\" is %s, and cannot hold a list or a map",
                        col, m->table, format_type_be(base))));
    return att;
}

/*
 * Checks the source a write runs on: it is still a table with its keys (the
 * read's own checks), with no row security for either role.  Returns its
 * owner, and sets *nsp and *relname to its current names.
 */
static Oid
ext_write_target(ExtMapping *m, char **nsp, char **relname)
{
    Relation    rel;
    Oid         owner;
    Oid         roles[2] = {GetUserId(), GetOuterUserId()};

    (void) ext_source_plan(m, true);
    rel = table_open(m->source, RowExclusiveLock);
    owner = rel->rd_rel->relowner;
    if (rel->rd_rel->relrowsecurity ||
        check_enable_rls(m->source, roles[0], false) == RLS_ENABLED ||
        check_enable_rls(m->source, roles[1], false) == RLS_ENABLED)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("row security is on for \"%s\", and a topology graph does not "
                        "write it through Cypher", m->table),
                 errdetail("A Cypher write runs as the table's owner, whom its policies do "
                           "not bind, so it could reach a row the writer cannot see."),
                 errhint("Write the table with SQL; the graph follows at its next refresh.")));
    table_close(rel, NoLock);
    *nsp = get_namespace_name(get_rel_namespace(m->source));
    *relname = get_rel_name(m->source);
    return owner;
}

/* A right on the whole table, for both roles: DELETE, or an INSERT that
 * names no column, which any column's grant allows. */
static void
ext_table_may(ExtMapping *m, AclMode mode, const char *what)
{
    Oid     roles[2] = {GetUserId(), GetOuterUserId()};
    int     i;

    for (i = 0; i < 2; i++)
        if (pg_class_aclcheck(m->source, roles[i], mode) != ACLCHECK_OK &&
            (mode != ACL_INSERT ||
             pg_attribute_aclcheck_all(m->source, roles[i], mode, ACLMASK_ANY) != ACLCHECK_OK))
            ereport(ERROR,
                    (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                     errmsg("permission denied to %s rows of \"%s\"", what, m->table),
                     errdetail("A write to a topology graph's node is a write to its source "
                               "table, and role \"%s\" may not make it.",
                               GetUserNameFromId(roles[i], false))));
}

/* A write reads the row's properties back and finds the row by its keys,
 * so both roles need SELECT on those columns, as a read does. */
static void
ext_read_may(ExtMapping *m, char **pcols, int npcols)
{
    int     i;

    for (i = 0; i < npcols; i++)
        ext_write_may(m, get_attnum(m->source, ext_prop_source(m, pcols[i])),
                      ext_prop_source(m, pcols[i]), ACL_SELECT, "read");
    for (i = 0; i < m->nkeys; i++)
        ext_write_may(m, get_attnum(m->source, m->key_cols[i]), m->key_cols[i], ACL_SELECT, "read");
}

/* s.<key> = $n::text::<its type> AND ..., the first key at parameter first. */
static void
ext_append_key_match(StringInfo q, ExtMapping *m, int first)
{
    int     i;

    for (i = 0; i < m->nkeys; i++)
        appendStringInfo(q, "%ss.%s OPERATOR(pg_catalog.=) $%d::pg_catalog.text::%s",
                         i > 0 ? " AND " : "", quote_identifier(m->key_cols[i]), first + i,
                         format_type_be_qualified(get_atttype(m->source,
                                                              get_attnum(m->source, m->key_cols[i]))));
}

/* pgvector's schema, or InvalidOid when it is not installed. */
static Oid
ext_vector_namespace(void)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    Oid         nsp = InvalidOid;

    rel = table_open(ExtensionRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_extension_extname, BTEqualStrategyNumber,
                F_NAMEEQ, CStringGetDatum("vector"));
    scan = systable_beginscan(rel, ExtensionNameIndexId, true, NULL, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
        nsp = ((Form_pg_extension) GETSTRUCT(tup))->extnamespace;
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return nsp;
}

/* Whether typ is pgvector's vector or halfvec (vnsp: pgvector's schema). */
static bool
ext_is_vector_type(Oid typ, Oid vnsp)
{
    HeapTuple   tt;
    bool        vec = false;

    if (!OidIsValid(vnsp))
        return false;
    tt = SearchSysCache1(TYPEOID, ObjectIdGetDatum(typ));
    if (HeapTupleIsValid(tt))
    {
        Form_pg_type t = (Form_pg_type) GETSTRUCT(tt);

        vec = t->typnamespace == vnsp &&
            (strcmp(NameStr(t->typname), "vector") == 0 ||
             strcmp(NameStr(t->typname), "halfvec") == 0);
        ReleaseSysCache(tt);
    }
    return vec;
}

static bool
ext_name_in(const char *name, char **list, int n)
{
    int i;

    for (i = 0; i < n; i++)
        if (strcmp(list[i], name) == 0)
            return true;
    return false;
}

/*
 * The source's pgvector columns as lists of floats.  jsonb renders a vector
 * or halfvec by its output function, a string Cypher's vector functions
 * cannot score; the fragment appended here (|| replaces the key) gives each
 * such property its float4[] (halfvec through vector), the type named
 * through pgvector's schema.  It is the same rule as copy mode's
 * _pdb_mapped_vector_props; the regression test plexaridb_mapped_graph
 * checks that the two agree.
 */
static void
ext_append_vector_props(StringInfo q, ExtMapping *m)
{
    Oid         vnsp = ext_vector_namespace();
    AttrNumber  a;
    int         n = 0;

    if (!OidIsValid(vnsp))
        return;
    for (a = 1;; a++)
    {
        HeapTuple   at = SearchSysCache2(ATTNUM, ObjectIdGetDatum(m->source), Int16GetDatum(a));
        Form_pg_attribute att;

        if (!HeapTupleIsValid(at))
            break;
        att = (Form_pg_attribute) GETSTRUCT(at);
        if (!att->attisdropped && ext_is_vector_type(att->atttypid, vnsp) && (m->nprops >= 0 ? ext_name_in(NameStr(att->attname), m->prop_srcs, m->nprops)
                                   : !ext_name_in(NameStr(att->attname), m->key_cols, m->nkeys)))
        {
            const char *prop = NameStr(att->attname);
            int         i;

            for (i = 0; i < m->nprops; i++)
                if (strcmp(m->prop_srcs[i], prop) == 0)
                    prop = m->prop_cols[i];
            appendStringInfoString(q, n == 0 ? " OPERATOR(pg_catalog.||) pg_catalog.jsonb_build_object("
                                             : ", ");
            appendStringInfo(q, "%s::pg_catalog.text, pg_catalog.to_jsonb(s.%s::%s.vector::pg_catalog.float4[])",
                             quote_literal_cstr(prop),
                             quote_identifier(NameStr(att->attname)),
                             quote_identifier(get_namespace_name(vnsp)));
            n++;
        }
        ReleaseSysCache(at);
    }
    if (n > 0)
        appendStringInfoChar(q, ')');
}

/* The row's properties from alias s, as the read projects them. */
static void
ext_append_props(StringInfo q, ExtMapping *m)
{
    int     i;

    if (m->nprops >= 0)
    {
        appendStringInfoString(q, "pg_catalog.jsonb_build_object(");
        for (i = 0; i < m->nprops; i++)
            appendStringInfo(q, "%s%s::pg_catalog.text, s.%s", i > 0 ? ", " : "",
                             quote_literal_cstr(m->prop_cols[i]),
                             quote_identifier(m->prop_srcs[i]));
        appendStringInfoChar(q, ')');
    }
    else
    {
        appendStringInfoString(q, "pg_catalog.to_jsonb(s.*)");
        for (i = 0; i < m->nkeys; i++)
            appendStringInfo(q, " OPERATOR(pg_catalog.-) %s::pg_catalog.text",
                             quote_literal_cstr(m->key_cols[i]));
    }
    ext_append_vector_props(q, m);
}

/* A node's key values, the map's text[], into args[] and argtypes[] from at. */
static void
ext_key_args(ExtMapping *m, Datum pk, Datum *args, Oid *argtypes, int at)
{
    Datum      *keyvals;
    int         nkeyvals, i;

    deconstruct_array(DatumGetArrayTypeP(pk), TEXTOID, -1, false, TYPALIGN_INT,
                      &keyvals, NULL, &nkeyvals);
    if (nkeyvals != m->nkeys)
        elog(ERROR, "a node of \"%s\" has %d key values for %d key columns",
             m->table, nkeyvals, m->nkeys);
    for (i = 0; i < m->nkeys; i++)
    {
        args[at + i] = keyvals[i];
        argtypes[at + i] = TEXTOID;
    }
}

/*
 * Run a write as the source's owner, under the owner's pinned path: the
 * writer's search_path must not decide what an unqualified name in the
 * owner's trigger or default resolves to, as PostgreSQL pins its own
 * maintenance commands.  Exactly one row, or it raises.
 */
static void
ext_run_as_owner(ExtMapping *m, Oid owner, const char *sql, int nargs, Oid *argtypes,
                 Datum *args, int expect)
{
    Oid     save_userid;
    int     save_sec, nest, ret;

    ext_require_verified(m);

    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_with_args(sql, nargs, argtypes, args, NULL, false, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (ret != expect)
        elog(ERROR, "the write to \"%s\" failed: %s", m->table, SPI_result_code_string(ret));
    if (SPI_processed == 0 && expect == SPI_OK_INSERT_RETURNING)
        ereport(ERROR,
                (errcode(ERRCODE_TRIGGERED_ACTION_EXCEPTION),
                 errmsg("a trigger on \"%s\" skipped the insert, so no node was created",
                        m->table)));
    if (SPI_processed == 0)
        ereport(ERROR,
                (errcode(ERRCODE_NO_DATA_FOUND),
                 errmsg("the source row of this node in \"%s\" is gone, or not visible to this statement",
                        m->table),
                 errhint("The graph follows its source within a refresh.")));
    if (SPI_processed > 1)
        ereport(ERROR,
                (errcode(ERRCODE_UNIQUE_VIOLATION),
                 errmsg("a node's key matches more than one row of \"%s\"", m->table),
                 errhint("Registration requires a unique index on the key columns; "
                         "it has been dropped.")));
}

/*
 * A map of properties to values as a map of the source's columns to them: a
 * listed property whose column was renamed is written under the column's
 * name, which jsonb_populate_record reads.  Nested maps keep their keys.
 */
static Jsonb *
ext_patch_columns(ExtMapping *m, Jsonb *patch)
{
    JsonbParseState *st = NULL;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbValue *res = NULL;
    JsonbIteratorToken tok;
    bool        renamed = false;
    int         depth = 0;
    int         i;

    for (i = 0; i < m->nprops; i++)
        if (strcmp(m->prop_cols[i], m->prop_srcs[i]) != 0)
            renamed = true;
    if (!renamed || patch == NULL)
        return patch;
    it = JsonbIteratorInit(&patch->root);
    while ((tok = JsonbIteratorNext(&it, &v, false)) != WJB_DONE)
    {
        if (tok == WJB_BEGIN_OBJECT || tok == WJB_BEGIN_ARRAY)
            depth++;
        else if (tok == WJB_END_OBJECT || tok == WJB_END_ARRAY)
            depth--;
        else if (tok == WJB_KEY && depth == 1)
        {
            const char *col = ext_prop_source(m, pnstrdup(v.val.string.val, v.val.string.len));

            v.val.string.val = pstrdup(col);
            v.val.string.len = strlen(col);
        }
        res = pushJsonbValue(&st, tok, tok < WJB_BEGIN_ARRAY ? &v : NULL);
    }
    return JsonbValueToJsonb(res);
}

/*
 * Set the source row's columns from patch, a map of property to value, a
 * null clearing its column.  With replace, every property column patch does
 * not name is cleared too.  *props is the row's properties afterwards, as a
 * read gives them, in the caller's context.
 */
static void
ext_write_row(ExtMapping *m, Datum pk, Jsonb *patch, bool replace, Jsonb **props,
              MemoryContext outer)
{
    Oid         owner;
    char       *nsp, *relname;
    char      **pcols;
    int         npcols, nset = 0, i;
    char      **set_cols;
    JsonbIterator *it;
    JsonbValue  v;
    JsonbIteratorToken tok;
    StringInfoData q;
    Datum       args[PDB_EXTERNAL_MAX_KEYS + 1];
    Oid         argtypes[PDB_EXTERNAL_MAX_KEYS + 1];

    owner = ext_write_target(m, &nsp, &relname);

    npcols = ext_prop_columns(m, &pcols);
    set_cols = palloc_extended(sizeof(char *) * (npcols + JB_ROOT_COUNT(patch) + 1),
                               MCXT_ALLOC_HUGE);

    if (!JB_ROOT_IS_OBJECT(patch))
        elog(ERROR, "a topology write takes a map of properties");
    it = JsonbIteratorInit(&patch->root);
    while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
    {
        char       *col;
        AttrNumber  att;

        if (tok != WJB_KEY)
            continue;
        col = pnstrdup(v.val.string.val, v.val.string.len);
        tok = JsonbIteratorNext(&it, &v, true);
        att = ext_write_column(m, pcols, npcols, col, &v, false);
        ext_write_may(m, att, col, ACL_UPDATE, "write");
        set_cols[nset++] = pstrdup(ext_prop_source(m, col));
    }
    if (replace)
        for (i = 0; i < npcols; i++)
        {
            int     j;
            bool    named = false;
            HeapTuple tp;
            bool    notnull = false;
            AttrNumber att;

            for (j = 0; j < nset; j++)
                if (strcmp(set_cols[j], ext_prop_source(m, pcols[i])) == 0)
                    named = true;
            if (named)
                continue;
            /* A generated column follows the others; replace leaves it. */
            tp = SearchSysCacheAttName(m->source, ext_prop_source(m, pcols[i]));
            if (HeapTupleIsValid(tp))
            {
                Form_pg_attribute a = (Form_pg_attribute) GETSTRUCT(tp);
                bool    derived = a->attgenerated != '\0' ||
                                  a->attidentity == ATTRIBUTE_IDENTITY_ALWAYS;

                ReleaseSysCache(tp);
                if (derived)
                    continue;
            }
            att = ext_write_column(m, pcols, npcols, pcols[i], NULL, false);
            tp = SearchSysCacheAttNum(m->source, att);
            if (HeapTupleIsValid(tp))
            {
                notnull = ((Form_pg_attribute) GETSTRUCT(tp))->attnotnull;
                ReleaseSysCache(tp);
            }
            if (notnull)
                ereport(ERROR,
                        (errcode(ERRCODE_NOT_NULL_VIOLATION),
                         errmsg("SET n = map would clear column \"%s\" of \"%s\", which is NOT NULL",
                                pcols[i], m->table),
                         errhint("Name it in the map, or use SET n += map.")));
            ext_write_may(m, att, pcols[i], ACL_UPDATE, "write");
            set_cols[nset++] = pstrdup(ext_prop_source(m, pcols[i]));
        }
    ext_read_may(m, pcols, npcols);

    initStringInfo(&q);
    appendStringInfo(&q, "UPDATE %s s SET ", quote_qualified_identifier(nsp, relname));
    if (nset == 0)
        appendStringInfo(&q, "%s = s.%s", quote_identifier(m->key_cols[0]),
                         quote_identifier(m->key_cols[0]));
    for (i = 0; i < nset; i++)
        appendStringInfo(&q, "%s%s = r.%s", i > 0 ? ", " : "", quote_identifier(set_cols[i]),
                         quote_identifier(set_cols[i]));
    appendStringInfo(&q, " FROM pg_catalog.jsonb_populate_record(NULL::%s, $1) r WHERE ",
                     quote_qualified_identifier(nsp, relname));
    ext_append_key_match(&q, m, 2);
    appendStringInfoString(&q, " RETURNING ");
    ext_append_props(&q, m);

    args[0] = JsonbPGetDatum(ext_patch_columns(m, patch));
    argtypes[0] = JSONBOID;
    ext_key_args(m, pk, args, argtypes, 1);

    ext_run_as_owner(m, owner, q.data, m->nkeys + 1, argtypes, args, SPI_OK_UPDATE_RETURNING);
    {
        bool    isnull;
        Datum   d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
        MemoryContext old = MemoryContextSwitchTo(outer);

        *props = isnull ? NULL : DatumGetJsonbPCopy(pdb_props_drop_nulls(d));
        MemoryContextSwitchTo(old);
    }
    pfree(q.data);
}

/* The mapping and key of node_id in graph gid, the key copied into the
 * current context; NULL when it is no mapped node.  SPI is connected. */
static ExtMapping *
ext_node_source(int32 gid, int64 node_id, Datum *pk)
{
    Datum       vals[2];
    int         ret;
    ExtMapping *m = NULL;

    vals[0] = Int32GetDatum(gid);
    vals[1] = PointerGetDatum(construct_array(&node_id, 1, INT8OID, sizeof(int64), true,
                                              TYPALIGN_DOUBLE));
    ret = ext_map_run(ext_keys_read_plan, vals, InvalidSnapshot);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "the key read of a topology graph failed: %s", SPI_result_code_string(ret));
    if (SPI_processed == 1)
    {
        HeapTuple   row = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        isnull;
        Datum       d = SPI_getbinval(row, td, 4, &isnull);

        m = ext_mapping_of(gid, SPI_getvalue(row, td, 2), SPI_getvalue(row, td, 3));
        if (isnull)
            m = NULL;
        else
            *pk = PointerGetDatum(DatumGetArrayTypePCopy(d));
    }
    return m;
}

/*
 * Write a topology node's values through to its source row: patch maps each
 * property to its new value, a null clearing it, and replace clears every
 * property it does not name.  False when node_id is no topology node of
 * graph gid, and nothing was written; true with *props the node's values
 * now, in the caller's context.
 */
bool
pdb_external_write_node(int32 gid, int64 node_id, Jsonb *patch, bool replace, Jsonb **props)
{
    MemoryContext outer = CurrentMemoryContext;
    bool    done = false;

    *props = NULL;
    if (!pdb_external_graph(gid))
        return false;
    if (ext_depth > 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_RECURSION),
                 errmsg("the source of a topology graph writes a topology graph")));
    ext_depth++;
    PG_TRY();
    {
        Datum       pk;
        ExtMapping *m;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed writing a topology graph");
        m = ext_node_source(gid, node_id, &pk);
        if (m != NULL)
        {
            ext_write_row(m, pk, patch, replace, props, outer);
            done = true;
        }
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
    return done;
}

/*
 * A node created or deleted at its source: the graph follows in this
 * transaction (_pdb_mapped_follow_node), the sync a refresh would run for
 * this key, so the node is there, or gone, for the rest of the statement.
 * It runs as the map's owner, as the map is the owner's alone, after the
 * write and outside its depth: the sync writes this graph's node rows, which
 * the access method reads through this file.  ExtFollow holds what it needs,
 * since the mapping list may reload once the depth is back to zero.
 */
typedef struct ExtFollow
{
    int32   graph_id;
    Oid     source;
    char   *schema;
    char   *table;
    Datum   pk;
} ExtFollow;

static void
ext_follow_set(ExtFollow *f, ExtMapping *m, Datum pk, MemoryContext outer)
{
    MemoryContext old;

    ext_require_verified(m);
    old = MemoryContextSwitchTo(outer);
    f->graph_id = m->graph_id;
    f->source = m->source;
    f->schema = pstrdup(m->schema);
    f->table = pstrdup(m->table);
    f->pk = PointerGetDatum(DatumGetArrayTypePCopy(pk));
    MemoryContextSwitchTo(old);
}

/* The node's id after the sync, or -1 when its row is gone. */
static int64
ext_follow(const ExtFollow *f)
{
    Oid     argtypes[5] = {INT4OID, OIDOID, TEXTOID, TEXTOID, TEXTARRAYOID};
    Datum   args[5];
    Oid     owner = pdb_rel_owner("pdb_mapped_node_map");
    Oid     save_userid;
    int     save_sec, nest, ret;
    int64   id = -1;
    char   *q;

    if (!OidIsValid(owner))
        elog(ERROR, "pdb_mapped_node_map not found");
    args[0] = Int32GetDatum(f->graph_id);
    args[1] = ObjectIdGetDatum(f->source);
    args[2] = CStringGetTextDatum(f->schema);
    args[3] = CStringGetTextDatum(f->table);
    args[4] = f->pk;
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed syncing a topology graph");
    q = psprintf("SELECT %s($1, $2, $3, $4, $5)", pdb_ext_qualified("_pdb_mapped_follow_node"));
    GetUserIdAndSecContext(&save_userid, &save_sec);
    nest = pdb_owner_search_path_pin();
    SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                           SECURITY_RESTRICTED_OPERATION);
    PG_TRY();
    {
        ret = SPI_execute_with_args(q, 5, argtypes, args, NULL, false, 0);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(save_userid, save_sec);
        pdb_owner_search_path_restore(nest);
    }
    PG_END_TRY();
    if (ret != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "the sync of a topology graph's node failed: %s", SPI_result_code_string(ret));
    {
        bool    isnull;
        Datum   d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);

        if (!isnull)
            id = DatumGetInt64(d);
    }
    SPI_finish();
    return id;
}

/* The sync a create or delete runs is the owner's tool, which a tenant
 * session may not run: a node it made would carry no tenant stamp. */
static void
ext_refuse_tenant(void)
{
    if (pdb_tenant_active())
        pdb_tenant_refuse_owner_tool("a node write to a topology graph");
}

/*
 * Delete the source row of a node.  A plain DELETE promises to touch no
 * other row, and a foreign key that cascades, or sets null or its default,
 * on a delete of this table would: it refuses.  DETACH DELETE lets the
 * source's own foreign keys act, and one that restricts raises its error.
 */
static void
ext_delete_row(ExtMapping *m, Datum pk, bool detach)
{
    Oid         owner;
    char       *nsp, *relname;
    StringInfoData q;
    Datum       args[PDB_EXTERNAL_MAX_KEYS];
    Oid         argtypes[PDB_EXTERNAL_MAX_KEYS];

    owner = ext_write_target(m, &nsp, &relname);
    ext_table_may(m, ACL_DELETE, "delete");
    ext_read_may(m, NULL, 0);
    if (!detach)
    {
        Oid     t = OIDOID;
        Datum   a = ObjectIdGetDatum(m->source);
        int     ret;

        ret = SPI_execute_with_args("SELECT c.conname::pg_catalog.text, "
                                    "c.conrelid::pg_catalog.regclass::pg_catalog.text "
                                    "FROM pg_catalog.pg_constraint c "
                                    "WHERE c.confrelid OPERATOR(pg_catalog.=) $1 "
                                    "AND c.contype OPERATOR(pg_catalog.=) 'f' "
                                    "AND c.confdeltype OPERATOR(pg_catalog.<>) 'a' "
                                    "AND c.confdeltype OPERATOR(pg_catalog.<>) 'r' LIMIT 1",
                                    1, &t, &a, NULL, true, 1);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "the foreign keys of \"%s\" could not be read: %s", m->table,
                 SPI_result_code_string(ret));
        if (SPI_processed > 0)
            ereport(ERROR,
                    (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                     errmsg("DELETE would let foreign key \"%s\" of %s change other rows",
                            SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1),
                            SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2)),
                     errdetail("It acts on a delete from \"%s\", and a plain DELETE removes "
                               "only the node.", m->table),
                     errhint("Use DETACH DELETE.")));
    }

    initStringInfo(&q);
    appendStringInfo(&q, "DELETE FROM %s s WHERE ", quote_qualified_identifier(nsp, relname));
    ext_append_key_match(&q, m, 1);
    ext_key_args(m, pk, args, argtypes, 0);
    ext_run_as_owner(m, owner, q.data, m->nkeys, argtypes, args, SPI_OK_DELETE);
    pfree(q.data);
}

/*
 * Insert a source row from a map of properties, which may name the keys;
 * a key it leaves out takes the column's default.  *pk is the new row's key
 * as the map holds it and *props its properties as a read gives them, both
 * in outer.
 */
static void
ext_create_row(ExtMapping *m, Jsonb *patch, Datum *pk, Jsonb **props, MemoryContext outer)
{
    Oid         owner;
    char       *nsp, *relname;
    char      **pcols;
    char      **cols;
    int         npcols, ncols = 0, i;
    StringInfoData q;
    Datum       arg;
    Oid         argtype = JSONBOID;

    owner = ext_write_target(m, &nsp, &relname);
    npcols = ext_prop_columns(m, &pcols);
    if (patch != NULL && !JB_ROOT_IS_OBJECT(patch))
        elog(ERROR, "a topology write takes a map of properties");
    cols = palloc_extended(sizeof(char *) * ((patch != NULL ? JB_ROOT_COUNT(patch) : 0) + 1),
                           MCXT_ALLOC_HUGE);
    if (patch != NULL)
    {
        JsonbIterator *it = JsonbIteratorInit(&patch->root);
        JsonbValue  v;
        JsonbIteratorToken tok;

        while ((tok = JsonbIteratorNext(&it, &v, true)) != WJB_DONE)
        {
            char       *col;
            AttrNumber  att;

            if (tok != WJB_KEY)
                continue;
            col = pnstrdup(v.val.string.val, v.val.string.len);
            tok = JsonbIteratorNext(&it, &v, true);
            att = ext_write_column(m, pcols, npcols, col, &v, true);
            ext_write_may(m, att, col, ACL_INSERT, "write");
            cols[ncols++] = pstrdup(ext_prop_source(m, col));
        }
    }
    if (ncols == 0)
        ext_table_may(m, ACL_INSERT, "insert");
    ext_read_may(m, pcols, npcols);

    initStringInfo(&q);
    appendStringInfo(&q, "INSERT INTO %s AS s ", quote_qualified_identifier(nsp, relname));
    if (ncols == 0)
        appendStringInfoString(&q, "DEFAULT VALUES");
    else
    {
        appendStringInfoChar(&q, '(');
        for (i = 0; i < ncols; i++)
            appendStringInfo(&q, "%s%s", i > 0 ? ", " : "", quote_identifier(cols[i]));
        appendStringInfoString(&q, ") SELECT ");
        for (i = 0; i < ncols; i++)
            appendStringInfo(&q, "%sr.%s", i > 0 ? ", " : "", quote_identifier(cols[i]));
        appendStringInfo(&q, " FROM pg_catalog.jsonb_populate_record(NULL::%s, $1) r",
                         quote_qualified_identifier(nsp, relname));
    }
    appendStringInfoString(&q, " RETURNING ARRAY[");
    for (i = 0; i < m->nkeys; i++)
        appendStringInfo(&q, "%ss.%s::pg_catalog.text", i > 0 ? ", " : "",
                         quote_identifier(m->key_cols[i]));
    appendStringInfoString(&q, "]::pg_catalog.text[], ");
    ext_append_props(&q, m);

    arg = patch != NULL ? JsonbPGetDatum(ext_patch_columns(m, patch)) : (Datum) 0;
    ext_run_as_owner(m, owner, q.data, ncols > 0 ? 1 : 0, &argtype, &arg,
                     SPI_OK_INSERT_RETURNING);
    pfree(q.data);
    {
        HeapTuple   row = SPI_tuptable->vals[0];
        TupleDesc   td = SPI_tuptable->tupdesc;
        bool        isnull;
        Datum       k = SPI_getbinval(row, td, 1, &isnull);
        Datum       d;
        MemoryContext old;

        if (isnull || array_contains_nulls(DatumGetArrayTypeP(k)))
            ereport(ERROR,
                    (errcode(ERRCODE_NOT_NULL_VIOLATION),
                     errmsg("the new row of \"%s\" has a null key, and names no node", m->table),
                     errhint("Give the key, or give its column a default.")));
        d = SPI_getbinval(row, td, 2, &isnull);
        old = MemoryContextSwitchTo(outer);
        *pk = PointerGetDatum(DatumGetArrayTypePCopy(k));
        *props = isnull ? NULL : DatumGetJsonbPCopy(pdb_props_drop_nulls(d));
        MemoryContextSwitchTo(old);
    }
}

/*
 * Delete a topology node by deleting its source row (ext_delete_row), and
 * its relationships with it.  False when node_id is no topology node of
 * graph gid, and nothing was written.
 */
bool
pdb_external_delete_node(int32 gid, int64 node_id, bool detach)
{
    MemoryContext outer = CurrentMemoryContext;
    ExtFollow   f;
    bool        done = false;

    if (!pdb_external_graph(gid))
        return false;
    ext_refuse_tenant();
    if (ext_depth > 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_RECURSION),
                 errmsg("the source of a topology graph writes a topology graph")));
    ext_depth++;
    PG_TRY();
    {
        Datum       pk;
        ExtMapping *m;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed writing a topology graph");
        m = ext_node_source(gid, node_id, &pk);
        if (m != NULL)
        {
            ext_delete_row(m, pk, detach);
            ext_follow_set(&f, m, pk, outer);
            done = true;
        }
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
    if (done && ext_follow(&f) >= 0)
        elog(ERROR, "node %lld of a topology graph outlived its source row", (long long) node_id);
    return done;
}

/*
 * Create a node of graph gid and this label by inserting its source row
 * (ext_create_row): props, which may be NULL, maps its properties, keys
 * included.  False when no mapping of the graph has the label.  True with
 * *node_id the new node and *props its values, in the caller's context.
 */
bool
pdb_external_create_node(int32 gid, const char *label, Jsonb *props_in, int64 *node_id,
                         Jsonb **props)
{
    MemoryContext outer = CurrentMemoryContext;
    ExtMapping *m = NULL;
    ExtFollow   f;
    int         i, n = 0;

    *props = NULL;
    *node_id = -1;
    if (!pdb_external_graph(gid))
        return false;
    for (i = 0; i < ext_nmaps; i++)
        if (ext_mapping_holds(&ext_maps[i], gid, label))
        {
            m = &ext_maps[i];
            n++;
        }
    if (n == 0)
        return false;
    if (n > 1)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("label \"%s\" names more than one source table in graph %d", label, gid),
                 errhint("Insert the row into the table that should hold it.")));
    ext_refuse_tenant();
    if (ext_depth > 0)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_RECURSION),
                 errmsg("the source of a topology graph writes a topology graph")));
    ext_depth++;
    PG_TRY();
    {
        Datum   pk;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed writing a topology graph");
        ext_create_row(m, props_in, &pk, props, outer);
        ext_follow_set(&f, m, pk, outer);
        SPI_finish();
    }
    PG_FINALLY();
    {
        ext_depth--;
    }
    PG_END_TRY();
    *node_id = ext_follow(&f);
    if (*node_id < 0)
        ereport(ERROR,
                (errcode(ERRCODE_NO_DATA_FOUND),
                 errmsg("the new row of \"%s\" is not visible to the graph's sync", f.table)));
    return true;
}

/* How many scans this session narrowed through the key map. */
PG_FUNCTION_INFO_V1(pdb_topology_key_lookups);
Datum
pdb_topology_key_lookups(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(ext_key_lookups);
}

/* Every write of the mappings tells every backend, as the graph catalog's
 * own trigger does: a relcache invalidation of the table. */
PG_FUNCTION_INFO_V1(pdb_mapped_mappings_changed);
Datum
pdb_mapped_mappings_changed(PG_FUNCTION_ARGS)
{
    TriggerData *trigdata = (TriggerData *) fcinfo->context;

    if (!CALLED_AS_TRIGGER(fcinfo))
        ereport(ERROR,
                (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
                 errmsg("pdb_mapped_mappings_changed: not called as a trigger")));
    CacheInvalidateRelcacheByRelid(RelationGetRelid(trigdata->tg_relation));
    PG_RETURN_POINTER(NULL);
}
