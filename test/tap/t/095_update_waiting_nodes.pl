# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The update that removes pdb_nodes_staging, in a database that still uses it.
#
# In 0.3.2 and earlier a bulk load could write its nodes to that table, and
# the next build moved them into the graph.  Here the server runs this tree's
# library over a database of 0.3.2, as it does between the installation of the
# new files and ALTER EXTENSION plexaridb UPDATE.  While nodes wait in the
# table, a build, a dump, a restore, a TRUNCATE and the update are refused, and nothing is lost: not
# after a minor fold, which moves changes out of the delta, and not after a
# crash.  The statements that the documentation gives then move the nodes, the
# update runs, and a build has the nodes, their relationships and the
# relationships' properties, on the primary and on a standby made before.

use strict;
use warnings;
use File::Basename;
use File::Copy;
use File::Spec;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;
use UpdateInstall;

my $root = File::Spec->rel2abs(File::Spec->catdir(dirname(__FILE__), '..', '..', '..'));
my $from = '0.3.2';
my ($script) = glob("$root/sql/extension/versions/plexaridb--$from--*.sql");
my ($to) = basename($script) =~ /--([^-].*)\.sql$/;
$to =~ s/^\Q$from\E--//;

# The statements of the page on updating, as a reader would copy them.
my $page = slurp_file("$root/docs/src/content/docs/operations/updating.md");
my ($section) = $page =~ /^## Nodes left in `pdb_nodes_staging`\n(.*?)^## /ms;
my ($count, $twice, $replace, $move, $derived) = $section =~ /^```sql\n(.*?)^```/msg;
like($move, qr/INSERT INTO plexaridb\.pdb_nodes/, 'the page on updating has the statements');
like($derived, qr/pdb_count_store_rebuild/, 'and the repair after them');

my ($install_path, $scripts) = copied_installation();
copy($script, "$scripts/plexaridb--$from--$to.sql") or die $!;
unlink("$scripts/plexaridb--$from.sql");
append_to_file("$scripts/plexaridb--$from.sql", release_script($root, $from));

my $primary = PostgreSQL::Test::Cluster->new('primary', install_path => $install_path);
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf',
	"shared_preload_libraries = 'plexaridb'\nplexaridb.csr_janitor_enabled = off\nplexaridb.segmented_store = on\n");
$primary->start;

my $build = 'SELECT plexaridb.pdb_graph_store_build()';
my $update = "ALTER EXTENSION plexaridb UPDATE TO '$to'";

sub db
{
	my ($name) = @_;
	$primary->safe_psql('postgres', "CREATE DATABASE $name");
	$primary->safe_psql($name, "CREATE EXTENSION plexaridb VERSION '$from'");
	$primary->safe_psql('postgres',
		"ALTER DATABASE $name SET search_path = plexaridb, public, pg_catalog");
	$primary->safe_psql($name, q{
		SELECT pdb_create_node(1, 'P', '{"v": "graph"}'), pdb_create_node(50, 'Old', '{"v": "graph"}');
		INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
		VALUES (900, 1, 50, 'K', '{"k": 900}')});
	$primary->safe_psql($name, $build);
}

