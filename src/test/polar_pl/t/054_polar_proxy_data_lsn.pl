# 054_polar_proxy_data_lsn.pl
#
# Coverage for the LSN target the backend ships to the proxy in every
# ReadyForQuery (polar_rfq_lsn).
#
#   1. A fresh session reports a target that covers the last committed
#      data and never runs ahead of the WAL tip.
#   2. Xid-less WAL (nontransactional logical messages) does not advance
#      the target, in autocommit or inside a transaction.
#   3. COMMIT PREPARED advances the global target, as observed from an
#      idle session that wrote nothing itself.
#   4. A session's own uncommitted write is covered by its target, and
#      committing advances the target past it.
#   5. A read-only statement that observed a concurrent commit must
#      advertise a target covering that commit, and a
#      replica routed with that target returns the fresh value.
#   6. A DELETE that returned zero rows because a younger concurrent
#      delete committed must advertise a target covering that commit,
#   7. The replica publishes a commit's target before the recovery loop
#      advances the replay frontier past the commit record: while the
#      commit is already visible, the replica's target already covers it
#      (requires a build with injection points).
#
# Background commits would break the exact non-advancement checks, so
# autovacuum is disabled on the primary.
#
# IDENTIFICATION
#	  src/test/polar_pl/t/054_polar_proxy_data_lsn.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->polar_init_primary;
# Any commit from a background process would break the exact
# non-advancement checks below, so disable autovacuum.
$primary->append_conf(
	'postgresql.conf',
	qq(max_prepared_transactions = 1
autovacuum = off));

my $replica = PostgreSQL::Test::Cluster->new('replica');
$replica->polar_init_replica($primary);
$replica->append_conf('postgresql.conf', 'max_prepared_transactions = 1');

$primary->start;
$primary->polar_create_slot($replica->name);
$replica->start;

$primary->safe_psql(
	'postgres', q(
	CREATE TABLE rfq_writes(i int);
	CREATE TABLE rfq_observed(id int, v int);
	INSERT INTO rfq_observed VALUES (1, 1);
	CREATE TABLE rfq_race(v int);
	INSERT INTO rfq_race VALUES (1);
));

# $a runs the observed statements, $b is the concurrent writer, $observer
# is an idle session used to read the global target and $ra does the same
# on the replica.  All four need the LSN in ReadyForQuery.
my ($a, $b, $observer, $ra);
{
	local $ENV{_polar_proxy_client_host} = '127.0.0.1';
	local $ENV{_polar_proxy_client_port} = '12345';
	local $ENV{_polar_proxy_send_lsn} = 'true';
	$a = $primary->background_psql('postgres');
	$b = $primary->background_psql('postgres');
	$observer = $primary->background_psql('postgres');
	$ra = $replica->background_psql('postgres');
}

$_->set_query_timer_restart foreach $a, $b, $observer, $ra;

# $ra's backend pid, for wait-event polling.
my $ra_pid = $ra->query_safe('SELECT pg_backend_pid()');

# The session's current ReadyForQuery LSN.
sub rfq_lsn
{
	my ($session) = @_;

	$session->query_safe('SELECT 1');
	return $session->query_safe('\lsn');
}

sub wal_insert_lsn
{
	return $primary->safe_psql('postgres',
		'SELECT pg_current_wal_insert_lsn()');
}

sub lsn_compare
{
	my ($lsn, $op, $bound, $name) = @_;

	is( $primary->safe_psql(
			'postgres', "SELECT '$lsn'::pg_lsn $op '$bound'::pg_lsn"),
		't', $name);
}

# Run a read on the replica under the replay wait the proxy would impose
# for $target: replay is already paused (the caller paused it before the
# commit that matters), so the read blocks on the target, then replay
# resumes and the read must return data at least as fresh as what the
# primary session observed when it captured the target.
sub check_replica_read
{
	my ($label, $target, $query, $expected_re) = @_;

	my $numeric = $primary->safe_psql('postgres',
		"SELECT ('$target'::pg_lsn - '0/0'::pg_lsn)::text");

	$ra->query_until(
		qr//, qq(
		SET polar_proxy_wait_timeout_ms = 10000;
		SET polar_consistency_mode = 'strict';
		SET polar_xact_split_wait_lsn = '$numeric';
		$query;
	));

	ok( $replica->poll_query_until(
			'postgres',
			"SELECT wait_event = 'PolarProxyLsnWait'
			   FROM pg_stat_activity WHERE pid = $ra_pid"),
		"$label: replica read waits for the target replay position");

	$replica->safe_psql('postgres', 'SELECT pg_wal_replay_resume()');

	ok( pump_until($ra->{run}, $ra->{timeout}, \$ra->{stdout}, $expected_re),
		"$label: replica read returns the data the target covers");
}

