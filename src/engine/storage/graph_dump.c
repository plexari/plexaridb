/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * graph_dump.c -- pdb_graph_dump_am, the access method of pdb_graph_dump,
 * the one table through which pg_dump carries the graph.
 *
 * pg_dump writes an extension table's data only when the table is marked
 * with pg_extension_config_dump, and it orders marked tables by foreign
 * keys alone; marking the graph tables would load relationships before
 * their nodes.  So the graph travels through one marked table, whose rows
 * do not exist anywhere: reading it streams the graph, and writing it is
 * a restore.  sql/extension/030_graph_dump.sql creates the table.
 *
 * A read (pg_dump's COPY ... TO, or any SELECT) yields rows of (kind,
 * body).  The header row comes first; then the named graphs, the graphs
 * registered over the database's own tables (copy and topology mode) with
 * their node maps and the changes their sources logged that no refresh has
 * taken yet, the property graphs, the relationship types, the nodes, their
 * named-graph memberships, the nodes that left the default graph, the
 * relationships and their named-graph rows, each read through SQL cursors
 * under the snapshot the read runs with, so the whole stream is one
 * consistent graph; then an end row holding the count of each kind.
 * pg_dump reads the carrier and the source tables in one transaction under
 * one snapshot (its workers under the snapshot it exports), so a
 * registered graph's rows and node map agree with the source rows the same
 * dump restores.  Only a superuser
 * may read it, judged on both the current and the session's outer user: a
 * role that row security, a scope, a grant or a property mask confines
 * would otherwise either dump part of the graph or, read past those, all
 * of it.
 *
 * A write (pg_restore's COPY ... FROM, or psql running a plain dump's
 * INSERT statements) parks each row in _pdb_graph_dump_park.  A header row
 * empties the park first, so a restore run again starts clean.  The end
 * row checks the parked stream -- one header and first, the kinds in
 * order, the counts the end row states, the header's format -- and the
 * rows themselves, refuses into a database whose graph is not empty, then
 * writes the graph through the ordinary SQL paths of the graph tables, so
 * their triggers keep the counts, the full-text documents, the
 * relationships' graph membership and the departure marker as any write
 * does, and last compares what the triggers derived with what the stream
 * carried.  A registration's source, anchor and key types travel by name
 * and are resolved in the restored database (gd_resolve_registration); the
 * registration comes back unverified, and nothing syncs it or reads its
 * sources until pdb_mapped_graph_verify has checked it against the
 * restored tables, which a restore loads beside the carrier and grants on
 * after it.  It runs as the calling role, which must be a superuser, asked
 * at every write and again at the end row, with the session's scope
 * settings cleared, and it applies only rows that the same login parked.
 * The end row is applied in its own transaction: with a restore that is one
 * transaction, nothing of a refused stream remains, and with one row per
 * transaction the park holds the rows until the end row arrives.
 *
 * The other callbacks of the method table refuse by name, except those a
 * whole-database maintenance command reaches (VACUUM, ANALYZE) and the
 * size and storage callbacks, which answer for an empty table.
 */

#include "postgres.h"

#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/multixact.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/pg_class.h"
#include "catalog/pg_type.h"
#include "catalog/index.h"
#include "catalog/storage.h"
#include "commands/extension.h"
#include "commands/vacuum.h"
#include "executor/spi.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "storage/proc.h"
#include "pdb_error_codes.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/jsonb.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/portal.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"

#if PG_VERSION_NUM < 160000
typedef RelFileNode RelFileLocator;
#endif

/* The local id of the top-level transaction. */
#if PG_VERSION_NUM >= 170000
#define GD_MY_LXID (MyProc->vxid.lxid)
#else
#define GD_MY_LXID (MyProc->lxid)
#endif

/* The kinds of row a stream holds, in the order it holds them. */
#define GD_HEADER          0
#define GD_GRAPH           1
#define GD_REGISTRATION    2
#define GD_NODE_MAP        3
#define GD_CHANGE          4
#define GD_PROPERTY_GRAPH  5
#define GD_EDGE_TYPE       6
#define GD_NODE            7
#define GD_MEMBERSHIP      8
#define GD_DEPARTURE       9
#define GD_RELATIONSHIP   10
#define GD_SCOPE          11
#define GD_END            12
#define GD_KINDS          13

static const char *const gd_kind_names[GD_KINDS] = {
    "header", "graph", "registration", "node_map", "change", "property_graph", "edge_type",
    "node", "membership", "departure", "relationship", "scope", "end"
};

/* The kinds read from the graph store, which a database without one has
 * none of. */
#define GD_KIND_IN_STORE(k) ((k) >= GD_NODE && (k) <= GD_SCOPE)

/* The stream format this build writes and reads. */
#define GD_FORMAT        3

/* Rows fetched from a cursor at a time. */
#define GD_FETCH         100

/* The graphs a stream leaves out: session graphs (pdb_temp_graphs), which
 * end with their session. */
#define GD_OMIT "(SELECT tg.graph_id FROM plexaridb.pdb_temp_graphs tg)"

/* A node is carried unless its home graph is left out and it is a member
 * of no carried graph: not the default graph, not a named one.  The test
 * of the left-out set comes first, so a database that leaves nothing out
 * pays it once. */
#define GD_NODE_KEPT(a) \
    "(NOT EXISTS " GD_OMIT \
    " OR " a ".graph_id NOT IN " GD_OMIT \
    " OR " a ".in_default" \
    " OR EXISTS (SELECT 1 FROM plexaridb.pdb_node_graphs kg" \
    "             WHERE kg.node_id = " a ".node_id AND kg.graph_id NOT IN " GD_OMIT "))"

/* Whether the stream carries a graph: one of pdb_graphs not left out.  A
 * home graph, a membership or a scope row is checked with it too: the
 * writes refuse a graph that does not exist, but a row left behind by a
 * graph removed without them is not carried as one. */
#define GD_GRAPH_CARRIED(col) \
    "(" col " NOT IN " GD_OMIT \
    " AND EXISTS (SELECT 1 FROM plexaridb.pdb_graphs cg WHERE cg.graph_id = " col "))"

/* A carried node's home graph: its own, or, when the stream does not carry
 * that graph, the default graph or the first carried graph it belongs to,
 * and the default graph when it belongs to none (the stream then carries
 * its departure from the default graph). */
#define GD_NODE_HOME(a) \
    "CASE WHEN " GD_GRAPH_CARRIED(a ".graph_id") " THEN " a ".graph_id" \
    " WHEN " a ".in_default THEN 1" \
    " ELSE COALESCE((SELECT pg_catalog.min(hg.graph_id) FROM plexaridb.pdb_node_graphs hg" \
    "        WHERE hg.node_id = " a ".node_id AND hg.graph_id NOT IN " GD_OMIT "), 1) END"

/* A relationship is carried when both its ends are, unless its home graph
 * is left out and it belongs to no carried graph. */
#define GD_EDGE_KEPT(a) \
    "(EXISTS (SELECT 1 FROM plexaridb.pdb_nodes fn WHERE fn.node_id = " a ".from_node" \
    "          AND " GD_NODE_KEPT("fn") ")" \
    " AND EXISTS (SELECT 1 FROM plexaridb.pdb_nodes tn WHERE tn.node_id = " a ".to_node" \
    "          AND " GD_NODE_KEPT("tn") ")" \
    " AND (NOT EXISTS " GD_OMIT \
    "      OR " a ".graph_id NOT IN " GD_OMIT \
    "      OR " a ".in_default" \
    "      OR EXISTS (SELECT 1 FROM plexaridb.pdb_edge_scope ks" \
    "                  WHERE ks.edge_id = " a ".edge_id AND ks.graph_id NOT IN " GD_OMIT ")))"

#define GD_EDGE_HOME(a) \
    "CASE WHEN " GD_GRAPH_CARRIED(a ".graph_id") " THEN " a ".graph_id" \
    " WHEN " a ".in_default THEN 1" \
    " ELSE COALESCE((SELECT pg_catalog.min(hs.graph_id) FROM plexaridb.pdb_edge_scope hs" \
    "        WHERE hs.edge_id = " a ".edge_id AND hs.graph_id NOT IN " GD_OMIT "), 1) END"

/*
 * The reads of the kinds a stream carries between its header and its end
 * row.  Each names its columns and qualifies every name, so neither a
 * column added to a table nor the session's search_path changes a stream.
 * Every graph is carried but the left-out ones (GD_OMIT): the named graphs
 * with their ids, each node with its home graph and its default-graph bit,
 * the named-graph memberships, and each relationship with the same two.
 * The departures are the nodes whose default-graph bit is not the one
 * their home graph gives a new node; the restore writes them before the
 * relationships, whose bits and named-graph rows (the edge scope) the
 * restore's own triggers derive from their ends.  The scope rows travel
 * only to be compared with what the restore derives.  The relationships
 * are read from the tables behind the pdb_edges view: pg_dump sets
 * restrict_nonsystem_relation_kind, which refuses a read of a view.  A
 * relationship without a payload row is carried with no properties and no
 * weight, which the restore's write through pdb_edges gives their defaults.
 *
 * A registration is carried per graph: its owner by role name and each
 * mapping row with its id (a sync takes the mappings in that order).  The
 * object ids a mapping holds travel as names, for the restore to resolve:
 * the source as its schema, name and kind, the anchor of a topology source
 * as its schema and name, the key types as schema and type name.  A
 * mapping whose graph row is gone is left out with the graph.  The node map
 * travels whole, tombstones included, since a refresh reads them; the
 * change log only by its rows no refresh has applied, each for a source
 * the graph still maps.  A topology graph's nodes travel without their
 * values, which stay in the source table the dump also carries
 * (pdb_external_values_withheld, set by gd_fetch).
 */
static const char *const gd_kind_reads[GD_KINDS] = {
    NULL,
    /* graph */
    "SELECT pg_catalog.jsonb_build_object("
    "    'graph_id', g.graph_id, 'graph_name', g.graph_name, 'created_at', g.created_at)"
    "  FROM plexaridb.pdb_graphs g"
    " WHERE g.graph_id <> 1 AND g.graph_id NOT IN " GD_OMIT
    " ORDER BY g.graph_id",
    /* registration */
    "SELECT pg_catalog.jsonb_build_object("
    "    'graph_id', r.graph_id,"
    "    'owner', (SELECT o.owner_name::pg_catalog.text FROM plexaridb.pdb_mapped_graph_owner o"
    "               WHERE o.graph_id = r.graph_id),"
    "    'mappings', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object("
    "        'mapping_id', m.mapping_id, 'graph_name', m.graph_name, 'graph_id', m.graph_id,"
    "        'mapping_type', m.mapping_type, 'source_schema', m.source_schema,"
    "        'source_table', m.source_table, 'id_column', m.id_column, 'id_columns', m.id_columns,"
    "        'label_expr', m.label_expr, 'properties_columns', m.properties_columns,"
    "        'fk_column', m.fk_column, 'fk_columns', m.fk_columns,"
    "        'target_schema', m.target_schema, 'target_table', m.target_table,"
    "        'edge_type', m.edge_type, 'created_at', m.created_at, 'storage', m.storage,"
    "        'from_schema', m.from_schema, 'from_table', m.from_table,"
    "        'properties_sources', m.properties_sources,"
    "        'source_nsp', sn.nspname, 'source_rel', sc.relname, 'source_relkind', sc.relkind,"
    "        'anchor_nsp', an.nspname, 'anchor_rel', ac.relname,"
    "        'key_type_nsp', ktn.nspname, 'key_type_name', kt.typname,"
    "        'key_type_names', (SELECT pg_catalog.jsonb_agg("
    "                                      pg_catalog.jsonb_build_array(tn.nspname, t.typname)"
    "                                      ORDER BY u.o)"
    "                             FROM pg_catalog.unnest(m.key_types) WITH ORDINALITY AS u(t, o)"
    "                             LEFT JOIN pg_catalog.pg_type t ON t.oid = u.t"
    "                             LEFT JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace))"
    "        ORDER BY m.mapping_id)"
    "      FROM plexaridb.pdb_mapped_graph_mappings m"
    "      LEFT JOIN pg_catalog.pg_class sc ON sc.oid = m.source_oid"
    "      LEFT JOIN pg_catalog.pg_namespace sn ON sn.oid = sc.relnamespace"
    "      LEFT JOIN pg_catalog.pg_class ac ON ac.oid = m.anchor_oid"
    "      LEFT JOIN pg_catalog.pg_namespace an ON an.oid = ac.relnamespace"
    "      LEFT JOIN pg_catalog.pg_type kt ON kt.oid = m.key_type"
    "      LEFT JOIN pg_catalog.pg_namespace ktn ON ktn.oid = kt.typnamespace"
    "     WHERE m.graph_id = r.graph_id), '[]'::pg_catalog.jsonb))"
    "  FROM (SELECT ao.graph_id FROM plexaridb.pdb_mapped_graph_owner ao"
    "         UNION SELECT am.graph_id FROM plexaridb.pdb_mapped_graph_mappings am) r"
    " WHERE " GD_GRAPH_CARRIED("r.graph_id")
    " ORDER BY r.graph_id",
    /* node_map */
    "SELECT pg_catalog.jsonb_build_object("
    "    'graph_id', nm.graph_id, 'source_schema', nm.source_schema,"
    "    'source_table', nm.source_table, 'source_pk', nm.source_pk, 'node_id', nm.node_id,"
    "    'deleted_at', nm.deleted_at)"
    "  FROM plexaridb.pdb_mapped_node_map nm"
    " WHERE nm.graph_id IN (SELECT am.graph_id FROM plexaridb.pdb_mapped_graph_mappings am)"
    "   AND " GD_GRAPH_CARRIED("nm.graph_id")
    " ORDER BY nm.graph_id, nm.source_schema, nm.source_table, nm.source_pk",
    /* change */
    "SELECT pg_catalog.jsonb_build_object("
    "    'graph_id', l.graph_id, 'source_schema', l.source_schema,"
    "    'source_table', l.source_table, 'source_pk', l.source_pk, 'op', l.op,"
    "    'changed_at', l.changed_at)"
    "  FROM plexaridb.pdb_mapped_change_log l"
    " WHERE l.applied_at IS NULL"
    "   AND EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_graph_mappings am"
    "                WHERE am.graph_id = l.graph_id AND am.source_schema = l.source_schema"
    "                  AND am.source_table = l.source_table)"
    "   AND " GD_GRAPH_CARRIED("l.graph_id")
    " ORDER BY l.log_seq",
    /* property_graph */
    "SELECT pg_catalog.jsonb_build_object("
    "    'graph_name', p.graph_name, 'description', p.description,"
    "    'vertex_labels', p.vertex_labels, 'edge_labels', p.edge_labels,"
    "    'config', p.config, 'created_at', p.created_at)"
    "  FROM plexaridb.pdb_property_graphs p"
    " WHERE p.graph_name <> 'default'"
    " ORDER BY p.graph_name",
    /* edge_type */
    "SELECT pg_catalog.jsonb_build_object("
    "    'name', t.edge_type, 'id', t.type_id,"
    "    'tenant', t.registered_tenant, 'role', t.registered_role::pg_catalog.text)"
    "  FROM plexaridb.pdb_edge_types t"
    " ORDER BY t.type_id NULLS LAST, t.edge_type",
    /* node */
    "SELECT pg_catalog.jsonb_build_object("
    "    'node_id', n.node_id, 'node_type', n.node_type, 'node_labels', n.node_labels,"
    "    'properties', n.properties, 'created_at', n.created_at, 'updated_at', n.updated_at,"
    "    'graph_id', " GD_NODE_HOME("n") ", 'in_default', n.in_default)"
    "  FROM plexaridb.pdb_nodes n"
    " WHERE " GD_NODE_KEPT("n"),
    /* membership */
    "SELECT pg_catalog.jsonb_build_object('node_id', m.node_id, 'graph_id', m.graph_id)"
    "  FROM plexaridb.pdb_node_graphs m"
    "  JOIN plexaridb.pdb_nodes n ON n.node_id = m.node_id"
    " WHERE " GD_GRAPH_CARRIED("m.graph_id") " AND " GD_NODE_KEPT("n")
    " ORDER BY m.node_id, m.graph_id",
    /* departure */
    "SELECT pg_catalog.jsonb_build_object('node_id', n.node_id, 'in_default', n.in_default)"
    "  FROM plexaridb.pdb_nodes n"
    " WHERE " GD_NODE_KEPT("n")
    "   AND n.in_default IS DISTINCT FROM ((" GD_NODE_HOME("n") ") = 1)",
    /* relationship */
    "SELECT pg_catalog.jsonb_build_object("
    "    'edge_id', e.edge_id, 'from_node', e.from_node, 'to_node', e.to_node,"
    "    'edge_type', c.edge_type, 'properties', p.properties, 'weight', p.weight,"
    "    'graph_id', " GD_EDGE_HOME("e") ", 'in_default', e.in_default)"
    "  FROM plexaridb.pdb_edges_topology e"
    "  LEFT JOIN plexaridb.pdb_edge_types c ON c.type_id = e.edge_type_id"
    "  LEFT JOIN plexaridb.pdb_edge_payload p ON p.edge_id = e.edge_id"
    " WHERE " GD_EDGE_KEPT("e"),
    /* scope */
    "SELECT pg_catalog.jsonb_build_object('edge_id', x.edge_id, 'graph_id', x.graph_id)"
    "  FROM plexaridb.pdb_edge_scope x"
    "  JOIN plexaridb.pdb_edges_topology e ON e.edge_id = x.edge_id"
    " WHERE " GD_GRAPH_CARRIED("x.graph_id") " AND " GD_EDGE_KEPT("e")
    " ORDER BY x.edge_id, x.graph_id",
    NULL
};

