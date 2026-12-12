# Isolation test: TRUNCATE pdb_nodes waits for a reader of the relationships alone
#
# TRUNCATE pdb_nodes empties the graph store, relationships included.  On
# heap tables the relationships' foreign key would make that a TRUNCATE ...
# CASCADE, which locks the relationship tables too, so a transaction
# reading them either finishes first or waits for the TRUNCATE.  The store
# has no foreign key, so the TRUNCATE locks the relationship tables itself,
# as CASCADE would, in CASCADE's order -- before the tables that hang off
# the nodes (pdb_edge_scope among them), so a reader of the relationships
# that goes on to their scope rows waits for nothing the TRUNCATE holds,
# finishes, and lets it go on.  Without that lock a transaction reading
# only the relationships would go on while the store was emptied under it.
#
# A reader that takes no lock on the store's tables (the label probe) and
# holds its base across the TRUNCATE cannot extend that base by the changes
# after it -- ids reused among them -- and refuses as a serialization
# failure; so does a parallel leader that would name that base for its
# workers.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926700 AND 926799
                             OR to_node BETWEEN 926700 AND 926799;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926700 AND 926799;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTruncReaders', ARRAY['IsoTruncReaders'] FROM generate_series(926701, 926703) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type, properties)
    VALUES (926701, 926702, 'ISO_TRUNC_READERS', jsonb_build_object('iso_trunc_readers', 1)),
           (926702, 926703, 'ISO_TRUNC_READERS', jsonb_build_object('iso_trunc_readers', 2));
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
# A change after the base: it lives only in the delta and the journal.
setup
{
    INSERT INTO pdb_edges (from_node, to_node, edge_type, properties)
    VALUES (926703, 926701, 'ISO_TRUNC_READERS', jsonb_build_object('iso_trunc_readers', 3));
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926700 AND 926799
                             OR to_node BETWEEN 926700 AND 926799;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926700 AND 926799;
    COMMIT;
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session reader
step r_begin    { BEGIN ISOLATION LEVEL READ COMMITTED; }
step r_edges    { SELECT count(*) AS edges FROM pdb_edges_topology
                  WHERE from_node BETWEEN 926700 AND 926799; }
step r_payload  { SELECT count(*) AS payloads FROM pdb_edge_payload
                  WHERE properties ? 'iso_trunc_readers'; }
step r_scope    { SELECT count(*) AS scoped FROM pdb_edge_scope; }
step r_label    { SELECT pdb_node_has_label(926701, 'IsoTruncReaders') AS old_label,
                         pdb_node_has_label(926701, 'IsoTruncReused') AS new_label,
                         pdb_node_has_label(926702, 'IsoTruncReaders') AS truncated; }
# Only a worker reads: the leader would hand it the base from before the
# TRUNCATE, and the worker could not tell.
step r_parallel {
    SET LOCAL debug_parallel_query = on;
    SET LOCAL parallel_leader_participation = off;
    SELECT count(*) AS parallel_count FROM pdb_nodes WHERE node_id BETWEEN 926700 AND 926799;
}
step r_commit   { COMMIT; }

session truncater
step t_build    { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step t_truncate { TRUNCATE pdb_nodes; }
step t_reuse    { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                  VALUES (926701, 'IsoTruncReused', ARRAY['IsoTruncReused']); }

# The relationships alone: 3 and 3 while the TRUNCATE waits, then 0.
permutation r_begin r_edges t_truncate r_edges r_commit r_edges
# Their properties alone: the same.
permutation r_begin r_payload t_truncate r_payload r_commit r_payload
# The relationships, then their scope rows: no deadlock.
permutation r_begin r_edges t_truncate r_scope r_commit r_edges
# The label probe holds its base across the TRUNCATE and a reused id.
permutation r_begin r_label t_truncate t_reuse r_label r_commit r_label
# The same base, named by a parallel leader for its workers: refused too.
# A build before the TRUNCATE keeps that base openable for the workers (a
# transaction that may run a parallel plan registers the base it pinned).
permutation r_begin r_label t_build t_truncate t_reuse r_parallel r_commit r_edges
