# Isolation test: the delta view's index survives a buffer another session
# grows.
#
# graph_store_delta_view_open caches its index by a key that includes the
# shared buffer's entry count.  Under sustained writes the count moves
# between any two opens, and a key read through the access method opens a
# view per ROW, so a rebuild on every count change would copy and sort the
# whole buffer once per row -- a cliff under a read-write mix.
#
# So an index whose only change of key is a grown count is reused for
# a snapshot with the same visibility as the one it was built under.  An
# entry published since the build belongs to a transaction that committed
# after that snapshot was taken, which the snapshot cannot see; (xmin, xmax,
# in-progress count, command id) equal means no commit came between.
#
# s1 reads under REPEATABLE READ, s2 commits an edge and a node between the
# reads: the second read reuses the index (builds stay 1, reuses move) and
# answers the same rows; a new snapshot after the commit rebuilds once and
# sees the new node.  The counters are session-local and start at 0 in s1.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922200 AND 922299;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922200 AND 922299;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoViewReuse', ARRAY['IsoViewReuse'],
           jsonb_build_object('id', i, 'name', 'n' || (i - 922200))
    FROM generate_series(922201, 922205) i;
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
setup
{
    -- Delta rows, so the reads below go through the view.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922201, 922201, 922202, 'iso_view_reuse'),
           (922202, 922202, 922203, 'iso_view_reuse');
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922200 AND 922299;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922200 AND 922299;
    COMMIT;
    -- The build's result reports whether nodes remain in the database, which
    -- depends on what else the run holds; only that it ran is this spec's.
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_begin { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_read {
    SELECT string_agg(r->>'name', ',' ORDER BY r->>'name') AS names
    FROM pdb_cypher('MATCH (n:IsoViewReuse) RETURN n.name AS name') r;
    SELECT pdb_delta_index_builds() AS builds;
}
# The same snapshot after s2's commit: the buffer grew, the index is reused,
# the rows are the snapshot's.
step s1_read_again {
    SELECT string_agg(r->>'name', ',' ORDER BY r->>'name') AS names
    FROM pdb_cypher('MATCH (n:IsoViewReuse) RETURN n.name AS name') r;
    SELECT pdb_delta_index_builds() AS builds, pdb_delta_index_reuses() > 0 AS reused;
}
step s1_commit { COMMIT; }
# A new snapshot: one rebuild, and the node s2 added is there.
step s1_read_new {
    SELECT string_agg(r->>'name', ',' ORDER BY r->>'name') AS names
    FROM pdb_cypher('MATCH (n:IsoViewReuse) RETURN n.name AS name') r;
    -- A new snapshot after the commit gets a fresh view: a build, or the
    -- cached one extended over the new entries; which depends on what the
    -- earlier index filtered.
    SELECT pdb_delta_index_builds() + pdb_delta_index_extends() AS builds_or_extends;
}

session s2
step s2_write {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (922206, 'IsoViewReuse', ARRAY['IsoViewReuse'],
            jsonb_build_object('id', 922206, 'name', 'n6'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922203, 922203, 922206, 'iso_view_reuse');
}

permutation s1_begin s1_read s2_write s1_read_again s1_commit s1_read_new
