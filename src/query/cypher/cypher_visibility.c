/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * cypher_visibility.c — which store rows a restricted statement may see.
 *
 * The graph store holds every node and edge and applies no policy, so a
 * tier that reads the store declines for a caller under row security or
 * the statement's scope, and the SQL path (the statement's SQL form)
 * answers.  This file lets a named tier read the store for such a caller
 * instead, by judging each row before the tier uses it:
 *
 *   - a node by the caller's own row-security quals on pdb_nodes, as
 *     PostgreSQL builds them for a SELECT (get_row_security_policies),
 *     evaluated on the node's row, then by the statement's scope (allowed
 *     labels, tenant);
 *   - an edge by its type and its two endpoints, which is what the SQL
 *     form shows only when the edge tables' policies are exactly the ones
 *     pdb_enable_rls() writes, or rules of the two shapes that follow an
 *     edge as exactly: a rule on the topology that reads the edge's type
 *     and nothing else of the row, and a rule on the payload that asks for
 *     the payload's own edge.  The first are compared, tree for tree, with
 *     the rule texts parsed afresh; any other policy on an edge table
 *     declines.
 *
 * A sub-select in a rule that reads nothing of the row is one value for the
 * statement: it is run once, as the caller and under the statement's
 * snapshot, and the rule is judged with the value in its place.
 *
 * Everything this file cannot judge exactly declines: the object is not
 * built, and the tier hands the statement to the SQL form.  The object
 * belongs to
 * one statement's execution and is never kept past it.
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/parallel.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_auth_members.h"
#include "catalog/pg_class.h"
#include "catalog/dependency.h"
#include "catalog/pg_database.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_language.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/extension.h"
#include "executor/executor.h"
#include "executor/tuptable.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_clause.h"
#include "parser/parse_collate.h"
#include "parser/parse_node.h"
#include "parser/parse_relation.h"
#include "parser/parser.h"
#include "rewrite/rewriteHandler.h"
#include "rewrite/rewriteManip.h"
#include "rewrite/rowsecurity.h"
#include "tcop/dest.h"
#include "tcop/tcopprot.h"
#include "storage/lmgr.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "common/hashfn.h"
#include "utils/builtins.h"
#include "utils/catcache.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/resowner.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"
#include "pdb_error_codes.h"
#include "cypher_exec.h"
#include "cypher_visibility.h"

/* The rules pdb_enable_rls() writes on the edge tables, as the matcher
 * parses them.  The generator writes the same texts inline;
 * check-store-row-security.sh fails when the two copies differ. */
static const char *const vis_rule_endpoints =
    "EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.from_node) "
    "AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = pdb_edges_topology.to_node)";
static const char *const vis_rule_payload =
    "EXISTS (SELECT 1 FROM pdb_edges_topology t "
    "WHERE t.edge_id = pdb_edge_payload.edge_id)";
static const char *const vis_rule_types =
    "pdb_scope_unset(current_setting('plexaridb.allowed_edge_types', true)) "
    "OR edge_type_id IN (SELECT type_id FROM pdb_edge_type_counts "
    "WHERE edge_type = ANY(pdb_scope_names('plexaridb.allowed_edge_types', "
    "current_setting('plexaridb.allowed_edge_types', true))))";
static const char *const vis_rule_types_deny =
    "NOT pdb_scope_unset(current_setting('plexaridb.allowed_edge_types', true)) "
    "AND edge_type_id IN (SELECT type_id FROM pdb_edge_type_counts "
    "WHERE edge_type = ANY(pdb_scope_names('plexaridb.allowed_edge_types', "
    "current_setting('plexaridb.allowed_edge_types', true))))";

/* jsonb -> text and jsonb ->> text: a key's value, by the key alone; they
 * raise for no input */
#define VIS_JSONB_FIELD_OP 3211
#define VIS_JSONB_FIELD_TEXT_OP 3477

struct GsVisibility
{
    CypherExecContext *ctx;
    MemoryContext   mcxt;
    Oid             user;
    TupleDesc       desc;           /* pdb_nodes' row */
    TupleTableSlot *slot;
    EState         *estate;
    ExprContext    *econtext;
    ExprState      *quals;          /* NULL: no policy applies to pdb_nodes */
    Node           *quals_expr;     /* ... and the tree it runs */
    AttrNumber      labels_att;
    AttrNumber      type_col;       /* pdb_nodes.node_type */
    AttrNumber      props_att;
    AttrNumber      graph_att;
    bool            types_ruled;    /* the edge type policy is in force */
    bool            types_deny;     /* ... in its default-deny form */
    ExprState      *type_quals;     /* rules that read an edge's type alone */
    TupleTableSlot *type_slot;      /* a topology row holding only the type */
    AttrNumber      type_att;
    int8           *type_memo;      /* by type id: 0 unasked, 1 yes, 2 no */
    Datum           tenant_json;    /* to_jsonb(tenant), when the scope has one */
    HTAB           *memo;           /* node id -> verdict */
    struct VisPart *parts;          /* the quals' Params, by id - 1 */
    bool            policies_only;  /* the engine's scope is not applied:
                                     * an SQL-callable algorithm's call */
    bool            ready_known;    /* the store was asked once ... */
    bool            ready;          /* ... and this is what it said */
    int8            store_mode;     /* ... and how its runs are read
                                     * (GS_FILTERED_BASE and the rest) */
};

/*
 * A part of the quals that reads no column: a Param in the quals stands
 * for it, and it is evaluated at the first row that reaches it, as the
 * SQL form would, then kept for the statement (vis_fold_mutator).
 */
typedef struct VisPart
{
    ExprState  *state;
    Oid         type;
    int16       typlen;
    bool        typbyval;
    bool        done;
    bool        isnull;
    Datum       value;
} VisPart;

typedef struct VisMemo
{
    int64       id;
    bool        visible;
} VisMemo;

/* ---- what the edge tables' policies are, per backend ---- */

typedef struct VisEdgeVerdict
{
    bool        valid;
    Oid         user;
    bool        ok;             /* every policy is one of the generator's */
    bool        any;            /* a policy applies to the topology at all */
    bool        endpoints;
    bool        types;
    bool        types_deny;
    uint64      type_rules;     /* which topology quals read the type alone */
    uint64      gen;            /* the invalidation count it was read at */
} VisEdgeVerdict;

/* Type ids are a smallint's non-negative half. */
#define VIS_TYPE_IDS 32768

static VisEdgeVerdict vis_edges;
static uint64 vis_edges_gen = 0;    /* moved by every invalidation */
static bool vis_callbacks = false;
static int64 vis_builds = 0;
static int64 vis_anchor_reads = 0;
static int64 vis_declines = 0;
static int64 vis_admitted = 0;
static int64 vis_counts = 0;
static int64 vis_algorithms = 0;

static void
vis_reset_rel(Datum arg, Oid relid)
{
    vis_edges.valid = false;
    vis_edges_gen++;
}

static void
vis_reset_sys(Datum arg, int cacheid, uint32 hashvalue)
{
    vis_edges.valid = false;
    vis_edges_gen++;
}

/*
 * Roles.  What a user's statement gets of row security depends on the
 * user's own attributes (superuser, BYPASSRLS) and on every role it is a
 * member of: a policy names roles, and a table's owner, or a member of the
 * owning role, is not bound by it.  pg_authid and pg_auth_members are
 * shared catalogs, so every role, grant or revoke in any database of the
 * cluster invalidates them here.  Dropping everything at each would drop
 * the kept plans whenever another database's session touches a role, so a
 * change only marks the roles unsettled; before the count is next read,
 * each user the caches were filled for is looked at again, and the count
 * moves only when one of them now has other attributes or memberships.
 */
#define VIS_ROLE_USERS 64

typedef struct VisRoleUser
{
    Oid         user;
    uint64      print;          /* vis_role_print() when noted */
} VisRoleUser;

static VisRoleUser vis_role_users[VIS_ROLE_USERS];
static int  vis_nrole_users = 0;
/* Role changes reported, and how many of them the noted users have been
 * judged against: equal when settled.  A change reported while vis_gen
 * judges leaves them apart, and one that judging did not finish (an error)
 * too, so the next read judges again. */
static uint64 vis_role_changes = 0;
static uint64 vis_role_settled = 0;

static void
vis_roles_changed(Datum arg, int cacheid, uint32 hashvalue)
{
    vis_role_changes++;
}

/*
 * A digest of what row security reads of a role: its attributes, and every
 * role it is a member of, directly or through others, with how it is a
 * member, and which of them owns the current database (the one member of
 * pg_database_owner, by pg_database.datdba rather than a membership row).  Two calls agree exactly when none of those changed (or, rarely,
 * when a change collides in the 64-bit digest).
 */
static uint64
vis_role_print(Oid user)
{
    Oid        *roles;
    uint32     *rows;
    int         nroles = 0, cap = 16, nrows = 0, rcap = 16, i, j;
    uint64      h;
    HeapTuple   tp;
    Oid         dba = InvalidOid;

    tp = SearchSysCache1(DATABASEOID, ObjectIdGetDatum(MyDatabaseId));
    if (HeapTupleIsValid(tp))
    {
        dba = ((Form_pg_database) GETSTRUCT(tp))->datdba;
        ReleaseSysCache(tp);
    }
    roles = palloc(sizeof(Oid) * cap);
    rows = palloc(sizeof(uint32) * rcap);
    roles[nroles++] = user;
    for (i = 0; i < nroles; i++)
    {
        CatCList   *members;

        tp = SearchSysCache1(AUTHOID, ObjectIdGetDatum(roles[i]));
        if (rcap - nrows < 4)
        {
            rcap *= 2;
            rows = repalloc(rows, sizeof(uint32) * rcap);
        }
        rows[nrows++] = roles[i];
        if (HeapTupleIsValid(tp))
        {
            Form_pg_authid a = (Form_pg_authid) GETSTRUCT(tp);

            rows[nrows++] = (a->rolsuper ? 1 : 0) | (a->rolbypassrls ? 2 : 0) |
                (a->rolinherit ? 4 : 0) | (roles[i] == dba ? 8 : 0);
            ReleaseSysCache(tp);
        }
        else
            rows[nrows++] = 0xffffffff;
        members = SearchSysCacheList1(AUTHMEMMEMROLE, ObjectIdGetDatum(roles[i]));
        for (j = 0; j < members->n_members; j++)
        {
            Form_pg_auth_members m =
                (Form_pg_auth_members) GETSTRUCT(&members->members[j]->tuple);
            bool        seen = false;
            int         k;

            if (rcap - nrows < 4)
            {
                rcap *= 2;
                rows = repalloc(rows, sizeof(uint32) * rcap);
            }
            rows[nrows++] = roles[i];
            rows[nrows++] = m->roleid;
#if PG_VERSION_NUM >= 160000
            rows[nrows++] = (m->inherit_option ? 1 : 0) | (m->set_option ? 2 : 0) |
                (m->admin_option ? 4 : 0);
#else
            rows[nrows++] = m->admin_option ? 4 : 0;
#endif
            for (k = 0; k < nroles; k++)
                if (roles[k] == m->roleid)
                    seen = true;
            if (!seen)
            {
                if (nroles == cap)
                {
                    cap *= 2;
                    roles = repalloc(roles, sizeof(Oid) * cap);
                }
                roles[nroles++] = m->roleid;
            }
        }
        ReleaseSysCacheList(members);
    }
    /* the rows come in the order the roles were reached, which a change
     * elsewhere cannot reorder: the walk starts at the user and follows
     * each role's memberships in the catalog's index order */
    h = hash_bytes_extended((const unsigned char *) rows, sizeof(uint32) * nrows, 0);
    pfree(rows);
    pfree(roles);
    return h;
}

/* Remember the user the caches are about to be filled for. */
static void
vis_role_note(Oid user)
{
    int         i;

    for (i = 0; i < vis_nrole_users; i++)
        if (vis_role_users[i].user == user)
            return;
    if (vis_nrole_users == VIS_ROLE_USERS)
    {
        /* too many to track: forget them, and what was filled for them */
        vis_nrole_users = 0;
        vis_edges.valid = false;
        vis_edges_gen++;
    }
    vis_role_users[vis_nrole_users].user = user;
    vis_role_users[vis_nrole_users].print = vis_role_print(user);
    vis_nrole_users++;
}

/*
 * The invalidation count, after the roles are settled: a role change since
 * the last read moves it only when a noted user's attributes or memberships
 * differ now.  Every read of the count goes through here.
 */
static uint64
vis_gen(void)
{
    int         i;
    uint64      judging = vis_role_changes;

    if (vis_role_settled == judging)
        return vis_edges_gen;
    for (i = 0; i < vis_nrole_users; i++)
    {
        uint64      now = vis_role_print(vis_role_users[i].user);

        /* the count moves before the next digest is read, so an error
         * there cannot lose a change found here */
        if (now != vis_role_users[i].print)
        {
            vis_edges.valid = false;
            vis_edges_gen++;
            vis_role_users[i].print = now;
        }
    }
    vis_role_settled = judging;
    return vis_edges_gen;
}

/* Is user's digest held? */
static bool
vis_role_noted(Oid user)
{
    int         i;

    for (i = 0; i < vis_nrole_users; i++)
        if (vis_role_users[i].user == user)
            return true;
    return false;
}

/*
 * A view read by a policy's sub-select is expanded with its owner as the
 * role its tables are read as, so whether row security applies to those
 * tables, and which policies do, is the owner's: the plan depends on that
 * owner's attributes and memberships as well as the user's.  Notes every
 * such role of the plan; true when one was not noted before, in which case
 * the plan was made before its digest was taken and is not kept (the next
 * run plans with the digest already held).
 */
