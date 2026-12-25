# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use File::Basename;
use File::Copy;
use File::Path qw(make_path);
use File::Spec;
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# ALTER EXTENSION plexaridb UPDATE turns a database of the previous release
# into what a fresh install makes: every object of the extension has the same
# definition, owner, privileges and comment, and the tables hold the same
# built-in rows.  A change to the extension's SQL
# that the upgrade script lacks fails here.
#
# The upgrade script under test is the one that no release has given a
# version yet (plexaridb--<previous>--unreleased.sql) or, straight after a
# release, the one that ends at plexaridb.control's version.  The previous
# release's install script is kept, compressed, in test/upgrade/.
#
# CREATE EXTENSION and ALTER EXTENSION read their scripts from PostgreSQL's
# share directory.  This test puts its scripts in a copy of that directory:
# PostgreSQL finds the directory from the place of its own binary, so a copy
# of the binaries beside it reads the copy, and the installed files stay as
# they are.
# ============================================================================

my $root = File::Spec->rel2abs(
    File::Spec->catdir(dirname(__FILE__), '..', '..', '..'));
my $versions = "$root/sql/extension/versions";

open(my $ctl, '<', "$root/plexaridb.control") or die $!;
my ($current) = map { /^default_version = '(.*)'/ ? $1 : () } <$ctl>;
close($ctl);

sub release_script
{
    my ($version) = @_;
    my $gz = "$root/test/upgrade/plexaridb--$version.sql.gz";
    my $sql;
    gunzip($gz => \$sql) or die "$gz: $GunzipError";
    return $sql;
}

my @pending = glob("$versions/plexaridb--*--unreleased.sql");
if (!@pending)
{
    @pending = glob("$versions/plexaridb--*--$current.sql");
    # The script of a release is in use and changes no more.  The first
    # change to the SQL after the release starts the next script.
    if ($current !~ /-/)
    {
        ok(slurp_file("$versions/plexaridb--$current.sql") eq release_script($current),
            "the SQL is that of release $current, which has its upgrade script")
            or die("the SQL changed since release $current: put the change in a new "
                . "sql/extension/versions/plexaridb--$current--unreleased.sql or, if v$current is not "
                . "tagged yet, in the upgrade script that ends at $current (RELEASING.md)");
    }
}
is(scalar(@pending), 1, 'one upgrade script leads to the SQL of this tree')
    or die("expected one upgrade script in $versions (RELEASING.md)");
my ($previous, $target) = basename($pending[0]) =~ /^plexaridb--(.+)--(.+)\.sql$/;
note("updating $previous to $target");

# ---------------------------------------------------------------------------
# The copy of the installation.
# ---------------------------------------------------------------------------
my $copy = PostgreSQL::Test::Utils::tempdir();
my %place;
for my $what (qw(bindir sharedir pkglibdir))
{
    my ($path) = run_command([ 'pg_config', "--$what" ]);
    $place{$what} = $path;
    make_path(dirname("$copy$path"));
}
system_or_bail('cp', '-rL', $place{bindir}, "$copy$place{bindir}");
system_or_bail('cp', '-rL', $place{sharedir}, "$copy$place{sharedir}");
symlink($place{pkglibdir}, "$copy$place{pkglibdir}") or die "symlink: $!";

my $scripts = "$copy$place{sharedir}/extension";
unlink(glob("$scripts/plexaridb--*.sql"), "$scripts/plexaridb.control");
copy("$root/plexaridb.control", $scripts) or die $!;
copy($pending[0], $scripts) or die $!;
copy("$versions/plexaridb--$current.sql", "$scripts/plexaridb--$target.sql") or die $!;
append_to_file("$scripts/plexaridb--$previous.sql", release_script($previous));

my $node = PostgreSQL::Test::Cluster->new('update', install_path => dirname("$copy$place{bindir}"));
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

