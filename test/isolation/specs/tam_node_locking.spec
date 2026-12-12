# Isolation test: a node row's lock, and the check for a concurrent change
#
# A node written through pdb_graph_am has no tuple header to record a locker
# or an updater in, so the access method keeps both elsewhere: the lock is a
# transaction-scoped advisory lock on a stripe of the node id, at the heap's
# four strengths, and a change another transaction committed after the
# caller's snapshot is found in the delta by its writer's xid.  pdb_nodes
# is on the access method, and it keeps these heap behaviors only because
# both work:
#
#   - two UPDATEs of one node under READ COMMITTED both apply: the second
#     waits, then re-evaluates against the first's committed row -- no lost
#     update;
#   - under REPEATABLE READ the second raises a serialization failure;
#   - FOR KEY SHARE, a foreign-key check's lock, does not block an UPDATE,
#     which never changes a node's key, but does block a DELETE;
#   - FOR UPDATE blocks an UPDATE until it commits;
#   - two INSERTs of one id: the second waits, then fails with the unique
#     violation, or succeeds if the first rolled back;
#   - an UPDATE that waited on a DELETE finds nothing to update;
#   - the reference rule, which stands in for the foreign keys into
#     pdb_nodes, holds the node's lock at KEY SHARE for a row that names
#     it: a DELETE of the node waits for that row's transaction, then takes
#     the row with the node; and a row inserted while a DELETE holds the
#     node waits, then is refused, the node being gone;
#   - its edge half, which stands in for the endpoint keys: an edge holds
#     each endpoint's lock at KEY SHARE, so a DELETE of the node waits,
#     then is refused, the edge naming it; and an edge inserted while a
#     DELETE holds its node waits, then is refused.  The check is the
#     topology's constraint trigger, pdb_edges_endpoints.
#
# Both checks fire AFTER ROW, at the end of the statement, as foreign-key
# checks do.
#
# On the extension's own tables: no other table can be on the access
# method.  pdb_nodes carries BEFORE ROW triggers of its own, so every UPDATE
# and DELETE of a node locks its row first (tuple_lock); the update and
# delete branches that meet a concurrent change without that lock are
# reached by no table.  The reference rule's action sits on pdb_nodes
# for the spec, and the node table's delete guard is off for it: the guard
# answers a node an edge names with its own message, ahead of the access
# method's refusal, which is what this spec pins.  JSON is built with jsonb_build_object: a brace inside a
# step's string ends the step early in the spec lexer.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9311001 AND 9311009;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 931000 AND 931109;
    DROP TABLE IF EXISTS iso_node_ref;
    CREATE TABLE iso_node_ref (id serial, node_id bigint);
    CREATE TRIGGER iso_node_ref_check AFTER INSERT OR UPDATE OF node_id ON iso_node_ref
        FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('node_id', 'iso_node_ref_node_id_fkey');
    ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_nodes_delete_guard;
    DROP TRIGGER IF EXISTS iso_node_lock_ref_cascade ON pdb_nodes;
    CREATE TRIGGER iso_node_lock_ref_cascade AFTER DELETE ON pdb_nodes
        REFERENCING OLD TABLE AS old_rows
        FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('iso_node_ref', 'node_id');
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    VALUES (931001, 'IsoNodeLock', jsonb_build_object('n', 0), ARRAY['IsoNodeLock']);
    SELECT pdb_edge_type_id('ISO_REF_E');
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (931101, 'IsoRef', ARRAY['IsoRef']), (931102, 'IsoRef', ARRAY['IsoRef']);
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9311001 AND 9311009;
    DROP TRIGGER iso_node_lock_ref_cascade ON pdb_nodes;
    ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_nodes_delete_guard;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 931000 AND 931109;
    DROP TABLE iso_node_ref;
    DELETE FROM pdb_edge_type_counts WHERE edge_type = 'ISO_REF_E';
}

session s1
step s1b    { BEGIN; }
step s1upd  { UPDATE pdb_nodes SET properties = properties || jsonb_build_object('a', 1)
               WHERE node_id = 931001; }
step s1del  { DELETE FROM pdb_nodes WHERE node_id = 931001; }
step s1ins  { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
              VALUES (931002, 'IsoNodeLock', ARRAY['IsoNodeLock']); }
step s1ks   { SELECT node_id FROM pdb_nodes WHERE node_id = 931001 FOR KEY SHARE; }
step s1fu   { SELECT node_id FROM pdb_nodes WHERE node_id = 931001 FOR UPDATE; }
step s1ref  { INSERT INTO iso_node_ref (node_id) VALUES (931001); }
step s1edge { INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
              VALUES (9311001, 931101, 931102, pdb_edge_type_id('ISO_REF_E')); }
step s1delr { DELETE FROM pdb_nodes WHERE node_id = 931101; }
step s1c    { COMMIT; }
step s1a    { ROLLBACK; }

session s2
step s2rr   { BEGIN ISOLATION LEVEL REPEATABLE READ;
              SELECT properties FROM pdb_nodes WHERE node_id = 931001; }
step s2upd  { UPDATE pdb_nodes SET properties = properties || jsonb_build_object('b', 1)
               WHERE node_id = 931001; }
step s2del  { DELETE FROM pdb_nodes WHERE node_id = 931001; }
step s2ins  { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
              VALUES (931002, 'IsoNodeLock', ARRAY['IsoNodeLock']); }
step s2ref  { INSERT INTO iso_node_ref (node_id) VALUES (931001); }
step s2c    { COMMIT; }
step s2show { SELECT node_id, properties FROM pdb_nodes
               WHERE node_id BETWEEN 931001 AND 931002 ORDER BY 1; }
step s2refs { SELECT count(*) AS refs FROM iso_node_ref; }
step s2delr { DELETE FROM pdb_nodes WHERE node_id = 931101; }
step s2edge { INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
              VALUES (9311002, 931101, 931102, pdb_edge_type_id('ISO_REF_E')); }
step s2refe { SELECT (SELECT count(*) FROM pdb_edges_topology
                       WHERE edge_id BETWEEN 9311001 AND 9311002) AS edges,
                     (SELECT count(*) FROM pdb_nodes WHERE node_id = 931101) AS nodes; }

# READ COMMITTED: s2's update waits, then applies to s1's row: a and b both.
permutation s1b s1upd s2upd s1c s2show
# REPEATABLE READ: s2 cannot update a row changed after its snapshot.
permutation s2rr s1b s1upd s1c s2upd s2c s2show
# KEY SHARE: the update goes through, the delete waits for s1.
permutation s1b s1ks s2upd s2del s1c s2show
# FOR UPDATE: the update waits for s1.
permutation s1b s1fu s2upd s1c s2show
# Two inserts of one id: the second waits, then fails ...
permutation s1b s1ins s2ins s1c s2show
# ... or succeeds when the first rolls back.
permutation s1b s1ins s2ins s1a s2show
# An update that waited on a delete finds nothing to update.
permutation s1b s1del s2upd s1c s2show
# The reference rule: a row naming the node holds its lock at KEY SHARE, so
# the delete waits for it, then takes the row with the node.
permutation s1b s1ref s2del s1c s2show s2refs
# A row naming a node whose delete is in flight waits, then is refused.
permutation s1b s1del s2ref s1c s2refs
# The edge half: an edge holds its endpoints' locks at KEY SHARE, so the
# node's delete waits for it, then is refused, the edge naming the node.
permutation s1b s1edge s2delr s1c s2refe
# An edge naming a node whose delete is in flight waits, then is refused.
permutation s1b s1delr s2edge s1c s2refe
