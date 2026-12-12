# Isolation test: MERGE of a path, two sessions at once
#
# A path MERGE locks every node pattern it would create (and every
# relationship between two nodes bound before) before it matches, so two
# sessions merging one path create it once: under READ COMMITTED the second
# waits, then matches what the first created; under REPEATABLE READ it waits,
# then refuses (40001) rather than create a second path its snapshot cannot
# see.
#
# One session alone under REPEATABLE READ: a key repeated in one statement
# matches the path the statement's earlier row created, whether the rows
# that create are written together (plexaridb.merge_path_batch) or each in
# its turn.  Each row's snapshot check comes before its write, long before
# where the rows wait.  (A step's SQL cannot hold a brace: the property maps
# are spelled with ^ and ~ and replaced.)

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoMp%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoMp%';
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoMp%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoMp%';
}

session s1
step s1_begin  { BEGIN; }
step s1_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step s1_m1     { SELECT * FROM pdb_cypher('MERGE (a:IsoMpA)-[:IsoMpR]->(b:IsoMpB)-[:IsoMpS]->(c:IsoMpC) RETURN labels(a) AS l'); }
step s1_m2     { SELECT * FROM pdb_cypher('MERGE (a:IsoMpA2)-[:IsoMpR]->(b:IsoMpB2) RETURN labels(a) AS l'); }
step s1_rep    { SELECT r ->> 'k' AS k FROM pdb_cypher(replace(replace('UNWIND [1, 2, 1, 3, 2] AS i MERGE (a:IsoMpD ^k: i~)-[:IsoMpT]->(b:IsoMpE ^k: i~) RETURN a.k AS k', '^', chr(123)), '~', chr(125))) r; }
step s1_turn   { SET LOCAL plexaridb.merge_path_batch = off; }
step s1_commit { COMMIT; }

session s2
step s2_begin  { BEGIN; }
step s2_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step s2_m1     { SELECT * FROM pdb_cypher('MERGE (a:IsoMpA)-[:IsoMpR]->(b:IsoMpB)-[:IsoMpS]->(c:IsoMpC) RETURN labels(a) AS l'); }
step s2_m2     { SELECT * FROM pdb_cypher('MERGE (a:IsoMpA2)-[:IsoMpR]->(b:IsoMpB2) RETURN labels(a) AS l'); }
step s2_commit { COMMIT; }

session r
step r_check
{
    SELECT node_type, count(*) AS nodes FROM pdb_nodes
     WHERE node_type LIKE 'IsoMp%' GROUP BY 1 ORDER BY 1;
}

# READ COMMITTED: s2 waits for s1's locks, then matches its path.
permutation s1_begin s2_begin s1_m1 s2_m1 s1_commit s2_commit r_check
# REPEATABLE READ: s2 waits, then refuses to create a second path.
permutation s1_rr s2_rr s1_m2 s2_m2 s1_commit s2_commit r_check
# REPEATABLE READ, one session: five rows over three keys leave three paths,
# with the rows written together and each in its turn.
permutation s1_rr s1_rep s1_commit r_check
permutation s1_rr s1_turn s1_rep s1_commit r_check
