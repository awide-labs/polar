# Shared Server: a pooled backend that exits while bound to a session it is
# not running, here before it switches to it, ends the session: the client
# is disconnected, the session released, and its database can be dropped.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

my $node = PostgreSQL::Test::Cluster->new('ss_bound_backend_exit');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	ss_conf(
		backend_max_count => 1,
		extra => q{shared_preload_libraries = 'polar_monitor'}));
$node->start;

my $ss = PolarSharedServer->new($node);
my $poll_tries = 10 * $PostgreSQL::Test::Utils::timeout_default;

# Whether psql exited, which it does once its connection is closed.
sub wait_closed
{
	my ($c) = @_;

	foreach (1 .. $poll_tries)
	{
		return 1 unless $c->{run}->pumpable;
		# psql's timer expiring means it is still connected.
		eval { $c->{run}->pump_nb; 1 } or return 0;
		usleep(100_000);
	}
	return 0;
}

$node->safe_psql('postgres', 'CREATE EXTENSION polar_monitor');
$node->safe_psql('postgres', 'CREATE DATABASE d1');

# The watcher sees the client's binding: it is in a pool of its own and busy
# while it asks, so the client is the only one that can be idle.
my $watch = $ss->psql_session;
my $c = $ss->psql_session(dbname => 'd1');
my $sid = $c->query_safe('SELECT pg_backend_pid()');
my $pid = backend_pid($c);
is( $ss->wait_for_in_session(
		$watch, 'SELECT n_idle_clients FROM polar_stat_dispatcher()', '1'),
	'1',
	'the client is idle');

kill 'STOP', $pid;
$c->{stdin} .= "SELECT 42;\n";
$c->{run}->pump_nb;
is( $ss->wait_for_in_session(
		$watch,
		'SELECT n_idle_clients = 0 AND n_pending_clients = 0 '
		  . 'FROM polar_stat_dispatcher()',
		't'),
	't',
	'the client is bound to the stopped backend');
$watch->quit;

# Resumed, the backend handles SIGTERM before it reads the statement.
kill 'TERM', $pid;
kill 'CONT', $pid;
ok($ss->wait_gone($pid), 'the backend exited');

ok(wait_closed($c), 'the client was disconnected');
is( $ss->wait_for(
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0'),
	'0',
	'its session was released');

$node->psql('postgres', 'DROP DATABASE d1', stderr => \my $stderr);
is($stderr, '', 'DROP DATABASE');

eval { $c->{run}->kill_kill };

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$ss->assert_clean_log();
$node->stop;

done_testing();
