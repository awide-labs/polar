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
#  4. COPY FROM STDIN, with a Query and with extended-protocol messages: the
#     backend must be free again after the COPY;
#  5. a failed COPY: the backend must be free again without a next statement
#     from the client, COPY data that arrives later must need no backend, and
#     a backend that a terminate kills must stay with its client until it
#     exits;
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
# 4. Each COPY in a pool of its own.  The next client of the pool gets the
#    loader's backend only if the COPY freed it.  With the extended protocol,
#    the backend reads the first Sync inside the COPY and ignores it.
#
$node->safe_psql('postgres', 'CREATE TABLE copy_target (i int)');

sub copy_frees_backend
{
	my ($name, $pool, $copy) = @_;
	my $loader = wire_connect($node, $user, application_name => $pool);
	my $pid = wire_backend_pid($loader);

	is(wire_exchange($loader, $copy)->{tag}, 'COPY 2', "$name: loaded");

	my $next = wire_connect($node, $user, application_name => $pool);
	is(wire_backend_pid($next), $pid,
		"$name: the backend serves the pool again");

	close($next);
	close($loader);
	return;
}

my $rows = wire_msg('d', "1\n") . wire_msg('d', "2\n") . wire_msg('c', '');

copy_frees_backend('copy', 'np_copy',
	wire_query('COPY copy_target FROM STDIN') . $rows);
copy_frees_backend('extended copy',
	'np_copy_extended',
	batch('COPY copy_target FROM STDIN') . $rows . wire_sync());

#
# 5. Another pool, with at most two backends.  A client holds one in a
#    transaction throughout, so the other clients can get only the loader's
#    backend.  The COPY fails on its second row.  The backend sends its
#    ReadyForQuery before it reads the rest of the data.
#

# The pid of the backend that runs a statement of $sock, or why none does.
sub try_backend_pid
{
	my ($sock) = @_;
	my $res =
	  eval { wire_exchange($sock, wire_query("SELECT $backend_pid_sql")) };

	return "failed: $@" unless $res;
	return $res->{error} // $res->{rows}[0];
}

# A new client of the pool, and the pid of its backend.  A login waits for a
# free backend too.
sub copy_fail_client
{
	my $sock =
	  eval { wire_connect($node, $user, application_name => 'np_copy_fail') };

	return (undef, "login failed: $@") unless $sock;
	return ($sock, try_backend_pid($sock));
}

# A new client of the pool sends a COPY that fails on its second row, with
# more data and the CopyDone in the same write.  Returns the connection, its
# session id and the pid of its backend.
sub fail_copy
{
	my ($name) = @_;
	my ($sock, $login) =
	  wire_connect($node, $user, application_name => 'np_copy_fail');
	my $pid = wire_backend_pid($sock);

	defined syswrite($sock,
			wire_query('COPY copy_target FROM STDIN')
		  . wire_msg('d', "1\n")
		  . wire_msg('d', "x\n")
		  . wire_msg('d', "3\n")
		  . wire_msg('c', ''))
	  or die "could not send: $!";
	like(
		wire_reply($sock)->{error},
		qr/invalid input syntax for type integer/,
		"$name: error");
	return ($sock, $login->{pid}, $pid);
}

# The error of the next reply on $sock, or 'no reply' or 'connection lost'.
sub reply_error
{
	my ($sock) = @_;

	return 'no reply'
	  unless IO::Select->new($sock)->can_read($timeout);
	my $res = eval { wire_reply($sock) };
	return $res ? $res->{error} // 'no error' : 'connection lost';
}

# Waits until the dispatcher has run a whole scan for backends to free.  The
# second scan from now is skipped and counted, so the first one ran in full.
sub wait_scan
{
	fault(q['polar_np_free_answered_backends', 'skip', '', '', 2, 2, 0]);
	wait_fault('polar_np_free_answered_backends', 1);
	fault(q['polar_np_free_answered_backends', 'reset']);
	return;
}

my $holder = wire_connect($node, $user, application_name => 'np_copy_fail');
wire_exchange($holder, wire_query('BEGIN'));
my $held = wire_backend_pid($holder);

my ($loader, $loader_sid);
($loader, $loader_sid, $backend) = fail_copy('failed copy');
isnt($backend, $held, 'failed copy: the loader has the other backend');

my ($third, $pid) = copy_fail_client();
is($pid, $backend, 'failed copy: the backend serves the pool again');

# COPY data that arrives later needs no backend.  While the third client
# holds the backend, the loader sends more and closes.  Its end of file is
# read only if it does not wait for a backend.
SKIP:
{
	skip 'no third client', 1 unless $third;

	wire_exchange($third, wire_query('BEGIN'));
	defined syswrite($loader, wire_msg('d', "4\n") . wire_msg('c', ''))
	  or die "could not send: $!";
	shutdown($loader, 1) or die "could not shut down: $!";
	is( $np->wait_for_in_session(
			$watch,
			"SELECT count(*) FROM pg_stat_activity WHERE pid = $loader_sid",
			'0'),
		'0',
		'failed copy: late data waits for no backend');
	wire_exchange($third, wire_query('COMMIT'));
}

# A terminate kills the backend if it has not read the rest of the data.  It
# may still read it and save its read count before it exits, and must still
# stay bound to the loader: its FATAL is for the loader, not for a client that
# waits for a backend.  Stop it before it saves the count for the CopyDone,
# and as it exits, while the dispatcher scans for backends to free.
my ($waiting) = copy_fail_client();
fault(q['polar_np_copy_data_ignored', 'suspend', '', '', 2, 2, 0]);
my ($killed, $killed_sid) = fail_copy('killed');
wait_fault('polar_np_copy_data_ignored', 1);

defined syswrite($waiting, wire_query("SELECT $backend_pid_sql"))
  or die "could not send: $!";
is( $np->wait_for_in_session(
		$watch, 'SELECT n_pending_clients FROM polar_stat_dispatcher', '1'),
	'1',
	'killed: another client waits for a backend');

fault(q['polar_proc_die_processing', 'suspend', '', '', 1, 1, 0]);
$watch->query_safe("SELECT pg_terminate_backend($killed_sid)");
wait_scan();
fault(q['polar_np_copy_data_ignored', 'reset']);
wait_fault('polar_proc_die_processing', 1);
wait_scan();
fault(q['polar_proc_die_processing', 'reset']);

like(
	reply_error($killed),
	qr/terminating connection due to administrator command/,
	'killed: the loader gets the FATAL');

wire_exchange($holder, wire_query('COMMIT'));
my $rows = reply_rows($waiting);
my $got = ref $rows ? join(',', @$rows) : $rows;
like($got, qr/^\d+$/, 'killed: the waiting client is answered');
isnt($got, $backend, 'killed: by another backend');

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
foreach my $sock ($c, $c2, $loader, $holder, $third, $waiting, $killed)
{
	close($sock) if $sock;
}
$node->stop;

done_testing();
