# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A transaction never meets the store's first base in the middle of a scan.
#
# A transaction reads the base it began with until it ends: a pin holds the
# mapping across another session's build.  A transaction that began with
# no base has nothing to pin, so a first base published mid-scan would
# change what the rest of the scan reads: a DELETE of every relationship
# would leave some behind, or fail on its next row after a lock wait.
# Such a transaction refuses with a serialization failure (40001).  So no
# database reads without a base: CREATE EXTENSION builds an empty one, and
# a database without its store files -- a copy of a template -- publishes
# the same empty base on its first read (plexaridb.store_first_base), at
# the journal position a reader with no base replays from.  The first real
# build replaces it as any rebuild does.
#
# The scan is held in its middle deterministically: another session locks
# one relationship FOR UPDATE, the DELETE waits on it, a build runs, the
# lock goes.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use File::Basename qw(dirname);

my $node = PostgreSQL::Test::Cluster->new('first_base');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor until the part that tests it: the builds are the test's own.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# A backend killed below brings the server back by itself.
$node->append_conf('postgresql.conf', "restart_after_crash = on");
$node->start;

my $pause_key = sub { my ($n) = @_; return "x'5044425041555345'::bigint + $n"; };

# A database: new with the extension, or a copy of a template.
my $new_db = sub {
    my ($db, $template) = @_;
    $node->safe_psql('postgres',
        $template ? "CREATE DATABASE $db TEMPLATE $template" : "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb') unless $template;
    $node->safe_psql('postgres',
        "ALTER DATABASE $db SET search_path = plexaridb, public, pg_catalog");
};

# The base file of a database, as the server reads it (empty when absent).
my $base_bytes = sub {
    my ($db) = @_;
    return $node->safe_psql('postgres', qq{
        SELECT encode(pg_read_binary_file(
                   'pdb_csr/plexaridb_graph_store_' || oid || '_1.bin', 0, 1000000, true), 'hex')
          FROM pg_database WHERE datname = '$db'});
};
my $has_base = sub { my ($db) = @_; return $base_bytes->($db) ne '' ? 'yes' : 'no'; };
my $db_oid = sub {
    my ($db) = @_;
    return $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = '$db'");
};
# The temporary files of empty first bases a database has in the store
# directory.
my $first_tmp_files = sub {
    my ($db) = @_;
    my $oid = $db_oid->($db);
    return $node->safe_psql('postgres', qq{
        SELECT count(*) FROM pg_ls_dir('pdb_csr') f
         WHERE f LIKE 'plexaridb_graph_store_${oid}_1.bin.first.%'});
};

$new_db->('fb1');
is($node->safe_psql('fb1', q{
       SELECT count(*) FROM pdb_nodes;
       SELECT loaded::text || '/' || node_count FROM pdb_graph_store_health()}),
   "0\ntrue/0",
   'a new database has a base, empty, as soon as the extension is created');

# 100 nodes and 300 relationships, pending; one relationship's id to lock.
my $fill = sub {
    my ($db) = @_;
    $node->safe_psql($db, q{
        SELECT count(pdb_create_node(i, 'fb', '{}'::jsonb)) FROM generate_series(1, 100) i;
        SELECT count(pdb_create_edge(((i - 1) % 100) + 1, ((i * 7) % 100) + 1, 'FB'))
          FROM generate_series(1, 300) i});
    return $node->safe_psql($db,
        'SELECT edge_id FROM pdb_edges_topology ORDER BY edge_id OFFSET 150 LIMIT 1');
};
my $an_edge = sub {
    my ($db) = @_;
    return $node->safe_psql($db,
        'SELECT edge_id FROM pdb_edges_topology ORDER BY edge_id OFFSET 150 LIMIT 1');
};

# The DELETE of every relationship, held on the locked one while a build runs.
my $held_delete = sub {
    my ($db, $eid) = @_;
    my $c = $node->background_psql($db);
    $c->query_safe('BEGIN');
    $c->query_safe("SELECT edge_id FROM pdb_edges_topology WHERE edge_id = $eid FOR UPDATE");
    my $a = $node->background_psql($db, on_error_stop => 0);
    $a->query_safe('\set VERBOSITY verbose');
    my $apid = $a->query_safe('SELECT pg_backend_pid()');
    $a->query_until(qr/deleting/, "\\echo deleting\nDELETE FROM pdb_edges_topology;\n");
    $node->poll_query_until($db, qq{
        SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = $apid})
        or die 'the DELETE never waited on the lock';
    $node->safe_psql($db, 'SELECT pdb_graph_store_build()');
    $c->query_safe('COMMIT');
    $c->quit;
    $a->query('SELECT 1');
    my $err = $a->{stderr};
    $a->quit;
    return ($err, $node->safe_psql($db, 'SELECT count(*) FROM pdb_edges_topology'));
};

my ($err1, $left1) = $held_delete->('fb1', $fill->('fb1'));
is($err1, '', 'with the empty base, the DELETE held across the first build raises nothing');
is($left1, '0', 'and deletes every relationship');

# fb0, with no graph, is the template of the copies below.  Its base is
# rebuilt here so that it is a build's base: CREATE EXTENSION's own first
# read already publishes an empty first base, and its build then has
# nothing to do.
$new_db->('fb0');
$node->safe_psql('fb0', 'SELECT pdb_graph_store_build()');
my $ext_base = $base_bytes->('fb0');

# 1. A copy of the template has the extension but none of its store files.
#    Its first read publishes the empty base, the one a build of an empty
#    graph writes: every byte equal but the build's transaction horizon
#    (none: the base holds no row an xid could place), the journal
#    position and the build id.
$new_db->('fb2', 'fb0');
is($has_base->('fb2'), 'no', 'a copy of a template has no base');
$node->safe_psql('fb2', 'SELECT count(*) FROM pdb_nodes');
my $first_base = $base_bytes->('fb2');
my $masked = sub {
    my ($hex) = @_;
    my $b = pack('H*', $hex);
    # The header's build_xid_horizon (bytes 28-31), journal_seq,
    # build_id and journal_offset (bytes 88-103), and the store identity
    # and its record's LSN (bytes 192-215), and the build id again in the
    # file's last four bytes: the copy's own, not the template's.
    substr($b, 28, 4) = "\0" x 4;
    substr($b, 88, 16) = "\0" x 16;
    substr($b, 192, 24) = "\0" x 24;
    substr($b, -4) = "\0" x 4;
    return unpack('H*', $b);
};
ok($first_base ne '', 'its first read publishes a base');
ok($masked->($first_base) eq $masked->($ext_base),
   'the empty base equals the one a build of an empty graph writes, but for position, horizon, build id and identity');

# An empty first base is recognised by its header alone (no node, no entry,
# no transaction horizon), so a build of an empty graph must record a
# horizon: were it to write 0, a backend would take that build's base for
# an empty first base and map it under a view it does not match.
my $horizon = sub { return unpack('V', substr(pack('H*', $_[0]), 28, 4)); };
my $counts = sub { my $b = pack('H*', $_[0]); return unpack('l', substr($b, 8, 4)) . '/' . unpack('q', substr($b, 16, 8)); };
is($horizon->($first_base), 0, 'the empty first base records no horizon');
is($counts->($ext_base), '0/0', 'a build of an empty graph has no node and no entry');
isnt($horizon->($ext_base), 0, 'and records a horizon, so it is not taken for an empty first base');

my ($err2, $left2) = $held_delete->('fb2', $fill->('fb2'));
is($err2, '', 'in the copy, the DELETE held across the first full build raises nothing');
is($left2, '0', 'and deletes every relationship');

# 2. With plexaridb.store_first_base off, the copy reads without a base,
#    and the held DELETE refuses as a serialization failure the caller
#    retries.
$new_db->('fboff', 'fb0');
$node->safe_psql('postgres', 'ALTER DATABASE fboff SET plexaridb.store_first_base = off');
my ($err3, $left3) = $held_delete->('fboff', $fill->('fboff'));
like($err3, qr/ERROR:\s+40001: the graph store's first base was published while this transaction read without one/,
     'with the switch off and no base, the held DELETE refuses as a serialization failure');
is($left3, '300', 'and deletes nothing');
$node->safe_psql('fboff', 'DELETE FROM pdb_edges_topology');
is($node->safe_psql('fboff', 'SELECT count(*) FROM pdb_edges_topology'), '0',
   'the retry deletes every relationship');

# 3. A READ ONLY transaction's first read publishes it too: it writes a
#    file, not a row.
$new_db->('fbro', 'fb0');
$node->safe_psql('fbro', 'BEGIN READ ONLY; SELECT count(*) FROM pdb_nodes; COMMIT');
is($has_base->('fbro'), 'yes', 'a READ ONLY first read publishes the empty base');

# 4. A first read that pins before it maps -- a row fetched by id through
#    the access method -- publishes and maps it as well.
$new_db->('fbpin', 'fb0');
$node->safe_psql('fbpin', q{SET enable_seqscan = off;
    SELECT count(*) FROM pdb_nodes WHERE node_id = 1});
is($has_base->('fbpin'), 'yes', 'a first read by id publishes the empty base');

# 5. A build holding the build lock does not hold up a first read: the
#    empty base is published without the lock, and a transaction that
#    reads across that build's publish keeps its base (no 40001).
$new_db->('fbheld', 'fb0');
$node->safe_psql('postgres', 'ALTER DATABASE fbheld SET plexaridb.store_first_base = off');
$fill->('fbheld');
{
    my $t = $node->background_psql('fbheld');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(5) . ")");
    my $b = $node->background_psql('fbheld');
    my $bpid = $b->query_safe('SELECT pg_backend_pid()');
    $b->query_safe(q{SET plexaridb.debug_store_pause = 'rename'});
    $b->query_until(qr/building/, "\\echo building\nSELECT pdb_graph_store_build();\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $bpid})
        or die 'the build never paused at the rename';
    my $a = $node->background_psql('fbheld', on_error_stop => 0);
    $a->query_safe('SET plexaridb.store_first_base = on');
    $a->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    my $before = $a->query_safe('SELECT count(*) FROM pdb_edges_topology');
    is($before, '300', 'a first read while a build holds the build lock returns');
    is($has_base->('fbheld'), 'yes', 'and has published the empty base');
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(5) . ")");
    $t->quit;
    $b->query('SELECT 1');
    $b->quit;
    $a->{stderr} = '';
    my $after = $a->query('SELECT count(*) FROM pdb_edges_topology');
    $a->query(q{SELECT pdb_create_node(1001, 'fb', '{}'::jsonb) IS NOT NULL});
    $a->query('COMMIT');
    is("$after|$a->{stderr}", '300|',
       'the transaction reads on across that build\'s publish, without a 40001');
    $a->quit;
}

