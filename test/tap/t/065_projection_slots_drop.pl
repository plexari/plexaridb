# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A dropped database gives back its memory-projection slots and files.
#
# The projection slots (plexaridb.projection_slots) are one shared-memory
# pool for every database in the server.  A database that holds a
# projection and is then dropped must give its slot back when the DROP
# commits, and its projection files must go with it: otherwise databases
# that come and go fill the pool until every projection in the server is
# refused, and a file named by a dropped database's OID is adopted by any
# later database that gets the same OID.  A DROP that fails takes nothing.
#
# The pool here holds four slots and the test drops twelve databases that
# each built one, so a slot that is not given back is a refused build.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('projection_slots_drop');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.projection_slots = 4
max_prepared_transactions = 2
});
$node->start;

my $dir = $node->data_dir . '/plexaridb_projections';

# A database holding the extension and a three-node cycle.
sub make_db
{
    my ($db) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql($db, q{
        SET search_path = plexaridb, public;
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        SELECT g, 'P610N', ARRAY['P610N'] FROM generate_series(1, 3) g;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
            (11, 1, 2, 'P610E'), (12, 2, 3, 'P610E'), (13, 3, 1, 'P610E');
    });
    return $node->safe_psql('postgres',
        "SELECT oid FROM pg_database WHERE datname = '$db'");
}

# Build a projection in a database: the node count, or the ERROR line.
sub project
{
    my ($db, $name) = @_;
    my ($ret, $out, $err) = $node->psql($db,
        "SET search_path = plexaridb, public; "
          . "SELECT (pdb_mem_project('$name', '{\"node_types\": \"P610N\"}'))->>'node_count'");
    my ($line) = $err =~ /(ERROR:[^\n]*(?:\nHINT:[^\n]*)?)/;
    return $line // $out;
}

# The projection files of a database, by its OID.
sub files_of
{
    my ($oid) = @_;
    opendir(my $dh, $dir) or return 0;
    my @f = grep { /^plexaridb_projection_${oid}_/ } readdir($dh);
    closedir($dh);
    return scalar @f;
}

# === twelve databases, each built one projection and dropped ===
for my $i (1 .. 12)
{
    my $db = "p610_round_$i";
    my $oid = make_db($db);
    is(project($db, 'p610proj'), '3', "round $i: the projection is built");
    is(files_of($oid), 1, "round $i: its file is written");
    $node->safe_psql('postgres', "DROP DATABASE $db");
    is(files_of($oid), 0, "round $i: the drop removes its file");
}

# === a DROP that fails takes nothing ===
my $kept = 'p610_kept';
my $kept_oid = make_db($kept);
is(project($kept, 'p610proj'), '3', 'a projection in a database a session holds open');
my $holder = $node->background_psql($kept);
$holder->query_safe('SELECT 1');
my ($ret, $out, $err) = $node->psql('postgres', "DROP DATABASE $kept");
like($err, qr/is being accessed by other users/, 'the DROP fails while a session is connected');
$holder->quit;
is(files_of($kept_oid), 1, 'the failed DROP leaves the file');
($ret, $out, $err) = $node->psql($kept,
    "SET search_path = plexaridb, public; "
      . "SELECT (pdb_mem_project_stats('p610proj'))->>'node_count'");
is($out, '3', 'and the projection still answers');

# === a full pool refuses, and names the setting to raise ===
# Four projections in one database fill the pool; a build in another
# database cannot evict them (they are another database's) and is refused.
my $full = 'p610_full';
my $full_oid = make_db($full);
$node->safe_psql('postgres', "DROP DATABASE $kept");
is(project($full, "p610f$_"), '3', "pool slot $_ taken") for 1 .. 4;
my $other = 'p610_other';
make_db($other);
my $refusal = project($other, 'p610o');
like($refusal, qr/projection registry full: no slot to hold projection "p610o"/,
    'a build with every slot another database\'s is refused');
