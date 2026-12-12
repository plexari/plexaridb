# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# With plexaridb.mapped_auto_refresh on, a change to a source table reaches its
# registered graph with no refresh call, after the write commits.  The janitor
# hears of a change at commit, so a transaction still open when a refresh runs is
# applied after it commits, and a read-only transaction goes on reading.  Each
# graph is refreshed as its owner, and a graph whose owner is gone backs off
# without holding up the others.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('mapped_auto_refresh');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_interval_ms = 200");
$node->append_conf('postgresql.conf', "plexaridb.mapped_auto_refresh = on");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public;
    CREATE TABLE public.tap_dept (id INT PRIMARY KEY, name TEXT);
    CREATE TABLE public.tap_emp (id INT PRIMARY KEY, name TEXT,
                                 dept_id INT REFERENCES public.tap_dept(id));
    INSERT INTO public.tap_dept VALUES (1, 'one'), (2, 'two');
    INSERT INTO public.tap_emp VALUES (10, 'a', 1);
    SELECT pdb_mapped_graph_create('tap_g', 'public.tap_dept', 'id');
    SELECT pdb_mapped_graph_create('tap_g', 'public.tap_emp', 'id');
    SELECT pdb_mapped_graph_add_relation('tap_g', 'public.tap_emp', 'dept_id',
                                           'public.tap_dept', 'IN_DEPT');
    SELECT pdb_mapped_graph_install_triggers('tap_g');
});

my $names = q{
    SELECT string_agg(n.properties->>'name', ',' ORDER BY n.properties->>'name')
    FROM plexaridb.pdb_nodes n
    JOIN plexaridb.pdb_mapped_node_map m USING (node_id)
    WHERE m.source_table = 'tap_emp' AND m.deleted_at IS NULL
};

$node->safe_psql('postgres', q{INSERT INTO public.tap_emp VALUES (11, 'b', 2)});
ok($node->poll_query_until('postgres', "SELECT ($names) = 'a,b'"),
    'a committed insert reaches the graph with no refresh call');

$node->safe_psql('postgres', q{UPDATE public.tap_emp SET name = 'a2' WHERE id = 10});
ok($node->poll_query_until('postgres', "SELECT ($names) = 'a2,b'"),
    'an update reaches it too');

# An open transaction's change, then a commit from another session that wakes the
# janitor: the refresh cannot see the open row and leaves it.
my $open = $node->background_psql('postgres');
$open->query_safe(q{BEGIN});
$open->query_safe(q{INSERT INTO public.tap_emp VALUES (12, 'open', 1)});
$node->safe_psql('postgres', q{INSERT INTO public.tap_emp VALUES (13, 'later', 1)});
ok($node->poll_query_until('postgres', "SELECT ($names) = 'a2,b,later'"),
    'a refresh applies what is committed');
$open->query_safe(q{COMMIT});
$open->quit;
ok($node->poll_query_until('postgres', "SELECT ($names) = 'a2,b,later,open'"),
    'the open transaction is applied after it commits');

# A rolled-back change leaves nothing for a refresh to apply.
$node->safe_psql('postgres', q{
    BEGIN; INSERT INTO public.tap_emp VALUES (14, 'never', 1); ROLLBACK;
});
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_change_log WHERE applied_at IS NULL
      AND source_table = 'tap_emp' AND source_pk = '14'}), '0',
    'a rollback logs nothing');

# A read-only transaction reads; the janitor writes in its own.
is($node->safe_psql('postgres', qq{
    BEGIN READ ONLY; SELECT ($names); COMMIT;}), 'a2,b,later,open',
    'a read-only transaction reads the graph');

