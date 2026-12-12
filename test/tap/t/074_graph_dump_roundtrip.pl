# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use File::Temp qw(tempdir);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The graph across pg_dump and a restore, through pdb_graph_dump.
#
# pg_dump writes an extension's tables only when they are marked; the graph
# travels through the one marked table pdb_graph_dump, whose read streams
# the graph and whose write restores it.  Each dump format is restored into
# a database of its own and compared with the source: every node and
# relationship row, the relationship types and their ids, the label counts,
# PageRank, the nodes a BFS reaches, the triangle count, and a materialized
# view over Cypher that pg_restore -j refreshes after the graph is back.
# The source's own answers are the reference.
#
# The source holds two named graphs with their memberships, a node that
# left the default graph, relationships inside and across graphs, and a
# property graph; a restore also runs under a tenant and into a target that
# forces row security.
#
# A graph registered over the database's own tables travels with its
# registration and comes back unverified until pdb_mapped_graph_verify
# has checked it against the restored tables, in every format and in a
# database the WAL apply worker follows.
#
# Then the refusals a real restore meets: a plain dump whose end row was
# cut off or moved, a dump by a role that is not a superuser, and a dump of
# a database copied with CREATE DATABASE ... TEMPLATE, which holds no graph
# store of its own: refused when the counts say the template held a graph,
# the relationship types alone when it held none.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('graph_dump_roundtrip');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;

$node->safe_psql('postgres', q{
    CREATE ROLE tap_reader LOGIN;
    GRANT pg_read_all_data TO tap_reader;
    CREATE DATABASE src;
});
$node->safe_psql('src', 'CREATE EXTENSION plexaridb');
$node->safe_psql('src', q{
    SET search_path = plexaridb, public;
    -- Nodes of two labels, one with a second label, properties of several
    -- shapes, and an id far above the node sequence.
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT g, CASE WHEN g % 3 = 0 THEN 'Thing' ELSE 'Person' END,
           CASE WHEN g % 5 = 0 THEN ARRAY['Person', 'Admin']
                WHEN g % 3 = 0 THEN ARRAY['Thing'] ELSE ARRAY['Person'] END,
           jsonb_build_object('name', 'n' || g, 'score', g * 1.5,
                              'tags', jsonb_build_array('a', g), 'note', 'é ' || g)
      FROM generate_series(1, 40) g;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9479001, 'Person', ARRAY['Person'], '{"name": "explicit"}');
    -- Relationships with properties and weights, explicit ids, a type that
    -- has no relationship, and relationships created without a payload.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight)
    SELECT 1000 + g, g, (g * 7) % 40 + 1, CASE WHEN g % 2 = 0 THEN 'KNOWS' ELSE 'LIKES' END,
           jsonb_build_object('since', 2000 + g), (g % 4) * 0.25
      FROM generate_series(1, 40) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (2001, 9479001, 1, 'KNOWS'), (2002, 1, 9479001, 'KNOWS'), (2003, 2, 3, 'KNOWS');
    SELECT pdb_edge_type_id('UNUSED');
    SELECT pdb_cypher('MATCH (a {name: "n4"}), (b {name: "n8"}) CREATE (a)-[:LIKES]->(b)');
    -- Two named graphs: nodes added to them, nodes whose home is one, a
    -- node that left the default graph, relationships inside them and
    -- across them, and a property graph.  Tenant and owner properties on
    -- a node travel as they are.
    SELECT pdb_create_graph('ga');
    SELECT pdb_create_graph('gb');
    SELECT count(pdb_add_node_to_graph(g, 'ga')) FROM generate_series(1, 12) g;
    SELECT count(pdb_add_node_to_graph(g, 'gb')) FROM generate_series(8, 20) g;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
    SELECT 500 + g, 'Person', ARRAY['Person'],
           jsonb_build_object('name', 'ga' || g, 'tenant_id', 't' || (g % 2), 'creator_id', 'u' || g),
           (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'ga')
      FROM generate_series(1, 4) g;
    SELECT pdb_add_node_to_graph(502, 'gb');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
    VALUES (3001, 501, 502, 'KNOWS', (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'ga')),
           (3002, 502, 1, 'KNOWS', 1);
    SELECT pdb_remove_node_from_graph(5, 'default');
    INSERT INTO pdb_property_graphs (graph_name, description, vertex_labels, edge_labels)
    VALUES ('pg_people', 'people', ARRAY['Person'], ARRAY['KNOWS']);
});
$node->safe_psql('src', q{
    CREATE MATERIALIZED VIEW public.person_count AS
    SELECT r::text AS r FROM plexaridb.pdb_cypher('MATCH (n:Person) RETURN count(n) AS c') r;
});
$node->safe_psql('src', 'SELECT plexaridb.pdb_graph_store_build()');

