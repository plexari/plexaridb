# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 049_node_batch_privileges.pl -- the node batch written without its INSERT
# statement (plexaridb.create_node_batch_direct) asks the statement's
# privileges.  A regress test cannot reach it: its superuser's SET ROLE or
# SET SESSION AUTHORIZATION is the restricted session's identity arm, which
# sends the clause a row at a time.  A role logging in as itself writes in
# batches, so here:
#  - with INSERT on the node table, the batch is written directly;
#  - without it, or without INSERT on one of the columns written, the
#    direct path refuses with the statement's error, as the statement does
#    with the switch off, and nothing is written.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('node_batch_privileges');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off, so no build runs behind the test;
# 021_janitor_follows_store.pl tests the janitor.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    CREATE ROLE batch_dl LOGIN;
    SELECT plexaridb.pdb_grant_tenant_access('batch_dl');
});

my $create = q{SELECT count(*) FROM plexaridb.pdb_cypher('UNWIND range(1, 4) AS i CREATE (:%s {i: i})')};
my $direct = q{SELECT plexaridb.pdb_expand_cache_stats() ->> 'create_node_batch_direct'};

# One session as the role: the batch's switch, the create, and how many
# batches went directly (the output's last line).
sub as_role
{
    my ($label, $switch) = @_;
    return $node->psql('postgres',
        "SET plexaridb.create_node_batch_direct = $switch; "
          . sprintf($create, $label) . "; $direct",
        extra_params => ['-U', 'batch_dl']);
}

sub written
{
    my ($label) = @_;
    return $node->safe_psql('postgres',
        "SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = '$label'");
}

my ($ret, $out, $err);

# ---- with INSERT: written directly ----
($ret, $out, $err) = as_role('W551Pa', 'on');
is($ret, 0, 'with INSERT: the batch is written');
is((split /\n/, $out)[-1], '1', 'with INSERT: one batch went directly');
is(written('W551Pa'), '4', 'with INSERT: four nodes');

# ---- without INSERT on the table: the statement's refusal both ways ----
$node->safe_psql('postgres', 'REVOKE INSERT ON plexaridb.pdb_nodes FROM batch_dl');
($ret, $out, $err) = as_role('W551Pb', 'on');
isnt($ret, 0, 'without INSERT, directly: refused');
like($err, qr/permission denied for table pdb_nodes/,
    'without INSERT, directly: the statement\'s error');
unlike($err, qr/FROM ROWS FROM \(pg_catalog\.unnest\(\$1\)/, 'without INSERT, directly: no statement ran');
($ret, $out, $err) = as_role('W551Pb', 'off');
isnt($ret, 0, 'without INSERT, by the statement: refused');
like($err, qr/permission denied for table pdb_nodes/,
    'without INSERT, by the statement: the same error');
like($err, qr/FROM ROWS FROM \(pg_catalog\.unnest\(\$1\)/, 'without INSERT, by the statement: the statement ran');
is(written('W551Pb'), '0', 'without INSERT: nothing written');

# ---- INSERT on every column but one written: refused both ways ----
$node->safe_psql('postgres',
    'GRANT INSERT (node_id, node_type, properties, graph_id) ON plexaridb.pdb_nodes TO batch_dl');
($ret, $out, $err) = as_role('W551Pc', 'on');
like($err, qr/permission denied for table pdb_nodes/,
    'without INSERT on node_labels, directly: refused');
unlike($err, qr/FROM ROWS FROM \(pg_catalog\.unnest\(\$1\)/, 'without INSERT on node_labels, directly: no statement ran');
($ret, $out, $err) = as_role('W551Pc', 'off');
like($err, qr/permission denied for table pdb_nodes/,
    'without INSERT on node_labels, by the statement: refused');
is(written('W551Pc'), '0', 'without INSERT on node_labels: nothing written');

# ---- the five columns granted: written directly again ----
$node->safe_psql('postgres',
    'GRANT INSERT (node_labels) ON plexaridb.pdb_nodes TO batch_dl');
($ret, $out, $err) = as_role('W551Pd', 'on');
is($ret, 0, 'with INSERT on the five columns: the batch is written');
is((split /\n/, $out)[-1], '1', 'with INSERT on the five columns: one batch went directly');
is(written('W551Pd'), '4', 'with INSERT on the five columns: four nodes');

$node->safe_psql('postgres', q{
    DROP OWNED BY batch_dl;
    DROP ROLE batch_dl;
});
$node->stop;
done_testing();