static bool
vis_plan_new_roles(PlannedStmt *stmt)
{
    bool        added = false;
    ListCell   *lc;

#if PG_VERSION_NUM >= 160000
    foreach(lc, stmt->permInfos)
    {
        RTEPermissionInfo *p = lfirst_node(RTEPermissionInfo, lc);

        if (OidIsValid(p->checkAsUser) && !vis_role_noted(p->checkAsUser))
        {
            vis_role_note(p->checkAsUser);
            added = true;
        }
    }
#else
    foreach(lc, stmt->rtable)
    {
        RangeTblEntry *rte = lfirst_node(RangeTblEntry, lc);

        if (rte->rtekind == RTE_RELATION && OidIsValid(rte->checkAsUser) &&
            !vis_role_noted(rte->checkAsUser))
        {
            vis_role_note(rte->checkAsUser);
            added = true;
        }
    }
#endif
    return added;
}

/* The quals a SELECT by the current user gets on rel, and whether any
 * holds a sub-select.  False when no row security applies. */
static bool
vis_security_quals(Relation rel, List **quals, bool *sublinks)
{
    ParseState *pstate = make_parsestate(NULL);
    ParseNamespaceItem *nsitem;
    Query      *root = makeNode(Query);
    List       *wco = NIL;
    bool        has = false;

    nsitem = addRangeTableEntryForRelation(pstate, rel, AccessShareLock,
                                           NULL, false, false);
#if PG_VERSION_NUM >= 160000
    nsitem->p_perminfo->requiredPerms = ACL_SELECT;
    root->rteperminfos = pstate->p_rteperminfos;
#else
    nsitem->p_rte->requiredPerms = ACL_SELECT;
#endif
    root->commandType = CMD_SELECT;
    root->rtable = pstate->p_rtable;
    *quals = NIL;
    *sublinks = false;
    get_row_security_policies(root, nsitem->p_rte, 1, quals, &wco, &has, sublinks);
    free_parsestate(pstate);
    return *quals != NIL;       /* an owner or a bypassing role gets none */
}

/* One of the generator's rules, parsed as CREATE POLICY parses a USING
 * clause on rel. */
static Node *
vis_parse_rule(Relation rel, const char *text)
{
    char       *sql = psprintf("SELECT %s", text);
    List       *raw = raw_parser(sql, RAW_PARSE_DEFAULT);
    SelectStmt *sel = (SelectStmt *) linitial_node(RawStmt, raw)->stmt;
    ResTarget  *rt = linitial_node(ResTarget, sel->targetList);
    ParseState *pstate = make_parsestate(NULL);
    ParseNamespaceItem *nsitem;
    Node       *qual;

    nsitem = addRangeTableEntryForRelation(pstate, rel, AccessShareLock,
                                           NULL, false, false);
    addNSItemToQuery(pstate, nsitem, false, true, true);
    qual = transformWhereClause(pstate, rt->val, EXPR_KIND_POLICY, "POLICY");
    assign_expr_collations(pstate, qual);
    free_parsestate(pstate);
    return qual;
}

/* True whatever the row: the constant, or an OR with it for an arm, which
 * is how two policies that each admit every row combine, and what the
 * planner folds to the constant. */
static bool
vis_const_true(Node *n)
{
    check_stack_depth();

    if (n != NULL && is_orclause(n))
    {
        ListCell   *lc;

        foreach(lc, ((BoolExpr *) n)->args)
            if (vis_const_true(lfirst(lc)))
                return true;
        return false;
    }
    return n != NULL && IsA(n, Const) &&
        ((Const *) n)->consttype == BOOLOID &&
        !((Const *) n)->constisnull &&
        DatumGetBool(((Const *) n)->constvalue);
}

/* A table with children hands a scan more than its own rows. */
static bool
vis_plain_table(Relation rel)
{
    return rel->rd_rel->relkind == RELKIND_RELATION &&
        !rel->rd_rel->relhassubclass;
}

typedef struct VisRowRef
{
    int         depth;          /* sub-selects entered */
    bool        column;         /* one column of the row may be read ... */
    AttrNumber  att;            /* ... this one */
} VisRowRef;

/* True at the first reference to the policy's own row, other than a read
 * of the one admitted column outside every sub-select. */
static bool
vis_row_ref_walker(Node *node, void *arg)
{
    VisRowRef  *r = arg;

    check_stack_depth();

    if (node == NULL)
        return false;
    if (IsA(node, Var))
    {
        Var    *v = (Var *) node;

        if ((int) v->varlevelsup < r->depth)
            return false;       /* a row of the sub-select's own */
        return (int) v->varlevelsup > r->depth || r->depth > 0 ||
            !r->column || v->varno != 1 || v->varattno != r->att;
    }
    if (IsA(node, Aggref) && (int) ((Aggref *) node)->agglevelsup >= r->depth &&
        r->depth > 0)
        return true;
    if (IsA(node, Query))
    {
        bool    found;

        r->depth++;
        found = query_tree_walker((Query *) node, vis_row_ref_walker, arg, 0);
        r->depth--;
        return found;
    }
    return expression_tree_walker(node, vis_row_ref_walker, arg);
}

/* Does a topology qual read the edge's type and no other part of the row? */
static bool
vis_type_rule_shape(Node *qual, AttrNumber type_att)
{
    VisRowRef   r = {0, true, type_att};

    return type_att > 0 && !vis_row_ref_walker(qual, &r);
}

/*
 * Does a payload qual ask for the payload's own edge?  EXISTS over the
 * topology alone, joined on the edge id, with nothing more than quals the
 * topology carries itself: the topology's rules apply inside it as they do
 * outside, so the payload shows exactly when its edge does.  join is the
 * join condition as the generator's rule parses it.
 */
static bool
vis_payload_follows(Node *qual, Oid topo_id, Node *join, List *topo_quals)
{
    SubLink    *s = (SubLink *) qual;
    Query      *sub;
    RangeTblEntry *rte;
    TargetEntry *tle;
    ListCell   *lc;
    int         joins = 0;

    if (!IsA(qual, SubLink) || s->subLinkType != EXISTS_SUBLINK ||
        s->subselect == NULL || !IsA(s->subselect, Query))
        return false;
    sub = (Query *) s->subselect;
    if (sub->commandType != CMD_SELECT || list_length(sub->rtable) != 1 ||
        sub->cteList != NIL || sub->rowMarks != NIL || sub->hasAggs ||
        sub->hasWindowFuncs || sub->hasTargetSRFs || sub->groupClause != NIL ||
        sub->groupingSets != NIL || sub->havingQual != NULL ||
        sub->distinctClause != NIL || sub->sortClause != NIL ||
        sub->limitCount != NULL || sub->limitOffset != NULL ||
        sub->setOperations != NULL || sub->jointree == NULL ||
        list_length(sub->jointree->fromlist) != 1 ||
        !IsA(linitial(sub->jointree->fromlist), RangeTblRef) ||
        list_length(sub->targetList) != 1)
        return false;
    rte = linitial_node(RangeTblEntry, sub->rtable);
    if (rte->rtekind != RTE_RELATION || rte->relid != topo_id ||
        rte->tablesample != NULL || rte->securityQuals != NIL)
        return false;
    tle = linitial_node(TargetEntry, sub->targetList);
    if (!IsA(tle->expr, Const))
        return false;
    foreach(lc, make_ands_implicit((Expr *) sub->jointree->quals))
    {
        Node   *c = lfirst(lc);

        if (equal(c, join))
            joins++;
        else if (!list_member(topo_quals, c))
            return false;
    }
    return joins > 0;
}

/*
 * Are the policies a SELECT by this user gets on the edge tables the
 * generator's, and which?  The answer holds until a policy, one of the
 * tables or a role membership changes.
 */
static const VisEdgeVerdict *
vis_edge_verdict(void)
{
    Oid         user = GetUserId();
    Oid         topo_id = pdb_relid("pdb_edges_topology");
    Oid         pay_id = pdb_relid("pdb_edge_payload");
    Relation    topo;
    Relation    pay;
    List       *quals;
    List       *topo_quals = NIL;
    ListCell   *lc;
    bool        sublinks;
    int         nest;
    int         i = 0;
    uint64      gen;
    VisEdgeVerdict v;

    if (vis_callbacks)
        (void) vis_gen();
    if (vis_edges.valid && vis_edges.user == user)
        return &vis_edges;
    if (!vis_callbacks)
    {
        CacheRegisterRelcacheCallback(vis_reset_rel, (Datum) 0);
        CacheRegisterSyscacheCallback(AUTHMEMROLEMEM, vis_roles_changed, (Datum) 0);
        CacheRegisterSyscacheCallback(AUTHOID, vis_roles_changed, (Datum) 0);
        /* the database's owner is pg_database_owner's member (vis_role_print) */
        CacheRegisterSyscacheCallback(DATABASEOID, vis_roles_changed, (Datum) 0);
        CacheRegisterSyscacheCallback(PROCOID, vis_reset_sys, (Datum) 0);
        /* a type's or a schema's change can change a kept sub-select
         * plan's meaning (vis_plan_cache) */
        CacheRegisterSyscacheCallback(TYPEOID, vis_reset_sys, (Datum) 0);
        CacheRegisterSyscacheCallback(NAMESPACEOID, vis_reset_sys, (Datum) 0);
        vis_callbacks = true;
    }
    vis_role_note(user);
    gen = vis_gen();
    memset(&v, 0, sizeof(v));
    v.user = user;
    v.gen = gen;
    if (!OidIsValid(topo_id) || !OidIsValid(pay_id))
        return NULL;

    topo = table_open(topo_id, AccessShareLock);
    pay = table_open(pay_id, AccessShareLock);
    v.ok = vis_plain_table(topo) && vis_plain_table(pay);

    /* the rules name the extension's relations and functions bare, as the
     * generator's statements do */
    nest = NewGUCNestLevel();
    (void) set_config_option("search_path",
                             psprintf("%s, pg_catalog, pg_temp",
                                      quote_identifier(get_namespace_name(RelationGetNamespace(topo)))),
                             PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE,
                             true, 0, false);

    if (v.ok && vis_security_quals(topo, &quals, &sublinks))
    {
        Node   *ends = vis_parse_rule(topo, vis_rule_endpoints);
        Node   *types = vis_parse_rule(topo, vis_rule_types);
        Node   *deny = vis_parse_rule(topo, vis_rule_types_deny);
        AttrNumber type_att = get_attnum(topo_id, "edge_type_id");

        v.any = true;
        foreach(lc, quals)
        {
            Node   *q = lfirst(lc);
            int     at = i++;

            if (vis_const_true(q))
                continue;
            topo_quals = lappend(topo_quals, q);
            if (equal(q, ends))
                v.endpoints = true;
            else if (equal(q, types))
                v.types = true;
            else if (equal(q, deny))
                v.types = v.types_deny = true;
            else if (at < 64 && vis_type_rule_shape(q, type_att))
                v.type_rules |= UINT64CONST(1) << at;
            else
                v.ok = false;
        }
    }
    if (v.ok && vis_security_quals(pay, &quals, &sublinks))
    {
        Node   *follows = vis_parse_rule(pay, vis_rule_payload);
        Node   *join = ((Query *) ((SubLink *) follows)->subselect)->jointree->quals;

        foreach(lc, quals)
        {
            Node   *q = lfirst(lc);

            if (!vis_const_true(q) && !equal(q, follows) &&
                !vis_payload_follows(q, topo_id, join, topo_quals))
                v.ok = false;
        }
    }
    AtEOXact_GUC(false, nest);
    table_close(pay, AccessShareLock);
    table_close(topo, AccessShareLock);

    /* Kept only when no invalidation arrived while it was worked out:
     * one that did has already cleared the flag, and this answer may
     * predate it.  The answer itself is of the tables as locked. */
    v.valid = (gen == vis_gen());
    vis_edges = v;
    return &vis_edges;
}

/* ---- the node quals ---- */

/* The columns of pdb_nodes the quals may read: the ones the row reader
 * fills as a scan does.  Of the topology, a type rule reads the type. */
static const char *const vis_node_cols[] = {"node_id", "node_type", "node_labels",
                                            "properties", "graph_id",
                                            "created_at", "updated_at"};
static const char *const vis_type_cols[] = {"edge_type_id"};

static bool
vis_column_ok(Relation rel, AttrNumber att, const char *const *cols, int ncols)
{
    const char *name;
    int         i;

    if (att <= 0 || att > RelationGetNumberOfAttributes(rel))
        return false;           /* a system column, or the whole row */
    name = NameStr(TupleDescAttr(RelationGetDescr(rel), att - 1)->attname);
    for (i = 0; i < ncols; i++)
        if (strcmp(name, cols[i]) == 0)
            return true;
    return false;
}

/* May the current user run the function?  The SQL form's executor checks
 * EXECUTE on every function it initializes, so a function the user may not
 * run declines here and the SQL form raises the privilege error. */
static bool
vis_may_execute(Oid fn)
{
#if PG_VERSION_NUM >= 160000
    return object_aclcheck(ProcedureRelationId, fn, GetUserId(), ACL_EXECUTE) == ACLCHECK_OK;
#else
    return pg_proc_aclcheck(fn, GetUserId(), ACL_EXECUTE) == ACLCHECK_OK;
#endif
}

/* A function the quals may call: one of the system's own, or one of the
 * two scope functions the generated rules call (scope_names and
 * scope_unset, InvalidOid where none is admitted), not volatile, and one
 * the user may run.  Anything a user wrote could run SQL in the middle of
 * a walk. */
static bool
vis_func_ok(Oid fn, Oid scope_names, Oid scope_unset)
{
    if (!OidIsValid(fn))
        return false;
    if (fn >= FirstNormalObjectId && fn != scope_names && fn != scope_unset)
        return false;
    return func_volatile(fn) != PROVOLATILE_VOLATILE && vis_may_execute(fn);
}

/*
 * The left operand of a set test the filter evaluates before it looks at
 * the set, unlike the SQL form, which evaluates it only against a member
 * (an EXISTS over an empty set, or an IN whose sub-select returns no row,
 * never evaluates it).  So it must be one that cannot raise: a column of
 * the node's that the quals may read, or one key of the properties by
 * -> or ->> with a constant text key, at the given sub-select level.
 */
