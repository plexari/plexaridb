# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A MERGE under REPEATABLE READ refuses, with a serialization failure, when
# a creator of its pattern may have committed where its snapshot cannot see
# it.  The engine remembers recent creators in one shared-memory table for
# the whole server; when the table forgets a creator that some snapshot
# might not see, later MERGEs are refused rather than risk a duplicate.
# That caution belongs to the database the forgotten creator wrote in:
# MERGEs in one database must not refuse the MERGEs of another.
#
# Two cases, each from a transaction whose snapshot is taken before the
# churn, merging patterns nobody else creates:
#   1. the churn is in another database: the MERGEs create their rows;
#   2. the churn is in the same database: many are refused, as before.
# The churn is several sessions at once, each many small transactions, enough
# creators to push earlier ones out of most sets of the table while the
# waiting snapshot keeps them all live.  Not every set is reached, and the
# table keeps a few horizons a set that databases hashing to one share, so
# neither case is all or nothing: three quarters must be created in the
# first, where almost none was while every database shared one horizon,
# and a third refused in the second, where none would be had the split
# gone too far.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('merge_creators');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

foreach my $db ('merge_a', 'merge_b')
{
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres', "ALTER DATABASE $db SET search_path = plexaridb, public");
}

# MERGE each of n patterns in a subtransaction of its own; how many created
# their row, and how many were refused with a serialization failure.
$node->safe_psql('merge_a', q{
    CREATE FUNCTION public.merge_each(label text, n int, OUT created int, OUT refused int)
    LANGUAGE plpgsql AS $f$
    BEGIN
        created := 0;
        refused := 0;
        FOR i IN 1..n LOOP
            BEGIN
                PERFORM * FROM pdb_cypher('MERGE (x:' || label || ' {k: $k}) RETURN x',
                                          jsonb_build_object('k', i));
                created := created + 1;
            EXCEPTION WHEN serialization_failure THEN
                refused := refused + 1;
            END;
        END LOOP;
    END $f$;
});

# The churn: sessions at once, each committing many small transactions, one
# MERGE statement of a hundred patterns each, over labels of its own, so a
# later transaction's patterns push out an earlier one's or another
# session's.  One statement a transaction because a statement takes its
# patterns' locks in one order, and transactions that each ran several
# would deadlock on them.  A label holds a hundred nodes, so a MERGE
# searches a hundred and not all of them.  Bounded by count: the churn ends
# when its MERGEs are done, however slow the host, and the count of nodes
# it made is checked, since a session that failed would otherwise only
# make the churn smaller.
my $churn_sessions = 6;
my $churn_statements = 40;      # a session; a hundred patterns each
my $patterns = 64;
# A session waits through the whole churn; its timer is per query, and long
# enough for a host that runs many test files at once.
my $patience = 4 * $PostgreSQL::Test::Utils::timeout_default;

sub churn
{
    my ($db, $label) = @_;
    my @sessions;
    for my $s (1 .. $churn_sessions)
    {
        my $session = $node->background_psql($db, timeout => $patience);
        my $work = "\\echo churning\n";
        for my $j (1 .. $churn_statements)
        {
            $work .= "SELECT count(*) FROM pdb_cypher("
              . "'UNWIND range(1, 100) AS i MERGE (c:${label}_${s}_$j {k: i}) RETURN count(*)');\n";
        }
        $work .= "\\echo churned\n";
        $session->query_until(qr/churning/, $work);
        push @sessions, $session;
    }
    for my $session (@sessions)
    {
        $session->query_until(qr/churned/, '');
        $session->quit;
    }
    is($node->safe_psql($db, "SELECT count(*) FROM pdb_nodes WHERE node_type LIKE '${label}\\_%'"),
       $churn_sessions * $churn_statements * 100,
       "the churn in $db committed every MERGE");
}

sub merges_after_churn
{
    my ($churn_db, $label) = @_;
    my $session = $node->background_psql('merge_a', timeout => $patience);
    $session->set_query_timer_restart();
    $session->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    $session->query_safe('SELECT count(*) FROM pdb_nodes');
    churn($churn_db, "Churn$label");
    my $out = $session->query_safe(
        "SELECT created || ' ' || refused FROM public.merge_each('$label', $patterns)");
    $session->query_safe('ROLLBACK');
    $session->quit;
    return split(/ /, $out);
}

my ($created, $refused) = merges_after_churn('merge_b', 'Other');
cmp_ok($created, '>=', $patterns * 3 / 4,
    "another database's MERGE churn leaves this database's MERGEs alone ($created created, $refused refused)");

($created, $refused) = merges_after_churn('merge_a', 'Same');
cmp_ok($refused, '>=', $patterns / 3,
    "this database's own MERGE churn still refuses ($created created, $refused refused)");

$node->stop;
done_testing();