# Every node and relationship with its properties, and what Cypher finds.
sub graph
{
	my ($node, $name) = @_;
	return $node->safe_psql($name, q{
		SELECT (SELECT string_agg(node_id || node_type || (properties ->> 'v'), ' ' ORDER BY node_id) FROM pdb_nodes),
		       (SELECT string_agg(edge_id || ':' || coalesce(properties ->> 'k', '-'), ' ' ORDER BY edge_id) FROM pdb_edges),
		       (SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:K]->(b) RETURN id(a) AS a'))});
}

sub refused
{
	my ($name, $sql, $pattern, $test) = @_;
	my ($rc, $out, $err) = $primary->psql($name, $sql);
	isnt($rc, 0, "$test: refused");
	like($err, $pattern, "$test: and says why");
}

# 1. With an empty table the update asks for nothing.
db('empty');
$primary->safe_psql('empty', $update);
is($primary->safe_psql('empty', "SELECT to_regclass('plexaridb.pdb_nodes_staging') IS NULL"), 't',
	'empty: the table is gone');
is($primary->safe_psql('empty', $build), 't', 'empty: a build runs');
is(graph($primary, 'empty'), '1Pgraph 50Oldgraph|900:900|1', 'empty: the graph is as it was');
# A table of that name that somebody makes later is not the extension's.
$primary->safe_psql('empty', q{CREATE TABLE plexaridb.pdb_nodes_staging (x int);
	INSERT INTO plexaridb.pdb_nodes_staging VALUES (1)});
is($primary->safe_psql('empty', $build), 't', "empty: a user's table of that name stops no build");

# A load that commits its nodes while the update waits for the table's lock.
# In a REPEATABLE READ transaction the update's own snapshot is older than
# that commit, and a count under it finds nothing.
for my $level ('read committed', 'repeatable read', 'serializable')
{
	my $name = 'late_' . ($level =~ s/ /_/r);
	db($name);
	my $loader = $primary->background_psql($name);
	$loader->query_safe('BEGIN');
	$loader->query_safe("INSERT INTO pdb_nodes_staging (node_id, node_type) VALUES (60, 'P')");
	my $updater = $primary->background_psql($name, on_error_stop => 0);
	$updater->query_safe("SET default_transaction_isolation = '$level'");
	$updater->query_until(qr/started/, "\\echo started\n$update;\n");
	$primary->poll_query_until($name, q{SELECT count(*) = 1 FROM pg_locks
		WHERE NOT granted AND relation = 'plexaridb.pdb_nodes_staging'::regclass})
	  or die 'the update does not wait for the loader';
	$loader->query_safe('COMMIT');
	$loader->quit;
	$updater->quit;
	is($primary->safe_psql($name, q{SELECT to_regclass('plexaridb.pdb_nodes_staging') IS NOT NULL}), 't',
		"$level: an update that waited for a load is refused");
	is($primary->safe_psql($name, q{SELECT string_agg(node_id::text, ' ') FROM pdb_nodes_staging}), '60',
		"$level: and the load's node still waits") if $primary->safe_psql($name,
		q{SELECT to_regclass('plexaridb.pdb_nodes_staging') IS NOT NULL}) eq 't';
}
# Such a transaction updates a database that never used the table, and one
# that did is told how to run the update.
db('strict');
my $strict = "SET default_transaction_isolation = 'repeatable read'; $update";
$primary->safe_psql('strict', q{INSERT INTO pdb_nodes_staging (node_id, node_type) VALUES (60, 'P');
	DELETE FROM pdb_nodes_staging});
refused('strict', $strict, qr/cannot be updated in a repeatable read transaction.*read committed/s, 'strict: used');
$primary->safe_psql('strict', 'TRUNCATE pdb_nodes_staging');
$primary->safe_psql('strict', $strict);
is($primary->safe_psql('strict', "SELECT extversion FROM pg_extension WHERE extname = 'plexaridb'"), $to,
	'strict: an unused table does not stop the update');

# 2. Nodes wait: 50 is in the graph too.  Their relationships were written
#    past the foreign keys, as a bulk load does.
db('waiting');
$primary->backup('base');
my $standby = PostgreSQL::Test::Cluster->new('standby', install_path => $install_path);
$standby->init_from_backup($primary, 'base', has_streaming => 1);
$standby->start;
$primary->safe_psql('waiting', q{
	INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties)
	SELECT g, 'P', ARRAY['P'], '{"v": "waited"}' FROM generate_series(50, 53) g;
	SET session_replication_role = replica;
	INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
	SELECT 900 + g, 49 + g, 50 + g, pdb_edge_type_id('K') FROM generate_series(1, 3) g;
	INSERT INTO pdb_edge_payload (edge_id, properties)
	SELECT 900 + g, jsonb_build_object('k', 900 + g) FROM generate_series(1, 3) g});
is($primary->safe_psql('waiting', $count), '4', 'waiting: the page counts the nodes');

my $waits = qr/while nodes wait in pdb_nodes_staging.*ALTER EXTENSION plexaridb UPDATE/s;
my $before = graph($primary, 'waiting');
refused('waiting', $build, $waits, 'build');
refused('waiting', "SET default_transaction_read_only = on; $build", $waits, 'read-only build');
refused('waiting', 'SELECT count(*) FROM plexaridb.pdb_graph_dump', $waits, 'dump');
$primary->wait_for_catchup($standby);
my ($rc, $out, $err) = $standby->psql('waiting', $build);
like($err, $waits, "standby's build: refused too");
refused('waiting', 'TRUNCATE plexaridb.pdb_nodes CASCADE', $waits, 'TRUNCATE');
refused('waiting', $update, qr/cannot be updated while 4 node\(s\) wait/, 'update');
is($primary->safe_psql('waiting', "SELECT extversion FROM pg_extension WHERE extname = 'plexaridb'"),
	$from, 'update: the version is the old one');
is($primary->safe_psql('waiting', $count), '4', 'update: the nodes still wait');
is(graph($primary, 'waiting'), $before, 'the graph is as it was');

$primary->safe_psql('waiting', 'SELECT pdb_graph_store_minor_fold()');
refused('waiting', $build, $waits, 'build after a minor fold');
$primary->stop('immediate');
start_after_crash($primary);
refused('waiting', $build, $waits, 'build after a crash');

# 3. The documented statements, the update, and a build.
is($primary->safe_psql('waiting', $twice), '', 'no id waits twice');
$primary->safe_psql('waiting', q{INSERT INTO pdb_nodes_staging (node_id, node_type) VALUES (53, 'P')});
is($primary->safe_psql('waiting', $twice), '53|2', 'the page finds an id that waits twice');
$primary->safe_psql('waiting', q{DELETE FROM pdb_nodes_staging WHERE node_id = 53 AND properties = '{}'});
# A build waits for a transaction that is moving them, and does not run
# without the nodes it moves.
my $mover = $primary->background_psql('waiting');
$mover->query_safe('BEGIN');
$mover->query_safe('DELETE FROM pdb_nodes_staging WHERE node_id = 53');
refused('waiting', "SET lock_timeout = '300ms'; $build", qr/lock timeout/, 'build beside a move');
$mover->query_safe('ROLLBACK');
$mover->quit;
$primary->safe_psql('waiting', $replace);
is($primary->safe_psql('waiting', $count), '3', 'the first statements leave the nodes the graph lacks');
$primary->safe_psql('waiting', $move);
is($primary->safe_psql('waiting', $count), '0', 'the second leaves none');
$primary->safe_psql('waiting', $derived);
$primary->safe_psql('waiting', $update);
$primary->safe_psql('waiting', $build);
my $all = '1Pgraph 50Pwaited 51Pwaited 52Pwaited 53Pwaited|900:900 901:901 902:902 903:903|4';
is(graph($primary, 'waiting'), $all, 'primary: every node and relationship is there');
is($primary->safe_psql('waiting', "SELECT string_agg(label || count, ' ' ORDER BY label) FROM pdb_label_counts"),
	'P5', 'primary: and the label counts are right');
$primary->wait_for_catchup($standby);
is(graph($standby, 'waiting'), $all, 'standby: the same, though it is older than the load');
is($standby->safe_psql('waiting', $build), 't', 'standby: a build runs');
is(graph($standby, 'waiting'), $all, 'standby: and loses nothing');
like($primary->safe_psql('waiting', 'SELECT count(*) FROM plexaridb.pdb_graph_dump'), qr/^[1-9]/, 'a dump runs');

# 4. The nodes are moved while an older transaction is open.  A build then
#    holds them back, as that transaction does not see them, and it has to hold
#    their relationships back with them, written long before.  A minor fold
#    ran in one of the databases, so those are in a segment there.
for my $folded (0, 1)
{
	my $name = "older$folded";
	db($name);
	$primary->safe_psql($name, q{
		INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties)
		SELECT g, 'P', ARRAY['P'], '{"v": "waited"}' FROM generate_series(51, 53) g;
		SET session_replication_role = replica;
		INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
		SELECT 900 + g, 49 + g, 50 + g, pdb_edge_type_id('K') FROM generate_series(1, 3) g;
		INSERT INTO pdb_edge_payload (edge_id, properties)
		SELECT 900 + g, jsonb_build_object('k', 900 + g) FROM generate_series(1, 3) g});
	$primary->safe_psql($name, 'SELECT pdb_graph_store_minor_fold()') if $folded;
	my $old = $primary->background_psql($name);
	$old->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
	is($old->query_safe('SELECT count(*) FROM pdb_nodes'), '2', "$name: a transaction from before the move");
	$primary->safe_psql($name, $move);
	$primary->safe_psql($name, $build);
	my $whole = '1Pgraph 50Oldgraph 51Pwaited 52Pwaited 53Pwaited|900:900 901:901 902:902 903:903|4';
	is(graph($primary, $name), $whole, "$name: a build beside it loses nothing");
	$old->query_safe('COMMIT');
	$old->quit;
	$primary->safe_psql($name, $build);
	is(graph($primary, $name), $whole, "$name: nor does the one after it");
	$primary->safe_psql($name, $update);
}

