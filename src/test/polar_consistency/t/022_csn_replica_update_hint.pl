# A primary can hint an update as committed on a shared heap page before
# the replica replays the commit. Both versions must still agree on whether
# the updating transaction is visible to the replica's snapshot.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $db = 'postgres';

sub test_replica_update
{
	my ($csn, $upperbound) = @_;
	my $primary =
	  PostgreSQL::Test::Cluster->new("primary_${csn}_$upperbound");
	$primary->polar_init_primary;
	my $replica =
	  PostgreSQL::Test::Cluster->new("replica_${csn}_$upperbound");
	$replica->polar_init_replica($primary);
	foreach my $node ($primary, $replica)
	{
		$node->append_conf(
			'postgresql.conf', qq[
			polar_csn_enable = $csn
			polar_csn_xid_snapshot = off
			polar_csnlog_upperbound_enable = $upperbound
			autovacuum = off
		]);
	}
	$primary->start;
	$primary->polar_create_slot($replica->name);
	$primary->safe_psql(
		$db, q[
		CREATE EXTENSION pageinspect;
		CREATE EXTENSION pg_buffercache;
		CREATE TABLE branches (balance int);
		INSERT INTO branches VALUES (10);
		CREATE TABLE marker (i int);
	]);
	$primary->safe_psql($db, 'CHECKPOINT');
	$replica->start;
	$primary->wait_for_catchup($replica);
	is_deeply(
		[
			map { $_->safe_psql($db, 'SHOW polar_csn_enable') }
			  ($primary, $replica)
		],
		[ $csn, $csn ],
		'primary and replica use the requested CSN setting');
	my $scan = 'SELECT count(*), min(balance) FROM branches';
	is($replica->safe_psql($db, $scan),
		'1|10', 'replica counts one branch before the update');

	# Evict the page cached by the baseline scan so the paused replica
	# reads the primary's commit hint from shared storage.
	$replica->poll_query_until(
		$db, q[
		SELECT buffers_skipped = 0 FROM pg_buffercache_evict_relation('branches')
	]) or die 'could not evict branches on the replica';

	# Commit a higher XID while the updater is still open. This flushes the
	# UPDATE's WAL and puts its XID below the replica snapshot's xmax in
	# both modes.
	my $writer = $primary->background_psql($db);
	$writer->query_safe('BEGIN');
	my $xid = $writer->query_safe(
		'UPDATE branches SET balance = 20 RETURNING pg_current_xact_id()');
	$primary->safe_psql($db, 'INSERT INTO marker VALUES (1)');
	$primary->wait_for_catchup($replica);
	$replica->safe_psql($db, 'SELECT pg_wal_replay_pause()');
	# Give an idle startup process WAL on which to acknowledge the pause.
	$primary->safe_psql($db, 'INSERT INTO marker VALUES (2)');
	$replica->poll_query_until($db, 'SELECT pg_get_wal_replay_pause_state()',
		'paused')
	  or die 'replica did not pause before the commit';

	$writer->query_safe('COMMIT');
	$writer->quit;

	# A TID scan visits only the old version. It sets HEAP_XMAX_COMMITTED
	# there and leaves the new version's xmin unhinted.
	$primary->safe_psql($db,
		q[SELECT balance FROM branches WHERE ctid = '(0,1)']);

	# The UPDATE may already be on disk when the TID scan dirties the page
	# with its hint. Evict branches to flush that hint before the replica reads it.
	$primary->poll_query_until(
		$db, q[
		SELECT buffers_skipped = 0 FROM pg_buffercache_evict_relation('branches')
	]) or die 'could not evict branches on the primary';
	is( $replica->safe_psql(
			$db, qq[
		SELECT string_agg(CASE
			WHEN lp = 1 AND t_xmax = '$xid'::xid
				AND 'HEAP_XMAX_COMMITTED' = ANY(raw_flags) THEN 'old hinted'
			WHEN lp = 2 AND t_xmin = '$xid'::xid
				AND NOT (raw_flags && ARRAY['HEAP_XMIN_COMMITTED', 'HEAP_XMIN_INVALID'])
				THEN 'new unhinted'
			ELSE 'unexpected' END, ',' ORDER BY lp)
		FROM heap_page_items(get_raw_page('branches', 0)),
		     LATERAL heap_tuple_infomask_flags(t_infomask, t_infomask2)
	]),
		'old hinted,new unhinted',
		'replica reads the asymmetric commit hints from shared storage');
	is( $replica->safe_psql(
			$db, qq[
		SELECT pg_snapshot_xmin(s) <= '$xid'::xid8 AND '$xid'::xid8 < pg_snapshot_xmax(s)
		FROM pg_current_snapshot() s
	]),
		't',
		'updater is inside the replica snapshot xid range');

	is($replica->safe_psql($db, $scan),
		'1|10', 'replica counts the old branch before commit replay');
	$replica->safe_psql($db, 'SELECT pg_wal_replay_resume()');
	$primary->wait_for_catchup($replica);
	is($replica->safe_psql($db, $scan),
		'1|20', 'replica counts the updated branch after commit replay');

	$replica->stop;
	$primary->stop;
}

for my $settings ([ 'on', 'off' ], [ 'on', 'on' ], [ 'off', 'off' ])
{
	my ($csn, $upperbound) = @$settings;
	subtest "CSN $csn, upper-bound cache $upperbound" =>
	  sub { test_replica_update($csn, $upperbound) };
}

done_testing();
