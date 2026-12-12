# The hook triggers follow the registry when two sessions change it at once
# (hooks.sql, _pdb_hooks_attach).  A trigger exists only while an enabled
# hook needs it; each sync locks the registry (SHARE UPDATE EXCLUSIVE)
# and, under READ COMMITTED, decides from the registry as committed when it
# gets the lock, plus its own rows.
#
# The setup registers hook B (after_edge_create).  s1 registers A, of the
# same event; s2 unregisters B.  Whichever syncs second waits for the
# other's commit and sees it, so after both the edge AFTER trigger exists
# with INSERT: A needs it.  In the second order s2's sync drops the trigger
# (it cannot see A) and s1's must make it again; a sync that skipped the
# lock would read the trigger s2 is dropping as present and leave none.
# Third, two registrations of different events: the trigger ends with both.
# Fourth, REPEATABLE READ: s4's snapshot shows the trigger with both events;
# s2 then unregisters every hook, dropping it, and commits; s4 registers a
# hook.  A sync that trusted s4's snapshot of the trigger would see it
# present with the events it wants and change nothing, leaving the hook
# with no trigger; s4's sync replaces the trigger whatever it sees.
# Fifth, a writer holds the node table: a registration that must attach a
# node trigger waits 5 seconds for the lock, then fails with the table
# named, and leaves neither the hook nor the trigger.

setup
{
  CREATE FUNCTION plexaridb.iso_hook_noop(ctx jsonb) RETURNS void
  LANGUAGE sql AS $$ SELECT $$;
  SELECT pdb_register_hook('after_edge_create', 'IsoHookB', 'iso_hook_noop') > 0 AS registered;
}

teardown
{
  DELETE FROM plexaridb.pdb_graph_hooks WHERE callback_fn = 'iso_hook_noop';
  DROP FUNCTION plexaridb.iso_hook_noop(jsonb);
}

session s1
step s1_begin  { BEGIN; }
step s1_reg    { SELECT pdb_register_hook('after_edge_create', 'IsoHookA', 'iso_hook_noop') > 0 AS registered; }
step s1_commit { COMMIT; }
step s1_reg_node { SELECT pdb_register_hook('before_node_create', 'IsoHookN', 'iso_hook_noop') > 0 AS registered; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin   { BEGIN; }
step s2_unreg   { SELECT pdb_unregister_hook(hook_id) AS unregistered
                    FROM plexaridb.pdb_graph_hooks WHERE label_or_type = 'IsoHookB'; }
step s2_reg_del { SELECT pdb_register_hook('after_edge_delete', 'IsoHookC', 'iso_hook_noop') > 0 AS registered; }
step s2_unreg_all { SELECT count(*) AS unregistered
                      FROM (SELECT pdb_unregister_hook(hook_id)
                              FROM plexaridb.pdb_graph_hooks
                             WHERE callback_fn = 'iso_hook_noop') u; }
step s2_commit  { COMMIT; }

session s5
step s5_begin  { BEGIN; }
step s5_write  { UPDATE plexaridb.pdb_nodes SET properties = properties WHERE node_id = -1; }
step s5_commit { COMMIT; }

session s4
step s4_begin  { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s4_snap   { SELECT count(*) AS edge_after_triggers FROM pg_trigger
                  WHERE tgname = 'aab_pdb_edge_after_hook'; }
step s4_reg    { SELECT pdb_register_hook('after_edge_create', 'IsoHookD', 'iso_hook_noop') > 0 AS registered; }
step s4_commit { COMMIT; }

session s3
step s3_check
{
  SELECT (SELECT string_agg(DISTINCT event_type, ', ')
            FROM plexaridb.pdb_graph_hooks
           WHERE enabled AND callback_fn = 'iso_hook_noop') AS hooks,
         (SELECT concat_ws(' OR ', CASE WHEN tgtype & 4 = 4 THEN 'INSERT' END,
                                   CASE WHEN tgtype & 8 = 8 THEN 'DELETE' END)
            FROM pg_trigger WHERE tgname = 'aab_pdb_edge_after_hook') AS edge_after_trigger;
}
step s3_node_check
{
  SELECT (SELECT count(*) FROM plexaridb.pdb_graph_hooks
           WHERE label_or_type = 'IsoHookN') AS node_hooks,
         (SELECT count(*) FROM pg_trigger
           WHERE tgname = 'aaa_pdb_node_before_hook') AS node_before_triggers;
}

permutation s1_begin s1_reg s2_begin s2_unreg s1_commit s2_commit s3_check
permutation s2_begin s2_unreg s1_begin s1_reg s2_commit s1_commit s3_check
permutation s1_begin s1_reg s2_begin s2_reg_del s1_commit s2_commit s3_check
permutation s2_begin s2_reg_del s2_commit s4_begin s4_snap s2_begin s2_unreg_all s2_commit s4_reg s4_commit s3_check
permutation s5_begin s5_write s1_begin s1_reg_node s1_rollback s5_commit s3_node_check
