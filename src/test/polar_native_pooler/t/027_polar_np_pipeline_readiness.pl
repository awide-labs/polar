# Native Pooler: the dispatcher frees a pooled backend only after the backend
# has answered all of the client's messages.
#
# A client sends two statements in one write.  The test controls when the
# dispatcher reads the first ReadyForQuery:
#
#  1. control: before the backend starts the second statement;
#  2. after the backend has run the second statement but before it sends the
#     answer, with Query messages;
#  3. the same with extended-protocol batches;
#  4. COPY FROM STDIN: the backend must be free again after the COPY;
#  5. a failed COPY: the backend must stay with the client until its next
#     statement, and be free again after it;
#  6. the second batch has no Sync: the backend must stay with the client
#     until the Sync, and a second client must get another backend.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use IO::Select;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

plan skip_all => 'no fault injector'
  unless check_pg_config('#define FAULT_INJECTOR 1');

my $node = PostgreSQL::Test::Cluster->new('np_pipeline_readiness');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 2,
		extra => q{polar_np_dedicated_dbuser_names = 'd_obs/*'}));
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');
my $timeout = $PostgreSQL::Test::Utils::timeout_default;

$node->safe_psql('postgres', 'CREATE DATABASE d_obs');

# An ordinary backend.  The fault points used below do not stop it, and it
# keeps working while the dispatcher is stopped.
my $watch = $np->psql_session(dbname => 'd_obs');
# Restart the timer for each query.  A failing check waits a full timeout.
$watch->set_query_timer_restart();
$watch->query_safe('CREATE EXTENSION faultinjector');
$watch->query_safe('CREATE EXTENSION polar_monitor');
my $dispatcher = $watch->query_safe('SELECT pid FROM polar_stat_dispatcher');
chomp $dispatcher;

# If the test dies while the dispatcher is stopped, continue the dispatcher.
# Otherwise the node cannot shut down.  This runs before the cluster's own
# END block.
END
{
	kill 'CONT', $dispatcher if $dispatcher;
}

sub fault
{
	my ($args) = @_;

	$watch->query_safe("SELECT inject_fault($args)");
	return;
}

sub wait_fault
{
	my ($name, $hit) = @_;

	$watch->query_safe("SELECT wait_until_triggered_fault('$name', $hit)");
	return;
}

sub stop_dispatcher
{
	my ($name) = @_;
	my $stopped = 0;

	kill 'STOP', $dispatcher;
	foreach my $i (1 .. 10 * $timeout)
	{
		$stopped = slurp_file("/proc/$dispatcher/stat") =~ /\)\s+T\s/;
		last if $stopped;
		usleep(100_000);
	}
	ok($stopped, "$name: dispatcher stopped");
	return;
}

# The rows of the next reply on $sock, or 'no reply' or 'connection lost'.
sub reply_rows
{
	my ($sock) = @_;

	return 'no reply'
	  unless IO::Select->new($sock)->can_read($timeout);
	my $res = eval { wire_reply($sock) };
	return $res ? $res->{rows} : 'connection lost';
}