/* ---- who may read and write -------------------------------------------- */

/* A read streams the whole graph past row security, grants and masks. */
static void
gd_require_reader(void)
{
    if (superuser_arg(GetUserId()) && superuser_arg(GetOuterUserId()))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("only a superuser may read pdb_graph_dump"),
             errdetail("The table streams the whole graph for pg_dump, past the row security, "
                       "grants and property masks that confine other roles.  A confined role "
                       "would dump part of the graph, or all of it."),
             errhint("Run pg_dump as a superuser.")));
}

/*
 * A write restores a graph: a superuser's.  The restore checks that the
 * graph is empty and writes the relationship types' registrants and the id
 * sequences, which a role confined by row security or grants would judge
 * against only the part of the graph it sees.
 */
static void
gd_require_restorer(void)
{
    if (superuser_arg(GetUserId()) && superuser_arg(GetOuterUserId()))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("only a superuser may write pdb_graph_dump"),
             errdetail("A write into the table restores a graph from a dump."),
             errhint("Run pg_restore, or psql with the dump, as a superuser.")));
}

/*
 * The settings that confine a session, with the values that confine
 * nothing, and the ones that turn off a trigger a restore relies on, with
 * the values that leave it on.  A dump and a restore are a superuser's and
 * carry the whole graph: a tenant, a user or a predicate left set would
 * narrow what the dump reads, and would stamp, refuse or hide the rows a
 * restore writes; a skipped count, a skipped store change or the
 * registered-graph sync's pass would leave the restored graph's counts or
 * store behind its rows.  check-dump-carrier.sh holds this list to every
 * such setting.
 */
static const char *const gd_scope_settings[][2] = {
    {"plexaridb.current_graph", "default"},
    {"plexaridb.tenant_id", ""},
    {"plexaridb.current_user_id", ""},
    {"plexaridb.allowed_labels", ""},
    {"plexaridb.allowed_edge_types", ""},
    {"plexaridb.allowed_operations", ""},
    {"plexaridb.acl_node_predicate", ""},
    {"plexaridb.acl_edge_predicate", ""},
    {"plexaridb.acl_traversal_mode", "filter"},
    {"plexaridb.skip_count_store", "off"},
    {"plexaridb.bulk_edge_insert", "off"},
    {"plexaridb.mapped_sync_in_progress", "off"},
};

/*
 * Pin search_path for the SQL this file runs, so an operator or function
 * named without a schema resolves in pg_catalog and never in a schema the
 * caller put first, and clear the scope settings (gd_scope_settings), both
 * at a new nesting level that gd_unpin_path, or the end of the transaction
 * on an error, undoes.  Returns the level to hand to gd_unpin_path.
 */
static int
gd_pin_path(void)
{
    int         nest = NewGUCNestLevel();
    size_t      i;

    (void) set_config_option("search_path", "pg_catalog, pg_temp", PGC_USERSET,
                             PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    for (i = 0; i < lengthof(gd_scope_settings); i++)
        (void) set_config_option(gd_scope_settings[i][0], gd_scope_settings[i][1],
                                 PGC_SUSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    return nest;
}

static void
gd_unpin_path(int nest)
{
    AtEOXact_GUC(true, nest);
}

/*
 * The table this access method serves: the extension's own pdb_graph_dump,
 * told by its OID.  While the extension's script runs, the table being
 * created is not yet in the catalog, so the script's own creation is
 * admitted; a binary upgrade recreates it the same way.
 */
static bool
gd_rel_is_own(Relation rel)
{
    Oid         nsp;

    if (IsBinaryUpgrade)
        return true;
    if (creating_extension &&
        CurrentExtensionObject == get_extension_oid("plexaridb", true))
        return true;
    nsp = pdb_extension_namespace();
    return OidIsValid(nsp) &&
        RelationGetRelid(rel) == get_relname_relid("pdb_graph_dump", nsp);
}

static void
gd_require_own(Relation rel)
{
    if (gd_rel_is_own(rel))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
             errmsg("pdb_graph_dump_am serves only the extension's pdb_graph_dump: \"%s.%s\" "
                    "is not it",
                    get_namespace_name(RelationGetNamespace(rel)),
                    RelationGetRelationName(rel))));
}

/* A projection's restriction would narrow the node and relationship reads
 * to the projection: the stream would be part of the graph.  Asked at the
 * scan's start and at every fetch, since a cursor's later fetches can run
 * after a projection was entered. */
static void
gd_refuse_projection(void)
{
    if (pdb_gds_projection_in_force)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_dump cannot be read while a graph projection's "
                        "restriction is set"),
                 errdetail("The dump would carry only the projection's part of the graph.")));
}

#define GD_REFUSE(what) \
    ereport(ERROR, \
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), \
             errmsg("pdb_graph_dump does not support %s", (what)), \
             errdetail("The table carries the graph in a dump: it is read whole and " \
                       "written by a restore.")))

/* ---- reading: the stream ----------------------------------------------- */

typedef struct GdScanDesc
{
    TableScanDescData base;
    MemoryContext cxt;          /* the scan's life */
    MemoryContext rowcxt;       /* the row last returned */
    int         stage;          /* the kind being read; GD_KINDS when done */
    bool        store_present;  /* the database has a graph store */
    char       *portal;         /* the open cursor's name, or NULL */
    Datum      *buf;            /* bodies fetched from the cursor */
    int         nbuf;
    int         at;
    int64       counts[GD_KINDS];
    char       *stream;         /* the header's stream identity */
} GdScanDesc;

static const TupleTableSlotOps *
gd_slot_callbacks(Relation rel)
{
    return &TTSOpsVirtual;
}

static void
gd_scan_reset(GdScanDesc *s)
{
    if (s->portal != NULL)
    {
        Portal      p = GetPortalByName(s->portal);

        if (PortalIsValid(p))
            SPI_cursor_close(p);
        s->portal = NULL;
    }
    MemoryContextReset(s->cxt);
    s->stage = GD_HEADER;
    s->buf = NULL;
    s->nbuf = 0;
    s->at = 0;
    memset(s->counts, 0, sizeof(s->counts));
    s->stream = NULL;
}

/*
 * Refuse a dump while the bulk loaders' staging (pdb_nodes_staging) holds
 * rows.  A bulk load stages its nodes there and a store build takes them
 * in; until it does, they are in neither pdb_nodes nor the store, so a
 * stream read now would leave them out without a word.  Asked at the
 * scan's start and again before the end row: the staging is read under the
 * scan's snapshot, as every read of the stream is, so the second answer is
 * the first, and is asked so that a change to how the reads take their
 * snapshot cannot let staged rows go unrefused.
 */
static void
gd_refuse_staging(void)
{
    int         nest = gd_pin_path();
    bool        staged;
    bool        isnull;

    SPI_connect();
    if (SPI_execute("SELECT EXISTS (SELECT 1 FROM plexaridb.pdb_nodes_staging)", true, 1)
        != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "pdb_graph_dump: the staged nodes could not be read");
    staged = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1,
                                        &isnull));
    SPI_finish();
    gd_unpin_path(nest);
    if (staged)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_dump cannot read the graph while a bulk load's nodes wait "
                        "in pdb_nodes_staging"),
                 errdetail("Staged nodes reach the graph only through a store build; a dump "
                           "taken now would leave them out."),
                 errhint("Run SELECT plexaridb.pdb_graph_store_build(); then dump again.")));
}

static TableScanDesc
gd_scan_begin(Relation rel, Snapshot snapshot, int nkeys, ScanKey key,
              ParallelTableScanDesc pscan, uint32 flags)
{
    GdScanDesc *s;

    gd_require_own(rel);
    /* ANALYZE reads nothing (gd_analyze_next_block); every other scan is a
     * read of the whole graph. */
    if (!(flags & SO_TYPE_ANALYZE))
        gd_require_reader();
    if (pscan != NULL)
        GD_REFUSE("a parallel scan");

    s = palloc0(sizeof(GdScanDesc));
    s->base.rs_rd = rel;
    s->base.rs_snapshot = snapshot;
    s->base.rs_nkeys = nkeys;
    s->base.rs_flags = flags;
    s->cxt = AllocSetContextCreate(CurrentMemoryContext, "pdb_graph_dump scan",
                                   ALLOCSET_DEFAULT_SIZES);
    s->rowcxt = AllocSetContextCreate(CurrentMemoryContext, "pdb_graph_dump row",
                                      ALLOCSET_SMALL_SIZES);
    s->stage = GD_HEADER;
    if (flags & SO_TYPE_ANALYZE)
        return (TableScanDesc) s;

    gd_refuse_projection();
    gd_refuse_staging();

    /* A database with no store file (one copied with CREATE DATABASE ...
     * TEMPLATE, or upgraded without its store directory) has no node or
     * relationship to read.  When its counts say it holds a graph, the dump
     * refuses, naming the cure, rather than carry it as empty; when they
     * say it is empty, the stream carries the relationship types alone, and
     * says so: the counts do not see a node with no label and no
     * relationship. */
    s->store_present = graph_store_files_present();
    if (!s->store_present)
    {
        graph_store_refuse_lost();
        ereport(WARNING,
                (errmsg("pdb_graph_dump: this database has no graph store and its counts "
                        "say its graph is empty, so the dump carries no node or relationship"),
                 errdetail("A database copied with CREATE DATABASE ... TEMPLATE has no graph "
                           "store of its own: its graph is the template's.")));
    }
    return (TableScanDesc) s;
}

static void
gd_scan_end(TableScanDesc sscan)
{
    GdScanDesc *s = (GdScanDesc *) sscan;

    gd_scan_reset(s);
    MemoryContextDelete(s->cxt);
    MemoryContextDelete(s->rowcxt);
    pfree(s);
}

static void
gd_scan_rescan(TableScanDesc sscan, ScanKey key, bool set_params,
               bool allow_strat, bool allow_sync, bool allow_pagemode)
{
    gd_scan_reset((GdScanDesc *) sscan);
}

/* The header: the format, a stream identity the end row repeats, the
 * three id sequences and those of the registrations' mappings and anchors,
 * which the restore sets at least this far, and whether
 * the default graph is marked as one some row has left, which the restore
 * must end with too.  The graph id's is at least the highest graph id the
 * database holds, the graphs the stream leaves out and those made with an
 * explicit id included: a graph made after the restore never takes the id
 * of one the stream left out, whose change-log triggers the restore may
 * still hold (_pdb_vchange_source). */
