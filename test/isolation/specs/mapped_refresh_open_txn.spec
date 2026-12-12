# Isolation test: a refresh leaves a transaction still open for the next one
#
# A change-log row is applied once, by the refresh whose snapshot sees it.  A
# row of a transaction still open is not seen, so the refresh does not mark it,
# and the next refresh takes it, whatever its place in the log.  A cursor over
# the log's sequence would lose it: the refresh would move past the row of
# the open transaction, which then commits behind the cursor.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages TO warning;
    DROP TABLE IF EXISTS iso_arf_people;
    CREATE TABLE iso_arf_people (id INT PRIMARY KEY, name TEXT NOT NULL);
    INSERT INTO iso_arf_people VALUES (1, 'a');
    SELECT pdb_mapped_graph_create('iso_arf', 'iso_arf_people', 'id');
    SELECT pdb_mapped_graph_install_triggers('iso_arf');
}

setup
{
    DROP TABLE IF EXISTS public.iso_tpg_people;
    CREATE TABLE public.iso_tpg_people (id INT PRIMARY KEY, name TEXT NOT NULL);
    INSERT INTO public.iso_tpg_people VALUES (1, 'old');
    SELECT nodes_synced FROM pdb_mapped_graph_create_topology('iso_tpg', 'public.iso_tpg_people', ARRAY['id'], 'IsoTpg');
}

teardown
{
    SET client_min_messages TO warning;
    SELECT pdb_mapped_graph_uninstall_triggers('iso_arf');
    SELECT pdb_mapped_graph_drop('iso_arf');
    DROP TABLE IF EXISTS iso_arf_people;
    SELECT pdb_mapped_graph_drop('iso_tpg');
    DROP TABLE IF EXISTS public.iso_tpg_people;
}

session s1
step s1_begin  { BEGIN; }
step s1_first  { INSERT INTO iso_arf_people VALUES (2, 'open'); }
step s1_commit { COMMIT; }
step s1_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_value
{
    SELECT properties ->> 'name' AS name FROM pdb_nodes WHERE node_type = 'IsoTpg';
}

session s2
step s2_rename  { UPDATE public.iso_tpg_people SET name = 'new' WHERE id = 1; }
step s2_later  { INSERT INTO iso_arf_people VALUES (3, 'later'); }
step s2_refresh { SELECT source_table, changes_processed FROM pdb_mapped_graph_refresh_incremental('iso_arf'); }
step s2_nodes
{
    SELECT string_agg(m.source_pk[1], ',' ORDER BY m.source_pk[1]) AS synced
    FROM pdb_mapped_node_map m
    WHERE m.source_table = 'iso_arf_people' AND m.deleted_at IS NULL;
}

# The open transaction's row precedes the later one in the log.  The refresh
# applies 3, leaves 2, and the next refresh takes 2.
permutation s1_begin s1_first s2_later s2_refresh s2_nodes s1_commit s2_nodes s2_refresh s2_nodes

# A topology graph's value is read from the source under the reader's snapshot:
# a transaction that began before the update keeps the old value, and a new
# statement after its end sees the new one.
permutation s1_rr s1_value s2_rename s1_value s1_commit s1_value
