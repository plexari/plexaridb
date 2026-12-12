# Isolation test: schema enforcement changes and node writes from two
# sessions, with transactions held open across the other session's steps.
# The declared node type is iso_schema_person; the inserted node's type,
# IsoSchema, is not declared, so with enforcement on its insert is refused
# with a schema violation.
#
# Turning enforcement on installs triggers on the graph tables, which
# takes a table lock that conflicts with an open insert's:
#
#   - An insert made while enforcement is being turned on waits for that
#     transaction.  If it commits, the insert is refused; if it rolls
#     back, the insert goes through.
#   - Turning enforcement on while another transaction's insert is open
#     waits for that insert to commit; the node is kept, and validation
#     then reports the graph invalid.
#   - Dropping the constraint takes no such lock: an insert made while
#     the drop is uncommitted does not wait and is still refused; after
#     the drop commits the insert goes through.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_type = 'IsoSchema';
    DELETE FROM pdb_schema_constraints WHERE constraint_name LIKE '%iso_schema_%';
}

teardown
{
    -- Disable enforcement before clearing constraints so later specs are
    -- not refused by a leftover enforcement trigger.
    SELECT pdb_enforce_schema(1, false);
    DELETE FROM pdb_schema_constraints WHERE constraint_name LIKE '%iso_schema_%';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoSchema';
}

session s1
# Installing the triggers drops any old ones first; the notices that they
# do not exist yet are not what this spec tests.
setup { SET client_min_messages = warning; }
step s1_create_type {
    SELECT pdb_create_node_type('iso_schema_person',
        jsonb_build_object('required_properties', jsonb_build_array('name'))) ->> 'status' AS status;
}
step s1_begin { BEGIN; }
step s1_enforce {
    SELECT pdb_enforce_schema(1, true) ->> 'status' AS status;
}
step s1_drop_constraint {
    SELECT pdb_drop_schema_constraint('node_type_iso_schema_person_g1') ->> 'status' AS status;
}
step s1_commit { COMMIT; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin { BEGIN; }
step s2_insert_node {
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT 6001, 'IsoSchema', jsonb_build_object('name', 'test_node'), ARRAY['IsoSchema']
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = 6001);
}
step s2_commit { COMMIT; }
step s2_validate {
    SELECT (pdb_validate_graph_schema(1))->>'valid' AS valid;
}
step s2_count {
    SELECT count(*) AS nodes FROM pdb_nodes WHERE node_type = 'IsoSchema';
}

# The insert waits for the enforcing transaction, then is refused.
permutation s1_create_type s1_begin s1_enforce s2_insert_node s1_commit s2_count

# The enforcing transaction rolls back: the waiting insert goes through.
permutation s1_create_type s1_begin s1_enforce s2_insert_node s1_rollback s2_count

# Enforcement waits for the open insert; the node is kept and the graph
# fails validation.
permutation s1_create_type s2_begin s2_insert_node s1_enforce s2_commit s2_validate s2_count

# An uncommitted constraint drop still refuses the insert; once it
# commits, the insert goes through.
permutation s1_create_type s1_enforce s1_begin s1_drop_constraint s2_insert_node s1_commit s2_insert_node s2_count