static Jsonb *
gd_read_header(GdScanDesc *s)
{
    Jsonb      *body;
    bool        isnull;
    MemoryContext old;
    int         nest = gd_pin_path();

    SPI_connect();
    if (SPI_execute("SELECT pg_catalog.jsonb_build_object("
                    "    'format', 3,"
                    "    'stream', pg_catalog.gen_random_uuid()::pg_catalog.text,"
                    "    'node_seq', (SELECT last_value FROM plexaridb.pdb_node_id_seq),"
                    "    'edge_seq', (SELECT last_value FROM plexaridb.pdb_edge_id_seq),"
                    "    'graph_seq', GREATEST((SELECT last_value FROM plexaridb.pdb_graphs_graph_id_seq),"
                    "                          (SELECT pg_catalog.max(graph_id) FROM plexaridb.pdb_graphs)),"
                    "    'mapping_seq', (SELECT last_value"
                    "                      FROM plexaridb.pdb_mapped_graph_mappings_mapping_id_seq),"
                    "    'anchor_seq', (SELECT last_value FROM plexaridb.pdb_mapped_anchor_seq),"
                    "    'partial', EXISTS (SELECT 1 FROM plexaridb.pdb_default_graph_partial))",
                    true, 1) != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "pdb_graph_dump: the header could not be read");
    old = MemoryContextSwitchTo(s->cxt);
    body = DatumGetJsonbPCopy(SPI_getbinval(SPI_tuptable->vals[0],
                                            SPI_tuptable->tupdesc, 1, &isnull));
    s->stream = TextDatumGetCString(DirectFunctionCall2(jsonb_object_field_text,
                                                        JsonbPGetDatum(body),
                                                        CStringGetTextDatum("stream")));
    MemoryContextSwitchTo(old);
    SPI_finish();
    gd_unpin_path(nest);
    return body;
}

/* The end row: the stream identity and the count of each kind. */
static Jsonb *
gd_end_body(GdScanDesc *s)
{
    StringInfoData buf;
    Jsonb      *body;
    int         k;

    initStringInfo(&buf);
    appendStringInfo(&buf, "{\"stream\": \"%s\", \"counts\": {", s->stream);
    for (k = GD_HEADER + 1; k < GD_END; k++)
        appendStringInfo(&buf, "%s\"%s\": " INT64_FORMAT,
                         k == GD_HEADER + 1 ? "" : ", ", gd_kind_names[k], s->counts[k]);
    appendStringInfoString(&buf, "}}");
    body = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(buf.data)));
    pfree(buf.data);
    return body;
}

/* Fill the buffer with the next bodies of the current kind; false when the
 * kind has no more. */
static bool
gd_fetch(GdScanDesc *s)
{
    Portal      portal;
    uint64      i;
    MemoryContext old;
    int         nest;
    bool        withheld = pdb_external_values_withheld;

    /* Again at every fetch: a cursor over the table outlives a SET ROLE. */
    gd_require_reader();
    gd_refuse_projection();
    nest = gd_pin_path();
    SPI_connect();
    if (s->portal == NULL)
    {
        SPIPlanPtr  plan = SPI_prepare(gd_kind_reads[s->stage], 0, NULL);

        if (plan == NULL)
            elog(ERROR, "pdb_graph_dump: the read of %s rows could not be planned",
                 gd_kind_names[s->stage]);
        /* read_only: the cursor reads under the snapshot this scan runs
         * with, the same for every kind. */
        portal = SPI_cursor_open(NULL, plan, NULL, NULL, true);
        s->portal = MemoryContextStrdup(s->cxt, portal->name);
    }
    else
        portal = GetPortalByName(s->portal);
    if (!PortalIsValid(portal))
        elog(ERROR, "pdb_graph_dump: the cursor of %s rows is gone", gd_kind_names[s->stage]);
    /* A topology graph's node values stay in its source table, which the
     * dump carries itself: the reads give its nodes without them. */
    pdb_external_values_withheld = true;
    PG_TRY();
    {
        SPI_cursor_fetch(portal, true, GD_FETCH);
    }
    PG_FINALLY();
    {
        pdb_external_values_withheld = withheld;
    }
    PG_END_TRY();

    if (s->buf != NULL)
    {
        for (i = 0; i < (uint64) s->nbuf; i++)
            pfree(DatumGetPointer(s->buf[i]));
        pfree(s->buf);
        s->buf = NULL;
    }
    s->nbuf = (int) SPI_processed;
    s->at = 0;
    if (s->nbuf > 0)
    {
        old = MemoryContextSwitchTo(s->cxt);
        s->buf = palloc_extended(sizeof(Datum) * s->nbuf, MCXT_ALLOC_HUGE);
        for (i = 0; i < SPI_processed; i++)
        {
            bool        isnull;
            Datum       d = SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1,
                                          &isnull);

            if (isnull)
                elog(ERROR, "pdb_graph_dump: a %s row read as NULL", gd_kind_names[s->stage]);
            s->buf[i] = PointerGetDatum(DatumGetJsonbPCopy(d));
        }
        MemoryContextSwitchTo(old);
    }
    SPI_freetuptable(SPI_tuptable);
    SPI_finish();
    gd_unpin_path(nest);

    if (s->nbuf == 0)
    {
        SPI_cursor_close(portal);
        s->portal = NULL;
        return false;
    }
    return true;
}

static void
gd_store_row(GdScanDesc *s, TupleTableSlot *slot, int kind, Datum body)
{
    MemoryContext old;

    MemoryContextReset(s->rowcxt);
    old = MemoryContextSwitchTo(s->rowcxt);
    ExecClearTuple(slot);
    slot->tts_values[0] = CStringGetTextDatum(gd_kind_names[kind]);
    slot->tts_isnull[0] = false;
    slot->tts_values[1] = body;
    slot->tts_isnull[1] = false;
    ExecStoreVirtualTuple(slot);
    MemoryContextSwitchTo(old);
}

static bool
gd_scan_getnextslot(TableScanDesc sscan, ScanDirection direction, TupleTableSlot *slot)
{
    GdScanDesc *s = (GdScanDesc *) sscan;

    /* The stream is read once, forward: a backward step (FETCH BACKWARD or
     * PRIOR on a scroll cursor) would need every row read so far kept, so
     * it is refused rather than answered with the next rows.  A rewind
     * starts the stream again from its header. */
    if (ScanDirectionIsBackward(direction))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("pdb_graph_dump is read forward only"),
                 errhint("Fetch forward, or rewind the cursor with MOVE ABSOLUTE 0.")));

    for (;;)
    {
        CHECK_FOR_INTERRUPTS();
        if (s->stage == GD_HEADER)
        {
            gd_store_row(s, slot, GD_HEADER, JsonbPGetDatum(gd_read_header(s)));
            s->stage = GD_HEADER + 1;
            return true;
        }
        if (s->stage == GD_END)
        {
            gd_refuse_staging();
            gd_store_row(s, slot, GD_END, JsonbPGetDatum(gd_end_body(s)));
            s->stage = GD_KINDS;
            return true;
        }
        if (s->stage >= GD_KINDS)
        {
            ExecClearTuple(slot);
            return false;
        }
        if (!s->store_present && GD_KIND_IN_STORE(s->stage))
        {
            s->stage++;
            continue;
        }
        if (s->at >= s->nbuf && !gd_fetch(s))
        {
            s->stage++;
            continue;
        }
        s->counts[s->stage]++;
        gd_store_row(s, slot, s->stage, s->buf[s->at++]);
        return true;
    }
}

/* ---- writing: the restore ---------------------------------------------- */

/*
 * The checks of a parked stream at its end row.  The first that fails is
 * the refusal; $1 is the end row's body.
 */
static const char *const gd_frame_check =
    "WITH p AS ("
    "    SELECT pos, kind, body,"
    "           pg_catalog.array_position(ARRAY['header', 'graph', 'registration', 'node_map',"
    "               'change', 'property_graph', 'edge_type', 'node', 'membership', 'departure',"
    "               'relationship', 'scope', 'end']::pg_catalog.text[], kind) - 1 AS k"
    "      FROM plexaridb._pdb_graph_dump_park),"
    " h AS (SELECT body FROM p WHERE kind = 'header'),"
    " w AS (SELECT pg_catalog.count(*) AS n FROM plexaridb._pdb_graph_dump_park"
    "        WHERE parked_by IS DISTINCT FROM SESSION_USER),"
    " c AS (SELECT kind, pg_catalog.count(*) AS n FROM p GROUP BY kind)"
    "SELECT CASE"
    " WHEN (SELECT pg_catalog.count(*) FROM h) <> 1 THEN"
    "   'the stream holds ' || (SELECT pg_catalog.count(*) FROM h) || ' header rows, not one'"
    " WHEN (SELECT n FROM w) > 0 THEN"
    "   'the stream holds rows another login parked'"
    " WHEN (SELECT kind FROM p ORDER BY pos LIMIT 1) <> 'header' THEN"
    "   'the stream does not begin with its header row'"
    " WHEN (SELECT body->>'format' FROM h) IS DISTINCT FROM '3' THEN"
    "   'the stream''s format ' || COALESCE((SELECT body->>'format' FROM h), 'NULL')"
    "   || ' is not one this build reads'"
    " WHEN (SELECT body->>'stream' FROM h) IS DISTINCT FROM $1->>'stream' THEN"
    "   'the end row belongs to another stream than the header'"
    " WHEN EXISTS (SELECT 1 FROM p WHERE k IS NULL OR k = 12) THEN"
    "   'the stream holds a row of an unknown kind'"
    " WHEN EXISTS (SELECT 1 FROM (SELECT k < pg_catalog.lag(k) OVER (ORDER BY pos) AS back"
    "                               FROM p) o WHERE o.back) THEN"
    "   'the stream''s rows are out of order'"
    " WHEN pg_catalog.jsonb_typeof($1->'counts') IS DISTINCT FROM 'object' THEN"
    "   'the end row holds no counts'"
    " ELSE (SELECT 'the end row counts ' || COALESCE($1->'counts'->>x.kind, 'no') || ' '"
    "              || x.kind || ' rows, and the stream holds ' || COALESCE(c.n, 0)"
    "         FROM (VALUES ('graph'), ('registration'), ('node_map'), ('change'),"
    "                      ('property_graph'), ('edge_type'), ('node'), ('membership'),"
    "                      ('departure'), ('relationship'), ('scope')) x(kind)"
    "         LEFT JOIN c ON c.kind = x.kind"
    "        WHERE ($1->'counts'->>x.kind) IS DISTINCT FROM COALESCE(c.n, 0)::pg_catalog.text"
    "        LIMIT 1)"
    " END";

/*
 * The checks of the parked rows themselves: the first that fails is the
 * refusal.  A body whose values are not of their columns' types is refused
 * by jsonb_populate_record itself.  A named graph is one the stream
 * carries; the default graph is id 1 and named "default" in every
 * database, so no carried graph may take either.
 *
 * A registration names a carried graph (or the default graph) once, with
 * its owner and its mappings, each mapping of that graph under its name.
 * A mapping carries no object id and no verified mark: the restore
 * resolves the names and marks it unverified itself.  The node map and the
 * pending changes name a source a mapping of their graph names.  A live
 * node-map row names a carried node of its graph, and a node has at most
 * one; in a topology graph every node has one, since all its rows are its
 * sources', and carries no values, which stay in the source.  A
 * relationship of a registered graph joins two nodes of that graph.
 */
#define GD_PARKED(kind, rowtype) \
    "(SELECT r.*, k.pos FROM plexaridb._pdb_graph_dump_park k," \
    " LATERAL pg_catalog.jsonb_populate_record(NULL::" rowtype ", k.body) r" \
    " WHERE k.kind = '" kind "')"