# The same for a node that is in the store's base, was deleted and comes back
# under its id: its new relationships are older than its new row.  The store
# writes a relationship beside both of its nodes, and one that is left beside
# the other node alone still shows from there, so the entries are counted.
db('again');
$primary->safe_psql('again', q{
	INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties)
	VALUES (50, 'P', ARRAY['P'], '{"v": "again"}');
	DELETE FROM pdb_edges WHERE edge_id = 900;
	DELETE FROM pdb_nodes WHERE node_id = 50;
	SET session_replication_role = replica;
	INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
	VALUES (901, 1, 50, pdb_edge_type_id('K')), (902, 50, 1, pdb_edge_type_id('K'));
	INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (901, '{"k": 901}'), (902, '{"k": 902}')});
{
	my $old = $primary->background_psql('again');
	$old->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
	$old->query_safe('SELECT count(*) FROM pdb_nodes');
	$primary->safe_psql('again', $move);
	$primary->safe_psql('again', $build);
	is(graph($primary, 'again'), '1Pgraph 50Pagain|901:901 902:902|2', 'again: a build beside an older transaction loses nothing');
	$old->query_safe('COMMIT');
	$old->quit;
	$primary->safe_psql('again', $build);
	is(graph($primary, 'again'), '1Pgraph 50Pagain|901:901 902:902|2', 'again: nor does the one after it');
	like($primary->safe_psql('again', 'SELECT pdb_graph_store_info()'), qr/neighbor_entries=4,/,
		'again: both relationships are beside both of their nodes');
}

