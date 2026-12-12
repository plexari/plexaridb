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
# A topology source's anchor across pg_dump and restore.
#
# Each source table of a topology graph has an anchor, a view in
# plexaridb_sources over the columns the graph reads.  pg_dump writes the view
# by its columns' names, after the table, so a restore binds it to the same
# columns even where their numbers change: here a column dropped before the
# dump leaves a gap the restored table does not have.
#
# A plain dump carries the graph's registration in the dump carrier
# (pdb_graph_dump), so the restore brings the graph back unverified with its
# anchor held; pdb_mapped_graph_verify marks it verified, and the anchor
# keeps refusing DDL on the columns the graph reads.
#
# A dump that leaves the carrier's data out restores no registration, so the
# restored anchor is held by no graph: pdb_mapped_anchors_orphaned() lists
# it, with its table, and pdb_mapped_anchors_drop_orphaned() drops it, after
# which the table takes any DDL again.  Registering the table again drops the
# orphan instead.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('topology_anchor_restore');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor: this test builds nothing, and a build of its own would only
# add noise (check-tap-janitor.sh).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE src');
$node->safe_psql('postgres', 'CREATE DATABASE dst');
$node->safe_psql('postgres', 'CREATE DATABASE dst2');
$node->safe_psql('postgres', 'CREATE DATABASE dst3');
$node->safe_psql('src', 'CREATE EXTENSION plexaridb');
$node->safe_psql('src', q{
    CREATE SCHEMA s;
    CREATE TABLE s.person (id bigint PRIMARY KEY, junk text, name text, city text);
    ALTER TABLE s.person DROP COLUMN junk;
    INSERT INTO s.person VALUES (1, 'Ada', 'London');
    SELECT graph_id FROM plexaridb.pdb_mapped_graph_create_topology(
        'g', 's.person', ARRAY['id'], 'Person', ARRAY['name', 'city']);
});

my $held_before = $node->safe_psql('src', q{
    SELECT string_agg(a.name || ':' || a.attnum, ',' ORDER BY a.name)
      FROM plexaridb.pdb_mapped_graph_mappings m,
           plexaridb._pdb_mapped_anchor_columns(m.anchor_oid) a});
is($held_before, 'city:4,id:1,name:3',
   'the anchor holds the columns by their numbers, past the dropped one');

my $dir = tempdir(CLEANUP => 1);
$node->command_ok(['pg_dump', '-d', $node->connstr('src'), '-f', "$dir/src.sql"],
                  'pg_dump of a database with a topology graph');
$node->command_ok(['pg_dump', '-d', $node->connstr('src'),
                   '--exclude-table-data=plexaridb.pdb_graph_dump', '-f', "$dir/bare.sql"],
                  'pg_dump of the same database without the dump carrier\'s data');

# ----------------------------------------------------------------------------
# A plain dump: the graph comes back unverified, its anchor held.
# ----------------------------------------------------------------------------
$node->psql('dst', undef, extra_params => ['-f', "$dir/src.sql"]);

is($node->safe_psql('dst', q{
       SELECT count(*) || ':' || bool_or(verified)
         FROM plexaridb.pdb_mapped_graph_mappings WHERE graph_name = 'g'}),
   '1:false', 'the restore brings the graph back, unverified');
is($node->safe_psql('dst', 'SELECT count(*) FROM plexaridb.pdb_mapped_anchors_orphaned()'),
   '0', 'the restored anchor is held by the restored graph');
# The graph's owner here is the cluster's superuser, which verify refuses
# unless the call accepts a privileged owner.
is($node->safe_psql('dst', q{
       SELECT bool_or(check_name = 'verified')
         FROM plexaridb.pdb_mapped_graph_verify('g', p_privileged_owner => true)}),
   't', 'pdb_mapped_graph_verify finds the restored graph matches its source');
is($node->safe_psql('dst', q{
       SELECT bool_and(verified) FROM plexaridb.pdb_mapped_graph_mappings WHERE graph_name = 'g'}),
   't', 'and marks it verified');
my ($rc, $out, $err) = $node->psql('dst', 'ALTER TABLE s.person DROP COLUMN city');
like($err, qr/depends on column city/,
     'the verified graph\'s anchor refuses DDL on a column the graph reads');

# ----------------------------------------------------------------------------
# A dump without the carrier's data: no graph, so the anchor is orphaned.
# ----------------------------------------------------------------------------
$node->psql('dst2', undef, extra_params => ['-f', "$dir/bare.sql"]);

is($node->safe_psql('dst2', 'SELECT count(*) FROM plexaridb.pdb_mapped_graph_mappings'),
   '0', 'without the carrier the restore brings back no graph');
is($node->safe_psql('dst2', q{
       SELECT o.source::text FROM plexaridb.pdb_mapped_anchors_orphaned() o}),
   's.person', 'the restored anchor is listed as held by no graph, with its table');
is($node->safe_psql('dst2', q{
       SELECT string_agg(a.name || ':' || att.attname, ',' ORDER BY a.name)
         FROM plexaridb.pdb_mapped_anchors_orphaned() o,
              plexaridb._pdb_mapped_anchor_columns(o.anchor) a
         JOIN pg_attribute att ON att.attrelid = 's.person'::regclass AND att.attnum = a.attnum}),
   'city:city,id:id,name:name',
   'the restored anchor reads each column by name, though their numbers moved');

($rc, $out, $err) = $node->psql('dst2', 'ALTER TABLE s.person DROP COLUMN city');
like($err, qr/depends on column city/, 'the orphaned anchor still holds the table');
is($node->safe_psql('dst2', 'SELECT plexaridb.pdb_mapped_anchors_drop_orphaned()'),
   '1', 'the orphaned anchor is dropped');
$node->safe_psql('dst2', 'ALTER TABLE s.person DROP COLUMN city');
pass('the table takes the DDL once the anchor is gone');

# Registering the table again drops the orphan over it, and the new graph's
# anchor is the only one.
$node->psql('dst3', undef, extra_params => ['-f', "$dir/bare.sql"]);
$node->safe_psql('dst3', q{
    SELECT graph_id FROM plexaridb.pdb_mapped_graph_create_topology(
        'g', 's.person', ARRAY['id'], 'Person', ARRAY['name', 'city'])});
is($node->safe_psql('dst3', q{
       SELECT count(*) FROM pg_class c
        WHERE c.relnamespace = 'plexaridb_sources'::regnamespace}),
   '1', 'registering the table again drops the orphaned anchor over it');
is($node->safe_psql('dst3', 'SELECT count(*) FROM plexaridb.pdb_mapped_anchors_orphaned()'),
   '0', 'and no anchor is left without a graph');

$node->stop;
done_testing();
