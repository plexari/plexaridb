# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 028_restricted_session.pl -- the restricted session's two direct-login
# arms, which a regress test cannot reach because SET ROLE / SET SESSION
# AUTHORIZATION would themselves be the identity arm.
#
#  - a role that logs in directly, confined only by row security (no scope
#    setting, no identity switch), is restricted: every admin command and
#    CALL set_config are refused, and LOAD of a server file as confined,
#    while a read and an admitted apoc function run; and row_security = off
#    does not clear it (the arm reads the catalog).
#  - the table owner, though row security is forced on it, is not restricted
#    by that arm: it keeps the admin surface.
#  - two tenants logging in directly CALL the graph readers a restricted
#    session admits: each answers what its SQL call answers, over the
#    tenant's own nodes.
# Every administrative command is tried for both roles.  The identity-switch
# arm and the climb-back forms (CALL set_config of role or
# session_authorization, the count pushdown, pdb_sql, apoc.cypher.run) are
# plexaridb_tenant_isolation's.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('restricted');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# A tenant role that logs in directly, and a role that will own the graph
# tables.  Both authenticate as themselves, so neither trips the identity
# arm.
$node->safe_psql('postgres', q{
    CREATE ROLE tenant_dl LOGIN;
    CREATE ROLE owner_dl LOGIN;
    SELECT plexaridb.pdb_grant_tenant_access('tenant_dl');
});

my ($ret, $out, $err);

# ---- the row-security arm, direct login, no scope, no identity switch ----
$node->safe_psql('postgres',
    'SELECT plexaridb.pdb_enable_rls(default_deny := true) IS NOT NULL');

# Every administrative command is refused for the directly-logged-in
# tenant, before it runs.
my @admin = (
    'CREATE DATABASE rsd_db',
    'DROP DATABASE rsd_db',
    'CREATE PROCEDURE rsd.p() :: (y :: INTEGER)',
    'DROP PROCEDURE rsd.p',
    'CREATE CONSTRAINT rsd_c FOR (n:Rsd) REQUIRE n.i IS :: INTEGER',
    'DROP CONSTRAINT rsd_c',
    'CREATE INDEX FOR (n:Rsd) ON (n.i)',
    'DROP INDEX rsd_idx',
    'TERMINATE TRANSACTIONS 999999',
    'ANALYZE GRAPH');
for my $cmd (@admin)
{
    ($ret, $out, $err) = $node->psql('postgres',
        "SELECT * FROM plexaridb.pdb_cypher('$cmd')",
        extra_params => ['-U', 'tenant_dl']);
    isnt($ret, 0, "direct-login tenant: $cmd is refused");
    like($err, qr/is not available in a restricted session/,
        "direct-login tenant: $cmd names the restricted session");
}

# CALL set_config is refused, and so is LOAD of a server file (the
# row-security arm is a confined session).
($ret, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher($c$CALL set_config('row_security', 'off', false) YIELD set_config RETURN set_config$c$)},
    extra_params => ['-U', 'tenant_dl']);
like($err, qr/not available in a restricted session/,
    'direct-login tenant: CALL set_config is refused');
($ret, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher($c$LOAD CSV FROM '/etc/hostname' AS r RETURN r$c$)},
    extra_params => ['-U', 'tenant_dl']);
like($err, qr/not available in a confined session/,
    'direct-login tenant: LOAD from a file is refused as confined');

# A read and an admitted apoc function still run: the restriction is on the
# admin surface and session state, not on Cypher itself, and the lookup of
# user-defined functions that runs before the APOC bridge (the generic
# caller of apoc.* functions) does not break an admitted function for a
# tenant.
is($node->safe_psql('postgres',
        q{SELECT r->>'x' FROM plexaridb.pdb_cypher('RETURN 1 AS x') r},
        extra_params => ['-U', 'tenant_dl']),
    '1', 'direct-login tenant: a read runs');
is($node->safe_psql('postgres',
        q{SELECT r->>'s' FROM plexaridb.pdb_cypher('RETURN apoc.coll.sum([1, 2, 3]) AS s') r},
        extra_params => ['-U', 'tenant_dl']),
    '6.0', 'direct-login tenant: an admitted apoc function answers');

