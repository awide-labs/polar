#!/usr/bin/perl
# 019_promote_shutdown_before_pool_start.pl
#	  Regression test for the fast-shutdown-before-pool race in the logindex
#	  background worker.
#
#	  Bug being tested:
#	    1. A parallel-replay replica is promoted. StartupXLOG resets
#	       bg_replayed_lsn to oldest_redo_lsn and sets bg_redo_state =
#	       POLAR_BG_ONLINE_PROMOTE, so `pg_ctl promote` returns here --
#	       while the logindex bg worker still has to create a new replay
#	       pool and finish the online-promote replay.
#	    2. A fast shutdown lands before the postmaster forks the new pool
#	       workers. The postmaster refuses to fork newly registered
#	       background workers once it is stopping
#	       (BackgroundWorkerStateChange with allow_new_workers=false), so
#	       the registrations are silently dropped.
#	    3. The bg worker then dispatches replay tasks into per-worker rings
#	       nobody drains: bg_replayed_lsn can never advance, so the replay
#	       can never finish, while the online-promote exit rule
#	       (parallel_replay_should_exit) forbids the worker to exit before
#	       it does. The postmaster waits in PM_WAIT_BACKENDS for a child
#	       that can never finish, and pg_ctl times out.
#
# IDENTIFICATION
#		  src/test/polar_consistency/t/019_promote_shutdown_before_pool_start.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(time);

if (($ENV{enable_injection_points} // '') ne 'yes')
{
	plan skip_all => 'this test requires a --enable-injection-points build';
}

my $timeout = $PostgreSQL::Test::Utils::timeout_default;

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
# For immediate stops
$node_primary->{_enable_data_checksums} = 0;

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);
$node_replica->{_enable_data_checksums} = 0;

for my $n ($node_primary, $node_replica)
{
	$n->append_conf('postgresql.conf', 'logging_collector = off');
}

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;

$node_primary->safe_psql('postgres', 'CREATE EXTENSION injection_points;');

# A little activity
$node_primary->safe_psql('postgres', 'CREATE TABLE t (id int);');
$node_primary->safe_psql('postgres',
	'INSERT INTO t SELECT generate_series(1, 1000);');
$node_primary->wait_for_catchup($node_replica, 'replay',
	$node_primary->lsn('insert'));

# Kill old master
$node_primary->stop('immediate');

$node_replica->safe_psql('postgres',
	"SELECT injection_points_attach('polar_hold_start_proc_pool', 'notice');"
);

# Promote the replica.
$node_replica->promote;


$node_replica->wait_for_log(
	qr/POLAR injection point: polar_hold_start_proc_pool parked before starting the replay process pool/
);

my $t0 = time();
my $stop_ok = $node_replica->stop('fast', fail_ok => 1);
my $elapsed = time() - $t0;
ok($stop_ok,
	"node completed its fast shutdown before the replay pool was forked");

ok( $elapsed < $timeout,
	sprintf(
		"fast shutdown finished within %ds (took %.2fs)",
		$timeout, $elapsed));

$node_replica->wait_for_log(qr/Exit logindex background worker/);

ok($node_replica->log_contains(qr/PolarDB proc pool start subprocess/),
	"replay pool workers were forked after promote");

# ---------------------------------------------------------------------------
# Restart consistency: the promote replay must not drop commits.
# ---------------------------------------------------------------------------

ok($node_replica->start(fail_ok => 1),
	"promoted node restarted after the promote replay");
ok( $node_replica->polar_wait_for_startup($timeout),
	"restarted node finished recovery as a primary");

my $count = $node_replica->safe_psql('postgres', 'SELECT count(*) FROM t;');
is($count, '1000', "restarted node recovered all 1000 committed rows");

done_testing();