static const char *const gd_rows_check =
    "WITH g AS " GD_PARKED("graph", "plexaridb.pdb_graphs") ","
    " pg AS " GD_PARKED("property_graph", "plexaridb.pdb_property_graphs") ","
    " t AS (SELECT body->>'name' AS name FROM plexaridb._pdb_graph_dump_park"
    "        WHERE kind = 'edge_type'),"
    " n AS " GD_PARKED("node", "plexaridb.pdb_nodes") ","
    " m AS " GD_PARKED("membership", "plexaridb.pdb_node_graphs") ","
    " d AS " GD_PARKED("departure", "plexaridb.pdb_nodes") ","
    " e AS " GD_PARKED("relationship", "plexaridb.pdb_edges") ","
    " x AS " GD_PARKED("scope", "plexaridb.pdb_edge_scope") ","
    " rg AS (SELECT pos, body FROM plexaridb._pdb_graph_dump_park WHERE kind = 'registration'),"
    " rgi AS (SELECT (body->>'graph_id')::pg_catalog.int4 AS graph_id FROM rg),"
    " mp AS (SELECT r.*, j.value AS mj, (rg.body->>'graph_id')::pg_catalog.int4 AS reg_graph"
    "          FROM rg,"
    "               LATERAL pg_catalog.jsonb_array_elements(rg.body->'mappings') j,"
    "               LATERAL pg_catalog.jsonb_populate_record("
    "                   NULL::plexaridb.pdb_mapped_graph_mappings, j.value) r),"
    " topo AS (SELECT DISTINCT graph_id FROM mp"
    "           WHERE storage = 'topology' AND mapping_type = 'node'),"
    " nm AS " GD_PARKED("node_map", "plexaridb.pdb_mapped_node_map") ","
    " ch AS " GD_PARKED("change", "plexaridb.pdb_mapped_change_log") ","
    " h AS (SELECT body FROM plexaridb._pdb_graph_dump_park WHERE kind = 'header')"
    "SELECT CASE"
    " WHEN EXISTS (SELECT 1 FROM h, pg_catalog.unnest(ARRAY['node_seq', 'edge_seq', 'graph_seq',"
    "                                                       'mapping_seq', 'anchor_seq']) q"
    "               WHERE pg_catalog.jsonb_typeof(body->q) IS DISTINCT FROM 'number'"
    "                  OR (body->>q)::pg_catalog.numeric < 0) THEN"
    "   'the header''s sequence values are not counts'"
    " WHEN EXISTS (SELECT 1 FROM h"
    "               WHERE pg_catalog.jsonb_typeof(body->'partial') IS DISTINCT FROM 'boolean') THEN"
    "   'the header does not say whether the default graph is partial'"
    " WHEN EXISTS (SELECT 1 FROM g WHERE graph_id IS NULL OR graph_name IS NULL"
    "                                 OR graph_name = '') THEN"
    "   'a graph row lacks its id or its name'"
    " WHEN EXISTS (SELECT 1 FROM g WHERE graph_id <= 1) THEN"
    "   'a named graph takes the default graph''s id, or one below it'"
    " WHEN EXISTS (SELECT 1 FROM g WHERE graph_name = 'default') THEN"
    "   'a named graph takes the default graph''s name'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT graph_id) FROM g) THEN"
    "   'a graph id is listed twice'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT graph_name) FROM g) THEN"
    "   'a graph name is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM pg WHERE graph_name IS NULL OR graph_name = ''"
    "                                  OR graph_name = 'default') THEN"
    "   'a property graph row lacks its name, or takes the default one'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT graph_name) FROM pg) THEN"
    "   'a property graph is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM t WHERE name IS NULL OR name = '') THEN"
    "   'a relationship type row names no type'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT name) FROM t) THEN"
    "   'a relationship type is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM n WHERE node_id IS NULL OR node_type IS NULL"
    "                                 OR node_labels IS NULL OR graph_id IS NULL"
    "                                 OR in_default IS NULL) THEN"
    "   'a node row lacks its id, type, labels, graph or default-graph bit'"
    " WHEN EXISTS (SELECT 1 FROM n WHERE node_id <= 0) THEN"
    "   'a node id is not positive'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT node_id) FROM n) THEN"
    "   'a node id is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM n WHERE graph_id <> 1"
    "                AND NOT EXISTS (SELECT 1 FROM g WHERE g.graph_id = n.graph_id)) THEN"
    "   'a node names a graph the stream does not carry'"
    " WHEN EXISTS (SELECT 1 FROM m WHERE node_id IS NULL OR graph_id IS NULL) THEN"
    "   'a membership row lacks its node or its graph'"
    " WHEN EXISTS (SELECT 1 FROM m WHERE NOT EXISTS (SELECT 1 FROM g WHERE g.graph_id = m.graph_id)) THEN"
    "   'a membership names a graph the stream does not carry'"
    " WHEN EXISTS (SELECT 1 FROM m WHERE NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = m.node_id)) THEN"
    "   'a membership names a node the stream does not hold'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT (node_id, graph_id)) FROM m) THEN"
    "   'a membership is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM d WHERE node_id IS NULL OR in_default IS NULL"
    "                OR NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = d.node_id)) THEN"
    "   'a departure names no node the stream holds, or no default-graph bit'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT node_id) FROM d) THEN"
    "   'a departure is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM e WHERE edge_id IS NULL OR from_node IS NULL"
    "                                 OR to_node IS NULL OR edge_type IS NULL"
    "                                 OR graph_id IS NULL OR in_default IS NULL) THEN"
    "   'a relationship row lacks its id, an end, its type, graph or default-graph bit'"
    " WHEN EXISTS (SELECT 1 FROM e WHERE edge_id <= 0) THEN"
    "   'a relationship id is not positive'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT edge_id) FROM e) THEN"
    "   'a relationship id is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM e WHERE NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = e.from_node)"
    "                                 OR NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = e.to_node)) THEN"
    "   'a relationship names a node the stream does not hold'"
    " WHEN EXISTS (SELECT 1 FROM e WHERE NOT EXISTS (SELECT 1 FROM t WHERE t.name = e.edge_type)) THEN"
    "   'a relationship names a type the stream does not list'"
    " WHEN EXISTS (SELECT 1 FROM e WHERE graph_id <> 1"
    "                AND NOT EXISTS (SELECT 1 FROM g WHERE g.graph_id = e.graph_id)) THEN"
    "   'a relationship names a graph the stream does not carry'"
    " WHEN EXISTS (SELECT 1 FROM x WHERE edge_id IS NULL OR graph_id IS NULL"
    "                OR NOT EXISTS (SELECT 1 FROM e WHERE e.edge_id = x.edge_id)"
    "                OR NOT EXISTS (SELECT 1 FROM g WHERE g.graph_id = x.graph_id)) THEN"
    "   'a scope row names a relationship or a graph the stream does not carry'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT (edge_id, graph_id)) FROM x) THEN"
    "   'a scope row is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM rg"
    "               WHERE pg_catalog.jsonb_typeof(body->'graph_id') IS DISTINCT FROM 'number'"
    "                  OR pg_catalog.jsonb_typeof(body->'owner') IS DISTINCT FROM 'string'"
    "                  OR pg_catalog.jsonb_typeof(body->'mappings') IS DISTINCT FROM 'array') THEN"
    "   'a registration row lacks its graph, its owner or its mappings'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT graph_id) FROM rgi) THEN"
    "   'a graph is registered twice'"
    " WHEN EXISTS (SELECT 1 FROM rgi WHERE graph_id <> 1"
    "                AND NOT EXISTS (SELECT 1 FROM g WHERE g.graph_id = rgi.graph_id)) THEN"
    "   'a registration names a graph the stream does not carry'"
    " WHEN EXISTS (SELECT 1 FROM mp"
    "               WHERE pg_catalog.jsonb_typeof(mj) IS DISTINCT FROM 'object'"
    "                  OR mj ?| ARRAY['source_oid', 'anchor_oid', 'key_type', 'key_types',"
    "                              'verified']) THEN"
    "   'a mapping carries an object id or a verified mark, which a restore resolves itself'"
    " WHEN EXISTS (SELECT 1 FROM mp WHERE mapping_id IS NULL OR mapping_id <= 0) THEN"
    "   'a mapping lacks its id'"
    " WHEN (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT mapping_id) FROM mp) THEN"
    "   'a mapping id is listed twice'"
    " WHEN EXISTS (SELECT 1 FROM mp WHERE graph_id IS DISTINCT FROM reg_graph"
    "                OR graph_name IS DISTINCT FROM COALESCE("
    "                       (SELECT g.graph_name FROM g WHERE g.graph_id = mp.graph_id),"
    "                       CASE WHEN mp.graph_id = 1 THEN 'default' END)) THEN"
    "   'a mapping names another graph than its registration''s'"
    " WHEN EXISTS (SELECT 1 FROM mp"
    "               WHERE (mj->>'source_nsp' IS NULL) <> (mj->>'source_rel' IS NULL)"
    "                  OR (mj->>'source_nsp' IS NULL) <> (mj->>'source_relkind' IS NULL)"
    "                  OR (mj->>'anchor_nsp' IS NULL) <> (mj->>'anchor_rel' IS NULL)"
    "                  OR (mj->>'key_type_nsp' IS NULL) <> (mj->>'key_type_name' IS NULL)"
    "                  OR (mj->'key_type_names' IS NOT NULL"
    "                      AND pg_catalog.jsonb_typeof(mj->'key_type_names') <> 'null'"
    "                      AND (pg_catalog.jsonb_typeof(mj->'key_type_names') <> 'array'"
    "                           OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements("
    "                                                     mj->'key_type_names') kt"
    "                                       WHERE pg_catalog.jsonb_typeof(kt) <> 'array'"
    "                                          OR pg_catalog.jsonb_array_length(kt) <> 2"
    "                                          OR pg_catalog.jsonb_typeof(kt->0) <> 'string'"
    "                                          OR pg_catalog.jsonb_typeof(kt->1) <> 'string')))) THEN"
    "   'a mapping names only part of its source, anchor or key type'"
    " WHEN EXISTS (SELECT 1 FROM nm WHERE graph_id IS NULL OR source_pk IS NULL OR node_id IS NULL"
    "                OR NOT EXISTS (SELECT 1 FROM mp WHERE mp.graph_id = nm.graph_id"
    "                                 AND mp.source_schema = nm.source_schema"
    "                                 AND mp.source_table = nm.source_table)) THEN"
    "   'a node-map row names a source no mapping of its graph names'"
    " WHEN EXISTS (SELECT 1 FROM nm WHERE deleted_at IS NULL"
    "                AND NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = nm.node_id"
    "                                  AND nm.graph_id = n.graph_id)) THEN"
    "   'a node-map row names no node of its graph the stream holds'"
    " WHEN EXISTS (SELECT 1 FROM nm WHERE deleted_at IS NULL"
    "               GROUP BY node_id HAVING pg_catalog.count(*) > 1) THEN"
    "   'a node has two node-map rows'"
    " WHEN EXISTS (SELECT 1 FROM n WHERE n.graph_id IN (SELECT graph_id FROM topo)"
    "                AND NOT EXISTS (SELECT 1 FROM nm WHERE nm.node_id = n.node_id"
    "                                  AND nm.graph_id = n.graph_id AND nm.deleted_at IS NULL)) THEN"
    "   'a node of a topology graph has no node-map row'"
    " WHEN EXISTS (SELECT 1 FROM n WHERE n.graph_id IN (SELECT graph_id FROM topo)"
    "                AND n.properties IS NOT NULL AND n.properties <> '{}'::pg_catalog.jsonb) THEN"
    "   'a node of a topology graph carries values, which stay in its source'"
    " WHEN EXISTS (SELECT 1 FROM e rel WHERE rel.graph_id IN (SELECT graph_id FROM rgi)"
    "                AND EXISTS (SELECT 1 FROM (VALUES (rel.from_node), (rel.to_node)) w(id)"
    "                             WHERE NOT EXISTS (SELECT 1 FROM n WHERE n.node_id = w.id"
    "                                                 AND rel.graph_id = n.graph_id)"
    "                               AND NOT EXISTS (SELECT 1 FROM m WHERE m.node_id = w.id"
    "                                                 AND m.graph_id = rel.graph_id))) THEN"
    "   'a relationship of a registered graph joins a node outside it'"
    " WHEN EXISTS (SELECT 1 FROM ch WHERE graph_id IS NULL OR source_pk IS NULL OR op IS NULL"
    "                OR NOT EXISTS (SELECT 1 FROM mp WHERE mp.graph_id = ch.graph_id"
    "                                 AND mp.source_schema = ch.source_schema"
    "                                 AND mp.source_table = ch.source_table)) THEN"
    "   'a pending change names a source no mapping of its graph names'"
    " END";

/*
 * The target: a database whose graph is empty in every table the stream
 * writes or the restore's triggers derive, and in which no graph is
 * registered, mapped or logged for.  Answers NULL or what it holds.
 */
static const char *const gd_target_check =
    "SELECT CASE"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_nodes) THEN 'a node'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_edges_topology) THEN 'a relationship'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_node_graphs) THEN 'a named-graph membership'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_edge_scope) THEN 'a relationship''s named-graph row'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_graphs WHERE graph_id <> 1) THEN 'a named graph'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_property_graphs WHERE graph_name <> 'default') THEN"
    "   'a property graph'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_nodes_staging) THEN 'nodes staged for a build'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_graph_owner)"
    "   OR EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_graph_mappings) THEN 'a registered graph'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_node_map) THEN 'a registered graph''s node map'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_change_log) THEN"
    "   'a registered graph''s change log'"
    " END";

/*
 * After the apply: what the restore's triggers derived must be what the
 * stream carried, exactly and both ways.  The named-graph rows of the
 * relationships (the edge scope) and their default-graph bits are never
 * written from the stream; the triggers derive them from the ends, and a
 * stream whose carried ones differ is refused.  So are a node whose home
 * graph or default-graph bit is not the carried one, a membership either
 * side lacks, and a departure marker that is not the source's.  The node
 * map is compared too, both ways.
 */
static const char *const gd_after_check =
    "WITH n AS " GD_PARKED("node", "plexaridb.pdb_nodes") ","
    " m AS " GD_PARKED("membership", "plexaridb.pdb_node_graphs") ","
    " e AS " GD_PARKED("relationship", "plexaridb.pdb_edges") ","
    " x AS " GD_PARKED("scope", "plexaridb.pdb_edge_scope") ","
    " nm AS " GD_PARKED("node_map", "plexaridb.pdb_mapped_node_map") ","
    " h AS (SELECT body FROM plexaridb._pdb_graph_dump_park WHERE kind = 'header')"
    "SELECT CASE"
    " WHEN (SELECT pg_catalog.count(*) FROM plexaridb.pdb_nodes)"
    "      <> (SELECT pg_catalog.count(*) FROM n)"
    "   OR EXISTS (SELECT 1 FROM n JOIN plexaridb.pdb_nodes r ON r.node_id = n.node_id"
    "               WHERE r.graph_id IS DISTINCT FROM n.graph_id"
    "                  OR r.in_default IS DISTINCT FROM n.in_default) THEN"
    "   'a restored node''s graph or default-graph bit is not the stream''s'"
    " WHEN EXISTS (SELECT node_id, graph_id FROM plexaridb.pdb_node_graphs"
    "              EXCEPT SELECT node_id, graph_id FROM m) THEN"
    "   'the restore holds a named-graph membership the stream does not'"
    " WHEN EXISTS (SELECT node_id, graph_id FROM m"
    "              EXCEPT SELECT node_id, graph_id FROM plexaridb.pdb_node_graphs) THEN"
    "   'the stream holds a named-graph membership the restore does not'"
    " WHEN (SELECT pg_catalog.count(*) FROM plexaridb.pdb_edges_topology)"
    "      <> (SELECT pg_catalog.count(*) FROM e)"
    "   OR EXISTS (SELECT 1 FROM e JOIN plexaridb.pdb_edges_topology r ON r.edge_id = e.edge_id"
    "               WHERE r.graph_id IS DISTINCT FROM e.graph_id"
    "                  OR r.in_default IS DISTINCT FROM e.in_default) THEN"
    "   'a restored relationship''s graph or default-graph bit is not the stream''s'"
    " WHEN EXISTS (SELECT edge_id, graph_id FROM plexaridb.pdb_edge_scope"
    "              EXCEPT SELECT edge_id, graph_id FROM x) THEN"
    "   'the restore derived a relationship''s named-graph row the stream does not hold'"
    " WHEN EXISTS (SELECT edge_id, graph_id FROM x"
    "              EXCEPT SELECT edge_id, graph_id FROM plexaridb.pdb_edge_scope) THEN"
    "   'the stream holds a relationship''s named-graph row the restore did not derive'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_nodes r"
    "               WHERE r.graph_id <> 1"
    "                 AND NOT EXISTS (SELECT 1 FROM plexaridb.pdb_graphs g"
    "                                  WHERE g.graph_id = r.graph_id)) THEN"
    "   'a restored node names a graph the database does not hold'"
    " WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_default_graph_partial)"
    "      IS DISTINCT FROM (SELECT (body->>'partial')::pg_catalog.bool FROM h) THEN"
    "   'the restored default graph''s departure marker is not the stream''s'"
    " WHEN EXISTS (SELECT graph_id, source_schema, source_table, source_pk, node_id, deleted_at"
    "                FROM plexaridb.pdb_mapped_node_map"
    "              EXCEPT SELECT graph_id, source_schema, source_table, source_pk, node_id,"
    "                            deleted_at FROM nm) THEN"
    "   'the restore holds a node-map row the stream does not'"
    " WHEN EXISTS (SELECT graph_id, source_schema, source_table, source_pk, node_id, deleted_at"
    "                FROM nm"
    "              EXCEPT SELECT graph_id, source_schema, source_table, source_pk, node_id,"
    "                            deleted_at FROM plexaridb.pdb_mapped_node_map) THEN"
    "   'the stream holds a node-map row the restore does not'"
    " END";

