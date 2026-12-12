# Isolation test: a transaction that uses the graph store holds the store
# identity table's lock until it ends.
#
# A backend keeps its database's store identity across transactions.  If
# another session dropped and created the extension again while this
# backend's transaction ran, the backend could go on stamping new store
# files with the old identity, under an identity WAL record written after
# the new store's files, and replaying that record after a crash would
# remove them.  So every transaction that uses the store takes the
# identity table's ACCESS SHARE lock and keeps it: DROP EXTENSION, which
# needs the table exclusively, waits for the transaction to end, and the
# lock's acquisition in the next transaction reads the identity again.
# DROP EXTENSION itself is the TAP test's to run (066_store_identity.pl,
# in a cluster of its own); here an ACCESS EXCLUSIVE lock on the table
# stands for it.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
}

session s1
step s1_begin      { BEGIN; }
step s1_plain      { SELECT 1 AS plain; }
step s1_use_store  { SELECT count(*) AS read_store FROM plexaridb.pdb_nodes WHERE node_type = 'IsoIdentityLock'; }
step s1_commit     { COMMIT; }

session s2
step s2_lock       { BEGIN; LOCK TABLE plexaridb.pdb_store_identity IN ACCESS EXCLUSIVE MODE; }
step s2_commit     { COMMIT; }

# The store used: the exclusive lock waits for s1's COMMIT.
permutation s1_begin s1_use_store s2_lock s1_commit s2_commit

# No store use: nothing holds the table, and the lock is granted at once.
permutation s1_begin s1_plain s2_lock s2_commit s1_commit
