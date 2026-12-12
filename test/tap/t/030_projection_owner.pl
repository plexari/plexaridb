# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A memory projection belongs to the role that built it, across a restart.
#
# The registry that names a projection's creator lives in shared memory and
# is empty after a restart; the file is what outlives it.  So the file is
# named by database, creator and name, mode 0600 in a 0700 directory under
# the data directory, and its header names the creator too.  After a
# restart the creator reads its projection again, and another role is told
# it does not exist, whichever of them asks first.  A name means the
# caller's own projection: a file whose header names no creator is no
# role's, a superuser's included, and a header holding bytes the reader
# does not account for is no projection at all.
#
# A projection read without a registry slot (the pool full) keeps its
# mapping while the file is the same file; a mapping replaced while a
# transaction runs -- whose statements may hold pointers into it -- stays
# mapped until that transaction ends.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('projection_owner');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    CREATE ROLE w434_a;
    CREATE ROLE w434_b;
    SELECT pdb_grant_tenant_access('w434_a');
    SELECT pdb_grant_tenant_access('w434_b');
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT g, 'W434N', ARRAY['W434N'] FROM generate_series(1, 3) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (11, 1, 2, 'W434E'), (12, 2, 3, 'W434E'), (13, 3, 1, 'W434E');
    UPDATE pdb_edges SET weight = CASE edge_id WHEN 11 THEN 2.5 WHEN 12 THEN 1.5 ELSE 7 END
     WHERE edge_type = 'W434E';
});

# as a role, in a fresh session: stdout, and the ERROR line if any
sub as_role
{
    my ($role, $sql) = @_;
    my ($ret, $out, $err) = $node->psql('postgres', "SET ROLE $role; $sql");
    my ($line) = $err =~ /(ERROR:[^\n]*)/;
    return ($out, $line // '');
}

my ($out, $err) = as_role('w434_a',
    q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'the creator builds its projection');

my $dboid = $node->safe_psql('postgres',
    q{SELECT oid FROM pg_database WHERE datname = 'postgres'});
my $aoid = $node->safe_psql('postgres', q{SELECT 'w434_a'::regrole::oid});
my $dir = $node->data_dir . '/plexaridb_projections';
my $file = "$dir/plexaridb_projection_${dboid}_${aoid}_w434p.bin";

ok(-f $file, 'the file is named by database, creator and name, under the data directory');
is(sprintf('%04o', (stat($file))[2] & 07777), '0600', 'the file is the server\'s only (0600)');
is(sprintf('%04o', (stat($dir))[2] & 07777), '0700', 'the directory is the server\'s only (0700)');

# === after a restart: the registry is empty, the file names the creator ===
$node->restart('fast');

($out, $err) = as_role('w434_b', q{SELECT pdb_mem_project_stats('w434p')});
like($err, qr/projection 'w434p' not found/,
    'another role, asking first after a restart, is told it does not exist');
($out, $err) = as_role('w434_b',
    q{SELECT count(*) FROM pdb_mem_project_list() WHERE projection_name = 'w434p'});
is($out, '0', 'another role does not list it');

($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project_stats('w434p'))->>'node_count'});
is($out, '3', 'the creator reads its projection after a restart');

($out, $err) = as_role('w434_b', q{SELECT pdb_mem_project_stats('w434p')});
like($err, qr/projection 'w434p' not found/,
    'another role, asking after the creator re-adopted it, is told it does not exist');

# === a header that names no creator: no role's ===
open(my $in, '<:raw', $file) or die "open $file: $!";
my $bytes = do { local $/; <$in> };
close($in);
my $nocreator = $bytes;
substr($nocreator, 40, 4) = pack('V', 0);    # ProjectionHeader.creator
substr($nocreator, 56, 4) = pack('V', 0);    # ProjectionHeader.creator_xmin, none for no role
my $file0 = "$dir/plexaridb_projection_${dboid}_0_w434q.bin";
open(my $o0, '>:raw', $file0) or die "open $file0: $!";
print $o0 $nocreator;
close($o0);
chmod 0600, $file0;