# 6. A TRUNCATE racing a first read: the read has written its empty base
#    at the journal's start and stops before it puts it in place; the
#    TRUNCATE rolls the journal, writes its floor, and stops before it
#    removes the base.  Put in place then, the empty base would replay
#    the truncated changes.  It is not: the floor moved.
$new_db->('fbtr', 'fb0');
$node->safe_psql('postgres', 'ALTER DATABASE fbtr SET plexaridb.store_first_base = off');
$fill->('fbtr');
{
    my $log_at = -s $node->logfile;
    my $t = $node->background_psql('fbtr');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(7) . ")");
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(4) . ")");
    my $w = $node->background_psql('fbtr', on_error_stop => 0);
    my $wpid = $w->query_safe('SELECT pg_backend_pid()');
    $w->query_safe('SET plexaridb.store_first_base = on');
    $w->query_safe(q{SET plexaridb.debug_store_pause = 'first_base'});
    $w->query_until(qr/reading/, "\\echo reading\nSELECT loaded FROM pdb_graph_store_health();\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $wpid})
        or die 'the first read never paused before putting its base in place';
    my $tr = $node->background_psql('fbtr', on_error_stop => 0);
    my $trpid = $tr->query_safe('SELECT pg_backend_pid()');
    $tr->query_safe(q{SET plexaridb.debug_store_pause = 'truncate'});
    $tr->query_until(qr/truncating/, "\\echo truncating\nTRUNCATE pdb_nodes;\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $trpid})
        or die 'the TRUNCATE never paused after its floor';
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(7) . ")");
    $w->query_until(qr/done/, "\\echo done\n");
    $w->quit;
    like(slurp_file($node->logfile, $log_at),
         qr/empty first base for database \d+ was not published: a TRUNCATE or a build changed the store/,
         'the empty base is not put in place over the TRUNCATE\'s floor');
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(4) . ")");
    $t->quit;
    $tr->query_until(qr/truncated/, "\\echo truncated\n");
    $tr->quit;
    is($node->safe_psql('fbtr', q{
           SELECT count(*) FROM pdb_nodes;
           SELECT count(*) FROM pdb_edges_topology}),
       "0\n0", 'no truncated node or relationship comes back');
}

