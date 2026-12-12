# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A dropped database gives back its delta slot.
#
# Every database that writes to the store binds one of
# plexaridb.delta_max_dbs shared slots.  DROP DATABASE releases the
# dropped database's slot in the same hook that deletes its store files,
# so a churn of databases -- the regress harness runs every test in a
# database of its own -- does not fill the pool.  With the janitor off,
# only the drop can free a slot: two slots, three databases written and
# dropped in turn, then a fourth database writes.  Without the release,
# the third database's write is refused ("no per-database delta slot").

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('dropped_db_slot');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.delta_max_dbs = 2");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

sub write_edge
{
    my ($db) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    my ($rc, $out, $err) = $node->psql($db, q{
        SET search_path = plexaridb, public;
        SELECT pdb_create_node(1, 'W269Slot', '{}'::jsonb);
        SELECT pdb_create_node(2, 'W269Slot', '{}'::jsonb);
        SELECT pdb_create_edge(1, 2, 'W269_SLOT');
        SELECT count(*) FROM pdb_edges WHERE edge_type = 'W269_SLOT';
    });
    return ($rc, $out, $err);
}

for my $i (1 .. 3)
{
    my ($rc, $out, $err) = write_edge("w269_db$i");
    is($rc, 0, "database $i writes an edge (two slots, $i databases in turn)")
      or diag($err);
    like($out, qr/^1$/m, "database $i reads its edge back");
    $node->safe_psql('postgres', "DROP DATABASE w269_db$i");
}

my ($rc, $out, $err) = write_edge('w269_db4');
is($rc, 0, 'a fourth database still binds a slot after three drops') or diag($err);
unlike($err, qr/no per-database delta slot|delta slot pool exhausted/,
    'no slot refusal or exhaustion warning');

# A slot handed from one database to the next carries nothing of the
# first.  Rows a database committed before a restart live in its journal
# until its slot replays it.  A slot's "journal replayed" mark that
# survived a drop would make the next database bound to that slot skip its
# replay and read none of its rows.  Here: rows in w269_keep, a restart,
# another database binds the first slot and is dropped, and w269_keep
# binds that slot next.
($rc, $out, $err) = write_edge('w269_keep');
is($rc, 0, 'w269_keep writes its rows') or diag($err);
$node->safe_psql('w269_keep', q{
    SET search_path = plexaridb, public;
    SELECT count(*) FROM pdb_cypher('CREATE (:W269Keep {k: 1}), (:W269Keep {k: 2})');
});
$node->restart;

($rc, $out, $err) = write_edge('w269_other');
is($rc, 0, 'after the restart another database binds a slot first') or diag($err);
$node->safe_psql('postgres', 'DROP DATABASE w269_other');

$out = $node->safe_psql('w269_keep', q{
    SET search_path = plexaridb, public;
    SELECT (SELECT count(*) FROM pdb_nodes) || ' ' ||
           (SELECT count(*) FROM pdb_edges WHERE edge_type = 'W269_SLOT');
});
is($out, '4 1', 'the rows w269_keep committed before the restart read back '
    . 'in the slot another database gave back (4 nodes, 1 edge)');
$out = $node->safe_psql('w269_keep', q{
    SET search_path = plexaridb, public;
    SELECT r->>'c' FROM pdb_cypher('MATCH (n:W269Keep) RETURN count(n) AS c') r;
});
is($out, '2', 'and through Cypher');

# A DROP DATABASE that fails leaves the database's store alone.
# PostgreSQL announces the drop before it checks whether the database is in
# use.  Deleting the store's files at that point -- the journal, which holds
# every row not yet built into a base -- would leave the database the
# refused DROP kept with its rows gone for good, a restart included.
($rc, $out, $err) = write_edge('w269_busy');
is($rc, 0, 'w269_busy writes its rows') or diag($err);
my $busy = $node->background_psql('w269_busy');
($rc, $out, $err) = $node->psql('postgres', 'DROP DATABASE w269_busy');
isnt($rc, 0, 'DROP DATABASE of a database in use fails');
like($err, qr/being accessed by other users/, 'because another session uses it');
$busy->quit;

my $busy_edges = q{
    SET search_path = plexaridb, public;
    SELECT count(*) FROM pdb_edges WHERE edge_type = 'W269_SLOT';
};
is($node->safe_psql('w269_busy', $busy_edges), '1',
    'the database the refused DROP left reads its edge');
$node->restart;
is($node->safe_psql('w269_busy', $busy_edges), '1',
    'and after a restart, from its journal');

$node->stop;
done_testing();