($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project_stats('w434q')});
like($err, qr/projection 'w434q' not found/, 'a projection with no creator is no role\'s');
($out, $err) = ($node->psql('postgres', q{SELECT pdb_mem_project_stats('w434q')}))[1, 2];
like($err, qr/projection 'w434q' not found/,
    'nor a superuser\'s: a name means the caller\'s own projection');
$out = $node->safe_psql('postgres',
    q{SELECT count(*) FROM pdb_mem_project_list() WHERE projection_name = 'w434q'});
is($out, '1', 'a superuser lists it, for maintenance');

# === a header with bytes the reader does not account for ===
my $stray = $bytes;
substr($stray, 44, 4) = pack('V', 1);        # ProjectionHeader.reserved3
my $filex = "$dir/plexaridb_projection_${dboid}_${aoid}_w434x.bin";
open(my $ox, '>:raw', $filex) or die "open $filex: $!";
print $ox $stray;
close($ox);
chmod 0600, $filex;
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project_stats('w434x')});
like($err, qr/projection 'w434x' not found/,
    'a header holding unaccounted bytes is refused, even to its creator');

# === the creator drops it; the file goes ===
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project_drop('w434p')});
is($out, 't', 'the creator drops its projection');
ok(!-e $file, 'the file is gone');

# === a planted file: only a regular file of the server's, mode 0600 ===
($out, $err) = as_role('w434_a',
    q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'the creator builds again');
my $loose = "$dir/plexaridb_projection_${dboid}_${aoid}_w434loose.bin";
open(my $ol, '>:raw', $loose) or die "open $loose: $!";
print $ol do { open(my $r, '<:raw', $file) or die; local $/; <$r> };
close($ol);
chmod 0644, $loose;
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project_stats('w434loose')});
like($err, qr/projection 'w434loose' not found/, 'a file others may read is no projection');
my $link = "$dir/plexaridb_projection_${dboid}_${aoid}_w434link.bin";
symlink($file, $link) or die "symlink: $!";
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project_stats('w434link')});
like($err, qr/projection 'w434link' not found/, 'a link is no projection');
unlink $loose, $link;

# === the pool: a role's share, a full pool, and a refused rebuild that
#     keeps the role's previous projection ===
$node->append_conf('postgresql.conf', qq{
plexaridb.projection_slots_per_role = 2
plexaridb.projection_slots = 3
plexaridb.projection_max_file_mb = 1
});
$node->restart('fast');
$node->safe_psql('postgres', q{
    CREATE ROLE w434_c;
    SELECT pdb_grant_tenant_access('w434_c');
});
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p2', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'a builds a second projection');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p3', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'and a third (its earlier one holds no slot since the restart)');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p4', '{"node_types": "W434N"}'))->>'node_count'});
like($err, qr/holds its share of the projection slots/, 'a fourth is past the role\'s share');
# refused before the work: a build past the share is told so before its scan
# (the scan would have found a file above the size cap)
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 100000 + g, 'W434BIG', ARRAY['W434BIG'] FROM generate_series(1, 60000) g;
});
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project('w434big', '{"node_types": "W434BIG"}')});
like($err, qr/holds its share of the projection slots/,
    'a build past the role\'s share is refused before its scan');