static bool
vis_operand_cannot_raise(Node *n, Relation rel, const char *const *cols, int ncols,
                         int levelsup)
{
    check_stack_depth();

    while (n != NULL && IsA(n, RelabelType))
        n = (Node *) ((RelabelType *) n)->arg;
    if (n == NULL)
        return false;
    if (IsA(n, Var))
    {
        Var    *v = (Var *) n;

        return v->varno == 1 && (int) v->varlevelsup == levelsup &&
            vis_column_ok(rel, v->varattno, cols, ncols);
    }
    if (IsA(n, OpExpr))
    {
        OpExpr *op = (OpExpr *) n;
        Const  *key;

        if ((op->opno != VIS_JSONB_FIELD_OP && op->opno != VIS_JSONB_FIELD_TEXT_OP) ||
            list_length(op->args) != 2)
            return false;
        key = (Const *) lsecond(op->args);
        if (key == NULL || !IsA(key, Const) || key->consttype != TEXTOID || key->constisnull)
            return false;
        return vis_operand_cannot_raise(linitial(op->args), rel, cols, ncols, levelsup) &&
            exprType(linitial(op->args)) == JSONBOID;
    }
    return false;
}

/*
 * x op ANY (SELECT c ...) -- an IN, or NOT IN under a NOT -- as the filter
 * can evaluate it: the test one strict, built-in boolean operator whose
 * right operand is the sub-select's one column (its PARAM_SUBLINK 1) and
 * whose left operand cannot raise (vis_operand_cannot_raise).  The left
 * operand, or NULL for any other shape: a row comparison, a coerced
 * column, a user's operator.
 */
static Node *
vis_any_operand(SubLink *s, Relation rel, const char *const *cols, int ncols)
{
    OpExpr     *op = (OpExpr *) s->testexpr;
    Param      *pm;

    if (s->subLinkType != ANY_SUBLINK || op == NULL || !IsA(op, OpExpr) ||
        list_length(op->args) != 2 || op->opretset || op->opresulttype != BOOLOID)
        return NULL;
    pm = (Param *) lsecond(op->args);
    if (pm == NULL || !IsA(pm, Param) || pm->paramkind != PARAM_SUBLINK || pm->paramid != 1)
        return NULL;
    set_opfuncid(op);
    if (!OidIsValid(op->opfuncid) || op->opfuncid >= FirstNormalObjectId ||
        !func_strict(op->opfuncid))
        return NULL;
    if (!vis_operand_cannot_raise(linitial(op->args), rel, cols, ncols, 0))
        return NULL;
    return (Node *) linitial(op->args);
}

/*
 * One of the scope functions the generated rules call, found by name and
 * argument types in the extension's schema, and admitted only when it is
 * the extension's own C function.  A role allowed to create functions in
 * that schema could otherwise stand a function of its own in for one the
 * schema lacks, and the walk would run it.  InvalidOid when there is none.
 */
static Oid
vis_scope_fn_oid(const char *name, int nargs, Oid *argtypes)
{
    oidvector  *v = buildoidvector(argtypes, nargs);
    Oid         nsp = get_rel_namespace(pdb_relid("pdb_nodes"));
    Oid         ext = get_extension_oid("plexaridb", true);
    Oid         fn;
    HeapTuple   tup;
    bool        ok;

    fn = GetSysCacheOid3(PROCNAMEARGSNSP, Anum_pg_proc_oid,
                         CStringGetDatum(name), PointerGetDatum(v),
                         ObjectIdGetDatum(nsp));
    if (!OidIsValid(fn) || !OidIsValid(ext))
        return InvalidOid;
    tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(fn));
    if (!HeapTupleIsValid(tup))
        return InvalidOid;
    ok = ((Form_pg_proc) GETSTRUCT(tup))->prolang == ClanguageId;
    ReleaseSysCache(tup);
    if (!ok || getExtensionOfObject(ProcedureRelationId, fn) != ext)
        return InvalidOid;
    return fn;
}

/* pdb_scope_names(text, text): a name list setting's entries */
static Oid
vis_scope_names_oid(void)
{
    Oid         args[2] = {TEXTOID, TEXTOID};

    return vis_scope_fn_oid("pdb_scope_names", 2, args);
}

/* pdb_scope_unset(text): whether a setting's value leaves it unset */
static Oid
vis_scope_unset_oid(void)
{
    Oid         args[1] = {TEXTOID};

    return vis_scope_fn_oid("pdb_scope_unset", 1, args);
}

typedef struct VisWalk
{
    Relation    rel;
    const char *const *cols;    /* the columns of rel the quals may read */
    int         ncols;
    Oid         scope_names;
    Oid         scope_unset;
    bool        values_pending; /* a sub-select that yields one value has
                                 * yet to be replaced by it */
    int         nparts;         /* Params 1..nparts stand for column-free parts */
    bool        inline_pending; /* a user's function PostgreSQL would inline
                                 * is let through, to be inlined ... */
    bool        saw_user_fn;    /* ... and one was */
} VisWalk;

/*
 * A user's function the quals may hold until it is inlined, as PostgreSQL's
 * planner inlines one into the SQL form's quals: LANGUAGE sql, STABLE, not
 * SECURITY DEFINER, no SET clause, a plain function returning one value,
 * and one the user may run.  STABLE and not IMMUTABLE: constant folding
 * runs an IMMUTABLE function over constant arguments, which would run the
 * user's code while the filter is built, whatever its language.  Whether
 * the body inlines is the planner's to say; a call it leaves in place is
 * declined by the walk after it.
 */
static bool
vis_inlinable(Oid fn)
{
    HeapTuple   tup;
    Form_pg_proc p;
    bool        ok;

    tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(fn));
    if (!HeapTupleIsValid(tup))
        return false;
    p = (Form_pg_proc) GETSTRUCT(tup);
    ok = p->prolang == SQLlanguageId && p->provolatile == PROVOLATILE_STABLE &&
        !p->prosecdef && !p->proretset && p->prokind == PROKIND_FUNCTION &&
        heap_attisnull(tup, Anum_pg_proc_proconfig, NULL);
    ReleaseSysCache(tup);
    return ok && vis_may_execute(fn);
}

/* True at the first node the filter cannot evaluate on a store row. */
static bool
vis_unsafe_walker(Node *node, void *arg)
{
    VisWalk    *w = arg;

    check_stack_depth();

    if (node == NULL)
        return false;
    switch (nodeTag(node))
    {
        case T_Var:
            {
                Var    *v = (Var *) node;

                if (v->varno != 1 || v->varlevelsup != 0 ||
                    !vis_column_ok(w->rel, v->varattno, w->cols, w->ncols))
                    return true;
                return false;
            }
        case T_SubLink:
            {
                SubLink *s = (SubLink *) node;

                /* its inside is judged when it is run, not here; an
                 * IN's left operand is judged by the walk of what
                 * replaces it */
                if (!w->values_pending)
                    return true;
                if (s->subLinkType == ANY_SUBLINK)
                    return vis_any_operand(s, w->rel, w->cols, w->ncols) == NULL;
                return s->testexpr != NULL ||
                    (s->subLinkType != EXPR_SUBLINK &&
                     s->subLinkType != ARRAY_SUBLINK);
            }
        case T_Param:
            {
                Param  *pm = (Param *) node;

                /* only the ones the fold put in place of a part */
                return w->values_pending || pm->paramkind != PARAM_EXTERN ||
                    pm->paramid < 1 || pm->paramid > w->nparts;
            }
        case T_Const:
        case T_SQLValueFunction:
        case T_List:
        case T_BoolExpr:
        case T_NullTest:
        case T_BooleanTest:
        case T_CaseExpr:
        case T_CaseWhen:
        case T_CaseTestExpr:
        case T_CoalesceExpr:
        case T_RelabelType:
        case T_CollateExpr:
        case T_ArrayExpr:
            break;
        case T_FuncExpr:
            {
                FuncExpr   *f = (FuncExpr *) node;

                if (f->funcretset)
                    return true;
                if (!vis_func_ok(f->funcid, w->scope_names, w->scope_unset))
                {
                    if (!w->inline_pending || f->funcid < FirstNormalObjectId ||
                        !vis_inlinable(f->funcid))
                        return true;
                    w->saw_user_fn = true;
                }
                break;
            }
        case T_OpExpr:
        case T_DistinctExpr:
        case T_NullIfExpr:
            set_opfuncid((OpExpr *) node);
            if (((OpExpr *) node)->opretset ||
                !vis_func_ok(((OpExpr *) node)->opfuncid, w->scope_names, w->scope_unset))
                return true;
            break;
        case T_ScalarArrayOpExpr:
            set_sa_opfuncid((ScalarArrayOpExpr *) node);
            if (!vis_func_ok(((ScalarArrayOpExpr *) node)->opfuncid, w->scope_names, w->scope_unset))
                return true;
            break;
        case T_CoerceViaIO:
            {
                CoerceViaIO *c = (CoerceViaIO *) node;

                if (c->resulttype >= FirstNormalObjectId ||
                    exprType((Node *) c->arg) >= FirstNormalObjectId)
                    return true;    /* a user type's input or output function */
                break;
            }
        default:
            return true;
    }
    return expression_tree_walker(node, vis_unsafe_walker, arg);
}

typedef struct VisFold
{
    List       *parts;          /* the parts, Param id - 1 */
} VisFold;

/*
 * Puts a Param in place of each part of the quals that reads no column (a
 * setting read, the scope names parsed from it, the user's name): such a
 * part is the same for every row of one read-only statement by one user,
 * so it is evaluated once, at the first row that reaches it, and kept
 * (vis_part_fetch).  Called on quals the walker passed, so a part holds
 * only what may run.
 *
 * Nothing is evaluated here, when the filter is built.  PostgreSQL
 * evaluates a part only at a row that reaches it: a CASE's later tests and
 * its results, the operands of AND and OR and COALESCE's arguments after
 * the first are lazy, and so is a clause of the quals' top-level AND --
 * the planner gives each policy its own security level, runs a column-free
 * clause there as a row filter, not a one-time filter, and may run
 * another level's leakproof clause (an index condition) first.  A part
 * evaluated at build time could raise where the SQL form returns rows.
 * Nothing inside a CASE with a test value is replaced: its WHEN clauses
 * stand for that value.
 */
static Node *
vis_fold_mutator(Node *node, void *arg)
{
    VisFold    *f = arg;

    check_stack_depth();

    if (node == NULL)
        return NULL;
    if (IsA(node, Const) || IsA(node, CaseTestExpr) || IsA(node, CaseWhen))
        return (Node *) copyObjectImpl(node);
    if (!IsA(node, List) && !contain_var_clause(node))
    {
        Oid     typ = exprType(node);

        if (OidIsValid(typ) && typ != RECORDOID)
        {
            Param  *p = makeNode(Param);

            p->paramkind = PARAM_EXTERN;
            f->parts = lappend(f->parts, copyObjectImpl(node));
            p->paramid = list_length(f->parts);
            p->paramtype = typ;
            p->paramtypmod = exprTypmod(node);
            p->paramcollid = exprCollation(node);
            p->location = -1;
            return (Node *) p;
        }
    }
    if (IsA(node, CaseExpr) && ((CaseExpr *) node)->arg != NULL)
        return (Node *) copyObjectImpl(node);
    return expression_tree_mutator(node, vis_fold_mutator, arg);
}

/* The value of a part, evaluated the first time a row asks for it. */
static ParamExternData *
vis_part_fetch(ParamListInfo params, int paramid, bool speculative,
               ParamExternData *workspace)
{
    GsVisibility *vis = params->paramFetchArg;
    VisPart    *p = &vis->parts[paramid - 1];

    if (!p->done)
    {
        bool        isnull;
        Datum       v;
        MemoryContext old;

        if (speculative)
        {
            workspace->ptype = InvalidOid;
            return workspace;
        }
        v = ExecEvalExprSwitchContext(p->state, vis->econtext, &isnull);
        old = MemoryContextSwitchTo(vis->mcxt);
        p->value = isnull ? (Datum) 0 : datumCopy(v, p->typbyval, p->typlen);
        MemoryContextSwitchTo(old);
        p->isnull = isnull;
        p->done = true;
    }
    workspace->value = p->value;
    workspace->isnull = p->isnull;
    workspace->pflags = PARAM_FLAG_CONST;
    workspace->ptype = p->type;
    return workspace;
}

/*
 * The quals with each user's function the walk let through inlined, as
 * PostgreSQL's planner inlines it into the SQL form's quals in the same
 * statement: eval_const_expressions, which also folds what the SQL form's
 * planner folds (built-in immutable functions over constants).  It runs in
 * a subtransaction: one that raises is NIL here, and the statement goes
 * to the SQL form, which raises where PostgreSQL does.  A cancel, a
 * serialization failure or deadlock, a lock timeout and out of memory
 * still raise (pdb_error_never_declined).
 */
static List *
vis_inline_quals(List *quals)
{
    MemoryContext mcxt = CurrentMemoryContext;
    ResourceOwner owner = CurrentResourceOwner;
    List       *volatile out = NIL;

    if (IsInParallelMode())
        return NIL;             /* no subtransaction there */
    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(mcxt);
    PG_TRY();
    {
        out = (List *) eval_const_expressions(NULL, (Node *) quals);
        ReleaseCurrentSubTransaction();
    }
    PG_CATCH();
    {
        ErrorData  *e;

        MemoryContextSwitchTo(mcxt);
        e = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(mcxt);
        CurrentResourceOwner = owner;
        if (pdb_error_never_declined(e->sqlerrcode))
            ReThrowError(e);
        FreeErrorData(e);
        out = NIL;
    }
    PG_END_TRY();
    MemoryContextSwitchTo(mcxt);
    CurrentResourceOwner = owner;
    return out;
}

