# An edge is split into a topology row and a payload row behind the
# pdb_edges view, and the topology row is the lock object for the whole
# edge: Cypher MERGE locks it before matching on properties, and a property
# write through the pdb_edges view locks it before touching the payload row.
# Either order serialises: a SET that arrives while a MERGE holds the row
# waits for the MERGE's commit; a MERGE that arrives while a SET holds the
# row waits, then matches against the committed properties (read under a
# snapshot taken after the lock, so a replaced value is seen, not the one
# the statement started with).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'ISO157_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso157';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9157001, 'Iso157', ARRAY['Iso157'], jsonb_build_object('k', 'a')),
      (9157002, 'Iso157', ARRAY['Iso157'], jsonb_build_object('k', 'b'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (91570001, 9157001, 9157002, 'ISO157_REL', jsonb_build_object('v', 1));
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'ISO157_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso157';
}

session s1
step s1_begin  { BEGIN; }
step s1_merge  {
    -- Braces are spelled chr(123)/chr(125): the spec lexer ends a block at a
    -- literal brace.
    SELECT pdb_cypher('MATCH (a:Iso157 ' || chr(123) || 'k: "a"' || chr(125)
                   || '), (b:Iso157 ' || chr(123) || 'k: "b"' || chr(125)
                   || ') MERGE (a)-[r:ISO157_REL ' || chr(123) || 'v: 1' || chr(125)
                   || ']->(b) RETURN r.v AS v');
}
step s1_commit { COMMIT; }

session s2
step s2_begin  { BEGIN; }
step s2_set    { UPDATE pdb_edges SET properties = jsonb_build_object('v', 2) WHERE edge_id = 91570001; }
step s2_commit { COMMIT; }
step s2_count  {
    SELECT count(*) AS edges FROM pdb_edges WHERE edge_type = 'ISO157_REL';
    SELECT properties FROM pdb_edges WHERE edge_id = 91570001;
}

# MERGE holds the row: the SET waits, then applies; one edge, v = 2.
permutation s1_begin s1_merge s2_set s1_commit s2_count
# SET holds the row: the MERGE waits, sees v = 2 after the commit, matches
# nothing and creates a second edge.
permutation s2_begin s2_set s1_merge s2_commit s2_count
