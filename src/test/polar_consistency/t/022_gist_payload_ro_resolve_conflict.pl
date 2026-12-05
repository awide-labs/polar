#	  Test that a read-only replica resolving recovery conflicts survives
#	  GiST DELETE and PAGE_REUSE records.
#
#	  Reproducer for a bug:
#	    The xlog queue did not carry the main data of GiST DELETE and
#	    PAGE_REUSE records.  A replica with polar_enable_ro_resolve_conflict
#	    on reads snapshotConflictHorizon from that main data while parsing
#	    those records, got a NULL pointer, and its startup process crashed.
#
# IDENTIFICATION
#	  src/test/polar_consistency/t/022_gist_payload_ro_resolve_conflict.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;

my $node_replica = PostgreSQL::Test::Cluster->new('replica1');
$node_replica->polar_init_replica($node_primary);

# Keep autovacuum from pruning or recycling pages behind the test's back.
$node_primary->append_conf('postgresql.conf', 'autovacuum = off');
$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);

$node_replica->append_conf('postgresql.conf',
	'polar_enable_ro_resolve_conflict = on');
# Without feedback the replica's slot does not hold the primary's xmin
# horizon back, so the deletes below are prunable and recyclable as soon as
# they commit, with nothing to wait for.
$node_replica->append_conf('postgresql.conf', 'hot_standby_feedback = off');
$node_replica->append_conf('postgresql.conf', 'restart_after_crash = off');
# Keep the server log where log_content() can read it.
$node_replica->append_conf('postgresql.conf', 'logging_collector = off');
$node_replica->start;

my $crash_re = qr/startup process \(PID \d+\) was terminated by signal/;

sub check_replica_not_crashed
{
	unlike($node_replica->log_content(),
		$crash_re, 'replica startup process did not crash');
}

# The bug is in the xlog queue: a replica that reads the records from the
# WAL files gets their main data and never crashes.  The replica starts out
# reading files and switches to the queue once it has caught up, so wait for
# that before writing the records under test.
$node_primary->safe_psql('postgres', 'CREATE EXTENSION pg_walinspect');
$node_replica->wait_for_log(qr/switch xlog record source from file to queue/);

my $start_lsn = $node_primary->lsn('insert');

# XLOG_GIST_DELETE is written by gistprunepage(): an index scan marks the
# entries of deleted rows LP_DEAD, and a later insert into the same full
# leaf page removes them.
#
# vacuum_truncate = false: truncating the emptied heap takes an
# AccessExclusiveLock, and with polar_enable_sync_ddl the primary then waits
# for the replica to replay it.  Once the replica has crashed that wait never
# ends, and the test would hang instead of failing.
$node_primary->safe_psql(
	'postgres', q{
CREATE TABLE gist_t (p point) WITH (vacuum_truncate = false);
INSERT INTO gist_t SELECT point(i, i) FROM generate_series(1, 2000) i;
CREATE INDEX gist_t_idx ON gist_t USING gist (p);
DELETE FROM gist_t WHERE p[0] <= 1000;
});
$node_primary->safe_psql(
	'postgres', q{
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FROM gist_t WHERE p <@ box(point(0, 0), point(1000, 1000));
});
$node_primary->safe_psql('postgres',
	'INSERT INTO gist_t SELECT point(i, i) FROM generate_series(1, 1000) i');

# XLOG_GIST_PAGE_REUSE is written when an index split takes a deleted page
# from the FSM.  Empty out the leaf pages and let VACUUM delete them.  It
# stamps them with the next xid, so consume that xid to make the pages
# recyclable, let a second VACUUM put them in the FSM, and insert enough to
# split pages again.
$node_primary->safe_psql('postgres', 'DELETE FROM gist_t');
$node_primary->safe_psql('postgres', 'VACUUM gist_t');
$node_primary->safe_psql('postgres', 'SELECT pg_current_xact_id()');
$node_primary->safe_psql('postgres', 'VACUUM gist_t');
$node_primary->safe_psql('postgres',
	'INSERT INTO gist_t SELECT point(i, i) FROM generate_series(1, 2000) i');

my $end_lsn = $node_primary->lsn('insert');

# Make sure the workload really wrote the records this test is about;
# otherwise a pass would prove nothing.
my $gist_records = $node_primary->safe_psql(
	'postgres', qq{
SELECT string_agg(record_type || '=' || n, ',' ORDER BY record_type)
FROM (SELECT record_type, count(*) AS n
	  FROM pg_get_wal_records_info('$start_lsn', '$end_lsn')
	  WHERE resource_manager = 'Gist'
	  GROUP BY record_type) s;
});
note "GiST records in workload: $gist_records";
like($gist_records, qr/(?:^|,)DELETE=[1-9]/,
	'workload wrote GiST DELETE records');
like($gist_records, qr/PAGE_REUSE=[1-9]/,
	'workload wrote GiST PAGE_REUSE records');

# Wait for the replica to replay the workload.  Without the fix its startup
# process crashes on the first GiST DELETE record, so stop as soon as the
# crash shows up in its log instead of waiting out the timeout.
my $replica_name = $node_replica->name;
my $replayed = 0;
my $deadline = time() + $PostgreSQL::Test::Utils::timeout_default;
while (time() < $deadline)
{
	$replayed = $node_primary->safe_psql(
		'postgres', qq{
SELECT EXISTS (SELECT 1 FROM pg_stat_replication
			   WHERE application_name = '$replica_name'
				 AND state = 'streaming'
				 AND replay_lsn >= '$end_lsn');
}) eq 't';
	last if $replayed || $node_replica->log_content() =~ $crash_re;
	usleep(100_000);
}
check_replica_not_crashed();
ok($replayed, 'replica replayed the GiST workload');

# A replica that fell back to the WAL files would pass without exercising
# the queue.  Search the whole log: the offset wait_for_log() returns is the
# end of the chunk it read, which may already include such a fallback.  The
# replica is fresh, and it can only fall back after switching to the queue,
# so any fallback in its log happened after the wait above.
unlike(
	$node_replica->log_content(),
	qr/switch xlog record source from queue to file/,
	'replica read the GiST workload from the xlog queue');

my $query = q{
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FROM gist_t WHERE p <@ box(point(0, 0), point(3000, 3000));
};
is( $node_replica->safe_psql('postgres', $query),
	$node_primary->safe_psql('postgres', $query),
	'GiST index scan on replica matches primary');

done_testing();