/* ---- sub-selects that read nothing of the row ---- */

/* One of the system's own, by its id. */
static inline bool
vis_builtin(Oid id)
{
    return OidIsValid(id) && id < FirstNormalObjectId;
}

static bool vis_sub_unsafe_walker(Node *node, void *arg);

static bool
vis_sort_ops_unsafe(List *clauses)
{
    ListCell   *lc;

    foreach(lc, clauses)
    {
        SortGroupClause *c = lfirst_node(SortGroupClause, lc);

        if ((OidIsValid(c->eqop) && !vis_builtin(c->eqop)) ||
            (OidIsValid(c->sortop) && !vis_builtin(c->sortop)))
            return true;
    }
    return false;
}

/* One query of a rewritten sub-select: a plain SELECT, then its parts. */
static bool
vis_sub_query_unsafe(Query *q, int *depth)
{
    bool        unsafe;

    if (q->commandType != CMD_SELECT || q->utilityStmt != NULL ||
        q->cteList != NIL || q->hasModifyingCTE || q->hasRecursive ||
        q->rowMarks != NIL || q->hasForUpdate || q->hasTargetSRFs ||
        q->hasWindowFuncs || q->windowClause != NIL ||
        q->groupingSets != NIL || q->setOperations != NULL ||
        vis_sort_ops_unsafe(q->groupClause) ||
        vis_sort_ops_unsafe(q->sortClause) ||
        vis_sort_ops_unsafe(q->distinctClause))
        return true;
    (*depth)++;
    unsafe = query_tree_walker(q, vis_sub_unsafe_walker, depth,
                               QTW_EXAMINE_RTES_BEFORE);
    (*depth)--;
    return unsafe;
}

/*
 * True at the first part of a rewritten sub-select that is not on the list:
 * tables, views and joins of them, read with the system's own functions,
 * operators and aggregates that are not volatile, over the system's own
 * types.  The views are expanded and row security is applied by the time
 * this runs, so what it reads is what would execute.  arg counts the
 * queries entered; the statement wrapped around the sub-select is the
 * first and holds no row, so a reference that reaches it reaches the
 * policy's row.
 */
static bool
vis_sub_unsafe_walker(Node *node, void *arg)
{
    int        *depth = arg;

    check_stack_depth();

    if (node == NULL)
        return false;
    switch (nodeTag(node))
    {
        case T_Query:
            return vis_sub_query_unsafe((Query *) node, depth);
        case T_RangeTblEntry:
            {
                RangeTblEntry *rte = (RangeTblEntry *) node;

                switch (rte->rtekind)
                {
                    case RTE_RELATION:
                        if (rte->tablesample != NULL)
                            return true;
                        if (rte->relkind == RELKIND_RELATION)
                        {
                            /* a child could be a foreign table */
                            if (rte->inh && has_subclass(rte->relid))
                                return true;
                        }
                        else if (rte->relkind != RELKIND_VIEW &&
                                 rte->relkind != RELKIND_MATVIEW)
                            return true;
                        break;
                    case RTE_SUBQUERY:
                    case RTE_JOIN:
                    case RTE_VALUES:
#if PG_VERSION_NUM >= 180000
                    case RTE_GROUP:
#endif
                        break;
                    default:
                        return true;
                }
                return false;   /* the walk goes on into it */
            }
        case T_Var:
            return (int) ((Var *) node)->varlevelsup >= *depth - 1 ||
                !vis_builtin(((Var *) node)->vartype);
        case T_Const:
            return !vis_builtin(((Const *) node)->consttype);
        case T_Param:
            /* the left side of an IN, as its sub-select sees it */
            return ((Param *) node)->paramkind != PARAM_SUBLINK;
        case T_List:
        case T_TargetEntry:
        case T_FromExpr:
        case T_JoinExpr:
        case T_RangeTblRef:
        case T_SubLink:
        case T_SQLValueFunction:
        case T_BoolExpr:
        case T_NullTest:
        case T_BooleanTest:
        case T_CaseExpr:
        case T_CaseWhen:
        case T_CaseTestExpr:
        case T_CoalesceExpr:
        case T_MinMaxExpr:
        case T_RelabelType:
        case T_CollateExpr:
        case T_ArrayExpr:
            break;
        case T_FuncExpr:
            if (((FuncExpr *) node)->funcretset ||
                !vis_func_ok(((FuncExpr *) node)->funcid, InvalidOid, InvalidOid))
                return true;
            break;
        case T_OpExpr:
        case T_DistinctExpr:
        case T_NullIfExpr:
            set_opfuncid((OpExpr *) node);
            if (((OpExpr *) node)->opretset ||
                !vis_func_ok(((OpExpr *) node)->opfuncid, InvalidOid, InvalidOid))
                return true;
            break;
        case T_ScalarArrayOpExpr:
            set_sa_opfuncid((ScalarArrayOpExpr *) node);
            if (!vis_func_ok(((ScalarArrayOpExpr *) node)->opfuncid, InvalidOid, InvalidOid))
                return true;
            break;
        case T_CoerceViaIO:
            if (!vis_builtin(((CoerceViaIO *) node)->resulttype) ||
                !vis_builtin(exprType((Node *) ((CoerceViaIO *) node)->arg)))
                return true;
            break;
        case T_Aggref:
            /* an ordered or distinct one carries sort clauses, which are
             * not on the list */
            if (!vis_func_ok(((Aggref *) node)->aggfnoid, InvalidOid, InvalidOid) ||
                (int) ((Aggref *) node)->agglevelsup >= *depth - 1)
                return true;
            break;
        default:
            return true;
    }
    return expression_tree_walker(node, vis_sub_unsafe_walker, arg);
}

/*
 * Receives a sub-select's rows: the first row's one value, or for a set
 * every row's, until their size passes a cap.  A set is read this way, not
 * by ARRAY() inside the executor, so that a large one stops at the cap
 * instead of being built whole first.
 */
typedef struct VisDest
{
    DestReceiver pub;
    MemoryContext mcxt;
    int64       rows;
    bool        collect;        /* keep every row's value ... */
    Size        bytes;          /* ... the size kept so far ... */
    Size        cap;            /* ... and the most that may be kept */
    bool        over;           /* the cap was passed: the read stopped */
    Datum       value;
    bool        isnull;
    Datum      *elems;
    bool       *nulls;
    int64       nalloc;
    int16       typlen;
    bool        typbyval;
} VisDest;

static bool
vis_dest_receive(TupleTableSlot *slot, DestReceiver *self)
{
    VisDest    *d = (VisDest *) self;
    MemoryContext old;
    bool        isnull;
    Datum       v;

    if (!d->collect)
    {
        if (d->rows++ == 0)
        {
            v = slot_getattr(slot, 1, &d->isnull);
            if (!d->isnull)
            {
                old = MemoryContextSwitchTo(d->mcxt);
                d->value = datumCopy(v, d->typbyval, d->typlen);
                MemoryContextSwitchTo(old);
            }
        }
        /* a second row is the SQL form's error: no need to read on */
        return d->rows < 2;
    }

    v = slot_getattr(slot, 1, &isnull);
    d->bytes += sizeof(Datum) + sizeof(bool) +
        (isnull ? 0 : datumGetSize(v, d->typbyval, d->typlen));
    if (d->bytes > d->cap)
    {
        d->over = true;
        return false;           /* stops the executor */
    }
    old = MemoryContextSwitchTo(d->mcxt);
    if (d->rows == d->nalloc)
    {
        d->nalloc = d->nalloc == 0 ? 16 : d->nalloc * 2;
        d->elems = d->elems == NULL ? palloc(sizeof(Datum) * d->nalloc)
            : repalloc(d->elems, sizeof(Datum) * d->nalloc);
        d->nulls = d->nulls == NULL ? palloc(sizeof(bool) * d->nalloc)
            : repalloc(d->nulls, sizeof(bool) * d->nalloc);
    }
    d->elems[d->rows] = isnull ? (Datum) 0 : datumCopy(v, d->typbyval, d->typlen);
    d->nulls[d->rows] = isnull;
    d->rows++;
    MemoryContextSwitchTo(old);
    return true;
}

static void
vis_dest_startup(DestReceiver *self, int operation, TupleDesc typeinfo)
{
}

static void
vis_dest_shutdown(DestReceiver *self)
{
}

typedef struct VisValues
{
    List       *links;          /* sub-selects run so far ... */
    List       *values;         /* ... and what replaced each */
    bool        failed;
    VisWalk    *walk;           /* the walk of the quals being made ready */
} VisValues;

/* The most a set may hold, in bytes: work_mem, and never so much that its
 * arrays outgrow one allocation. */
static Size
vis_set_cap(void)
{
    return Min((Size) work_mem * 1024, MaxAllocSize / 4);
}

/*
 * The plans of the sub-selects the filter runs, kept across statements in
 * this backend: planning one costs several times running it, and a grant
 * policy runs the same few in every statement.  Only the plan is kept,
 * never a value: every statement runs it again under its own snapshot, as
 * the current user, through the executor's own privilege checks, so a grant
 * or a revoke, or a membership row, takes effect exactly as in the SQL form.
 *
 * A plan is what the rewriter and planner made of one sub-select for one
 * user with row_security as it was, so those are its key (the rewriter
 * applies row security for the user inside it).  It is dropped at any
 * change a relation, function, type or schema invalidation reports, and at
 * a role or membership change that alters what row security reads of a
 * user the caches hold (vis_gen): the count vis_edges_gen moves with each,
 * and a plan is used only while the count is the one it was planned at,
 * read before the rewrite.  Before a
 * kept plan runs, every relation it names is locked (taking a lock accepts
 * the pending invalidations), and the count is read again after.  A plan
 * marked transient (it relies on an index not yet usable by every
 * transaction) is never kept.  At most VIS_PLANS are kept, the least
 * recently used dropped first, each in its own context.
 */
#define VIS_PLANS 32

typedef struct VisPlan
{
    MemoryContext mcxt;         /* NULL: an empty slot */
    Query      *inner;          /* the sub-select as the quals hold it */
    Oid         user;
    bool        row_security;
    uint64      gen;            /* vis_edges_gen when planned */
    uint64      used;
    PlannedStmt *stmt;
} VisPlan;

static VisPlan vis_plans[VIS_PLANS];
static uint64 vis_plan_clock = 0;
static int64 vis_plan_hits = 0;

static void
vis_plan_drop(VisPlan *e)
{
    if (e->mcxt != NULL)
        MemoryContextDelete(e->mcxt);
    memset(e, 0, sizeof(*e));
}

/* A kept plan of inner for this user, still valid once its relations are
 * locked, or NULL. */
static PlannedStmt *
vis_plan_find(Query *inner)
{
    Oid         user = GetUserId();
    int         i;

    for (i = 0; i < VIS_PLANS; i++)
    {
        VisPlan    *e = &vis_plans[i];
        ListCell   *lc;

        if (e->mcxt == NULL || e->user != user || e->row_security != row_security ||
            !equal(e->inner, inner))
            continue;
        if (e->gen != vis_gen())
        {
            vis_plan_drop(e);
            return NULL;
        }
        foreach(lc, e->stmt->rtable)
        {
            RangeTblEntry *rte = lfirst_node(RangeTblEntry, lc);

            if (rte->rtekind == RTE_RELATION)
                LockRelationOid(rte->relid, rte->rellockmode);
        }
        /* the locks accepted what was pending: judge the plan again */
        if (e->gen != vis_gen())
        {
            vis_plan_drop(e);
            return NULL;
        }
        e->used = ++vis_plan_clock;
        vis_plan_hits++;
        return e->stmt;
    }
    return NULL;
}

/* Keeps a plan of inner made at count gen, unless something moved it. */
static void
vis_plan_keep(Query *inner, PlannedStmt *stmt, uint64 gen)
{
    VisPlan    *e = &vis_plans[0];
    MemoryContext old;
    int         i;

    if (gen != vis_gen() || stmt->transientPlan)
        return;
    if (vis_plan_new_roles(stmt))
        return;
    for (i = 0; i < VIS_PLANS; i++)
    {
        if (vis_plans[i].mcxt == NULL)
        {
            e = &vis_plans[i];
            break;
        }
        if (vis_plans[i].used < e->used)
            e = &vis_plans[i];
    }
    vis_plan_drop(e);
    e->mcxt = AllocSetContextCreate(CacheMemoryContext, "store filter sub-select plan",
                                    ALLOCSET_SMALL_SIZES);
    old = MemoryContextSwitchTo(e->mcxt);
    e->inner = copyObjectImpl(inner);
    e->stmt = copyObjectImpl(stmt);
    MemoryContextSwitchTo(old);
    e->user = GetUserId();
    e->row_security = row_security;
    e->gen = gen;
    e->used = ++vis_plan_clock;
}

int64
cypher_visibility_plan_hit_count(void)
{
    return vis_plan_hits;
}

/*
 * Runs a sub-select that reads nothing of the policy's row, as a statement
 * of its own, into dest: its first row's value, or with collect every
 * row's up to vis_set_cap().  False when what would run is not one this
 * file runs, or a set's planned size is already past the cap.
 */
