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
# SIEM endpoint registrations across pg_dump and a restore.
#
# The enterprise extension marks pdb_siem_endpoints and
# pdb_siem_delivery_log for pg_dump, so a restore brings back the
# registered destinations, each one's delivery cursor and the record of
# every batch.  It does not mark pdb_siem_confirmed, which says which
# endpoints a database forwards to, so every restored endpoint is
# unconfirmed: nothing is handed to a sender until an administrator calls
# pdb_siem_confirm_endpoint, with 'keep' to resume at the cursor or 'now'
# to start at the end of the audit log.
#
# PostgreSQL's own pg_dump and pg_restore make the round trip, in the plain
# format and in the custom format restored by four jobs, and the source
# database's answers are the reference for what arrives and for which
# audit rows ship afterwards:
#
#   * the endpoints, the delivery log and its sequence arrive as the
#     source has them;
#   * before confirmation nothing is dispatched, a pull, a replay and an
#     acknowledgement raise, and the endpoints are reported as unconfirmed;
#   * after 'keep' the restored database ships exactly the audit rows the
#     source had not shipped, the batch that was pulled and not
#     acknowledged first, and then what is written after the restore;
#   * after 'now' it ships none of them, and one dead-letter batch holds
#     their range, which a replay returns;
#   * 'keep' is refused where the audit log's rows did not come along;
#   * a url changed in the dump file leaves the endpoint unconfirmed, and
#     the url the administrator expects does not confirm it;
#   * a row the endpoint table's constraints refuse fails the restore.
#
# It needs the enterprise extension installed and is skipped where it is
# not.
# ============================================================================

my $conf = qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
};

my $node = PostgreSQL::Test::Cluster->new('siem_restore');
$node->init;
$node->append_conf('postgresql.conf', $conf);
$node->start;

my $has_enterprise = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'");
if ($has_enterprise ne '1')
{
    $node->stop;
    plan skip_all => 'plexaridb_enterprise is not installed';
}

my $dir = tempdir(CLEANUP => 1);

# What must arrive as the source has it.  The delivery fence is left out:
# it names transaction ids of the source and is cleared at confirmation.
my %read = (
    endpoints => q{SELECT string_agg(concat_ws('|', endpoint_name, sink_type, url, config, enabled,
                                               last_sent_id, cursor_digest, max_retries),
                                     ' ' ORDER BY endpoint_name)
                     FROM plexaridb.pdb_siem_endpoints},
    deliveries => q{SELECT string_agg(concat_ws('|', delivery_id, endpoint_name, audit_id_lo, audit_id_hi,
                                                event_count, status, retry_count, http_code, error_msg),
                                      ' ' ORDER BY delivery_id)
                      FROM plexaridb.pdb_siem_delivery_log},
    delivery_sequence => q{SELECT last_value FROM plexaridb.pdb_siem_delivery_log_delivery_id_seq},
);
my $unconfirmed = q{SELECT coalesce(string_agg(endpoint_name, ' ' ORDER BY endpoint_name), '')
                      FROM plexaridb.pdb_siem_unconfirmed_endpoints()};
my $dispatched = q{SELECT coalesce(string_agg(endpoint_name, ' ' ORDER BY endpoint_name), '')
                     FROM plexaridb.pdb_siem_endpoint_dispatch()};

# Pull and acknowledge until two pulls in a row return nothing (the pull
# after the last batch only takes a new fence).  Each pull is a
# transaction of its own, as the fence needs.  Returns the delivery ids
# in the order they were handed out.
sub drain
{
    my ($db, $endpoint) = @_;
    my (@ids, $empty);
    $empty = 0;
    for (1 .. 40)
    {
        my $got = $node->safe_psql($db, qq{
            SELECT b.delivery_id
              FROM plexaridb.pdb_siem_pending_batch('$endpoint', 4) b,
                   LATERAL plexaridb.pdb_siem_ack_batch(b.delivery_id, b.lease_token, 'sent', 200, NULL) a});
        if ($got eq '') { last if ++$empty >= 2; next; }
        $empty = 0;
        push @ids, $got;
    }
    return @ids;
}