like($refusal, qr/HINT:.*plexaridb\.projection_slots/,
    'and the refusal names plexaridb.projection_slots');

# Dropping the database that holds them gives the slots back.
$node->safe_psql('postgres', "DROP DATABASE $full");
is(files_of($full_oid), 0, 'the full database\'s files go with it');
is(project($other, 'p610o'), '3', 'and the other database builds');

$node->safe_psql('postgres', "DROP DATABASE $other");

# Build a projection as a role, in a database: the node count, or the
# ERROR line.
sub project_as
{
    my ($db, $role, $name) = @_;
    my ($ret, $out, $err) = $node->psql($db,
        "SET search_path = plexaridb, public; SET ROLE $role; "
          . "SELECT (pdb_mem_project('$name', '{\"node_types\": \"P610N\"}'))->>'node_count'");
    my ($line) = $err =~ /(ERROR:[^\n]*)/;
    return $line // $out;
}

sub role_oid
{
    my ($role) = @_;
    return $node->safe_psql('postgres', "SELECT oid FROM pg_roles WHERE rolname = '$role'");
}

# The projection files a role created, in any database.
sub files_of_role
{
    my ($oid) = @_;
    opendir(my $dh, $dir) or return 0;
    my @f = grep { /^plexaridb_projection_\d+_${oid}_/ } readdir($dh);
    closedir($dh);
    return scalar @f;
}

# === a dropped role's projections go with it, and a role of the same name
#     made again has none ===
my $rdb = 'p610_roles';
make_db($rdb);
$node->safe_psql($rdb, q{
    SET search_path = plexaridb, public;
    CREATE ROLE p610_r;
    SELECT pdb_grant_tenant_access('p610_r');
});
is(project_as($rdb, 'p610_r', 'p610r'), '3', 'a role builds a projection');
my $r_oid = role_oid('p610_r');
is(files_of_role($r_oid), 1, 'its file is written');
$node->safe_psql($rdb, 'DROP OWNED BY p610_r; DROP ROLE p610_r');
is(files_of_role($r_oid), 0, 'the role\'s drop removes its file');
$node->safe_psql($rdb, q{
    SET search_path = plexaridb, public;
    CREATE ROLE p610_r;
    SELECT pdb_grant_tenant_access('p610_r');
});
my ($ret2, $out2, $err2) = $node->psql($rdb,
    "SET search_path = plexaridb, public; SET ROLE p610_r; SELECT pdb_mem_project_stats('p610r')");
like($err2, qr/projection 'p610r' not found/, 'a role made again under the name has no projection');

# A DROP ROLE rolled back by its subtransaction takes nothing.
is(project_as($rdb, 'p610_r', 'p610r2'), '3', 'the new role builds one');
$r_oid = role_oid('p610_r');
$node->safe_psql($rdb, q{
    BEGIN;
    SAVEPOINT s;
    DROP OWNED BY p610_r;
    DROP ROLE p610_r;
    ROLLBACK TO SAVEPOINT s;
    COMMIT;
});
is(files_of_role($r_oid), 1, 'a DROP ROLE rolled back to a savepoint leaves the file');

# A command that rewrites the role's catalog row retires its projections;
# a per-role setting, kept in another catalog, does not.
$node->safe_psql($rdb, 'ALTER ROLE p610_r SET work_mem = 8192');
($ret2, $out2, $err2) = $node->psql($rdb,
    "SET search_path = plexaridb, public; SET ROLE p610_r; SELECT (pdb_mem_project_stats('p610r2'))->>'node_count'");
is($out2, '3', 'ALTER ROLE ... SET keeps the role\'s projection');
$node->safe_psql($rdb, 'ALTER ROLE p610_r CONNECTION LIMIT 5');
($ret2, $out2, $err2) = $node->psql($rdb,
    "SET search_path = plexaridb, public; SET ROLE p610_r; SELECT pdb_mem_project_stats('p610r2')");
