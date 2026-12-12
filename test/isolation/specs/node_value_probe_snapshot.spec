# Isolation test: the value probe answers the version the snapshot sees
#
# The id probe answers (n:Label {id: X}) from the base's (value, node id)
# pairs for the hot property id, for the nodes no write has changed since
# the build, and checks the touched nodes (those the delta may change)
# under the reader's view.  It checks only the touched nodes that a value
# map names for X -- a map built from EVERY version written since the
# build, whether or not a given snapshot sees it -- and the touched nodes
# the base's pairs name for X.  This spec holds a REPEATABLE READ snapshot
# while another session moves a node's id twice: the reader must keep
# finding the node by the id its snapshot sees and never by the two ids
# written after it, while a node moved twice BEFORE the snapshot is found
# by its latest id alone; the same reads with plexaridb.scan_hot_id_probe
# off answer the same, and a new snapshot sees the latest.  The braces of a Cypher
# map end a step in the spec lexer, so the probe is a function that builds
# its query with chr().
setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'W223I';
    DELETE FROM pdb_store_hot_properties WHERE node_type = 'W223I';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT g, 'W223I', ARRAY['W223I'], jsonb_build_object('id', g + 2000, 'k', g - 923200)
      FROM generate_series(923201, 923204) g;
    CREATE OR REPLACE FUNCTION w223_probe(pid bigint, probe boolean) RETURNS text
        LANGUAGE plpgsql AS $$
    BEGIN
        IF probe THEN
            SET LOCAL plexaridb.scan_hot_id_probe = on;
        ELSE
            SET LOCAL plexaridb.scan_hot_id_probe = off;
        END IF;
        RETURN coalesce((SELECT string_agg(r->>'k', ',' ORDER BY r->>'k')
                           FROM plexaridb.pdb_cypher('MATCH (n:W223I ' || chr(123) || 'id: '
                                                     || pid || chr(125) || ') RETURN n.k AS k') r),
                        'none');
    END $$;
}
setup
{
    SELECT pdb_store_register_hot_property('id', 'W223I');
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'W223I';
    DELETE FROM pdb_store_hot_properties WHERE node_type = 'W223I';
    DROP FUNCTION IF EXISTS w223_probe(bigint, boolean);
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_begin { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_probe {
    SELECT w223_probe(925201, true) AS a_orig, w223_probe(925301, true) AS a_first,
           w223_probe(925401, true) AS a_second, w223_probe(925202, true) AS b_orig,
           w223_probe(925402, true) AS b_latest, w223_probe(925203, true) AS c_untouched;
}
step s1_rows {
    SELECT w223_probe(925201, false) AS a_orig, w223_probe(925301, false) AS a_first,
           w223_probe(925401, false) AS a_second, w223_probe(925202, false) AS b_orig,
           w223_probe(925402, false) AS b_latest, w223_probe(925203, false) AS c_untouched;
}
step s1_served { SELECT pdb_hot_id_probe_hits() > 0 AS probe_served; }
step s1_commit { COMMIT; }

session s2
step s2_b_twice {
    UPDATE pdb_nodes SET properties = jsonb_build_object('id', 925302, 'k', 2) WHERE node_id = 923202;
    UPDATE pdb_nodes SET properties = jsonb_build_object('id', 925402, 'k', 2) WHERE node_id = 923202;
}
step s2_a_twice {
    UPDATE pdb_nodes SET properties = jsonb_build_object('id', 925301, 'k', 1) WHERE node_id = 923201;
    UPDATE pdb_nodes SET properties = jsonb_build_object('id', 925401, 'k', 1) WHERE node_id = 923201;
}

permutation s2_b_twice s1_begin s1_probe s2_a_twice s1_probe s1_rows s1_served s1_commit s1_probe s1_rows