static bool
vis_sublink_run(Query *inner, Oid typ, bool collect, VisDest *dest)
{
    Query      *q;
    List       *rewritten;
    PlannedStmt *stmt;
    QueryDesc  *qd;
    /* one level as if inside the policy's statement, which holds no row:
     * a reference past the sub-select's own level reaches the policy's
     * row (vis_sub_unsafe_walker) */
    int         depth = 1;

    uint64      gen;
    bool        fresh = false;

    vis_role_note(GetUserId());
    gen = vis_gen();

    stmt = vis_plan_find(inner);
    if (stmt == NULL)
    {
        q = copyObjectImpl(inner);
        q->querySource = QSRC_ORIGINAL;
        q->canSetTag = true;
        AcquireRewriteLocks(q, true, false);
        rewritten = QueryRewrite(q);
        if (list_length(rewritten) != 1 ||
            vis_sub_query_unsafe(linitial_node(Query, rewritten), &depth))
            return false;
        stmt = pg_plan_query(linitial_node(Query, rewritten), "", 0, NULL);
        fresh = true;
    }
    if (collect &&
        stmt->planTree->plan_rows * (stmt->planTree->plan_width + sizeof(Datum) + 1) >
        (double) vis_set_cap())
        return false;
    memset(dest, 0, sizeof(*dest));
    dest->pub.receiveSlot = vis_dest_receive;
    dest->pub.rStartup = vis_dest_startup;
    dest->pub.rShutdown = vis_dest_shutdown;
    dest->pub.rDestroy = vis_dest_shutdown;
    dest->pub.mydest = DestNone;
    dest->mcxt = CurrentMemoryContext;
    dest->collect = collect;
    dest->cap = vis_set_cap();
    get_typlenbyval(typ, &dest->typlen, &dest->typbyval);
    qd = CreateQueryDesc(stmt, "", GetActiveSnapshot(), InvalidSnapshot,
                         &dest->pub, NULL, NULL, 0);
    ExecutorStart(qd, 0);
#if PG_VERSION_NUM >= 180000
    ExecutorRun(qd, ForwardScanDirection, 0);
#else
    ExecutorRun(qd, ForwardScanDirection, 0, true);
#endif
    ExecutorFinish(qd);
    ExecutorEnd(qd);
    FreeQueryDesc(qd);
    /* kept only once it has run without raising */
    if (fresh)
        vis_plan_keep(inner, stmt, gen);
    return true;
}

/* The type of a query's first output column, or InvalidOid. */
static Oid
vis_first_column_type(Query *q)
{
    ListCell   *lc;

    foreach(lc, q->targetList)
        if (!lfirst_node(TargetEntry, lc)->resjunk)
            return exprType((Node *) lfirst_node(TargetEntry, lc)->expr);
    return InvalidOid;
}

/*
 * What replaces a sub-select that reads nothing of the policy's row, or
 * NULL when it is not one this file runs:
 *   - a scalar sub-select: its value, a constant;
 *   - ARRAY(SELECT ...): the array of its rows, a constant;
 *   - x op ANY (SELECT ...), the form of an IN: the same test over that
 *     array, a ScalarArrayOpExpr with the same operator and collation.
 *     Their three-valued logic is the same in every position: true when an
 *     element compares true, false over an empty set whatever x is, else
 *     null when x or an element is null.
 * It runs as the SQL form's would: rewritten (its views expanded, row
 * security applied inside it), planned and executed as the current user
 * under the statement's snapshot, with the executor's own privilege
 * checks.  The difference is when: here before any row is read, there at
 * the first row that needs it -- or never, for a part no row reaches
 * (vis_fold_mutator says which parts are lazy).  So an error from it must
 * not reach the caller: it runs in a subtransaction, and one that raises
 * is NULL here, leaving the read to the SQL form, which raises where
 * PostgreSQL reaches it -- a privilege refusal included.  A cancel, a
 * serialization failure or deadlock, a lock timeout and out of memory
 * still raise (pdb_error_never_declined).  A set past vis_set_cap() is
 * NULL too: the filter holds no unbounded set.
 */
static Node *
vis_sublink_value(SubLink *s, VisValues *vals)
{
    VisRowRef   r = {0, false, 0};
    VisWalk    *w = vals->walk;
    Oid         typ = exprType((Node *) s);
    Oid         elemtype = InvalidOid;
    Node       *lhs = NULL;
    VisDest     dest;
    ListCell   *lc,
               *lv;
    Node       *result;
    volatile bool ran = false;
    MemoryContext mcxt = CurrentMemoryContext;
    ResourceOwner owner = CurrentResourceOwner;

    if (s->subselect == NULL || !IsA(s->subselect, Query) || !ActiveSnapshotSet())
        return NULL;
    if (s->subLinkType == ANY_SUBLINK)
    {
        lhs = vis_any_operand(s, w->rel, w->cols, w->ncols);
        if (lhs == NULL)
            return NULL;
        elemtype = ((Param *) lsecond(((OpExpr *) s->testexpr)->args))->paramtype;
        if (elemtype != vis_first_column_type((Query *) s->subselect))
            return NULL;
        typ = get_array_type(elemtype);
    }
    else if (s->subLinkType == ARRAY_SUBLINK && s->testexpr == NULL)
    {
        /* an array of arrays: ARRAY() would build a many-dimensioned one */
        elemtype = vis_first_column_type((Query *) s->subselect);
        if (get_array_type(elemtype) != typ)
            return NULL;
    }
    else if (s->subLinkType != EXPR_SUBLINK || s->testexpr != NULL)
        return NULL;
    if (!vis_builtin(typ) || typ == RECORDOID ||
        (OidIsValid(elemtype) && (!vis_builtin(elemtype) || elemtype == RECORDOID)))
        return NULL;
    forboth(lc, vals->links, lv, vals->values)
        if (equal(lfirst(lc), s))
            return (Node *) copyObjectImpl(lfirst(lv));
    if (vis_row_ref_walker(s->subselect, &r))
        return NULL;            /* it reads the row: one value per row */
    if (IsInParallelMode())
        return NULL;            /* no subtransaction there */

    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(mcxt);
    PG_TRY();
    {
        ran = vis_sublink_run((Query *) s->subselect,
                              OidIsValid(elemtype) ? elemtype : typ,
                              OidIsValid(elemtype), &dest);
        ReleaseCurrentSubTransaction();
    }
    PG_CATCH();
    {
        ErrorData  *e;

        MemoryContextSwitchTo(mcxt);
        e = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(mcxt);
        CurrentResourceOwner = owner;
        if (pdb_error_never_declined(e->sqlerrcode))
            ReThrowError(e);
        FreeErrorData(e);
        ran = false;
    }
    PG_END_TRY();
    MemoryContextSwitchTo(mcxt);
    CurrentResourceOwner = owner;
    if (!ran)
        return NULL;

    if (OidIsValid(elemtype))
    {
        int16       elen;
        bool        ebyval;
        char        ealign;
        ArrayType  *arr;
        Oid         collid;

        if (dest.over)
            return NULL;
        get_typlenbyvalalign(elemtype, &elen, &ebyval, &ealign);
        if (dest.rows == 0)
            arr = construct_empty_array(elemtype);
        else
        {
            int         dims[1] = {(int) dest.rows};
            int         lbs[1] = {1};

            arr = construct_md_array(dest.elems, dest.nulls, 1, dims, lbs,
                                     elemtype, elen, ebyval, ealign);
        }
        collid = lhs != NULL
            ? ((Param *) lsecond(((OpExpr *) s->testexpr)->args))->paramcollid
            : exprCollation((Node *) s);
        result = (Node *) makeConst(typ, -1, collid, -1, PointerGetDatum(arr), false, false);
        if (lhs != NULL)
        {
            OpExpr     *op = (OpExpr *) s->testexpr;
            ScalarArrayOpExpr *sa = makeNode(ScalarArrayOpExpr);

            sa->opno = op->opno;
            sa->opfuncid = op->opfuncid;
            sa->useOr = true;
            sa->inputcollid = op->inputcollid;
            sa->args = list_make2(copyObjectImpl(lhs), result);
            sa->location = -1;
            result = (Node *) sa;
        }
    }
    else
    {
        if (dest.rows != 1)
            return NULL;
        result = (Node *) makeConst(typ, exprTypmod((Node *) s), exprCollation((Node *) s),
                                    dest.typlen, dest.value, dest.isnull, dest.typbyval);
    }
    vals->links = lappend(vals->links, s);
    vals->values = lappend(vals->values, result);
    return (Node *) copyObjectImpl(result);
}

/* Puts each sub-select's replacement in its place; sets failed at one
 * this file does not run or one that raised. */
static Node *
vis_values_mutator(Node *node, void *arg)
{
    VisValues  *vals = arg;

    check_stack_depth();

    if (node == NULL || vals->failed)
        return node;
    if (IsA(node, SubLink))
    {
        Node   *c = vis_sublink_value((SubLink *) node, vals);

        if (c == NULL)
            vals->failed = true;
        return c != NULL ? c : node;
    }
    return expression_tree_mutator(node, vis_values_mutator, arg);
}

/*
 * EXISTS (SELECT ... FROM f WHERE r AND i op o), where o reads the policy's
 * row and nothing else of the sub-select does, as the set test
 * o op' ANY (SELECT i FROM f WHERE r), op' being op or, with o on op's
 * right, its commutator; NULL for any other shape.  The two agree where
 * the EXISTS is true and where it is false the ANY is false or null, so
 * the caller puts it only where the policy reaches it through AND and OR
 * alone (vis_positive_mutator): there a false leaf and a null one leave
 * the policy not true alike, and a policy admits a row only when true.
 * o must be an operand that cannot raise (vis_operand_cannot_raise), since
 * the ANY evaluates it even over an empty set, which the EXISTS never
 * does.  The sub-select is a plain SELECT: grouping, an aggregate, LIMIT
 * or OFFSET could each make the EXISTS answer other than "some row of f
 * passes r and the test".
 */
static Node *
vis_exists_as_any(SubLink *s, VisWalk *w)
{
    Query      *q = (Query *) s->subselect;
    Query      *nq;
    List       *rest = NIL;
    Node       *outer = NULL;
    ListCell   *lc;
    OpExpr     *op;
    OpExpr     *test;
    Node       *o;
    Node       *i;
    Node       *lo;
    Oid         opno;
    Oid         funcid;
    Param      *pm;
    SubLink    *any;

    if (s->subLinkType != EXISTS_SUBLINK || q == NULL || !IsA(q, Query))
        return NULL;
    if (q->commandType != CMD_SELECT || q->utilityStmt != NULL ||
        q->cteList != NIL || q->hasRecursive || q->hasModifyingCTE ||
        q->setOperations != NULL || q->groupClause != NIL ||
        q->groupingSets != NIL || q->havingQual != NULL || q->hasAggs ||
        q->hasWindowFuncs || q->windowClause != NIL || q->hasTargetSRFs ||
        q->limitCount != NULL || q->limitOffset != NULL ||
        q->rowMarks != NIL || q->hasForUpdate || q->jointree == NULL)
        return NULL;

    /* exactly one conjunct of the WHERE reads the policy's row */
    foreach(lc, make_ands_implicit((Expr *) q->jointree->quals))
    {
        if (contain_vars_of_level(lfirst(lc), 1))
        {
            if (outer != NULL)
                return NULL;
            outer = lfirst(lc);
        }
        else
            rest = lappend(rest, lfirst(lc));
    }
    if (outer == NULL || !IsA(outer, OpExpr))
        return NULL;
    op = (OpExpr *) outer;
    if (list_length(op->args) != 2 || op->opretset || op->opresulttype != BOOLOID)
        return NULL;
    if (contain_vars_of_level(linitial(op->args), 1) &&
        !contain_vars_of_level(lsecond(op->args), 1))
    {
        o = linitial(op->args);
        i = lsecond(op->args);
        opno = op->opno;
    }
    else if (contain_vars_of_level(lsecond(op->args), 1) &&
             !contain_vars_of_level(linitial(op->args), 1))
    {
        o = lsecond(op->args);
        i = linitial(op->args);
        opno = get_commutator(op->opno);
    }
    else
        return NULL;
    if (contain_vars_of_level(o, 0) || checkExprHasSubLink(o) || checkExprHasSubLink(i))
        return NULL;
    if (!OidIsValid(opno) || opno >= FirstNormalObjectId)
        return NULL;
    funcid = get_opcode(opno);
    if (!OidIsValid(funcid) || funcid >= FirstNormalObjectId || !func_strict(funcid))
        return NULL;

    /* the set's query: i over the rest, and nothing else reads the row */
    nq = copyObjectImpl(q);
    nq->jointree->quals = rest == NIL ? NULL
        : (Node *) make_ands_explicit((List *) copyObjectImpl(rest));
    nq->targetList = list_make1(makeTargetEntry((Expr *) copyObjectImpl(i), 1,
                                                pstrdup("member"), false));
    nq->sortClause = NIL;
    nq->distinctClause = NIL;
    nq->hasDistinctOn = false;
    if (contain_vars_of_level((Node *) nq, 1))
        return NULL;

    /* o, lifted out of the sub-select to the policy's level */
    lo = copyObjectImpl(o);
    IncrementVarSublevelsUp(lo, -1, 0);
    if (!vis_operand_cannot_raise(lo, w->rel, w->cols, w->ncols, 0))
        return NULL;

    pm = makeNode(Param);
    pm->paramkind = PARAM_SUBLINK;
    pm->paramid = 1;
    pm->paramtype = exprType(i);
    pm->paramtypmod = exprTypmod(i);
    pm->paramcollid = exprCollation(i);
    pm->location = -1;
    test = makeNode(OpExpr);
    test->opno = opno;
    test->opfuncid = funcid;
    test->opresulttype = BOOLOID;
    test->opretset = false;
    test->opcollid = InvalidOid;
    test->inputcollid = op->inputcollid;
    test->args = list_make2(lo, pm);
    test->location = -1;
    any = makeNode(SubLink);
    any->subLinkType = ANY_SUBLINK;
    any->subLinkId = 0;
    any->testexpr = (Node *) test;
    any->operName = NIL;
    any->subselect = (Node *) nq;
    any->location = -1;
    return (Node *) any;
}

/*
 * The quals with each EXISTS that the policy reaches through AND and OR
 * alone, from its top-level list, rewritten as a set test where it has
 * that shape (vis_exists_as_any).  The descent enters nothing else: an
 * EXISTS under NOT, CASE, IS NULL, a comparison, a function or anything
 * other than AND and OR is left as it is, and the walker declines it,
 * since there the set test's null where the EXISTS is false could change
 * the policy's answer.
 */
