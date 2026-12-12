# Isolation test: registering new relationship types without a shared lock
#
# A registration takes its registrant's lock (the tenant, or the role) and
# reserves an id without waiting on another's: two tenants registering new
# types never wait on each other; two sessions of one tenant take turns.
# Two registrations of one new NAME wait on its unique index: under READ
# COMMITTED the second takes the first's id, under REPEATABLE READ it fails
# to serialize.  An id reserved by a registration that rolls back is the
# next registration's, below ids committed meanwhile.  Two tenants
# registering two names in opposite orders deadlock, and one is let go.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'IsoRl%';
}

teardown
{
    DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'IsoRl%';
}

session a
setup           { SET plexaridb.tenant_id = 'rl_a'; }
step a_begin    { BEGIN; }
step a_reg1     { SELECT pdb_edge_type_id('IsoRlA1') IS NOT NULL AS registered; }
step a_reg_s    { SELECT pdb_edge_type_id('IsoRlShared') IS NOT NULL AS registered; }
step a_hole1    { SELECT pdb_edge_type_id('IsoRlHole1') IS NOT NULL AS registered; }
step a_hole2    { SELECT pdb_edge_type_id('IsoRlHole2') IS NOT NULL AS registered; }
step a_x        { SELECT pdb_edge_type_id('IsoRlX') IS NOT NULL AS registered; }
step a_y        { SELECT pdb_edge_type_id('IsoRlY') IS NOT NULL AS registered; }
step a_commit   { COMMIT; }
step a_rollback { ROLLBACK; }

session a2
setup           { SET plexaridb.tenant_id = 'rl_a'; }
step a2_reg     { SELECT pdb_edge_type_id('IsoRlA2') IS NOT NULL AS registered; }

session b
setup           { SET plexaridb.tenant_id = 'rl_b'; }
step b_begin    { BEGIN; }
step b_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step b_reg1     { SELECT pdb_edge_type_id('IsoRlB1') IS NOT NULL AS registered; }
step b_reg_s    { SELECT pdb_edge_type_id('IsoRlShared') IS NOT NULL AS registered; }
step b_above    { SELECT pdb_edge_type_id('IsoRlAbove') IS NOT NULL AS registered; }
step b_after    { SELECT pdb_edge_type_id('IsoRlAfter') IS NOT NULL AS registered; }
step b_x        { SELECT pdb_edge_type_id('IsoRlX') IS NOT NULL AS registered; }
step b_y        { SELECT pdb_edge_type_id('IsoRlY') IS NOT NULL AS registered; }
step b_commit   { COMMIT; }

session r
step r_shared   { SELECT count(*) AS shared_rows FROM pdb_edge_type_counts WHERE edge_type = 'IsoRlShared'; }
step r_hole
{
    SELECT (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'IsoRlAfter')
         < (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'IsoRlAbove')
           AS rolled_back_id_reused;
}

# Two tenants: b registers while a holds an open registration, and does not wait.
permutation a_begin a_reg1 b_reg1 a_commit
# One tenant: its second session waits for the first.
permutation a_begin a_reg1 a2_reg a_commit
# One new name, two tenants, READ COMMITTED: b waits, then takes a's id.
permutation a_begin a_reg_s b_reg_s a_commit r_shared
# One new name, REPEATABLE READ: b waits, then fails to serialize.
permutation b_rr a_begin a_reg_s b_reg_s a_commit b_commit r_shared
# a reserves two ids and rolls back after b registered above them: the
# next registration takes the lowest of a's.
permutation a_begin a_hole1 a_hole2 b_above a_rollback b_after r_hole
# Two names in opposite orders: a deadlock, one let go.
permutation a_begin b_begin a_x b_y a_y b_x a_commit b_commit
