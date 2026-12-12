# The node writers keep the result an INSERT ... ON CONFLICT (node_id)
# would give when a concurrent transaction inserts the same node id first.
# ON CONFLICT needs a b-tree key, which the node table on the graph access
# method does not have, so each writer checks for the id itself.  An insert
# of the same id still in flight is not visible to that check: the insert's
# lock on the id waits for it and raises a unique violation when it
# commits, and the writer handles that error the way ON CONFLICT would.
#
# s1 holds an uncommitted node; s2's writer waits for it, then:
#   - a Cypher CREATE, or the node a MERGE creates, whose sequence value s1
#     took retries with the next value;
#   - pdb_create_node keeps s1's node (the first create wins);
#   - pdb_upsert_node updates s1's node and reports an update;
#   - pdb_create_node_if_not_exists reports the node as existing.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoUpsert%';
    CREATE TABLE iso_upsert_next (id bigint);
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoUpsert%';
    DROP TABLE iso_upsert_next;
}

session s1
step s1_begin     { BEGIN; }
# The id s2 draws next: the sequence hands each session a block, so s2
# draws one first (s2_peek) and its next is the one after.
step s1_take_next {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT id + 1, 'IsoUpsert', ARRAY['IsoUpsert'], jsonb_build_object('by', 's1')
    FROM iso_upsert_next;
}
step s1_insert    {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9168001, 'IsoUpsert', ARRAY['IsoUpsert'], jsonb_build_object('by', 's1'));
}
step s1_commit    { COMMIT; }

session s2
step s2_peek        { INSERT INTO iso_upsert_next SELECT pdb_next_node_id(); }
step s2_create      { SELECT count(*) AS created FROM pdb_cypher('CREATE (n:IsoUpsert) RETURN n'); }
step s2_merge       { SELECT count(*) AS merged FROM pdb_cypher('MERGE (n:IsoUpsertMerge) RETURN n'); }
step s2_create_node { SELECT pdb_create_node(9168001, 'IsoUpsert', jsonb_build_object('by', 's2')); }
step s2_upsert      { SELECT pdb_upsert_node(9168001, 'IsoUpsert', jsonb_build_object('by', 's2')) AS inserted; }
step s2_if_absent   { SELECT pdb_create_node_if_not_exists(9168001, 'IsoUpsert', jsonb_build_object('by', 's2')) AS created; }
step s2_ids         {
    SELECT count(*) AS nodes, max(node_id) - min(node_id) AS id_gap
    FROM pdb_nodes WHERE node_type LIKE 'IsoUpsert%';
}
step s2_node        {
    SELECT node_id, properties ->> 'by' AS written_by
    FROM pdb_nodes WHERE node_type LIKE 'IsoUpsert%' ORDER BY node_id;
}

# The CREATE waits for s1, then retries past s1's id: two nodes, adjacent ids.
permutation s2_peek s1_begin s1_take_next s2_create s1_commit s2_ids
# The same for the node a MERGE creates.
permutation s2_peek s1_begin s1_take_next s2_merge s1_commit s2_ids
# pdb_create_node waits, then keeps s1's node.
permutation s1_begin s1_insert s2_create_node s1_commit s2_node
# pdb_upsert_node waits, then updates s1's node and returns false.
permutation s1_begin s1_insert s2_upsert s1_commit s2_node
# pdb_create_node_if_not_exists waits, then returns false.
permutation s1_begin s1_insert s2_if_absent s1_commit s2_node