my %q = (
    nodes => q{SELECT md5(string_agg(node_id || '|' || node_type || '|' || node_labels::text || '|'
                                     || properties::text || '|' || created_at || '|' || updated_at
                                     || '|' || graph_id || '|' || in_default,
                                     ',' ORDER BY node_id))
                 FROM plexaridb.pdb_nodes},
    edges => q{SELECT md5(string_agg(edge_id || '|' || from_node || '|' || to_node || '|' || edge_type
                                     || '|' || properties::text || '|' || weight
                                     || '|' || graph_id || '|' || in_default,
                                     ',' ORDER BY edge_id))
                 FROM plexaridb.pdb_edges},
    graphs => q{SELECT string_agg(graph_id || ':' || graph_name, ',' ORDER BY graph_id)
                  FROM plexaridb.pdb_graphs},
    memberships => q{SELECT md5(string_agg(node_id || ':' || graph_id, ',' ORDER BY node_id, graph_id))
                       FROM plexaridb.pdb_node_graphs},
    scope => q{SELECT md5(string_agg(edge_id || ':' || graph_id, ',' ORDER BY edge_id, graph_id))
                 FROM plexaridb.pdb_edge_scope},
    partial => q{SELECT count(*) FROM plexaridb.pdb_default_graph_partial},
    property_graphs => q{SELECT string_agg(graph_name || ':' || vertex_labels::text || ':'
                                           || edge_labels::text, ',' ORDER BY graph_name)
                           FROM plexaridb.pdb_property_graphs},
    types => q{SELECT string_agg(edge_type || ':' || type_id || ':' || coalesce(registered_role::text, ''),
                                 ',' ORDER BY type_id)
                 FROM plexaridb.pdb_edge_types},
    labels => q{SELECT string_agg(label || '=' || count, ',' ORDER BY label) FROM plexaridb.pdb_label_counts},
    pagerank => q{SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ','
                                    ORDER BY node_id)
                    FROM plexaridb.pdb_pagerank(0.85, 20, 100)},
    bfs => q{SELECT array_agg(n ORDER BY n) FROM unnest(plexaridb.pdb_bfs_traversal(1, 3)) AS n},
    triangles => q{SELECT plexaridb.pdb_triangle_count(true)},
    view => q{SELECT string_agg(r, ',') FROM public.person_count},
);
# Each graph's nodes and relationships as Cypher counts them in it.
for my $g (qw(default ga gb))
{
    $q{"cypher_$g"} = qq{SET plexaridb.current_graph = '$g';
                         SELECT r::text FROM plexaridb.pdb_cypher(
                             'MATCH (n) OPTIONAL MATCH (n)-[e]->() RETURN count(DISTINCT n) AS n, count(e) AS e') r};
}
my %src = map { $_ => $node->safe_psql('src', $q{$_}) } keys %q;
is($node->safe_psql('src', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '45', 'the source holds 45 nodes');
for my $what (sort keys %q)
{
    isnt($src{$what}, '', "the source's $what are not empty");
}

my $dir = tempdir(CLEANUP => 1);
$node->command_ok(['pg_dump', '-Fp', '-f', "$dir/src.sql", '-d', $node->connstr('src')], 'plain dump');
$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/src.dump", '-d', $node->connstr('src')], 'custom dump');
$node->command_ok(['pg_dump', '-Fd', '-j', '2', '-f', "$dir/src.dir", '-d', $node->connstr('src')],
                  'directory dump with two jobs');
$node->command_ok(['pg_dump', '--inserts', '-f', "$dir/src_ins.sql", '-d', $node->connstr('src')],
                  'plain dump of INSERT statements');

my %restore = (
    r_plain   => ['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/src.sql"],
    r_custom  => ['pg_restore', "$dir/src.dump"],
    r_dir     => ['pg_restore', '-j', '2', "$dir/src.dir"],
    r_inserts => ['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/src_ins.sql"],
);
for my $db (sort keys %restore)
{
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->command_ok([@{ $restore{$db} }, '-d', $node->connstr($db)], "$db: restored");
    $node->safe_psql($db, 'SELECT plexaridb.pdb_graph_store_build()');
    for my $what (sort keys %q)
    {
        is($node->safe_psql($db, $q{$what}), $src{$what}, "$db: the $what match the source");
    }
    is($node->safe_psql($db, 'SELECT count(*) FROM plexaridb._pdb_graph_dump_park'), '0',
       "$db: the park is empty");
    is($node->safe_psql($db, 'SELECT delta_pending FROM plexaridb.pdb_graph_store_health()'), '0',
       "$db: a store build after the restore leaves nothing in the delta");
    # A graph created after the restore takes a new id.
    is($node->safe_psql($db, q{
        SELECT (plexaridb.pdb_create_graph('after_restore')
                > (SELECT max(graph_id) FROM plexaridb.pdb_graphs WHERE graph_name <> 'after_restore'))::text
    }), 'true', "$db: a graph created after the restore takes a new id");
    # A write after the restore takes ids past every restored one.
    is($node->safe_psql($db, q{
        SELECT ((r->>'id')::bigint > 9479001)::text
          FROM plexaridb.pdb_cypher('CREATE (n:Person {name: "new"}) RETURN id(n) AS id') r
    }), 'true', "$db: a new node takes an id past the restored ones");
}

# A restoring session with a tenant set restores the same graph: the
# restore clears the scope settings for its writes.  (CREATE EXTENSION
# itself refuses under a tenant, so the target's extension is installed
# first and the carrier's data restored into it.)
$node->safe_psql('postgres', 'CREATE DATABASE r_tenant');
$node->safe_psql('r_tenant', 'CREATE EXTENSION plexaridb');
{
    local $ENV{PGOPTIONS} = '-c plexaridb.tenant_id=t1';
    $node->command_ok(['pg_restore', '--data-only', '-t', 'pdb_graph_dump',
                       '-d', $node->connstr('r_tenant'), "$dir/src.dump"],
                      'r_tenant: restored by a session with a tenant set');
}
$node->safe_psql('r_tenant', 'SELECT plexaridb.pdb_graph_store_build()');
for my $what (qw(nodes edges memberships scope graphs partial))
{
    is($node->safe_psql('r_tenant', $q{$what}), $src{$what}, "r_tenant: the $what match the source");
}

# A target whose graph tables force row security takes the restore the
# same way: only the carrier's data is restored into it.
$node->safe_psql('postgres', 'CREATE DATABASE r_rls');
$node->safe_psql('r_rls', 'CREATE EXTENSION plexaridb');
$node->safe_psql('r_rls', q{
    SET client_min_messages = warning;
    SELECT plexaridb.pdb_enable_rls(enforce_tenant := true, revoke_aux := true);
});
is($node->safe_psql('r_rls', q{SELECT relforcerowsecurity FROM pg_class
                                WHERE oid = 'plexaridb.pdb_nodes'::regclass}),
   't', 'r_rls: the target forces row security on the node table');
$node->command_ok(['pg_restore', '--data-only', '-t', 'pdb_graph_dump',
                   '-d', $node->connstr('r_rls'), "$dir/src.dump"],
                  'r_rls: the carrier restored into it');
for my $what (qw(nodes edges memberships scope graphs partial))
{
    is($node->safe_psql('r_rls', $q{$what}), $src{$what}, "r_rls: the $what match the source");
}

# A graph registered over the database's own tables travels with its
# registration.  The source holds a copying graph over two tables joined by
# a foreign key, with a change no refresh has applied yet and a
# materialized view over Cypher, and a topology graph over a table with a
# composite key and a join table.  Each format restores the registrations
# unverified: the copying graph's rows read, nothing syncs and no
# topology value is read until pdb_mapped_graph_verify has compared the
# node map with the restored tables.  Verified, the carried change and a
# write made after the restore reach the graph.
$node->safe_psql('postgres', 'CREATE DATABASE regsrc');
$node->safe_psql('regsrc', 'CREATE EXTENSION plexaridb');
$node->safe_psql('regsrc', q{
    SET client_min_messages = warning;
    CREATE TABLE public.people (id int PRIMARY KEY, name text);
    INSERT INTO public.people VALUES (1, 'a'), (2, 'b'), (3, 'c');
    CREATE TABLE public.orders (id int PRIMARY KEY, person_id int REFERENCES public.people,
                                amount int);
    INSERT INTO public.orders VALUES (10, 1, 5), (11, 1, 7), (12, 3, 9);
    SELECT count(*) FROM plexaridb.pdb_mapped_graph_create('reg', 'people', 'id');
    SELECT count(*) FROM plexaridb.pdb_mapped_graph_create('reg', 'orders', 'id');
    SELECT plexaridb.pdb_mapped_graph_add_relation('reg', 'orders', 'person_id', 'people',
                                                     'PLACED_BY');
    SELECT plexaridb.pdb_mapped_graph_install_triggers('reg');
    UPDATE public.people SET name = 'b2' WHERE id = 2;
    CREATE TABLE public.seats (site int, seat text, cap int, PRIMARY KEY (site, seat));
    INSERT INTO public.seats VALUES (1, 'x', 10), (1, 'y', 20), (2, 'x', 30);
    CREATE TABLE public.seat_links (fs int, ft text, ts int, tt text);
    INSERT INTO public.seat_links VALUES (1, 'x', 1, 'y'), (1, 'y', 2, 'x');
    SELECT count(*) FROM plexaridb.pdb_mapped_graph_create_topology(
        'topo', 'public.seats', ARRAY['site', 'seat'], 'Seat');
    SELECT plexaridb.pdb_mapped_graph_add_join_table(
        'topo', 'public.seat_links', ARRAY['fs', 'ft'], 'public.seats', ARRAY['ts', 'tt'],
        'public.seats', 'NEXT');
    CREATE FUNCTION public.reg_orders_q() RETURNS SETOF jsonb LANGUAGE sql
    SET plexaridb.current_graph = 'reg' AS $$
        SELECT * FROM plexaridb.pdb_cypher(
            'MATCH (o:Orders)-[:PLACED_BY]->(p:People) RETURN p.name AS name, o.amount AS amount')
    $$;
    CREATE MATERIALIZED VIEW public.reg_orders AS SELECT r FROM public.reg_orders_q() r;
});
my %reg_q = (
    node_map => q{SELECT string_agg(source_table || ':' || array_to_string(source_pk, '/'), ','
                                    ORDER BY source_table, source_pk)
                    FROM plexaridb.pdb_mapped_node_map WHERE deleted_at IS NULL},
    mappings => q{SELECT string_agg(graph_name || ':' || mapping_type || ':' || storage, ','
                                    ORDER BY mapping_id)
                    FROM plexaridb.pdb_mapped_graph_mappings},
    pending  => q{SELECT string_agg(source_table || ':' || source_pk || ':' || op, ','
                                    ORDER BY log_seq)
                    FROM plexaridb.pdb_mapped_change_log WHERE applied_at IS NULL},
    copy     => q{SELECT string_agg(r::text, ',' ORDER BY r::text) FROM public.reg_orders_q() r},
    view     => q{SELECT string_agg(r::text, ',' ORDER BY r::text) FROM public.reg_orders},
);
my %reg_src = map { $_ => $node->safe_psql('regsrc', $reg_q{$_}) } keys %reg_q;
for my $k (sort keys %reg_q) {
    isnt($reg_src{$k}, '', "regsrc: $k is not empty, so the compares below compare something");
}
like($reg_src{pending}, qr/^people:2:U$/, 'regsrc: the update of b waits for a refresh');
my $topo_q = q{SET plexaridb.current_graph = 'topo';
               SELECT string_agg(r::text, ',' ORDER BY r::text) FROM plexaridb.pdb_cypher(
                   'MATCH (a:Seat)-[:NEXT]->(b:Seat) RETURN a.cap, b.cap') r};
my $topo_src = $node->safe_psql('regsrc', $topo_q);
ok($topo_src =~ /10/, 'regsrc: the topology graph reads its values');

$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/reg.dump", '-d', $node->connstr('regsrc')],
                  'regsrc: custom dump');
$node->command_ok(['pg_dump', '-Fd', '-j', '2', '-f', "$dir/reg.dir",
                   '-d', $node->connstr('regsrc')], 'regsrc: directory dump, two jobs');
$node->command_ok(['pg_dump', '--inserts', '-f', "$dir/reg_ins.sql",
                   '-d', $node->connstr('regsrc')], 'regsrc: plain dump of INSERTs');
my %reg_restores = (
    rr_custom  => ['pg_restore', "$dir/reg.dump"],
    rr_dir     => ['pg_restore', '-j', '2', "$dir/reg.dir"],
    rr_inserts => ['psql', '-X', '-v', 'ON_ERROR_STOP=1', '-q', '-f', "$dir/reg_ins.sql"],
);
for my $db (sort keys %reg_restores) {
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->command_ok([@{ $reg_restores{$db} }, '-d', $node->connstr($db)], "$db: restored");
    for my $k (sort keys %reg_q) {
        is($node->safe_psql($db, $reg_q{$k}), $reg_src{$k}, "$db: $k as in the source");
    }
    is($node->safe_psql($db, q{SELECT bool_or(verified) FROM plexaridb.pdb_mapped_graph_mappings}),
       'f', "$db: the registrations come back unverified");
    my ($o, $e);
    $node->psql($db, q{SELECT * FROM plexaridb.pdb_mapped_graph_refresh('reg')},
                stdout => \$o, stderr => \$e);
    like($e, qr/was brought back by a restore and is not verified yet/,
         "$db: a refresh is refused until the graph is verified");
    $node->psql($db, $topo_q, stdout => \$o, stderr => \$e);
    like($e, qr/a registration a restore brought back and nothing has verified yet/,
         "$db: a topology value read is refused until the graph is verified");
    is($node->safe_psql($db, q{SELECT string_agg(check_name, ',') FROM plexaridb.pdb_mapped_graph_verify('reg') WHERE check_name <> 'source_name'}),
       'owner_privileged', "$db: a superuser owner is reported, not accepted, by default");
    is($node->safe_psql($db, q{SELECT string_agg(check_name, ',') FROM plexaridb.pdb_mapped_graph_verify('reg', p_privileged_owner => true) WHERE check_name <> 'source_name'}),
       'verified', "$db: the copying graph verifies");
    is($node->safe_psql($db, q{SELECT string_agg(check_name, ',') FROM plexaridb.pdb_mapped_graph_verify('topo', p_privileged_owner => true) WHERE check_name <> 'source_name'}),
       'verified', "$db: the topology graph verifies");
    is($node->safe_psql($db, $topo_q), $topo_src, "$db: the topology graph reads its values");
    $node->safe_psql($db, q{INSERT INTO public.people VALUES (4, 'd');
                            INSERT INTO public.orders VALUES (13, 4, 11);});
    $node->safe_psql($db, q{SELECT plexaridb.pdb_mapped_refresh_pending()});
    is($node->safe_psql($db, $reg_q{pending}), '', "$db: every logged change applied");
    is($node->safe_psql($db, q{SET plexaridb.current_graph = 'reg';
                               SELECT string_agg(r::text, ',' ORDER BY r::text) FROM plexaridb.pdb_cypher(
                                   'MATCH (p:People) RETURN p.name') r}),
       $node->safe_psql($db, q{SELECT string_agg(format('{"p.name": "%s"}', name), ',' ORDER BY format('{"p.name": "%s"}', name)) FROM public.people}),
       "$db: the carried change and a write made after the restore reached the graph");
    like($node->safe_psql($db, q{SET plexaridb.current_graph = 'reg';
                                 SELECT string_agg(r::text, ',') FROM plexaridb.pdb_cypher(
                                     'MATCH (p:People {name: "d"}) RETURN p.name') r}),
         qr/"d"/, "$db: the node a write after the restore made is there");
}

# A database the WAL apply worker follows: its slot is the server's and was
# not carried, so verify reports that the graph needs rebuilding from its
# sources, and rebuilds it when asked.
my $wal = PostgreSQL::Test::Cluster->new('graph_dump_wal');
$wal->init(allows_streaming => 'logical');
$wal->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.wal_apply_enabled = on
plexaridb.wal_apply_database = 'rr_wal'
});
$wal->start;
$wal->safe_psql('postgres', 'CREATE DATABASE rr_wal');
$wal->command_ok(['pg_restore', '-d', $wal->connstr('rr_wal'), "$dir/reg.dump"], 'rr_wal: restored');
is($wal->safe_psql('rr_wal', q{SELECT string_agg(check_name, ',') FROM plexaridb.pdb_mapped_graph_verify('reg', p_privileged_owner => true) WHERE check_name <> 'source_name'}),
   'wal', 'rr_wal: verify reports the slot that was not carried');
