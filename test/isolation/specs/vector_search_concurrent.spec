# Isolation test: vector search reads nodes and their embeddings under
# the calling transaction's snapshot while another session inserts and
# deletes nodes with embeddings.  Ten nodes (5501-5510) carry embeddings
# at the start; the writer adds five (5601-5605) or deletes five
# (5501-5505).  Embeddings live in pdb_node_embeddings; a node delete
# takes the node's embedding with it.
#
#   - A REPEATABLE READ transaction finds 10 nodes before and after the
#     other session commits five more, and 15 once it starts again.
#   - While a delete is uncommitted, another session still finds the
#     deleted nodes; after the commit it does not.
#
# Searches never wait on the writer: reads take no row locks.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_type = 'IsoVec';

    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT 5500 + i, 'IsoVec',
           jsonb_build_object('name', 'vec_' || i), ARRAY['IsoVec']
    FROM generate_series(1, 10) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 5500 + i);

    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT 5500 + i, ARRAY[sin(i::float), cos(i::float), 0.5]::real[]
    FROM generate_series(1, 10) i
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'IsoVec';
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_search {
    SELECT count(*) AS found
    FROM pdb_vector_search(ARRAY[0.5, 0.5, 0.5]::real[], 100, 'cosine')
    WHERE node_id BETWEEN 5501 AND 5605;
}
step s1_commit { COMMIT; }

session s2
step s2_begin { BEGIN; }
step s2_insert {
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT 5600 + i, 'IsoVec',
           jsonb_build_object('name', 'vec_new_' || i), ARRAY['IsoVec']
    FROM generate_series(1, 5) i;
    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT 5600 + i, ARRAY[0.1 * i, 0.2 * i, 0.3]::real[]
    FROM generate_series(1, 5) i;
}
step s2_delete {
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 5501 AND 5505;
}
step s2_search {
    SELECT count(*) AS found
    FROM pdb_vector_search(ARRAY[0.5, 0.5, 0.5]::real[], 100, 'cosine')
    WHERE node_id BETWEEN 5501 AND 5605;
}
step s2_commit { COMMIT; }

# A REPEATABLE READ snapshot does not find nodes another session inserted
# and committed after it began; a new transaction does.
permutation s1_rr s1_search s2_insert s1_search s1_commit s1_search

# An uncommitted delete hides the nodes from its own session only.
permutation s2_begin s2_delete s2_search s1_search s2_commit s1_search
