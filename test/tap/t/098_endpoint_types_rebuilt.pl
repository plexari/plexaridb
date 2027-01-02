# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The store records which node types are at each end of a relationship type,
# and a count skips the label test when the record names one type.  A pattern of
# several hops reads from it which types a registered property must cover.
#
# A rebuild copies the relationships of the nodes that no relationship change
# touched.  The record cannot be copied with them: a node may have another type
# by then, and the build may number the types differently.  PostgreSQL's own
# join over the two tables says what each count must be.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('endpoints');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', 'plexaridb.csr_janitor_enabled = off');
$node->start;
my $q = sub { return $node->safe_psql('postgres', $_[0]); };
$q->('CREATE EXTENSION plexaridb');
$q->('ALTER DATABASE postgres SET search_path = plexaridb, public, pg_catalog');
my $cypher = sub { return $q->("SELECT string_agg(j::text, ' ') FROM pdb_cypher(\$c\$$_[0]\$c\$) j"); };
my $build = sub { return $q->('SELECT pdb_graph_store_build()'); };
my $ends = sub {
    return $q->(q{SELECT string_agg(coalesce((SELECT string_agg(t, ',' ORDER BY t)
                      FROM unnest(string_to_array(pdb_edge_endpoint_types('K', side), ',')) t), 'unknown'),
                      ' to ' ORDER BY side) FROM (VALUES (false), (true)) v(side)});
};

my @labels = ('', 'A', 'B', 'C', 'X');
# Every pair of labels, none included: the hops counted, and the three sources
# with the most.
my $cypher_says = sub {
    my $out = '';
    foreach my $s (@labels) {
        foreach my $d (@labels) {
            my $hop = '(a' . ($s && ":$s") . ')-[:K]->(b' . ($d && ":$d") . ')';
            my ($n) = $cypher->("MATCH $hop RETURN count(*) AS c") =~ /(\d+)/;
            my $top = $cypher->("MATCH $hop RETURN id(a) AS a, count(b) AS c ORDER BY c DESC, a LIMIT 3");
            $out .= "$s>$d $n " . join(' ', $top =~ /(\d+)/g) . "\n";
        }
    }
    return $out;
};
my $tables_say = sub {
    my $out = '';
    foreach my $s (@labels) {
        foreach my $d (@labels) {
            my $hops = "FROM pdb_edges e JOIN pdb_nodes a ON a.node_id = e.from_node
                        JOIN pdb_nodes b ON b.node_id = e.to_node WHERE e.edge_type = 'K'"
                . ($s && " AND '$s' = ANY (a.node_labels)") . ($d && " AND '$d' = ANY (b.node_labels)");
            $out .= "$s>$d " . $q->("SELECT count(*) $hops") . ' '
                . $q->("SELECT coalesce(string_agg(a || ' ' || c, ' ' ORDER BY c DESC, a), '') FROM
                        (SELECT a.node_id AS a, count(*) AS c $hops GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 3) t")
                . "\n";
        }
    }
    return $out;
};
my $agree = sub { is($cypher_says->(), $tables_say->(), $_[0]); };

$cypher->("UNWIND range(1, $_->[1]) AS i CREATE (:$_->[0] {v: i})")
    for (['A', 5], ['B', 10], ['C', 10], ['X', 3]);
$cypher->('MATCH (a:B), (b:C) WHERE b.v <= a.v CREATE (a)-[:K]->(b)');
$cypher->('MATCH (a:C), (b:X) CREATE (a)-[:L]->(b)');
$q->("SELECT pdb_store_register_hot_property('v', '$_')") for (qw(A B C X));
my $two_hops = sub {
    return $cypher->('MATCH (a)-[:K]->(b)-[:L]->(c {v: 1}) WHERE b.v >= 9 RETURN a.v AS a, b.v AS b ORDER BY a, b');
};
my $rows = '{"a": 9, "b": 9} {"a": 10, "b": 9} {"a": 10, "b": 10}';
$build->();
is($ends->(), 'B to C', 'the record after the first build');
$agree->('and the counts');
is($two_hops->(), $rows, 'and the rows of two hops');

# The A nodes come first, so without them B and C get other numbers.
$cypher->('MATCH (n:A) DELETE n');
$build->();
is($ends->(), 'B to C', 'the types keep their names when the build numbers them anew');
$agree->('and the counts are the same');
is($two_hops->(), $rows, 'and so are the rows of two hops');

# No relationship changes here, so the build copies them all.
$q->(q{UPDATE pdb_nodes SET node_type = 'X', node_labels = '{X}'
        WHERE node_type = 'C' AND (properties->>'v')::int <= 2});
$agree->('nodes of another type');
$build->();
is($ends->(), 'B to C,X', 'a build records the new type');
$agree->('and the counts see it');

# A label added before the old one is removed: this changes node_type as well.
$cypher->('MATCH (n:C) SET n:X REMOVE n:C');
$build->();
is($ends->(), 'B to X', 'and no longer records a type that is gone');
$agree->('with the right counts');

# A file of an earlier version has 0 after the number of node types (the four
# bytes at 60), and its record can be wrong.
$node->stop;
my ($file) = glob($node->data_dir . '/pdb_csr/*.bin');
open(my $fh, '+<:raw', $file) or die "$file: $!";
sysseek($fh, 56, 0) or die $!;
sysread($fh, my $was, 8) == 8 or die $!;
is(join(' ', unpack('lL', $was)), '3 1', 'the file says that its record is of its own relationships');
sysseek($fh, 60, 0) or die $!;
syswrite($fh, pack('L', 0)) == 4 or die $!;
close($fh);
$node->start;
is($ends->(), 'unknown to unknown', 'a file without that says nothing about the types');
$agree->('and its counts are right');
$build->();
is($ends->(), 'B to X', 'until the next build');
$agree->('whose counts are right too');

$node->stop;
done_testing();
