/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_rule_guard.c -- no rule on a table the extension writes through a
 * data-modifying statement in WITH.
 *
 * The extension writes the graph tables through statements of the form
 * WITH t AS (INSERT INTO ... RETURNING ...) SELECT ... FROM t, and
 * PostgreSQL refuses a DO ALSO, conditional or multi-action rule on the
 * target of such a statement ("DO ALSO rules are not supported for
 * data-modifying statements in WITH").  One rule would stop writes that
 * have nothing wrong with them: a rule ON INSERT on the edge tables stops
 * every relationship CREATE.  An INSTEAD rule is worse: the write does not
 * land, and a DO INSTEAD INSERT INTO elsewhere ... RETURNING makes Cypher
 * report nodes that are not in the graph.  The use a rule has here, an
 * audit, is served by an AFTER trigger on every write path.
 *
 * So a rule on one of those tables is refused when it is created: the
 * object access hook (graph_store.c) announces each new pg_rewrite row --
 * CREATE RULE, CREATE OR REPLACE RULE, a restore, an extension script --
 * and pdb_rule_guard_post_create refuses one whose table is in
 * pdb_rule_refused_tables and the extension's schema.  A view's own SELECT
 * rule (its definition) passes.  A table that already has rules is not
 * renamed or moved into the set either (pdb_rule_guard_post_alter).
 *
 * A rule can still be there: put in place where the library was not
 * loaded, or written into pg_rewrite directly by a superuser.  The Cypher
 * write paths then raise an error naming the table and the rule, instead
 * of PostgreSQL's error about WITH: pdb_rule_guard_refuse_rel where a
 * Cypher CREATE already holds the relation open, and
 * pdb_graph_write_rules_check before the one-row inserts, whose answer is
 * kept until a relation invalidation of one of the three tables.
 *
 * pdb_rule_refused_tables is the set check-write-cte-rules.sh derives
 * from every data-modifying CTE under src/ and sql/: a new CTE over a
 * table not listed here fails that check.
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/pg_class.h"
#include "catalog/pg_rewrite.h"
#include "miscadmin.h"
#include "nodes/nodes.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

#include "plexaridb.h"

/* Every table the extension writes through a data-modifying statement in
 * WITH, in the extension's schema.  One name a line: the static check
 * reads this list. */
const char *const pdb_rule_refused_tables[] = {
    "pdb_mapped_change_log",
    "pdb_mapped_node_map",
    "pdb_constraint_violations",
    "pdb_declared_constraints",
    "pdb_edge_payload",
    "pdb_edge_scope",
    "pdb_edge_type_count_deltas",
    "pdb_edge_types",
    "pdb_edges",
    "pdb_edges_topology",
    "pdb_label_count_base",
    "pdb_label_count_deltas",
    "pdb_node_graphs",
    "pdb_nodes",
    "pdb_triple_count_base",
    "pdb_triple_count_deltas",
    NULL
};

static bool
rule_refused_name(const char *relname)
{
    int         i;

    for (i = 0; pdb_rule_refused_tables[i] != NULL; i++)
        if (strcmp(pdb_rule_refused_tables[i], relname) == 0)
            return true;
    return false;
}

static void
rule_refuse(const char *rulename, const char *relname, Oid nsp)
{
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot create rule \"%s\" on table \"%s.%s\"",
                    rulename, get_namespace_name(nsp), relname),
             errdetail("PlexariDB writes \"%s\" through statements a rule cannot apply to; "
                       "a rule on it would refuse or misdirect graph writes.", relname),
             errhint("Audit writes on the table with an AFTER trigger.")));
}

/*
 * OAT_POST_CREATE of a pg_rewrite row.  The row is this command's, not yet
 * visible to the catalog snapshot: SnapshotSelf reads it.  The relation's
 * name and schema come from the syscache, which holds them unchanged by
 * the rule.  A SELECT rule on a view is the view's definition (CREATE VIEW,
 * CREATE OR REPLACE VIEW): it passes.  On a table, a SELECT rule would
 * make the table a view (before PostgreSQL 16): it is refused.
 */
void
pdb_rule_guard_post_create(Oid ruleoid)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    Oid         evclass = InvalidOid;
    char        evtype = 0;
    NameData    rulename;
    Oid         nsp;
    char       *relname;

    rel = table_open(RewriteRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_rewrite_oid, BTEqualStrategyNumber,
                F_OIDEQ, ObjectIdGetDatum(ruleoid));
    scan = systable_beginscan(rel, RewriteOidIndexId, true, SnapshotSelf, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
    {
        Form_pg_rewrite form = (Form_pg_rewrite) GETSTRUCT(tup);

        evclass = form->ev_class;
        evtype = form->ev_type;
        rulename = form->rulename;
    }
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    if (!OidIsValid(evclass))
        return;

    nsp = pdb_extension_namespace();
    if (!OidIsValid(nsp) || get_rel_namespace(evclass) != nsp)
        return;
    relname = get_rel_name(evclass);
    if (relname == NULL || !rule_refused_name(relname))
        return;
    if (evtype == '0' + CMD_SELECT && get_rel_relkind(evclass) == RELKIND_VIEW)
        return;
    rule_refuse(NameStr(rulename), relname, nsp);
}

/*
 * OAT_POST_ALTER of a relation: one that has rules is not renamed or moved
 * into the set, which would put a rule where pdb_rule_guard_post_create
 * refuses one.  The old row is the syscache's, the new one this command's
 * (SnapshotSelf).  A view's only rule is its definition: views pass.
 */
