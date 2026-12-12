# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The frontier fusion declines past the touched-node limit.
#
# A variable-length walk followed by a labelled hop can be answered by the
# frontier fusion, which walks the store's base level by level.  After a
# node write since the build, the base's label array is stale for the
# written nodes, so the walk carries the set of nodes the delta view
# touches and aborts on any arrival among them.  That set is capped at the
# delta capacity (plexaridb.delta_capacity): past it the fusion declines
# before the walk and the query runs on the SQL path.
#
# The capacity is read at server start, and the smallest it can be is
# 10,000; a regress database's server holds far more.  This cluster starts
# at the smallest, and one transaction writes 10,001 standalone nodes the
# walk never reaches.  A transaction's own writes stay staged until it
# commits, so none of them reaches the shared delta and the store does not
# go stale; they are still touched nodes of the transaction's view.  One
# such write leaves the fusion serving; 10,001 make it decline, and the
# answer is the same.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('touched_limit');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.delta_capacity = 10000
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

is($node->safe_psql('postgres', "SHOW plexaridb.delta_capacity"), '10000',
    'the server runs at the smallest delta capacity');

# A source, two hops of TL_STEP to two middle nodes, and a TL_END hop from
# each middle node to an end node.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
     (6201, 'TlSrc', ARRAY['TlSrc'], '{"id": 6201}'),
     (6202, 'TlMid', ARRAY['TlMid'], '{"id": 6202}'),
     (6203, 'TlMid', ARRAY['TlMid'], '{"id": 6203}'),
     (6211, 'TlEnd', ARRAY['TlEnd'], '{"id": 6211}'),
     (6212, 'TlEnd', ARRAY['TlEnd'], '{"id": 6212}');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
     (6251, 6201, 6202, 'TL_STEP'), (6252, 6202, 6203, 'TL_STEP'),
     (6253, 6202, 6211, 'TL_END'), (6254, 6203, 6212, 'TL_END');
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $walk = q{MATCH (s:TlSrc)-[:TL_STEP*1..3]->(d:TlMid)-[:TL_END]->(e:TlEnd) }
         . q{RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5};

# Write $n standalone nodes in one transaction, run the walk with the
# emitted-SQL log sent to the client, and roll back.  Returns the walk's
# rows, how many walks the fusion served, and the log.  The settings are
# the server's defaults.
sub walk_after_writes
{
    my ($n) = @_;
    my ($out, $err) = ('', '');
    $node->psql('postgres', qq{
        BEGIN;
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT 62000000 + g, 'TlLoose', ARRAY['TlLoose'], jsonb_build_object('id', g)
          FROM generate_series(1, $n) g;
        SELECT pdb_native_frontier_hits() AS before \\gset
        SET LOCAL plexaridb.log_expand_sql = on;
        SET LOCAL client_min_messages = log;
        SELECT string_agg(r->>'id', ',') FROM pdb_cypher('$walk') AS r;
        RESET client_min_messages;
        SELECT pdb_native_frontier_hits() - :before;
        ROLLBACK;
    }, stdout => \$out, stderr => \$err, on_error_stop => 1);
    my @lines = split /\n/, $out;
    return ($lines[0] // '', $lines[1] // '', $err);
}

my ($rows, $served, $log) = walk_after_writes(1);
is($rows, '6211,6212', 'one touched node: the walk answers both end nodes');
is($served, '1', 'one touched node: the frontier fusion serves the walk');
unlike($log, qr/native_frontier\/declined\]: \(too many touched nodes\)/,
    'one touched node: no decline for the touched-node limit');

($rows, $served, $log) = walk_after_writes(10001);
is($rows, '6211,6212', 'past the limit: the same answer, from the SQL path');
is($served, '0', 'past the limit: the frontier fusion does not serve');
like($log, qr/native_frontier\/declined\]: \(too many touched nodes\)/,
    'past the limit: the fusion declines for the touched-node limit');

is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'TlLoose'"),
    '0', 'the rolled-back writes left no node');

$node->stop;
done_testing();