/* Refuse the restore, with the reason the checks gave. */
static void
gd_refuse_stream(const char *why)
{
    ereport(ERROR,
            (errcode(ERRCODE_DATA_EXCEPTION),
             errmsg("pdb_graph_dump: the restored graph stream is refused: %s", why),
             errdetail("Nothing of the stream was written to the graph."),
             errhint("Restore the dump again from its start; its header row empties the "
                     "rows a stopped restore left.")));
}

/* Run a check query that answers NULL or the reason it fails.  Not
 * read-only: a read-only query runs under the statement's snapshot, which
 * does not see the rows this statement parked. */
static void
gd_check(const char *sql, Jsonb *end_body)
{
    Oid         argtypes[1] = {JSONBOID};
    Datum       args[1];
    bool        isnull;
    Datum       d;

    args[0] = JsonbPGetDatum(end_body);
    if (SPI_execute_with_args(sql, 1, argtypes, args, NULL, false, 1) != SPI_OK_SELECT ||
        SPI_processed != 1)
        elog(ERROR, "pdb_graph_dump: a check of the restored stream did not run");
    d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
    if (!isnull)
        gd_refuse_stream(TextDatumGetCString(d));
}

static void
gd_exec(const char *sql, int expect)
{
    int         rc = SPI_execute(sql, false, 0);

    if (rc != expect)
        elog(ERROR, "pdb_graph_dump: a write of the restore failed: %s",
             SPI_result_code_string(rc));
}

/* ---- registrations: resolved by name, then checked by object id ------- */

/* Text for a message with every control character written as \xNN. */
static char *
gd_text(const char *text)
{
    StringInfoData b;

    initStringInfo(&b);
    for (; *text; text++)
    {
        unsigned char c = (unsigned char) *text;

        if (c < 0x20 || c == 0x7f)
            appendStringInfo(&b, "\\x%02x", c);
        else
            appendStringInfoChar(&b, (char) c);
    }
    return b.data;
}

/*
 * A name for a message: quoted as an identifier, and with every control
 * character written as \xNN.  The names a stream carries are a dump
 * file's text; one holding a newline would otherwise forge a line of the
 * server log.  Used for every name a message of this file quotes, the
 * stream's and the catalog's alike.
 */
static const char *
gd_name(const char *name)
{
    return gd_text(quote_identifier(name ? name : ""));
}

/* schema.name for a message, each part through gd_name. */
static const char *
gd_qname(const char *nsp, const char *rel)
{
    return psprintf("%s.%s", gd_name(nsp), gd_name(rel));
}


/* True while an end row applies a stream: the graph hooks a user
 * registered (pdb_graph_hooks) stay quiet for the restore's writes, which
 * restore rows the source already ran its hooks for. */
static bool gd_applying = false;

/*
 * The schemas no registration's source may be in: the system's, a session's
 * temporary ones, the extension's own and the anchors'.  A crafted stream
 * naming a catalog there would make a sync read, and a topology graph
 * write, a table no user registered.
 */
static bool
gd_schema_refused(const char *nsp)
{
    Oid         ext = pdb_extension_namespace();
    char       *extname = OidIsValid(ext) ? get_namespace_name(ext) : NULL;

    return strcmp(nsp, "pg_catalog") == 0 ||
        strcmp(nsp, "information_schema") == 0 ||
        strncmp(nsp, "pg_toast", 8) == 0 ||
        strncmp(nsp, "pg_temp", 7) == 0 ||
        strcmp(nsp, "plexaridb") == 0 ||
        strcmp(nsp, "plexaridb_sources") == 0 ||
        (extname != NULL && strcmp(nsp, extname) == 0);
}

/*
 * What is wrong with a registration's mapping, by the object ids it holds
 * now, or NULL.  The restore asks it of every mapping it resolved, and
 * pdb_mapped_graph_verify asks it again (_pdb_mapped_registration_problem):
 *   - the source exists, outside the refused schemas, belongs to no
 *     extension, is not temporary, and is a kind of relation the graph's
 *     mode reads (a topology graph a table, a copying graph a table, view,
 *     materialized view or foreign table);
 *   - a node mapping's key columns exist, each of the type registered, and
 *     of a type that may key a graph (_pdb_mapped_key_type_ok);
 *   - a topology source's anchor is a view in plexaridb_sources whose rule
 *     depends on the source's columns the graph reads
 *     (_pdb_mapped_anchor_spec) and on nothing else.
 * The caller is connected to SPI; the answer is in SPI's memory.
 */
static char *
gd_registration_problem(int32 mapping_id)
{
    Oid         argtypes[5] = {INT4OID, OIDOID, OIDOID, TEXTOID, TEXTOID};
    Datum       args[5];
    bool        isnull;
    HeapTuple   row;
    TupleDesc   td;
    HeapTuple   tp;
    int32       gid;
    char       *mtype, *storage, *sschema, *stable, *nspname, *rel;
    Oid         source, anchor, key_type;
    ArrayType  *key_types = NULL;
    ArrayType  *keys;
    bool        is_join, topology, node;
    char        relkind, persistence;
    Oid         relnsp;

    args[0] = Int32GetDatum(mapping_id);
    if (SPI_execute_with_args("SELECT m.graph_id, m.mapping_type, m.storage, m.source_schema,"
                              "       m.source_table, m.source_oid, m.anchor_oid, m.key_type,"
                              "       m.key_types, COALESCE(m.id_columns, ARRAY[m.id_column]),"
                              "       m.from_table IS NOT NULL"
                              "  FROM plexaridb.pdb_mapped_graph_mappings m"
                              " WHERE m.mapping_id = $1",
                              1, argtypes, args, NULL, false, 1) != SPI_OK_SELECT)
        elog(ERROR, "pdb_graph_dump: mapping %d could not be read", mapping_id);
    if (SPI_processed == 0)
        return psprintf("mapping %d is gone", mapping_id);
    row = SPI_copytuple(SPI_tuptable->vals[0]);
    td = CreateTupleDescCopy(SPI_tuptable->tupdesc);
    gid = DatumGetInt32(SPI_getbinval(row, td, 1, &isnull));
    mtype = SPI_getvalue(row, td, 2);
    storage = SPI_getvalue(row, td, 3);
    sschema = SPI_getvalue(row, td, 4);
    stable = SPI_getvalue(row, td, 5);
    source = DatumGetObjectId(SPI_getbinval(row, td, 6, &isnull));
    if (isnull)
        source = InvalidOid;
    anchor = DatumGetObjectId(SPI_getbinval(row, td, 7, &isnull));
    if (isnull)
        anchor = InvalidOid;
    key_type = DatumGetObjectId(SPI_getbinval(row, td, 8, &isnull));
    if (isnull)
        key_type = InvalidOid;
    {
        Datum       d = SPI_getbinval(row, td, 9, &isnull);

        if (!isnull)
            key_types = DatumGetArrayTypeP(d);
    }
    keys = DatumGetArrayTypeP(SPI_getbinval(row, td, 10, &isnull));
    is_join = DatumGetBool(SPI_getbinval(row, td, 11, &isnull));
    topology = storage != NULL && strcmp(storage, "topology") == 0;
    node = mtype != NULL && strcmp(mtype, "node") == 0;

    if (!OidIsValid(source))
        return psprintf("the source registered as %s is gone", gd_qname(sschema, stable));
    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(source));
    if (!HeapTupleIsValid(tp))
        return psprintf("the source registered as %s is gone", gd_qname(sschema, stable));
    relkind = ((Form_pg_class) GETSTRUCT(tp))->relkind;
    persistence = ((Form_pg_class) GETSTRUCT(tp))->relpersistence;
    relnsp = ((Form_pg_class) GETSTRUCT(tp))->relnamespace;
    ReleaseSysCache(tp);
    nspname = get_namespace_name(relnsp);
    if (nspname == NULL || get_rel_name(source) == NULL)
        return psprintf("the source registered as %s is gone", gd_qname(sschema, stable));
    rel = gd_qname(nspname, get_rel_name(source));

    if (gd_schema_refused(nspname))
        return psprintf("the source %s is in a schema no graph reads", rel);
    if (OidIsValid(getExtensionOfObject(RelationRelationId, source)))
        return psprintf("the source %s belongs to an extension", rel);
    if (persistence == RELPERSISTENCE_TEMP)
        return psprintf("the source %s is a temporary table", rel);
    if (topology ? !(relkind == RELKIND_RELATION || relkind == RELKIND_PARTITIONED_TABLE)
        : !(relkind == RELKIND_RELATION || relkind == RELKIND_PARTITIONED_TABLE ||
            relkind == RELKIND_VIEW || relkind == RELKIND_MATVIEW ||
            relkind == RELKIND_FOREIGN_TABLE))
        return psprintf("the source %s is not a kind of relation a %s graph reads", rel,
                        topology ? "topology" : "copying");

    if (node && !is_join)
    {
        Datum      *kd;
        bool       *kn;
        int         nk, i;
        Oid        *kt = NULL;
        int         nkt = 0;

        deconstruct_array(keys, TEXTOID, -1, false, TYPALIGN_INT, &kd, &kn, &nk);
        if (key_types != NULL)
        {
            Datum      *td2;
            bool       *tn2;

            deconstruct_array(key_types, OIDOID, sizeof(Oid), true, TYPALIGN_INT,
                              &td2, &tn2, &nkt);
            kt = palloc_extended(sizeof(Oid) * Max(nkt, 1), MCXT_ALLOC_HUGE);
            for (i = 0; i < nkt; i++)
                kt[i] = tn2[i] ? InvalidOid : DatumGetObjectId(td2[i]);
            if (nkt != nk)
                return psprintf("the key types registered for %s are not one for each key column",
                                rel);
        }
        for (i = 0; i < nk; i++)
        {
            char       *col = kn[i] ? NULL : TextDatumGetCString(kd[i]);
            AttrNumber  att = col ? get_attnum(source, col) : InvalidAttrNumber;
            Oid         typ;
            Oid         targ[1] = {OIDOID};
            Datum       targs[1];

            CHECK_FOR_INTERRUPTS();
            if (att == InvalidAttrNumber)
                return psprintf("key column %s of %s is gone", gd_name(col), rel);
            typ = get_atttype(source, att);
            if ((kt != NULL && kt[i] != typ) ||
                (i == 0 && nk == 1 && OidIsValid(key_type) && key_type != typ))
                return psprintf("key column %s of %s is not of the type it was registered with",
                                gd_name(col), rel);
            targs[0] = ObjectIdGetDatum(typ);
            if (SPI_execute_with_args("SELECT plexaridb._pdb_mapped_key_type_ok($1)",
                                      1, targ, targs, NULL, false, 1) != SPI_OK_SELECT ||
                SPI_processed != 1)
                elog(ERROR, "pdb_graph_dump: a key type could not be judged");
            if (!DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1,
                                            &isnull)))
                return psprintf("key column %s of %s is of a type that cannot key a graph",
                                gd_name(col), rel);
        }
    }

    if (topology && node && !OidIsValid(anchor))
        return psprintf("the topology source %s has no anchor", rel);
    if (OidIsValid(anchor))
    {
        char        akind;
        Oid         ansp;
        char       *anspname;

        tp = SearchSysCache1(RELOID, ObjectIdGetDatum(anchor));
        if (!HeapTupleIsValid(tp))
            return psprintf("the anchor of %s is gone", rel);
        akind = ((Form_pg_class) GETSTRUCT(tp))->relkind;
        ansp = ((Form_pg_class) GETSTRUCT(tp))->relnamespace;
        ReleaseSysCache(tp);
        anspname = get_namespace_name(ansp);
        if (akind != RELKIND_VIEW || anspname == NULL ||
            strcmp(anspname, "plexaridb_sources") != 0)
            return psprintf("the anchor of %s is not a view in plexaridb_sources", rel);
        args[0] = Int32GetDatum(gid);
        args[1] = ObjectIdGetDatum(anchor);
        args[2] = ObjectIdGetDatum(source);
        args[3] = CStringGetTextDatum(sschema);
        args[4] = CStringGetTextDatum(stable);
        if (SPI_execute_with_args(
                "WITH d AS (SELECT dp.refobjid, dp.refobjsubid"
                "             FROM pg_catalog.pg_rewrite r"
                "             JOIN pg_catalog.pg_depend dp"
                "               ON dp.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass"
                "              AND dp.objid = r.oid"
                "              AND dp.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass"
                "              AND dp.deptype = 'n'"
                "            WHERE r.ev_class = $2 AND dp.refobjid <> $2),"
                " w AS (SELECT a.attnum"
                "         FROM plexaridb._pdb_mapped_anchor_spec($1, $4, $5) s,"
                "              pg_catalog.unnest(s.columns) c(col)"
                "         JOIN pg_catalog.pg_attribute a ON a.attrelid = $3 AND a.attname = c.col"
                "                                       AND NOT a.attisdropped)"
                "SELECT NOT EXISTS (SELECT 1 FROM w)"
                "    OR EXISTS (SELECT 1 FROM d WHERE d.refobjid <> $3 OR d.refobjsubid = 0)"
                "    OR EXISTS (SELECT refobjsubid FROM d EXCEPT SELECT attnum FROM w)"
                "    OR EXISTS (SELECT attnum FROM w EXCEPT SELECT refobjsubid FROM d)",
                5, argtypes, args, NULL, false, 1) != SPI_OK_SELECT ||
            SPI_processed != 1)
            elog(ERROR, "pdb_graph_dump: the anchor of %s could not be read", rel);
        if (DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull)))
            return psprintf("the anchor of %s is not over exactly the columns the graph reads", rel);
    }
    return NULL;
}

