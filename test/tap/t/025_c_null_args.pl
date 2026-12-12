# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# No SQL-callable C function crashes on a NULL argument.  A C function
# that is not STRICT is called with NULL wherever its caller writes one,
# and one that reads a text, array or jsonb argument without testing it
# dereferences a NULL datum: a call such as pdb_cypher(NULL) would take the
# backend down, and with it every session of the cluster.  Every C function
# of the extension is STRICT, or tests each argument before it reads it
# (scripts/check-c-null-args.sh holds the source to that).
#
# This calls every C function of the extension that is not STRICT, from
# the catalog, once with every argument NULL and once per argument with
# that one NULL and plain values in the others; then every set-returning
# C function on the empty graph, where one that returns before building
# its result set can crash the backend the same way.  Each call runs in a
# session of its own under a statement timeout.  A call may raise; none
# may take the backend down.  It runs in a throwaway cluster of its own,
# never the regress cluster: if a guard failed, only this cluster would
# restart.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('cnullargs');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "restart_after_crash = on");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');

# A plain value per argument type; any other type is passed as NULL.
my %sample = (
    'text' => q{'x'}, 'name' => q{'x'}, 'varchar' => q{'x'},
    'int2' => '1', 'int4' => '1', 'int8' => '1', 'oid' => '1',
    'float4' => '0.5', 'float8' => '0.5', 'numeric' => '0.5',
    'bool' => 'false', 'jsonb' => q{'{}'}, 'json' => q{'{}'},
    'timestamptz' => 'now()', 'timestamp' => 'now()', 'date' => 'current_date',
    'interval' => q{'1 second'},
    '_text' => q{'{}'}, '_int2' => q{'{}'}, '_int4' => q{'{}'},
    '_int8' => q{'{}'}, '_float4' => q{'{}'}, '_float8' => q{'{}'},
    '_jsonb' => q{'{}'}, '_bool' => q{'{}'},
);

# Every C function of the extension that is not STRICT and takes an
# argument, with its argument types (triggers take none from SQL).
my $list = $node->safe_psql('postgres', q{
    SELECT p.oid || '|' || quote_ident(n.nspname) || '.' || quote_ident(p.proname) || '|'
        || coalesce((SELECT string_agg(format_type(t, NULL) || ':' || ty.typname, ',' ORDER BY i)
                     FROM unnest(p.proargtypes) WITH ORDINALITY a(t, i)
                     JOIN pg_type ty ON ty.oid = a.t), '')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                    AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
    JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'plexaridb'
    WHERE p.prolang = (SELECT oid FROM pg_language WHERE lanname = 'c')
      AND NOT p.proisstrict AND p.prokind = 'f' AND p.pronargs > 0
      AND p.prorettype <> 'trigger'::regtype
    ORDER BY p.proname, p.oid
});
my @functions = grep { length } split /\n/, $list;
cmp_ok(scalar(@functions), '>', 0, 'the extension has C functions that are not STRICT');

my ($calls, @crashed) = (0);
foreach my $f (@functions)
{
    my ($oid, $fname, $argspec) = split /\|/, $f, 3;
    my @args = map { [split /:/, $_, 2] } split /,/, $argspec;
    my @variants;
    push @variants, [map { "NULL::$_->[0]" } @args];
    foreach my $i (0 .. $#args)
    {
        push @variants, [map {
            my $a = $args[$_];
            ($_ == $i || !exists $sample{$a->[1]})
              ? "NULL::$a->[0]" : "$sample{$a->[1]}::$a->[0]"
        } 0 .. $#args];
    }
    foreach my $v (@variants)
    {
        my $call = "$fname(" . join(', ', @$v) . ")";
        my ($ret, $out, $err) = $node->psql('postgres',
            "SET statement_timeout = '10s'; "
              . "SELECT count(*) FROM (SELECT $call AS r) s");
        $calls++;
        if ($err =~ /server closed the connection|terminating connection because of crash|connection to server was lost/)
        {
            push @crashed, $call;
            $node->poll_query_until('postgres', 'SELECT 1', '1');
        }
    }
}
note("$calls calls over " . scalar(@functions) . " functions");
is(join("\n", @crashed), '', 'no call with a NULL argument crashes the backend');

# Every set-returning C function of the extension, on the empty graph:
# with no argument where each has a default, and with a plain value in
# each (an empty array among them).  A function that returns before it
# builds its result set, on no input, would be read as one row of its
# result type built from a null pointer.
my $srfs = $node->safe_psql('postgres', q{
    SELECT p.oid || '|' || quote_ident(n.nspname) || '.' || quote_ident(p.proname) || '|'
        || (p.pronargdefaults = p.pronargs)::text || '|'
        || coalesce((SELECT string_agg(format_type(t, NULL) || ':' || ty.typname, ',' ORDER BY i)
                     FROM unnest(p.proargtypes) WITH ORDINALITY a(t, i)
                     JOIN pg_type ty ON ty.oid = a.t), '')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                    AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
    JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'plexaridb'
    WHERE p.prolang = (SELECT oid FROM pg_language WHERE lanname = 'c')
      AND p.proretset AND p.prokind = 'f'
    ORDER BY p.proname, p.oid
});
my ($empty_calls, @empty_crashed) = (0);
foreach my $f (grep { length } split /\n/, $srfs)
{
    my ($oid, $fname, $all_default, $argspec) = split /\|/, $f, 4;
    my @args = map { [split /:/, $_, 2] } split /,/, $argspec;
    my @calls;
    push @calls, "$fname()" if $all_default eq 'true';
    push @calls, "$fname(" . join(', ', map {
        exists $sample{$_->[1]} ? "$sample{$_->[1]}::$_->[0]" : "NULL::$_->[0]"
    } @args) . ")" if @args;
    foreach my $call (@calls)
    {
        my ($ret, $out, $err) = $node->psql('postgres',
            "SET statement_timeout = '10s'; "
              . "SELECT count(*) FROM (SELECT $call AS r) s");
        $empty_calls++;
        if ($err =~ /server closed the connection|terminating connection because of crash|connection to server was lost/)
        {
            push @empty_crashed, $call;
            $node->poll_query_until('postgres', 'SELECT 1', '1');
        }
    }
}
note("$empty_calls calls of set-returning functions on the empty graph");
is(join("\n", @empty_crashed), '',
    'no set-returning function crashes the backend on empty input');
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'the server is still up');

my $log = slurp_file($node->logfile);
unlike($log, qr/terminated by signal/, 'no backend was terminated by a signal');

$node->stop;
done_testing();
