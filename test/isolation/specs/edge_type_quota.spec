# Isolation test: the relationship-type quota under REPEATABLE READ
#
# A registration counts its registrant's types under the latest snapshot,
# holding the registration lock, so two REPEATABLE READ writers of one
# tenant cannot both take the last place of its quota: the second waits for
# the lock, then counts the first's committed type and is refused.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'IsoEtq%';
}

teardown
{
    DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'IsoEtq%';
}

session s1
setup          { SET plexaridb.tenant_id = 'iso_etq'; SET plexaridb.edge_type_quota = 1; }
step s1_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step s1_reg    { SELECT pdb_edge_type_id('IsoEtqA') IS NOT NULL AS registered; }
step s1_commit { COMMIT; }

session s2
setup          { SET plexaridb.tenant_id = 'iso_etq'; SET plexaridb.edge_type_quota = 1; }
step s2_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step s2_reg    { SELECT pdb_edge_type_id('IsoEtqB') IS NOT NULL AS registered; }
step s2_commit { COMMIT; }

session r
step r_check
{
    SELECT edge_type, registered_tenant, registered_role FROM pdb_edge_types
     WHERE edge_type LIKE 'IsoEtq%' ORDER BY edge_type;
}

# Both took their snapshots first; s2 waits for s1's lock, then is refused.
permutation s1_rr s2_rr s1_reg s2_reg s1_commit s2_commit r_check
