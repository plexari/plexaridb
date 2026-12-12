# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 048_store_unique_keys.pl -- a uniqueness constraint whose keys live in the
# graph store, across a crash and on a standby.
#
# Its keys are the node values the store holds, so nothing of them is
# durable but the nodes: the base's node-keys section comes back with the
# base, and the delta's keys with the journal's replay.  After a crash with
# a claim in flight, a key committed before it -- in the base or in the
# journal -- is refused, and the in-flight one is free.  A standby reads
# the journal through redo, so it answers a key lookup as the primary does.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off: 021_janitor_follows_store.pl tests it, and a build of
# its own beside this test's explicit builds would make them skip with a
# NOTICE (scripts/check-tap-janitor.sh asks for this line).
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# The constraint first, on a label no build holds: its keys go to the store.
$primary->safe_psql('postgres', q{
    SET plexaridb.constraint_keys_in_store = on;
    SELECT pdb_cypher('CREATE CONSTRAINT tap_key FOR (n:TapKey) REQUIRE n.k IS UNIQUE');
});
is($primary->safe_psql('postgres',
    q{SELECT keys_in_store FROM pdb_declared_constraints WHERE constraint_name = 'tap_key'}),
    't', 'the new constraint keeps its keys in the store');

# Keys 1..100 in the base (the build writes the node-keys section), 101..150
# in the journal after it.
$primary->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_cypher('UNWIND range(1, 100) AS i CREATE (:TapKey {k: i})');
    SELECT pdb_graph_store_build();
    SELECT count(*) FROM pdb_cypher('UNWIND range(101, 150) AS i CREATE (:TapKey {k: i})');
});

# A standby from a backup taken now; it streams what follows.
$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;

$primary->safe_psql('postgres',
    q{SELECT count(*) FROM pdb_cypher('CREATE (:TapKey {k: 151})')});

# A claim in flight at the crash: staged, never committed.
my $bg = $primary->background_psql('postgres');
$bg->query_safe('BEGIN');
$bg->query_safe(q{SELECT count(*) FROM pdb_cypher('CREATE (:TapKey {k: 200})')});

my $lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);

# The standby: each key through the store's lookup, the base's and the
# journal's, as the primary answers them.
my $q = q{SELECT count(*) FROM pdb_cypher('UNWIND [50, 120, 151, 200, 999] AS x MATCH (n:TapKey {k: x}) RETURN x')};
is($standby->safe_psql('postgres', $q), '3', 'standby: the base, journal and later keys are found');
is($standby->safe_psql('postgres', $q), $primary->safe_psql('postgres', $q),
    'standby: the key lookups answer as the primary does');

$bg->quit;
$primary->kill9;
start_after_crash($primary);

# Committed keys are refused: one in the base, one in the journal before the
# backup, one after it.
for my $k (50, 120, 151)
{
    my ($ret, $out, $err) = $primary->psql('postgres',
        "SELECT count(*) FROM pdb_cypher('CREATE (:TapKey {k: $k})')");
    isnt($ret, 0, "after the crash: committed key $k is refused");
    like($err, qr/already has this value of k/, "after the crash: key $k refused by the constraint");
}

# The key in flight at the crash was never committed: it is free.
my ($ret, $out, $err) = $primary->psql('postgres',
    q{SELECT count(*) FROM pdb_cypher('CREATE (:TapKey {k: 200})')});
is($ret, 0, 'after the crash: the uncommitted key is free');

is($primary->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_nodes WHERE 'TapKey' = ANY (node_labels)}), '152',
    'after the crash: every committed node, and the one written since');
is($primary->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_node_unique_keys WHERE constraint_name = 'tap_key'}), '0',
    'the key table holds none of the constraint');

$standby->stop;
$primary->stop;
done_testing();