# 7. Restart.  A copy never read gets its base on its first read after a
#    restart; a copy whose empty base exists maps it after a restart and
#    replays its pending changes over it.
$new_db->('fbrs1', 'fb0');
$new_db->('fbrs2', 'fb0');
$fill->('fbrs2');
is($has_base->('fbrs2'), 'yes', 'a copy that was written has its empty base');
$node->restart;
is($node->safe_psql('fbrs1', 'SELECT count(*) FROM pdb_nodes'), '0',
   'after a restart, a copy never read reads');
is($has_base->('fbrs1'), 'yes', 'and publishes its empty base');
is($node->safe_psql('fbrs2', q{
       SELECT count(*) FROM pdb_nodes;
       SELECT count(*) FROM pdb_edges_topology}),
   "100\n300", 'a copy with its empty base replays its pending changes after a restart');
my ($err4, $left4) = $held_delete->('fbrs2', $an_edge->('fbrs2'));
is("$err4|$left4", '|0', 'and its held DELETE across the first full build raises nothing');

# 8. A crash of a first read that has its empty base written and not yet
#    in place: after the restart there is no base, and the next read
#    publishes one; the pending changes are all there.
$new_db->('fbcr', 'fb0');
$node->safe_psql('postgres', 'ALTER DATABASE fbcr SET plexaridb.store_first_base = off');
$fill->('fbcr');
{
    my $t = $node->background_psql('fbcr');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(7) . ")");
    my $w = $node->background_psql('fbcr', on_error_stop => 0);
    my $wpid = $w->query_safe('SELECT pg_backend_pid()');
    $w->query_safe('SET plexaridb.store_first_base = on');
    $w->query_safe(q{SET plexaridb.debug_store_pause = 'first_base'});
    $w->query_until(qr/reading/, "\\echo reading\nSELECT count(*) FROM pdb_nodes;\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $wpid})
        or die 'the first read never paused before putting its base in place';
    # The reading backend itself is killed: the server restarts every
    # process and recovers, as after any backend's crash.  The postmaster
    # takes a moment to notice the death, and until it does the server
    # still answers; a query that succeeds then says nothing about the
    # recovery, and the statements after it would run into the restart.
    # So the wait is for the restart to begin, as the server logs it, and
    # then for a query to succeed.
    my $crash_off = -s $node->logfile;
    kill 'KILL', $wpid;
    eval { $t->quit; };
    eval { $w->quit; };
    $node->wait_for_log(qr/all server processes terminated; reinitializing/, $crash_off);
    # pg_isready reads no input: a psql that is refused can be gone before
    # the test has written its query, which ends the test with a broken pipe.
    my $up = 0;
    for (1 .. 1800)
    {
        last if $up = IPC::Run::run(['pg_isready', '-q', '-h', $node->host, '-p', $node->port]);
        select(undef, undef, undef, 0.1);
    }
    die 'the server never came back after the crash' unless $up;
}
is($has_base->('fbcr'), 'no', 'after a crash before it was put in place, there is no base');
is($first_tmp_files->('fbcr'), '1', 'and the killed process\'s temporary file is left');
$node->safe_psql('postgres', 'ALTER DATABASE fbcr RESET plexaridb.store_first_base');
is($node->safe_psql('fbcr', q{
       SELECT count(*) FROM pdb_nodes;
       SELECT count(*) FROM pdb_edges_topology}),
   "100\n300", 'the next read finds every pending change');
