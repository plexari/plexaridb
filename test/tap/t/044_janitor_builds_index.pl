# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A node index declared by CREATE INDEX or a uniqueness constraint is built
# by the janitor after the declaration commits, with no manual
# pdb_graph_store_build(): SHOW INDEXES moves from POPULATING to ONLINE and
# a lookup on the indexed property answers through the index.  One build
# per declaration: a key whose values are of no single kind (integers and
# strings mixed) is not rebuilt every interval.  An index row whose property
# has no typed column starts no build, and is reported FAILED.  With
# plexaridb.csr_janitor_build_indexes off the index waits for a build.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('janitor_builds_index');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_interval_ms = 200");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 44000 + i, 'J44', ARRAY['J44'],
           jsonb_build_object('id', i, 'k', 'k' || i,
                              'mix', CASE WHEN i % 2 = 0 THEN to_jsonb(i) ELSE to_jsonb('s' || i) END,
                              'e', i * 10, 'u', i * 100)
    FROM generate_series(1, 200) i;
    SELECT pdb_graph_store_build();
});

sub state
{
    my ($key) = @_;
    return $node->safe_psql('postgres', qq{
        SELECT r->>'state' FROM plexaridb.pdb_cypher('SHOW INDEXES') r
        WHERE r->'properties' = '["$key"]'::jsonb});
}

sub builds
{
    my $log = slurp_file($node->logfile);
    my @m = ($log =~ /a declared node index is not in the store; building/g);
    return scalar @m;
}

# The label lookup only: a typed column alone is no index.
$node->safe_psql('postgres',
    q{SELECT plexaridb.pdb_store_register_node_column('J44', 'k', 'str')});
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_cypher('SHOW INDEXES') r
    WHERE r->>'type' <> 'LOOKUP'}), '0',
    'a typed column with no index is not listed as one');

# CREATE INDEX: the janitor builds it once the statement commits.
my ($out, $err) = ('', '');
$node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('CREATE INDEX j44_id FOR (n:J44) ON (n.id)')},
    stdout => \$out, stderr => \$err);
like($err, qr/the janitor runs after this commits/, 'CREATE INDEX says the janitor builds it');
ok($node->poll_query_until('postgres', q{
    SELECT plexaridb.pdb_store_node_index_online('J44', 'id')}),
    'the index comes online with no manual build');
is(state('id'), 'ONLINE', 'SHOW INDEXES reports it ONLINE');
is($node->safe_psql('postgres', q{
    SELECT r->>'k' FROM plexaridb.pdb_cypher('MATCH (n:J44 {id: 7}) RETURN n.k AS k') r}),
    'k7', 'a lookup answers through it');

# A uniqueness constraint declares its index; the janitor builds that too.
$node->safe_psql('postgres', q{
    SELECT * FROM plexaridb.pdb_cypher('CREATE CONSTRAINT j44_u FOR (n:J44) REQUIRE n.u IS UNIQUE')});
ok($node->poll_query_until('postgres', q{
    SELECT plexaridb.pdb_store_node_index_online('J44', 'u')}),
    "a uniqueness constraint's index comes online with no manual build");

# A key of mixed integers and strings: its kind does not settle, the build
# cannot hold it, and it stays POPULATING -- built once, not every interval.
# Each later declaration is one build more, whatever the mixed key does.
my $before = builds();
$node->safe_psql('postgres', q{
    SELECT * FROM plexaridb.pdb_cypher('CREATE INDEX j44_mix FOR (n:J44) ON (n.mix)')});
$node->safe_psql('postgres', q{
    SELECT * FROM plexaridb.pdb_cypher('CREATE INDEX j44_e FOR (n:J44) ON (n.e)')});
ok($node->poll_query_until('postgres', q{
    SELECT plexaridb.pdb_store_node_index_online('J44', 'e')}),
    'an index declared after it comes online');
is(state('mix'), 'POPULATING', 'the mixed key stays POPULATING');
my $after = builds();
cmp_ok($after - $before, '<=', 2, 'at most one build per declaration');
$node->safe_psql('postgres',
    q{SELECT plexaridb.pdb_store_register_node_index('J44', 'k', 'str')});
ok($node->poll_query_until('postgres', q{
    SELECT plexaridb.pdb_store_node_index_online('J44', 'k')}),
    'an index registered by function comes online');