static Node *
vis_positive_mutator(Node *node, VisWalk *w)
{
    check_stack_depth();

    if (node == NULL)
        return NULL;
    if (IsA(node, List))
    {
        List       *out = NIL;
        ListCell   *lc;

        foreach(lc, (List *) node)
            out = lappend(out, vis_positive_mutator(lfirst(lc), w));
        return (Node *) out;
    }
    if (is_andclause(node) || is_orclause(node))
    {
        BoolExpr   *b = (BoolExpr *) node;

        return (Node *) makeBoolExpr(b->boolop,
                                     (List *) vis_positive_mutator((Node *) b->args, w),
                                     b->location);
    }
    if (IsA(node, SubLink))
    {
        Node       *any = vis_exists_as_any((SubLink *) node, w);

        if (any != NULL)
            return any;
    }
    return node;
}

/*
 * Quals the walker passed with their sub-selects still in them, made ready
 * to run: each sub-select replaced by its value, each part that reads no
 * column replaced by a Param evaluated at the first row that reaches it,
 * the whole planned, and the tree that will run walked again with nothing
 * left pending.  NULL when that walk refuses it.
 */
static Node *
vis_ready_quals(List *quals, VisWalk *w, VisValues *vals, VisFold *fold)
{
    Node       *expr;

    vals->walk = w;
    expr = vis_values_mutator((Node *) quals, vals);
    if (vals->failed)
        return NULL;
    w->values_pending = false;
    w->nparts = 0;
    if (vis_unsafe_walker(expr, w))
        return NULL;
    expr = vis_fold_mutator(expr, fold);
    w->nparts = list_length(fold->parts);
    expr = (Node *) expression_planner((Expr *) make_ands_explicit((List *) expr));
    /* a set test over a constant array probes a hash table, as the planner
     * makes it in a plan (it is not part of expression_planner) */
    convert_saop_to_hashed_saop(expr);
    /* the tree that runs is the tree that was checked */
    if (vis_unsafe_walker(expr, w))
        return NULL;
    return expr;
}

/* ---- the object ---- */

int64
cypher_visibility_build_count(void)
{
    return vis_builds;
}

int64
cypher_visibility_decline_count(void)
{
    return vis_declines;
}

/* Nodes the session's filters admitted for a store reader.  A node they
 * hide is not counted: the tally is readable by the session, and a count
 * of judged nodes would be a count of hidden neighbours. */
int64
cypher_visibility_admitted_count(void)
{
    return vis_admitted;
}

/*
 * The statement's visibility object, or NULL when a store tier must
 * decline for it.  read_only: the statement holds no write clause, so no
 * row or setting it judges by changes under it.  Called only for a caller
 * the plain gates refuse; an unrestricted caller needs no object.
 */
GsVisibility *
cypher_visibility_build(CypherExecContext *ctx, bool read_only)
{
    /* the two edge tables, and the view over them the SQL form reads */
    static const char *const rels[] = {"pdb_nodes", "pdb_edges_topology",
                                       "pdb_edge_payload", "pdb_edges"};
    Oid         user = GetUserId();
    Oid         nodes_id = pdb_relid("pdb_nodes");
    const VisEdgeVerdict *ev;
    GsVisibility *vis;
    Relation    nodes;
    Relation    topo;
    MemoryContext old;
    List       *quals = NIL;
    List       *type_quals = NIL;
    bool        sublinks = false;
    bool        node_policy;
    VisWalk     nw;
    VisWalk     tw;
    VisValues   vals = {NIL, NIL, false, NULL};
    VisFold     fold = {NIL};
    int         i;
    int         tries = 0;

    vis_declines++;
    if (!plexaridb_store_row_filter || !read_only)
        return NULL;
    /* A locked graph (pdb_rls_lock_holds) is read through SQL, where the
     * access method refuses it: this object would judge by the policies the
     * catalog holds, and the record says some are missing. */
    if (pdb_rls_lock_holds())
        return NULL;
    /* Row security on a topology graph's source hides nodes this object
     * cannot judge: it evaluates the store tables' policies, not a source's. */
    if (pdb_topology_restricts())
        return NULL;
    /* A role the session switched to is served: the policies, the
     * privileges and every cache here are judged for the current user,
     * as the SQL form's are.  A frame that runs as another user is not,
     * nor a session whose session user is not the one that logged in. */
    if (IsParallelWorker() || InLocalUserIdChange() ||
        InSecurityRestrictedOperation() ||
        GetSessionUserId() != GetAuthenticatedUserId())
        return NULL;
    /* one graph in the catalog, and it the statement's: membership adds
     * nothing to judge */
    if ((ctx->graph_id >= 0 ? ctx->graph_id : get_current_graph_id()) != 1 ||
        !pdb_single_default_graph())
        return NULL;
    if (cypher_exec_scope_custom_predicate(ctx) ||
        cypher_exec_scope_edge_predicate(ctx) ||
        cypher_exec_scope_row_path_only(ctx))
        return NULL;

    /* the caller reads every table the store was built from, or the SQL
     * form owes it a privilege error; and a policy with row_security off
     * is an error there too */
    for (i = 0; i < (int) lengthof(rels); i++)
    {
        Oid     relid = pdb_relid(rels[i]);
        int     rls;

        if (!OidIsValid(relid) ||
            pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK)
            return NULL;
        rls = check_enable_rls(relid, InvalidOid, true);
        if (rls == RLS_ENABLED && !row_security)
            return NULL;
    }
    /* the edge type policy reads the registry's two columns as the caller */
    {
        Oid     reg = pdb_relid("pdb_edge_type_counts");
        Oid     types_id;

        if (!OidIsValid(reg))
            return NULL;
        if (pg_class_aclcheck(reg, user, ACL_SELECT) != ACLCHECK_OK &&
            (pg_attribute_aclcheck(reg, get_attnum(reg, "type_id"), user,
                                   ACL_SELECT) != ACLCHECK_OK ||
             pg_attribute_aclcheck(reg, get_attnum(reg, "edge_type"), user,
                                   ACL_SELECT) != ACLCHECK_OK))
            return NULL;
        /* row security on the table under the registry could hide a type
         * name from the SQL form's read of it */
        types_id = pdb_relid("pdb_edge_types");
        if (!OidIsValid(types_id) ||
            check_enable_rls(types_id, InvalidOid, true) != RLS_NONE)
            return NULL;
    }

    /* Both locks before the verdict: taking a lock accepts the pending
     * invalidations, and one accepted between the verdict and the quals
     * read here would leave them from different catalog states.  With
     * the locks held, the verdict's own opens accept none. */
    nodes = table_open(nodes_id, AccessShareLock);
    topo = table_open(pdb_relid("pdb_edges_topology"), AccessShareLock);
retry:
    ev = vis_edge_verdict();
    if (ev == NULL || !ev->ok)
    {
        table_close(topo, NoLock);
        table_close(nodes, NoLock);
        return NULL;
    }

    old = MemoryContextSwitchTo(ctx->exec_ctx);
    vis = palloc0(sizeof(GsVisibility));
    vis->ctx = ctx;
    vis->mcxt = ctx->exec_ctx;
    vis->user = user;
    /* the row reader fills the slot by position */
    if (!pdb_tam_node_row_layout_ok(RelationGetDescr(nodes)))
        goto decline;
    node_policy = vis_plain_table(nodes) &&
        vis_security_quals(nodes, &quals, &sublinks);
    /* a policy that admits every row hides none: no rule to run, and no
     * endpoint rule needed beside it */
    if (node_policy)
    {
        List       *kept = NIL;
        ListCell   *lc;

        foreach(lc, quals)
            if (!vis_const_true(lfirst(lc)))
                kept = lappend(kept, lfirst(lc));
        quals = kept;
        node_policy = (quals != NIL);
    }

    /* a node policy with no endpoint rule beside it: the SQL form shows
     * an edge whose endpoint is hidden, and this filter would not */
    if (!vis_plain_table(nodes) || (node_policy && !ev->endpoints))
        goto decline;

    /* the topology's quals that read the type alone, by their places in
     * the list the verdict read; a list read since a change is another */
    if (ev->type_rules != 0)
    {
        List       *all;
        ListCell   *lc;

        vis->type_att = get_attnum(RelationGetRelid(topo), "edge_type_id");
        if (!vis_security_quals(topo, &all, &sublinks))
            goto decline;
        /* An invalidation accepted since the verdict leaves the list and
         * the verdict from different catalog states: judge both again. */
        if (ev->gen != vis_gen())
        {
            if (++tries > 3)
                goto decline;
            pfree(vis);
            MemoryContextSwitchTo(old);
            quals = NIL;
            goto retry;
        }
        i = 0;
        foreach(lc, all)
        {
            if (i < 64 && (ev->type_rules & (UINT64CONST(1) << i)) != 0)
            {
                if (!vis_type_rule_shape(lfirst(lc), vis->type_att))
                    goto decline;
                type_quals = lappend(type_quals, lfirst(lc));
            }
            i++;
        }
    }

    /* Everything that can refuse without running a sub-select refuses
     * first; the sub-selects run last, and what they leave is walked
     * again. */
    nw.rel = nodes;
    nw.cols = vis_node_cols;
    nw.ncols = lengthof(vis_node_cols);
    nw.scope_names = vis_scope_names_oid();
    nw.scope_unset = vis_scope_unset_oid();
    nw.values_pending = true;
    nw.inline_pending = false;
    nw.saw_user_fn = false;
    nw.nparts = 0;
    tw = nw;
    tw.rel = topo;
    tw.cols = vis_type_cols;
    tw.ncols = lengthof(vis_type_cols);
    if (node_policy)
    {
        /* an EXISTS the policy reaches through AND and OR alone, as a set
         * test where it has that shape */
        quals = (List *) vis_positive_mutator((Node *) quals, &nw);
        /* a user's function PostgreSQL would inline, inlined: the walk
         * after it judges the body */
        nw.inline_pending = true;
        nw.saw_user_fn = false;
        if (vis_unsafe_walker((Node *) quals, &nw))
            goto decline;
        nw.inline_pending = false;
        if (nw.saw_user_fn)
        {
            quals = vis_inline_quals(quals);
            if (quals == NIL)
                goto decline;
        }
    }
    if ((node_policy && vis_unsafe_walker((Node *) quals, &nw)) ||
        (type_quals != NIL && vis_unsafe_walker((Node *) type_quals, &tw)))
        goto decline;

    if (node_policy)
    {
        Node       *expr = vis_ready_quals(quals, &nw, &vals, &fold);

        if (expr == NULL)
            goto decline;
        if (!vis_const_true(expr))
        {
            vis->quals_expr = expr;
            vis->quals = ExecInitQual(make_ands_implicit((Expr *) expr), NULL);
        }
    }
    if (type_quals != NIL)
    {
        Node       *expr = vis_ready_quals(type_quals, &tw, &vals, &fold);

        if (expr == NULL)
            goto decline;
        /* a rule that came out true admits every type: none to ask */
        if (!vis_const_true(expr))
        {
            vis->type_quals = ExecInitQual(make_ands_implicit((Expr *) expr), NULL);
            vis->type_slot = MakeSingleTupleTableSlot(CreateTupleDescCopy(RelationGetDescr(topo)),
                                                      &TTSOpsVirtual);
            vis->type_memo = palloc0(VIS_TYPE_IDS);
        }
    }
    vis->estate = CreateExecutorState();
    if (fold.parts != NIL)
    {
        ParamListInfo params = makeParamList(list_length(fold.parts));
        ListCell   *lc;

        /* each part planned and walked as the quals were */
        nw.values_pending = false;
        nw.nparts = 0;
        vis->parts = palloc0(sizeof(VisPart) * list_length(fold.parts));
        foreach(lc, fold.parts)
        {
            VisPart    *p = &vis->parts[foreach_current_index(lc)];
            Expr       *e = expression_planner((Expr *) lfirst(lc));

            /* nothing of a row: either table's walk judges it alike */
            nw.cols = NULL;
            nw.ncols = 0;
            if (vis_unsafe_walker((Node *) e, &nw))
                goto decline;
            p->state = ExecInitExpr(e, NULL);
            p->type = exprType((Node *) e);
            get_typlenbyval(p->type, &p->typlen, &p->typbyval);
        }
        params->paramFetch = vis_part_fetch;
        params->paramFetchArg = vis;
        vis->estate->es_param_list_info = params;
    }
    vis->econtext = GetPerTupleExprContext(vis->estate);
    vis->desc = CreateTupleDescCopy(RelationGetDescr(nodes));
    vis->slot = MakeSingleTupleTableSlot(vis->desc, &TTSOpsVirtual);
    vis->labels_att = get_attnum(nodes_id, "node_labels");
    vis->type_col = get_attnum(nodes_id, "node_type");
    vis->props_att = get_attnum(nodes_id, "properties");
    vis->graph_att = get_attnum(nodes_id, "graph_id");
    vis->types_ruled = ev->types;
    vis->types_deny = ev->types_deny;
    if (ctx->scope_tenant)
    {
        JsonbValue  jv;

        jv.type = jbvString;
        jv.val.string.val = pstrdup(ctx->scope_tenant_id);
        jv.val.string.len = strlen(ctx->scope_tenant_id);
        vis->tenant_json = JsonbPGetDatum(JsonbValueToJsonb(&jv));
    }
    {
        HASHCTL     hc;

        memset(&hc, 0, sizeof(hc));
        hc.keysize = sizeof(int64);
        hc.entrysize = sizeof(VisMemo);
        hc.hcxt = ctx->exec_ctx;
        vis->memo = hash_create("node visibility", 64, &hc,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    }
    /* the locks stay to the transaction's end, as a scan's would */
    table_close(topo, NoLock);
    table_close(nodes, NoLock);
    MemoryContextSwitchTo(old);
    vis_declines--;
    vis_builds++;
    return vis;

decline:
    table_close(topo, NoLock);
    table_close(nodes, NoLock);
    pfree(vis);
    MemoryContextSwitchTo(old);
    return NULL;
}

/* The names in the type list the object applies: the scope's, which is
 * plexaridb.allowed_edge_types; for an object that applies the policies
 * alone, the same list only while the extension's type policy, which
 * reads that setting, is in force. */
static int
vis_type_list(const GsVisibility *vis)
{
    if (vis->policies_only && !vis->types_ruled)
        return 0;
    return vis->ctx->allowed_edge_type_count;
}

/* Does the object leave edge types to be judged one by one?  False when
 * every type is admitted. */
bool
cypher_visibility_types_open(const GsVisibility *vis)
{
    return vis_type_list(vis) == 0 &&
        !(vis->types_ruled && vis->types_deny) &&
        vis->type_quals == NULL;
}

/* The object answers for the user it was built for and no other, and only
 * while row security is on: the SQL form raises for a policy with it off,
 * and so does this.  The scope it applies is the context's, read once for
 * the statement and applied by the SQL form as well. */
static inline void
vis_check_user(const GsVisibility *vis)
{
    if (vis->user != GetUserId())
        ereport(ERROR,
                (errcode(ERRCODE_INTERNAL_ERROR),
                 errmsg("row visibility judged for another user")));
    if (!row_security)
        ereport(ERROR,
                (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                 errmsg("query would be affected by row-level security policy")));
}

/*
 * The verdict on a node row stored in slot: none for a row of no graph or
 * of an external graph (its properties live elsewhere), else the policy
 * quals, then the engine scope.  A NULL from a policy is "no".  The one
 * judgement every reader under the object makes, on a row read from the
 * store or on the row a label count builds (cypher_visibility_label).
 */
static bool
vis_judge_row(GsVisibility *vis, TupleTableSlot *slot)
{
    CypherExecContext *ctx = vis->ctx;
    bool        visible;
    MemoryContext old;

    if (slot->tts_isnull[vis->graph_att - 1] ||
        pdb_external_graph(DatumGetInt32(slot->tts_values[vis->graph_att - 1])))
        return false;
    visible = true;
    ResetExprContext(vis->econtext);
    if (vis->quals != NULL)
    {
        vis->econtext->ecxt_scantuple = slot;
        visible = ExecQual(vis->quals, vis->econtext);
    }
    old = MemoryContextSwitchTo(vis->econtext->ecxt_per_tuple_memory);
    if (visible && !vis->policies_only && ctx->allowed_label_count > 0)
    {
        visible = false;
        if (!slot->tts_isnull[vis->labels_att - 1])
        {
            ArrayType  *arr = DatumGetArrayTypeP(slot->tts_values[vis->labels_att - 1]);
            Datum      *elems;
            bool       *nulls;
            int         n, i, k = 0;
            const char **names;

            deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                              &elems, &nulls, &n);
            names = palloc(sizeof(char *) * (n + 1));
            for (i = 0; i < n; i++)
                if (!nulls[i])
                    names[k++] = TextDatumGetCString(elems[i]);
            visible = cypher_exec_scope_labels_admit(ctx, names, k);
        }
    }
    if (visible && !vis->policies_only && ctx->scope_tenant)
    {
        /* properties->'tenant_id' = to_jsonb(tenant): a JSON string
         * equal to the tenant; a number, or no key, is no tenant's */
        visible = false;
        if (!slot->tts_isnull[vis->props_att - 1])
        {
            Jsonb      *props = DatumGetJsonbP(slot->tts_values[vis->props_att - 1]);
            JsonbValue  vbuf;
            JsonbValue *v = NULL;

            if (JB_ROOT_IS_OBJECT(props))
                v = getKeyJsonValueFromContainer(&props->root, "tenant_id", 9, &vbuf);
            if (v != NULL)
                visible = DatumGetBool(DirectFunctionCall2(jsonb_eq,
                                                           JsonbPGetDatum(JsonbValueToJsonb(v)),
                                                           vis->tenant_json));
        }
    }
    MemoryContextSwitchTo(old);
    return visible;
}

