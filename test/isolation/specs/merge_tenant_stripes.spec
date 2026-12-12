# Isolation test: MERGE's locks under plexaridb.tenant_id
#
# A tenant's MERGE matches and creates only nodes tagged for the tenant, so
# two tenants' MERGEs of one pattern never need each other's lock: one
# tenant holding the pattern's lock does not hold up another.  A session
# with no tenant matches every tenant's nodes, so it still waits for a
# tenant's MERGE, and two sessions of one tenant still wait for each other.
#
# Under REPEATABLE READ a MERGE refuses to create what a transaction its
# snapshot cannot see created first: the tenant's own or an unscoped
# session's creation -- never another tenant's, which it could not match.
#
# Each permutation MERGEs a label of its own.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoMt%';
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoMt%';
}

session a1
setup          { SET plexaridb.tenant_id = 'mt_a'; }
step a1_begin  { BEGIN; }
step a1_m1     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt1) RETURN labels(n) AS l'); }
step a1_m2     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt2) RETURN labels(n) AS l'); }
step a1_m3     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt3) RETURN labels(n) AS l'); }
step a1_m4     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt4) RETURN labels(n) AS l'); }
step a1_m5     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt5) RETURN labels(n) AS l'); }
step a1_commit { COMMIT; }

session a2
setup          { SET plexaridb.tenant_id = 'mt_a'; }
step a2_begin  { BEGIN; }
step a2_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step a2_m3     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt3) RETURN labels(n) AS l'); }
step a2_m4     { SELECT * FROM pdb_cypher('MERGE (n:IsoMt4) RETURN labels(n) AS l'); }
step a2_commit { COMMIT; }

session b
setup          { SET plexaridb.tenant_id = 'mt_b'; }
step b_begin   { BEGIN; }
step b_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step b_m1      { SELECT * FROM pdb_cypher('MERGE (n:IsoMt1) RETURN labels(n) AS l'); }
step b_m4      { SELECT * FROM pdb_cypher('MERGE (n:IsoMt4) RETURN labels(n) AS l'); }
step b_commit  { COMMIT; }

session u
step u_begin   { BEGIN; }
step u_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step u_m2      { SELECT * FROM pdb_cypher('MERGE (n:IsoMt2) RETURN labels(n) AS l'); }
step u_m5      { SELECT * FROM pdb_cypher('MERGE (n:IsoMt5) RETURN labels(n) AS l'); }
step u_commit  { COMMIT; }
# Each label's nodes, by the tenant that holds them.
step u_check
{
    SELECT node_type, coalesce(properties->>'tenant_id', '-') AS tenant, count(*) AS nodes
      FROM pdb_nodes WHERE node_type LIKE 'IsoMt%'
     GROUP BY 1, 2 ORDER BY 1, 2;
}

# Two tenants, one pattern: b does not wait for a; each has its node.
permutation a1_begin b_begin a1_m1 b_m1 b_commit a1_commit u_check
# A tenant and an unscoped session: the unscoped MERGE waits for the
# tenant's, then matches its node.
permutation a1_begin u_begin a1_m2 u_m2 a1_commit u_commit u_check
# Two sessions of one tenant: the second waits, then matches.
permutation a1_begin a2_begin a1_m3 a2_m3 a1_commit a2_commit u_check
# REPEATABLE READ: a2 and b took their snapshots before a1 created (in a
# transaction of its own).  a2 (the same tenant) refuses to create; b (another tenant)
# creates its own.
permutation a2_rr b_rr a1_m4 a2_m4 a2_commit b_m4 b_commit u_check
# REPEATABLE READ: an unscoped session refuses to create what a tenant
# created after its snapshot.
permutation u_rr a1_m5 u_m5 u_commit u_check
