# 024_promote_replica_after_control_update.pl
#	  Test that pg_ctl promote waits after DB_IN_PRODUCTION is published
#
# Startup writes DB_IN_PRODUCTION to the local pg_control before it exits.
# Until that exit, the postmaster stays in PM_STARTUP and rejects sessions.
# pg_ctl promote must not return in that window.
#
# IDENTIFICATION
#	  src/test/polar_consistency/t/024_promote_replica_after_control_update.pl

use strict;
use warnings;
use IPC::Run;
use PostgreSQL::Test::Cluster;
use Test::More;

if (($ENV{enable_injection_points} // '') ne 'yes')
{
	plan skip_all => 'this test requires a --enable-injection-points build';
}

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;
$node_primary->safe_psql('postgres', 'CREATE EXTENSION injection_points');
$node_primary->wait_for_catchup($node_replica);

my $point = 'promotion-after-db-in-production';

# Promote SIGTERMs normal backends and refuses new connections until startup
# exits. This walsender stays connected and can see pg_stat_activity during
# the promotion.
my $session = $node_replica->background_psql(
	'postgres',
	replication => 'database',
	on_error_stop => 0);

$node_replica->safe_psql('postgres',
	"SELECT injection_points_attach('$point', 'wait')");
$node_primary->stop;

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

my @pidlines = split /\n/,
  PostgreSQL::Test::Utils::slurp_file(
	$node_replica->data_dir . '/postmaster.pid');
is($pidlines[7], 'starting',
	'postmaster reports starting while startup is parked');

# DB_IN_PRODUCTION is already in the local pg_control. Wait for one second
# so pg_ctl runs a 100 ms polling cycle and rereads it. However, the postmaster
# still hasn't written ready to postmaster.pid - so pg_ctl must wait for that
# write as well - and shouldn't exit yet. It must keep waiting
# until the postmaster accepts connections again.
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