void
pdb_rule_guard_post_alter(Oid relid)
{
    HeapTuple   tp;
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    bool        hasrules;
    char        relkind;
    NameData    relname;
    Oid         relnsp = InvalidOid;
    Oid         nsp;

    tp = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
    if (!HeapTupleIsValid(tp))
        return;
    hasrules = ((Form_pg_class) GETSTRUCT(tp))->relhasrules;
    relkind = ((Form_pg_class) GETSTRUCT(tp))->relkind;
    ReleaseSysCache(tp);
    if (!hasrules || relkind == RELKIND_VIEW)
        return;
    nsp = pdb_extension_namespace();
    if (!OidIsValid(nsp))
        return;

    rel = table_open(RelationRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_class_oid, BTEqualStrategyNumber,
                F_OIDEQ, ObjectIdGetDatum(relid));
    scan = systable_beginscan(rel, ClassOidIndexId, true, SnapshotSelf, 1, &key);
    tup = systable_getnext(scan);
    if (HeapTupleIsValid(tup))
    {
        relname = ((Form_pg_class) GETSTRUCT(tup))->relname;
        relnsp = ((Form_pg_class) GETSTRUCT(tup))->relnamespace;
    }
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    if (relnsp != nsp || !rule_refused_name(NameStr(relname)))
        return;
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("cannot rename or move a table with rules to \"%s.%s\"",
                    get_namespace_name(nsp), NameStr(relname)),
             errdetail("PlexariDB writes \"%s\" through statements a rule cannot apply to.",
                       NameStr(relname)),
             errhint("Drop the table's rules first; audit writes with an AFTER trigger.")));
}

/* The first rule on a relation that is not a view's definition, by name;
 * NULL when there is none. */
static char *
rule_name_on(Oid relid)
{
    Relation    rel;
    ScanKeyData key;
    SysScanDesc scan;
    HeapTuple   tup;
    char       *name = NULL;

    rel = table_open(RewriteRelationId, AccessShareLock);
    ScanKeyInit(&key, Anum_pg_rewrite_ev_class, BTEqualStrategyNumber,
                F_OIDEQ, ObjectIdGetDatum(relid));
    scan = systable_beginscan(rel, RewriteRelRulenameIndexId, true, NULL, 1, &key);
    while (name == NULL && HeapTupleIsValid(tup = systable_getnext(scan)))
    {
        Form_pg_rewrite form = (Form_pg_rewrite) GETSTRUCT(tup);

        if (form->ev_type != '0' + CMD_SELECT)
            name = pstrdup(NameStr(form->rulename));
    }
    systable_endscan(scan);
    table_close(rel, AccessShareLock);
    return name;
}

/*
 * Raise an error naming the table and the rule when the open relation rel
 * has any rule.  Callers pass a graph table, never a view.  Without a rule
 * this costs one pointer test.
 */
void
pdb_rule_guard_refuse_rel(Relation rel)
{
    char       *rulename;

    if (likely(rel->rd_rules == NULL))
        return;
    rulename = rule_name_on(RelationGetRelid(rel));
    ereport(ERROR,
            (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
             errmsg("table \"%s\" has rule \"%s\": graph writes do not run under a rule",
                    RelationGetRelationName(rel), rulename ? rulename : "?"),
             errdetail("PlexariDB refuses rules on its tables when they are created; "
                       "this one was put in place past that check."),
             errhint("Drop the rule, and audit writes with an AFTER trigger.")));
}

/* The answer pdb_graph_write_rules_check keeps for the one-row inserts.
 * It holds until a relation invalidation of one of the three tables (a rule
 * created or dropped sends one) or of every relation. */
static const char *const write_tables[3] =
    {"pdb_nodes", "pdb_edges_topology", "pdb_edge_payload"};
static Oid  write_relids[3] = {InvalidOid, InvalidOid, InvalidOid};
static bool write_rules_clear = false;
static bool write_rules_watched = false;
static uint64 write_rules_invals = 0;

static void
write_rules_relcache_cb(Datum arg, Oid relid)
{
    (void) arg;
    if (!OidIsValid(relid) || relid == write_relids[0] ||
        relid == write_relids[1] || relid == write_relids[2])
    {
        write_rules_clear = false;
        write_rules_invals++;
    }
}

/*
 * The Cypher one-row inserts' check: a rule on the node or edge tables is
 * an error naming it.  While nothing has changed the check reads one
 * cached bool; otherwise it opens the three relations and asks each.  The answer is kept only when all
 * three exist, so an extension created later in the session is asked, and
 * only when no invalidation arrived while they were asked (opening one
 * takes a lock, which reads the queue).
 */
void
pdb_graph_write_rules_check(void)
{
    bool        all = true;
    uint64      invals;
    int         i;

    if (likely(write_rules_clear))
        return;
    if (!write_rules_watched)
    {
        CacheRegisterRelcacheCallback(write_rules_relcache_cb, (Datum) 0);
        write_rules_watched = true;
    }
    invals = write_rules_invals;
    for (i = 0; i < 3; i++)
    {
        Oid         relid = pdb_relid(write_tables[i]);
        Relation    rel;

        CHECK_FOR_INTERRUPTS();
        write_relids[i] = relid;
        if (!OidIsValid(relid))
        {
            all = false;
            continue;
        }
        rel = table_open(relid, AccessShareLock);
        pdb_rule_guard_refuse_rel(rel);
        table_close(rel, AccessShareLock);
    }
    write_rules_clear = all && invals == write_rules_invals;
}