/* Refuse the restore at a registration it cannot resolve or accept. */
static void
gd_refuse_registration(const char *why, const char *hint)
{
    ereport(ERROR,
            (errcode(ERRCODE_DATA_EXCEPTION),
             errmsg("pdb_graph_dump: the restored graph stream is refused: %s", why),
             errdetail("Nothing of the stream was written to the graph."),
             hint ? errhint("%s", hint) : 0));
}

/*
 * Write the registrations the stream carries.  Each owner is an existing
 * role, named as the source named it: another role would change whose
 * privileges every read of the sources runs with, so a missing one
 * refuses.  Each mapping's source, anchor and key types are resolved from
 * the names they have in the dump, each name looked up whole in its own
 * schema, never parsed and never through search_path; a source in a
 * refused schema, a relation that is not of the kind the dump's was, or
 * an anchor outside plexaridb_sources refuses.  The mappings are written
 * with their ids and unverified, then each is checked by the object ids it
 * now holds (gd_registration_problem).  This is the one function of this
 * file that looks a relation or a type up by name
 * (scripts/check-dump-carrier.sh).  The caller is connected to SPI.
 */
static void
gd_resolve_registration(void)
{
    SPITupleTable *tt;
    uint64      n, i;
    bool        isnull;

    if (SPI_execute("SELECT (body->>'graph_id')::pg_catalog.int4, body->>'owner'"
                    "  FROM plexaridb._pdb_graph_dump_park"
                    " WHERE kind = 'registration' ORDER BY pos", false, 0) != SPI_OK_SELECT)
        elog(ERROR, "pdb_graph_dump: the registrations could not be read");
    tt = SPI_tuptable;
    n = SPI_processed;
    for (i = 0; i < n; i++)
    {
        int32       gid = DatumGetInt32(SPI_getbinval(tt->vals[i], tt->tupdesc, 1, &isnull));
        char       *owner = SPI_getvalue(tt->vals[i], tt->tupdesc, 2);
        Oid         role = get_role_oid(owner, true);
        Oid         types[3] = {INT4OID, OIDOID, TEXTOID};
        Datum       vals[3];

        CHECK_FOR_INTERRUPTS();
        if (!OidIsValid(role))
            gd_refuse_registration(psprintf("the owner of registered graph %d, role %s, "
                                            "does not exist in this cluster", gid, gd_name(owner)),
                                   "Create the roles first (pg_dumpall --roles-only), then "
                                   "restore again.");
        vals[0] = Int32GetDatum(gid);
        vals[1] = ObjectIdGetDatum(role);
        vals[2] = CStringGetTextDatum(owner);
        if (SPI_execute_with_args("INSERT INTO plexaridb.pdb_mapped_graph_owner"
                                  " (graph_id, owner_oid, owner_name) VALUES ($1, $2, $3)",
                                  3, types, vals, NULL, false, 0) != SPI_OK_INSERT)
            elog(ERROR, "pdb_graph_dump: an owner could not be written");
    }

    if (SPI_execute("SELECT j.value, (j.value->>'mapping_id')::pg_catalog.int4,"
                    "       j.value->>'source_nsp', j.value->>'source_rel',"
                    "       j.value->>'source_relkind', j.value->>'anchor_nsp',"
                    "       j.value->>'anchor_rel', j.value->>'key_type_nsp',"
                    "       j.value->>'key_type_name',"
                    "       CASE WHEN pg_catalog.jsonb_typeof(j.value->'key_type_names') = 'array'"
                    "            THEN ARRAY(SELECT kt.value->>0 FROM pg_catalog.jsonb_array_elements("
                    "                           j.value->'key_type_names') WITH ORDINALITY kt(value, o)"
                    "                        ORDER BY kt.o) END,"
                    "       CASE WHEN pg_catalog.jsonb_typeof(j.value->'key_type_names') = 'array'"
                    "            THEN ARRAY(SELECT kt.value->>1 FROM pg_catalog.jsonb_array_elements("
                    "                           j.value->'key_type_names') WITH ORDINALITY kt(value, o)"
                    "                        ORDER BY kt.o) END"
                    "  FROM plexaridb._pdb_graph_dump_park k,"
                    "       LATERAL pg_catalog.jsonb_array_elements(k.body->'mappings') j"
                    " WHERE k.kind = 'registration'"
                    " ORDER BY 2", false, 0) != SPI_OK_SELECT)
        elog(ERROR, "pdb_graph_dump: the mappings could not be read");
    tt = SPI_tuptable;
    n = SPI_processed;
    for (i = 0; i < n; i++)
    {
        HeapTuple   t = tt->vals[i];
        TupleDesc   d = tt->tupdesc;
        int32       mid = DatumGetInt32(SPI_getbinval(t, d, 2, &isnull));
        char       *snsp = SPI_getvalue(t, d, 3);
        char       *srel = SPI_getvalue(t, d, 4);
        char       *skind = SPI_getvalue(t, d, 5);
        char       *ansp = SPI_getvalue(t, d, 6);
        char       *arel = SPI_getvalue(t, d, 7);
        char       *ktnsp = SPI_getvalue(t, d, 8);
        char       *ktname = SPI_getvalue(t, d, 9);
        Datum       ktnsps = SPI_getbinval(t, d, 10, &isnull);
        bool        no_kts = isnull;
        Datum       ktnames = SPI_getbinval(t, d, 11, &isnull);
        Oid         source = InvalidOid;
        Oid         anchor = InvalidOid;
        Oid         key_type = InvalidOid;
        Datum       key_types = (Datum) 0;
        Oid         types[5] = {JSONBOID, OIDOID, OIDOID, OIDOID, OIDARRAYOID};
        Datum       vals[5];
        char        nulls[5] = {' ', 'n', 'n', 'n', 'n'};

        CHECK_FOR_INTERRUPTS();

        if (snsp != NULL)
        {
            Oid         nspoid;

            if (gd_schema_refused(snsp))
                gd_refuse_registration(psprintf("the source of mapping %d is in schema %s, "
                                                "where no graph reads", mid, gd_name(snsp)), NULL);
            nspoid = get_namespace_oid(snsp, true);
            if (OidIsValid(nspoid))
                source = get_relname_relid(srel, nspoid);
            if (!OidIsValid(source))
                gd_refuse_registration(psprintf("the source of mapping %d, %s, does not exist "
                                                "in this database", mid,
                                                gd_qname(snsp, srel)),
                                       "Restore the source tables with the graph.");
            if (skind == NULL || strlen(skind) != 1 || get_rel_relkind(source) != skind[0])
                gd_refuse_registration(psprintf("the source of mapping %d, %s, is not the kind "
                                                "of relation the dump's source was", mid,
                                                gd_qname(snsp, srel)), NULL);
            nulls[1] = ' ';
        }
        if (ansp != NULL)
        {
            Oid         nspoid;

            if (strcmp(ansp, "plexaridb_sources") != 0)
                gd_refuse_registration(psprintf("the anchor of mapping %d is not in "
                                                "plexaridb_sources", mid), NULL);
            nspoid = get_namespace_oid(ansp, true);
            if (OidIsValid(nspoid))
                anchor = get_relname_relid(arel, nspoid);
            if (!OidIsValid(anchor))
                gd_refuse_registration(psprintf("the anchor of mapping %d, %s, does not exist "
                                                "in this database", mid,
                                                gd_qname(ansp, arel)), NULL);
            nulls[2] = ' ';
        }
        if (ktnsp != NULL)
        {
            Oid         nspoid = get_namespace_oid(ktnsp, true);

            if (OidIsValid(nspoid))
                key_type = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
                                           CStringGetDatum(ktname), ObjectIdGetDatum(nspoid));
            if (!OidIsValid(key_type))
                gd_refuse_registration(psprintf("the key type of mapping %d, %s, does not exist "
                                                "in this database", mid,
                                                gd_qname(ktnsp, ktname)), NULL);
            nulls[3] = ' ';
        }
        if (!no_kts && !isnull)
        {
            Datum      *nd, *td;
            bool       *nn, *tnull;
            int         nn_count, nt_count, k;
            Datum      *oids;

            deconstruct_array(DatumGetArrayTypeP(ktnsps), TEXTOID, -1, false, TYPALIGN_INT,
                              &nd, &nn, &nn_count);
            deconstruct_array(DatumGetArrayTypeP(ktnames), TEXTOID, -1, false, TYPALIGN_INT,
                              &td, &tnull, &nt_count);
            oids = palloc_extended(sizeof(Datum) * Max(nn_count, 1), MCXT_ALLOC_HUGE);
            for (k = 0; k < nn_count; k++)
            {
                Oid         nspoid = InvalidOid;
                Oid         typ = InvalidOid;
                char       *kn = nn[k] ? NULL : TextDatumGetCString(nd[k]);
                char       *kt = (k >= nt_count || tnull[k]) ? NULL : TextDatumGetCString(td[k]);

                if (kn != NULL && kt != NULL)
                    nspoid = get_namespace_oid(kn, true);
                if (OidIsValid(nspoid))
                    typ = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
                                          CStringGetDatum(kt), ObjectIdGetDatum(nspoid));
                if (!OidIsValid(typ))
                    gd_refuse_registration(psprintf("a key type of mapping %d does not exist in "
                                                    "this database", mid), NULL);
                oids[k] = ObjectIdGetDatum(typ);
            }
            key_types = PointerGetDatum(construct_array(oids, nn_count, OIDOID, sizeof(Oid),
                                                        true, TYPALIGN_INT));
            nulls[4] = ' ';
        }
        vals[0] = SPI_getbinval(t, d, 1, &isnull);
        vals[1] = ObjectIdGetDatum(source);
        vals[2] = ObjectIdGetDatum(anchor);
        vals[3] = ObjectIdGetDatum(key_type);
        vals[4] = key_types;
        if (SPI_execute_with_args(
                "INSERT INTO plexaridb.pdb_mapped_graph_mappings"
                "       (mapping_id, graph_name, graph_id, mapping_type, source_schema,"
                "        source_table, id_column, id_columns, label_expr, properties_columns,"
                "        fk_column, fk_columns, target_schema, target_table, edge_type,"
                "        created_at, storage, from_schema, from_table, properties_sources,"
                "        source_oid, anchor_oid, key_type, key_types, verified)"
                "SELECT r.mapping_id, r.graph_name, r.graph_id, r.mapping_type, r.source_schema,"
                "       r.source_table, r.id_column, r.id_columns, r.label_expr,"
                "       r.properties_columns, r.fk_column, r.fk_columns, r.target_schema,"
                "       r.target_table, r.edge_type, r.created_at, COALESCE(r.storage, 'copy'),"
                "       r.from_schema, r.from_table, r.properties_sources, $2, $3, $4, $5, false"
                "  FROM pg_catalog.jsonb_populate_record("
                "           NULL::plexaridb.pdb_mapped_graph_mappings, $1) r",
                5, types, vals, nulls, false, 0) != SPI_OK_INSERT)
            elog(ERROR, "pdb_graph_dump: a mapping could not be written");
    }

    /* Every mapping with a source, checked by what it now holds. */
    for (i = 0; i < n; i++)
    {
        int32       mid = DatumGetInt32(SPI_getbinval(tt->vals[i], tt->tupdesc, 2, &isnull));
        char       *why;

        CHECK_FOR_INTERRUPTS();
        if (SPI_getvalue(tt->vals[i], tt->tupdesc, 3) == NULL)
            continue;
        why = gd_registration_problem(mid);
        if (why != NULL)
            gd_refuse_registration(psprintf("mapping %d: %s", mid, why), NULL);
    }
}

/*
 * Write the graph's nodes, memberships, departures and relationships.  A
 * registered graph's rows are its sync's, which the mapped write guards
 * and the topology refusal (pdb_tam_refuse_external) let through only while
 * plexaridb.mapped_sync_in_progress is on.  This function alone of this
 * file turns it on, at a nesting level of its own, for these writes only,
 * and sets it back however they end: the resolution and the checks before
 * and after run with it off.  The caller is connected to SPI.
 */
static void
gd_write_graph_rows(void)
{
    int         nest = NewGUCNestLevel();

    PG_TRY();
    {
        (void) set_config_option("plexaridb.mapped_sync_in_progress", "on", PGC_SUSET,
                                 PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);

        /* The nodes, each in its home graph: a node of a named graph gets
         * its membership of it, and leaves the default graph, from the
         * insert's triggers.  Then the other memberships, and the
         * departures: the nodes whose default-graph bit is not the one
         * their home graph gave them. */
        gd_exec("INSERT INTO plexaridb.pdb_nodes"
                "       (node_id, node_type, node_labels, properties, created_at, updated_at,"
                "        graph_id)"
                "SELECT r.node_id, r.node_type, r.node_labels, r.properties, r.created_at,"
                "       r.updated_at, r.graph_id"
                "  FROM plexaridb._pdb_graph_dump_park p,"
                "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_nodes, p.body) r"
                " WHERE p.kind = 'node'",
                SPI_OK_INSERT);
        gd_exec("INSERT INTO plexaridb.pdb_node_graphs (node_id, graph_id)"
                "SELECT r.node_id, r.graph_id"
                "  FROM plexaridb._pdb_graph_dump_park p,"
                "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_node_graphs,"
                "                                                p.body) r"
                " WHERE p.kind = 'membership'"
                "    ON CONFLICT (node_id, graph_id) DO NOTHING",
                SPI_OK_INSERT);
        gd_exec("UPDATE plexaridb.pdb_nodes n SET in_default = r.in_default"
                "  FROM plexaridb._pdb_graph_dump_park p,"
                "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_nodes, p.body) r"
                " WHERE p.kind = 'departure' AND n.node_id = r.node_id",
                SPI_OK_UPDATE);

        /* The relationships, each in its home graph; the triggers derive
         * their default-graph bits and named-graph rows from their ends. */
        gd_exec("INSERT INTO plexaridb.pdb_edges"
                "       (edge_id, from_node, to_node, edge_type, properties, weight, graph_id)"
                "SELECT r.edge_id, r.from_node, r.to_node, r.edge_type,"
                "       COALESCE(r.properties, '{}'::pg_catalog.jsonb), r.weight, r.graph_id"
                "  FROM plexaridb._pdb_graph_dump_park p,"
                "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_edges, p.body) r"
                " WHERE p.kind = 'relationship'",
                SPI_OK_INSERT);
    }
    PG_FINALLY();
    {
        AtEOXact_GUC(false, nest);
    }
    PG_END_TRY();
}

