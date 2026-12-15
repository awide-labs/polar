# 019_stale_shared_pg_control_promote.pl
#	  Test that a stale shared pg_control does not make pg_ctl promote
#	  return before the promoted replica leaves recovery
#
# pg_ctl promote of a replica must return only when the replica is available
# for writes, i.e. when it is no longer in recovery. This test verifies the
# following scenario: if the primary died and left DB_IN_PRODUCTION in the
# pg_control file on shared storage, that stale state must not make pg_ctl
# promote return prematurely. Previously this was possible because pg_ctl
# chose the pg_control file based on replica.signal and rechecked it on every
# poll, while replica.signal is removed before DB_IN_PRODUCTION is reset.
# Thus, after an abnormal death of the primary, pg_ctl promote behaved
# incorrectly.
#
# IDENTIFICATION
#	  src/test/polar_consistency/t/019_stale_shared_pg_control_promote.pl

use strict;
use warnings;
use IPC::Run;
use PostgreSQL::Test::Cluster;
use Test::More;

if (($ENV{enable_injection_points} // '') ne 'yes')
{
	plan skip_all => 'this test requires a --enable-injection-points build';
}

# kill9 leaves DB_IN_PRODUCTION, which the checksum sweep rejects.
my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
$node_primary->{_enable_data_checksums} = 0;

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);
$node_replica->{_enable_data_checksums} = 0;

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;
$node_primary->safe_psql('postgres', 'CREATE EXTENSION injection_points');
$node_primary->wait_for_catchup($node_replica);

my $point = 'promotion-after-wal-segment-cleanup';

# Promote SIGTERMs normal backends and refuses new connections until startup
# exits. This walsender stays connected and can see pg_stat_activity during
# the promotion
my $session = $node_replica->background_psql(
	'postgres',
	replication => 'database',
	on_error_stop => 0);

$node_replica->safe_psql('postgres',
	"SELECT injection_points_attach('$point', 'wait')");
$node_primary->kill9;

my $pg_ctl = IPC::Run::start(
	[
		'pg_ctl', '-D',
		$node_replica->data_dir, '-l',
		$node_replica->logfile, 'promote'
	]);

my $seen;
for (1 .. 30)
{
	$seen = $session->query_safe(
		"SELECT wait_event FROM pg_stat_activity WHERE backend_type = 'startup'"
	);
	last if $seen eq $point;
	sleep 1;
}
die "timed out waiting for $point" unless $seen eq $point;

# The startup process has reached the injection point, so replica.signal has
# already been removed. Wait for one second to let pg_ctl definitely run a
# 100 ms polling cycle and reread the file. It must not look at the shared
# pg_control file, and therefore it must not return until the injection point
# is released.
sleep 1;

eval { $pg_ctl->pump_nb };
ok($pg_ctl->pumpable,
	'pg_ctl promote is still waiting while startup is parked');

$session->query_safe("SELECT injection_points_wakeup('$point')");
$pg_ctl->finish;

is($pg_ctl->result(0), 0, 'pg_ctl promote succeeded');
is($node_replica->safe_psql('postgres', 'SELECT pg_is_in_recovery()'),
	'f', 'replica is not in recovery after pg_ctl promote');
is( $node_replica->psql(
		'postgres', 'CREATE TABLE pg_ctl_promote_write_check()'),
	0,
	'promoted replica accepts writes after pg_ctl promote');

$session->quit;
$node_replica->stop;
done_testing();
