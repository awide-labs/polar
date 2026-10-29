# Shared Server: a pooled backend that dies while it switches sessions does
# not keep the session's lock, so whoever waits for it goes on.
#
#   1. switching out, the backend is terminated while a cancel request for
#      the session waits for the lock; the request returns before the backend
#      raises FATAL;
#   2. switching in, the backend is terminated while DROP DATABASE ... WITH
#      (FORCE) waits for the lock to signal the session;
#   3. a FATAL raised under the lock: exit empties the session's temporary
#      schema, which a client has locked before waiting for the lock.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

plan skip_all => 'no fault injector'
  unless check_pg_config('#define FAULT_INJECTOR 1');

my $node = PostgreSQL::Test::Cluster->new('ss_switch_lock_exit');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	ss_conf(
		backend_max_count => 2,
		extra => q{polar_ss_dedicated_dbuser_names = 'd_obs/*'}));
# Its workers would wait for the DROP's database lock, as a client does.
$node->append_conf('postgresql.conf', "autovacuum = off\n");
$node->start;

my $ss = PolarSharedServer->new($node);

$node->safe_psql('postgres', 'CREATE DATABASE d_obs');
$node->safe_psql('postgres', 'CREATE DATABASE d1');
$node->safe_psql('postgres', 'CREATE DATABASE d2');
$node->safe_psql('postgres', 'CREATE DATABASE d3');

# Ordinary backends, so the switch fault cannot hold them.
my $watch = $ss->psql_session(dbname => 'd_obs');
my $signaller = $ss->psql_session(dbname => 'd_obs');
$watch->query_safe('CREATE EXTENSION faultinjector');

# Holds the backend of $c at hit $hit of the switch fault, with the session's
# lock taken, then gets $sql from the signaller as far as $fault, just before
# it takes the lock too.  Terminates the backend and returns what $sql gave.
# With $hold_die, $sql must return while the backend is held before raising
# FATAL.
sub terminate_in_switch
{
	my ($c, $hit, $fault, $sql, $hold_die) = @_;
	my $pid = backend_pid($c);
	my $out;

	$watch->query_safe(
		qq[SELECT inject_fault('polar_ss_switch_locked', 'suspend', '', '', $hit, $hit, 0)]
	);
	$c->{stdin} .= "SELECT 1;\n";
	$c->{run}->pump_nb;
	$watch->query_safe(
		qq[SELECT wait_until_triggered_fault('polar_ss_switch_locked', $hit)]
	);

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'skip')]);
	$signaller->query_until(qr/signalling/, "\\echo signalling\n$sql;\n");
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);

	$watch->query_safe(
		q[SELECT inject_fault('polar_proc_die_processing', 'suspend', '', '', 1, 1, 0)]
	) if $hold_die;
	kill 'TERM', $pid;
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_switch_locked', 'reset')]);

	$signaller->{stderr} = '';
	if ($hold_die)
	{
		$watch->query_safe(
			q[SELECT wait_until_triggered_fault('polar_proc_die_processing', 1)]
		);
		$out = $signaller->query('');
		$watch->query_safe(
			q[SELECT inject_fault('polar_proc_die_processing', 'reset')]);
	}
	ok($ss->wait_gone($pid), 'the backend exited');
	$out = $signaller->query('') unless $hold_die;

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	eval { $c->{run}->kill_kill };
	return ($out, $signaller->{stderr});
}

#
# 1. Switching out of the session, after its statement.
#
my $c = $ss->psql_session(dbname => 'd1');
my $sid = $c->query_safe('SELECT pg_backend_pid()');
my ($out) = terminate_in_switch(
	$c, 2,
	'polar_ss_session_signal_permitted',
	"SELECT pg_cancel_backend($sid)", 1);
like($out, qr/^[tf]$/,
	'switch out: the cancel request returns before FATAL is raised');

#
# 2. Switching into the session, before its statement.
#
$c = $ss->psql_session(dbname => 'd2');
$c->query_safe('SELECT 1');
my (undef, $stderr) =
  terminate_in_switch($c, 1, 'polar_ss_db_sessions_listed',
	'DROP DATABASE d2 WITH (FORCE)');
is($stderr, '', 'switch in: DROP DATABASE ... WITH (FORCE)');

#
# 3. A FATAL under the lock, switching out of a session that ends.  The
#    session owns a temporary schema, which keeps its backend out of the pool,
#    so the switch is the one Terminate makes.  The fault checks for
#    interrupts while the backend loops in it.
#
$c = $ss->psql_session(dbname => 'd3');
$c->query_safe(
	q{CREATE FUNCTION pg_temp.f() RETURNS int AS 'SELECT 1' LANGUAGE sql});
my $pid = backend_pid($c);
$sid = $c->query_safe('SELECT pg_backend_pid()');
my $nsp = $c->query_safe('SELECT pg_my_temp_schema()');
my $nspname = $c->query_safe('SELECT pg_my_temp_schema()::regnamespace');

# Owns a temporary schema too, so the switch fault cannot hold it.
my $locker = $ss->psql_session(dbname => 'd3');
$locker->query_safe(
	q{CREATE FUNCTION pg_temp.f() RETURNS int AS 'SELECT 1' LANGUAGE sql});

$watch->query_safe(
	q[SELECT inject_fault('polar_ss_switch_locked', 'infinite_loop', '', '', 1, 1, 0)]
);
$c->quit;
$watch->query_safe(
	q[SELECT wait_until_triggered_fault('polar_ss_switch_locked', 1)]);

$locker->query_safe('BEGIN');
$locker->query_safe("COMMENT ON SCHEMA $nspname IS 'locked'");
kill 'TERM', $pid;
is( $ss->wait_for_in_session(
		$watch,
		q{SELECT count(*) FROM pg_locks WHERE locktype = 'object'}
		  . q{ AND classid = 'pg_namespace'::regclass}
		  . qq{ AND objid = $nsp AND NOT granted},
		'1'),
	'1',
	'FATAL under the lock: exit waits for the temporary schema');

($out) = $locker->query("SELECT pg_cancel_backend($sid)");
like($out, qr/^[tf]$/, 'FATAL under the lock: the cancel request returns');
$locker->query_safe('COMMIT');
ok($ss->wait_gone($pid), 'the backend exited');
$watch->query_safe(q[SELECT inject_fault('polar_ss_switch_locked', 'reset')]);

$_->quit foreach $watch, $signaller, $locker;

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$ss->assert_clean_log([ qr/stuck spinlock/, 'no stuck spinlock' ]);
$node->stop;

done_testing();
