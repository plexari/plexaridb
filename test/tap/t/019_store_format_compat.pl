# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The store is the edge topology's only copy, so an engine must map the
# formats it may be upgraded over: a reader that refused the version a
# database runs could not rebuild from it either.  This test installs
# checked-in base files of the PREVIOUS formats (each with the journal it
# consumed) under a fresh cluster and proves the current engine reads them
# -- the topology rows, a traversal through the view, the version it
# reports -- then rebuilds each into the current format and reads that back
# across a crash.  Four fixtures, each named by its format version: v30
# (the oldest format the reader maps: a database still on it must rebuild
# under an engine that writes a newer one), v31, v32 and v33_retired.
#
# Regenerating a fixture is deliberate work, not maintenance: it is a
# previous format, and it changes only when the mapped range does (v30
# stays beside the newer fixtures because the reader maps from v30).
# Its contents: 40 nodes of type V28N (ids 1..40, property k = id), 40
# edges V28KNOWS (g -> g % 40 + 1) and 20 edges V28LIKES
# (g -> g*7 % 40 + 1), built by pdb_graph_store_build()
# on the previous format's engine with the hot property (V28N, k) registered
# and two edge payload records (edges 1 and 101).  The v31 fixture holds
# the nodes themselves (its newest sections: the node payload, the typed
# column for k, the type table), so this proves the current engine maps
# those too.
# The v32 fixture holds the same graph with node 40 carrying a key no
# column holds ({"k": 40, "extra": "x"}), so its one node payload record
# is a WHOLE container, the pre-v33 convention: a v33 reader, which merges
# a record with the node's columns, must give that node back exactly, not
# with k twice or missing.
# The v33_retired fixture is a v33 base an earlier engine wrote, so it also
# carries the edge type name table at its fixed pre-v34 size, and it has the
# retired flag 0x20 section (a per-node vector block no query
# read): the same 40 nodes (k = id, the column registered) and 60 edges,
# and pdb_node_embeddings rows for nodes 3 and 5 (3 floats each), so its
# header declares 2 x 3 and the section holds them.  The current engine
# writes no such section; it maps the base with the section's bytes
# accounted from those sizes, and a rebuild publishes a base without it.
# The fixture carries the blob log beside the base and its journal.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;
use File::Basename qw(dirname);
use File::Spec;
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);

my $fixture_dir = File::Spec->catdir(dirname(__FILE__), '..', '..', 'fixtures', 'store_v31');
my $fixture_v30 = File::Spec->catdir(dirname(__FILE__), '..', '..', 'fixtures', 'store_v30');
my $fixture_v32 = File::Spec->catdir(dirname(__FILE__), '..', '..', 'fixtures', 'store_v32');
my $fixture_retired = File::Spec->catdir(dirname(__FILE__), '..', '..', 'fixtures', 'store_v33_retired');

my $node = PostgreSQL::Test::Cluster->new('compat');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# The nodes are the fixture's own: a v31 base holds them (type, labels,
# properties), so nothing is inserted here -- the reads below prove it.
# The type catalog the view resolves names through, at the ids the fixture's
# entries carry (the store's own name table is not the SQL catalog).
$node->safe_psql('postgres', q{
    INSERT INTO pdb_edge_types (edge_type, count, type_id)
    VALUES ('V28KNOWS', 40, 0), ('V28LIKES', 20, 1);
});

my $dboid = $node->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'postgres'");

# The fixtures are older formats, written before the store had an
# identity, so their headers carry none.  A database whose store holds such
# files is one that ran an older engine, and the operator applying the
# install script again over it states them its own (legacy_ok, through
# pdb_store_identity_stamp); a new database refuses them.  This database
# stands for the former.
$node->safe_psql('postgres', 'SELECT plexaridb.pdb_store_identity_stamp(legacy_ok => true)');
is($node->safe_psql('postgres', 'SELECT legacy_ok FROM plexaridb.pdb_store_identity'), 't',
   'the stamp sets legacy_ok on the database\'s own row');
my ($rc_null, $out_null, $err_null) =
    $node->psql('postgres', 'SELECT plexaridb.pdb_store_identity_stamp(NULL)');
like($err_null, qr/legacy_ok must be stated/, 'and refuses to leave legacy_ok unstated');

# Install a fixture under the database's store name while the cluster is
# down: the base, the journal segment it consumed and that segment's blob
# log (the payload records' bytes).
my $csr_dir = $node->data_dir . "/pdb_csr";
my $store = "$csr_dir/plexaridb_graph_store_${dboid}_1";
my $install = sub {
    my ($dir) = @_;
    $node->stop;
    mkdir $csr_dir unless -d $csr_dir;
    unlink glob("$store.*");
    for my $pair (['base.bin.gz', "$store.bin"],
                  ['base.delta.00000001.gz', "$store.delta.00000001"],
                  ['base.blob.00000001.gz', "$store.blob.00000001"])
    {
        my ($src, $dst) = @$pair;
        gunzip(File::Spec->catfile($dir, $src) => $dst)
            or die "gunzip $src: $GunzipError";
        chmod 0600, $dst;
    }
    $node->start;
};

