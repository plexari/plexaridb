# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use Digest::MD5 qw(md5);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# How much of the graph store a rebuild rewrites.
#
# The store's base is a file under the data directory (pdb_csr).  A rebuild
# (pdb_graph_store_build) folds the changes made since the last one into a
# new base.  A backup tool that copies changed files, or changed blocks of
# files, copies as much as the rebuild rewrote: a rebuild that moves every
# byte makes the next incremental backup a full copy of the store, however
# little of the graph changed.
#
# This test measures that.  It keeps a copy of the base on each side of a
# rebuild and counts the 64 KiB blocks that hold the same bytes at the same
# place in both.  Three kinds of small change are measured:
#
#   1. a property set on a few nodes;
#   2. a few relationships added between nodes that exist;
#   3. a few nodes added, with relationships.
#
# The first is held to a bound: a property change leaves the relationship
# arrays where they were, and they are most of the file.  The other two are
# reported (prove -v shows them) and held only to the graph answering
# correctly, since today's layout packs the relationship arrays and numbers
# nodes by rank, so one added entry moves everything stored after it.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('rewrite');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off: this test builds the store itself, and a build of the
# janitor's beside one of its own would make that one skip with a NOTICE
# (scripts/check-tap-janitor.sh asks for this line).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');

my $nodes = 60000;
my $edges = 600000;
$node->safe_psql('postgres', qq{
	INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
	SELECT g, 'TapRw', ARRAY['TapRw'], jsonb_build_object('k', g, 'name', 'n' || g)
	  FROM generate_series(1, $nodes) g;
	INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
	SELECT g, 1 + (g::bigint * 7919) % $nodes, 1 + (g::bigint * 104729 + 13) % $nodes,
	       'TAPRW_TO', '{}'
	  FROM generate_series(1, $edges) g;
	SELECT pdb_graph_store_build();
});

my $dboid = $node->safe_psql('postgres',
	"SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $base = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${dboid}_1.bin";
ok(-f $base, 'the store has a base file');

# The digest of each 64 KiB block of the base, in file order.
sub blocks
{
	my @out;
	open(my $fh, '<:raw', $base) or die "cannot read $base: $!";
	while (read($fh, my $buf, 65536))
	{
		push @out, md5($buf);
	}
	close($fh);
	return \@out;
}

# The share of the newer base's blocks that equal the older base's block at
# the same place.
sub kept
{
	my ($old, $new) = @_;
	my $same = 0;
	for my $i (0 .. $#$new)
	{
		$same++ if $i <= $#$old && $old->[$i] eq $new->[$i];
	}
	return $same / scalar(@$new);
}

# What the graph answers: both tables' counts, a one-hop and a two-hop
# count through Cypher, and the property the first change sets.
my $answers = q{
	SELECT (SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['TapRw'])
	    || ' ' || (SELECT count(*) FROM pdb_edges WHERE edge_type = 'TAPRW_TO')
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (a:TapRw)-[:TAPRW_TO]->(b:TapRw) RETURN count(*) AS c, sum(a.k) AS sa, sum(b.k) AS sb') r)
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (a:TapRw {k: 7})-[:TAPRW_TO]->()-[:TAPRW_TO]->(c:TapRw) RETURN count(*) AS c, sum(c.k) AS sc') r)
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (n:TapRw) WHERE n.tag = ''set'' RETURN count(*) AS c, sum(n.k) AS s') r)};

# Applies a change, checks the graph answers the same before and after the
# rebuild that folds it, and returns the share of the base the rebuild left
# in place.
sub rebuild_after
{
	my ($what, $sql) = @_;
	my $old = blocks();
	$node->safe_psql('postgres', $sql);
	my $before = $node->safe_psql('postgres', $answers);
	$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
	is($node->safe_psql('postgres', $answers), $before,
		"the graph answers the same after the rebuild that folds $what");
	my $share = kept($old, blocks());
	note(sprintf('%s: %.1f%% of the base left in place', $what, 100 * $share));
	return $share;
}

my $props = rebuild_after('a property set on 50 nodes', q{
	SELECT count(*) FROM pdb_cypher(
		'MATCH (n:TapRw) WHERE n.k % 1200 = 0 SET n.tag = ''set''')});
cmp_ok($props, '>=', 0.75,
	'a rebuild after a property change leaves three quarters of the base in place');

rebuild_after('50 relationships between nodes that exist', qq{
	INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
	SELECT $edges + g, g * 1000, g * 1000 + 1, 'TAPRW_TO', '{}'
	  FROM generate_series(1, 50) g});

rebuild_after('50 nodes added with relationships', qq{
	INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
	SELECT $nodes + g, 'TapRw', ARRAY['TapRw'], jsonb_build_object('k', $nodes + g)
	  FROM generate_series(1, 50) g;
	INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
	SELECT $edges + 100 + g, $nodes + g, g * 1000, 'TAPRW_TO', '{}'
	  FROM generate_series(1, 50) g});

$node->stop;
done_testing();
