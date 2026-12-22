# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 057_store_node_groups_section.pl -- a damaged node-groups section is
# refused when the base is mapped, never read past its bounds.
#
# A base built while row security is enabled on pdb_nodes ends with the
# node-groups section: [int64 bytes][int32 groups][int32 nodes], a group
# id per node, then a 32-byte meta per group (count, key offset, labels
# length, tenant length) and the keys.  Each case edits one field of a copy
# of the published base -- a key offset whose sum with the lengths wraps,
# a tenant value shorter than a jsonb header, a count past the base's
# nodes, counts summing past them -- or cuts the file short, and the
# first read of the graph must fail with the base named unreadable.  The
# untouched copy then reads again.

use strict;
use warnings;
use File::Copy;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('node_groups_section');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE groups');
$node->safe_psql('groups', 'CREATE EXTENSION plexaridb');
$node->safe_psql('groups', 'ALTER DATABASE groups SET search_path = plexaridb, public');
$node->safe_psql('groups', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT g, 'NgNode', ARRAY['NgNode'], jsonb_build_object('tenant_id', 't' || (g % 3))
    FROM generate_series(1, 30) g;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (31, 'NgNode', ARRAY['NgNode'], '{}');
});
$node->safe_psql('groups', 'SELECT pdb_enable_rls() IS NOT NULL');
$node->safe_psql('groups', 'SELECT pdb_graph_store_build() IS NOT NULL');
my $nodes = $node->safe_psql('groups', 'SELECT count(*) FROM pdb_nodes');
is($nodes, '31', 'the graph holds 31 nodes');

my $dboid = $node->safe_psql('postgres', q{SELECT oid FROM pg_database WHERE datname = 'groups'});
my $store = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${dboid}_1.bin";
ok(-f $store, 'the base exists');
my $pristine = "$store.pristine";
$node->stop;
copy($store, $pristine) or die "cannot copy $store: $!";

sub slurp
{
    open(my $fh, '<:raw', $_[0]) or die "cannot open $_[0]: $!";
    local $/;
    my $b = <$fh>;
    close($fh);
    return $b;
}

sub spew
{
    open(my $fh, '>:raw', $_[0]) or die "cannot write $_[0]: $!";
    print $fh $_[1];
    close($fh);
}

# The section is the file's last block before the 8-byte trailer: its size
# names the bytes from its start to the trailer, and it counts the base's
# nodes.
my $base = slurp($pristine);
my $size = length($base);
my $sec;
for (my $s = $size - 16; $s >= 0; $s -= 8)
{
    my ($bytes) = unpack('q<', substr($base, $s, 8));
    my ($n) = unpack('l<', substr($base, $s + 12, 4));
    if ($bytes == $size - 8 - $s && $n == $nodes)
    {
        $sec = $s;
        last;
    }
}
ok(defined $sec, 'the node-groups section is found at the end of the base');
my ($ngroups) = unpack('l<', substr($base, $sec + 8, 4));
is($ngroups, 4, 'four groups: three tenants and no key');
my $meta = $sec + ((16 + 4 * $nodes + 7) & ~7);
my $with_tenant;
for my $g (0 .. $ngroups - 1)
{
    my ($tl) = unpack('l<', substr($base, $meta + 32 * $g + 20, 4));
    $with_tenant = $g if $tl >= 0 && !defined $with_tenant;
}
ok(defined $with_tenant, 'a group holds a tenant value');

my $read = q{SELECT count(*) FROM pdb_nodes};
sub refused
{
    my ($what, $bytes, $why) = @_;
    spew($store, $bytes);
    $node->start;
    my ($rc, $out, $err) = $node->psql('groups', $read);
    isnt($rc, 0, "$what: the read is refused");
    like($err, qr/graph store base .* is unreadable/, "$what: the base is named unreadable");
    like($err, $why, "$what: for its reason") if defined $why;
    $node->stop;
}

sub edited
{
    my ($at, $packed) = @_;
    my $b = $base;
    substr($b, $at, length($packed)) = $packed;
    return $b;
}

refused('a key offset whose sum with the lengths wraps',
        edited($meta + 8, pack('q<', 9223372036854775807 - 1)),
        qr/node-groups section .*: a group's key is not within it/);
refused('a key offset past the section', edited($meta + 8, pack('q<', $size)),
        qr/node-groups section .*: a group's key is not within it/);
refused('a tenant value shorter than a jsonb header',
        edited($meta + 32 * $with_tenant + 20, pack('l<', 3)),
        qr/node-groups section .*: a group's key lengths are not a key's/);
refused('a count past the base\'s nodes', edited($meta, pack('q<', 9223372036854775807)),
        qr/node-groups section .*: a group's count is not within the base's nodes/);
refused('counts summing past the base\'s nodes', edited($meta, pack('q<', $nodes)),
        qr/node-groups section .*: its groups count more than the base's nodes/);
refused('a file cut short', substr($base, 0, $size - 8), qr/does not end in a trailer/);

copy($pristine, $store) or die "cannot restore $store: $!";
$node->start;
is($node->safe_psql('groups', $read), '31', 'the untouched base reads again');
$node->stop;
done_testing();