# A restore into a database without a graph, where nodes wait: they could be
# moved over restored nodes afterwards.
$primary->safe_psql('postgres', 'CREATE DATABASE target');
$primary->safe_psql('target', "CREATE EXTENSION plexaridb VERSION '$from'");
$primary->safe_psql('target', q{INSERT INTO plexaridb.pdb_nodes_staging (node_id, node_type) VALUES (1, 'P')});
my $dump = $primary->basedir . '/graph.dump';
$primary->safe_psql('empty', "\\copy plexaridb.pdb_graph_dump TO '$dump'");
my $restore = "\\copy plexaridb.pdb_graph_dump FROM '$dump'";
refused('target', $restore, $waits, 'restore');
$primary->safe_psql('target', 'DELETE FROM plexaridb.pdb_nodes_staging');
$primary->safe_psql('target', $restore);
is($primary->safe_psql('target', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '2',
	'restore: it runs once no node waits');

# 5. What an interrupted build leaves: the node is in the graph and waits, and
#    its label was not counted.  Beside it, nodes that wait for a named graph,
#    one of them in the graph already.  A build kept a waiting node in the
#    default graph too unless its row said otherwise, so their relationships,
#    loaded past the triggers, show there.  The named graph requires a property
#    of them.  Node 7 does not wait, and was taken out of the default graph.
db('derived');
$primary->safe_psql('derived', q{
	SELECT pdb_create_node(7, 'P', '{"v": "graph"}'), pdb_remove_node_from_graph(7, 'default');
	INSERT INTO pdb_graphs (graph_name) VALUES ('named');
	SELECT * FROM pdb_cypher('USE named CREATE CONSTRAINT FOR (n:Old) REQUIRE n.v IS NOT NULL') r;
	INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties, graph_id, created_at, updated_at)
	SELECT node_id, node_type, node_labels, properties, 1, created_at, updated_at FROM pdb_nodes WHERE node_id = 1;
	INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties, graph_id)
	SELECT id, 'Old', ARRAY['Old'], '{"v": "waited"}', graph_id FROM pdb_graphs, unnest(ARRAY[50, 51]) id WHERE graph_name = 'named';
	INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties, graph_id, in_default)
	SELECT 52, 'Old', ARRAY['Old'], '{"v": "waited"}', graph_id, false FROM pdb_graphs WHERE graph_name = 'named';
	SET session_replication_role = replica;
	INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
	VALUES (901, 50, 51, pdb_edge_type_id('K')), (902, 51, 1, pdb_edge_type_id('K'));
	RESET session_replication_role;
	DELETE FROM pdb_label_count_base WHERE label = 'P';
	DELETE FROM pdb_label_count_deltas WHERE label = 'P'});
