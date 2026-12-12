# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# AlgoSweep.pm -- every graph algorithm called over 5,000 nodes, one phase
# (one graph) per TAP file, so the phases run side by side under prove -j.
#
# An algorithm that keeps memory allocated while its SPI connection was open
# and uses it after SPI_finish reads freed memory; past 8 kB a chunk is its
# own malloc block, and freeing it again is a double free glibc aborts on.
# A graph of a few thousand nodes is enough to reach that size.  So every
# function 003_graph_algorithms.sql declares runs over 5,000 nodes -- with no
# edges, before and after a store build, and with a small component among
# isolated nodes -- with arguments made from its signature.  An ERROR is an
# answer, except one that shows a read of freed memory (a size or a pointer
# no allocation made); a backend killed by a signal is the failure.

package AlgoSweep;

use strict;
use warnings;
use Exporter 'import';
use FindBin;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(time);

our @EXPORT = qw(algo_sweep_phase);

my ($node, @algo_calls);

# The algorithms 003_graph_algorithms.sql declares, one call each.
sub algo_list
{
    my $algo_sql = "$FindBin::RealBin/../../../sql/extension/003_graph_algorithms.sql";
    open(my $algo_fh, '<', $algo_sql) or die "cannot read $algo_sql: $!";
    my $algo_text = do { local $/; <$algo_fh> };
    close($algo_fh);
    my %algo_names;
    $algo_names{lc $1} = 1
      while $algo_text =~ /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(/gi;
    my $name_list = join(',', map { "'$_'" } sort keys %algo_names);

    # One call per overload: each argument given a value of its type (a node id
    # 1, a count or depth 5, a factor 0.85, a label 'A'), defaults left out,
    # and a record result given its OUT columns or skipped.
    my $calls = $node->safe_psql('postgres', qq{
        SELECT p.oid, p.proname,
               format('%s(%s)', p.oid::regproc,
                      coalesce(string_agg(
                        CASE t.typname
                          WHEN 'int8' THEN '1' WHEN 'int4' THEN '5' WHEN 'int2' THEN '5'
                          WHEN 'float8' THEN '0.85' WHEN 'float4' THEN '0.85'
                          WHEN 'numeric' THEN '0.85' WHEN 'bool' THEN 'false'
                          WHEN 'text' THEN quote_literal('A') WHEN 'varchar' THEN quote_literal('A')
                          WHEN 'jsonb' THEN quote_literal('{}') || '::jsonb'
                          WHEN '_int8' THEN quote_literal('{1,2}') || '::bigint[]'
                          WHEN '_int4' THEN quote_literal('{1,2}') || '::int[]'
                          WHEN '_text' THEN quote_literal('{A}') || '::text[]'
                          WHEN '_float8' THEN quote_literal('{0.5}') || '::float8[]'
                          ELSE NULL END
                        || '::' || format_type(t.oid, NULL), ', ' ORDER BY a.ord), '')) AS call,
               bool_or(t.typname NOT IN ('int8','int4','int2','float8','float4','numeric','bool',
                                         'text','varchar','jsonb','_int8','_int4','_text','_float8'))
                 AS unsupported,
               p.proretset, p.prorettype = 'record'::regtype
                 AND coalesce(array_position(p.proargmodes, 'o'), 0) = 0
                 AND coalesce(array_position(p.proargmodes, 't'), 0) = 0 AS bare_record
          FROM pg_proc p
          LEFT JOIN LATERAL unnest(p.proargtypes[0:p.pronargs - p.pronargdefaults - 1])
                    WITH ORDINALITY a(typ, ord) ON true
          LEFT JOIN pg_type t ON t.oid = a.typ
         WHERE p.pronamespace = 'plexaridb'::regnamespace
           AND p.proname IN ($name_list)
           AND p.prokind = 'f'
         GROUP BY p.oid, p.proname, p.proretset, p.prorettype, p.proargmodes
         ORDER BY p.proname, p.oid
    });
    my $skipped;
    foreach my $line (split /\n/, $calls)
    {
        my ($oid, $name, $call, $unsupported, $retset, $bare) = split /\|/, $line;
        if ($unsupported eq 't') { $skipped++; next; }
        if ($bare eq 't')
        {
            # The one bare-record algorithm takes its row type from the caller.
            if ($name eq 'pdb_pagerank_stream')
            {
                push @algo_calls, [$name, "SELECT count(*) FROM $call AS t(node_id int, score float8)"];
            }
            else { $skipped++; }
            next;
        }
        push @algo_calls, [$name, $retset eq 't'
            ? "SELECT count(*) FROM (SELECT * FROM $call) s"
            : "SELECT $call IS NULL"];
    }
    cmp_ok(scalar(@algo_calls), '>=', 100,
        'the sweep calls the algorithms 003_graph_algorithms.sql declares (' .
        scalar(@algo_calls) . ' calls, ' . ($skipped // 0) . ' skipped)');
}

# A call ends within its statement_timeout and this margin, or the loop it
# runs reaches no interrupt check (a cancel is acted on at the next one).
my $cancel_margin = 5;

sub algo_sweep
{
    my ($phase, $edges, $timeout) = @_;
    my (@killed, @garbage, @uncancellable, @slow);
    my $cancelled = 0;
    $timeout //= 5;
    foreach my $c (@algo_calls)
    {
        my ($name, $sql) = @$c;
        my $log_offset = -s $node->logfile;
        my $timed_out = 0;
        my ($stdout, $stderr);
        my $t0 = time();
        # Each call in a transaction rolled back: an algorithm that writes
        # (the generators replace the graph) leaves the next one the
        # phase's graph.
        $node->psql('postgres',
            "BEGIN; SET LOCAL application_name = '$name'; "
              . "SET LOCAL statement_timeout = '${timeout}s'; $sql; ROLLBACK;",
            stdout => \$stdout, stderr => \$stderr,
            timeout => 30, timed_out => \$timed_out);
        my $elapsed = time() - $t0;
        $cancelled++ if defined $stderr && $stderr =~ /canceling statement due to statement timeout/;
        push @slow, sprintf('%s (%.1f s)', $name, $elapsed)
          if !$timed_out && $elapsed > $timeout + $cancel_margin;
        if ($timed_out)
        {
            # Still running when psql gives up at 30 s, well past its
            # statement timeout: the loop never checks for interrupts.  An immediate stop ends the backend
            # (SIGQUIT needs no interrupt check); the sweep goes on.
            push @uncancellable, $name;
            $node->stop('immediate', fail_ok => 1);
            $node->start;
        }
        my $log = slurp_file($node->logfile, $log_offset);
        # A size no allocation asked for, or a pointer no allocation gave.
        # The largest real request here is an n*n matrix of doubles, about
        # 200 MB at 5,000 nodes: under the 1 GB limit, so the first message
        # means a garbage size.  More nodes would need that bound rechecked.
        push @garbage, $name
          if $log =~ /invalid memory alloc request size|pfree called with invalid pointer|could not find block containing chunk|unrecognized memory context/;
        if ($log =~ /terminated by signal/)
        {
            # A test cluster does not restart after a crash: its postmaster
            # exits.  Stop it if it is still on the way down, start it again
            # and go on, so one run names every algorithm that kills.
            push @killed, $name;
            $node->stop('immediate', fail_ok => 1);
            $node->start;
        }
    }
    is(join(', ', @killed), '', "$phase: no algorithm kills its backend");
    is(join(', ', @garbage), '', "$phase: no algorithm reads a size or pointer from freed memory");
    # An algorithm whose loops never check for interrupts ignores
    # statement_timeout and pg_cancel_backend: it runs on, holding a core.
    is(join(', ', @uncancellable), '', "$phase: every algorithm honours statement_timeout");
    is(join(', ', @slow), '',
        "$phase: every call ends within ${timeout} s + ${cancel_margin} s ($cancelled cancelled)");
    is($node->safe_psql('postgres',
            'SELECT (SELECT count(*) FROM pdb_nodes) || \'/\' || (SELECT count(*) FROM pdb_edges)'),
        "5000/$edges", "$phase: every call ran on the phase's graph");
}

# Each phase starts from its own graph: some algorithms write.
sub algo_graph
{
    my ($edges, $build, $dense) = @_;
    $node->safe_psql('postgres', 'DELETE FROM pdb_edges');
    $node->safe_psql('postgres', 'DELETE FROM pdb_nodes');
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT i, 'A', ARRAY['A'], jsonb_build_object('i', i)
          FROM generate_series(1, 5000) AS i
    });
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT i, i, i + 1, 'link' FROM generate_series(1, $edges) AS i
    }) if $edges && !$dense;
    # Four edges from each node, spread over the graph: work that grows
    # with the graph runs long enough to meet a short statement_timeout.
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT (i - 1) * 4 + k, i, ((i * m) % 5000) + 1, 'link'
          FROM generate_series(1, 5000) AS i,
               unnest(ARRAY[7, 13, 31, 101]) WITH ORDINALITY AS s(m, k)
         WHERE ((i * m) % 5000) + 1 <> i
    }) if $dense;
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()') if $build;
}

