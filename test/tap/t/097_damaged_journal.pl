# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 097_damaged_journal.pl — damage inside the store's journal is reported, and
# never read as the end of the graph's history.
#
# A crash can leave the journal's last entry half written, and that entry was
# never confirmed: it is dropped without a word.  An entry that fails its
# checksum anywhere else was whole once, so the disk lost it.  Here one entry's
# bytes are changed by hand:
#
#   1. with the server down: every read refuses and names the place, a build
#      refuses, and the files stay as they are.  With the entry's bytes back,
#      the whole graph is back;
#   2. while the server runs: what shared memory holds is still read, a build
#      refuses, and a dump taken then holds the whole graph;
#   3. after a crash, before the recovery's start: the recovery does not cut
#      the good entries after it away;
#   4. after a crash, in what the recovery replays: redo writes it again;
#   5. the last entry, which nothing follows: the durable point covers it;
#   6. an unconfirmed half entry at the end is still no damage.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

my ($HEADER, $ENTRY) = (48, 48);
my $node = PostgreSQL::Test::Cluster->new('damaged');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
autovacuum = off
checkpoint_timeout = 1h
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');

sub add
{
    my ($from, $count) = @_;
    $node->safe_psql('postgres',
        "SELECT pdb_create_node(g, 'D', jsonb_build_object('k', g)) "
      . "FROM generate_series($from, $from + $count - 1) g");
}

# The nodes as SQL and as Cypher read them.
sub counted
{
    return $node->safe_psql('postgres',
        "SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'D') || '|' || "
      . "(SELECT count(*) FROM pdb_cypher('MATCH (n:D) WHERE n.k > 0 RETURN n.k'))");
}

sub journal
{
    my @files = sort glob($node->data_dir . '/pdb_csr/*.delta.[0-9]*');
    return $files[-1];
}

sub entries { return (-s journal()) / $ENTRY - $HEADER / $ENTRY; }

# Changes one byte of an entry; done twice, the entry is as it was.
sub flip
{
    my ($entry) = @_;
    open(my $fh, '+<:raw', journal()) or die "journal: $!";
    sysseek($fh, $HEADER + $entry * $ENTRY + 8, 0) or die $!;
    sysread($fh, my $byte, 1) == 1 or die 'no such entry';
    sysseek($fh, $HEADER + $entry * $ENTRY + 8, 0) or die $!;
    syswrite($fh, chr(ord($byte) ^ 0x5A), 1) == 1 or die $!;
    close($fh);
}

sub refuses
{
    my ($sql, $message, $entry, $name) = @_;
    my ($rc, $out, $err) = $node->psql('postgres', $sql);
    isnt($rc, 0, "$name is refused");
    like($err, qr/\Q$message\E.*entry $entry of .*fails its checksum/s, "$name names the damage");
}

my $READ = 'the graph cannot be read: its journal is damaged';
my $BUILD = 'the graph store cannot be built: its journal is damaged';

# 1. With the server down.
add(1, 20);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
add(101, 50);
is(counted(), '70|70', 'the whole graph is there');
my $bad = entries() - 40;
$node->stop('fast');
my $size = -s journal();
flip($bad);
$node->start;
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read in SQL');
refuses("SELECT * FROM pdb_cypher('MATCH (n:D) WHERE n.k > 0 RETURN n.k')", $READ, $bad,
    'a read in Cypher');
refuses('SELECT pdb_graph_store_build()', $BUILD, $bad, 'a build');
refuses('SELECT pdb_graph_store_rebuild()', $BUILD, $bad, 'a rebuild');
$node->stop('fast');
is(-s journal(), $size, 'the journal file is as long as before');
flip($bad);
$node->start;
is(counted(), '70|70', 'with the bytes back, the whole graph is back');

# 2. While the server runs.
flip($bad);
is(counted(), '70|70', 'what shared memory holds is still read');
refuses('SELECT pdb_graph_store_build()', $BUILD, $bad, 'a build beside good memory');
is(counted(), '70|70', 'and after the refused build');
my $dump = $node->basedir . '/graph.dump';
$node->command_ok([ 'pg_dump', '-Fc', '-f', $dump, $node->connstr('postgres') ],
    'a dump is taken');
$node->safe_psql('postgres', 'CREATE DATABASE restored');
$node->command_ok([ 'pg_restore', '-d', $node->connstr('restored'), $dump ], 'and restored');
is($node->safe_psql('restored', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '70',
    'the dump holds the whole graph');
$node->safe_psql('postgres', 'DROP DATABASE restored');
flip($bad);

# 3. After a crash, in what a checkpoint has passed.
$node->safe_psql('postgres', 'CHECKPOINT');
add(201, 5);
$node->stop('immediate');
flip($bad);
start_after_crash($node);
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read after the recovery');
like(slurp_file($node->logfile), qr/CSR journal file .* is damaged at entry $bad/,
    'the recovery logged the damage');
$node->stop('fast');
flip($bad);
$node->start;
is(counted(), '75|75', 'the recovery kept the entries after it, and wrote the newest');

# 4. After a crash, in what the recovery replays.
$node->safe_psql('postgres', 'CHECKPOINT');
add(301, 20);
$bad = entries() - 8;
$node->stop('immediate');
flip($bad);
start_after_crash($node);
is(counted(), '95|95', 'redo wrote the damaged entry and the ones after it again');

# 5. The last entry.
$bad = entries() - 1;
$node->stop('fast');
flip($bad);
$node->start;
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read with the last entry damaged');
$node->stop('fast');
flip($bad);

# 6. Half an entry at the end, as a crash leaves it.
open(my $fh, '>>:raw', journal()) or die $!;
syswrite($fh, "\x7F" x 20) == 20 or die $!;
close($fh);
$node->start;
is(counted(), '95|95', 'an unfinished end is no damage');
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't', 'and the store builds');
is(counted(), '95|95', 'with the whole graph');
$node->stop;

done_testing();
