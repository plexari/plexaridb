# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The access control list (ACL) helpers take a NULL argument without
# reading it.  pdb_acl_check and pdb_acl_validate_path read their text and
# jsonb arguments as pointers, so a NULL passed to a declaration without
# STRICT, with no guard in the C entry, would dereference a NULL datum and
# take the backend down, and with it every session of the cluster.  They
# are PUBLIC and reachable from a Cypher CALL.  This runs in a throwaway
# cluster of its own, never the regress cluster: if the guard failed, only
# this cluster would restart.
#
# Each function is declared STRICT, and its C entry also answers NULL (or
# no rows) for a NULL argument whatever the declaration says: the second
# half redeclares them without STRICT and calls them again.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('aclnull');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

is($node->safe_psql('postgres', q{
    SELECT string_agg(proname || '=' || proisstrict, ',' ORDER BY proname)
    FROM pg_proc
    WHERE proname IN ('pdb_acl_check', 'pdb_acl_validate_path', 'pdb_acl_accessible_nodes')
}), 'pdb_acl_accessible_nodes=true,pdb_acl_check=true,pdb_acl_validate_path=true',
    'the three helpers are declared STRICT');

my $calls = q{
    SELECT coalesce(pdb_acl_check(1, NULL)::text, 'null') || ','
        || coalesce(pdb_acl_check(NULL, 'node')::text, 'null') || ','
        || coalesce(pdb_acl_validate_path(NULL)::text, 'null') || ','
        || (SELECT count(*) FROM pdb_acl_accessible_nodes(NULL, 3))::text || ','
        || (SELECT count(*) FROM pdb_acl_accessible_nodes(1, NULL))::text
};
is($node->safe_psql('postgres', $calls), 'null,null,null,0,0',
    'a NULL argument answers NULL or no rows');

# The C guard on its own: the same functions without STRICT.
$node->safe_psql('postgres', q{
    CREATE OR REPLACE FUNCTION pdb_acl_check(entity_id bigint, entity_type text DEFAULT 'node')
    RETURNS boolean SET search_path = plexaridb, pg_catalog, pg_temp
    AS 'plexaridb', 'pdb_acl_check' LANGUAGE C STABLE;
    CREATE OR REPLACE FUNCTION pdb_acl_validate_path(path_json jsonb)
    RETURNS jsonb SET search_path = plexaridb, pg_catalog, pg_temp
    AS 'plexaridb', 'pdb_acl_validate_path' LANGUAGE C STABLE;
    CREATE OR REPLACE FUNCTION pdb_acl_accessible_nodes(source_id bigint, max_depth int DEFAULT 3)
    RETURNS SETOF bigint SET search_path = plexaridb, pg_catalog, pg_temp
    AS 'plexaridb', 'pdb_acl_accessible_nodes' LANGUAGE C STABLE ROWS 100;
});
is($node->safe_psql('postgres', $calls), 'null,null,null,0,0',
    'without STRICT the C entries still answer NULL or no rows');
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'the server is still up');

$node->stop;
done_testing();
