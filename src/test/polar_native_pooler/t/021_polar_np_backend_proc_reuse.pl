# Native Pooler: a dispatcher stores into a backend's PGPROC only while the
# PGPROC is still that backend's, and takes a backend whose PGPROC another
# process has for one that has exited.
#
# A backend frees its PGPROC before its socket closes, and the next process
# to start can take the PGPROC over before the dispatcher sees the backend
# gone.  In each case a dispatcher is held while its backend exits and an
# ordinary backend takes the PGPROC, and then goes on.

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

my $node = PostgreSQL::Test::Cluster->new('np_backend_proc_reuse');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 4,
		extra => q{polar_np_dedicated_dbuser_names = 'd_obs/*,d_ord/*'}));
# Clients alternate between the dispatchers, so one gets through while the
# other is held.  No process but the clients' backends takes a PGPROC.
$node->append_conf(
	'postgresql.conf', q{
polar_np_dispatcher_count = 2
polar_np_client_schedule_policy = 'round-robin'
autovacuum = off
});
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');

$node->safe_psql('postgres', 'CREATE DATABASE d_obs');
$node->safe_psql('postgres', 'CREATE DATABASE d_ord');
$node->safe_psql('postgres', 'CREATE DATABASE d_pool');

# An ordinary backend, which runs while a dispatcher is held.
my $watch = $np->psql_session(dbname => 'd_obs');
$watch->query_safe('CREATE EXTENSION faultinjector');
$watch->query_safe('CREATE EXTENSION polar_monitor');

sub hold
{
	my ($fault) = @_;

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);
	return;
}

sub held
{
	my ($fault) = @_;

	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);
	return;
}

sub release
{
	my ($fault) = @_;

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	return;
}

my $who =
  q{SELECT pg_backend_pid() || '|' || current_setting('application_name')};

#
# 1. The dispatcher binds a client's session to its idle backend.  The
#    ordinary backend must not run its next statement in that session, nor
#    keep the session's startup settings once back in its own, and the client
#    must get another backend.
#
my $sock = wire_connect(
	$node, $user,
	database => 'd_pool',
	application_name => 'pooled_client');
my ($sid, $pooled) = split /\|/,
  wire_exchange($sock,
	wire_query("SELECT pg_backend_pid(), $backend_pid_sql"))->{rows}[0];
die "no backend for d_pool" unless $pooled =~ /^[1-9]\d*$/;

hold('polar_np_bind_locking');
syswrite($sock, wire_query('SELECT 1'))
  or die "could not send the query: $!";
held('polar_np_bind_locking');

kill 'TERM', $pooled;
ok($np->wait_gone($pooled), 'bind: the pooled backend exited');

# On the other dispatcher; its backend takes the PGPROC freed last.
my $ord = $np->psql_session(dbname => 'd_ord');
my $own = $ord->query_safe($who);

# Held again with the session stored, if it was.
hold('polar_np_bind_unlocked');
release('polar_np_bind_locking');
held('polar_np_bind_unlocked');

is($ord->query_safe($who),
	$own, 'bind: the ordinary backend runs in its own session');

release('polar_np_bind_unlocked');

is(scalar eval { wire_reply($sock)->{rows}[0] },
	'1', 'bind: the client is answered');

# A foreign session's startup options are applied at backend level, and so
# would survive the switch back.
is($ord->query_safe($who),
	$own, 'bind: the ordinary backend keeps its own settings');

#
# 2. The dispatcher frees a backend that the client's last statement has
#    dedicated by taking a session-level lock.  The lock went with the
#    backend, so the client must be closed rather than go on without it.
#
my $backends = 'SELECT sum(n_backends) FROM polar_stat_dispatcher()';
my $sock2 = wire_connect(
	$node, $user,
	database => 'd_pool',
	application_name => 'locking_client');
# In a transaction block the backend stays bound, so the dispatcher frees it
# only after the COMMIT below.
my $locker =
  wire_exchange($sock2, wire_query("BEGIN; SELECT $backend_pid_sql"))
  ->{rows}[0];
die "no backend for the locking client" unless $locker =~ /^[1-9]\d*$/;
chomp(my $before = $watch->query_safe($backends));

wire_exchange($sock2, wire_query('SELECT pg_advisory_lock(1)'));
hold('polar_np_reschedule_locking');
wire_exchange($sock2, wire_query('COMMIT'));
held('polar_np_reschedule_locking');

kill 'TERM', $locker;
ok($np->wait_gone($locker), 'dedicated: the locking backend exited');

my $ord2 = $np->psql_session(dbname => 'd_ord');

release('polar_np_reschedule_locking');

is( $np->wait_for_in_session($watch, $backends, $before - 1),
	$before - 1,
	'dedicated: the dispatcher dropped the backend');
{
	local $SIG{PIPE} = 'IGNORE';

	ok(!eval { wire_exchange($sock2, wire_query('SELECT 1')); 1 },
		'dedicated: the client is closed');
}

close($_) foreach $sock, $sock2;
$_->quit  foreach $watch, $ord, $ord2;

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$np->assert_clean_log;
$node->stop;

done_testing();
