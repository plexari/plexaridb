# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A database never reads a dropped database's graph store.
#
# The store's files are named by the database's OID, and a dropped
# database's OID is given out again.  Its files can outlive it: a crash
# between the COMMIT of DROP DATABASE and their removal leaves them, and a
# standby never removes them.  Each database's store carries an identity
# (the pdb_store_identity row, written into every base and journal header),
# so a later database with the same OID reads none of them, and a primary
# removes them.  A file of the store's own identity is never removed: not
# by a crash recovery that replays the identity's WAL record over a store
# made after it, not by a standby restarted from before the record, not by
# pg_upgrade with the store directory shared between the two clusters.
#
# Files a crash leaves are made here by copying a database's store aside
# before DROP DATABASE and putting it back after an immediate stop; a new
# database takes the dropped one's OID with CREATE DATABASE ... OID.

use strict;
use warnings;
use File::Copy;
use IPC::Run;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $conf = qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
};

# The store files of a database OID in a cluster's store directory.
sub files_of
{
    my ($node, $oid) = @_;
    my $dir = $node->data_dir . '/pdb_csr';
    opendir(my $dh, $dir) or return ();
    my @f = sort grep { /^plexaridb_graph_store_${oid}_/ } readdir($dh);
    closedir($dh);
    return @f;
}

# A database holding five nodes with a secret property: a build, then a
# sixth node held only in the journal.
sub fill
{
    my ($node, $db) = @_;
    $node->safe_psql($db, q{
        SET search_path = plexaridb, public;
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT g, 'Secret611', ARRAY['Secret611'], jsonb_build_object('ssn', 'S' || g)
          FROM generate_series(1, 5) g;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES (11, 1, 2, 'KNOWS611'), (12, 2, 3, 'KNOWS611');
    });
    $node->safe_psql($db, 'SELECT plexaridb.pdb_graph_store_build()');
    $node->safe_psql($db, q{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (6, 'Secret611', ARRAY['Secret611'], '{"ssn": "S6"}');
    });
}

# What a database's graph holds: the secret values Cypher returns and the
# node count SQL sees.
sub graph_of
{
    my ($node, $db) = @_;
    my $ssn = $node->safe_psql($db, q{
        SELECT coalesce(string_agg(r->>'s', ',' ORDER BY r->>'s'), '')
          FROM plexaridb.pdb_cypher('MATCH (n) RETURN n.ssn AS s') r});
    my $count = $node->safe_psql($db, 'SELECT count(*) FROM plexaridb.pdb_nodes');
    return "$ssn|$count";
}

sub oid_of
{
    my ($node, $db) = @_;
    return $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = '$db'");
}

sub identity_of
{
    my ($node, $db) = @_;
    return $node->safe_psql($db, 'SELECT store_id FROM plexaridb.pdb_store_identity');
}

# ===================================================================
# A primary: files a crash left, a new database with the same OID
# ===================================================================
my $node = PostgreSQL::Test::Cluster->new('store_identity');
$node->init;
$node->append_conf('postgresql.conf', $conf);
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE tmpl611');
$node->safe_psql('tmpl611', 'CREATE EXTENSION plexaridb');

# Copy the store of a filled database aside, drop the database, stop the
# cluster at once and put the files back: what a crash before their
# removal leaves.  Returns the dropped database's OID.
sub leave_behind
{
    my ($db, $create) = @_;
    $node->safe_psql('postgres', $create);
    fill($node, $db);
    is(graph_of($node, $db), 'S1,S2,S3,S4,S5,S6|6', "$db: the graph before the drop");
    my $oid = oid_of($node, $db);
    $node->safe_psql('postgres', 'CHECKPOINT');
    my $dir = $node->data_dir . '/pdb_csr';
    my $save = $node->basedir . "/save_$db";
    mkdir $save;
    copy("$dir/$_", "$save/$_") or die "copy $_: $!" for files_of($node, $oid);
    $node->safe_psql('postgres', "DROP DATABASE $db");
    is(scalar(files_of($node, $oid)), 0, "$db: the drop removes its store files");
    $node->stop('immediate');
    opendir(my $dh, $save);
    copy("$save/$_", "$dir/$_") or die "restore $_: $!" for grep { !/^\./ } readdir($dh);
    closedir($dh);
    $node->start;
    ok(scalar(files_of($node, $oid)) >= 3, "$db: the store files are back, as a crash leaves them");
    return $oid;
}

