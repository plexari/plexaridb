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
# The WAL apply worker turns decoded row changes into change log rows.
#
# A deleted row reaches the decoder only as its replica identity: with the
# default identity that is the primary key, and every other column reads
# null.  A key column outside the identity therefore reads null on a
# delete, and the delete could never be logged.  Registration refuses such
# a key, and the worker warns, once per table, about a change that still
# arrives without one (the identity was changed after registration).
#
# An UPDATE that leaves a column stored out of line (TOAST) unchanged
# carries no copy of that value in the WAL record.  The decoder must not
# try to read it: the change is still logged, and later changes are too.
#
# A change is matched to its node by the key's text, which the worker
# writes with the type's output function under its own settings, and the
# sync writes with a cast to text under the caller's.  Registration admits
# only key types the two spell alike; the worker here runs under settings
# that change the text of the types it refuses, and the refresh under
# others.
#
# This runs in TAP because the worker needs wal_level=logical and
# plexaridb.wal_apply_enabled at server start.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('wal_apply_drain');
$node->init(allows_streaming => 'logical');
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;
# Recent minor releases refuse an output plugin that is not named in
# output_plugin_libraries; older ones do not know the setting, and an
# unknown setting in the configuration file stops the server.  Set it only
# when the server has it (016_wal_apply_monitoring.pl says more).
my $has_allowlist = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_settings WHERE name = 'output_plugin_libraries'");
if ($has_allowlist eq '1')
{
    $node->append_conf('postgresql.conf',
        "output_plugin_libraries = 'pgoutput, test_decoding, pdb_logical'");
}
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# The tables exist before the worker starts, and the change log is read
# directly: no refresh runs.
$node->safe_psql('postgres', q{
    CREATE TABLE public.wad_person (id int PRIMARY KEY, code text NOT NULL UNIQUE,
                                    note text);
    CREATE TABLE public.wad_full (code text NOT NULL, note text);
    ALTER TABLE public.wad_full REPLICA IDENTITY FULL;
    CREATE TABLE public.wad_ident (id int, code text NOT NULL);
    CREATE UNIQUE INDEX wad_ident_code ON public.wad_ident (code);
    ALTER TABLE public.wad_ident REPLICA IDENTITY USING INDEX wad_ident_code;
    CREATE TABLE public.wad_doc (id int PRIMARY KEY, title text, body text);
    ALTER TABLE public.wad_doc ALTER COLUMN body SET STORAGE EXTERNAL;
    CREATE TABLE public.wad_pair (a int, b int, PRIMARY KEY (a, b));
    CREATE TABLE public.wad_stamp (k timestamp PRIMARY KEY);
    CREATE TABLE public.wad_num (k numeric PRIMARY KEY, v text);
    CREATE TYPE public.wad_tone AS ENUM ('low', 'high');
    CREATE TABLE public.wad_tones (k public.wad_tone PRIMARY KEY, v text);
    CREATE DOMAIN public.wad_wide AS bigint;
    CREATE TABLE public.wad_dom (k public.wad_wide PRIMARY KEY, v text);
});

# --- registration: the key must lie inside the replica identity -------------

my ($rc, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM pdb_mapped_graph_create('wad_g', 'public.wad_person', ARRAY['code'])});
isnt($rc, 0, 'a key outside the primary key (the default identity) is refused');
like($err, qr/replica identity of "public\.wad_person" does not cover key column "code"/,
     'the refusal names the table and the column');

($rc, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM pdb_mapped_graph_create('wad_g', 'public.wad_ident', ARRAY['id'])});
isnt($rc, 0, 'a key outside a REPLICA IDENTITY USING INDEX is refused');

is($node->safe_psql('postgres',
    q{SELECT nodes_synced FROM pdb_mapped_graph_create('wad_g', 'public.wad_person', ARRAY['id'])}),
   '0', 'a primary-key column is accepted');
is($node->safe_psql('postgres',
    q{SELECT nodes_synced FROM pdb_mapped_graph_create('wad_g', 'public.wad_full', ARRAY['code'])}),
   '0', 'any column is accepted under REPLICA IDENTITY FULL');
is($node->safe_psql('postgres',
    q{SELECT nodes_synced FROM pdb_mapped_graph_create('wad_g', 'public.wad_ident', ARRAY['code'])}),
   '0', 'the column of a REPLICA IDENTITY USING INDEX is accepted');
is($node->safe_psql('postgres',
    q{SELECT nodes_synced FROM pdb_mapped_graph_create('wad_g', 'public.wad_doc', ARRAY['id'])}),
   '0', 'the document table is registered');
is($node->safe_psql('postgres',
    q{SELECT nodes_synced FROM pdb_mapped_graph_create('wad_g', 'public.wad_pair', ARRAY['a', 'b'])}),
   '0', 'a two-column primary key is accepted');