is($wal->safe_psql('rr_wal', q{SELECT bool_or(verified) FROM plexaridb.pdb_mapped_graph_mappings
                               WHERE graph_name = 'reg'}),
   'f', 'rr_wal: and leaves the graph unverified');
is($wal->safe_psql('rr_wal', q{SELECT string_agg(check_name, ',') FROM plexaridb.pdb_mapped_graph_verify('reg', true, true) WHERE check_name <> 'source_name'}),
   'verified', 'rr_wal: verify with a resync rebuilds the graph and verifies it');
is($wal->safe_psql('rr_wal', $reg_q{copy}), $reg_src{copy}, 'rr_wal: the rebuilt graph answers as the source');
$wal->stop;

# A plain dump of INSERT statements, restored without a single transaction,
# whose end row is cut off: every row restores, nothing is written to the
# graph, and the rows stay parked until the next header.  With the end row
# moved ahead of a relationship, the restore stops at the end row.
my @lines = do { open my $fh, '<', "$dir/src_ins.sql" or die; <$fh> };
my ($end_at) = grep { $lines[$_] =~ /^INSERT INTO plexaridb\.pdb_graph_dump VALUES \('end'/ } 0 .. $#lines;
ok(defined $end_at, 'the plain dump holds the end row');
my $prev_rel = (grep { $_ < $end_at && $lines[$_] =~ /VALUES \('relationship'/ } 0 .. $#lines)[-1];
{
    open my $fh, '>', "$dir/cut.sql" or die;
    print $fh @lines[grep { $_ != $end_at } 0 .. $#lines];
    close $fh;
    my @moved = @lines;
    @moved[$prev_rel, $end_at] = @moved[$end_at, $prev_rel];
    open $fh, '>', "$dir/moved.sql" or die;
    print $fh @moved;
    close $fh;
}
$node->safe_psql('postgres', 'CREATE DATABASE r_cut');
$node->command_ok(['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/cut.sql",
                   '-d', $node->connstr('r_cut')], 'r_cut: the restore without its end row runs');
is($node->safe_psql('r_cut', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '0',
   'r_cut: and writes no node');
cmp_ok($node->safe_psql('r_cut', 'SELECT count(*) FROM plexaridb._pdb_graph_dump_park'), '>', 0,
       'r_cut: the rows stay parked');

$node->safe_psql('postgres', 'CREATE DATABASE r_moved');
my ($rc, $out, $err) = $node->psql('r_moved', undef, extra_params => ['-v', 'ON_ERROR_STOP=1', '-f', "$dir/moved.sql"]);
isnt($rc, 0, 'r_moved: the restore with its end row moved stops');
like($err, qr/the end row counts \d+ relationship rows, and the stream holds \d+/,
     'r_moved: at the end row, naming the counts');
is($node->safe_psql('r_moved', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '0',
   'r_moved: and writes no node');

# Only a superuser dumps the graph.  A role that may read every table
# fails the dump: PostgreSQL stops it at the first table under row
# security, which pg_dump will not read as a role the policies bind.  And
# the carrier refuses that role itself, so reading it directly hands the
# graph to no one past its confinement.
$node->command_fails(['pg_dump', '-f', "$dir/reader.sql", '-d', $node->connstr('src'),
                      '-U', 'tap_reader'],
                     'a dump by a role that is not a superuser fails');
my ($reader_rc, $reader_out, $reader_err) = $node->psql('src',
    'COPY plexaridb.pdb_graph_dump TO STDOUT', extra_params => ['-U', 'tap_reader']);
isnt($reader_rc, 0, 'the carrier read by that role fails');
like($reader_err, qr/only a superuser may read pdb_graph_dump/, 'refused at the carrier');

# A database copied with CREATE DATABASE ... TEMPLATE has no graph store of
# its own.  The copy of a database holding a graph refuses to dump, naming
# the cure, rather than dump its graph as empty.
$node->safe_psql('postgres', 'CREATE DATABASE tcopy TEMPLATE src');
($out, $err) = run_command(['pg_dump', '-Fc', '-f', "$dir/tcopy.dump",
                               '-d', $node->connstr('tcopy')]);
like($err, qr/the graph store of database "tcopy" is missing/,
     'a TEMPLATE copy of a graph refuses to dump');
like($err, qr/after CREATE DATABASE \.\.\. TEMPLATE, the graph is the template's alone/,
     'naming the cure');

# The copy of a database whose graph is empty dumps its relationship types.
$node->safe_psql('postgres', 'CREATE DATABASE esrc');
$node->safe_psql('esrc', 'CREATE EXTENSION plexaridb');
$node->safe_psql('esrc', q{SELECT plexaridb.pdb_edge_type_id('ONLY_TYPE')});
$node->safe_psql('postgres', 'CREATE DATABASE ecopy TEMPLATE esrc');
$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/ecopy.dump", '-d', $node->connstr('ecopy')],
                  'a TEMPLATE copy of an empty graph dumps');
like(slurp_file($node->logfile),
     qr/its counts say its graph is empty, so the dump carries no node or relationship/,
     'and says it carries no node');
$node->safe_psql('postgres', 'CREATE DATABASE r_ecopy');
$node->command_ok(['pg_restore', '-d', $node->connstr('r_ecopy'), "$dir/ecopy.dump"],
                  'r_ecopy: restored');
is($node->safe_psql('r_ecopy', q{
    SELECT (SELECT count(*) FROM plexaridb.pdb_nodes) || '/'
           || (SELECT string_agg(edge_type, ',') FROM plexaridb.pdb_edge_types)
}), '0/ONLY_TYPE', 'r_ecopy: with its relationship type and no node');

$node->stop;
done_testing();
