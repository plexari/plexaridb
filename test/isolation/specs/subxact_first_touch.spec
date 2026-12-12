# Isolation test: a write rolled back inside a savepoint is never seen by
# another session, even when the writer's first touch of the graph store
# came inside that savepoint.
#
# The store registers its transaction callbacks the first time a backend
# uses it, and a subtransaction records how far its transaction's staged
# writes reach when it starts, so ROLLBACK TO can drop the writes staged
# after that point.  A savepoint opened before the callbacks exist still
# needs that mark, or ROLLBACK TO would drop nothing and the commit would
# publish the rolled-back writes to every session -- here a node insert, a
# node update and an edge property version.  s2 and s3 are fresh backends
# (the tester opens each session once), and each one's first use of the
# store comes inside a savepoint or an exception block.  s1 reads before s2 writes, while s2's
# write is open, after its ROLLBACK TO, after its commit, and after s3's
# block; every read is the committed graph as set up.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'V346IK';
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9346200 AND 9346299
                             OR node_labels && ARRAY['V346I'];
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9346200, 'V346I', ARRAY['V346I'], jsonb_build_object('k', 1)),
      (9346201, 'V346I', ARRAY['V346I'], jsonb_build_object('k', 2));
}
setup
{
    -- its own transaction: the edge's endpoints are committed nodes
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (9346290, 9346200, 9346201, 'V346IK', jsonb_build_object('w', 1));
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'V346IK';
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9346200 AND 9346299
                             OR node_labels && ARRAY['V346I'];
}

session s1
step s1_read {
    SELECT (SELECT string_agg(node_id || ' ' || properties::text, ', ' ORDER BY node_id)
              FROM pdb_nodes WHERE node_labels && ARRAY['V346I']) AS nodes,
           (SELECT count(*) FROM pdb_cypher('MATCH (n:V346I) RETURN n')) AS cypher_nodes,
           pdb_edge_props_read(9346290) AS edge_props;
}

session s2
step s2_begin { BEGIN; SAVEPOINT s; }
step s2_write {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9346210, 'V346I', ARRAY['V346I']);
    UPDATE pdb_nodes SET properties = jsonb_build_object('k', 99) WHERE node_id = 9346201;
    SELECT pdb_edge_props_write(9346290, jsonb_build_object('w', 99)) IS NOT NULL AS staged;
}
step s2_rollback_to { ROLLBACK TO s; }
step s2_commit { COMMIT; }

session s3
step s3_exception_block {
    DO $$ BEGIN
        BEGIN
            PERFORM count(*) FROM pdb_cypher('CREATE (n:V346I) SET n.k = 7');
            PERFORM count(*) FROM pdb_cypher('MATCH (n:V346I) WHERE n.k = 1 SET n.z = 5');
            RAISE EXCEPTION 'v346';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
    END $$;
}

permutation s1_read s2_begin s2_write s1_read s2_rollback_to s1_read s2_commit s1_read s3_exception_block s1_read
