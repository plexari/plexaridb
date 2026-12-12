# Every MERGE takes one lock named by its pattern before it looks for it
# (cypher_merge_lock.c): FOR UPDATE locks only rows that exist, so without
# it two transactions both see nothing and both create.  The pattern is
# canonical -- a relationship's endpoints either way round, so ->, <- and
# the undirected form are one lock -- and apoc.merge.node takes the lock
# Cypher's MERGE of the same pattern takes, and so do the batch upserts
# (pdb_merge_upsert: a MERGE on the label and the key per item).  The lock
# is in the extension's own advisory space, with the graph in its tag: a
# user's pg_advisory lock does not block a MERGE, and MERGEs in different
# graphs do not wait for each other.  So is the lock a new edge type's id is
# taken under.  A MERGE over several rows takes its locks in one sorted
# order before the first row, so two statements over the same patterns in
# different orders do not deadlock.
#
# Braces are spelled chr(123)/chr(125): the spec lexer ends a block at a
# literal brace.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type LIKE 'W350%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W350%';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9350001, 'W350A', ARRAY['W350A'], jsonb_build_object('i', 1)),
      (9350002, 'W350A', ARRAY['W350A'], jsonb_build_object('i', 2));
    SELECT pdb_create_graph('w350g')
     WHERE NOT EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w350g');

    -- MERGE of a node with the label and property k, the rows it answered.
    CREATE OR REPLACE FUNCTION w350_merge(label text, k int) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'MERGE (n:' || label || ' ' || chr(123) || 'k: $k' || chr(125) || ') RETURN n',
            jsonb_build_object('k', k))
    $f$;
    -- MERGE <spelling> between the two fixture nodes a (i: 1) and b (i: 2).
    CREATE OR REPLACE FUNCTION w350_merge_rel(spelling text) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'MATCH (a:W350A ' || chr(123) || 'i: 1' || chr(125) || '), '
            || '(b:W350A ' || chr(123) || 'i: 2' || chr(125) || ') MERGE '
            || spelling || ' RETURN r')
    $f$;
    -- The stripe a node pattern's MERGE lock takes, read from pg_locks in a
    -- block that rolls back and so releases it.
    CREATE OR REPLACE FUNCTION w350_stripe(label text, k int) RETURNS int
    LANGUAGE plpgsql AS $f$
    DECLARE s int;
    BEGIN
        BEGIN
            PERFORM pdb_merge_lock_node(ARRAY[label], jsonb_build_object('k', k));
            SELECT objid::int INTO s FROM pg_locks
             WHERE locktype = 'advisory' AND objsubid = 5 AND pid = pg_backend_pid();
            RAISE EXCEPTION 'w350 probe';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        RETURN s;
    END $f$;
    -- Two keys of W350U whose stripes sort y before x.
    DROP TABLE IF EXISTS w350_order;
    CREATE TABLE w350_order (x int, y int);
    DO $f$
    DECLARE x int := 1; y int := 2;
    BEGIN
        WHILE w350_stripe('W350U', x) = 0 LOOP x := x + 1; END LOOP;
        WHILE y = x OR w350_stripe('W350U', y) >= w350_stripe('W350U', x) LOOP
            y := y + 1;
        END LOOP;
        INSERT INTO w350_order VALUES (x, y);
    END $f$;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type LIKE 'W350%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W350%';
    DROP TABLE IF EXISTS w350_order;
    -- The specs share one database: a second graph turns the one-graph
    -- fast paths off for every spec after this one.
    SELECT pdb_drop_graph('w350g');
    DROP FUNCTION IF EXISTS w350_merge(text, int);
    DROP FUNCTION IF EXISTS w350_merge_rel(text);
    DROP FUNCTION IF EXISTS w350_stripe(text, int);
}

