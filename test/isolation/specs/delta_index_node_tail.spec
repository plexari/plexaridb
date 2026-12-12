# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Isolation test: a held index and the node entries past its sorted positions.
#
# The delta view's index keeps its node entries' positions sorted by node
# in two runs, and reads the newest entries in place until there are more
# than a reader should walk; a merge then sorts them into the later run,
# and the later run into the sorted one once it is long.  A view opened
# while a cursor holds the index takes a clone, which shares the sorted run
# with the index it came from and copies the later one.  So the merge that
# writes the sorted run, under the clone, writes a copy: the cursor goes on
# reading the array it held.
#
# s1's cursor reads nodes by key and holds the index.  s2 commits one
# node's new version (read in place by s1's next statement) and then
# seventy in one statement (more than a reader walks, so s1's next
# statement sorts them into its later run).  s2_fold commits forty-five
# hundred more, past what the later run keeps, so s1's next statement
# merges it into its own copy of the sorted run; the version committed
# after that is read in place again, over all three.  Each statement of s1
# reads what was committed before it; the cursor's rest is the rows of the
# snapshot it was declared under.  The counters are this session's,
# printed as what moved since s1_mark.
#
# With plexaridb.delta_index_tail off every entry is merged as it arrives,
# so the first clone already writes a copy.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922501 AND 922600;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoNodeTail', ARRAY['IsoNodeTail'], jsonb_build_object('v', 0)
    FROM generate_series(922501, 922600) i;
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922501 AND 922600;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { SET enable_seqscan = off; SET enable_bitmapscan = off; }
step s1_off     { SET plexaridb.delta_index_tail = off; }
step s1_on      { RESET plexaridb.delta_index_tail; }
step s1_rc      { BEGIN ISOLATION LEVEL READ COMMITTED; }
step s1_mark    {
    SELECT set_config('iso.merges', node_merges::text, false) IS NOT NULL
       AND set_config('iso.clones', index_clones::text, false) IS NOT NULL AS marked
    FROM pdb_delta_read_stats();
}
step s1_read    {
    SELECT count(*) AS nodes, sum((properties ->> 'v')::int) AS total
    FROM pdb_nodes WHERE node_id BETWEEN 922501 AND 922600;
    SELECT properties ->> 'v' AS v_922503 FROM pdb_nodes WHERE node_id = 922503;
    SELECT node_merges - current_setting('iso.merges')::bigint AS merges,
           index_clones - current_setting('iso.clones')::bigint AS clones
    FROM pdb_delta_read_stats();
}
step s1_cursor  {
    DECLARE c CURSOR FOR SELECT node_id, properties ->> 'v' AS v FROM pdb_nodes
     WHERE node_id BETWEEN 922501 AND 922505 ORDER BY node_id;
    FETCH 1 FROM c;
}
step s1_rest    { FETCH ALL FROM c; CLOSE c; }
step s1_commit  { COMMIT; }

session s2
step s2_one     {
    UPDATE pdb_nodes SET properties = jsonb_build_object('v', (properties ->> 'v')::int + 1)
     WHERE node_id = 922503;
}
step s2_many    {
    UPDATE pdb_nodes SET properties = jsonb_build_object('v', (properties ->> 'v')::int + 10)
     WHERE node_id BETWEEN 922502 AND 922571;
}
step s2_fold    {
    DO $$
    BEGIN
        FOR i IN 1..45 LOOP
            UPDATE pdb_nodes SET properties = jsonb_build_object('v', (properties ->> 'v')::int + 100)
             WHERE node_id BETWEEN 922501 AND 922600;
        END LOOP;
    END $$;
}
step s2_drop    { DELETE FROM pdb_nodes WHERE node_id BETWEEN 922531 AND 922600; }

# One entry read in place beside the held index, then a merge into a copy.
permutation s1_rc s1_mark s1_read s1_cursor s2_one s1_read s2_many s1_read s1_rest s1_commit s1_read
# The entries merged first, then one more in place, all under the holder.
permutation s1_rc s1_mark s1_read s1_cursor s2_many s1_read s2_one s1_read s1_rest s1_commit s1_read
# Off: the one entry is merged at once, into a copy.
permutation s1_off s1_rc s1_mark s1_read s1_cursor s2_one s1_read s2_many s1_read s1_rest s1_commit s1_read s1_on
# The later run merged into a copy of the sorted one under the holder, and a
# version after it read in place.
permutation s1_rc s1_mark s1_read s1_cursor s2_many s1_read s2_fold s1_read s2_one s1_read s1_rest s1_commit s1_read
# The sorted run's last node deleted by an entry of the later run: the walk
# of its entries goes on from the sorted run's end to its place in the later
# run, and the node is gone.
permutation s1_rc s1_mark s1_read s1_cursor s2_many s1_read s2_fold s1_read s2_drop s1_read s1_rest s1_commit s1_read