# A new database with the OID, copied from a template holding the extension.
{
    my $oid = leave_behind('va611', 'CREATE DATABASE va611 TEMPLATE tmpl611');
    $node->safe_psql('postgres', "CREATE DATABASE ra611 OID = $oid TEMPLATE tmpl611");
    is(graph_of($node, 'ra611'), '|0',
       'a template copy with the dropped OID reads none of the dropped graph');
    isnt(identity_of($node, 'ra611'), identity_of($node, 'tmpl611'),
         'the copy has an identity of its own, not the template\'s');
    my @left = files_of($node, $oid);
    is(scalar(grep { /\.delta\.\d+$|\.blob\./ } @left), 0,
       'the dropped store\'s journal and blob log are removed');
    ok($node->log_contains(
           qr/removed \d+ graph store file\(s\) of database $oid that belong to another store identity/),
       'and the removal is logged');
    $node->safe_psql('ra611', q{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (1, 'Mine611', ARRAY['Mine611'], '{"ssn": "M1"}')});
    $node->restart;
    is(graph_of($node, 'ra611'), 'M1|1', 'its own write survives a restart, alone');
}

# A new database with the OID from template1, then CREATE EXTENSION.
{
    my $oid = leave_behind('vb611', 'CREATE DATABASE vb611 TEMPLATE tmpl611');
    $node->safe_psql('postgres', "CREATE DATABASE rb611 OID = $oid");
    $node->safe_psql('rb611', 'CREATE EXTENSION plexaridb');
    is(graph_of($node, 'rb611'), '|0',
       'CREATE EXTENSION in a database with the dropped OID reads none of the dropped graph');
    my $report = $node->safe_psql('rb611',
        'SELECT orphan_store_dbs FROM plexaridb.pdb_graph_store_health()');
    is($report, '{}', 'the health report names no orphan store once the files are gone');
}

# Two databases from one template have different identities.
{
    $node->safe_psql('postgres', 'CREATE DATABASE c1_611 TEMPLATE tmpl611');
    $node->safe_psql('postgres', 'CREATE DATABASE c2_611 TEMPLATE tmpl611');
    # Their first use of the store gives each its own.
    $node->safe_psql($_, 'SELECT count(*) FROM plexaridb.pdb_nodes') for qw(c1_611 c2_611);
    my %id = map { $_ => identity_of($node, $_) } qw(tmpl611 c1_611 c2_611);
    isnt($id{c1_611}, $id{c2_611}, 'two copies of one template get different identities');
    isnt($id{c1_611}, $id{tmpl611}, 'and neither keeps the template\'s');
    is($node->safe_psql('c1_611', 'SELECT db_oid FROM plexaridb.pdb_store_identity'),
       oid_of($node, 'c1_611'), 'the row names the copy\'s own OID');
}

# Many sessions using a fresh copy's store at once.  The first use of each
# starts the worker that gives the copy its identity, and the others read
# the identity row while it replaces it: every one must read a row, the old
# version or the new, never none ("has no identity").  A race, so a few
# copies with eight sessions each.
{
    my $failed = 0;
    my $wrong = 0;
    for my $round (1 .. 4)
    {
        my $db = "race${round}_611";
        $node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE tmpl611");
        my (@h, @out, @err);
        for my $i (0 .. 7)
        {
            ($out[$i], $err[$i]) = ('', '');
            push @h, IPC::Run::start(
                [ $node->installed_command('psql'), '-X', '-A', '-t', '-d', $node->connstr($db),
                  '-c', 'SELECT count(*) FROM plexaridb.pdb_nodes' ],
                '>', \$out[$i], '2>', \$err[$i]);
        }
        $_->finish for @h;
        for my $i (0 .. 7)
        {
            next if $err[$i] eq '' && $out[$i] =~ /^0$/m;
            $failed++;
            diag("$db session $i: $err[$i]");
        }
        $wrong++ unless $node->safe_psql($db, 'SELECT db_oid FROM plexaridb.pdb_store_identity')
            eq oid_of($node, $db);
    }
    is($failed, 0, 'eight sessions at once on a fresh copy each read the identity row');
    is($wrong, 0, 'and each copy ends with an identity naming its own OID');
}