# The audit ids the given batches cover, in order.
sub audit_ids_of
{
    my ($db, @deliveries) = @_;
    return '' unless @deliveries;
    my $list = join(',', @deliveries);
    return $node->safe_psql($db, qq{
        SELECT coalesce(string_agg(a.id::text, ',' ORDER BY a.id), '')
          FROM plexaridb.pdb_audit_log a
         WHERE EXISTS (SELECT 1 FROM plexaridb.pdb_siem_delivery_log d
                        WHERE d.delivery_id IN ($list)
                          AND a.id BETWEEN d.audit_id_lo AND d.audit_id_hi)});
}

# ---------------------------------------------------------------------------
# The source: twelve audit rows and three endpoints.  tap_live has shipped
# four rows and holds a batch of four pulled and not acknowledged; tap_dead
# has one batch abandoned after its only retry; tap_off is disabled.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CREATE DATABASE src');
$node->safe_psql('src', 'CREATE EXTENSION plexaridb');
$node->safe_psql('src', 'SELECT plexaridb.pdb_audit_log_create()');
$node->safe_psql('src', 'CREATE EXTENSION plexaridb_enterprise');
$node->safe_psql('src', q{
    SET search_path = plexaridb, public;
    SELECT pdb_audit_record('INSERT', 'tap_t', i::text, NULL, jsonb_build_object('n', i), 'tap')
      FROM generate_series(1, 12) i;
    SELECT pdb_siem_register_endpoint('tap_live', 'webhook', 'https://siem.example.test/live',
                                      '{"lease_seconds": 3600}'::jsonb, false);
    SELECT pdb_siem_register_endpoint('tap_dead', 'splunk_hec', 'https://siem.example.test/dead',
                                      '{"index": "audit"}'::jsonb, false);
    SELECT pdb_siem_register_endpoint('tap_off', 'webhook', 'https://siem.example.test/off',
                                      '{}'::jsonb, true);
    UPDATE pdb_siem_endpoints SET max_retries = 1 WHERE endpoint_name = 'tap_dead';
    UPDATE pdb_siem_endpoints SET enabled = false WHERE endpoint_name = 'tap_off';
});
# The first pull of each endpoint only takes its fence.
$node->safe_psql('src', q{SELECT count(*) FROM plexaridb.pdb_siem_pending_batch('tap_live', 4)});
$node->safe_psql('src', q{SELECT count(*) FROM plexaridb.pdb_siem_pending_batch('tap_dead', 4)});
is($node->safe_psql('src', q{
       SELECT plexaridb.pdb_siem_ack_batch(delivery_id, lease_token, 'sent', 200, NULL)
         FROM plexaridb.pdb_siem_pending_batch('tap_live', 4)}),
   'sent', 'the source ships a batch of tap_live');
my $pending = $node->safe_psql('src',
    q{SELECT delivery_id FROM plexaridb.pdb_siem_pending_batch('tap_live', 4)});
like($pending, qr/^\d+$/, 'and pulls a second one it does not acknowledge');
is($node->safe_psql('src', q{
       SELECT plexaridb.pdb_siem_ack_batch(delivery_id, lease_token, 'failed', 503, 'sink said: try later')
         FROM plexaridb.pdb_siem_pending_batch('tap_dead', 4)}),
   'dead_letter', 'a batch of tap_dead is abandoned');

my %before = map { $_ => $node->safe_psql('src', $read{$_}) } keys %read;
like($before{endpoints}, qr/tap_dead.*tap_live.*tap_off/, 'the source holds three endpoints');
like($before{deliveries}, qr/\|sent\|.*\|pending\|.*\|dead_letter\|/, 'and a sent, a pending and an abandoned batch');
my $cursor = $node->safe_psql('src',
    q{SELECT last_sent_id FROM plexaridb.pdb_siem_endpoints WHERE endpoint_name = 'tap_live'});
my $src_end = $node->safe_psql('src', q{SELECT max(id) FROM plexaridb.pdb_audit_log});
# The reference for what a restored tap_live owes its sink: the source's
# audit rows above its cursor.
my $unsent = $node->safe_psql('src',
    qq{SELECT string_agg(id::text, ',' ORDER BY id) FROM plexaridb.pdb_audit_log WHERE id > $cursor});
cmp_ok(scalar(split /,/, $unsent), '==', 8, 'eight audit rows of the source are not yet shipped');
is($node->safe_psql('src', $unconfirmed), '', 'every endpoint of the source is confirmed there');
is($node->safe_psql('src', $dispatched), 'tap_dead tap_live', 'and its enabled ones are dispatched');