# the pool (3) now holds a's two; b takes the last and c is refused
($out, $err) = as_role('w434_b', q{SELECT (pdb_mem_project('w434q1', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'b takes the last slot');
($out, $err) = as_role('w434_c', q{SELECT (pdb_mem_project('w434r1', '{"node_types": "W434N"}'))->>'node_count'});
like($err, qr/projection registry full/, 'c finds the pool full');

# after a restart, the slots are empty and the files remain; b and c fill
# the pool, so a's rebuild of its earlier projection finds no slot
$node->restart('fast');
($out, $err) = as_role('w434_b', q{SELECT (pdb_mem_project_stats('w434q1'))->>'node_count'});
is($out, '3', 'b adopts its projection after the restart');
($out, $err) = as_role('w434_b', q{SELECT (pdb_mem_project('w434q2', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'b builds another');
($out, $err) = as_role('w434_c', q{SELECT (pdb_mem_project('w434r1', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'c takes the last slot');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count'});
like($err, qr/projection registry full/, 'a\'s rebuild finds no slot');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project_stats('w434p'))->>'node_count'});
is($out, '3', 'and a still reads its earlier projection: the refused build kept the file');

# === a slotless read: the weighted shortest path over a's projection, read
#     without a slot (the pool is full), in one transaction ===
my $maps = q{SELECT count(*) FROM regexp_split_to_table(
    pg_read_file('/proc/' || pg_backend_pid() || '/maps'), E'\n') l
  WHERE l LIKE '%_} . $aoid . q{_w434p.bin%'};
my $bg = $node->background_psql('postgres', on_error_stop => 1);
$bg->query_safe('BEGIN');
$out = $bg->query_safe(q{SET LOCAL ROLE w434_a;
    SELECT string_agg(node_id || ':' || distance, ',' ORDER BY node_id)
      FROM pdb_mem_project_dijkstra('w434p', 1)});
is($out, '1:0,2:2.5,3:4', 'the weighted shortest path reads a slotless projection');
$out = $bg->query_safe(q{SELECT sum(d) FROM generate_series(1, 5) g,
    LATERAL (SELECT max(distance) d FROM pdb_mem_project_dijkstra('w434p', 1, 2 + g % 2)) x});
is($out, '17', 'and again, five times in one statement');
$out = $bg->query_safe(q{RESET ROLE; } . $maps);
is($out, '1', 'the slotless file is mapped once: the mapping is kept across lookups');

# a's projection is rebuilt (c frees a slot) while the transaction runs
($out, $err) = as_role('w434_c', q{SELECT pdb_mem_project_drop('w434r1')});
is($out, 't', 'c frees a slot');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count'});
is($out, '3', 'a rebuilds its projection');
$out = $bg->query_safe(q{SET LOCAL ROLE w434_a;
    SELECT max(distance) FROM pdb_mem_project_dijkstra('w434p', 1, 3)});
is($out, '4', 'the open transaction reads the rebuilt projection');
$out = $bg->query_safe(q{RESET ROLE; } . $maps);
is($out, '2', 'and the replaced mapping stays mapped until the transaction ends');
$bg->query_safe('COMMIT');
$out = $bg->query_safe($maps);
is($out, '1', 'the transaction\'s end unmaps it');

# a mapping nothing handed out pointers into (a count copies) is replaced
# at once, not kept to the transaction's end
$bg->query_safe('BEGIN');
$out = $bg->query_safe(q{SET LOCAL ROLE w434_a; SELECT pdb_projection_node_count_persistent('w434p')});
is($out, '3', 'a count reads the projection');
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434N"}'))->>'node_count'});
$out = $bg->query_safe(q{SELECT pdb_projection_node_count_persistent('w434p'); RESET ROLE; } . $maps);
like($out, qr/^3\n1$/, 'after a rebuild the count\'s old mapping is gone at once');
$bg->query_safe('COMMIT');

# a transaction keeps at most 16 replaced mappings: past that, an error
# (each pins its unlinked file until the transaction ends)
$bg->quit;
$bg = $node->background_psql('postgres', on_error_stop => 0);
$bg->query_safe('BEGIN');
$bg->query_safe(q{SET LOCAL ROLE w434_a});
my ($kept_err, $reads) = ('', 0);
for my $i (1 .. 18)
{
    $bg->query(q{SELECT max(distance) FROM pdb_mem_project_dijkstra('w434p', 1, 3)});
    if ($bg->{stderr} ne '') { $kept_err = $bg->{stderr}; last; }
    $reads++;
    as_role('w434_a', q{SELECT pdb_mem_project('w434p', '{"node_types": "W434N"}')});
}
like($kept_err, qr/was replaced too often while this transaction read it/,
    'a transaction that keeps reading a projection rebuilt under it is stopped');
is($reads, 17, 'after its 17th read: 16 replaced mappings kept');
$bg->quit;
$bg = $node->background_psql('postgres', on_error_stop => 1);
$out = $bg->query_safe($maps);
is($out, '0', 'and a new session maps none of it');
$bg->quit;

# the transaction's own rebuilds: a read, then a build, in one transaction.
# Each build forgets the mapping the read holds; past the limit the build
# is refused before it publishes, never after
my $pfile = "$dir/plexaridb_projection_${dboid}_${aoid}_w434p.bin";
$bg = $node->background_psql('postgres', on_error_stop => 0);
$bg->query_safe('BEGIN');
$bg->query_safe(q{SET LOCAL ROLE w434_a});
my ($build_err, $builds, $ino_before) = ('', 0, 0);
for my $i (1 .. 18)
{
    $bg->query_safe(q{SELECT max(distance) FROM pdb_mem_project_dijkstra('w434p', 1, 3)});
    $ino_before = (stat($pfile))[1];
    $bg->query(q{SELECT pdb_mem_project('w434p', '{"node_types": "W434N"}') IS NOT NULL});
    if ($bg->{stderr} ne '') { $build_err = $bg->{stderr}; last; }
    $builds++;
}
like($build_err, qr/was replaced too often while this transaction read it/,
    'a build past the limit is refused');
is($builds, 16, 'after 16 builds, each replacing a mapping the transaction read');
is((stat($pfile))[1], $ino_before,
    'and the refused build published nothing: the file is the one before it');
is(scalar(() = glob("$dir/*_w434p.bin.tmp.*")), 0, 'nor left its temporary file');
$bg->quit;

# the bytes limit: four times plexaridb.projection_max_file_mb (1 MB here)
# of kept mappings, reached by files of about 0.9 MB before the count
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 200000 + g, 'W434MID', ARRAY['W434MID'] FROM generate_series(1, 37000) g;
});
($out, $err) = as_role('w434_a', q{SELECT (pdb_mem_project('w434p', '{"node_types": "W434MID"}'))->>'node_count'});
is($out, '37000', 'a projection of about 0.9 MB');
$bg = $node->background_psql('postgres', on_error_stop => 0);
$bg->query_safe('BEGIN');
$bg->query_safe(q{SET LOCAL ROLE w434_a});
($kept_err, $reads) = ('', 0);
for my $i (1 .. 8)
{
    $bg->query(q{SELECT (pdb_mem_project_stats('w434p'))->>'node_count'});
    if ($bg->{stderr} ne '') { $kept_err = $bg->{stderr}; last; }
    $reads++;
    as_role('w434_a', q{SELECT pdb_mem_project('w434p', '{"node_types": "W434MID"}')});
}
like($kept_err, qr/four times plexaridb\.projection_max_file_mb \(1 MB\)/,
    'the bytes limit stops the transaction, naming its setting');
is($reads, 5, 'after its fifth read: four kept mappings, a fifth would pass 4 MB');
$bg->quit;

# === the size cap: a file above plexaridb.projection_max_file_mb is refused
#     before a block is allocated ===
($out, $err) = as_role('w434_a', q{SELECT pdb_mem_project('w434big', '{"node_types": "W434BIG"}')});
like($err, qr/above plexaridb.projection_max_file_mb \(1\)/, 'a file above the cap is refused');
ok(!-e "$dir/plexaridb_projection_${dboid}_${aoid}_w434big.bin", 'and nothing is left of it');

# === a killed build's temporary file: swept by the reclaim, unless the
#     backend that writes it still runs ===
my $live = $node->background_psql('postgres', on_error_stop => 1);
my $livepid = $live->query_safe('SELECT pg_backend_pid()');
my $deadtmp = "$dir/plexaridb_projection_${dboid}_${aoid}_w434t.bin.tmp.999999";
my $livetmp = "$dir/plexaridb_projection_${dboid}_${aoid}_w434t.bin.tmp.$livepid";
for my $f ($deadtmp, $livetmp)
{
    open(my $ot, '>:raw', $f) or die "open $f: $!";
    close($ot);
}
$node->safe_psql('postgres', 'SELECT pdb_projection_reclaim_orphaned_slots()');
ok(!-e $deadtmp, 'the reclaim removes a temporary file no running backend writes');
ok(-e $livetmp, 'and keeps one a running backend may still be writing');
$live->quit;
unlink $livetmp;

# === the directory's length leaves room for every file name in it ===
my ($ret, $dout, $derr) = $node->psql('postgres',
    q{ALTER SYSTEM SET plexaridb.projection_dir = '/} . ('d' x 1100) . q{'});
like($derr, qr/projection_dir is longer than/, 'a directory too long for the file names is refused');

$node->stop;
done_testing();