sub batch
{
	my ($sql, $sync) = @_;

	return
		wire_parse($sql)
	  . wire_bind()
	  . wire_execute()
	  . ($sync // 1 ? wire_sync() : '');
}

my ($c, $login) = wire_connect($node, $user);
my $sid = $login->{pid};

#
# 1. Stop the backend as it starts SELECT 42.  The first answer has been sent,
#    so the dispatcher reads it before the backend has run SELECT 42.
#
my $backend = wire_backend_pid($c);

fault(q['polar_np_session_activated', 'suspend', '', '', 2, 2, 0]);
defined syswrite($c, wire_query('SELECT 1') . wire_query('SELECT 42'))
  or die "could not send: $!";
wait_fault('polar_np_session_activated', 2);

is_deeply(reply_rows($c), ['1'], 'control: first answer');
fault(q['polar_np_session_activated', 'reset']);
is_deeply(reply_rows($c), ['42'], 'control: second answer');
is(wire_backend_pid($c), $backend,
	'control: the backend still serves the pool');

#
# 2, 3. Stop the backend as it starts the first statement, so both statements
#    have reached it.  Stop the dispatcher.  Let the backend run both
#    statements, and stop it again before it sends the second answer: at its
#    third session switch (out after the first statement, in for the second,
#    out after it).  Then continue the dispatcher.  It now sees only the first
#    answer.
#
sub race
{
	my ($name, $pipeline) = @_;

	$backend = wire_backend_pid($c);

	fault(q['polar_np_session_activated', 'suspend', '', '', 1, 1, 0]);
	defined syswrite($c, $pipeline) or die "could not send: $!";
	wait_fault('polar_np_session_activated', 1);

	stop_dispatcher($name);
	fault(q['polar_np_switch_locked', 'suspend', '', '', 3, 3, 0]);
	fault(q['polar_np_session_activated', 'reset']);
	wait_fault('polar_np_switch_locked', 3);
	kill 'CONT', $dispatcher;

	is_deeply(reply_rows($c), ['1'], "$name: first answer");
	fault(q['polar_np_switch_locked', 'reset']);
	is_deeply(reply_rows($c), ['42'], "$name: second answer");
	is(wire_backend_pid($c), $backend,
		"$name: the backend still serves the pool");
	return;
}

race('query', wire_query('SELECT 1') . wire_query('SELECT 42'));
race('extended', batch('SELECT 1') . batch('SELECT 42'));

#
# 4. A separate pool with one backend.  The next client of the pool gets that
#    backend only if the COPY freed it.
#
$node->safe_psql('postgres', 'CREATE TABLE copy_target (i int)');

my $loader = wire_connect($node, $user, application_name => 'np_copy');
$backend = wire_backend_pid($loader);

defined syswrite($loader,
		wire_query('COPY copy_target FROM STDIN')
	  . wire_msg('d', "1\n")
	  . wire_msg('d', "2\n")
	  . wire_msg('c', ''))
  or die "could not send: $!";
is(wire_reply($loader)->{tag}, 'COPY 2', 'copy: loaded');

my $next = wire_connect($node, $user, application_name => 'np_copy');
is(wire_backend_pid($next), $backend,
	'copy: the backend serves the pool again');

#
# 5. Another pool.  The COPY fails on its second row.  The backend sends its
#    ReadyForQuery before it reads the rest of the data, so it must stay with
#    the loader until the loader's next statement.  The pool has at most two
#    backends.  While a second client holds the other one in a transaction, a
#    third client can get only the loader's backend.
#
my $failing = wire_connect($node, $user, application_name => 'np_copy_fail');
$backend = wire_backend_pid($failing);

defined syswrite($failing,
		wire_query('COPY copy_target FROM STDIN')
	  . wire_msg('d', "1\n")
	  . wire_msg('d', "x\n")
	  . wire_msg('d', "3\n")
	  . wire_msg('c', ''))
  or die "could not send: $!";
like(
	wire_reply($failing)->{error},
	qr/invalid input syntax for type integer/,
	'failed copy: error');

my $holder = wire_connect($node, $user, application_name => 'np_copy_fail');
wire_exchange($holder, wire_query('BEGIN'));
isnt(wire_backend_pid($holder),
	$backend, 'failed copy: the loader keeps its backend');

is(wire_backend_pid($failing),
	$backend, 'failed copy: the next statement runs on that backend');

my $third = wire_connect($node, $user, application_name => 'np_copy_fail');
is(wire_backend_pid($third),
	$backend, 'failed copy: then the backend serves the pool again');

#
# 6. The second batch has no Sync.  Stop the dispatcher until the backend has
#    run the second batch and waits for the Sync.  Then let the dispatcher
#    read the first ReadyForQuery.
#
my $c2 = wire_connect($node, $user);

fault(q['polar_np_session_activated', 'suspend', '', '', 1, 1, 0]);
defined syswrite($c, batch('SELECT 1') . batch('SELECT 42', 0))
  or die "could not send: $!";
wait_fault('polar_np_session_activated', 1);

stop_dispatcher('no sync');
fault(q['polar_np_session_activated', 'reset']);
is( $np->wait_for_in_session(
		$watch,
		"SELECT wait_event || ': ' || query FROM pg_stat_activity WHERE pid = $sid",
		'ClientRead: SELECT 42'),
	'ClientRead: SELECT 42',
	'no sync: the backend waits for the Sync');
kill 'CONT', $dispatcher;

is_deeply(reply_rows($c), ['1'], 'no sync: first answer');

defined syswrite($c2, wire_query('SELECT 99')) or die "could not send: $!";
is_deeply(reply_rows($c2), ['99'], 'no sync: the other client is answered');

defined syswrite($c, wire_sync()) or die "could not send: $!";
is_deeply(reply_rows($c), ['42'], 'no sync: second answer after the Sync');

$np->assert_clean_log;

$watch->quit;
close($c);
close($c2);
close($loader);
close($next);
close($failing);
close($holder);
close($third);
$node->stop;

done_testing();