# A dropped database's store left with no database: reported, not removed.
{
    $node->safe_psql('postgres', 'CREATE DATABASE vo611 TEMPLATE tmpl611');
    fill($node, 'vo611');
    my $oid = oid_of($node, 'vo611');
    my $dir = $node->data_dir . '/pdb_csr';
    my $save = $node->basedir . '/save_vo611';
    mkdir $save;
    copy("$dir/$_", "$save/$_") or die for files_of($node, $oid);
    $node->safe_psql('postgres', 'DROP DATABASE vo611');
    copy("$save/$_", "$dir/$_") or die for grep { !/^\./ } do { opendir(my $d, $save); readdir($d) };
    is($node->safe_psql('tmpl611',
        "SELECT $oid = ANY(orphan_store_dbs) FROM plexaridb.pdb_graph_store_health()"),
       't', 'the health report names the OID whose store has no database');
    ok(scalar(files_of($node, $oid)) >= 3, 'and nothing removes it');
}

# ===================================================================
# Crash recovery replays the identity's record over the store made after it
# ===================================================================
{
    $node->safe_psql('postgres', 'CREATE DATABASE cr611 TEMPLATE tmpl611');
    $node->safe_psql('postgres', 'CHECKPOINT');
    fill($node, 'cr611');
    my $oid = oid_of($node, 'cr611');
    $node->stop('immediate');
    $node->start;
    is(graph_of($node, 'cr611'), 'S1,S2,S3,S4,S5,S6|6',
       'a crash after create, fill and build: recovery replays the identity record and loses nothing');
    ok(scalar(files_of($node, $oid)) >= 3, 'the store\'s files are all there');
}