is($has_base->('fbcr'), 'yes', 'and publishes the empty base');
is($first_tmp_files->('fbcr'), '0', 'and the left temporary file is removed');
my ($err5, $left5) = $held_delete->('fbcr', $an_edge->('fbcr'));
is("$err5|$left5", '|0', 'and its held DELETE across the first full build raises nothing');

# 10. Two first readers at once.  One stops with its empty base written,
#     before it puts it in place; the other publishes its own and reads; the
#     first finds a base in place and maps it.  Neither transaction meets a
#     40001, though both go on to read and write across a full build.  The
#     first reads by id, a read that pins before it maps.
$new_db->('fbtwo', 'fb0');
$node->safe_psql('postgres', 'ALTER DATABASE fbtwo SET plexaridb.store_first_base = off');
$fill->('fbtwo');
$node->safe_psql('postgres', 'ALTER DATABASE fbtwo RESET plexaridb.store_first_base');
{
    my $t = $node->background_psql('fbtwo');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(7) . ")");
    my $w1 = $node->background_psql('fbtwo', on_error_stop => 0);
    my $w1pid = $w1->query_safe('SELECT pg_backend_pid()');
    $w1->query_safe(q{SET plexaridb.debug_store_pause = 'first_base'});
    $w1->query_safe('SET enable_seqscan = off');
    $w1->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    $w1->query_until(qr/reading/,
        "\\echo reading\nSELECT count(*) FROM pdb_nodes WHERE node_id = 7;\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $w1pid})
        or die 'the first reader never paused before putting its base in place';
    my $w2 = $node->background_psql('fbtwo', on_error_stop => 0);
    $w2->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    my $c2 = $w2->query_safe('SELECT count(*) FROM pdb_edges_topology');
    is($has_base->('fbtwo'), 'yes', 'the second reader publishes its empty base');
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(7) . ")");
    $t->quit;
    $w1->query_until(qr/resumed/, "\\echo resumed\n");
    $node->safe_psql('fbtwo', 'SELECT pdb_graph_store_build()');
    $w1->{stderr} = '';
    $w2->{stderr} = '';
    my $c1 = $w1->query('SELECT count(*) FROM pdb_edges_topology');
    $w1->query(q{SELECT pdb_create_node(3001, 'fb', '{}'::jsonb) IS NOT NULL});
    $w1->query('COMMIT');
    $c2 .= '/' . $w2->query('SELECT count(*) FROM pdb_edges_topology');
    $w2->query(q{SELECT pdb_create_node(3002, 'fb', '{}'::jsonb) IS NOT NULL});
    $w2->query('COMMIT');
    is("$c1|$w1->{stderr}", '300|',
       'the reader whose base lost the race maps the other\'s and reads across a build');
    is("$c2|$w2->{stderr}", '300/300|', 'and so does the reader whose base won');
    $w1->quit;
    $w2->quit;
}