# The janitor refreshes each graph as its owner.  A role with the documented
# grants registers a view whose function records who runs it; the janitor's
# refresh of a logged change runs it as that role, never as the janitor's
# superuser.  A second graph's owner is dropped: the janitor reports it to the
# log, backs it off, and goes on with the first.
$node->safe_psql('postgres', q{
    CREATE ROLE tap_owner NOLOGIN;
    CREATE ROLE tap_gone NOLOGIN;
    GRANT USAGE ON SCHEMA plexaridb TO tap_owner, tap_gone;
    GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA plexaridb TO tap_owner, tap_gone;
    REVOKE ALL ON plexaridb.pdb_mapped_graph_owner FROM tap_owner, tap_gone;
    GRANT USAGE ON ALL SEQUENCES IN SCHEMA plexaridb TO tap_owner, tap_gone;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO tap_owner, tap_gone;
    CREATE SCHEMA tap_ow AUTHORIZATION tap_owner;
    SET ROLE tap_owner;
    SET search_path = plexaridb, public;
    CREATE TABLE tap_ow.seen (who TEXT);
    GRANT INSERT ON tap_ow.seen TO PUBLIC;
    CREATE TABLE tap_ow.people_t (id INT PRIMARY KEY, name TEXT);
    INSERT INTO tap_ow.people_t VALUES (1, 'ada');
    CREATE FUNCTION tap_ow.peek(i INT) RETURNS BOOLEAN LANGUAGE plpgsql VOLATILE AS $$
    BEGIN
        INSERT INTO tap_ow.seen VALUES (current_user);
        RETURN true;
    END $$;
    CREATE VIEW tap_ow.people AS SELECT id, name FROM tap_ow.people_t WHERE tap_ow.peek(id);
    SELECT pdb_mapped_graph_create('tap_ow_g', 'tap_ow.people', ARRAY['id'], 'TapPerson');
    RESET ROLE;
    CREATE TABLE public.tap_gone_t (id INT PRIMARY KEY);
    INSERT INTO public.tap_gone_t VALUES (1);
    GRANT SELECT ON public.tap_gone_t TO tap_gone;
    SET ROLE tap_gone;
    SELECT pdb_mapped_graph_create('tap_gone_g', 'public.tap_gone_t', ARRAY['id'], 'TapGone');
    RESET ROLE;
    DROP OWNED BY tap_gone;
    DROP ROLE tap_gone;
    DELETE FROM tap_ow.seen;
});

# A change for each graph, as the WAL apply worker or a forged row would log it;
# a write to a source wakes the janitor.
$node->safe_psql('postgres', q{
    INSERT INTO plexaridb.pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
    SELECT graph_id, 'tap_ow', 'people', '1', 'U' FROM plexaridb.pdb_graphs WHERE graph_name = 'tap_ow_g'
    UNION ALL
    SELECT graph_id, 'public', 'tap_gone_t', '1', 'U' FROM plexaridb.pdb_graphs WHERE graph_name = 'tap_gone_g';
});
$node->safe_psql('postgres', q{INSERT INTO public.tap_emp VALUES (15, 'wake', 1)});
ok($node->poll_query_until('postgres', q{
    SELECT count(*) = 0 FROM plexaridb.pdb_mapped_change_log l
      JOIN plexaridb.pdb_graphs g ON g.graph_id = l.graph_id
     WHERE g.graph_name = 'tap_ow_g' AND l.applied_at IS NULL}),
    'the janitor refreshes the owned graph past the one whose owner is gone');
is($node->safe_psql('postgres', q{
    SELECT string_agg(DISTINCT who, ',') FROM tap_ow.seen}), 'tap_owner',
    "the janitor's refresh runs the view's function as the graph's owner");
ok($node->poll_query_until('postgres', q{
    SELECT rs.failures > 0 AND rs.retry_after > now()
      FROM plexaridb.pdb_mapped_refresh_state rs
      JOIN plexaridb.pdb_graphs g ON g.graph_id = rs.graph_id
     WHERE g.graph_name = 'tap_gone_g'}),
    'the graph whose owner is gone is backed off');
like(slurp_file($node->logfile), qr/the owner of mapped graph "tap_gone_g", role "tap_gone", no longer exists/,
    'and its refusal is reported to the log');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_change_log l
      JOIN plexaridb.pdb_graphs g ON g.graph_id = l.graph_id
     WHERE g.graph_name = 'tap_gone_g' AND l.applied_at IS NULL}), '1',
    'its change stays pending');

# A superuser names a new owner; the janitor applies the change.
$node->safe_psql('postgres', q{
    SELECT plexaridb.pdb_mapped_graph_set_owner('tap_gone_g', 'tap_owner');
    GRANT SELECT ON public.tap_gone_t TO tap_owner;
    INSERT INTO public.tap_emp VALUES (16, 'wake2', 1);
});
ok($node->poll_query_until('postgres', q{
    SELECT count(*) = 0 FROM plexaridb.pdb_mapped_change_log l
      JOIN plexaridb.pdb_graphs g ON g.graph_id = l.graph_id
     WHERE g.graph_name = 'tap_gone_g' AND l.applied_at IS NULL}),
    'a new owner recovers it');

$node->stop;
done_testing();
