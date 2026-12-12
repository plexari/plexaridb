# Isolation test: hybrid search beside writes.  Verifies pdb_hybrid_search
# doesn't crash during concurrent inserts, and reads under its
# transaction's snapshot: s2's five new nodes carry the query vector
# exactly, so a search finds them once it can see them -- not while s2's
# insert is uncommitted, nor in a REPEATABLE READ transaction begun before
# the commit.
# Embeddings live in pdb_node_embeddings; s2_delete removes them through
# the node's foreign key, so the cascade also runs beside a search.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_type = 'HYB_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoHybrid';

    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 3800 + i, 'IsoHybrid',
           jsonb_build_object('name', 'hybrid_' || i, 'desc', 'graph database node ' || i)
    FROM generate_series(1, 10) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 3800 + i);

    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT 3800 + i, ARRAY[sin(i::float), cos(i::float), 0.3]::real[]
    FROM generate_series(1, 10) i
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 38000 + i, 3800 + i, 3800 + i + 1, 'HYB_LINK'
    FROM generate_series(1, 9) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'HYB_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoHybrid';
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_commit { COMMIT; }
step s1_new {
    SELECT count(*) AS new_found
    FROM pdb_hybrid_search('graph database', ARRAY[0.5, 0.5, 0.5]::real[], 20, 1)
    WHERE node_id BETWEEN 3901 AND 3905;
}
step s1_hybrid {
    SELECT count(*) AS results
    FROM pdb_hybrid_search('graph database', NULL, 5, 1);
}

session s2
step s2_begin { BEGIN; }
step s2_commit { COMMIT; }
step s2_insert {
    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 3900 + i, 'IsoHybrid',
           jsonb_build_object('name', 'hyb_new_' || i, 'desc', 'new hybrid node')
    FROM generate_series(1, 5) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 3900 + i);
    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT 3900 + i, ARRAY[0.5, 0.5, 0.5]::real[]
    FROM generate_series(1, 5) i
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
}
step s2_delete {
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 3901 AND 3905;
}

permutation s1_hybrid s2_insert s1_hybrid
permutation s2_insert s1_hybrid s2_delete
permutation s1_hybrid s2_insert s2_delete s1_hybrid
permutation s1_rr s1_new s2_insert s1_new s1_commit s1_new
permutation s2_begin s2_insert s1_new s1_hybrid s2_commit s1_new