# ---------------------------------------------------------------------
# 1. Fresh session: the target covers committed data, not just nonzero.
# ---------------------------------------------------------------------
my $before = wal_insert_lsn();
$primary->safe_psql('postgres', 'INSERT INTO rfq_writes VALUES (0)');
my $fresh = rfq_lsn($observer);
lsn_compare($fresh, '>', $before,
	'fresh session target covers the last commit');
lsn_compare($fresh, '<=', wal_insert_lsn(),
	'fresh session target does not run ahead of the WAL tip');

# ---------------------------------------------------------------------
# 2. Xid-less WAL must not advance the target.
# ---------------------------------------------------------------------
my $base = rfq_lsn($a);

my $wal_before = wal_insert_lsn();
$a->query_safe(
	q(SELECT pg_logical_emit_message(false, 'rfq', 'test', false)));
lsn_compare(wal_insert_lsn(), '>', $wal_before,
	'nontransactional message emits WAL');
is(rfq_lsn($a), $base, 'xid-less autocommit does not advance the target');

$a->query_safe('BEGIN');
$a->query_safe(
	q(SELECT pg_logical_emit_message(false, 'rfq', 'test', false)));
is($a->query_safe('SELECT pg_current_xact_id_if_assigned() IS NULL'),
	't', 'nontransactional message emits WAL without assigning an xid');
is(rfq_lsn($a), $base,
	'xid-less WAL inside a transaction does not advance the target');
$a->query_safe('COMMIT');
is(rfq_lsn($a), $base,
	'committing the xid-less transaction preserves the target');

# ---------------------------------------------------------------------
# 3. A prepared transaction's commit advances the global target.
# ---------------------------------------------------------------------
$primary->safe_psql(
	'postgres', q(
	BEGIN;
	INSERT INTO rfq_writes VALUES (2);
	PREPARE TRANSACTION 'rfq_prepared';
));
my $prepare_end = wal_insert_lsn();
$primary->safe_psql('postgres', "COMMIT PREPARED 'rfq_prepared'");
lsn_compare(rfq_lsn($observer), '>', $prepare_end,
	'prepared commit advances the target of an idle session');

# ---------------------------------------------------------------------
# 4. The session's own WAL is covered, and commit advances past it.
# ---------------------------------------------------------------------
my $pre = rfq_lsn($a);
$a->query_safe('BEGIN');
$a->query_safe('INSERT INTO rfq_writes VALUES (3)');
my $inflight = rfq_lsn($a);
lsn_compare($inflight, '>', $pre,
	'uncommitted write is covered by the target');
$a->query_safe('COMMIT');
lsn_compare(rfq_lsn($a), '>', $inflight,
	'commit advances the target past the uncommitted write');

# ---------------------------------------------------------------------
# 5. A read-only statement observed a concurrent commit, so the target
#    sent after that statement must cover it.
# ---------------------------------------------------------------------
$primary->wait_for_catchup($replica);
$replica->safe_psql('postgres', 'SELECT pg_wal_replay_pause()');
ok( $replica->poll_query_until(
		'postgres', "SELECT pg_get_wal_replay_pause_state() = 'paused'"),
	'case 1: replica replay paused before the concurrent commit'
) or die 'replay did not pause';

# Keep this session's own write in flight: without it, falling back to
# the WAL tip could make a broken target look correct.
$a->query_safe('BEGIN');
$a->query_safe('INSERT INTO rfq_writes VALUES (4)');

$b->query_safe('UPDATE rfq_observed SET v = 2 WHERE id = 1');
my $peer_target = rfq_lsn($b);

is($a->query_safe('SELECT v FROM rfq_observed WHERE id = 1'),
	'2', 'case 1: read-only statement observes the concurrent commit');
