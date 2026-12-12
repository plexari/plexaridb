# Isolation test: relationship writers of one type, at every isolation level
#
# A relationship write records its type's count and its (source label,
# type, target label) count.  The records are rows each writer inserts of
# its own, so neither waits, both commit and both are counted.  Recorded as
# an UPDATE of one shared row, two REPEATABLE READ or SERIALIZABLE writers
# of one type would conflict (the second failing with 40001), and two READ
# COMMITTED writers would run one at a time.
#
# A writer that creates the first relationship of a new type assigns the
# type its id.  Two REPEATABLE READ writers of two different new types both
# commit, each with its own id; two writers of one new type cannot both
# assign it, and the second fails to serialize (40001), never with a
# duplicate key.  (Two SERIALIZABLE writers of different new types may also
# fail to serialize, when their names share a catalog index page: each read
# the page the other wrote.  That depends on the page, so it is not run.)
#
# Each new-type permutation uses type names of its own: an id, once
# assigned, is never freed.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (922001, 'IsoEw', ARRAY['IsoEw']),
           (922002, 'IsoEw', ARRAY['IsoEw']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922001, 922001, 922002, 'IsoEwT');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;
}

session w1
step w1_rc     { BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS began; }
step w1_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step w1_sr     { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS began; }
step w1_same   { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922011, 922001, 922002, 'IsoEwT'); }
step w1_new_rr { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922021, 922001, 922002, 'IsoEwNewRrA'); }
step w1_dup    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922031, 922001, 922002, 'IsoEwDup'); }
step w1_read   { SELECT edge_type FROM pdb_edges WHERE edge_id BETWEEN 922011 AND 922039 ORDER BY edge_id; }
step w1_commit { COMMIT; }

session w2
step w2_rc     { BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS began; }
step w2_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step w2_sr     { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS began; }
step w2_same   { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922012, 922002, 922001, 'IsoEwT'); }
step w2_new_rr { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922022, 922002, 922001, 'IsoEwNewRrB'); }
step w2_dup    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (922032, 922002, 922001, 'IsoEwDup'); }
step w2_read   { SELECT edge_type FROM pdb_edges WHERE edge_id BETWEEN 922011 AND 922039 ORDER BY edge_id; }
step w2_commit { COMMIT; }

session r
step r_check
{
    SELECT edge_type, count(*) AS edges
      FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099
     GROUP BY edge_type ORDER BY edge_type;
    SELECT edge_type, count FROM pdb_edge_type_counts
     WHERE edge_type LIKE 'IsoEw%' AND count > 0 ORDER BY edge_type;
    SELECT rel_type, count FROM pdb_triple_counts
     WHERE src_label = 'IsoEw' AND dst_label = 'IsoEw' ORDER BY rel_type;
    SELECT count(DISTINCT type_id) = count(*) AS ids_distinct
      FROM pdb_edge_type_counts WHERE edge_type LIKE 'IsoEw%';
}
# Compacting the count store moves the per-write count rows into the totals
# and changes no count.
step r_fold
{
    SELECT pdb_count_store_compact() >= 0 AS folded;  -- always-true: run for its effect, which deltas_left and the counts below assert
    SELECT (SELECT count(*) FROM pdb_edge_type_count_deltas)
         + (SELECT count(*) FROM pdb_triple_count_deltas) AS deltas_left;
    SELECT edge_type, count FROM pdb_edge_type_counts
     WHERE edge_type LIKE 'IsoEw%' AND count > 0 ORDER BY edge_type;
    SELECT rel_type, count FROM pdb_triple_counts
     WHERE src_label = 'IsoEw' AND dst_label = 'IsoEw' ORDER BY rel_type;
}

# One existing type, READ COMMITTED: the second writer does not wait for
# the first, whichever commits first.
permutation w1_rc w2_rc w1_same w2_same w1_commit w2_commit r_check r_fold
permutation w1_rc w2_rc w1_same w2_same w2_commit w1_commit r_check r_fold
# One existing type, REPEATABLE READ then SERIALIZABLE: both commit.
permutation w1_rr w2_rr w1_same w2_same w1_commit w2_commit r_check r_fold
permutation w1_sr w2_sr w1_same w2_same w1_commit w2_commit r_check r_fold
# Two new types: both commit, each with its own id, and each writer reads
# its relationship's type.
permutation w1_rr w2_rr w1_new_rr w2_new_rr w1_read w1_commit w2_read w2_commit r_check r_fold
# One new type: the second writer fails to serialize.
permutation w1_rr w2_rr w1_dup w2_dup w1_commit w2_commit r_check r_fold
