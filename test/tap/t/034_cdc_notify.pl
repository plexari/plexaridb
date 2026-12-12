# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The push on the pdb_cdc channels is opt-in.  A transaction that notifies
# holds a server-wide lock across its commit record's flush, so a graph write
# may send nothing unless the operator asked: with plexaridb.cdc_notify off no
# notification arrives, and on, one arrives for the write.  A TAP test because
# psql prints a notification with the sender's process id, which a regress
# expected file cannot hold.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $root = abs_path(dirname(__FILE__) . '/../../..');

my $node = PostgreSQL::Test::Cluster->new('cdc_notify');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
# Change capture is an optional module an operator loads, not part of
# CREATE EXTENSION or a default install.
$node->safe_psql('postgres', slurp_file("$root/sql/modules/optional/cdc.sql"));
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'person', '{}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{}'::jsonb);
});

sub notifications
{
    my ($setting, $edge_type) = @_;
    my ($stdout, $stderr);

    # A session sees its own notification after its statement commits.
    $node->psql('postgres', qq{
        $setting
        LISTEN pdb_cdc_edges;
        SELECT pdb_create_edge(1, 2, '$edge_type');
        SELECT 1;
    }, stdout => \$stdout, stderr => \$stderr);
    return scalar(() = (($stdout // '') . ($stderr // '')) =~ /Asynchronous notification "pdb_cdc_edges"/g);
}

is($node->safe_psql('postgres', 'SHOW plexaridb.cdc_notify'), 'off', 'off by default');
is(notifications('', 'quiet'), 0, 'a graph write sends no notification by default');
is($node->safe_psql('postgres', q{SELECT pdb_cdc_info()->'notify_api'->>'enabled'}),
   'false', 'pdb_cdc_info reports the push off');
is($node->safe_psql('postgres',
       q{SELECT count(*) FROM pdb_cdc_log WHERE topic = 'edges' AND entity_type = 'quiet'}),
   '1', 'the poll log still holds the write');

is(notifications('SET plexaridb.cdc_notify = on;', 'loud'), 1,
   'with the setting on, a LISTEN client hears the write');

# Any role may LISTEN, so a notification says that the log moved and no
# more: the topic channels carry nothing, the catch-all the topic.
{
    my ($stdout, $stderr);
    $node->psql('postgres', q{
        SET plexaridb.cdc_notify = on;
        LISTEN pdb_cdc_edges;
        LISTEN pdb_cdc;
        SELECT pdb_create_edge(1, 2, 'secret_type', '{"secret": "s3cr3t"}'::jsonb);
        SELECT 1;
    }, stdout => \$stdout, stderr => \$stderr);
    my $heard = ($stdout // '') . ($stderr // '');
    like($heard, qr/Asynchronous notification "pdb_cdc_edges" received/,
         'the topic channel is heard with no payload');
    like($heard, qr/Asynchronous notification "pdb_cdc" with payload "edges" received/,
         'the catch-all channel carries the topic alone');
    unlike($heard, qr/secret|s3cr3t|"seq"|"txid"/,
           'no notification carries the change: its type, properties, ids or transaction');
}
is($node->safe_psql('postgres', q{
       SET plexaridb.cdc_notify = on;
       SELECT pdb_cdc_info()->'notify_api'->>'enabled'}),
   'true', 'pdb_cdc_info reports the push on');

$node->stop;
done_testing();