# A recovery replays an OLDER identity's record over a NEWER identity's
# files: the extension dropped and created again in one database, with no
# checkpoint between, gives the OID two identity records in one recovery
# window.  Redo sees the files as the end of the WAL left them; each
# carries the LSN of the record it was made under, so the older record
# leaves the newer identity's files alone.
{
    $node->safe_psql('postgres', 'CREATE DATABASE re611');
    $node->safe_psql('re611', 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres', 'CHECKPOINT');
    $node->safe_psql('re611', q{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (1, 'Old611', ARRAY['Old611'], '{"ssn": "O1"}')});
    my $old_id = identity_of($node, 're611');
    $node->safe_psql('re611', 'DROP EXTENSION plexaridb');
    $node->safe_psql('re611', 'CREATE EXTENSION plexaridb');
    isnt(identity_of($node, 're611'), $old_id, 'the extension made again has a new identity');
    fill($node, 're611');
    my $oid = oid_of($node, 're611');
    my @before = files_of($node, $oid);
    ok(scalar(grep { /\.bin$/ } @before) == 1, 'the new identity has a base');
    $node->stop('immediate');
    $node->start;
    my %after = map { $_ => 1 } files_of($node, $oid);
    is(join(',', grep { !$after{$_} } @before), '',
       'redo of the older identity\'s record removes none of the newer identity\'s files');
    is(graph_of($node, 're611'), 'S1,S2,S3,S4,S5,S6|6', 'and the graph is whole');
}

# An identity this transaction wrote is not yet the database's: DROP
# EXTENSION and CREATE EXTENSION in one transaction that uses the store
# and rolls back must leave the committed identity's files, through a crash
# too.
{
    $node->safe_psql('postgres', 'CREATE DATABASE rb2_611');
    $node->safe_psql('rb2_611', 'CREATE EXTENSION plexaridb');
    fill($node, 'rb2_611');
    my $oid = oid_of($node, 'rb2_611');
    my @before = files_of($node, $oid);
    my ($rc, $out, $err) = $node->psql('rb2_611', q{
        BEGIN;
        DROP EXTENSION plexaridb;
        CREATE EXTENSION plexaridb;
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (1, 'Gone611', ARRAY['Gone611'], '{"ssn": "G1"}');
        SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (n) RETURN n');
        SELECT plexaridb.pdb_graph_store_build();
        ROLLBACK;});
    like($node->safe_psql('rb2_611', 'SELECT 1'), qr/1/, 'the session after the rollback connects');
    note("rolled-back transaction: rc=$rc err=$err");
    is(graph_of($node, 'rb2_611'), 'S1,S2,S3,S4,S5,S6|6',
       'a rolled-back re-creation of the extension leaves the graph whole');
    my %kept = map { $_ => 1 } files_of($node, $oid);
    is(join(',', grep { !$kept{$_} } @before), '', 'and every file of the committed identity');
    $node->stop('immediate');
    $node->start;
    is(graph_of($node, 'rb2_611'), 'S1,S2,S3,S4,S5,S6|6', 'through a crash too');
}

# A backend keeps its identity across transactions, so a re-creation of
# the extension by another session must not slip in while one of its
# transactions uses the store: that transaction holds the identity table,
# DROP EXTENSION waits for it, and the backend's next transaction reads
# the new identity.  Its files are then stamped with the new identity, and
# a crash keeps them.
{
    $node->safe_psql('postgres', 'CREATE DATABASE lk611');
    $node->safe_psql('lk611', 'CREATE EXTENSION plexaridb');
    fill($node, 'lk611');
    my $old_id = identity_of($node, 'lk611');
    my $s1 = $node->background_psql('lk611', on_error_stop => 0);
    my $s2 = $node->background_psql('lk611', on_error_stop => 0);
    $s1->query_safe('BEGIN');
    $s1->query_safe('SELECT count(*) FROM plexaridb.pdb_nodes');
    my $s2_pid = $s2->query_safe('SELECT pg_backend_pid()');
    $s2->query_until(qr/dropping/, "\\echo dropping\nDROP EXTENSION plexaridb;\n");
    ok($node->poll_query_until('lk611',
           "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = $s2_pid"),
       'DROP EXTENSION waits for a transaction that used the store');
    $s1->query_safe('COMMIT');
    $s2->query_safe('CREATE EXTENSION plexaridb');
    $s2->quit;
    my $new_id = identity_of($node, 'lk611');
    isnt($new_id, $old_id, 'the extension made again has a new identity');
    $node->safe_psql('lk611', q{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (1, 'New611', ARRAY['New611'], '{"ssn": "N1"}')});
    # The first backend, in a new transaction: the new identity's graph,
    # and a build stamped with it.
    is($s1->query_safe(q{SELECT string_agg(r->>'s', ',')
                           FROM plexaridb.pdb_cypher('MATCH (n) RETURN n.ssn AS s') r}),
       'N1', 'the waiting backend\'s next transaction reads the new identity\'s graph');
    $s1->query_safe('SELECT plexaridb.pdb_graph_store_build()');
    $s1->quit;
    my $oid = oid_of($node, 'lk611');
    my $base = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${oid}_1.bin";
    open(my $fh, '<:raw', $base) or die "open $base: $!";
    my $hdr;
    read($fh, $hdr, 216);
    close($fh);
    (my $hex = $new_id) =~ s/-//g;
    is(unpack('H*', substr($hdr, 192, 16)), $hex, 'its base carries the new identity');
    $node->stop('immediate');
    $node->start;
    is(graph_of($node, 'lk611'), 'N1|1', 'and a crash keeps it');
}
$node->stop;

# ===================================================================
# A standby: it keeps a dropped database's files, and the new database's
# identity record removes them; a promotion reads none of them
# ===================================================================
my $primary = PostgreSQL::Test::Cluster->new('identity_primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', $conf);
$primary->start;
$primary->safe_psql('postgres', 'CREATE DATABASE tmpl611');
$primary->safe_psql('tmpl611', 'CREATE EXTENSION plexaridb');
$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('identity_standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->append_conf('postgresql.conf', 'checkpoint_timeout = 1h');
$standby->start;

{
    $primary->safe_psql('postgres', 'CREATE DATABASE sv611 TEMPLATE tmpl611');
    fill($primary, 'sv611');
    my $oid = oid_of($primary, 'sv611');
    $primary->wait_for_replay_catchup($standby);
    is(graph_of($standby, 'sv611'), 'S1,S2,S3,S4,S5,S6|6', 'the standby reads the graph');
    $primary->safe_psql('postgres', 'DROP DATABASE sv611');
    $primary->wait_for_replay_catchup($standby);
    ok(scalar(files_of($standby, $oid)) >= 2,
       'after DROP DATABASE the standby still holds the dropped store\'s journal');

    # The OID again on the primary: its identity record reaches the standby
    # ahead of the new store's entries, and redo removes the old files.
    $primary->safe_psql('postgres', "CREATE DATABASE sr611 OID = $oid TEMPLATE tmpl611");
    $primary->safe_psql('sr611', q{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (1, 'Mine611', ARRAY['Mine611'], '{"ssn": "M1"}')});
    $primary->wait_for_replay_catchup($standby);
    is(graph_of($standby, 'sr611'), 'M1|1',
       'the standby reads only the new database\'s graph under the reused OID');
    ok($standby->log_contains(
           qr/redo removed \d+ graph store file\(s\) of database $oid that belong to another store identity/),
       'redo of the identity record removed the dropped store\'s files on the standby');
    is(graph_of($primary, 'sr611'), 'M1|1', 'as the primary does');
}

# A standby restarted from a restartpoint before the identity record: the
# record is replayed over the new store's files and removes none of them.
{
    $primary->safe_psql('postgres', 'CHECKPOINT');
    $primary->wait_for_replay_catchup($standby);
    $standby->safe_psql('postgres', 'CHECKPOINT');      # a restartpoint here
    $primary->safe_psql('postgres', 'CREATE DATABASE rp611 TEMPLATE tmpl611');
    fill($primary, 'rp611');
    $primary->wait_for_replay_catchup($standby);
    is(graph_of($standby, 'rp611'), 'S1,S2,S3,S4,S5,S6|6', 'the standby reads the new store');
    $standby->stop('immediate');
    $standby->start;
    $primary->wait_for_replay_catchup($standby);
    is(graph_of($standby, 'rp611'), 'S1,S2,S3,S4,S5,S6|6',
       'after a restart from before the identity record, nothing of the store is lost');
}

# A dropped database's files kept by the standby, then a promotion and the
# OID reused on the promoted standby.
{
    $primary->safe_psql('postgres', 'CREATE DATABASE pv611 TEMPLATE tmpl611');
    fill($primary, 'pv611');
    my $oid = oid_of($primary, 'pv611');
    $primary->wait_for_replay_catchup($standby);
    $primary->safe_psql('postgres', 'DROP DATABASE pv611');
    $primary->wait_for_replay_catchup($standby);
    $standby->restart;
    ok(scalar(files_of($standby, $oid)) >= 2, 'the standby keeps them across a restart');
    $standby->promote;
    $standby->safe_psql('postgres', "CREATE DATABASE pr611 OID = $oid TEMPLATE tmpl611");
    is(graph_of($standby, 'pr611'), '|0',
       'promoted, a database with the dropped OID reads none of the dropped graph');
    is(scalar(grep { /\.delta\.\d+$|\.blob\./ } files_of($standby, $oid)), 0,
       'and the dropped store\'s journal and blob log are gone');
}
$standby->stop;
$primary->stop;

# ===================================================================
# pg_upgrade with the store directory shared by the two clusters
# ===================================================================
{
    my $shared = PostgreSQL::Test::Utils::tempdir;
    my $uconf = $conf . "plexaridb.store_directory = '$shared'\n";
    my $old = PostgreSQL::Test::Cluster->new('identity_up_old');
    $old->init(extra => ['--data-checksums']);
    $old->append_conf('postgresql.conf', $uconf);
    $old->start;
    $old->safe_psql('postgres', 'CREATE DATABASE up611');
    $old->safe_psql('up611', 'CREATE EXTENSION plexaridb');
    fill($old, 'up611');
    my $before = graph_of($old, 'up611');
    my $id = identity_of($old, 'up611');
    $old->stop;

    my $new = PostgreSQL::Test::Cluster->new('identity_up_new');
    $new->init(extra => ['--data-checksums']);
    $new->append_conf('postgresql.conf', $uconf);
    my $workdir = PostgreSQL::Test::Utils::tempdir;
    chdir $workdir;
    command_ok([ $new->config_data('--bindir') . '/pg_upgrade_plexaridb.sh',
                 '-d', $old->data_dir, '-D', $new->data_dir,
                 '-b', $old->config_data('--bindir'), '-B', $new->config_data('--bindir'),
                 '-s', $new->host, '-p', $old->port, '-P', $new->port, '--no-sync', '--copy' ],
               'pg_upgrade with the store directory shared runs');
    $new->start;
    is(identity_of($new, 'up611'), $id, 'the identity comes across with the database');
    is(graph_of($new, 'up611'), $before, 'the upgraded cluster reads the whole graph');
    $new->stop;
}

done_testing();