# A row of a graph that was dropped stops the statements, as the page says.
$primary->safe_psql('derived', q{INSERT INTO pdb_nodes_staging (node_id, node_type, graph_id) VALUES (53, 'Old', 99)});
refused('derived', $replace, qr/99/, 'derived: a row of a dropped graph');
$primary->safe_psql('derived', 'DELETE FROM pdb_nodes_staging WHERE graph_id = 99');
$primary->safe_psql('derived', $_) for ($replace, $move, $derived);
is($primary->safe_psql('derived', $count), '0', 'derived: none waits');
is($primary->safe_psql('derived', "SELECT string_agg(label || count, ' ' ORDER BY label) FROM pdb_label_counts"),
	'Old3 P2', 'derived: the labels are counted again');
is($primary->safe_psql('derived', q{SELECT string_agg(n.node_id || ':' || n.in_default || ':' || (m.node_id IS NOT NULL), ' ' ORDER BY n.node_id)
	FROM pdb_nodes n LEFT JOIN pdb_node_graphs m ON m.node_id = n.node_id AND m.graph_id = n.graph_id}),
	'1:true:false 7:false:false 50:true:true 51:true:true 52:false:true',
	'derived: the nodes are members of their named graph, and of the default one as a build had it');
is($primary->safe_psql('derived', q{SELECT string_agg(e.edge_id || ':' || e.in_default || ':' || (f.in_default AND t.in_default)
	|| ':' || (s.edge_id IS NOT NULL), ' ' ORDER BY e.edge_id)
	FROM pdb_edges e JOIN pdb_nodes f ON f.node_id = e.from_node JOIN pdb_nodes t ON t.node_id = e.to_node
	LEFT JOIN pdb_edge_scope s ON s.edge_id = e.edge_id}),
	'900:true:true:false 901:true:true:true 902:true:true:false',
	'derived: a relationship is in the graphs that both of its nodes are in');

$standby->stop;
$primary->stop;
done_testing();