# row_security = off does not clear the restriction: the arm reads the
# catalog, not the setting.
($ret, $out, $err) = $node->psql('postgres',
    q{SET row_security = off;
      SELECT * FROM plexaridb.pdb_cypher('CREATE PROCEDURE rsd.q() :: (y :: INTEGER)')},
    extra_params => ['-U', 'tenant_dl']);
isnt($ret, 0, 'direct-login tenant: still restricted with row_security off');
like($err, qr/is not available in a restricted session/,
    'row_security = off does not clear the row-security arm');

$node->safe_psql('postgres', 'SELECT plexaridb.pdb_disable_rls()');

# ---- the owner is not restricted by the forced-row-security arm ----
# owner_dl owns the graph tables; pdb_enable_rls forces row security on
# them, including on the owner.  A role with the owner's privileges is
# exempt from the row-security arm, so a direct-login owner keeps the admin
# surface.
$node->safe_psql('postgres', q{
    ALTER TABLE plexaridb.pdb_nodes OWNER TO owner_dl;
    ALTER TABLE plexaridb.pdb_edges_topology OWNER TO owner_dl;
    ALTER TABLE plexaridb.pdb_edge_payload OWNER TO owner_dl;
    GRANT USAGE ON SCHEMA plexaridb TO owner_dl;
    GRANT INSERT, SELECT, UPDATE, DELETE ON plexaridb.pdb_user_procedures TO owner_dl;
    SELECT plexaridb.pdb_enable_rls(default_deny := true) IS NOT NULL;
});

is($node->safe_psql('postgres',
        'SELECT relforcerowsecurity FROM pg_class WHERE relname = \'pdb_nodes\''),
    't', 'row security is forced on the owner\'s node table');

($ret, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('CREATE PROCEDURE ownp.p() :: (y :: INTEGER)')},
    extra_params => ['-U', 'owner_dl']);
is($ret, 0, 'direct-login owner: an admin command runs despite forced RLS');
unlike($err, qr/restricted session/,
    'the owner is not caught by the row-security arm');
$node->safe_psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('DROP PROCEDURE ownp.p')},
    extra_params => ['-U', 'owner_dl']);
# No administrative command is refused as restricted for the owner (one may
# still fail on its own privileges or a missing object).
for my $cmd (@admin)
{
    ($ret, $out, $err) = $node->psql('postgres',
        "BEGIN; SELECT * FROM plexaridb.pdb_cypher('$cmd'); ROLLBACK",
        extra_params => ['-U', 'owner_dl']);
    unlike($err, qr/restricted session/,
        "direct-login owner: $cmd is not refused as restricted");
}

$node->safe_psql('postgres', q{
    SELECT plexaridb.pdb_disable_rls();
    ALTER TABLE plexaridb.pdb_nodes OWNER TO postgres;
    ALTER TABLE plexaridb.pdb_edges_topology OWNER TO postgres;
    ALTER TABLE plexaridb.pdb_edge_payload OWNER TO postgres;
});

# ---- the unrestricted superuser keeps the admin surface ----
is($node->safe_psql('postgres',
        q{SELECT r->>'database_created' FROM plexaridb.pdb_cypher('CREATE DATABASE rsd_g') r}),
    'true', 'unrestricted superuser: CREATE DATABASE runs');
$node->safe_psql('postgres',
    q{SELECT * FROM plexaridb.pdb_cypher('DROP DATABASE rsd_g')});