like($err2, qr/projection 'p610r2' not found/, 'an ALTER ROLE that rewrites the role\'s row retires it');
$node->safe_psql($rdb, 'DROP OWNED BY p610_r; DROP ROLE p610_r');
is(files_of_role($r_oid), 0, 'and the DROP committed removes it');

# === slots of a role gone without a release are freed before a refusal ===
# A DROP ROLE in a prepared transaction commits in the backend that runs
# COMMIT PREPARED, which releases nothing: the role's slots stay until a
# claim that finds the pool full frees them (or the janitor's backstop).
my @r = map { "p610_q$_" } 1 .. 4;
$node->safe_psql($rdb, "SET search_path = plexaridb, public; CREATE ROLE $_; SELECT pdb_grant_tenant_access('$_')")
  for @r;
is(project_as($rdb, $r[$_ - 1], "p610q$_"), '3', "role $_ of 4 takes a slot") for 1 .. 4;
$node->safe_psql($rdb, q{
    SET search_path = plexaridb, public;
    CREATE ROLE p610_late;
    SELECT pdb_grant_tenant_access('p610_late');
});
like(project_as($rdb, 'p610_late', 'p610late'), qr/projection registry full/,
    'the pool is full of live roles\' slots');
$node->safe_psql($rdb, qq{
    BEGIN;
    DROP OWNED BY $r[0];
    DROP ROLE $r[0];
    PREPARE TRANSACTION 'p610_drop';
});
$node->safe_psql($rdb, "COMMIT PREPARED 'p610_drop'");
is(project_as($rdb, 'p610_late', 'p610late'), '3',
    'a claim frees a dropped role\'s slot before it refuses');
$node->safe_psql($rdb, "DROP OWNED BY $_; DROP ROLE $_") for @r[1 .. 3], 'p610_late';

# === a file a crash left, and a database that gets the dropped one's OID ===
# A crash between the COMMIT of a DROP DATABASE and the removal of its files
# leaves the files: the state is made here by copying the file aside before
# the drop and back after it; the restart empties the slots as a crash
# does.  The database created next is given the dropped one's OID
# (CREATE DATABASE ... OID), as the OID counter can after it wraps.
my $gone = 'p610_gone';
my $gone_oid = make_db($gone);
is(project($gone, 'p610g'), '3', 'a projection in the database to be dropped');
opendir(my $gdh, $dir) or die "opendir: $!";
my ($gfile) = grep { /^plexaridb_projection_${gone_oid}_/ } readdir($gdh);
closedir($gdh);
my $keep = PostgreSQL::Test::Utils::slurp_file("$dir/$gfile");
$node->safe_psql('postgres', "DROP DATABASE $gone");
is(files_of($gone_oid), 0, 'the drop removes the file');

sub put_back
{
    open(my $fh, '>:raw', "$dir/$gfile") or die "open: $!";
    print $fh $keep;
    close($fh);
    chmod 0600, "$dir/$gfile";
}
put_back();
$node->restart;
is(files_of($gone_oid), 1, 'the left file is there after the restart');
$node->safe_psql('postgres', "CREATE DATABASE p610_again OID = $gone_oid");
my $again_oid = $node->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'p610_again'");
is($again_oid, $gone_oid, 'the new database got the dropped one\'s OID');
is(files_of($gone_oid), 0, 'its creation removed the dropped one\'s file');

# A file that survives even that is refused by its header: built in another
# database's lifetime.
put_back();
$node->safe_psql('p610_again', 'CREATE EXTENSION plexaridb');
my ($ret3, $out3, $err3) = $node->psql('p610_again',
    "SET search_path = plexaridb, public; SELECT pdb_mem_project_stats('p610g')");
like($err3, qr/projection 'p610g' not found/,
    'the new database does not read the dropped one\'s projection');
is($node->safe_psql('p610_again',
    "SET search_path = plexaridb, public; SELECT count(*) FROM pdb_mem_project_list() WHERE projection_name = 'p610g'"),
    '0', 'nor list it');

$node->stop;
done_testing();