# 11. A reader terminated while its empty base is written and not in
#     place leaves no temporary file.
$new_db->('fbterm', 'fb0');
{
    my $t = $node->background_psql('fbterm');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(7) . ")");
    my $w = $node->background_psql('fbterm', on_error_stop => 0);
    my $wpid = $w->query_safe('SELECT pg_backend_pid()');
    $w->query_safe(q{SET plexaridb.debug_store_pause = 'first_base'});
    $w->query_until(qr/reading/, "\\echo reading\nSELECT count(*) FROM pdb_nodes;\n");
    $node->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $wpid})
        or die 'the reader never paused before putting its base in place';
    is($first_tmp_files->('fbterm'), '1', 'a paused reader has its temporary file');
    $node->safe_psql('postgres', "SELECT pg_terminate_backend($wpid)");
    $node->poll_query_until('postgres',
        "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $wpid")
        or die 'the reader never ended';
    is($first_tmp_files->('fbterm'), '0', 'terminated, it leaves no temporary file');
    is($has_base->('fbterm'), 'no', 'and no base');
    eval { $w->quit; };
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(7) . ")");
    $t->quit;
}

# 12. Where an empty base would cement a gap or hide a fault, none is
#     published; the read goes on without a base, and the decline is
#     logged once for the session, not once per read.
my $csr_dir = $node->data_dir . '/pdb_csr';
my $put_file = sub {
    my ($path, $bytes) = @_;
    open(my $fh, '>', $path) or die "cannot write $path: $!";
    binmode $fh;
    print $fh $bytes;
    close $fh;
};
my $decline = sub {
    my ($db, $plant, $why, $label) = @_;
    $new_db->($db, 'fb0');
    $node->safe_psql('postgres', "ALTER DATABASE $db SET plexaridb.store_first_base = off");
    $fill->($db);
    my $base = "$csr_dir/plexaridb_graph_store_" . $db_oid->($db) . '_1.bin';
    $plant->($base);
    $node->safe_psql('postgres', "ALTER DATABASE $db RESET plexaridb.store_first_base");
    my $log_at = -s $node->logfile;
    $node->psql($db, q{
        SELECT count(*) FROM pdb_nodes;
        SELECT count(*) FROM pdb_edges_topology;
        SELECT loaded FROM pdb_graph_store_health()});
    my $log = slurp_file($node->logfile, $log_at);
    my $n = () = $log =~ /no empty first base for database \d+: \Q$why\E/g;
    is($n, 1, "$label: declined and logged once over three reads");
    is($has_base->($db), 'no', "$label: no base");
};
$decline->('fbbroken', sub { $put_file->("$_[0]" =~ s/\.bin$/.delta.broken/r, "planted\n"); },
           'its journal is marked broken', 'a journal marked broken');