# ---- the graph readers a restricted CALL admits, over a direct login ----
# Two tenants that log in as themselves, confined by row security alone (no
# scope setting, no identity switch): each admitted reader answers what its
# SQL call answers and names only the tenant's nodes.
$node->safe_psql('postgres', q{
    CREATE ROLE tenant_cla LOGIN;
    CREATE ROLE tenant_clb LOGIN;
    SELECT plexaridb.pdb_grant_tenant_access('tenant_cla');
    SELECT plexaridb.pdb_grant_tenant_access('tenant_clb');
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (7001, 'ClN', ARRAY['ClN'], '{"tenant_id": "a"}'),
        (7002, 'ClN', ARRAY['ClN'], '{"tenant_id": "a"}'),
        (7004, 'ClN', ARRAY['ClN'], '{"tenant_id": "a"}'),
        (7003, 'ClN', ARRAY['ClN'], '{"tenant_id": "b"}'),
        (7005, 'ClN', ARRAY['ClN'], '{"tenant_id": "b"}');
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
        (7101, 7001, 7002, 'ClE', '{"tenant_id": "a"}'),
        (7102, 7002, 7004, 'ClE', '{"tenant_id": "a"}'),
        (7103, 7004, 7001, 'ClE', '{"tenant_id": "a"}'),
        (7104, 7003, 7005, 'ClE', '{"tenant_id": "b"}'),
        (7105, 7003, 7001, 'ClE', '{"tenant_id": "b"}');
    SELECT plexaridb.pdb_graph_store_build();
    SELECT plexaridb.pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_cl');
});
# Each reader: the CALL's rows and the SQL call's, compared as jsonb values.
my %readers = (
    'betweenness_centrality' => [
        q{CALL pdb.betweenness_centrality(0, 0) YIELD node_id, centrality_score RETURN node_id, centrality_score},
        q{SELECT jsonb_build_object('centrality_score', centrality_score, 'node_id', node_id) FROM plexaridb.pdb_betweenness_centrality(0, 0)}],
    'closeness_centrality' => [
        q{CALL pdb.closeness_centrality(0) YIELD node_id, centrality_score RETURN node_id, centrality_score},
        q{SELECT jsonb_build_object('centrality_score', centrality_score, 'node_id', node_id) FROM plexaridb.pdb_closeness_centrality(0)}],
    'clustering_coefficient' => [
        q{CALL pdb.clustering_coefficient(true, 0) YIELD node_id, clustering_coefficient RETURN node_id, clustering_coefficient},
        q{SELECT jsonb_build_object('clustering_coefficient', clustering_coefficient, 'node_id', node_id) FROM plexaridb.pdb_clustering_coefficient(true, 0)}],
    'connected_components' => [
        q{CALL pdb.connected_components() YIELD node_id, component_id RETURN node_id, component_id},
        q{SELECT jsonb_build_object('component_id', component_id, 'node_id', node_id) FROM plexaridb.pdb_connected_components()}],
    'global_clustering_coefficient' => [
        q{CALL pdb.global_clustering_coefficient(true) YIELD pdb_global_clustering_coefficient AS v RETURN v},
        q{SELECT jsonb_build_object('v', plexaridb.pdb_global_clustering_coefficient(true))}],
    'node_triangle_count' => [
        q{CALL pdb.node_triangle_count(true, 0) YIELD node_id, triangle_count RETURN node_id, triangle_count},
        q{SELECT jsonb_build_object('node_id', node_id, 'triangle_count', triangle_count) FROM plexaridb.pdb_node_triangle_count(true, 0)}],
    'triangle_count' => [
        q{CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v},
        q{SELECT jsonb_build_object('v', plexaridb.pdb_triangle_count(true))}],
    'triangle_count_typed' => [
        q{CALL pdb.triangle_count_typed('ClE', true) YIELD pdb_triangle_count_typed AS v RETURN v},
        q{SELECT jsonb_build_object('v', plexaridb.pdb_triangle_count_typed('ClE', true))}],
);
for my $tenant ('tenant_cla', 'tenant_clb')
{
    for my $name (sort keys %readers)
    {
        my ($cypher, $sql) = @{ $readers{$name} };
        (my $cq = $cypher) =~ s/'/''/g;
        ($ret, $out, $err) = $node->psql('postgres',
            "SELECT (SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM plexaridb.pdb_cypher('$cq') x)"
            . " IS NOT DISTINCT FROM (SELECT coalesce(array_agg(y ORDER BY y), '{}') FROM ($sql) q(y))",
            extra_params => ['-U', $tenant]);
        is($err, '', "$tenant, a direct login: CALL pdb.$name runs");
        is($out, 't', "$tenant: CALL pdb.$name answers what its SQL call answers");
    }
}
($ret, $out, $err) = $node->psql('postgres',
    q{SELECT string_agg(r->>'node_id', ',' ORDER BY (r->>'node_id')::int)
        FROM plexaridb.pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id') r
       WHERE (r->>'node_id')::int BETWEEN 7000 AND 7999},
    extra_params => ['-U', 'tenant_cla']);