$node->command_ok(['pg_dump', '-d', $node->connstr('src'), '-f', "$dir/dump.sql"],
                  'pg_dump of the source, plain');
$node->command_ok(['pg_dump', '-Fc', '-d', $node->connstr('src'), '-f', "$dir/dump.custom"],
                  'pg_dump of the source, custom format');
my $dump = slurp_file("$dir/dump.sql");
like($dump, qr/^COPY plexaridb\.pdb_siem_endpoints /m, 'the dump holds the endpoints');
like($dump, qr/^COPY plexaridb\.pdb_siem_delivery_log /m, 'and the delivery log');
unlike($dump, qr/pdb_siem_confirmed/, 'and no confirmation');

sub restore_plain
{
    my ($file, $dst) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $dst");
    my ($rc, $out, $err) = $node->psql($dst, undef, on_error_stop => 1,
                                       extra_params => ['-f', $file]);
    return ($rc, $err);
}

# What every restore must show before anyone confirms anything.
sub check_arrival
{
    my ($dst, $how) = @_;
    for my $what (sort keys %read)
    {
        is($node->safe_psql($dst, $read{$what}), $before{$what}, "$how: the restore keeps the $what");
    }
    is($node->safe_psql($dst, 'SELECT count(*) FROM plexaridb.pdb_siem_confirmed'), '0',
       "$how: no confirmation arrives");
    is($node->safe_psql($dst, $dispatched), '', "$how: nothing is dispatched");
    is($node->safe_psql($dst, $unconfirmed), 'tap_dead tap_live',
       "$how: the enabled endpoints are reported unconfirmed");
    is($node->safe_psql($dst, q{
           SELECT string_agg(endpoint_name || ':' || health, ' ' ORDER BY endpoint_name)
             FROM plexaridb.pdb_siem_metrics()}),
       'tap_dead:unconfirmed tap_live:unconfirmed tap_off:disabled', "$how: and the metrics say so");
    my ($rc, $out, $err) = $node->psql($dst,
        q{SELECT count(*) FROM plexaridb.pdb_siem_pending_batch('tap_live', 4)});
    isnt($rc, 0, "$how: a pull is refused");
    like($err, qr/"tap_live" is not confirmed in this database/, "$how: for want of a confirmation");
    ($rc, $out, $err) = $node->psql($dst, qq{
        SELECT count(*) FROM plexaridb.pdb_siem_replay(
            (SELECT delivery_id FROM plexaridb.pdb_siem_delivery_log WHERE status = 'dead_letter'))});
    like($err, qr/"tap_dead" is not confirmed in this database/, "$how: and so is a replay");
    # The batch left pulled in the source arrives with its lease token; it
    # does not let anyone move the cursor of the unconfirmed endpoint.
    ($rc, $out, $err) = $node->psql($dst, q{
        SELECT plexaridb.pdb_siem_ack_batch(delivery_id, lease_token, 'sent', 200, NULL)
          FROM plexaridb.pdb_siem_delivery_log
         WHERE endpoint_name = 'tap_live' AND status = 'pending'});
    like($err, qr/"tap_live" is not confirmed in this database/,
         "$how: and so is an acknowledgement under the restored lease token");
}

# ---------------------------------------------------------------------------
# Plain format, then 'keep': the restored database resumes at the cursor.
# ---------------------------------------------------------------------------
my ($rc, $err) = restore_plain("$dir/dump.sql", 'dst_keep');
is($rc, 0, 'plain: the restore runs to the end with ON_ERROR_STOP');
unlike($err, qr/ERROR/, 'plain: and reports no error');
check_arrival('dst_keep', 'plain');