cmp_ok(builds() - $after, '<=', 1, 'the mixed key does not rebuild every interval');

# An index row whose property has no typed column can never come online.  A
# declaration note with such a row the only index the store lacks starts no
# build; the pass says so in the log, and SHOW INDEXES lists it FAILED.  The
# mixed key is dropped first so that it is not an index the store lacks.
sub orphan_warnings
{
    my @m = (slurp_file($node->logfile) =~ /no typed column; not built/g);
    return scalar @m;
}
$node->safe_psql('postgres', q{
    SELECT * FROM plexaridb.pdb_cypher('DROP INDEX j44_mix')});
$node->safe_psql('postgres', q{
    INSERT INTO plexaridb.pdb_store_node_indexes (node_type, prop_key, index_name)
    VALUES ('J44', 'orphan', 'j44_orphan')});
$node->safe_psql('postgres', q{SELECT plexaridb.pdb_graph_store_build()});
my $orphan_from = builds();
my $warned = orphan_warnings();
$node->safe_psql('postgres', q{SELECT plexaridb._pdb_store_note_index_declared()});
my $waited = 0;
while (orphan_warnings() == $warned && $waited < 300)
{
    $node->safe_psql('postgres', q{SELECT pg_sleep(0.1)});
    $waited++;
}
cmp_ok(orphan_warnings(), '>', $warned, 'the pass warns of an index row with no typed column');
is(builds() - $orphan_from, 0, 'an index row with no typed column starts no build');
is(state('orphan'), 'FAILED', 'SHOW INDEXES lists it FAILED');
$node->safe_psql('postgres', q{SELECT * FROM plexaridb.pdb_cypher('DROP INDEX j44_orphan')});

# Switched off: the declaration waits for a build.
$node->safe_psql('postgres', q{ALTER SYSTEM SET plexaridb.csr_janitor_build_indexes = off});
$node->reload;
$node->poll_query_until('postgres', q{SELECT current_setting('plexaridb.csr_janitor_build_indexes') = 'off'});
$node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('CREATE INDEX j44_k2 FOR (n:J44) ON (n.e2)')},
    stdout => \$out, stderr => \$err);

my $off_from = builds();
$node->safe_psql('postgres', q{
    UPDATE plexaridb.pdb_nodes SET properties = properties || jsonb_build_object('e2', node_id)
    WHERE node_type = 'J44'});
$node->safe_psql('postgres',
    q{SELECT plexaridb.pdb_store_register_node_index('J44', 'e2', 'int64')});
$node->safe_psql('postgres', q{SELECT pg_sleep(1)});   # five janitor intervals
is(builds() - $off_from, 0, 'switched off, the janitor builds nothing for it');
$node->safe_psql('postgres', q{SELECT plexaridb.pdb_graph_store_build()});
is(state('e2'), 'ONLINE', 'a manual build brings it online');
$node->safe_psql('postgres', q{ALTER SYSTEM RESET plexaridb.csr_janitor_build_indexes});
$node->reload;

# A build that fails: the store's directory takes no new file for a while.
# The log says what starts the next build, and does not promise one.
$node->safe_psql('postgres', q{
    UPDATE plexaridb.pdb_nodes SET properties = properties || jsonb_build_object('e3', node_id)
    WHERE node_type = 'J44'});
my $store = $node->data_dir . '/pdb_csr';
my $log_from = -s $node->logfile;
chmod(0500, $store) or die "chmod $store: $!";
$node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('CREATE INDEX j44_id3 FOR (n:J44) ON (n.e3)')});
$node->safe_psql('postgres', q{SELECT plexaridb._pdb_store_note_index_declared()});
$waited = 0;
while (slurp_file($node->logfile, $log_from) !~ /CSR rebuild failed/ && $waited++ < 300)
{
    $node->safe_psql('postgres', q{SELECT pg_sleep(0.1)});
}
chmod(0700, $store) or die "chmod $store: $!";
my $failed = slurp_file($node->logfile, $log_from);
like($failed, qr/pdb_csr_janitor: CSR rebuild failed; it runs again when something next calls for one/,
    'a failed build is logged with what starts the next one');
like($failed, qr/HINT:  Run SELECT pdb_graph_store_build\(\) to build the store now\./,
    'and with how to run it');
unlike($failed, qr/will retry/, 'and promises no retry');

$node->stop;
done_testing();
