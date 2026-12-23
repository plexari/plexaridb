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
# Every marked table of the extension across pg_dump and a restore.
#
# pg_dump writes the rows of an extension's table only when the table is
# marked with pg_extension_config_dump.  sql/dump_manifest.toml decides
# that for each table, and the marks are generated from it.  This test
# takes the marks from the installed extension, not from the manifest, so
# it tests what an install does:
#
#   * every marked table holds at least one row of the user's in the
#     source (a table this test cannot fill fails it, so a newly marked
#     table arrives with a row here);
#   * after pg_dump and a restore that stops on any error, in each dump
#     format, every marked table holds the rows the source holds, rows the
#     install script inserts are there once, and every marked sequence is
#     where the source left it;
#   * what a marked row implies but a dump does not hold is derived again
#     by the function the manifest names: full-text documents;
#   * a constraint declared in Cypher still refuses a duplicate, whichever
#     of the graph and the constraint the restore loads first, or both at
#     once (pg_restore -j);
#   * a table whose rows pg_dump cannot restore in a working order fails
#     the dump, naming the table and the option that leaves it out, and
#     the dump succeeds with that option.
#
# PostgreSQL's own answers in the source database are the reference.
# ============================================================================

# No janitor: the test builds no store, and a build of its own would only
# add noise.
my $node = PostgreSQL::Test::Cluster->new('dump_manifest_roundtrip');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;

$node->safe_psql('postgres', 'CREATE ROLE tap_limited; CREATE DATABASE src;');
$node->safe_psql('src', 'CREATE EXTENSION plexaridb');

# The marked tables, apart from the carrier (which holds no rows of its
# own) and those whose condition refuses.
my $marked_q = q{
    SELECT c.relname
      FROM pg_extension e,
           unnest(e.extconfig, e.extcondition) AS x(oid, cond)
      JOIN pg_class c ON c.oid = x.oid
     WHERE e.extname = 'plexaridb' AND c.relkind = 'r'
       AND c.relname <> 'pdb_graph_dump'
       AND x.cond NOT LIKE '%_pdb_dump_refuse%'
     ORDER BY 1};
my @marked = split /\n/, $node->safe_psql('src', $marked_q);
cmp_ok(scalar @marked, '>', 30, 'the extension marks its tables: ' . scalar(@marked));