($rc, $out, $err) = $node->psql('postgres',
    q{SELECT * FROM pdb_mapped_graph_create('wad_k', 'public.wad_stamp', ARRAY['k'])});
isnt($rc, 0, 'a timestamp key is refused');
like($err, qr/has type timestamp without time zone, which cannot key a mapped graph/,
     'the refusal names the type');
foreach my $t ('wad_num', 'wad_tones', 'wad_dom')
{
    is($node->safe_psql('postgres',
        "SELECT nodes_synced FROM pdb_mapped_graph_create('wad_k', 'public.$t', ARRAY['k'])"),
       '0', "$t, keyed on an admitted type, is registered");
}

# The statement triggers would log the same changes the worker logs; drop
# them so every change log row below is the worker's.
$node->safe_psql('postgres', q{
    DO $$ DECLARE t record; BEGIN
      FOR t IN SELECT tgname, tgrelid::regclass AS rel FROM pg_trigger
                WHERE tgrelid IN ('public.wad_person'::regclass, 'public.wad_full'::regclass,
                                  'public.wad_ident'::regclass, 'public.wad_doc'::regclass,
                                  'public.wad_pair'::regclass, 'public.wad_num'::regclass,
                                  'public.wad_tones'::regclass, 'public.wad_dom'::regclass)
                  AND NOT tgisinternal LOOP
        EXECUTE format('DROP TRIGGER %I ON %s', t.tgname, t.rel);
      END LOOP; END $$;
    TRUNCATE plexaridb.pdb_mapped_change_log;
});

$node->append_conf('postgresql.conf', q{
plexaridb.wal_apply_enabled = on
plexaridb.wal_apply_auto_refresh = off
plexaridb.wal_apply_auto_rebuild_csr = off
plexaridb.wal_apply_idle_interval_ms = 20
DateStyle = 'SQL, DMY'
TimeZone = 'Pacific/Chatham'
extra_float_digits = -3
});
$node->restart;
$node->poll_query_until('postgres',
    q{SELECT count(*) = 1 FROM pg_replication_slots WHERE slot_name = 'pdb_apply_postgres'})
  or die 'the worker did not create its slot';

# Wait until the worker has logged at least $n rows for $table and $op.
sub wait_logged
{
    my ($table, $op, $n) = @_;
    return $node->poll_query_until('postgres',
        "SELECT count(*) >= $n FROM plexaridb.pdb_mapped_change_log "
      . "WHERE source_table = '$table' AND op = '$op'");
}

# --- ordinary changes -------------------------------------------------------

$node->safe_psql('postgres', q{
    INSERT INTO public.wad_person VALUES (1, 'a', 'x'), (2, 'b', 'y');
    INSERT INTO public.wad_full VALUES ('k1', 'x');
    INSERT INTO public.wad_ident VALUES (7, 'c7');
});
ok(wait_logged('wad_person', 'I', 2), 'inserts are logged');
$node->safe_psql('postgres', q{
    DELETE FROM public.wad_person WHERE id = 2;
    DELETE FROM public.wad_full WHERE code = 'k1';
    DELETE FROM public.wad_ident WHERE code = 'c7';
});
ok(wait_logged('wad_person', 'D', 1), 'a delete under the primary key is logged');
ok(wait_logged('wad_full', 'D', 1), 'a delete under REPLICA IDENTITY FULL is logged');
ok(wait_logged('wad_ident', 'D', 1), 'a delete under an identity index is logged');
is($node->safe_psql('postgres', q{
    SELECT string_agg(source_table || ':' || op || ':' || source_pk, ' ' ORDER BY log_seq)
      FROM plexaridb.pdb_mapped_change_log WHERE op = 'D'}),
   'wad_person:D:2 wad_full:D:k1 wad_ident:D:c7',
   'each delete carries its key');

# --- an UPDATE leaving an out-of-line value unchanged ----------------------

# Random text does not compress, so the value is stored out of line.
$node->safe_psql('postgres', q{
    INSERT INTO public.wad_doc
    SELECT 1, 't', string_agg(md5(g::text), '') FROM generate_series(1, 400) g;
});
ok(wait_logged('wad_doc', 'I', 1), 'the document insert is logged');
is($node->safe_psql('postgres', q{
    SELECT pg_column_size(body) > 8000 AND
           (SELECT reltoastrelid <> 0 FROM pg_class WHERE oid = 'public.wad_doc'::regclass)
      FROM public.wad_doc}),
   't', 'the body is large enough to be stored out of line');
$node->safe_psql('postgres', q{UPDATE public.wad_doc SET title = 'u' WHERE id = 1});
ok(wait_logged('wad_doc', 'U', 1),
   'an update leaving the out-of-line body unchanged is logged');
$node->safe_psql('postgres', q{INSERT INTO public.wad_person VALUES (3, 'c', 'z')});
ok(wait_logged('wad_person', 'I', 3), 'the worker goes on draining after it');

