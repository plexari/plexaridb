# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Isolation test: a held index and the edge orders' sorted runs.
#
# The delta view's index keeps its edge entries' positions by owner and by
# edge id, and its property versions' by edge id, each as a sorted run and
# a short later run.  A view opened while a cursor holds the index takes a
# clone, and the clone shares the sorted runs with the index it came from
# and copies only the later ones.  So appending entries to the clone leaves
# the cursor's runs alone, and the merge that writes a sorted run, under the
# clone, writes a copy: the cursor goes on reading the array it held.
#
# s1's cursor reads one owner's edges and holds the index.  s2 commits one
# edge (the clone's later runs take it, the sorted runs still shared) and
# then more in one statement than a later run holds (s1's next statement
# merges, into its own copies).  Each statement of s1 reads what was
# committed before it, by owner, by edge id and with the properties; the
# cursor's rest is the rows of the snapshot it was declared under.  The
# counters are this session's, printed as what moved since s1_mark.
#
# With plexaridb.delta_index_tail off every entry is merged as it arrives,
# so the first clone already writes copies.
#
# A copy made by a merge has room to grow, so the next merge into it fits
# without moving it: the last permutation holds such an index with a second
# cursor and merges again under a clone of it.  The second cursor's query
# scans the highest owner's edges once per row it returns, and the scan
# after the merge counts what the scan before it did.
#
# The owner order is brought up to date by the statement that reads by
# owner, not when entries are appended.  In the last permutation both orders
# have a sorted run when s2 commits its larger statement, and s1 then reads
# edges by id: appending merges the edge order and leaves the owner order
# behind.  The read by owner that follows merges the owner order (one
# merge more) and counts every edge of its owner.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 92400000 AND 92499999;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922801 AND 922810;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoEdgeTail', ARRAY['IsoEdgeTail'], jsonb_build_object()
    FROM generate_series(922801, 922810) i;
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
setup
{
    -- Delta rows of every owner, so the index has sorted runs to share.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT 92400000 + i, 922801 + i % 10, 922801 + (i + 1) % 10, 'iso_edge_tail',
           jsonb_build_object('w', i)
    FROM generate_series(1, 40) i;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 92400000 AND 92499999;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922801 AND 922810;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { SET enable_seqscan = off; SET enable_bitmapscan = off; }
step s1_off     { SET plexaridb.delta_index_tail = off; }
step s1_on      { RESET plexaridb.delta_index_tail; }
step s1_rc      { BEGIN ISOLATION LEVEL READ COMMITTED; }
step s1_mark    {
    SELECT set_config('iso.merges', position_merges::text, false) IS NOT NULL
       AND set_config('iso.clones', index_clones::text, false) IS NOT NULL AS marked
    FROM pdb_delta_read_stats();
}
step s1_read    {
    SELECT count(*) AS edges, sum((properties ->> 'w')::int) AS total
    FROM pdb_edges WHERE from_node = 922803;
    SELECT count(*) AS into_4 FROM pdb_edges WHERE to_node = 922804;
    SELECT from_node, properties ->> 'w' AS w FROM pdb_edges
     WHERE edge_id IN (92400012, 92410003, 92490000) ORDER BY edge_id;
    SELECT position_merges - current_setting('iso.merges')::bigint AS merges,
           index_clones - current_setting('iso.clones')::bigint AS clones
    FROM pdb_delta_read_stats();
}
step s1_ids     {
    SELECT from_node, properties ->> 'w' AS w FROM pdb_edges
     WHERE edge_id IN (92400012, 92410003, 92414200) ORDER BY edge_id;
    SELECT position_merges - current_setting('iso.merges')::bigint AS merges
    FROM pdb_delta_read_stats();
}
step s1_owner   {
    SELECT count(*) AS edges, sum((properties ->> 'w')::int) AS total
    FROM pdb_edges WHERE from_node = 922803;
    SELECT position_merges - current_setting('iso.merges')::bigint AS merges
    FROM pdb_delta_read_stats();
}
step s1_cursor  {
    DECLARE c CURSOR FOR SELECT edge_id, properties ->> 'w' AS w FROM pdb_edges
     WHERE from_node = 922803 ORDER BY edge_id;
    FETCH 1 FROM c;
}
step s1_rest    { FETCH ALL FROM c; CLOSE c; }
step s1_hold2   {
    DECLARE c2 CURSOR FOR
     SELECT g, (SELECT count(*) FROM pdb_edges WHERE from_node = 922810 AND g = g) AS edges
     FROM generate_series(1, 2) g;
    FETCH 1 FROM c2;
}
step s1_again2  { FETCH 1 FROM c2; CLOSE c2; }
step s1_commit  { COMMIT; }

session s2
step s2_one     {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (92490000, 922803, 922804, 'iso_edge_tail', jsonb_build_object('w', 1000));
}
step s2_many    {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT 92410000 + i, 922801 + i % 10, 922801 + (i + 1) % 10, 'iso_edge_tail',
           jsonb_build_object('w', 1)
    FROM generate_series(1, 4200) i;
}
step s2_big     {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT 92420000 + i, 922801 + i % 10, 922801 + (i + 1) % 10, 'iso_edge_tail',
           jsonb_build_object('w', 1)
    FROM generate_series(1, 14560) i;
}
step s2_more    {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT 92450000 + i, 922801 + i % 10, 922801 + (i + 1) % 10, 'iso_edge_tail',
           jsonb_build_object('w', 1)
    FROM generate_series(1, 2100) i;
}

# One edge in the later runs beside the held index, then a merge into copies.
permutation s1_rc s1_mark s1_read s1_cursor s2_one s1_read s2_many s1_read s1_rest s1_commit s1_read
# The entries merged first, then one more in the later runs, all under the holder.
permutation s1_rc s1_mark s1_read s1_cursor s2_many s1_read s2_one s1_read s1_rest s1_commit s1_read
# Off: the one edge is merged at once, into copies.
permutation s1_off s1_rc s1_mark s1_read s1_cursor s2_one s1_read s2_many s1_read s1_rest s1_commit s1_read s1_on
# A merge into a shared run that has the room: a copy still, under the second holder.
permutation s1_rc s1_mark s1_cursor s2_big s1_read s1_hold2 s2_more s1_read s1_again2 s1_rest s1_commit s1_read
# The owner order waits for its reader: the edge merge alone, then the owner's.
permutation s1_rc s1_mark s1_read s2_many s1_read s2_big s1_ids s1_owner s1_commit s1_owner