/*
 * May the statement see this node?  Reads the node's row under view --
 * the walk's own view -- and judges it (vis_judge_row).  A node the view
 * does not show is "no".  Call before anything else reads the node.
 */
bool
cypher_visibility_node(GsVisibility *vis, const GsDeltaView *view, int64 node_id)
{
    VisMemo    *m;
    bool        found;
    bool        visible = false;
    TupleTableSlot *slot = vis->slot;

    vis_check_user(vis);
    m = hash_search(vis->memo, &node_id, HASH_FIND, NULL);
    if (m != NULL)
        return m->visible;
    check_stack_depth();

    ExecClearTuple(slot);
    if (pdb_tam_fetch_node_row(view, node_id, slot))
    {
        ExecStoreVirtualTuple(slot);
        visible = vis_judge_row(vis, slot);
    }
    ExecClearTuple(slot);

    m = hash_search(vis->memo, &node_id, HASH_ENTER, &found);
    m->visible = visible;
    if (visible)
        vis_admitted++;
    return visible;
}

/*
 * A scan's node by id, for a scan the filter answers instead of its SQL: the
 * row a scan of pdb_nodes returns for the id under view, kept when the
 * filter admits it (vis_judge_row: the caller's policies, then the engine
 * scope) and it carries label, compared as @> compares one label (NULL: no
 * label asked).  Graph membership needs no test here: the filter is built
 * only where the membership layer reports one graph that no row has left
 * (pdb_single_default_graph), so every row is the default graph's.  1 with the row copied out --
 * its labels joined as array_to_string(node_labels, ',') joins them, NULL
 * for none, and its properties -- or 0 for no row.
 *
 * The label is tested after the policies, as SQL runs a non-leakproof user
 * qual after the security quals.  A policy that raises on the row
 * raises here as in SQL.  The read is counted before the row is read, so
 * the count moves alike for an id that is hidden and one that is absent.
 * Called only while row_security is on (vis_check_user raises otherwise).
 */
int
cypher_visibility_fetch_node(GsVisibility *vis, const GsDeltaView *view, int64 node_id,
                             const char *label, char **labels_csv, Datum *props,
                             bool *props_null)
{
    TupleTableSlot *slot = vis->slot;
    int         got = 0;

    vis_check_user(vis);
    vis_anchor_reads++;
    *labels_csv = NULL;
    *props = (Datum) 0;
    *props_null = true;
    ExecClearTuple(slot);
    if (pdb_tam_fetch_node_row(view, node_id, slot))
    {
        bool        isnull;
        Datum       d;

        ExecStoreVirtualTuple(slot);
        if (vis_judge_row(vis, slot))
        {
            ArrayType  *arr = NULL;
            Datum      *elems = NULL;
            bool       *enulls = NULL;
            int         n = 0;
            int         i;
            bool        has_label = (label == NULL);

            d = slot_getattr(slot, vis->labels_att, &isnull);
            if (!isnull)
            {
                arr = DatumGetArrayTypeP(d);
                deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                                  &elems, &enulls, &n);
            }
            for (i = 0; i < n && !has_label; i++)
                if (!enulls[i] && strcmp(TextDatumGetCString(elems[i]), label) == 0)
                    has_label = true;
            if (has_label)
            {
                if (arr != NULL)
                {
                    StringInfoData buf;
                    bool        first = true;

                    initStringInfo(&buf);
                    for (i = 0; i < n; i++)
                    {
                        if (enulls[i])
                            continue;
                        if (!first)
                            appendStringInfoChar(&buf, ',');
                        appendStringInfoString(&buf, TextDatumGetCString(elems[i]));
                        first = false;
                    }
                    *labels_csv = buf.data;
                }
                d = slot_getattr(slot, vis->props_att, &isnull);
                if (!isnull)
                {
                    *props = PointerGetDatum(DatumGetJsonbPCopy(d));
                    *props_null = false;
                }
                got = 1;
            }
        }
    }
    ExecClearTuple(slot);
    return got;
}

/*
 * Did this statement's filter already admit the node?  Only its memo is
 * asked, never the row: true when cypher_visibility_node judged the id
 * visible in this statement, false when it judged it hidden or never
 * judged it.  For a reader that holds ids it walked under the filter and
 * would read their rows directly: one false and it reads through the SQL
 * form instead.
 */
bool
cypher_visibility_node_admitted(GsVisibility *vis, int64 node_id)
{
    VisMemo    *m;

    vis_check_user(vis);
    m = hash_search(vis->memo, &node_id, HASH_FIND, NULL);
    return m != NULL && m->visible;
}

int64
cypher_visibility_anchor_read_count(void)
{
    return vis_anchor_reads;
}

/* ---- a label's or a group's verdict, judged once for many nodes ---- */

typedef struct VisLabelsRef
{
    AttrNumber  labels_att;
    AttrNumber  props_att;          /* 0: properties are not vouched for */
    AttrNumber  type_att;           /* node_type, vouched for where the row
                                     * judged stands for nodes of a clean
                                     * type (cypher_visibility_label); 0: not */
} VisLabelsRef;

/* The operators node_labels may be an operand of in a quals tree a label
 * count judges once: overlap, containment either way and equality of the
 * array, and text equality or inequality with ANY or ALL of its elements.
 * Each answers by the array's elements alone. */
#define VIS_TEXT_NE_OP 531      /* text <> text */
/* the one key a group holds of the properties (gs_build_node_groups) */
#define VIS_GROUP_KEY "tenant_id"

static bool
vis_labels_operand(Node *arg, const VisLabelsRef *r)
{
    Var        *v = (Var *) arg;

    return arg != NULL && IsA(arg, Var) && v->varno == 1 &&
        v->varlevelsup == 0 && v->varattno == r->labels_att;
}

/* properties -> 'tenant_id' or properties ->> 'tenant_id', by the
 * operators' OIDs, the key a non-null text constant. */
/* node_type, where the row judged fixes it */
static bool
vis_type_operand(Node *arg, const VisLabelsRef *r)
{
    Var        *v;

    while (arg != NULL && IsA(arg, RelabelType))
        arg = (Node *) ((RelabelType *) arg)->arg;
    v = (Var *) arg;
    return r->type_att != 0 && arg != NULL && IsA(arg, Var) && v->varno == 1 &&
        v->varlevelsup == 0 && v->varattno == r->type_att;
}

static bool
vis_group_key_read(OpExpr *op, const VisLabelsRef *r)
{
    Var        *v;
    Const      *c;

    if (r->props_att == 0 ||
        (op->opno != VIS_JSONB_FIELD_OP && op->opno != VIS_JSONB_FIELD_TEXT_OP) ||
        list_length(op->args) != 2)
        return false;
    v = (Var *) linitial(op->args);
    c = (Const *) lsecond(op->args);
    if (v == NULL || !IsA(v, Var) || v->varno != 1 || v->varlevelsup != 0 ||
        v->varattno != r->props_att)
        return false;
    if (c == NULL || !IsA(c, Const) || c->consttype != TEXTOID || c->constisnull)
        return false;
    return strcmp(TextDatumGetCString(c->constvalue), VIS_GROUP_KEY) == 0;
}

/*
 * True at the first part of a ready quals tree that reads anything of the
 * row but node_labels -- and, for a group (props_att set), the properties'
 * tenant_id by -> or ->> -- or reads node_labels other than as an operand
 * of the operators above (by their OIDs).  Called on a tree the build's
 * walker passed, so every node kind here is one it knows; anything else
 * refuses.
 */
static bool
vis_labels_only_walker(Node *node, void *arg)
{
    VisLabelsRef *r = arg;
    List       *args = NIL;
    ListCell   *lc;

    check_stack_depth();

    if (node == NULL)
        return false;
    if (IsA(node, Var))
        return true;            /* a column read where no operator vouches */
    if (IsA(node, OpExpr))
    {
        OpExpr     *op = (OpExpr *) node;

        if (vis_group_key_read(op, r))
            return false;       /* the group's key, and nothing else */
        if ((op->opno == TextEqualOperator || op->opno == VIS_TEXT_NE_OP) &&
            list_length(op->args) == 2)
        {
            /* node_type compared, where the row fixes it */
            foreach(lc, op->args)
                if (!vis_type_operand(lfirst(lc), r) &&
                    vis_labels_only_walker(lfirst(lc), arg))
                    return true;
            return false;
        }
        if (op->opno != OID_ARRAY_OVERLAP_OP && op->opno != OID_ARRAY_CONTAINS_OP &&
            op->opno != OID_ARRAY_CONTAINED_OP && op->opno != ARRAY_EQ_OP)
            return expression_tree_walker(node, vis_labels_only_walker, arg);
        args = op->args;
    }
    else if (IsA(node, ScalarArrayOpExpr))
    {
        ScalarArrayOpExpr *sa = (ScalarArrayOpExpr *) node;

        if ((sa->opno != TextEqualOperator && sa->opno != VIS_TEXT_NE_OP) ||
            list_length(sa->args) != 2)
            return expression_tree_walker(node, vis_labels_only_walker, arg);
        /* the array side may be node_labels; the scalar side node_type,
         * where the row fixes it */
        return (!vis_type_operand(linitial(sa->args), r) &&
                vis_labels_only_walker(linitial(sa->args), arg)) ||
            (!vis_labels_operand(lsecond(sa->args), r) &&
             vis_labels_only_walker(lsecond(sa->args), arg));
    }
    else if (IsA(node, NullTest))
    {
        if (vis_type_operand((Node *) ((NullTest *) node)->arg, r))
            return false;
        args = list_make1(((NullTest *) node)->arg);
    }
    else
        return expression_tree_walker(node, vis_labels_only_walker, arg);

    foreach(lc, args)
    {
        Node   *a = lfirst(lc);

        if (!vis_labels_operand(a, r) && vis_labels_only_walker(a, arg))
            return true;
    }
    return false;
}