is($out, '7001,7002,7004', 'tenant a, a direct login, is answered its own nodes only');
($ret, $out, $err) = $node->psql('postgres',
    q{SELECT string_agg(r->>'node_id', ',' ORDER BY (r->>'node_id')::int)
        FROM plexaridb.pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id') r
       WHERE (r->>'node_id')::int BETWEEN 7000 AND 7999},
    extra_params => ['-U', 'tenant_clb']);
is($out, '7003,7005', 'tenant b, a direct login, is answered its own nodes only');
$node->safe_psql('postgres', q{
    SELECT plexaridb.pdb_disable_rls();
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 7100 AND 7199;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 7000 AND 7999;
    DROP OWNED BY tenant_cla;
    DROP OWNED BY tenant_clb;
    DROP ROLE tenant_cla;
    DROP ROLE tenant_clb;
});

# ---- the scope trigger's flip, judged as the tenant that logs in ----
# A relationship whose ends share no graph is turned out of the default
# graph by the scope trigger, whose writes run as the extension's owner.
# The departure is judged as the tenant, who logs in directly and is
# confined only by row security: refused, since no graph would hold the
# relationship.  A relationship whose ends share a named graph leaves the
# default graph held by it, and stands.
$node->safe_psql('postgres', q{
    CREATE ROLE tenant_clq LOGIN;
    SELECT plexaridb.pdb_grant_tenant_access('tenant_clq');
    SELECT plexaridb.pdb_create_graph('rsd_named');
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (7201, 'FlN', ARRAY['FlN'], '{"tenant_id": "q"}'),
        (7202, 'FlN', ARRAY['FlN'], '{"tenant_id": "q"}'),
        (7203, 'FlN', ARRAY['FlN'], '{"tenant_id": "q"}');
    SELECT plexaridb.pdb_add_node_to_graph(7202, 'rsd_named');
    SELECT plexaridb.pdb_add_node_to_graph(7203, 'rsd_named');
    SELECT plexaridb.pdb_remove_node_from_graph_id(7202, 1);
    SELECT plexaridb.pdb_remove_node_from_graph_id(7203, 1);
    SELECT plexaridb.pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_cl');
});
is($node->safe_psql('postgres',
        q{SELECT string_agg(node_id || ':' || in_default, ',' ORDER BY node_id)
            FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 7201 AND 7203}),
    '7201:true,7202:false,7203:false',
    'flip fixture: one default-graph node, two held only by the named graph');
($ret, $out, $err) = $node->psql('postgres',
    q{INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties)
      VALUES (7211, 7201, 7202, 'FlE', '{"tenant_id": "q"}')},
    extra_params => ['-U', 'tenant_clq']);
like($err, qr/leaves the default graph only by its delete/,
    'a direct-login tenant: a relationship the flip would leave in no graph is refused');
($ret, $out, $err) = $node->psql('postgres',
    q{INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties)
      VALUES (7212, 7202, 7203, 'FlE', '{"tenant_id": "q"}')},
    extra_params => ['-U', 'tenant_clq']);
is($err, '', 'a direct-login tenant: a relationship whose ends share a named graph is written');
is($node->safe_psql('postgres',
        q{SELECT string_agg(e.edge_id || ':' || e.in_default || ':'
                            || EXISTS (SELECT 1 FROM plexaridb.pdb_edge_scope s
                                        WHERE s.edge_id = e.edge_id), ',' ORDER BY e.edge_id)
            FROM plexaridb.pdb_edges_topology e WHERE e.edge_id BETWEEN 7211 AND 7212}),
    '7212:false:true',
    'the refused relationship is absent; the written one left the default graph held by the named graph');
$node->safe_psql('postgres', q{
    SELECT plexaridb.pdb_disable_rls();
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 7200 AND 7299;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 7200 AND 7299;
    SELECT plexaridb.pdb_drop_graph('rsd_named');
    DROP OWNED BY tenant_clq;
    DROP ROLE tenant_clq;
});

$node->safe_psql('postgres', q{
    DROP OWNED BY tenant_dl;
    DROP OWNED BY owner_dl;
    DROP ROLE tenant_dl;
    DROP ROLE owner_dl;
});
$node->stop;
done_testing();
