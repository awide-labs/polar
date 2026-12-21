# Native Pooler: a backend launched for a queued client takes the client on
# from the dispatcher's loop, not from inside the client's own fiber.  Its
# handshake can be in the socket before the dispatcher reads it, when the
# dispatcher is descheduled after passing the socket on; taking the client
# on then would run its fiber inside itself.  Here the dispatcher is held
# there until the backend has sent its handshake, or failed to start and
# sent its error.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

plan skip_all => 'no fault injector'
  unless check_pg_config('#define FAULT_INJECTOR 1');

my $node = PostgreSQL::Test::Cluster->new('np_launch_handshake');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 4,
		extra => q{polar_np_dedicated_dbuser_names = 'd_obs/*'}));
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');

$node->safe_psql('postgres', "CREATE DATABASE $_")
  foreach qw(d_obs d_pool d_fail);
$node->safe_psql('postgres', 'ALTER DATABASE d_fail ALLOW_CONNECTIONS false');

# An ordinary backend, which runs while the dispatcher is held.
my $watch = $np->psql_session(dbname => 'd_obs');
$watch->query_safe('CREATE EXTENSION faultinjector');

# Logs in to $db, which has no backend, so the client queues and has one
# launched.  The dispatcher is held after the launch until release_login().
sub hold_login
{
	my ($db) = @_;

	$watch->query_safe(
		q{SELECT inject_fault('polar_np_backend_launched', 'suspend')});
	my $sock = wire_open($node);
	my $packet = pack('N', 3 << 16) . "user\0$user\0database\0$db\0\0";
	defined syswrite($sock, pack('N', length($packet) + 4) . $packet)
	  or die "could not send the startup packet: $!";
	$watch->query_safe(
		q{SELECT wait_until_triggered_fault('polar_np_backend_launched', 1)});

	return $sock;
}

sub release_login
{
	$watch->query_safe(
		q{SELECT inject_fault('polar_np_backend_launched', 'reset')});
	return;
}

# The pid of the process that logged $pattern, once one has.
sub logged_pid
{
	my ($pattern) = @_;

	$np->wait_log_count($pattern, 1);
	foreach my $file ($node->logfile, glob($node->data_dir . '/log/*.log'))
	{
		next unless -f $file;
		return $1 if slurp_file($file) =~ /\[(\d+)\][^\n]*$pattern/;
	}
	die "no log line matches $pattern";
}

# A backend that fails to start.  It logs its error before it sends it, and
# exits after.
my $refused = qr/database "d_fail" is not currently accepting connections/;
my $sock = hold_login('d_fail');
ok($np->wait_gone(logged_pid($refused)), 'the launched backend has failed');
release_login();

my $reply = eval { wire_reply($sock) };
like($reply ? $reply->{error} // 'no error' : $@,
	$refused, 'the queued client gets the backend\'s error');
close($sock);

# A backend that starts.
$sock = hold_login('d_pool');
is( $np->wait_for_in_session(
		$watch,
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE datname = 'd_pool' AND wait_event = 'ClientRead'},
		'1'),
	'1',
	'the launched backend has sent its handshake');
release_login();

$reply = eval { wire_reply($sock) };
is($reply ? $reply->{error} : $@, undef, 'the queued client logs in');
is(eval { wire_exchange($sock, wire_query('SELECT 1'))->{rows}[0] },
	'1', 'the client is answered');
close($sock);

$watch->quit;

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$np->assert_clean_log;
$node->stop;

done_testing();