# ---------------------------------------------------------------------------
# One line for each fact about each object of the extension.
# ---------------------------------------------------------------------------
my $catalog = q{
SET search_path = pg_catalog;
WITH member AS (
    SELECT d.classid, d.objid
      FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid
     WHERE d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
       AND e.extname = 'plexaridb'
), rel AS (
    SELECT c.* FROM pg_class c JOIN member m ON m.objid = c.oid AND m.classid = 'pg_class'::regclass
), fact(line) AS (
    SELECT concat_ws(' ', 'member', i.type, i.identity)
      FROM member m, pg_identify_object(m.classid, m.objid, 0) i
    UNION ALL
    SELECT concat_ws(' ', 'function', p.oid::regprocedure, p.proowner::regrole, p.proacl,
                     CASE WHEN p.prokind <> 'a' THEN pg_get_functiondef(p.oid)
                          ELSE (SELECT concat_ws(' ', a.aggtransfn, a.aggfinalfn, a.aggcombinefn,
                                                 a.aggtranstype::regtype, a.agginitval)
                                  FROM pg_aggregate a WHERE a.aggfnoid = p.oid) END)
      FROM pg_proc p JOIN member m ON m.objid = p.oid AND m.classid = 'pg_proc'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'relation', r.oid::regclass, r.relkind, r.relpersistence, r.relowner::regrole,
                     r.relacl, r.reloptions, (SELECT x.reloptions FROM pg_class x WHERE x.oid = r.reltoastrelid), r.relrowsecurity, r.relforcerowsecurity, r.relreplident,
                     (SELECT amname FROM pg_am WHERE oid = r.relam),
                     CASE WHEN r.relkind IN ('v', 'm') THEN pg_get_viewdef(r.oid) END,
                     pg_get_partkeydef(r.oid), pg_get_expr(r.relpartbound, r.oid))
      FROM rel r
    UNION ALL
    -- Since 15.20, 16.16, 17.12 and 18.7, PostgreSQL keeps a version stamp of
    -- its own, pg_attver, among a column's options.  It can differ between
    -- databases whose columns are the same.
    SELECT concat_ws(' ', 'column', r.oid::regclass,
                     row_number() OVER (PARTITION BY r.oid ORDER BY a.attnum), a.attname,
                     format_type(a.atttypid, a.atttypmod), a.attnotnull, a.attidentity, a.attgenerated,
                     a.attstorage, a.attcompression, a.attstattarget,
                     (SELECT array_agg(o ORDER BY o) FROM unnest(a.attoptions) o WHERE NOT starts_with(o, 'pg_attver=')),
                     a.attacl, a.attcollation::regcollation,
                     pg_get_expr(d.adbin, d.adrelid))
      FROM rel r JOIN pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
      LEFT JOIN pg_attrdef d ON d.adrelid = r.oid AND d.adnum = a.attnum
    UNION ALL
    SELECT concat_ws(' ', 'constraint', r.oid::regclass, k.conname, k.convalidated, pg_get_constraintdef(k.oid))
      FROM rel r JOIN pg_constraint k ON k.conrelid = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'index', pg_get_indexdef(x.indexrelid), x.indisvalid, x.indisreplident, x.indisclustered)
      FROM rel r JOIN pg_index x ON x.indrelid = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'trigger', pg_get_triggerdef(t.oid), t.tgenabled)
      FROM rel r JOIN pg_trigger t ON t.tgrelid = r.oid AND NOT t.tgisinternal
    UNION ALL
    SELECT concat_ws(' ', 'rule', pg_get_ruledef(w.oid), w.ev_enabled)
      FROM rel r JOIN pg_rewrite w ON w.ev_class = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'policy', r.oid::regclass, l.polname, l.polcmd, l.polpermissive,
                     l.polroles::regrole[], pg_get_expr(l.polqual, r.oid), pg_get_expr(l.polwithcheck, r.oid))
      FROM rel r JOIN pg_policy l ON l.polrelid = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'statistics', pg_get_statisticsobjdef(s.oid))
      FROM rel r JOIN pg_statistic_ext s ON s.stxrelid = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'sequence', r.oid::regclass, s.seqtypid::regtype, s.seqstart, s.seqincrement,
                     s.seqmin, s.seqmax, s.seqcache, s.seqcycle)
      FROM rel r JOIN pg_sequence s ON s.seqrelid = r.oid
    UNION ALL
    SELECT concat_ws(' ', 'type', t.oid::regtype, t.typtype, t.typowner::regrole, t.typacl, t.typlen, t.typbyval,
                     t.typalign, t.typstorage, t.typinput, t.typoutput, t.typreceive, t.typsend,
                     t.typbasetype::regtype, t.typnotnull, t.typdefault,
                     (SELECT array_agg(n.enumlabel ORDER BY n.enumsortorder) FROM pg_enum n WHERE n.enumtypid = t.oid),
                     (SELECT array_agg(pg_get_constraintdef(k.oid) ORDER BY k.conname)
                        FROM pg_constraint k WHERE k.contypid = t.oid))
      FROM pg_type t JOIN member m ON m.objid = t.oid AND m.classid = 'pg_type'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'operator', o.oid::regoperator, o.oprcode, o.oprcom::regoperator,
                     o.oprnegate::regoperator, o.oprrest, o.oprjoin, o.oprcanmerge, o.oprcanhash)
      FROM pg_operator o JOIN member m ON m.objid = o.oid AND m.classid = 'pg_operator'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'cast', c.castsource::regtype, c.casttarget::regtype, c.castfunc::regprocedure,
                     c.castcontext, c.castmethod)
      FROM pg_cast c JOIN member m ON m.objid = c.oid AND m.classid = 'pg_cast'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'access method', a.amname, a.amhandler, a.amtype)
      FROM pg_am a JOIN member m ON m.objid = a.oid AND m.classid = 'pg_am'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'operator class', i.identity, c.opcdefault, c.opckeytype::regtype,
                     (SELECT array_agg(concat_ws(' ', o.amopstrategy, o.amopopr::regoperator) ORDER BY o.amopstrategy, o.amopopr::regoperator::text)
                        FROM pg_amop o WHERE o.amopfamily = c.opcfamily),
                     (SELECT array_agg(concat_ws(' ', f.amprocnum, f.amproc) ORDER BY f.amprocnum, f.amproc::text)
                        FROM pg_amproc f WHERE f.amprocfamily = c.opcfamily))
      FROM pg_opclass c JOIN member m ON m.objid = c.oid AND m.classid = 'pg_opclass'::regclass,
           pg_identify_object('pg_opclass'::regclass, c.oid, 0) i
    UNION ALL
    SELECT concat_ws(' ', 'event trigger', t.evtname, t.evtevent, t.evtfoid::regprocedure, t.evtenabled, t.evttags)
      FROM pg_event_trigger t JOIN member m ON m.objid = t.oid AND m.classid = 'pg_event_trigger'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'foreign data wrapper', w.fdwname, w.fdwowner::regrole, w.fdwhandler::regproc,
                     w.fdwvalidator::regproc, w.fdwacl, w.fdwoptions)
      FROM pg_foreign_data_wrapper w JOIN member m ON m.objid = w.oid AND m.classid = 'pg_foreign_data_wrapper'::regclass
    UNION ALL
    SELECT concat_ws(' ', 'schema', n.nspname, n.nspacl)
      FROM pg_namespace n WHERE n.nspname = 'plexaridb'
    UNION ALL
    SELECT concat_ws(' ', 'comment', i.type, i.identity, c.objsubid, c.description)
      FROM pg_description c JOIN member m ON m.objid = c.objoid AND m.classid = c.classoid,
           pg_identify_object(c.classoid, c.objoid, c.objsubid) i
    UNION ALL
    -- The comments on what belongs to a table and is no member itself.
    SELECT concat_ws(' ', 'comment', i.type, i.identity, c.description)
      FROM rel r
      JOIN LATERAL (SELECT 'pg_class'::regclass, x.indexrelid FROM pg_index x WHERE x.indrelid = r.oid
                    UNION ALL
                    SELECT 'pg_constraint'::regclass, k.oid FROM pg_constraint k WHERE k.conrelid = r.oid
                    UNION ALL
                    SELECT 'pg_trigger'::regclass, t.oid FROM pg_trigger t WHERE t.tgrelid = r.oid
                    UNION ALL
                    SELECT 'pg_policy'::regclass, l.oid FROM pg_policy l WHERE l.polrelid = r.oid) o(classid, objid) ON true
      JOIN pg_description c ON c.classoid = o.classid AND c.objoid = o.objid,
           pg_identify_object(c.classoid, c.objoid, 0) i
    UNION ALL
    SELECT concat_ws(' ', 'initial privileges', i.type, i.identity, v.privtype, v.initprivs)
      FROM pg_init_privs v JOIN member m ON m.objid = v.objoid AND m.classid = v.classoid,
           pg_identify_object(v.classoid, v.objoid, v.objsubid) i
    UNION ALL
    SELECT concat_ws(' ', 'dumped', c.id::regclass, c.condition)
      FROM pg_extension e, unnest(e.extconfig, e.extcondition) c(id, condition)
     WHERE e.extname = 'plexaridb'
    UNION ALL
    SELECT concat_ws(' ', 'rows', r.oid::regclass,
                     (xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM %s', r.oid::regclass),
                                                         false, true, '')))[1])
      FROM rel r WHERE r.relkind = 'r'
    UNION ALL
    -- Every row of every table, without what each database makes for itself:
    -- the time a row was made, its graph store's identity, the snapshot that
    -- store was built with, and the id of the stream that a read of
    -- pdb_graph_dump makes.
    SELECT concat_ws(' ', 'built-in row', r.oid::regclass, x.contents)
      FROM rel r, unnest(xpath('/table/row/j/text()',
                               query_to_xml(format('SELECT to_jsonb(t) - ARRAY[''created_at'', ''db_oid'', ''store_id'', ''built_snapshot'']
                                                          #- ''{body,stream}'' AS j FROM %s t', r.oid::regclass),
                                            false, false, ''))::text[]) x(contents)
     WHERE r.relkind = 'r'
    UNION ALL
    SELECT concat_ws(' ', 'database setting', s.setrole, s.setconfig)
      FROM pg_db_role_setting s JOIN pg_database b ON b.oid = s.setdatabase
     WHERE b.datname = current_database()
)
SELECT replace(line, chr(10), chr(92) || 'n') FROM fact;
};

