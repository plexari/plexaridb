# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A parallel plan's workers get the base and the writes of the plan that
# launches them, whatever other portal the session started in between.
#
# The leader names its store base, and the uncommitted writes it ships, in
# plexaridb.parallel_leader_base, a transaction-local setting the workers
# inherit when they launch.  Workers launch when the plan runs, not when it
# starts, and over the extended protocol a client can start (bind) portal
# P1, a parallel scan of a store table, then bind P2, a parallel plan over a
# heap table only, and only then execute P1.  Were the base named at
# executor start, P1's workers would inherit P2's name -- none -- and scan
# without the transaction's writes.  So the base is named as each plan
# runs, and the name before it comes back when the run ends.
#
# psql cannot bind two named portals, so this test speaks the protocol
# itself over the cluster's socket.

use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('parallel_portals');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9439000 + i, 'TapPortal', ARRAY['TapPortal'] FROM generate_series(1, 20000) i;
    SELECT pdb_graph_store_build();
    ANALYZE pdb_nodes;
    CREATE TABLE public.tap_portal_heap AS SELECT i AS id FROM generate_series(1, 200000) i;
    ANALYZE public.tap_portal_heap;
});

# --- a minimal frontend for the extended protocol ---------------------------
my $sock = IO::Socket::UNIX->new(
    Type => SOCK_STREAM,
    Peer => $node->host . '/.s.PGSQL.' . $node->port)
  or die "connect: $!";
my $user = getpwuid($<);

sub send_msg
{
    my ($type, $body) = @_;
    print $sock (defined $type ? $type : '') . pack('N', length($body) + 4) . $body;
}

# Messages until ReadyForQuery: the DataRow values and the error, if any.
sub read_until_ready
{
    my (@rows, $error);
    while (1)
    {
        my ($type, $len, $body);
        read($sock, $type, 1) == 1 or die "connection closed";
        read($sock, $len, 4) == 4 or die "short read";
        $len = unpack('N', $len) - 4;
        $body = '';
        while (length($body) < $len)
        {
            my $chunk;
            read($sock, $chunk, $len - length($body)) or die "short read";
            $body .= $chunk;
        }
        if ($type eq 'D')
        {
            my $n = unpack('n', substr($body, 0, 2));
            my $off = 2;
            my @vals;
            for (1 .. $n)
            {
                my $vlen = unpack('l>', substr($body, $off, 4));
                $off += 4;
                push @vals, $vlen < 0 ? undef : substr($body, $off, $vlen);
                $off += $vlen if $vlen > 0;
            }
            push @rows, \@vals;
        }
        elsif ($type eq 'E')
        {
            my %f = map { substr($_, 0, 1) => substr($_, 1) } grep { length } split /\0/, $body;
            $error = "$f{C}: $f{M}";
        }
        return (\@rows, $error) if $type eq 'Z';
    }
}

sub simple
{
    send_msg('Q', $_[0] . "\0");
    return read_until_ready();
}

sub parse_bind
{
    my ($stmt, $portal, $sql) = @_;
    send_msg('P', "$stmt\0$sql\0" . pack('n', 0));
    send_msg('B', "$portal\0$stmt\0" . pack('n', 0) . pack('n', 0) . pack('n', 0));
    send_msg('S', '');
    return read_until_ready();
}

sub execute
{
    my ($portal) = @_;
    send_msg('E', "$portal\0" . pack('N', 0));
    send_msg('S', '');
    return read_until_ready();
}

send_msg(undef, pack('N', 196608) . "user\0$user\0database\0postgres\0\0");
my (undef, $err) = read_until_ready();
is($err, undef, 'the protocol session starts');

my $count_sql = q{SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = 'TapPortal'};
(undef, $err) = simple(q{
    SET max_parallel_workers_per_gather = 2;
    SET parallel_setup_cost = 0;
    SET parallel_tuple_cost = 0;
    SET min_parallel_table_scan_size = 0;
    SET seq_page_cost = 0;
});
is($err, undef, 'parallel settings');
my ($plan) = simple("EXPLAIN (COSTS OFF) $count_sql");
like(join("\n", map { $_->[0] } @$plan), qr/Parallel Seq Scan on pdb_nodes/,
     'P1\'s query is a parallel scan of a store table');
my ($heap_plan) = simple(q{EXPLAIN (COSTS OFF) SELECT count(*) FROM tap_portal_heap WHERE id > 0});
like(join("\n", map { $_->[0] } @$heap_plan), qr/Parallel Seq Scan on tap_portal_heap/,
     'P2\'s query is a parallel scan of a heap table');

# The statement planned before the transaction writes (a plan made after
# its writes is serial) and cached generic; then the write; then P1 bound
# from it, which sees the write; then P2 bound; then P1 executed.  Its
# workers must read the base and the write its own run names.
(undef, $err) = simple('SET plan_cache_mode = force_generic_plan');
is($err, undef, 'generic plans');
(undef, $err) = simple('BEGIN');
is($err, undef, 'begin');
(undef, $err) = parse_bind('s1', 'p0', $count_sql);
is($err, undef, 'the parallel plan is cached before the write');
my ($rows0) = execute('p0');
is($rows0->[0][0], '20000', 'before the write');
(undef, $err) = simple(q{
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    VALUES (9459001, 'TapPortal', ARRAY['TapPortal']);
});
is($err, undef, 'the transaction writes a node');
send_msg('B', "p1\0s1\0" . pack('n', 0) . pack('n', 0) . pack('n', 0));
send_msg('S', '');
(undef, $err) = read_until_ready();
is($err, undef, 'P1 bound from the cached plan, after the write');
(undef, $err) = parse_bind('s2', 'p2', q{SELECT count(*) FROM tap_portal_heap WHERE id > 0});
is($err, undef, 'P2 bound');
my ($rows, $p1_err) = execute('p1');
is($p1_err, undef, 'P1 runs');
is($rows->[0][0], '20001', 'P1\'s workers read the transaction\'s write: the exact count');
my ($rows2, $p2_err) = execute('p2');
is($rows2->[0][0], '200000', 'P2 answers');
(undef, $err) = simple('ROLLBACK');
is($err, undef, 'rollback');

send_msg('X', '');
close($sock);
$node->stop;
done_testing();