session s1
step s1_begin      { BEGIN; }
step s1_merge      { SELECT w350_merge('W350N', 1) AS s1_rows; }
step s1_merge_rel  { SELECT w350_merge_rel('(a)-[r:W350R]->(b)') AS s1_rows; }
step s1_apoc       {
    SELECT count(*) AS s1_rows
    FROM apoc_merge_node(jsonb_build_array('W350N'), jsonb_build_object('k', 1));
}
step s1_user_lock  {
    SELECT pg_advisory_xact_lock(hashtext('W350N' || chr(123) || '"k": 1' || chr(125)));
}
step s1_type_lock  { SELECT pg_advisory_xact_lock(hashtext('pdb_edge_type_id')); }
step s1_merge_x    { SELECT w350_merge('W350U', x) AS s1_rows FROM w350_order; }
step s1_merge_y    { SELECT w350_merge('W350U', y) AS s1_rows FROM w350_order; }
step s1_upsert     {
    SELECT pdb_merge_upsert('W350N', 'k', jsonb_build_array(jsonb_build_object('k', 1)))
           -> 'created' AS s1_created;
}
step s1_commit     { COMMIT; }

session s2
step s2_merge      { SELECT w350_merge('W350N', 1) AS s2_rows; }
step s2_merge_rev  { SELECT w350_merge_rel('(b)<-[r:W350R]-(a)') AS s2_rows; }
step s2_merge_und  { SELECT w350_merge_rel('(a)-[r:W350R]-(b)') AS s2_rows; }
step s2_apoc       {
    SELECT count(*) AS s2_rows
    FROM apoc_merge_node(jsonb_build_array('W350N'), jsonb_build_object('k', 1));
}
step s2_upsert     {
    SELECT pdb_merge_upsert('W350N', 'k',
                            jsonb_build_array(jsonb_build_object('k', 1, 'by', 's2')))
           - 'elapsed_ms' AS s2_upsert;
}
step s2_new_type   { SELECT w350_merge_rel('(a)-[r:W350RNEW]->(b)') AS s2_rows; }
step s2_graph      { SET plexaridb.current_graph = 'w350g'; }
step s2_unwind     {
    SELECT count(*) AS s2_rows
    FROM w350_order,
         LATERAL pdb_cypher('UNWIND $ks AS k MERGE (n:W350U ' || chr(123) || 'k: k'
                            || chr(125) || ') RETURN n',
                            jsonb_build_object('ks', jsonb_build_array(x, y)));
}
step s2_count      {
    RESET plexaridb.current_graph;
    SELECT node_type, count(*) AS nodes, count(DISTINCT graph_id) AS graphs
      FROM pdb_nodes WHERE node_type LIKE 'W350%' AND node_type <> 'W350A'
     GROUP BY node_type ORDER BY node_type;
    SELECT count(*) AS edges FROM pdb_edges WHERE edge_type = 'W350R';
}

# Two sessions MERGE the same missing node: the second waits, then matches.
permutation s1_begin s1_merge s2_merge s1_commit s2_count
# The same missing relationship by -> and by <-: one lock, one edge.
permutation s1_begin s1_merge_rel s2_merge_rev s1_commit s2_count
# ... and by -> and undirected.
permutation s1_begin s1_merge_rel s2_merge_und s1_commit s2_count
# apoc.merge.node waits for Cypher's MERGE of the pattern, and matches it.
permutation s1_begin s1_merge s2_apoc s1_commit s2_count
# ... and Cypher's MERGE for apoc.merge.node's.
permutation s1_begin s1_apoc s2_merge s1_commit s2_count
# Another graph: no wait, a node in each graph.
permutation s1_begin s1_merge s2_graph s2_merge s1_commit s2_count
# Two upserts of one missing key: the second waits, then updates the node
# the first created.
permutation s1_begin s1_upsert s2_upsert s1_commit s2_count
# Cypher's MERGE of the pattern waits for an upsert of its key, and matches.
permutation s1_begin s1_upsert s2_merge s1_commit s2_count
# An ordinary advisory lock on hashtext of the pattern's text blocks nothing.
permutation s1_begin s1_user_lock s2_merge s1_commit s2_count
# Nor does one on hashtext('pdb_edge_type_id'): a new type registers
# without waiting.
permutation s1_begin s1_type_lock s2_new_type s1_commit s2_count
# UNWIND [x, y] takes y's lock first (its stripe sorts first), so it waits
# holding nothing while s1 holds y, and s1 can take x: no deadlock.  Taken
# in row order, s2 would hold x and wait for y while s1 waited for x.
permutation s1_begin s1_merge_y s2_unwind s1_merge_x s1_commit s2_count