$decline->('fbseg', sub { $put_file->("$_[0].seg1", ''); },
           'fold segments exist without a base', 'fold segments without a base');
$decline->('fbfloor', sub { $put_file->("$_[0].floor", 'xx'); },
           'its journal floor cannot be read', 'an unreadable floor');
$decline->('fbgap', sub {
               my ($base) = @_;
               my $journal = $base =~ s/\.bin$/.delta./r;
               # Renamed under the running server: a restart's redo would
               # write the first segment again from the WAL.
               rename("${journal}00000001", "${journal}00000002")
                   or die "cannot move the journal's first segment: $!";
           },
           'its journal no longer holds every change after the position',
           'a journal without its first segment');

# 13. A stray temporary file of a dead process does not pass for a store
#     file: a copy of a database that holds a graph still refuses, and the
#     file is removed.
$new_db->('fbg', 'fb0');
$fill->('fbg');
$node->safe_psql('fbg', 'SELECT pdb_graph_store_build()');
$new_db->('fbgcopy', 'fbg');
# A pid above the kernel's maximum: no process can have it.
my $pid_max = slurp_file('/proc/sys/kernel/pid_max');
chomp $pid_max;
$put_file->("$csr_dir/plexaridb_graph_store_" . $db_oid->('fbgcopy') . '_1.bin.first.' . ($pid_max + 1), 'x');
{
    my ($rc, $out, $err) = $node->psql('fbgcopy', 'SELECT count(*) FROM pdb_nodes');
    like($err, qr/the graph store of database "fbgcopy" is missing/,
         'a copy of a graph with a dead process\'s temporary file still refuses');
    is($first_tmp_files->('fbgcopy'), '0', 'and the temporary file is removed');
}

