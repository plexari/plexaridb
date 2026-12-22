# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A store base put together from two builds is refused, not served.
#
# pg_rewind --source-server copies each file of a running server with one
# pg_read_binary_file call per megabyte, and each call opens the file
# again.  The graph store publishes a build by renaming a new base over the
# old one, so a build between two calls leaves the copy the old base's
# first megabytes and the new one's rest.  Where the two bases are the same
# size the copy has the right length and every section in its place, and
# only its rows are wrong.  A base of format 36 or later therefore names its
# build at both ends, and a reader refuses one whose ends disagree.  An older
# base names it only at the beginning.
#
# This test copies a base with pg_rewind's own calls, builds between two of
# them, and starts a server over the copy.  The answers before the copy are
# the reference.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $chunk = 1024 * 1024;        # pg_rewind's CHUNK_SIZE

my $node = PostgreSQL::Test::Cluster->new('torn');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapTorn', ARRAY['TapTorn'] FROM generate_series(985001, 995000) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 985001 + (i % 10000), 985001 + ((i * 7) % 10000), 'TAP_TORN'
    FROM generate_series(1, 200000) i;
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $rel = "pdb_csr/plexaridb_graph_store_${oid}_1.bin";
my $store = $node->data_dir . "/$rel";

sub spew
{
    open(my $fh, '>:raw', $_[0]) or die "cannot write $_[0]: $!";
    print $fh $_[1];
    close($fh) or die "cannot close $_[0]: $!";
}

# The megabytes $from to $to of the live base, read as pg_rewind reads them.
sub fetch
{
    my ($from, $to) = @_;
    my $bytes = '';
    for my $i ($from .. $to)
    {
        $bytes .= pack('H*', $node->safe_psql('postgres', sprintf(
            "SELECT encode(pg_read_binary_file('%s', %d, %d, true), 'hex')",
            $rel, $i * $chunk, $chunk)));
    }
    return $bytes;
}

my $size = -s $store;
my $last = int(($size - 1) / $chunk);
cmp_ok($last, '>=', 3, 'the base takes several of pg_rewind\'s reads');
my $old = fetch(0, $last);
is(length($old), $size, 'the old base is read whole');

# As many relationships go as come, so the next base is the same size.
$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges_topology WHERE edge_id IN
        (SELECT edge_id FROM pdb_edges_topology ORDER BY edge_id LIMIT 20000);
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 985001 + ((g * 13) % 10000), 985001 + ((g * 3) % 10000), 'TAP_TORN'
    FROM generate_series(1, 20000) g;
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $new = fetch(0, $last);
is(-s $store, $size, 'the new base is the size of the old one');

my $sum = q{SELECT count(*) || '/' || sum(from_node::numeric * 7 + to_node)
              FROM pdb_edges_topology};
my $cypher = q{SELECT * FROM pdb_cypher('MATCH ()-[r]->() RETURN count(r)')};
my $want = $node->safe_psql('postgres', $sum);
my $want_cypher = $node->safe_psql('postgres', $cypher);
$node->stop;

# The build landed after the first read, between two in the middle, and
# before the last one.
for my $cut (1, 2, $last)
{
    spew($store, substr($old, 0, $cut * $chunk) . substr($new, $cut * $chunk));
    is(-s $store, $size, "a build after read $cut: the copy has a base's size");
    $node->start;
    for my $q (['a SQL read', $sum], ['a Cypher read', $cypher],
               ['a count of the nodes', 'SELECT count(*) FROM pdb_nodes'],
               ['a build', 'SELECT pdb_graph_store_build()'])
    {
        my ($rc, $out, $err) = $node->psql('postgres', $q->[1]);
        isnt($rc, 0, "a build after read $cut: $q->[0] is refused");
        like($err, qr/graph store base .* is unreadable: its beginning and its end are from two different builds/,
             "a build after read $cut: $q->[0] names the file and the reason");
    }
    $node->stop;
}

# A copy that stops short of the end has no trailer.
spew($store, substr($new, 0, $size - 8));
$node->start;
my ($rc, $out, $err) = $node->psql('postgres', $sum);
like($err, qr/is unreadable: truncated: it does not end in a trailer/,
     'a base without its last bytes is refused');
$node->stop;

# The file the source had answers as the source did.
spew($store, $new);
$node->start;
is($node->safe_psql('postgres', $sum), $want, 'the whole base answers as before the copy');
is($node->safe_psql('postgres', $cypher), $want_cypher, 'and so does Cypher');
$node->stop;

# A base in the format before the trailer names its build in the header
# alone: the same bytes without the last eight, under version 35.  It is
# read, and the next build writes the trailer.
my $before = substr($new, 0, $size - 8);
substr($before, 4, 4) = pack('L', 35);
spew($store, $before);
$node->start;
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'), qr/version=35/,
     'a base of the format before the trailer maps');
is($node->safe_psql('postgres', $sum), $want, 'and answers the same');
$node->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (985001, 985002, 'TAP_TORN')});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'), qr/version=36/,
     'the next build publishes the current format');
my $rebuilt = slurp_file($store);
is(unpack('H*', substr($rebuilt, -4)), unpack('H*', substr($rebuilt, 92, 4)),
   'whose last bytes name the build its header names');
$node->stop;

done_testing();