# --- a change without its key: logged nowhere, warned about once -----------

# The identity changes after registration, so a delete arrives with no key.
$node->safe_psql('postgres', q{
    ALTER TABLE public.wad_full REPLICA IDENTITY NOTHING;
    ALTER TABLE public.wad_pair REPLICA IDENTITY NOTHING;
});
$node->safe_psql('postgres', q{
    INSERT INTO public.wad_full VALUES ('k2', 'x'), ('k3', 'x');
    INSERT INTO public.wad_pair VALUES (1, 2);
});
ok(wait_logged('wad_full', 'I', 2), 'inserts still carry the key');
ok(wait_logged('wad_pair', 'I', 1), 'an insert carries a two-column key');
is($node->safe_psql('postgres', q{
    SELECT source_pk = E'1\x1F2' FROM plexaridb.pdb_mapped_change_log
     WHERE source_table = 'wad_pair'}),
   't', 'the two columns are joined by the unit separator');
$node->safe_psql('postgres', q{DELETE FROM public.wad_full WHERE code = 'k2'});
$node->safe_psql('postgres', q{DELETE FROM public.wad_full WHERE code = 'k3'});
$node->safe_psql('postgres', q{DELETE FROM public.wad_pair});
$node->safe_psql('postgres', q{INSERT INTO public.wad_person VALUES (4, 'd', 'z')});
ok(wait_logged('wad_person', 'I', 4), 'the worker drained past the keyless deletes');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_change_log
     WHERE source_table = 'wad_full' AND op = 'D'}),
   '1', 'a delete without its key logs no row');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_change_log
     WHERE source_table = 'wad_pair' AND op = 'D'}),
   '0', 'a delete without a two-column key logs no separator-only key');

# --- the worker's key text is the sync's --------------------------------

$node->safe_psql('postgres', q{
    INSERT INTO public.wad_num VALUES (1.50, 'a'), ('NaN', 'b'), (1e30, 'c');
    INSERT INTO public.wad_tones VALUES ('high', 'x');
    INSERT INTO public.wad_dom VALUES (20260102030405, 'y');
});
ok(wait_logged('wad_num', 'I', 3) && wait_logged('wad_tones', 'I', 1)
     && wait_logged('wad_dom', 'I', 1), 'the admitted-type inserts are logged');
# The refresh runs under settings other than the worker's.
my $refresh = q{
    SET DateStyle = 'ISO, MDY'; SET TimeZone = 'UTC'; SET extra_float_digits = 3;
    SELECT sum(changes_processed) FROM pdb_mapped_graph_refresh_incremental('wad_k');
};
$node->safe_psql('postgres', $refresh);
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_change_log l
     WHERE l.source_table IN ('wad_num', 'wad_tones', 'wad_dom')
       AND NOT EXISTS (SELECT 1 FROM plexaridb.pdb_mapped_node_map m
                        WHERE m.source_table = l.source_table
                          AND m.source_pk = ARRAY[l.source_pk])}),
   '0', 'every key the worker logged is a key the sync wrote');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM plexaridb.pdb_mapped_node_map m JOIN pdb_graphs g USING (graph_id)
     WHERE g.graph_name = 'wad_k' AND m.deleted_at IS NULL}),
   '5', 'one node per source row');
$node->safe_psql('postgres', q{
    DELETE FROM public.wad_num; DELETE FROM public.wad_tones; DELETE FROM public.wad_dom;
});
ok(wait_logged('wad_num', 'D', 3) && wait_logged('wad_tones', 'D', 1)
     && wait_logged('wad_dom', 'D', 1), 'the deletes are logged');
$node->safe_psql('postgres', $refresh);
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g USING (graph_id)
     WHERE g.graph_name = 'wad_k'}),
   '0', 'a delete the worker logged takes its node');

# The worker does not take its search_path from the database: under a
# setting that names only an empty schema it starts, finds the extension's
# tables and goes on logging.
$node->safe_psql('postgres', q{
    CREATE SCHEMA wad_elsewhere;
    ALTER DATABASE postgres SET search_path = wad_elsewhere;
});
$node->restart;
$node->safe_psql('postgres', q{INSERT INTO public.wad_person VALUES (50, 'w', 'p')});
ok($node->poll_query_until('postgres',
       q{SELECT count(*) = 1 FROM plexaridb.pdb_mapped_change_log
          WHERE source_table = 'wad_person' AND op = 'I' AND source_pk = '50'}),
   'the worker logs under a database search_path that names none of its schemas');

my $log = slurp_file($node->logfile);
my @warned = ($log =~ /change to "public\.wad_full" carries no value for its key/g);
is(scalar @warned, 1, 'the missing key is warned about once for the table');
unlike($log, qr/unchanged-toast|missing chunk|could not read/,
       'the out-of-line value raised nothing in the worker');

$node->stop;
done_testing();