my $read_target = rfq_lsn($a);
lsn_compare($read_target, '>=', $peer_target,
	'case 1: target after the read covers the concurrent commit');
$a->query_safe('COMMIT');

check_replica_read('case 1', $read_target,
	q{SELECT 'case1_value=' || v FROM rfq_observed WHERE id = 1},
	qr/case1_value=2/);

# ---------------------------------------------------------------------
# 6. A DELETE whose row was removed by a younger concurrent transaction
#    observed that transaction's commit, so the target sent after the
#    DELETE must cover it.
# ---------------------------------------------------------------------
$primary->wait_for_catchup($replica);
$replica->safe_psql('postgres', 'SELECT pg_wal_replay_pause()');
ok( $replica->poll_query_until(
		'postgres', "SELECT pg_get_wal_replay_pause_state() = 'paused'"),
	'case 2: replica replay paused before the concurrent delete'
) or die 'replay did not pause';

$b->query_safe('BEGIN');
$b->query_safe('DELETE FROM rfq_observed WHERE id = 1');

$a->query_safe('BEGIN');
$a->query_safe('INSERT INTO rfq_writes VALUES (5)');

my $a_pid = $a->query_safe('SELECT pg_backend_pid()');
my $b_pid = $b->query_safe('SELECT pg_backend_pid()');
$a->query_until(
	qr//, q{
	WITH deleted AS (
		DELETE FROM rfq_observed WHERE id = 1 RETURNING 1
	)
	SELECT 'case2_delete=' || count(*) FROM deleted;
});
ok( $primary->poll_query_until(
		'postgres', "SELECT pg_blocking_pids($a_pid) @> ARRAY[$b_pid]::int[]"
	),
	'case 2: delete waits for the concurrent transaction');

$b->query_safe('COMMIT');
my $peer_delete_target = rfq_lsn($b);

ok(pump_until($a->{run}, $a->{timeout}, \$a->{stdout}, qr/case2_delete=0/),
	'case 2: delete returns zero rows');
my $delete_target = rfq_lsn($a);
lsn_compare($delete_target, '>=', $peer_delete_target,
	'case 2: target after the delete covers the concurrent commit');
$a->query_safe('COMMIT');

check_replica_read('case 2', $delete_target,
	q{SELECT 'case2_count=' || count(*) FROM rfq_observed},
	qr/case2_count=0/);

# ---------------------------------------------------------------------
# 7. The replica publishes the target before the recovery loop advances
#    the replay frontier past the commit record: while recovery is
#    parked after making the commit visible, the replica's target must
#    already cover it.
# ---------------------------------------------------------------------
SKIP:
{
	skip 'injection points not supported by this build', 3
	  if $ENV{enable_injection_points} ne 'yes';

	$primary->safe_psql('postgres', 'CREATE EXTENSION injection_points');
	$primary->wait_for_catchup($replica);

	$replica->safe_psql('postgres',
		"SELECT injection_points_attach('polar-xact-redo-commit-visible', 'wait')"
	);

	# Recovery parks while replaying this commit record.
	$primary->safe_psql('postgres', 'UPDATE rfq_race SET v = 2');
	my $commit_target = rfq_lsn($observer);

	ok( $replica->poll_query_until('postgres', 'SELECT v = 2 FROM rfq_race'),
		'race: commit is already visible on the replica');

	my $replay_lsn =
	  $replica->safe_psql('postgres', 'SELECT pg_last_wal_replay_lsn()');
	lsn_compare($replay_lsn, '<', $commit_target,
		'race: replay frontier has not covered the commit yet');

	lsn_compare(rfq_lsn($ra), '>=', $commit_target,
		'race: replica target covers the commit before the frontier does');

	$replica->safe_psql('postgres',
		"SELECT injection_points_detach('polar-xact-redo-commit-visible')");
	$replica->safe_psql('postgres',
		"SELECT injection_points_wakeup('polar-xact-redo-commit-visible')");
	$primary->wait_for_catchup($replica, 'replay', $commit_target);
}

$a->quit;
$b->quit;
$observer->quit;
$ra->quit;

$replica->stop;
$primary->stop;
done_testing();
