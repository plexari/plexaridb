# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A caught error leaves the executor as the normal exit would have.
# CALL { } IN TRANSACTIONS ... ON ERROR CONTINUE catches each failed
# batch's error and goes on.  An error copied inside the error's own memory
# and freed after the flush, or a feed left pointing at a dead frame, would
# crash the backend a few failed batches later, and with it every session
# of the cluster.  The apoc text and JSON helpers catch errors the same way.
# (scripts/check-exec-restore.sh holds the source to the rule.)
#
# Each statement below runs in a session of its own and must complete,
# and the cluster's log must show no backend terminated by a signal.  It
# runs in a throwaway cluster of its own, never the regress cluster: if the
# handling failed, only this cluster would restart.  The regress test
# plexaridb_cypher_call_intx pins the answers.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use IPC::Run;

my $node = PostgreSQL::Test::Cluster->new('callintxerr');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "restart_after_crash = on");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_cypher('UNWIND range(1, 6) AS i CREATE (:T26W {i: i, d: i % 3})')
});

my @statements = (
    # One-row batches, with the failing row at every position of the input.
    q{UNWIND range(0, 20) AS x CALL { WITH x CREATE (:T26N {v: 10 / (x % 3)}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN x, x * 10 AS y},
    q{UNWIND [0, 1, 2] AS x CALL { WITH x CREATE (:T26N {v: 10 / x}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN x, x * 10 AS y},
    q{UNWIND [1, 0, 2] AS x CALL { WITH x CREATE (:T26N {v: 10 / x}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN x, x * 10 AS y},
    q{UNWIND [1, 2, 0] AS x CALL { WITH x CREATE (:T26N {v: 10 / x}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN x, x * 10 AS y},
    # Batches of several rows, with a later clause reading the feed.
    q{UNWIND range(0, 11) AS x CALL { WITH x CREATE (n:T26N {v: 10 / (x % 4)}) RETURN n } IN TRANSACTIONS OF 3 ROWS ON ERROR CONTINUE WITH x, n MATCH (m:T26N {v: 10}) RETURN x, n.v AS v, count(m) AS c},
    q{UNWIND range(0, 11) AS x CALL { WITH x CREATE (:T26N {k: x}) CREATE (:T26N {v: 10 / (x % 5)}) } IN TRANSACTIONS OF 2 ROWS ON ERROR CONTINUE WITH x MATCH (m:T26N) RETURN count(*) AS c},
    q{UNWIND range(0, 11) AS x CALL { WITH x CREATE (:T26N {v: 10 / (x % 3)}) } IN TRANSACTIONS OF 4 ROWS ON ERROR BREAK RETURN x},
    # A delete the failed batch rolls back, then the rows read again.
    q{MATCH (u:T26W) WITH u, u.d AS d ORDER BY u.i CALL { WITH u, d DETACH DELETE u WITH d RETURN 10 / d AS q } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE WITH count(*) AS n MATCH (w:T26W) RETURN n, collect(w.i) AS ids},
    # The apoc and temporal helpers that catch an error inside a row.
    q[UNWIND range(1, 50) AS i RETURN apoc.text.replace('abc', '(', 'x') AS r, apoc.text.regexGroups('abc', '(') AS g, apoc.convert.fromJsonMap('{bad') AS j],
    q{UNWIND range(1, 50) AS i RETURN toString(datetime({year: 2020, month: 6, day: 1, timezone: 'Nowhere/Nope'})) AS s},
);

foreach my $q (@statements)
{
    my ($ret, $out, $err) = $node->psql('postgres',
        "SELECT count(*) FROM pdb_cypher(\$q\$$q\$q\$)");
    is($ret, 0, "runs: " . substr($q, 0, 70)) or diag($err);
}

# A privilege refusal or a cancel is never swallowed by ON ERROR: the
# statement ends with it, and the refusal is in the server's log.  A loop
# that swallowed its cancel or its timeout would run to its end instead.
# The loop is far longer than the timeout on any machine, so it is always
# still running when the timeout or the cancel arrives; the client gives up
# after 60 seconds, so a loop that swallows either fails the test instead
# of running all its rows.
my $loop = q{UNWIND range(1, 1000000) AS x CALL { WITH x UNWIND range(1, 100) AS y CREATE (:T384S {x: x, y: y}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN count(*) AS c};

{
    my $t0 = time;
    my ($ret, $out, $err) = $node->psql('postgres',
        "SET statement_timeout = '500ms'; SELECT count(*) FROM pdb_cypher(\$q\$$loop\$q\$)",
        timeout => 60);
    like($err, qr/canceling statement due to statement timeout/,
        'a statement timeout ends an ON ERROR CONTINUE loop');
    cmp_ok(time - $t0, '<', 30, 'the timed-out loop stops promptly');
}

{
    my ($out, $err) = ('', '');
    my $t0 = time;
    my $h = IPC::Run::start(
        [ 'psql', '-X', '-q', '-d', $node->connstr('postgres'), '-c',
          "SELECT count(*) FROM pdb_cypher(\$q\$$loop\$q\$)" ],
        '>', \$out, '2>', \$err, IPC::Run::timeout(60));
    $node->poll_query_until('postgres', q{
        SELECT count(*) > 0 FROM pg_stat_activity
        WHERE query LIKE '%T384S%' AND pid <> pg_backend_pid() AND state = 'active'})
      or die 'the loop never started';
    $node->safe_psql('postgres', q{
        SELECT pg_cancel_backend(pid) FROM pg_stat_activity
        WHERE query LIKE '%T384S%' AND pid <> pg_backend_pid()});
    IPC::Run::finish($h);
    like($err, qr/canceling statement due to user request/,
        'a cancel ends an ON ERROR CONTINUE loop');
    cmp_ok(time - $t0, '<', 30, 'the cancelled loop stops promptly');
}

{
    $node->safe_psql('postgres', q{
        SELECT count(*) FROM pdb_cypher('CREATE (a:T384A {i: 1, k: 1})-[:T384R]->(:T384H {k: 3})')});
    my ($ret, $out, $err) = $node->psql('postgres', q{
        SET plexaridb.acl_node_predicate = $p$(properties->>'k')::int <> 3$p$;
        SET plexaridb.acl_traversal_mode = 'error';
        SELECT count(*) FROM pdb_cypher('MATCH (a:T384A) CALL { WITH a MATCH (a)-[:T384R*1..2]->(b) RETURN count(b) AS c } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN a.i AS a, c')});
    like($err, qr/ACL traversal error/, 'the audited refusal is not swallowed');
    like(slurp_file($node->logfile), qr/ERROR:  ACL traversal error/,
        'the refusal is in the server log');
}

# A crashed backend is reinitialised under the same postmaster, so the
# log is the witness, not the postmaster's start time.
unlike(slurp_file($node->logfile), qr/terminated by signal/,
    'no backend was terminated by a signal');
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'the server is still up');

$node->stop;
done_testing();