# A database that did not run an older engine refuses them: a file with no
# identity could be a dropped database's.
$node->safe_psql('postgres', 'SELECT plexaridb.pdb_store_identity_stamp(legacy_ok => false)');
$install->($fixture_v30);
my ($rc_legacy, $out_legacy, $err_legacy) = $node->psql('postgres', 'SELECT pdb_graph_store_info()');
like($err_legacy, qr/the graph store of database "postgres" is missing/,
     'without legacy_ok, files with no identity are not the database\'s store');
$node->safe_psql('postgres', 'SELECT plexaridb.pdb_store_identity_stamp(legacy_ok => true)');

# The oldest mapped format first: a v30 base (the edge payload
# section its newest; the nodes' types in the type table, no node sections)
# maps, serves its topology, and rebuilds into the current format.
$install->($fixture_v30);
my $info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=30/, 'the older mapped format is reported');
like($info, qr/nodes=40, neighbor_entries=120/, 'its counts are the fixture\'s');
like($info, qr/payload=2/, 'and its edge payload section');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '60', 'the topology serves the v30 base\'s 60 edges');
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'V28N'"),
    '40', 'the node table serves its 40 nodes from the type table');
is($node->safe_psql('postgres',
        "SELECT string_agg(to_node::text, ',' ORDER BY to_node) FROM pdb_edges WHERE from_node = 1"),
    '2,8', 'a node lookup through the view answers from the v30 base');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read(1)::text"),
    '{"since": 2019}', 'a v30 payload record reads back');
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't',
    'the store-sourced rebuild over the v30 base succeeds');
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
    qr/version=36.*label_index=1/, 'and publishes the current format with its label-keyed section');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '60', 'the rebuilt base carries every v30 edge');

# Then v31.
$install->($fixture_dir);
$info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=31/, 'the previous format is mapped and reported');
like($info, qr/membership=no/, 'a one-graph v31 base carries no membership section');
like($info, qr/neighbor_ids=no/, 'and no int64 neighbor-id block');
like($info, qr/payload=2/, 'and its edge payload section, the newest of that format');
like($info, qr/node_covered=40, node_columns=1/, 'and its node sections: the 40 nodes covered by the typed column');
like($info, qr/label_index=0/, 'and, being pre-v32, no label-keyed section');
like($info, qr/nodes=40, neighbor_entries=120/, 'its counts are the fixture\'s');

# The v31 base's payload records read back through the current engine:
# the section is not merely mapped, it answers.
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read(1)::text"),
    '{"since": 2019}', 'an edge payload record of the previous base reads back');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_weight(1)::text"),
    '1.5', 'with its weight');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read(101)::text"),
    '{"tag": "likes"}', 'and the second record');

is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '60', 'the topology serves the previous base\'s 60 edges');
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'V28N'"),
    '40', 'the node table serves the previous base\'s 40 nodes');
is($node->safe_psql('postgres', "SELECT properties->>'k' FROM pdb_nodes WHERE node_id = 7"),
    '7', 'with a property assembled from the previous format\'s typed column');
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_label_nodes('V28N')"),
    '40', 'and the label lookup finds them without a label-keyed section (the base walked)');
is($node->safe_psql('postgres',
        "SELECT count(*) FROM pdb_edges WHERE from_node = 1"),
    '2', 'a node lookup through the view answers from the previous base');
is($node->safe_psql('postgres',
        "SELECT string_agg(to_node::text, ',' ORDER BY to_node) FROM pdb_edges WHERE from_node = 1"),
    '2,8', 'its endpoints are the fixture\'s (KNOWS 1->2, LIKES 1->8)');
is($node->safe_psql('postgres',
        "SELECT count(*) FROM pdb_edges WHERE edge_type = 'V28LIKES'"),
    '20', 'the type table maps');
is($node->safe_psql('postgres', 'SELECT loaded::text || stale::text FROM pdb_graph_store_health()'),
    'truefalse', 'health: loaded, not stale');

# A write lands on the old base through the delta, as on any base.
$node->safe_psql('postgres',
    "INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (40, 1, 'V28KNOWS')");
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '61', 'a write over the previous base is a row');

# Rebuild: the store-sourced build reads the mapped v31 base and publishes
# the current format.
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't',
    'the store-sourced rebuild over the previous base succeeds');
$info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=36/, 'the rebuilt base is the current format');
like($info, qr/label_index=1/, 'and carries the label-keyed section');
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_label_nodes('V28N')"),
    '40', 'which answers the label lookup');
like($info, qr/membership=no/,
    'a one-graph base carries no membership section (every entry is (1, true))');
like($info, qr/neighbor_ids=no/,
    'the rebuilt base carries no neighbor-id block (the index block is the adjacency)');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read(1)::text"),
    '{"since": 2019}', 'the previous format\'s payload records survive the rebuild');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '61', 'the rebuilt base carries every edge, including the one written over the previous base');
is($node->safe_psql('postgres',
        "SELECT string_agg(to_node::text, ',' ORDER BY to_node) FROM pdb_edges WHERE from_node = 1"),
    '2,8', 'the endpoints survive the rebuild');