# The phases, each from a graph of its own: (label, edges, build, dense,
# statement_timeout).
my %PHASES = (
    isolated       => ['5,000 isolated nodes, no store build', 0, 0, 0],
    isolated_built => ['5,000 isolated nodes, store built', 0, 1, 0],
    path           => ['a 101-node path among 4,899 isolated nodes', 100, 1, 0],
    dense          => ['5,000 nodes and their spread edges, a 1 s statement_timeout', 0, 1, 1, 1],
);

# One phase on a cluster of its own.
sub algo_sweep_phase
{
    my ($phase) = @_;
    my ($label, $edges, $build, $dense, $timeout) = @{ $PHASES{$phase} or die "no phase $phase" };
    $node = PostgreSQL::Test::Cluster->new('primary');
    $node->init;
    # The edge topology is store-backed: its writes need the shared delta
    # pool, which exists only when plexaridb is preloaded.
    $node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
    # The janitor (the background worker that builds the store after
    # writes) has a TAP test of its own: a build of its own beside this
    # test's explicit builds would skip them with a NOTICE
    # (check-tap-janitor.sh holds every store-building TAP test to this).
    $node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
    $node->start;
    $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres',
        'ALTER DATABASE postgres SET search_path = plexaridb, public');
    algo_list();
    algo_graph($edges, $build, $dense);
    $edges = $node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges') if $dense;
    algo_sweep($label, $edges, $timeout);
    $node->stop;
}

1;