# A graph, and the registries whose rows have a shape of their own.
$node->safe_psql('src', q{
    SET search_path = plexaridb, public;
    SELECT pdb_cypher('CREATE (:DumpDoc {name: "a", bio: "quick brown fox"}),
                              (:DumpDoc {name: "b", bio: "lazy dog"})-[:DUMP_REL]->(:DumpDoc {name: "c"})');
    -- The constraint keeps its keys in pdb_node_unique_keys and they are
    -- built whole, the state a restored row must not be trusted with.
    SET plexaridb.constraint_keys_in_store = off;
    SELECT pdb_cypher('CREATE CONSTRAINT dump_doc_name FOR (n:DumpDoc) REQUIRE n.name IS UNIQUE');
    -- Two properties: such a constraint keeps its keys there at the defaults.
    SELECT pdb_cypher('CREATE (:DumpPair {a: 1, b: 2})');
    RESET plexaridb.constraint_keys_in_store;
    SELECT pdb_cypher('CREATE CONSTRAINT dump_pair FOR (n:DumpPair) REQUIRE (n.a, n.b) IS UNIQUE');
    SELECT pdb_graph_constraints_validate();
    SELECT pdb_fulltext_create_index('nodes', 'dump_doc_bio', ARRAY['bio']);
    SELECT pdb_register_cypher_function('dump.twice', '$1 * 2', 1);
    SELECT pdb_store_register_hot_property('name', 'DumpDoc');
    SELECT pdb_create_materialized_view('dump_view', 'MATCH (n:DumpDoc) RETURN n.name AS name');
    SELECT pdb_set_algorithm_limit('dump_algorithm', 5, 'a limit of the user''s');
    SELECT pdb_set_algorithm_limit('pagerank', 123, 'a built-in limit, changed');
    SELECT pdb_add_error_code('DUMP1', 'an error code of the user''s');
    SELECT pdb_set_rate_limit('tap_limited', 3, 600);
    SELECT pdb_on_disconnect('SELECT 1');
    SELECT pdb_create_snapshot('dump_snapshot');
    SELECT pdb_add_immutable_constraint('node', 'DumpDoc', 'bio');
    SELECT pdb_enable_immutable_checks();
    INSERT INTO pdb_index_hints (index_name, hint_type) VALUES ('dump_index', 'use');
    INSERT INTO pdb_ttl_policies (entity_type, label_filter, ttl_seconds) VALUES ('node', 'DumpNoSuchLabel', 3600);
});

# Every other marked table that is still empty takes one generated row:
# a value for each column that has no default and may not be null, the
# first value a CHECK constraint lists where one names the column.  Two
# passes, so that a table whose row references another's is filled after
# it; the second pass lets any error through.
$node->safe_psql('src', q{
    SET search_path = plexaridb, public;
    DO $$
    DECLARE t text; cols text; vals text; r record; n bigint; pass int; allowed text;
    BEGIN
      FOR pass IN 1..2 LOOP
      FOR t IN SELECT c.relname FROM pg_extension e, unnest(e.extconfig, e.extcondition) AS x(oid, cond)
                 JOIN pg_class c ON c.oid = x.oid
                WHERE e.extname = 'plexaridb' AND c.relkind = 'r'
                  AND c.relname NOT IN ('pdb_graph_dump', 'pdb_rls_record')
                  AND x.cond NOT LIKE '%_pdb_dump_refuse%' ORDER BY 1 LOOP
        EXECUTE format('SELECT count(*) FROM %I', t) INTO n;
        CONTINUE WHEN n > 0;
        cols := ''; vals := '';
        FOR r IN SELECT a.attname, a.atttypid::regtype::text AS ty
                   FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                  WHERE a.attrelid = ('plexaridb.' || t)::regclass AND a.attnum > 0 AND NOT a.attisdropped
                    AND d.oid IS NULL AND a.attnotnull LOOP
          allowed := NULL;
          SELECT (regexp_match(pg_get_constraintdef(k.oid),
                               '\(' || r.attname || ' = ANY \(ARRAY\[''([^'']+)'''))[1] INTO allowed
            FROM pg_constraint k
           WHERE k.conrelid = ('plexaridb.' || t)::regclass AND k.contype = 'c'
             AND pg_get_constraintdef(k.oid) LIKE '%(' || r.attname || ' = ANY%' LIMIT 1;
          cols := cols || quote_ident(r.attname) || ',';
          vals := vals || CASE
            WHEN allowed IS NOT NULL THEN quote_literal(allowed)
            WHEN r.ty IN ('text', 'character varying', 'name') THEN quote_literal('dump_probe')
            WHEN r.ty IN ('integer', 'bigint', 'smallint', 'numeric', 'real', 'double precision') THEN '7'
            WHEN r.ty = 'boolean' THEN 'true'
            WHEN r.ty = 'jsonb' THEN quote_literal('{}') || '::jsonb'
            WHEN r.ty = 'text[]' THEN quote_literal('{a}') || '::text[]'
            WHEN r.ty LIKE 'timestamp%' THEN quote_literal('2026-01-01')
            ELSE 'NULL' END || ',';
        END LOOP;
        BEGIN
          IF cols = '' THEN EXECUTE format('INSERT INTO %I DEFAULT VALUES', t);
          ELSE EXECUTE format('INSERT INTO %I (%s) VALUES (%s)', t, rtrim(cols, ','), rtrim(vals, ','));
          END IF;
        EXCEPTION WHEN OTHERS THEN
          IF pass = 2 THEN RAISE; END IF;
        END;
      END LOOP;
      END LOOP;
    END $$;
});

# What the source holds: for each marked table its row count, the count of
# rows its condition selects (the user's rows), and a digest of every row;
# and each marked sequence's position.
sub table_state
{
    my ($db) = @_;
    return $node->safe_psql($db, q{
        SET search_path = plexaridb, public;
        CREATE TEMP TABLE st (name text, total bigint, chosen bigint, digest text);
        DO $$
        DECLARE r record;
        BEGIN
          -- Every column of every row, but for the state of a constraint's
          -- keys, which a restored row must arrive without.
          FOR r IN SELECT c.relname, x.cond,
                          CASE WHEN c.relname = 'pdb_declared_constraints'
                               THEN '(to_jsonb(t) - ''keys_complete'' - ''keys_triggers'')::text'
                               ELSE 't::text' END AS what
                     FROM pg_extension e,
                          unnest(e.extconfig, e.extcondition) AS x(oid, cond)
                     JOIN pg_class c ON c.oid = x.oid
                    WHERE e.extname = 'plexaridb' AND c.relkind = 'r'
                      AND c.relname <> 'pdb_graph_dump'
                      AND x.cond NOT LIKE '%_pdb_dump_refuse%' LOOP
            EXECUTE format('INSERT INTO st SELECT %L, (SELECT count(*) FROM %I),
                                   (SELECT count(*) FROM %I %s),
                                   (SELECT md5(coalesce(string_agg(%s, E''\n'' ORDER BY %s), '''')) FROM %I t)',
                           r.relname, r.relname, r.relname, r.cond, r.what, r.what, r.relname);
          END LOOP;
        END $$;
        SELECT name || ' total=' || total || ' chosen=' || chosen || ' ' || digest FROM st ORDER BY name;
    });
}
sub sequence_state
{
    my ($db) = @_;
    return $node->safe_psql($db, q{
        SELECT s.sequencename || '=' || coalesce(s.last_value::text, 'unused')
          FROM pg_extension e, unnest(e.extconfig) AS x(oid)
          JOIN pg_class c ON c.oid = x.oid AND c.relkind = 'S'
          JOIN pg_sequences s ON s.schemaname = 'plexaridb' AND s.sequencename = c.relname
         WHERE e.extname = 'plexaridb' ORDER BY 1});
}

my $src_tables = table_state('src');
my $src_seqs = sequence_state('src');
for my $line (split /\n/, $src_tables)
{
    my ($name, $chosen) = $line =~ /^(\S+) total=\d+ chosen=(\d+)/;
    next if $name eq 'pdb_rls_record';    # its restore has a test of its own
    cmp_ok($chosen, '>', 0, "src: $name holds a row its mark selects");
}
like($src_seqs, qr/pdb_ttl_policies_policy_id_seq=1/, 'src: a marked sequence has moved');

my %probe = (
    'function'   => q{SELECT * FROM plexaridb.pdb_cypher('RETURN dump.twice(21) AS v')},
    'view rows'  => q{SELECT count(*) FROM plexaridb.pdb_matview_dump_view},
    'documents'  => q{SELECT count(*) FROM plexaridb.pdb_node_fulltext},
    'search'     => q{SELECT count(*) FROM plexaridb.pdb_fulltext_search_nodes(ARRAY['bio'], 'fox')},
    'limit'      => q{SELECT max_objects FROM plexaridb.pdb_algorithm_limits WHERE algorithm_name = 'dump_algorithm'},
);
my %src = map { $_ => $node->safe_psql('src', $probe{$_}) } keys %probe;
is($src{'search'}, '1', 'src: the full-text search finds its node');
is($node->safe_psql('src', q{SELECT count(*) FROM plexaridb.pdb_declared_constraints
                               WHERE keys_complete AND NOT keys_in_store}),
   '2', 'src: both constraints say their keys are whole, in the key table');
is($src{'function'}, '{"v": 42}', 'src: the user function answers');

my $dir = tempdir(CLEANUP => 1);
$node->command_ok(['pg_dump', '-Fp', '-f', "$dir/src.sql", '-d', $node->connstr('src')], 'plain dump');
$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/src.dump", '-d', $node->connstr('src')], 'custom dump');
$node->command_ok(['pg_dump', '-Fd', '-j', '2', '-f', "$dir/src.dir", '-d', $node->connstr('src')],
                  'directory dump');

# pg_restore -j loads the graph and the constraints in either order; a list
# makes each order certain.  The archive's own entries, those two moved to
# the front of the data.
sub restore_list
{
    my ($file, @first) = @_;
    my @lines = split /\n/, (run_command(['pg_restore', '-l', "$dir/src.dump"]))[0];
    my (@head, @rest);
    for my $table (@first)
    {
        my @entry = grep { / TABLE DATA plexaridb \Q$table\E / } @lines;
        is(scalar @entry, 1, "$file: the archive has one entry of $table");
        push @head, @entry;
    }
    for my $line (@lines)
    {
        next if grep { $_ eq $line } @head;
        push @rest, $line;
    }
    my ($at) = grep { $rest[$_] =~ / TABLE DATA / } 0 .. $#rest;
    splice(@rest, $at, 0, @head);
    append_to_file("$dir/$file", join("\n", @rest) . "\n");
    return "$dir/$file";
}

my %restore = (
    r_constraint_first => ['pg_restore', '--exit-on-error', '-L',
        restore_list('constraint_first', 'pdb_declared_constraints', 'pdb_graph_dump'),
        "$dir/src.dump"],
    r_graph_first => ['pg_restore', '--exit-on-error', '-L',
        restore_list('graph_first', 'pdb_graph_dump', 'pdb_declared_constraints'),
        "$dir/src.dump"],
    r_plain  => ['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-f', "$dir/src.sql"],
    r_custom => ['pg_restore', '--exit-on-error', "$dir/src.dump"],
    r_dir    => ['pg_restore', '--exit-on-error', '-j', '2', "$dir/src.dir"],
);
for my $db (sort keys %restore)
{
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->command_ok([@{ $restore{$db} }, '-d', $node->connstr($db)], "$db: restored without an error");
    is(table_state($db), $src_tables, "$db: every marked table holds the source's rows");
    is(sequence_state($db), $src_seqs, "$db: every marked sequence is where the source left it");
    for my $what ('function', 'view rows', 'limit')
    {
        is($node->safe_psql($db, $probe{$what}), $src{$what}, "$db: the $what matches the source");
    }

    # The registry of full-text indexes travels; its documents are derived.
    $node->safe_psql($db, 'SELECT plexaridb.pdb_node_fulltext_rebuild()');
    for my $what ('documents', 'search')
    {
        is($node->safe_psql($db, $probe{$what}), $src{$what},
           "$db: the full-text $what match the source after the rebuild");
    }

    # The constraint holds from the moment the restore ends: its keys are
    # written as the nodes load, or as its row arrives after them.  The row
    # says all the same that they are not known whole, so no lookup trusts
    # them until they are built, as the manifest says.
    is($node->safe_psql($db, 'SELECT bool_or(keys_complete) FROM plexaridb.pdb_declared_constraints'),
       'f', "$db: no restored constraint says its keys are whole");
    my ($rc, $out, $err) = $node->psql($db,
        q{SELECT plexaridb.pdb_cypher('CREATE (:DumpDoc {name: "a"})')});
    isnt($rc, 0, "$db: a duplicate of a unique value is refused before the keys are recorded whole");
    like($err, qr/dump_doc_name/, "$db: by the restored constraint");
    ($rc, $out, $err) = $node->psql($db,
        q{SELECT plexaridb.pdb_cypher('CREATE (:DumpPair {a: 1, b: 2})')});
    isnt($rc, 0, "$db: and one of a pair of values");
    like($err, qr/dump_pair/, "$db: by its constraint");
    $node->safe_psql($db, 'SELECT plexaridb.pdb_graph_constraints_validate()');
    ($rc, $out, $err) = $node->psql($db,
        q{SELECT plexaridb.pdb_cypher('CREATE (:DumpDoc {name: "b"})')});
    isnt($rc, 0, "$db: and after they are built");

    # The immutability rule travels; the trigger that enforces it is on a
    # graph table, which pg_dump does not write, and the manifest names the
    # function that puts it back.
    $node->safe_psql($db, 'SELECT plexaridb.pdb_enable_immutable_checks()');
    ($rc, $out, $err) = $node->psql($db,
        q{UPDATE plexaridb.pdb_nodes SET properties = properties || '{"bio": "changed"}'
           WHERE properties ->> 'name' = 'a'});
    isnt($rc, 0, "$db: a change to an immutable property is refused once the checks are enabled");
    like($err, qr/immutable/i, "$db: as immutable");
}

# The two loads at once: the nodes' transaction is still open when the
# constraint's row arrives, so neither sees the other.  The row waits for the
# nodes and gives them their keys.
$node->safe_psql('postgres', 'CREATE DATABASE at_once');
$node->safe_psql('at_once', 'CREATE EXTENSION plexaridb');
my $nodes = $node->background_psql('at_once');
$nodes->query_safe('BEGIN');
$nodes->query_safe(q{SELECT plexaridb.pdb_cypher('CREATE (:DumpDoc {name: "a"})')});
# A REPEATABLE READ transaction whose snapshot is older than the nodes: the
# keys are built from what is committed once the wait ends.
my $row = $node->background_psql('at_once');
$row->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$row->query_safe('SELECT count(*) FROM plexaridb.pdb_nodes');
$row->query_until(qr/sent/, q{\echo sent
INSERT INTO plexaridb.pdb_declared_constraints (constraint_name, entity, label, kind, properties)
VALUES ('dump_doc_name', 'node', 'DumpDoc', 'UNIQUE', '{name}');
});
ok($node->poll_query_until('at_once', q{
    SELECT count(*) = 1 FROM pg_locks
     WHERE NOT granted AND relation = 'plexaridb.pdb_nodes'::regclass}),
   'a constraint row that arrives during a load of nodes waits for it');
$nodes->query_safe('COMMIT');
$row->query_safe('COMMIT');
$nodes->quit;
$row->quit;
{
    my ($rc, $out, $err) = $node->psql('at_once',
        q{SELECT plexaridb.pdb_cypher('CREATE (:DumpDoc {name: "a"})')});
    isnt($rc, 0, 'and then a duplicate of one of those nodes is refused');
    like($err, qr/dump_doc_name/, 'by that constraint');
}

# Nodes that already break one of the constraints a restore writes: that one
# is named in a warning, and all of them are kept.
$node->safe_psql('postgres', 'CREATE DATABASE broken');
$node->safe_psql('broken', 'CREATE EXTENSION plexaridb');
$node->safe_psql('broken', q{SELECT plexaridb.pdb_cypher('CREATE (:Doc {name: "a", code: 1}),
                                                                 (:Doc {name: "a", code: 2})')});
{
    my ($rc, $out, $err) = $node->psql('broken', q{
        INSERT INTO plexaridb.pdb_declared_constraints (constraint_name, entity, label, kind, properties)
        VALUES ('doc_name', 'node', 'Doc', 'UNIQUE', '{name}'),
               ('doc_code', 'node', 'Doc', 'UNIQUE', '{code}'),
               ('doc_named', 'node', 'Doc', 'NOT_NULL', '{name}')});
    is($rc, 0, 'constraints that arrive over a duplicate are kept');
    like($err, qr/WARNING: .*"doc_name"/, 'and a warning names the one it breaks');
    unlike($err, qr/doc_code/, 'and no other');
    is($node->safe_psql('broken', 'SELECT count(*) FROM plexaridb.pdb_declared_constraints'), '3',
       'all three are there');
    ($rc, $out, $err) = $node->psql('broken',
        q{SELECT plexaridb.pdb_cypher('CREATE (:Doc {name: "z", code: 2})')});
    like($err, qr/doc_code/, 'the unbroken one refuses a duplicate');
    ($rc, $out, $err) = $node->psql('broken',
        q{SELECT plexaridb.pdb_cypher('CREATE (:Doc {name: "a", code: 3})')});
    is($rc, 0, 'the broken one accepts a value of a node loaded before it, as the warning says');
    ($rc, $out, $err) = $node->psql('broken', 'SELECT plexaridb.pdb_graph_constraints_validate()');
    isnt($rc, 0, 'and validate reports the duplicate that was there');
    like($err, qr/doc_name/, 'by its constraint');
}

# A table whose rows a dump cannot restore in a working order refuses the
# dump while it holds rows.  One at a time: the external id of a node, a
# hook.
$node->safe_psql('src', q{
    CREATE FUNCTION plexaridb.dump_hook(jsonb) RETURNS void LANGUAGE sql AS 'SELECT 1';
});
my @refusals = (
    ['pdb_external_ids',
     q{SELECT plexaridb.pdb_set_external_id((SELECT min(node_id) FROM plexaridb.pdb_nodes), 'dump-ext-1')}],
    ['pdb_graph_hooks', q{SELECT plexaridb.pdb_register_hook('after_node_create', NULL, 'dump_hook')}],
);
my @exclude;
for my $r (@refusals)
{
    my ($table, $fill) = @$r;
    $node->safe_psql('src', $fill);
    my ($out, $err) = run_command(['pg_dump', '-Fc', '-f', "$dir/refused.dump", @exclude,
                                   '-d', $node->connstr('src')]);
    like($err, qr/pg_dump cannot carry the rows of plexaridb\.$table/,
         "a dump refuses while $table holds rows");
    like($err, qr/--exclude-table-data=plexaridb\.$table/, "and names the option that leaves $table out");
    push @exclude, "--exclude-table-data=plexaridb.$table";
    $node->command_ok(['pg_dump', '-Fc', '-f', "$dir/excluded.dump", @exclude,
                       '-d', $node->connstr('src')], "with that option the dump succeeds");
}
$node->safe_psql('postgres', 'CREATE DATABASE r_excluded');
$node->command_ok(['pg_restore', '--exit-on-error', '-d', $node->connstr('r_excluded'), "$dir/excluded.dump"],
                  'r_excluded: a dump that left the refused tables out restores');
is($node->safe_psql('r_excluded', 'SELECT count(*) FROM plexaridb.pdb_external_ids'), '0',
   'r_excluded: without the rows that were left out');

# A session's temporary graph is never carried, and a dump taken while
# one exists succeeds.
$node->safe_psql('postgres', 'CREATE DATABASE tmpg');
$node->safe_psql('tmpg', 'CREATE EXTENSION plexaridb');
$node->safe_psql('tmpg', q{
    SET pdb.session_id = 'tap-dump-session';
    SELECT graph_id FROM plexaridb.pdb_create_temp_graph('dump_temp_graph');
});
is($node->safe_psql('tmpg', 'SELECT count(*) FROM plexaridb.pdb_graphs WHERE graph_id <> 1'), '1',
   'tmpg: a temporary graph exists');
$node->command_ok(['pg_dump', '-Fc', '-f', "$dir/tmpg.dump", '-d', $node->connstr('tmpg')],
                  'tmpg: the dump succeeds beside a temporary graph');

$node->stop;
done_testing();
