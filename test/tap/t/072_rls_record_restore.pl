# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use File::Temp qw(tempdir);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# Row security across pg_dump: the record and its lock.
#
# pg_dump writes no policy, no row-security switch and no trigger for an
# extension's own tables, so a database confined by pdb_enable_rls and
# user isolation restores without that confinement.  What it does carry is
# pdb_rls_record, the extension's marked table, which holds what each
# feature set up.  So the restored database is locked: every role but a
# superuser is refused the graph until a superuser runs pdb_rls_reapply().
# After that, the policies, the row-security switches and the triggers on
# the graph tables are the source's, and a tenant reads what it read in
# the source: PostgreSQL's own catalog and answers are the reference.
#
# Each dump format is restored into a database of its own.  A restore that
# leaves the record's data out carries no lock, as the backups page says.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('rls_record_restore');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;

$node->safe_psql('postgres', q{
    CREATE ROLE tap_tenant_a LOGIN;
    CREATE ROLE tap_tenant_b LOGIN;
    ALTER ROLE tap_tenant_a SET plexaridb.tenant_id = 't1';
    CREATE DATABASE src;
});
# The graph's rows, which the dump carries through pdb_graph_dump.
my $rows = q{
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (1, 'P', ARRAY['P'], '{"tenant_id": "t1", "n": 1}'),
        (2, 'P', ARRAY['P'], '{"tenant_id": "t1", "n": 2}'),
        (3, 'P', ARRAY['P'], '{"tenant_id": "t2", "n": 3}');
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (101, 1, 2, 'K'), (102, 2, 3, 'K');
};
$node->safe_psql('src', 'CREATE EXTENSION plexaridb');
$node->safe_psql('src', $rows);
$node->safe_psql('src', q{
    SET search_path = plexaridb, public;
    SET client_min_messages = warning;
    SELECT pdb_enable_rls(enforce_tenant := true, revoke_aux := true);
    SELECT pdb_enable_user_isolation(true);
    SELECT pdb_grant_tenant_access('tap_tenant_a');
    SELECT pdb_grant_tenant_access('tap_tenant_b');
});

# What the catalog holds on the graph tables, and what a tenant reads.
my $policies = q{SELECT string_agg(tablename || '/' || policyname || '/' || cmd || '/' || permissive,
                                   ',' ORDER BY tablename, policyname)
                   FROM pg_policies WHERE schemaname = 'plexaridb'};
my $flags = q{SELECT string_agg(relname || '=' || relrowsecurity || relforcerowsecurity, ',' ORDER BY relname)
                FROM pg_class WHERE relnamespace = 'plexaridb'::regnamespace AND relkind = 'r'};
my $triggers = q{SELECT string_agg(c.relname || '/' || t.tgname || '/' || t.tgenabled::text, ',' ORDER BY 1)
                   FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
                  WHERE c.relnamespace = 'plexaridb'::regnamespace AND NOT t.tgisinternal};
# The tenant logs in, and its role's setting names its tenant.
my $tenant_read = q{SELECT string_agg(node_id::text, ',' ORDER BY node_id) FROM plexaridb.pdb_nodes};
my $tenant_cypher = q{SELECT string_agg(r::text, ',' ORDER BY r::text)
                        FROM plexaridb.pdb_cypher('MATCH (a)-[:K]->(b) RETURN id(a) AS a, id(b) AS b') r};
my @as_tenant = (extra_params => ['-U', 'tap_tenant_a']);

my %src = (
    policies => $node->safe_psql('src', $policies),
    flags    => $node->safe_psql('src', $flags),
    triggers => $node->safe_psql('src', $triggers),
    read     => $node->safe_psql('src', $tenant_read, @as_tenant),
    cypher   => $node->safe_psql('src', $tenant_cypher, @as_tenant),
);
is($src{read}, '1,2', 'the source confines the tenant to its own nodes');

my $dir = tempdir(CLEANUP => 1);
$node->command_ok(['pg_dump', '-Fp', '-f', "$dir/src.sql", '-d', $node->connstr('src')],
                  'plain dump');
$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/src.dump", '-d', $node->connstr('src')],
                  'custom dump');
$node->command_ok(['pg_dump', '-Fd', '-f', "$dir/src.dir", '-d', $node->connstr('src')],
                  'directory dump');

my %restore = (
    r_plain  => ['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/src.sql"],
    r_custom => ['pg_restore', "$dir/src.dump"],
    r_dir    => ['pg_restore', '-j', '2', "$dir/src.dir"],
);
for my $db (sort keys %restore)
{
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->command_ok([@{ $restore{$db} }, '-d', $node->connstr($db)], "$db: restored");

    # Restored, the confinement is gone and the record is there: locked.
    isnt($node->safe_psql($db, $policies), $src{policies}, "$db: the policies did not travel");
    is($node->safe_psql($db, 'SELECT count(*) FROM plexaridb.pdb_rls_record'), '2',
       "$db: the record did");
    is($node->safe_psql($db, 'SELECT count(*) FROM plexaridb.pdb_edges_topology'), '2',
       "$db: so did the graph");
    my ($ret, $out, $err) = $node->psql($db, $tenant_read, @as_tenant);
    like($err, qr/row security recorded for this database is not in force/,
         "$db: the tenant is refused the node table");
    ($ret, $out, $err) = $node->psql($db, $tenant_cypher, @as_tenant);
    like($err, qr/row security recorded for this database is not in force/,
         "$db: and Cypher");
    is($node->safe_psql($db, 'SELECT count(*) FROM plexaridb.pdb_nodes'), '3',
       "$db: a superuser still reads the graph");

    # Applied again, the catalog and the tenant's answers are the source's.
    is($node->safe_psql($db, 'SET client_min_messages = warning; SELECT count(*) FROM plexaridb.pdb_rls_reapply()'),
       '0', "$db: pdb_rls_reapply leaves nothing unmet");
    is($node->safe_psql($db, $policies), $src{policies}, "$db: the policies match the source");
    is($node->safe_psql($db, $flags), $src{flags}, "$db: the row-security switches match");
    is($node->safe_psql($db, $triggers), $src{triggers}, "$db: the triggers match");
    is($node->safe_psql($db, $tenant_read, @as_tenant), $src{read}, "$db: the tenant reads its own nodes");
    is($node->safe_psql($db, $tenant_cypher, @as_tenant), $src{cypher}, "$db: and its relationships");
}

# A restore that leaves the record's data out carries no lock: the backups
# page tells the restorer to run the enable calls again.
$node->safe_psql('postgres', 'CREATE DATABASE r_schema');
$node->command_ok(['pg_restore', '--schema-only', '-d', $node->connstr('r_schema'), "$dir/src.dump"],
                  'schema-only restore');
is($node->safe_psql('r_schema', 'SELECT count(*) FROM plexaridb.pdb_rls_record'), '0',
   'a schema-only restore holds no record, so nothing locks it');

$node->stop;
done_testing();