/* Puts the row standing for item i of a batch into vis->slot; false when
 * there is none to judge, which declines the batch. */
typedef bool (*VisFill) (GsVisibility *vis, int i, void *arg);

/*
 * The verdicts on n rows, each built by fill to stand for many nodes and
 * judged by vis_judge_row, in one subtransaction: false when any raised or
 * could not be built -- the SQL form then answers, raising where
 * PostgreSQL reaches the error.  A cancel, a serialization failure or
 * deadlock, a lock timeout and out of memory still raise
 * (pdb_error_never_declined).  Each row is built in a context reset after
 * its verdict, and the loop hears a cancel, so a store of many groups
 * holds one row at a time and stops when asked.
 */
static bool
vis_judge_built_rows(GsVisibility *vis, VisFill fill, void *arg, int n, bool *visible)
{
    TupleTableSlot *slot = vis->slot;
    volatile bool ran = false;
    MemoryContext mcxt = CurrentMemoryContext;
    MemoryContext rowcxt = AllocSetContextCreate(mcxt, "row visibility verdict row",
                                                 ALLOCSET_SMALL_SIZES);
    ResourceOwner owner = CurrentResourceOwner;

    memset(visible, 0, sizeof(bool) * Max(n, 1));
    BeginInternalSubTransaction(NULL);
    MemoryContextSwitchTo(mcxt);
    PG_TRY();
    {
        int         i;
        bool        built = true;

        for (i = 0; i < n && built; i++)
        {
            bool        verdict;

            if ((i & 0xFF) == 0)
                CHECK_FOR_INTERRUPTS();
            MemoryContextSwitchTo(rowcxt);
            built = fill(vis, i, arg);
            MemoryContextSwitchTo(mcxt);
            if (!built)
                break;
            ExecStoreVirtualTuple(slot);
            verdict = vis_judge_row(vis, slot);
            visible[i] = verdict;
            ExecClearTuple(slot);
            MemoryContextReset(rowcxt);
        }
        ran = built;
        ReleaseCurrentSubTransaction();
    }
    PG_CATCH();
    {
        ErrorData  *e;

        MemoryContextSwitchTo(mcxt);
        e = CopyErrorData();
        FlushErrorState();
        RollbackAndReleaseCurrentSubTransaction();
        MemoryContextSwitchTo(mcxt);
        CurrentResourceOwner = owner;
        if (pdb_error_never_declined(e->sqlerrcode))
            ReThrowError(e);
        FreeErrorData(e);
        ran = false;
    }
    PG_END_TRY();
    MemoryContextSwitchTo(mcxt);
    CurrentResourceOwner = owner;
    ExecClearTuple(slot);
    MemoryContextDelete(rowcxt);
    if (!ran)
        memset(visible, 0, sizeof(bool) * Max(n, 1));
    return ran;
}

/* An empty row in vis->slot with the object's one default graph, which
 * every row belongs to (the build's test), and these labels, built in the
 * current context (the caller's row context). */
static void
vis_slot_with_labels(GsVisibility *vis, const char *const *labels, const int *lens, int n)
{
    TupleTableSlot *slot = vis->slot;
    Datum      *elems;
    int         i;

    ExecClearTuple(slot);
    memset(slot->tts_isnull, true, slot->tts_tupleDescriptor->natts * sizeof(bool));
    elems = palloc(sizeof(Datum) * Max(n, 1));
    for (i = 0; i < n; i++)
        elems[i] = PointerGetDatum(cstring_to_text_with_len(labels[i], lens[i]));
    slot->tts_values[vis->labels_att - 1] =
        PointerGetDatum(construct_array(elems, n, TEXTOID, -1, false, TYPALIGN_INT));
    slot->tts_isnull[vis->labels_att - 1] = false;
    slot->tts_values[vis->graph_att - 1] = Int32GetDatum(1);
    slot->tts_isnull[vis->graph_att - 1] = false;
}

/* The row standing for every node of a clean type: the label, and the
 * type that every such node's node_type holds (the type is clean exactly
 * when each of its nodes has node_labels = {node_type}). */
static bool
vis_fill_label(GsVisibility *vis, int i, void *arg)
{
    const char *label = arg;
    int         len = (int) strlen(label);

    (void) i;
    vis_slot_with_labels(vis, &label, &len, 1);
    vis->slot->tts_values[vis->type_col - 1] =
        PointerGetDatum(cstring_to_text_with_len(label, len));
    vis->slot->tts_isnull[vis->type_col - 1] = false;
    return true;
}

/*
 * Does every node carrying exactly the one label get the same verdict, and
 * which?  For a count of a label every node of whose type carries exactly
 * that label: the verdict is then the count's factor.  It is judged by
 * vis_judge_row on a row that holds the label, the same name as its
 * node_type, and the graph, and nothing else, which answers for every such
 * node only when the quals read nothing of the row but node_labels and
 * node_type (vis_labels_only_walker) and the scope reads nothing but the
 * labels (a tenant reads the properties).  Called only for a clean type --
 * every node of it has node_labels = {node_type} -- so node_type is the
 * label on every node the verdict stands for; the grant policies' node
 * rule reads both.  False when it cannot say: the quals read more, or they
 * raised (vis_judge_built_rows).
 */
bool
cypher_visibility_label(GsVisibility *vis, const char *label, bool *visible)
{
    VisLabelsRef r = {vis->labels_att, 0, vis->type_col};

    vis_check_user(vis);
    *visible = false;
    if (!vis->policies_only && vis->ctx->scope_tenant)
        return false;
    if (vis->quals_expr != NULL && vis_labels_only_walker(vis->quals_expr, &r))
        return false;
    if (IsInParallelMode())
        return false;           /* no subtransaction there */
    return vis_judge_built_rows(vis, vis_fill_label, (void *) label, 1, visible);
}

/* The row standing for a node group: its labels, properties holding its
 * tenant value under the one key (or none), and the graph. */
static bool
vis_fill_group(GsVisibility *vis, int i, void *arg)
{
    const int32 *groups = arg;
    const char *labels[PDB_STORE_MAX_NODE_LABELS];
    int         lens[PDB_STORE_MAX_NODE_LABELS];
    int         n;
    const char *tenant;
    int32       tenant_len;
    int64       count;
    JsonbParseState *ps = NULL;
    JsonbValue *res;

    if (!graph_store_node_group(groups[i], labels, lens, PDB_STORE_MAX_NODE_LABELS, &n,
                                &tenant, &tenant_len, &count))
        return false;
    vis_slot_with_labels(vis, labels, lens, n);

    /* {"tenant_id": the group's value}, or {}, in the row context */
    (void) pushJsonbValue(&ps, WJB_BEGIN_OBJECT, NULL);
    if (tenant_len >= 0)
    {
        Jsonb      *tv = palloc(VARHDRSZ + tenant_len);
        JsonbValue  k;
        JsonbValue  v;

        SET_VARSIZE(tv, VARHDRSZ + tenant_len);
        memcpy(VARDATA(tv), tenant, tenant_len);
        k.type = jbvString;
        k.val.string.val = VIS_GROUP_KEY;
        k.val.string.len = strlen(VIS_GROUP_KEY);
        (void) pushJsonbValue(&ps, WJB_KEY, &k);
        if (JB_ROOT_IS_SCALAR(tv))
        {
            if (!JsonbExtractScalar(&tv->root, &v))
                return false;
        }
        else
        {
            v.type = jbvBinary;
            v.val.binary.data = &tv->root;
            v.val.binary.len = tenant_len;
        }
        (void) pushJsonbValue(&ps, WJB_VALUE, &v);
    }
    res = pushJsonbValue(&ps, WJB_END_OBJECT, NULL);
    vis->slot->tts_values[vis->props_att - 1] = JsonbPGetDatum(JsonbValueToJsonb(res));
    vis->slot->tts_isnull[vis->props_att - 1] = false;
    return true;
}

/*
 * The verdicts on the nodes of n groups of the store's node-groups
 * section: the nodes whose labels are exactly a group's and whose
 * properties' tenant_id is exactly its value, or absent with it.  Each is
 * judged by vis_judge_row on a row that holds those labels, properties
 * holding that one key (or none) and the graph, which answers for every
 * node of the group only when the quals read nothing of the row but
 * node_labels and properties -> or ->> 'tenant_id' (vis_labels_only_walker
 * with the properties vouched for); the scope's tenant reads the same key.
 * A node whose properties are not an object, or hold no tenant_id, reads
 * NULL there as an empty object does.  False when it cannot say for every
 * group: the quals read more, a group is not the section's, or they raised.
 */
bool
cypher_visibility_groups(GsVisibility *vis, const int32 *groups, int n, bool *visible)
{
    VisLabelsRef r = {vis->labels_att, vis->props_att, 0};

    vis_check_user(vis);
    memset(visible, 0, sizeof(bool) * Max(n, 1));
    if (vis->quals_expr != NULL && vis_labels_only_walker(vis->quals_expr, &r))
        return false;
    if (IsInParallelMode())
        return false;           /* no subtransaction there */
    return vis_judge_built_rows(vis, vis_fill_group, (void *) groups, n, visible);
}

/* A label count answered from the store's tallies under the object. */
void
cypher_visibility_count_served(void)
{
    vis_counts++;
}

int64
cypher_visibility_count_served_count(void)
{
    return vis_counts;
}

/* A whole-graph algorithm call answered from the store under an object. */
void
cypher_visibility_algorithm_served(void)
{
    vis_algorithms++;
}

int64
cypher_visibility_algorithm_served_count(void)
{
    return vis_algorithms;
}

/*
 * Runs fn under an object for one call of an SQL-callable whole-graph
 * algorithm, built in mcxt (the caller deletes it when the call ends); false
 * without calling fn where the object declines.  The context the object
 * judges by lives for fn's run alone.  The algorithm's SQL form reads the
 * graph tables under row security and graph membership and applies none of
 * the engine's scoping settings, so the object judges by the policies
 * alone (policies_only).  The extension's relationship-type policy is one
 * of them, applied by the list it reads (vis_type_list).
 */
bool
cypher_visibility_with_call(MemoryContext mcxt,
                            bool (*fn) (GsVisibility *vis, void *arg), void *arg)
{
    CypherExecContext ctx;
    GsVisibility *vis;
    MemoryContext old = MemoryContextSwitchTo(mcxt);

    cypher_exec_context_init(&ctx, NULL, mcxt, (Datum) 0, true, false);
    vis = cypher_visibility_build(&ctx, true);
    MemoryContextSwitchTo(old);
    if (vis == NULL)
        return false;
    vis->policies_only = true;
    return fn(vis, arg);
}

/* The rules that read the type alone, run on a topology row that holds
 * the type and nothing else.  Each type is judged once per statement. */
static bool
vis_type_rules_admit(GsVisibility *vis, int16 type_id)
{
    TupleTableSlot *slot = vis->type_slot;
    int8       *memo = type_id >= 0 ? &vis->type_memo[type_id] : NULL;
    bool        admit;

    if (memo != NULL && *memo != 0)
        return *memo == 1;
    ExecClearTuple(slot);
    memset(slot->tts_isnull, true, slot->tts_tupleDescriptor->natts * sizeof(bool));
    if (type_id >= 0)
    {
        slot->tts_values[vis->type_att - 1] = Int16GetDatum(type_id);
        slot->tts_isnull[vis->type_att - 1] = false;
    }
    ExecStoreVirtualTuple(slot);
    ResetExprContext(vis->econtext);
    vis->econtext->ecxt_scantuple = slot;
    admit = ExecQual(vis->type_quals, vis->econtext);
    ExecClearTuple(slot);
    if (memo != NULL)
        *memo = admit ? 1 : 2;
    return admit;
}

/*
 * May the statement follow an edge of this type?  By the edge type policy
 * when it is in force and by the scope's allowed_edge_types, which read the
 * same setting, parsed by the context; then by the rules that read the
 * type alone.  type_id is the edge's type as the store holds it, which is
 * the topology row's edge_type_id.
 */
bool
cypher_visibility_edge_type(GsVisibility *vis, int16 type_id)
{
    CypherExecContext *ctx = vis->ctx;
    bool        admit;

    vis_check_user(vis);
    if (vis_type_list(vis) == 0)
        admit = !(vis->types_ruled && vis->types_deny);
    else
        admit = cypher_exec_scope_type_admits(ctx, graph_store_get_edge_type_name(type_id));
    if (admit && vis->type_quals != NULL)
        admit = vis_type_rules_admit(vis, type_id);
    return admit;
}

/*
 * Can the store answer under the object?  Asked of the store once: every
 * tier of the statement then takes the same side, and the filtered
 * readers read runs the way the answer said (the base alone, the base
 * with its fold segments, or the base overlaid with the pending edge
 * entries), whatever another session commits meanwhile: an entry written
 * after the answer is one the statement's snapshot does not see, and the
 * readers raise if the base they read is gone.
 */
bool
cypher_visibility_store_ready(GsVisibility *vis)
{
    if (!vis->ready_known)
    {
        int8    mode = GS_FILTERED_BASE;

        vis->ready = graph_store_ready_filtered(vis, &mode);
        vis->store_mode = mode;
        vis->ready_known = true;
    }
    return vis->ready;
}

/* How the filtered readers read a node's run under the object: the mode
 * cypher_visibility_store_ready was given.  The base alone before it is
 * asked or when it said no. */
int8
cypher_visibility_store_mode(const GsVisibility *vis)
{
    return (vis->ready_known && vis->ready) ? vis->store_mode : GS_FILTERED_BASE;
}

/* The store answers under the object from the base alone: no pending edge
 * entry and no fold segment.  A reader that builds over the base's own
 * slots (the algorithms' masks) asks this, not the readiness alone. */
bool
cypher_visibility_store_base_alone(GsVisibility *vis)
{
    return cypher_visibility_store_ready(vis) &&
        vis->store_mode == GS_FILTERED_BASE;
}
