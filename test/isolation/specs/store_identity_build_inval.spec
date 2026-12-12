# Isolation test: a build completes when the store identity table's
# relcache entry is invalidated while the build holds its build lock.
#
# A backend caches its database's store identity, and a build stamps the
# base it writes with that identity.  The build holds its build lock, a
# lightweight lock, from early on, and the catalog cannot be read under
# one, so the identity cannot be read again mid-build.  An invalidation of
# the identity table's relcache entry reaches the backend at its next
# heavyweight lock, inside the build: autovacuum's statistics update of
# the table sends one, so does an ALTER TABLE that does not wait for the
# transaction, and so does the full reset a backend that fell behind on
# invalidations receives.  While the transaction holds the identity table's
# lock no other session can change the identity, so the build must go on
# with the one it has and write its base.
#
# s1 stops at plexaridb.debug_store_pause = build_lock, holding the build
# lock, until s2 releases the advisory lock that point waits for.  Before
# that, s2's ALTER TABLE ... SET, which takes SHARE UPDATE EXCLUSIVE and so
# does not wait for s1's ACCESS SHARE, sends the invalidation; s1 reads it
# at its first lock after the pause.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
}

setup
{
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (926101, 'IsoIdentityInval', ARRAY['IsoIdentityInval'], jsonb_build_object());
}

teardown
{
    DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'IsoIdentityInval';
    ALTER TABLE plexaridb.pdb_store_identity RESET (autovacuum_enabled);
}

session s1
step s1_begin      { BEGIN; SET LOCAL plexaridb.debug_store_pause = 'build_lock'; }
step s1_use_store  { SELECT count(*) AS read_store FROM plexaridb.pdb_nodes WHERE node_type = 'IsoIdentityInval'; }
step s1_build
{
    SELECT plexaridb.pdb_graph_store_build() AS built;  -- bare-build: the build under the invalidation is this spec's subject
}
step s1_commit     { COMMIT; }

session s2
step s2_hold       { SELECT pg_advisory_lock(x'5044425041555345'::bigint + 8) IS NOT NULL AS held; }
step s2_inval      { ALTER TABLE plexaridb.pdb_store_identity SET (autovacuum_enabled = off); }
step s2_release    { SELECT pg_advisory_unlock(x'5044425041555345'::bigint + 8) AS released; }

# The build waits at the pause holding its build lock; the invalidation is
# sent, the pause released, and the build writes its base: built is true.
permutation s2_hold s1_begin s1_use_store s1_build s2_inval s2_release s1_commit