/*
 * The end row: check the parked stream, then write the graph.  Runs as the
 * calling role, in the end row's transaction, with the scope settings
 * cleared (gd_pin_path).  The order is the one the triggers need: the
 * graphs before the rows that name them, the registrations before their
 * graphs' rows, the nodes before their memberships, the departures before
 * the relationships, whose default-graph bits and named-graph rows the
 * triggers derive from their ends, and the node maps after the nodes they
 * name.  The apply never reads a source table: under pg_restore -j the
 * sources load beside the carrier, so a registration's rows are written as
 * the dump read them, and pdb_mapped_graph_verify compares them with the
 * sources once the restore is done.
 */
static void
gd_apply_stream(Jsonb *end_body)
{
    bool        isnull;
    Datum       d;
    int         nest;

    gd_require_restorer();
    nest = gd_pin_path();
    SPI_connect();

    gd_check(gd_frame_check, end_body);

    if (SPI_execute(gd_target_check, false, 1) != SPI_OK_SELECT || SPI_processed != 1)
        elog(ERROR, "pdb_graph_dump: the target graph could not be read");
    d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
    if (!isnull)
        ereport(ERROR,
                (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                 errmsg("pdb_graph_dump: the graph of this database is not empty: it holds %s",
                        gd_text(TextDatumGetCString(d))),
                 errdetail("A dump's graph is restored into a database whose graph holds no "
                           "node, relationship, named graph or registration."),
                 errhint("Restore into a new database: CREATE DATABASE, then pg_restore or psql.")));

    gd_check(gd_rows_check, end_body);

    /* The named graphs with their ids, and the graph id sequence past them,
     * so a graph created after the restore takes a new id. */
    gd_exec("INSERT INTO plexaridb.pdb_graphs (graph_id, graph_name, created_at)"
            "SELECT r.graph_id, r.graph_name, r.created_at"
            "  FROM plexaridb._pdb_graph_dump_park p,"
            "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_graphs, p.body) r"
            " WHERE p.kind = 'graph' ORDER BY r.graph_id",
            SPI_OK_INSERT);
    gd_exec("INSERT INTO plexaridb.pdb_property_graphs"
            "       (graph_name, description, vertex_labels, edge_labels, config, created_at)"
            "SELECT r.graph_name, r.description, COALESCE(r.vertex_labels, '{}'),"
            "       COALESCE(r.edge_labels, '{}'), r.config, r.created_at"
            "  FROM plexaridb._pdb_graph_dump_park p,"
            "       LATERAL pg_catalog.jsonb_populate_record(NULL::plexaridb.pdb_property_graphs,"
            "                                                p.body) r"
            " WHERE p.kind = 'property_graph'",
            SPI_OK_INSERT);

    /* The relationship types in the order of their ids, so a graph whose
     * types were registered from id 0 gets the same ids back; then the
     * registrant each was charged to, the source's own, none included.  A
     * role the new cluster lacks is charged to no one, with a warning
     * naming the types. */
    gd_exec("SELECT pg_catalog.count(plexaridb.pdb_edge_type_id(body->>'name'))"
            "  FROM (SELECT body FROM plexaridb._pdb_graph_dump_park"
            "         WHERE kind = 'edge_type' ORDER BY pos) p",
            SPI_OK_SELECT);
    gd_exec("UPDATE plexaridb.pdb_edge_types t"
            "   SET registered_tenant = p.body->>'tenant',"
            "       registered_role = pg_catalog.to_regrole(p.body->>'role')"
            "  FROM plexaridb._pdb_graph_dump_park p"
            " WHERE p.kind = 'edge_type' AND t.edge_type = p.body->>'name'",
            SPI_OK_UPDATE);
    if (SPI_execute("SELECT pg_catalog.string_agg(body->>'name', ', ' ORDER BY pos)"
                    "  FROM plexaridb._pdb_graph_dump_park"
                    " WHERE kind = 'edge_type' AND body->>'role' IS NOT NULL"
                    "   AND pg_catalog.to_regrole(body->>'role') IS NULL",
                    false, 1) == SPI_OK_SELECT && SPI_processed == 1)
    {
        d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
        if (!isnull)
            ereport(WARNING,
                    (errmsg("pdb_graph_dump: relationship types registered by a role this "
                            "cluster lacks are charged to no role: %s",
                            gd_text(TextDatumGetCString(d)))));
    }

    /* The registrations, before the rows of their graphs. */
    gd_resolve_registration();

    gd_write_graph_rows();

    /* The node maps verbatim, the pending changes in their order under new
     * log numbers, and a fresh refresh state for each registered graph: no
     * failure, no back-off.  The first refresh after the verify takes the
     * changes. */
    gd_exec("INSERT INTO plexaridb.pdb_mapped_node_map"
            "       (graph_id, source_schema, source_table, source_pk, node_id, deleted_at)"
            "SELECT r.graph_id, r.source_schema, r.source_table, r.source_pk, r.node_id,"
            "       r.deleted_at"
            "  FROM plexaridb._pdb_graph_dump_park p,"
            "       LATERAL pg_catalog.jsonb_populate_record("
            "           NULL::plexaridb.pdb_mapped_node_map, p.body) r"
            " WHERE p.kind = 'node_map'",
            SPI_OK_INSERT);
    gd_exec("INSERT INTO plexaridb.pdb_mapped_change_log"
            "       (graph_id, source_schema, source_table, source_pk, op, changed_at)"
            "SELECT r.graph_id, r.source_schema, r.source_table, r.source_pk, r.op,"
            "       COALESCE(r.changed_at, pg_catalog.now())"
            "  FROM plexaridb._pdb_graph_dump_park p,"
            "       LATERAL pg_catalog.jsonb_populate_record("
            "           NULL::plexaridb.pdb_mapped_change_log, p.body) r"
            " WHERE p.kind = 'change' ORDER BY p.pos",
            SPI_OK_INSERT);
    gd_exec("INSERT INTO plexaridb.pdb_mapped_refresh_state (graph_id)"
            "SELECT (body->>'graph_id')::pg_catalog.int4 FROM plexaridb._pdb_graph_dump_park"
            " WHERE kind = 'registration' AND body->'mappings' <> '[]'::pg_catalog.jsonb"
            "    ON CONFLICT (graph_id) DO NOTHING",
            SPI_OK_INSERT);

    /* A source whose default graph was marked as one some row has left is
     * marked here too, whatever the rows did: the marker only makes reads
     * check the bit.  The reverse, a marker the restore set that the
     * source did not have, is refused by the check after the apply. */
    gd_exec("INSERT INTO plexaridb.pdb_default_graph_partial (marker)"
            "SELECT 1 FROM plexaridb._pdb_graph_dump_park"
            " WHERE kind = 'header' AND (body->>'partial')::pg_catalog.bool"
            "    ON CONFLICT DO NOTHING",
            SPI_OK_INSERT);

    gd_check(gd_after_check, end_body);

    /* The id sequences at least as far as the source had them and past
     * every id the stream holds: a source may hold ids above its sequence
     * (an explicit id), and the restored graph must never hand one out
     * again. */
    gd_exec("WITH h AS (SELECT body FROM plexaridb._pdb_graph_dump_park WHERE kind = 'header')"
            "SELECT pg_catalog.setval('plexaridb.pdb_node_id_seq', GREATEST("
            "           (SELECT last_value FROM plexaridb.pdb_node_id_seq),"
            "           (SELECT (body->>'node_seq')::pg_catalog.int8 FROM h),"
            "           (SELECT pg_catalog.max((body->>'node_id')::pg_catalog.int8)"
            "              FROM plexaridb._pdb_graph_dump_park WHERE kind = 'node'))),"
            "       pg_catalog.setval('plexaridb.pdb_edge_id_seq', GREATEST("
            "           (SELECT last_value FROM plexaridb.pdb_edge_id_seq),"
            "           (SELECT (body->>'edge_seq')::pg_catalog.int8 FROM h),"
            "           (SELECT pg_catalog.max((body->>'edge_id')::pg_catalog.int8)"
            "              FROM plexaridb._pdb_graph_dump_park WHERE kind = 'relationship'))),"
            "       pg_catalog.setval('plexaridb.pdb_graphs_graph_id_seq', GREATEST("
            "           (SELECT last_value FROM plexaridb.pdb_graphs_graph_id_seq),"
            "           (SELECT (body->>'graph_seq')::pg_catalog.int8 FROM h),"
            "           (SELECT pg_catalog.max((body->>'graph_id')::pg_catalog.int8)"
            "              FROM plexaridb._pdb_graph_dump_park WHERE kind = 'graph'))),"
            "       pg_catalog.setval('plexaridb.pdb_mapped_graph_mappings_mapping_id_seq',"
            "           GREATEST("
            "           (SELECT last_value FROM plexaridb.pdb_mapped_graph_mappings_mapping_id_seq),"
            "           (SELECT (body->>'mapping_seq')::pg_catalog.int8 FROM h),"
            "           (SELECT pg_catalog.max(mapping_id) FROM plexaridb.pdb_mapped_graph_mappings))),"
            "       pg_catalog.setval('plexaridb.pdb_mapped_anchor_seq', GREATEST("
            "           (SELECT last_value FROM plexaridb.pdb_mapped_anchor_seq),"
            "           (SELECT (body->>'anchor_seq')::pg_catalog.int8 FROM h)))",
            SPI_OK_SELECT);

    gd_exec("DELETE FROM plexaridb._pdb_graph_dump_park", SPI_OK_DELETE);
    SPI_finish();
    gd_unpin_path(nest);
}

/*
 * The apply with its errors made safe to log.  An error raised under it
 * is raised again with the control characters of its message, details and
 * hint escaped.  The apply's own messages escape the names they quote,
 * but it also hands the stream's values to PostgreSQL's conversions and
 * to the tables' own checks, whose messages quote a value as it came: a
 * value holding a newline would forge a line of the server log.  The
 * error is not recovered from, only reworded, so the statement fails as
 * it would have.
 */
static void
gd_apply_escaped(Jsonb *end_body)
{
    MemoryContext caller = CurrentMemoryContext;

    PG_TRY();
    {
        gd_apply_stream(end_body);
    }
    PG_CATCH();
    {
        ErrorData  *err;

        MemoryContextSwitchTo(caller);
        err = CopyErrorData();
        FlushErrorState();
        if (err->message)
            err->message = gd_text(err->message);
        if (err->detail)
            err->detail = gd_text(err->detail);
        if (err->hint)
            err->hint = gd_text(err->hint);
        if (err->detail_log)
            err->detail_log = gd_text(err->detail_log);
        /* Every error is raised again.  A privilege refusal or a cancel is
         * named first, as each catch of the engine names what it may
         * never keep, so a later change that keeps some error here still
         * lets those through. */
        if (pdb_error_never_swallowed(err->sqlerrcode))
            ReThrowError(err);
        ReThrowError(err);
    }
    PG_END_TRY();
}

/* The end row's apply, with the user's graph hooks quiet for its writes. */
static void
gd_apply(Jsonb *end_body)
{
    bool        was = gd_applying;

    gd_applying = true;
    PG_TRY();
    {
        gd_apply_escaped(end_body);
    }
    PG_FINALLY();
    {
        gd_applying = was;
    }
    PG_END_TRY();
}

/*
 * _pdb_graph_dump_applying() RETURNS boolean: whether an end row is being
 * applied in this session, which the graph hooks' dispatch asks so the
 * restore's writes do not run them again.
 */
PG_FUNCTION_INFO_V1(_pdb_graph_dump_applying);
Datum
_pdb_graph_dump_applying(PG_FUNCTION_ARGS)
{
    (void) fcinfo;
    PG_RETURN_BOOL(gd_applying);
}

/*
 * _pdb_mapped_registration_problem(mapping_id) RETURNS text: what
 * gd_registration_problem finds wrong with a mapping now, or NULL.
 * pdb_mapped_graph_verify asks it of each mapping of the graph.
 */
PG_FUNCTION_INFO_V1(_pdb_mapped_registration_problem);
Datum
_pdb_mapped_registration_problem(PG_FUNCTION_ARGS)
{
    int         nest;
    char       *why;
    text       *result = NULL;

    if (!superuser())
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("only a superuser may check a registration")));
    nest = gd_pin_path();
    SPI_connect();
    why = gd_registration_problem(PG_GETARG_INT32(0));
    if (why != NULL)
    {
        /* In the caller's memory, which SPI_finish leaves. */
        size_t      len = strlen(why);

        result = (text *) SPI_palloc(VARHDRSZ + len);
        SET_VARSIZE(result, VARHDRSZ + len);
        memcpy(VARDATA(result), why, len);
    }
    SPI_finish();
    gd_unpin_path(nest);
    if (result == NULL)
        PG_RETURN_NULL();
    PG_RETURN_TEXT_P(result);
}

/* Park rows in arrival order; a header empties the park first. */
static void
gd_park(Datum *kinds, Datum *bodies, int n)
{
    Oid         argtypes[2] = {TEXTARRAYOID, JSONBARRAYOID};
    Datum       args[2];
    int         nest;

    if (n == 0)
        return;
    nest = gd_pin_path();
    args[0] = PointerGetDatum(construct_array(kinds, n, TEXTOID, -1, false, TYPALIGN_INT));
    args[1] = PointerGetDatum(construct_array(bodies, n, JSONBOID, -1, false, TYPALIGN_INT));
    SPI_connect();
    if (SPI_execute_with_args("INSERT INTO plexaridb._pdb_graph_dump_park (kind, body)"
                              "SELECT u.k, u.b"
                              "  FROM ROWS FROM (pg_catalog.unnest($1), pg_catalog.unnest($2))"
                              "       WITH ORDINALITY AS u(k, b, o) ORDER BY u.o",
                              2, argtypes, args, NULL, false, 0) != SPI_OK_INSERT)
        elog(ERROR, "pdb_graph_dump: the restored rows could not be parked");
    SPI_finish();
    gd_unpin_path(nest);
}