($rc, my $out, $err) = $node->psql('dst_keep', q{
    SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/elsewhere', 'keep')});
like($err, qr/the url given is not the url of SIEM endpoint "tap_live"/,
     'keep: confirming under another url is refused');
unlike($err, qr/siem\.example\.test/, 'keep: without printing either url');
is($node->safe_psql('dst_keep', q{
       SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'keep')}),
   'confirmed', 'keep: confirming under the url it holds is taken');
is($node->safe_psql('dst_keep', q{
       SELECT last_sent_id || ':' || (fence_xid IS NULL)
         FROM plexaridb.pdb_siem_endpoints WHERE endpoint_name = 'tap_live'}),
   "$cursor:true", 'keep: the cursor is the source\'s and the fence is cleared');
is($node->safe_psql('dst_keep', $dispatched), 'tap_live', 'keep: the endpoint is dispatched');
is($node->safe_psql('dst_keep', $unconfirmed), 'tap_dead', 'keep: the other stays unconfirmed');

my @shipped = drain('dst_keep', 'tap_live');
is($shipped[0], $pending, 'keep: the batch pulled and not acknowledged in the source goes out first');
my $confirm_id = $node->safe_psql('dst_keep', q{
    SELECT id FROM plexaridb.pdb_audit_log
     WHERE operation = 'SIEM_ENDPOINT_CONFIRM' AND row_id = 'tap_live'});
cmp_ok($confirm_id, '>', $src_end, 'keep: the confirmation is an audit event of its own');
is(audit_ids_of('dst_keep', @shipped), "$unsent,$confirm_id",
   'keep: exactly the rows the source had not shipped go out, each once, then the confirmation');
is($node->safe_psql('dst_keep', q{
       SELECT new_data ->> 'cursor' || ':' || (new_data ->> 'audit_id_lo') || ':' || (new_data ->> 'audit_id_hi')
         FROM plexaridb.pdb_audit_log WHERE operation = 'SIEM_ENDPOINT_CONFIRM'}),
   'keep:' . ($cursor + 1) . ":$src_end", 'keep: the event names the choice and the range');
my $after = $node->safe_psql('dst_keep', q{
    SELECT plexaridb.pdb_audit_record('INSERT', 'tap_after', '1', NULL, '{}', 'tap')});
cmp_ok($after, '>', $confirm_id, 'keep: a row written after the restore takes an id above the restored ones');
is(audit_ids_of('dst_keep', drain('dst_keep', 'tap_live')), $after, 'keep: and ships');
is($node->safe_psql('dst_keep', q{
       SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'now')}),
   'already confirmed', 'keep: confirming again changes nothing');

# ---------------------------------------------------------------------------
# Custom format restored by four jobs, then 'now': the restored database
# ships none of the source's rows and records the range it left.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CREATE DATABASE dst_now');
$node->command_ok(['pg_restore', '-j', '4', '--exit-on-error', '-d', $node->connstr('dst_now'),
                   "$dir/dump.custom"], 'parallel: pg_restore -j 4 runs to the end');
check_arrival('dst_now', 'parallel');
is($node->safe_psql('dst_now', q{
       SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'now')}),
   'confirmed', 'now: confirming is taken');
is($node->safe_psql('dst_now', q{
       SELECT last_sent_id FROM plexaridb.pdb_siem_endpoints WHERE endpoint_name = 'tap_live'}),
   $src_end, 'now: the cursor is at the end of the restored log');
is($node->safe_psql('dst_now', q{
       SELECT count(*) FROM plexaridb.pdb_siem_delivery_log
        WHERE endpoint_name = 'tap_live' AND status IN ('pending', 'failed')}),
   '0', 'now: the batch left pulled in the source is closed');
my $gap = $node->safe_psql('dst_now', q{
    SELECT delivery_id || '|' || audit_id_lo || '|' || audit_id_hi || '|' || event_count
      FROM plexaridb.pdb_siem_delivery_log
     WHERE endpoint_name = 'tap_live' AND status = 'dead_letter'
     ORDER BY delivery_id DESC LIMIT 1});
my ($gap_id, $gap_lo, $gap_hi, $gap_count) = split /\|/, $gap;
is("$gap_lo|$gap_hi|$gap_count", ($cursor + 1) . "|$src_end|8",
   'now: one abandoned batch spans the rows the source had not shipped');
@shipped = drain('dst_now', 'tap_live');
my $now_ids = audit_ids_of('dst_now', @shipped);
my $now_confirm = $node->safe_psql('dst_now', q{
    SELECT id FROM plexaridb.pdb_audit_log
     WHERE operation = 'SIEM_ENDPOINT_CONFIRM' AND row_id = 'tap_live'});
is($now_ids, $now_confirm, 'now: nothing of the source\'s goes out, only the confirmation');
is($node->safe_psql('dst_now',
       qq{SELECT event_count FROM plexaridb.pdb_siem_replay($gap_id)}),
   '8', 'now: a replay of the abandoned batch returns the eight rows');
# tap_dead resumes too: its abandoned batch came along and can be replayed.
is($node->safe_psql('dst_now', q{
       SELECT plexaridb.pdb_siem_confirm_endpoint('tap_dead', 'https://siem.example.test/dead', 'keep')}),
   'confirmed', 'the endpoint with an abandoned batch is confirmed');