# 9. The janitor's first full build under a transaction that read the copy
#    first: no 40001.
$new_db->('fbjan', 'fb0');
{
    my $a = $node->background_psql('fbjan', on_error_stop => 0);
    $a->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    is($a->query_safe('SELECT count(*) FROM pdb_nodes'), '0', 'a transaction reads the copy');
    $fill->('fbjan');
    my $before = $node->safe_psql('fbjan',
        'SELECT coalesce(last_build_time::text, \'none\') FROM pdb_graph_store_health()');
    $node->append_conf('postgresql.conf', qq{
plexaridb.csr_janitor_enabled = on
plexaridb.csr_janitor_interval_ms = 200
plexaridb.csr_rebuild_min_entries = 1
});
    $node->reload;
    # The build holds back what the open transaction's snapshot does not
    # see, so its base may be empty; it is published all the same.
    $node->poll_query_until('fbjan', qq{
        SELECT coalesce(last_build_time::text, 'none') <> '$before'
          FROM pdb_graph_store_health()})
        or die 'the janitor never built the copy\'s store';
    $a->{stderr} = '';
    my $out = $a->query('SELECT count(*) FROM pdb_nodes');
    $a->query(q{SELECT pdb_create_node(2001, 'fb', '{}'::jsonb) IS NOT NULL});
    $a->query('COMMIT');
    is("$out|$a->{stderr}", '0|',
       'and reads and writes on across the janitor\'s first build, without a 40001');
    $a->quit;
    $node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off\n");
    $node->reload;
}

# The first-base statement runs again whenever the extension SQL is
# re-applied over a live database (the scripts/migrate-*-tam.sh swaps):
# over a database with a base it builds nothing.
my $first_base_sql = slurp_file(
    dirname(__FILE__) . '/../../../sql/extension/029_store_first_base.sql');
$node->safe_psql('fb1', 'TRUNCATE pdb_nodes');
$fill->('fb1');
$node->safe_psql('fb1', 'SELECT pdb_graph_store_build()');
my $built = $node->safe_psql('fb1', 'SELECT last_build_time FROM pdb_graph_store_health()');
$node->safe_psql('fb1', $first_base_sql);
is($node->safe_psql('fb1', 'SELECT last_build_time FROM pdb_graph_store_health()'), $built,
   're-applied over a database with a base, the first-base statement builds nothing');

# A copy of a database that holds a graph has none of its rows: it refuses
# rather than read empty, and gets no empty base (047_store_missing.pl).
$node->safe_psql('fb1', 'TRUNCATE pdb_nodes');
$fill->('fb1');
$new_db->('fb4', 'fb1');
my ($rc4, $out4, $err4b) = $node->psql('fb4', 'SELECT loaded FROM pdb_graph_store_health()');
like($err4b, qr/the graph store of database "fb4" is missing/,
     'a copy of a database with a graph refuses: its rows were the store\'s');
is($has_base->('fb4'), 'no', 'and gets no empty base');
($rc4, $out4, $err4b) = $node->psql('fb4', $first_base_sql);
like($err4b, qr/the graph store of database "fb4" is missing/,
     'and the first-base statement makes no empty base over it');

$node->stop;
done_testing();