static void
gd_park_empty(void)
{
    int         nest = gd_pin_path();

    SPI_connect();
    gd_exec("DELETE FROM plexaridb._pdb_graph_dump_park", SPI_OK_DELETE);
    SPI_finish();
    gd_unpin_path(nest);
}

/*
 * The statement whose end row was applied last: a row after it in the same
 * statement is refused.  A statement hands its rows over in calls of one
 * row (INSERT) or a batch (COPY), so this outlives a call; it is told apart
 * by its transaction and its start.
 */
static LocalTransactionId gd_ended_lxid = InvalidLocalTransactionId;
static TimestampTz gd_ended_stmt = 0;

static bool
gd_statement_ended(void)
{
    return gd_ended_lxid == GD_MY_LXID &&
        gd_ended_stmt == GetCurrentStatementStartTimestamp();
}

/*
 * Take the rows of one write, in order: a header empties the park, the end
 * row applies the stream, and every other row is parked.
 */
static void
gd_write_rows(Relation rel, TupleTableSlot **slots, int nslots)
{
    Datum      *kinds = palloc_extended(sizeof(Datum) * Max(nslots, 1), MCXT_ALLOC_HUGE);
    Datum      *bodies = palloc_extended(sizeof(Datum) * Max(nslots, 1), MCXT_ALLOC_HUGE);
    int         n = 0;
    int         i;

    gd_require_own(rel);
    gd_require_restorer();
    for (i = 0; i < nslots; i++)
    {
        TupleTableSlot *slot = slots[i];
        char       *kind;

        CHECK_FOR_INTERRUPTS();
        slot_getallattrs(slot);
        if (slot->tts_isnull[0] || slot->tts_isnull[1])
            gd_refuse_stream("a row has no kind or no body");
        kind = TextDatumGetCString(slot->tts_values[0]);
        if (strcmp(kind, "header") != 0 && gd_statement_ended())
            gd_refuse_stream("a row follows the end row");
        if (strcmp(kind, "header") == 0)
        {
            gd_ended_lxid = InvalidLocalTransactionId;
            gd_park(kinds, bodies, n);
            n = 0;
            gd_park_empty();
        }
        if (strcmp(kind, "end") == 0)
        {
            gd_park(kinds, bodies, n);
            n = 0;
            gd_apply(DatumGetJsonbP(slot->tts_values[1]));
            gd_ended_lxid = GD_MY_LXID;
            gd_ended_stmt = GetCurrentStatementStartTimestamp();
            continue;
        }
        kinds[n] = slot->tts_values[0];
        bodies[n] = slot->tts_values[1];
        n++;
    }
    gd_park(kinds, bodies, n);
    pfree(kinds);
    pfree(bodies);
}

static void
gd_tuple_insert(Relation rel, TupleTableSlot *slot, CommandId cid,
                int options, BulkInsertState bistate)
{
    gd_write_rows(rel, &slot, 1);
}

static void
gd_multi_insert(Relation rel, TupleTableSlot **slots, int nslots,
                CommandId cid, int options, BulkInsertState bistate)
{
    gd_write_rows(rel, slots, nslots);
}

static void
gd_finish_bulk_insert(Relation rel, int options)
{
}

/* ---- storage, size and maintenance ------------------------------------- */

static void
gd_relation_set_new_filelocator(Relation rel, const RelFileLocator *newrlocator,
                                char persistence, TransactionId *freezeXid,
                                MultiXactId *minmulti)
{
    /* Only the extension's own table lives on this access method: one of
     * another name, or a rewrite's transient table, gets no storage. */
    gd_require_own(rel);
    /* An empty main fork, so a tool that opens the table's file finds one. */
    RelationCreateStorage(*newrlocator, persistence, true);
    *freezeXid = InvalidTransactionId;
    *minmulti = InvalidMultiXactId;
}

static void
gd_relation_nontransactional_truncate(Relation rel)
{
    /* No rows to remove. */
}

static void
gd_relation_vacuum(Relation rel, VacuumParams *params, BufferAccessStrategy bstrategy)
{
    /* No rows, so nothing to vacuum; a database-wide VACUUM passes. */
}

#if PG_VERSION_NUM >= 170000
static bool
gd_scan_analyze_next_block(TableScanDesc scan, ReadStream *stream)
{
    return false;
}
#else
static bool
gd_scan_analyze_next_block(TableScanDesc scan, BlockNumber blockno,
                           BufferAccessStrategy bstrategy)
{
    return false;
}
#endif

static bool
gd_scan_analyze_next_tuple(TableScanDesc scan, TransactionId OldestXmin,
                           double *liverows, double *deadrows, TupleTableSlot *slot)
{
    return false;
}

static uint64
gd_relation_size(Relation rel, ForkNumber forkNumber)
{
    return 0;
}

static bool
gd_relation_needs_toast_table(Relation rel)
{
    return false;
}

static void
gd_relation_estimate_size(Relation rel, int32 *attr_widths, BlockNumber *pages,
                          double *tuples, double *allvisfrac)
{
    *pages = 0;
    *tuples = 0;
    *allvisfrac = 0;
}

/* ---- refused ------------------------------------------------------------ */

static void
gd_scan_set_tidrange(TableScanDesc scan, ItemPointer mintid, ItemPointer maxtid)
{
    GD_REFUSE("a scan by row position");
}

static bool
gd_scan_getnextslot_tidrange(TableScanDesc scan, ScanDirection direction,
                             TupleTableSlot *slot)
{
    GD_REFUSE("a scan by row position");
    return false;
}

static Size
gd_parallelscan_estimate(Relation rel)
{
    GD_REFUSE("a parallel scan");
    return 0;
}

static Size
gd_parallelscan_initialize(Relation rel, ParallelTableScanDesc pscan)
{
    GD_REFUSE("a parallel scan");
    return 0;
}

static void
gd_parallelscan_reinitialize(Relation rel, ParallelTableScanDesc pscan)
{
    GD_REFUSE("a parallel scan");
}

static IndexFetchTableData *
gd_index_fetch_begin(Relation rel)
{
    GD_REFUSE("an index");
    return NULL;
}

static void
gd_index_fetch_reset(IndexFetchTableData *scan)
{
}

static void
gd_index_fetch_end(IndexFetchTableData *scan)
{
}

static bool
gd_index_fetch_tuple(struct IndexFetchTableData *scan, ItemPointer tid, Snapshot snapshot,
                     TupleTableSlot *slot, bool *call_again, bool *all_dead)
{
    GD_REFUSE("an index");
    return false;
}

static bool
gd_tuple_fetch_row_version(Relation rel, ItemPointer tid, Snapshot snapshot,
                           TupleTableSlot *slot)
{
    GD_REFUSE("a fetch by row position");
    return false;
}

static bool
gd_tuple_tid_valid(TableScanDesc scan, ItemPointer tid)
{
    GD_REFUSE("a fetch by row position");
    return false;
}

static void
gd_tuple_get_latest_tid(TableScanDesc scan, ItemPointer tid)
{
    GD_REFUSE("a fetch by row position");
}

static bool
gd_tuple_satisfies_snapshot(Relation rel, TupleTableSlot *slot, Snapshot snapshot)
{
    GD_REFUSE("a visibility test of a row");
    return false;
}

static TransactionId
gd_index_delete_tuples(Relation rel, TM_IndexDeleteOp *delstate)
{
    GD_REFUSE("an index");
    return InvalidTransactionId;
}

static void
gd_tuple_insert_speculative(Relation rel, TupleTableSlot *slot, CommandId cid,
                            int options, BulkInsertState bistate, uint32 specToken)
{
    GD_REFUSE("INSERT ... ON CONFLICT");
}

static void
gd_tuple_complete_speculative(Relation rel, TupleTableSlot *slot, uint32 specToken,
                              bool succeeded)
{
    GD_REFUSE("INSERT ... ON CONFLICT");
}

static TM_Result
gd_tuple_delete(Relation rel, ItemPointer tid, CommandId cid, Snapshot snapshot,
                Snapshot crosscheck, bool wait, TM_FailureData *tmfd, bool changingPart)
{
    GD_REFUSE("DELETE");
    return TM_Ok;
}

static TM_Result
gd_tuple_update(Relation rel, ItemPointer otid, TupleTableSlot *slot, CommandId cid,
                Snapshot snapshot, Snapshot crosscheck, bool wait, TM_FailureData *tmfd,
                LockTupleMode *lockmode,
#if PG_VERSION_NUM >= 160000
                TU_UpdateIndexes *update_indexes)
#else
                bool *update_indexes)
#endif
{
    GD_REFUSE("UPDATE");
    return TM_Ok;
}

static TM_Result
gd_tuple_lock(Relation rel, ItemPointer tid, Snapshot snapshot, TupleTableSlot *slot,
              CommandId cid, LockTupleMode mode, LockWaitPolicy wait_policy, uint8 flags,
              TM_FailureData *tmfd)
{
    GD_REFUSE("a row lock");
    return TM_Ok;
}

static void
gd_relation_copy_data(Relation rel, const RelFileLocator *newrlocator)
{
    GD_REFUSE("a move to another tablespace");
}

static void
gd_relation_copy_for_cluster(Relation OldTable, Relation NewTable, Relation OldIndex,
                             bool use_sort, TransactionId OldestXmin,
                             TransactionId *xid_cutoff, MultiXactId *multi_cutoff,
                             double *num_tuples, double *tups_vacuumed,
                             double *tups_recently_dead)
{
    GD_REFUSE("VACUUM FULL or CLUSTER");
}

static double
gd_index_build_range_scan(Relation table_rel, Relation index_rel, IndexInfo *index_info,
                          bool allow_sync, bool anyvisible, bool progress,
                          BlockNumber start_blockno, BlockNumber numblocks,
                          IndexBuildCallback callback, void *callback_state,
                          TableScanDesc scan)
{
    GD_REFUSE("an index");
    return 0;
}

static void
gd_index_validate_scan(Relation table_rel, Relation index_rel, IndexInfo *index_info,
                       Snapshot snapshot, ValidateIndexState *state)
{
    GD_REFUSE("an index");
}

#if PG_VERSION_NUM >= 180000
static bool
gd_scan_bitmap_next_tuple(TableScanDesc scan, TupleTableSlot *slot, bool *recheck,
                          uint64 *lossy_pages, uint64 *exact_pages)
{
    GD_REFUSE("a bitmap scan");
    return false;
}
#else
static bool
gd_scan_bitmap_next_block(TableScanDesc scan, TBMIterateResult *tbmres)
{
    GD_REFUSE("a bitmap scan");
    return false;
}

static bool
gd_scan_bitmap_next_tuple(TableScanDesc scan, TBMIterateResult *tbmres,
                          TupleTableSlot *slot)
{
    GD_REFUSE("a bitmap scan");
    return false;
}
#endif

static bool
gd_scan_sample_next_block(TableScanDesc scan, SampleScanState *scanstate)
{
    GD_REFUSE("TABLESAMPLE");
    return false;
}

static bool
gd_scan_sample_next_tuple(TableScanDesc scan, SampleScanState *scanstate,
                          TupleTableSlot *slot)
{
    GD_REFUSE("TABLESAMPLE");
    return false;
}

static const TableAmRoutine pdb_graph_dump_am_methods = {
    .type = T_TableAmRoutine,

    .slot_callbacks = gd_slot_callbacks,

    .scan_begin = gd_scan_begin,
    .scan_end = gd_scan_end,
    .scan_rescan = gd_scan_rescan,
    .scan_getnextslot = gd_scan_getnextslot,
    .scan_set_tidrange = gd_scan_set_tidrange,
    .scan_getnextslot_tidrange = gd_scan_getnextslot_tidrange,

    .parallelscan_estimate = gd_parallelscan_estimate,
    .parallelscan_initialize = gd_parallelscan_initialize,
    .parallelscan_reinitialize = gd_parallelscan_reinitialize,

    .index_fetch_begin = gd_index_fetch_begin,
    .index_fetch_reset = gd_index_fetch_reset,
    .index_fetch_end = gd_index_fetch_end,
    .index_fetch_tuple = gd_index_fetch_tuple,

    .tuple_fetch_row_version = gd_tuple_fetch_row_version,
    .tuple_tid_valid = gd_tuple_tid_valid,
    .tuple_get_latest_tid = gd_tuple_get_latest_tid,
    .tuple_satisfies_snapshot = gd_tuple_satisfies_snapshot,
    .index_delete_tuples = gd_index_delete_tuples,

    .tuple_insert = gd_tuple_insert,
    .tuple_insert_speculative = gd_tuple_insert_speculative,
    .tuple_complete_speculative = gd_tuple_complete_speculative,
    .multi_insert = gd_multi_insert,
    .tuple_delete = gd_tuple_delete,
    .tuple_update = gd_tuple_update,
    .tuple_lock = gd_tuple_lock,
    .finish_bulk_insert = gd_finish_bulk_insert,

#if PG_VERSION_NUM >= 160000
    .relation_set_new_filelocator = gd_relation_set_new_filelocator,
#else
    .relation_set_new_filenode = gd_relation_set_new_filelocator,
#endif
    .relation_nontransactional_truncate = gd_relation_nontransactional_truncate,
    .relation_copy_data = gd_relation_copy_data,
    .relation_copy_for_cluster = gd_relation_copy_for_cluster,
    .relation_vacuum = gd_relation_vacuum,
    .scan_analyze_next_block = gd_scan_analyze_next_block,
    .scan_analyze_next_tuple = gd_scan_analyze_next_tuple,
    .index_build_range_scan = gd_index_build_range_scan,
    .index_validate_scan = gd_index_validate_scan,

    .relation_size = gd_relation_size,
    .relation_needs_toast_table = gd_relation_needs_toast_table,
    .relation_estimate_size = gd_relation_estimate_size,

#if PG_VERSION_NUM < 180000
    .scan_bitmap_next_block = gd_scan_bitmap_next_block,
#endif
    .scan_bitmap_next_tuple = gd_scan_bitmap_next_tuple,
    .scan_sample_next_block = gd_scan_sample_next_block,
    .scan_sample_next_tuple = gd_scan_sample_next_tuple,
};

PG_FUNCTION_INFO_V1(pdb_graph_dump_am_handler);

Datum
pdb_graph_dump_am_handler(PG_FUNCTION_ARGS)
{
    PG_RETURN_POINTER(&pdb_graph_dump_am_methods);
}
