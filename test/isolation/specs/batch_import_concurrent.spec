# Isolation test: batch imports from two sessions, one held open across
# the other's.
#
#   - Imports of different ids neither wait on each other nor deadlock;
#     the other session counts only what is committed.
#   - An import that repeats an id of an open import waits for it, then
#     is refused when it commits.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_type = 'BATCH_LINK';
    DELETE FROM pdb_nodes WHERE node_type IN ('IsoBatchA', 'IsoBatchB');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'BATCH_LINK';
    DELETE FROM pdb_nodes WHERE node_type IN ('IsoBatchA', 'IsoBatchB');
}

session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_batch_nodes {
    SELECT pdb_batch_create_nodes(
        ARRAY[7001,7002,7003,7004,7005]::bigint[],
        ARRAY['IsoBatchA','IsoBatchA','IsoBatchA','IsoBatchA','IsoBatchA']::text[],
        ARRAY[
            jsonb_build_object('name', 'a1'), jsonb_build_object('name', 'a2'),
            jsonb_build_object('name', 'a3'), jsonb_build_object('name', 'a4'),
            jsonb_build_object('name', 'a5')
        ]
    );
}
step s1_batch_edges {
    SELECT pdb_batch_create_edges(
        ARRAY[7001,7002,7003,7004]::bigint[],
        ARRAY[7002,7003,7004,7005]::bigint[],
        ARRAY['BATCH_LINK','BATCH_LINK','BATCH_LINK','BATCH_LINK']::text[],
        ARRAY[jsonb_build_object(), jsonb_build_object(), jsonb_build_object(), jsonb_build_object()]
    );
}

session s2
step s2_batch_nodes {
    SELECT pdb_batch_create_nodes(
        ARRAY[7101,7102,7103,7104,7105]::bigint[],
        ARRAY['IsoBatchB','IsoBatchB','IsoBatchB','IsoBatchB','IsoBatchB']::text[],
        ARRAY[
            jsonb_build_object('name', 'b1'), jsonb_build_object('name', 'b2'),
            jsonb_build_object('name', 'b3'), jsonb_build_object('name', 'b4'),
            jsonb_build_object('name', 'b5')
        ]
    );
}
step s2_dup {
    SELECT pdb_batch_create_nodes(
        ARRAY[7005,7106]::bigint[],
        ARRAY['IsoBatchB','IsoBatchB']::text[],
        ARRAY[jsonb_build_object('name', 'dup'), jsonb_build_object('name', 'b6')]
    );
}
step s2_count {
    SELECT count(*) AS total FROM pdb_nodes
    WHERE node_type IN ('IsoBatchA', 'IsoBatchB');
}

# Two imports, s1's open across s2's: no wait; s2 counts its own five,
# then all ten once s1 commits.
permutation s1_begin s1_batch_nodes s2_batch_nodes s2_count s1_commit s2_count

# Nodes and edges, then the other session's import.
permutation s1_batch_nodes s1_batch_edges s2_batch_nodes s2_count

# An import repeating an id of s1's open import waits, then is refused.
permutation s1_begin s1_batch_nodes s1_batch_edges s2_dup s1_commit s2_count