is($node->safe_psql('dst_now', q{
       SELECT event_count FROM plexaridb.pdb_siem_replay(
           (SELECT min(delivery_id) FROM plexaridb.pdb_siem_delivery_log
             WHERE endpoint_name = 'tap_dead' AND status = 'dead_letter'))}),
   '4', 'and the batch abandoned in the source is replayed from the restored record');

# ---------------------------------------------------------------------------
# The audit log's rows left out of the dump: the cursor counts in a log
# this database does not have.
# ---------------------------------------------------------------------------
$node->command_ok(['pg_dump', '--exclude-table-data=plexaridb.pdb_audit_log*',
                   '-d', $node->connstr('src'), '-f', "$dir/nolog.sql"],
                  'pg_dump without the audit log\'s rows');
($rc, $err) = restore_plain("$dir/nolog.sql", 'dst_nolog');
is($rc, 0, 'no log: the restore runs to the end');
is($node->safe_psql('dst_nolog', 'SELECT count(*) FROM plexaridb.pdb_audit_log'), '0',
   'no log: the audit log is empty');
($rc, $out, $err) = $node->psql('dst_nolog', q{
    SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'keep')});
isnt($rc, 0, 'no log: keep is refused');
like($err, qr/not the log its cursor counted in/, 'no log: because the row at the cursor is not here');
like($err, qr/'now'/, 'no log: and the refusal names the other choice');
is($node->safe_psql('dst_nolog', $dispatched), '', 'no log: the refused endpoint stays undispatched');
is($node->safe_psql('dst_nolog', q{
       SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'now')}),
   'confirmed', 'no log: now is taken');
@shipped = drain('dst_nolog', 'tap_live');
my $low = $node->safe_psql('dst_nolog', q{
    SELECT plexaridb.pdb_audit_record('INSERT', 'tap_after', '1', NULL, '{}', 'tap')});
cmp_ok($low, '<=', $cursor, 'no log: a new row takes an id the old cursor had passed');
is(audit_ids_of('dst_nolog', drain('dst_nolog', 'tap_live')), $low, 'no log: and ships all the same');

# ---------------------------------------------------------------------------
# A dump file changed by hand.  A url pointed elsewhere arrives, and is
# served to no one: the url the administrator expects does not confirm it.
# ---------------------------------------------------------------------------
(my $moved = $dump) =~ s{https://siem\.example\.test/live}{https://elsewhere.example.test/live};
isnt($moved, $dump, 'the dump\'s url is rewritten');
append_to_file("$dir/moved.sql", $moved);
($rc, $err) = restore_plain("$dir/moved.sql", 'dst_moved');
is($rc, 0, 'moved url: the restore runs to the end');
is($node->safe_psql('dst_moved', $dispatched), '', 'moved url: nothing is dispatched');
($rc, $out, $err) = $node->psql('dst_moved', q{
    SELECT plexaridb.pdb_siem_confirm_endpoint('tap_live', 'https://siem.example.test/live', 'keep')});
like($err, qr/the url given is not the url of SIEM endpoint "tap_live"/,
     'moved url: the expected url does not confirm the endpoint');
is($node->safe_psql('dst_moved', $unconfirmed), 'tap_dead tap_live', 'moved url: and it stays unconfirmed');

# A url carrying user information, which register refuses, is refused by
# the table's constraint on the way in: the restore stops and no endpoint
# exists.
(my $bad = $dump) =~ s{https://siem\.example\.test/live}{https://user:pw\@siem.example.test/live};
append_to_file("$dir/bad.sql", $bad);
($rc, $err) = restore_plain("$dir/bad.sql", 'dst_bad');
isnt($rc, 0, 'refused url: the restore fails');
like($err, qr/pdb_siem_endpoints_url_check/, 'refused url: on the url constraint');
is($node->safe_psql('dst_bad', q{
       SELECT count(*) FROM pg_class c
        WHERE c.relname = 'pdb_siem_endpoints' AND c.relnamespace = 'plexaridb'::regnamespace}) eq '1'
   ? $node->safe_psql('dst_bad', 'SELECT count(*) FROM plexaridb.pdb_siem_endpoints') : '0',
   '0', 'refused url: and no endpoint arrives');

$node->stop;
done_testing();
