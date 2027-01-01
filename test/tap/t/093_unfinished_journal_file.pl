# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A crash while a file of the graph store's journal is being made does not
# leave the graph unusable.
#
# A journal file without its header cannot be read, and every read and write
# of the graph is refused over it.  The server's files are put here in the
# states such a crash leaves: the first file of a journal, and the file a
# TRUNCATE rolls to.  A file that was flushed once and has lost its header
# is damaged, and stays for the reads to refuse.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('unfinished_journal');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor: a build of its own would hide what the files do.
$node->append_conf('postgresql.conf', 'plexaridb.csr_janitor_enabled = off');
$node->start;

my $count = 'SELECT count(*) FROM pdb_nodes';

# A database with the extension, and the path its journal files begin with.
sub new_db
{
    my ($db) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres',
        "ALTER DATABASE $db SET search_path = plexaridb, public, pg_catalog");
    my $oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = '$db'");
    my $dir = $node->data_dir . '/pdb_csr';
    return "$dir/plexaridb_graph_store_${oid}_1.delta.";
}

sub put_file
{
    my ($path, $bytes) = @_;
    open(my $fh, '>', $path) or die "cannot write $path: $!";
    print $fh $bytes;
    close($fh);
}

# A durable point: the journal's entries are on disk up to this one.
sub durable_point
{
    my ($seq, $entry) = @_;
    my $rec = pack('L L Q L L q Q', 0x50445054, 1, 1, $seq, 0, $entry, 0);
    my $crc = 0xFFFFFFFF;
    foreach my $byte (unpack('C*', $rec))
    {
        $crc ^= $byte;
        $crc = ($crc & 1) ? ($crc >> 1) ^ 0x82F63B78 : $crc >> 1 for 1 .. 8;
    }
    return $rec . pack('L L', $crc ^ 0xFFFFFFFF, 0);
}

# 1. The first journal file, in each state a crash can leave it.  Versions up
#    to 0.3.1 also wrote a durable point at the start of such a file, at the
#    end of the recovery after the crash.
my %state = (
    empty => '',
    part => 'DBDP' . ("\0" x 6),
    recovered => '',
    zeros => "\0" x 4096);
my %prefix;
$prefix{$_} = new_db("first_$_") foreach sort keys %state;
my $left_tmp = new_db('left_tmp');
$node->stop;
foreach my $k (sort keys %state)
{
    ok(!-e "$prefix{$k}00000001", "$k: no journal before the first write");
    put_file("$prefix{$k}00000001", $state{$k});
}
put_file("$prefix{recovered}durable", durable_point(1, 0));
put_file("${left_tmp}00000001.tmp", 'half');
$node->start;
foreach my $k (sort keys %state)
{
    ok(!-e "$prefix{$k}00000001", "$k: the start removes the unfinished file");
    is($node->safe_psql("first_$k", $count), '0', "$k: the graph reads");
    $node->safe_psql("first_$k", q{SELECT pdb_create_node(1, 'P', '{}')});
    is($node->safe_psql("first_$k", $count), '1', "$k: and takes a write");
}
ok(!-e "${left_tmp}00000001.tmp", 'a file still under its temporary name is removed too');

$node->restart;
is($node->safe_psql("first_$_", $count), '1', "$_: the write is there after a restart")
    foreach sort keys %state;

# 2. The file a TRUNCATE rolls to: the WAL has the roll, so redo makes the
#    file again and empties the store as the TRUNCATE did.
my $roll = new_db('rolled');
$node->safe_psql('rolled', q{SELECT count(pdb_create_node(i, 'P', '{}')) FROM generate_series(1, 20) i});
$node->safe_psql('rolled', 'SELECT pdb_graph_store_build()');
$node->safe_psql('rolled', 'CHECKPOINT');
$node->safe_psql('rolled', 'TRUNCATE pdb_nodes CASCADE');
$node->stop('immediate');
ok(-e "${roll}00000002", 'the TRUNCATE rolled the journal to a second file');
put_file("${roll}00000002", '');
unlink("${roll}durable");
$node->start;
ok(-s "${roll}00000002", 'redo makes the second file again');
is($node->safe_psql('rolled', $count), '0', 'the graph is empty, as the TRUNCATE left it');
$node->safe_psql('rolled', q{SELECT pdb_create_node(100, 'P', '{}')});
is($node->safe_psql('rolled', $count), '1', 'and takes a write');

# The same file with a point at its start, as a recovery by a version up to
# 0.3.1 left it: the older file holds the whole graph.
my $second = new_db('second');
$node->safe_psql('second', q{SELECT count(pdb_create_node(i, 'P', '{}')) FROM generate_series(1, 20) i});
$node->stop;
put_file("${second}00000002", '');
put_file("${second}durable", durable_point(2, 0));
$node->start;
ok(!-e "${second}00000002", 'an unfinished second file with a point at its start is removed');
is($node->safe_psql('second', $count), '20', 'and the graph of the first one reads');
$node->safe_psql('second', q{SELECT pdb_create_node(100, 'P', '{}')});
$node->restart;
is($node->safe_psql('second', $count), '21', 'and takes a write, which a restart keeps');

# 3. A durable point past a file's start says that entries were flushed to it:
#    without its header the file is damaged, and the start does not remove it.
my $hurt = new_db('damaged');
$node->safe_psql('damaged', q{SELECT pdb_create_node(1, 'P', '{}')});
$node->stop;
ok(-e "${hurt}durable", 'the journal has a durable point');
put_file("${hurt}00000001", '');
$node->start;
ok(-e "${hurt}00000001", 'a file that was flushed once stays');
my ($ret, $out, $err) = $node->psql('damaged', $count);
isnt($ret, 0, 'and the graph does not read as an empty one');

$node->stop;
done_testing();
