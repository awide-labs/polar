# A checkpoint must retain CSN status for a plain lazy VACUUM's snapshot.
#
# VACUUM takes its snapshot before it locks the table, so a conflicting
# table lock holds it with an xmin and PROC_IN_VACUUM set.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('csn');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf', q[
autovacuum = off
polar_csn_enable = on
]
);
$node->start;
my $db = 'postgres';
$node->safe_psql(
	$db, q[
	CREATE TABLE t AS SELECT i, repeat('x', 350) AS v FROM generate_series(1,1000) i;
	VACUUM (FREEZE) t;
]
);

# SHARE UPDATE EXCLUSIVE conflicts with VACUUM but not with DELETE. The
# holder has neither an XID nor a snapshot, so it does not hold any horizon.
my $locker = $node->background_psql($db);
$locker->query_safe('BEGIN; LOCK TABLE t IN SHARE UPDATE EXCLUSIVE MODE');

my $vacuum = $node->background_psql($db, on_error_stop => 0);
$vacuum->query_until(
	qr/started/, q[
	SET statement_timeout = '90s';
	\echo started
	VACUUM (PARALLEL 0, PROCESS_TOAST FALSE) t;
]
);
$node->poll_query_until(
	$db, q[SELECT count(*) = 1 FROM pg_stat_activity
	WHERE query LIKE 'VACUUM (PARALLEL%' AND wait_event_type = 'Lock'
	AND backend_xmin IS NOT NULL]
) or die 'VACUUM did not block with a snapshot';
# The delete is newer than the snapshot and needs a CSN lookup. Move
# past its segment (32 pages of 8-byte CSNs) before taking a checkpoint.
my $xid = $node->safe_psql($db, 'DELETE FROM t WHERE i = 1 RETURNING xmax');
my $span = $node->safe_psql($db,
	q[SELECT current_setting('block_size')::int / 8 * 32]);
my $path =
  $node->polar_get_datadir . sprintf('/pg_csnlog/%04X', int($xid / $span));
$node->safe_psql(
	$db, "DO \$\$ BEGIN FOR i IN 1..$span LOOP
	PERFORM pg_current_xact_id(); COMMIT;
	END LOOP; END \$\$;
	CHECKPOINT;"
);
ok(-e $path, 'checkpoint retained the CSN segment while VACUUM waits');

$locker->query_safe('COMMIT');
$locker->quit;
$vacuum->query('SELECT 1');
unlike($vacuum->{stderr}, qr/ERROR:/,
	'VACUUM can read the concurrent delete status');
$vacuum->quit;
is( $node->safe_psql(
		$db, q[SELECT count(*) FROM pg_stat_all_tables
	WHERE relname = 't' AND vacuum_count = 2]
	),
	1,
	'VACUUM completed');

$node->safe_psql($db, 'CHECKPOINT');
ok(!-e $path, 'next checkpoint can remove the segment after VACUUM');
is($node->safe_psql($db, 'SELECT count(*) FROM t'),
	999, 'only the deleted row is gone');
$node->stop;
done_testing();
