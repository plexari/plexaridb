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
# The mapped graph's WAL-apply freshness mode ("Mode 3": a background
# worker reads source-table changes through a logical replication slot
# that uses the pdb_logical output plugin) must be REACHABLE on a normal
# install.
#
# `_PG_output_plugin_init` is compiled into plexaridb.so, but Postgres
# resolves an output-plugin NAME to a library FILE of that exact name.
# Without an installed pdb_logical library, the WAL-apply background worker
# restarts in a loop on every install that enables it:
#
#     ERROR:  could not access file "pdb_logical": No such file or directory
#
# The mode cannot then be turned on by anybody, and only a test that runs
# the plugin's entry point notices.
#
# WHY THIS TEST IS SHAPED THE WAY IT IS
#
# The assertion is deliberately NOT "does pdb_logical.so exist" — a file
# test would pass on a broken 0-byte file, an unreadable one, or a stale
# copy of some other library. It asks Postgres to actually LOAD the plugin
# and create a slot with it, which is the operation Mode 3 performs and the
# one that failed. A passing assertion and an assertion that cannot fail
# look identical in a green suite, so assert the outcome, on the path
# production takes.
#
# Without the Makefile's install-logical-plugin-alias target, the
# slot-creation assertion below fails with the exact error above.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('logical_plugin');
$node->init(allows_streaming => 'logical');
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# Recent PostgreSQL gates output plugins behind an allowlist: a library not
# named in output_plugin_libraries is refused before it is opened, even when
# the pkglibdir alias is present.  The default is 'pgoutput, test_decoding'.
#
# NOT a major-version boundary -- it was backported into every live branch at
# once (14.24, 15.19, 16.15, 17.11, 18.6).
#
# So it must be set CONDITIONALLY.  An unrecognized parameter in
# postgresql.conf is FATAL, not ignored:
#
#     LOG:  unrecognized configuration parameter "output_plugin_libraries"
#     FATAL:  configuration file ... contains errors
#
# An unconditional append_conf therefore fails this test on
# every release predating the backport -- and fails it at startup, which reads
# as "the plugin is broken" rather than "this server has no allowlist".
# The shipped compose files set the same value.
#
# Probe first: start the cluster, ask whether the GUC exists, and only then
# write it.  ALTER SYSTEM would refuse an unknown GUC and append_conf would
# make the next start fatal, so asking the running server is the one order
# that works on both sides of the backport.
$node->start;
my $has_allowlist = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_settings WHERE name = 'output_plugin_libraries'");
if ($has_allowlist eq '1')
{
    $node->append_conf('postgresql.conf',
        "output_plugin_libraries = 'pgoutput, test_decoding, pdb_logical'");
    $node->restart;
}
else
{
    note("output_plugin_libraries absent on this server ("
       . $node->safe_psql('postgres', 'SHOW server_version')
       . ") -- predates the backport, no allowlist to satisfy");
}
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');

# Guard the guard: if the cluster is not actually in logical mode, the
# slot creation below would fail for an unrelated reason and this test
# would report a false defect.
is($node->safe_psql('postgres', 'SHOW wal_level'), 'logical',
   'cluster is in logical mode, so a slot failure means the plugin');

# --- the assertion that fails without the install fix ----------------------
#
# safe_psql would die on error; the error text is what the diagnostic
# below reports, so use psql() and capture both streams.
my ($rc, $stdout, $stderr) = $node->psql('postgres',
    "SELECT pg_create_logical_replication_slot('pdb_plugin_probe', 'pdb_logical')");

my $slot_created = is($rc, 0,
    'the pdb_logical output plugin loads and creates a slot')
    or diag("plugin did not load: $stderr\n"
          . "Two causes, and the error text tells them apart:\n"
          . " * 'could not access file \"pdb_logical\"' -- the alias is\n"
          . "   missing. The install-logical-plugin-alias target in the\n"
          . "   Makefile did not run, or the install path in use does not\n"
          . "   create the alias.\n"
          . " * 'may not be used as an output plugin' -- the alias is\n"
          . "   present and NOT allowlisted. A server that has\n"
          . "   output_plugin_libraries (14.24, 15.19, 16.15, 17.11, 18.6\n"
          . "   and later) gates output plugins behind it, and it defaults\n"
          . "   to 'pgoutput, test_decoding'. This test appends pdb_logical\n"
          . "   to it above when the server has it; a server outside this\n"
          . "   suite needs the same, and the two compose files set it.\n"
          . "Mode 3 (the freshness page) is unreachable in either state.");

# The slot must exist AND name this plugin — a slot created with a different
# plugin would satisfy a bare existence check while Mode 3 stayed broken.
is($node->safe_psql('postgres',
     "SELECT plugin FROM pg_replication_slots WHERE slot_name='pdb_plugin_probe'"),
   'pdb_logical',
   'the slot is bound to pdb_logical, not to some other output plugin');

# --- the plugin must also DECODE, not merely load --------------------------
#
# A plugin that loads but emits nothing would pass both assertions above
# while Mode 3 silently delivered no changes. The decoder emits one JSON
# line per row change, so a single INSERT must produce decodable output
# mentioning that table.
SKIP: {
    skip 'no slot to decode from — the plugin did not load', 1
        unless $slot_created;

    $node->safe_psql('postgres', q{
        CREATE TABLE plugin_probe_src (id bigint PRIMARY KEY, v text);
        INSERT INTO plugin_probe_src VALUES (1, 'x');
    });

    my $decoded = $node->safe_psql('postgres',
        "SELECT count(*) FROM pg_logical_slot_peek_changes('pdb_plugin_probe', NULL, NULL) "
      . "WHERE data LIKE '%plugin_probe_src%'");

    cmp_ok($decoded, '>', 0,
       'the plugin decodes a source-table change, not just loads');

    $node->safe_psql('postgres',
        "SELECT pg_drop_replication_slot('pdb_plugin_probe')");
}
$node->stop;
done_testing();