sub facts
{
    my ($db) = @_;
    return sort split(/\n/, $node->safe_psql($db, $catalog));
}

sub differences
{
    my ($from, $to) = @_;
    my (%from, %to);
    $from{$_}++ for @$from;
    $to{$_}++ for @$to;
    return ((map { "only in the updated database: $_" } grep { !$to{$_} } sort keys %from),
            (map { "only in the fresh install:    $_" } grep { !$from{$_} } sort keys %to));
}

$node->safe_psql('postgres', "CREATE DATABASE $_") for qw(updated fresh holding);
$node->safe_psql('updated', "CREATE EXTENSION plexaridb VERSION '$previous'");
$node->safe_psql('fresh', "CREATE EXTENSION plexaridb VERSION '$target'");

my @fresh = facts('fresh');
cmp_ok(scalar(grep { /^function / } @fresh), '>', 500, 'the comparison sees the functions');
cmp_ok(scalar(grep { /^column / } @fresh), '>', 50, 'and the columns');

$node->safe_psql('updated', "ALTER EXTENSION plexaridb UPDATE TO '$target'");
is($node->safe_psql('updated', q{SELECT extversion FROM pg_extension WHERE extname = 'plexaridb'}),
   $target, "the update from $previous records $target");
my @differ = differences([ facts('updated') ], \@fresh);
is(scalar(@differ), 0, 'an updated database has the objects of a fresh install')
    or diag(join("\n", map { substr($_, 0, 400) } @differ[0 .. ($#differ < 19 ? $#differ : 19)]),
            "\n(put the change in ", basename($pending[0]), ": RELEASING.md, Upgrading an installed extension)");

# ---------------------------------------------------------------------------
# The comparison finds what it is there to find.
# ---------------------------------------------------------------------------
$node->safe_psql('updated', q{
    CREATE OR REPLACE FUNCTION plexaridb.pdb_version() RETURNS text LANGUAGE sql AS 'SELECT NULL::text';
    ALTER TABLE plexaridb.pdb_node_embeddings ADD COLUMN stray int;
    ALTER TABLE plexaridb.pdb_nodes ALTER COLUMN node_type SET (n_distinct = 7);
    DELETE FROM plexaridb.pdb_error_codes
     WHERE code = (SELECT min(code) FROM plexaridb.pdb_error_codes WHERE is_default);
    UPDATE plexaridb.pdb_store_prop_epoch SET epoch = epoch + 1000;
    REVOKE ALL ON FUNCTION plexaridb.pdb_pgvector_schema() FROM PUBLIC;
});
my $found = join("\n", differences([ facts('updated') ], \@fresh));
like($found, qr/updated database: function plexaridb\.pdb_version\(\)/, 'a function with another body is a difference');
like($found, qr/updated database: column plexaridb\.pdb_node_embeddings \d+ stray/, 'so is a column');
like($found, qr/updated database: column plexaridb\.pdb_nodes \d+ node_type .*n_distinct=7/, "a column's option");
like($found, qr/fresh install: +built-in row plexaridb\.pdb_error_codes/, 'a built-in row');
like($found, qr/updated database: built-in row plexaridb\.pdb_store_prop_epoch /, 'one with another value');
like($found, qr/updated database: function plexaridb\.pdb_pgvector_schema\(\)/, 'and a privilege');

# ---------------------------------------------------------------------------
# A graph made with the previous release is there after the update, and the
# updated extension reads and writes it.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'ALTER DATABASE holding SET search_path = plexaridb, public');
$node->safe_psql('holding', "CREATE EXTENSION plexaridb VERSION '$previous'");
$node->safe_psql('holding', q{
    SELECT pdb_cypher('UNWIND range(1, 50) AS i CREATE (:UpdN {i: i})');
    SELECT pdb_cypher('MATCH (a:UpdN), (b:UpdN) WHERE b.i = a.i + 1 CREATE (a)-[:UPD_E]->(b)');
    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT node_id, ARRAY[1, (properties->>'i')::real] FROM pdb_nodes WHERE node_type = 'UpdN';
});
$node->safe_psql('holding', "ALTER EXTENSION plexaridb UPDATE TO '$target'");
$node->restart;
my $counts = q{
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'UpdN') || ' '
        || (SELECT count(*) FROM pdb_edges WHERE edge_type = 'UPD_E') || ' '
        || (SELECT count(*) FROM pdb_cypher('MATCH (:UpdN {i: 1})-[:UPD_E*1..5]->(b) RETURN b'))
};
is($node->safe_psql('holding', $counts), '50 49 5', 'the graph is there after the update');
is($node->safe_psql('holding', q{
        SELECT string_agg(n.properties->>'i', ',' ORDER BY s.similarity DESC)
          FROM pdb_vector_search(ARRAY[1, 50]::real[], 3) s JOIN pdb_nodes n USING (node_id)}),
   '50,49,48', 'a function the update may have replaced searches it');
$node->safe_psql('holding', q{SELECT pdb_cypher('MATCH (a:UpdN {i: 50}) CREATE (a)-[:UPD_E]->(:UpdN {i: 51})')});
is($node->safe_psql('holding', $counts), '51 50 5', 'and it takes writes');

$node->stop;
done_testing();