# Then v32: its node payload records are whole
# containers (no remainders flag), and the current engine, which merges a
# record with the node's typed columns, reads them as they are.
$install->($fixture_v32);
$info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=32/, 'the previous format is mapped and reported');
like($info, qr/node_payload=1, node_payload_bytes=\d+, node_covered=39, node_columns=1/,
    'its node sections: 39 nodes covered by the typed column, one record');
is($node->safe_psql('postgres', "SELECT properties::text FROM pdb_nodes WHERE node_id = 40"),
    '{"k": 40, "extra": "x"}',
    'a whole-container record of the previous format reads back as itself, its typed key once');
is($node->safe_psql('postgres', "SELECT pdb_node_key_text(40, 'k') || '/' || pdb_node_key_text(40, 'extra')"),
    '40/x', 'and its single-key reads answer the typed and the untyped key');
is($node->safe_psql('postgres', "SELECT properties::text FROM pdb_nodes WHERE node_id = 7"),
    '{"k": 7}', 'a covered node of the previous format assembles from its column');
# The column is the SQL registry's (the fixture carries the store alone):
# registered here as it was when the fixture was built, so the rebuild
# captures it and splits node 40's record over it.
$node->safe_psql('postgres', "SELECT pdb_store_register_hot_property('k', 'V28N')");
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't',
    'the store-sourced rebuild over the v32 base succeeds');
$info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=36/, 'and publishes the current format');
like($info, qr/node_payload=1, node_payload_bytes=(\d+), node_covered=39/,
    'with the one record and 39 covered nodes');
is($node->safe_psql('postgres', "SELECT properties::text FROM pdb_nodes WHERE node_id = 40"),
    '{"k": 40, "extra": "x"}', 'the rebuilt record, now the remainder, reads back whole');
is($node->safe_psql('postgres', "SELECT pdb_node_key_text(40, 'k') || '/' || pdb_node_key_text(40, 'extra')"),
    '40/x', 'and answers both single-key reads');

# A base an earlier engine wrote with the retired flag 0x20 section maps:
# its section's bytes are accounted from the header's two sizes (the
# reader refuses a file with bytes it cannot account for), its rows read,
# and the rebuild publishes a base without the flag.
my $flags = sub {
    open(my $fh, '<:raw', "$store.bin") or die "open $store.bin: $!";
    seek($fh, 24, 0) or die "seek: $!";
    read($fh, my $buf, 4) == 4 or die "read: $!";
    close $fh;
    return unpack('V', $buf);
};
$install->($fixture_retired);
ok($flags->() & 0x20, 'the installed base sets the retired flag 0x20');
$info = $node->safe_psql('postgres', 'SELECT pdb_graph_store_info()');
like($info, qr/version=33/, 'a base with the retired section maps');
like($info, qr/nodes=40, neighbor_entries=120/, 'its counts are the fixture\'s');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '60', 'the topology serves its 60 edges');
is($node->safe_psql('postgres',
        "SELECT string_agg(to_node::text, ',' ORDER BY to_node) FROM pdb_edges WHERE from_node = 1"),
    '2,8', 'its endpoints are the fixture\'s (KNOWS 1->2, LIKES 1->8)');
is($node->safe_psql('postgres', "SELECT properties->>'k' FROM pdb_nodes WHERE node_id = 7"),
    '7', 'and a section after the retired one reads (the typed column)');
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't',
    'the store-sourced rebuild over it succeeds');
ok(!($flags->() & 0x20), 'and publishes a base without the retired flag');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '60', 'carrying every edge');
is($node->safe_psql('postgres', "SELECT properties->>'k' FROM pdb_nodes WHERE node_id = 7"),
    '7', 'and every node');

# A rebuild does not roll the journal; TRUNCATE does, twice per cycle (once
# for the entries before it, once for the empty base it publishes), and the
# second roll's segment holds no entries.  Such a segment below the base is
# pruned at the next build regardless of the retention budget.  Otherwise
# a database truncated and rebuilt over and over would keep one 16-byte
# file per cycle, and every listing of the directory would pay for each.
my $segs = sub { my @f = glob("$store.delta.[0-9]*"); return scalar @f; };
is($segs->(), 1, 'the fixture\'s journal is one segment, rebuilds included');
$node->safe_psql('postgres', q{
    TRUNCATE pdb_edges_topology, pdb_edge_payload, pdb_nodes, pdb_node_graphs,
             pdb_edge_scope CASCADE;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT g, 'V28N', ARRAY['V28N'] FROM generate_series(1, 5) g;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT g, g % 5 + 1, 'V28KNOWS' FROM generate_series(1, 5) g;
    SELECT pdb_graph_store_build();
});
is($segs->(), 2,
    'after a truncate cycle: the pre-truncate segment (retained) and the active one; the empty roll is pruned');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '5', 'and the topology is the post-truncate edge set');

# Crash and read the current format back.
$node->kill9;
start_after_crash($node);
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges_topology'),
    '5', 'after a crash the current-format base serves every edge');
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
    qr/version=36/, 'and reports its version');

$node->stop;
done_testing();
