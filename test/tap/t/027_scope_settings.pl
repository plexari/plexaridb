# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The scope settings in real sessions: a pooled middleware's requests, a
# login's options, and a backend that never loaded the library.  Every
# path that changes a setting inside one session is pinned in
# test/sql/plexaridb_errors.sql; these need a connection of their own or a
# cluster without the preload.
#
# - The pooled middleware, granted SET on the scope settings, sets each
#   request's scope with SET LOCAL and switches to the tenant's role: the
#   scope holds for every statement of the request, the tenant clears
#   none of it, and the request's end ends both.  A scope it sets at
#   session level outlives DISCARD ALL, so it clears that itself.
# - A login's options are a SET like any other: a role without the grant
#   is refused at login, a granted one is scoped.
# - Without the preload, a backend that has not loaded the library takes
#   the plexaridb.* names as placeholders any role may set, which the
#   row-security policies would read: pdb_enable_rls and
#   pdb_enable_user_isolation refuse there, and run once
#   session_preload_libraries names the library.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('scope');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    CREATE ROLE mw LOGIN;
    CREATE ROLE tenant_ta LOGIN;
    GRANT tenant_ta TO mw;
    GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations TO mw;
});

# Two requests on one connection, then the connection between them.
is($node->safe_psql('postgres', q{
    BEGIN;
    SET LOCAL plexaridb.tenant_id = 'ta';
    SET LOCAL plexaridb.allowed_operations = 'read';
    SET LOCAL ROLE tenant_ta;
    SELECT current_user || ':' || current_setting('plexaridb.tenant_id')
        || ':' || current_setting('plexaridb.allowed_operations');
    SAVEPOINT s;
    ROLLBACK TO s;
    SELECT current_user || ':' || current_setting('plexaridb.tenant_id');
    COMMIT;
    SELECT current_user || ':' || current_setting('plexaridb.tenant_id')
        || ':' || current_setting('plexaridb.allowed_operations');
    BEGIN;
    SET LOCAL plexaridb.tenant_id = 'tb';
    SET LOCAL ROLE tenant_ta;
    SELECT current_user || ':' || current_setting('plexaridb.tenant_id');
    COMMIT;
}, extra_params => ['-U', 'mw']),
    "tenant_ta:ta:read\ntenant_ta:ta\nmw::\ntenant_ta:tb",
    'a request\'s scope holds for its statements, survives the tenant\'s savepoint, and ends with it');

my ($ret, $out, $err) = $node->psql('postgres', q{
    BEGIN;
    SET LOCAL plexaridb.tenant_id = 'ta';
    SET LOCAL ROLE tenant_ta;
    RESET plexaridb.tenant_id;
    COMMIT;
}, extra_params => ['-U', 'mw']);
like($err, qr/permission denied to set parameter "plexaridb\.tenant_id"/,
    'the tenant cannot clear the request\'s scope');

is($node->safe_psql('postgres', q{
    SET plexaridb.tenant_id = 'ta';
    DISCARD ALL;
    SELECT current_setting('plexaridb.tenant_id');
    RESET plexaridb.tenant_id;
    SELECT current_setting('plexaridb.tenant_id') = '';
}, extra_params => ['-U', 'mw']),
    "ta\nt",
    'a session-level scope outlives DISCARD ALL until the middleware resets it');

{
    local $ENV{PGOPTIONS} = '-c plexaridb.tenant_id=tb';
    ($ret, $out, $err) = $node->psql('postgres',
        'SELECT current_setting(\'plexaridb.tenant_id\')',
        extra_params => ['-U', 'tenant_ta']);
    isnt($ret, 0, 'a login option naming a scope setting fails for a role without the grant');
    like($err, qr/FATAL:.*permission denied to set parameter "plexaridb\.tenant_id"/,
        'the refusal is the privilege check, at login');
    is($node->safe_psql('postgres', 'SELECT current_setting(\'plexaridb.tenant_id\')',
            extra_params => ['-U', 'mw']),
        'tb', 'a granted role is scoped by its login option');
}

$node->safe_psql('postgres', q{
    REVOKE SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations FROM mw;
    DROP ROLE mw;
    DROP ROLE tenant_ta;
});
is($node->safe_psql('postgres', 'SELECT count(*) FROM pg_parameter_acl'), '0',
    'the grants are revoked before the roles go');
$node->stop;

# A cluster that does not preload the library.
my $bare = PostgreSQL::Test::Cluster->new('scope_bare');
$bare->init;
$bare->start;
$bare->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$bare->safe_psql('postgres', 'CREATE ROLE t LOGIN');

is($bare->safe_psql('postgres', q{
    SET plexaridb.tenant_id = 'any';
    SELECT current_setting('plexaridb.tenant_id');
}, extra_params => ['-U', 't']),
    'any', 'without the library loaded, any role sets the name as a placeholder');

foreach my $fn ('pdb_enable_rls', 'pdb_enable_user_isolation')
{
    ($ret, $out, $err) = $bare->psql('postgres', "SELECT plexaridb.$fn()");
    isnt($ret, 0, "$fn refuses without the preload");
    like($err, qr/$fn needs plexaridb preloaded/, "$fn names the preload");
}

$bare->safe_psql('postgres',
    "ALTER DATABASE postgres SET session_preload_libraries = 'plexaridb'");
($ret, $out, $err) = $bare->psql('postgres', q{
    SET plexaridb.tenant_id = 'any';
}, extra_params => ['-U', 't']);
like($err, qr/permission denied to set parameter "plexaridb\.tenant_id"/,
    'with the library loaded at session start the setting is the superuser\'s');
is($bare->safe_psql('postgres',
        'SELECT plexaridb.pdb_enable_rls() IS NOT NULL; SELECT plexaridb.pdb_disable_rls() IS NOT NULL'),
    "t\nt", 'pdb_enable_rls runs once session_preload_libraries names the library');

$bare->safe_psql('postgres', 'DROP ROLE t');
$bare->stop;
done_testing();
