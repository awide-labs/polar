# Native Pooler: a session's pid is its session id.  pg_backend_pid(), its
# row in pg_stat_activity and everything that takes or shows a pid agree on
# it, and it does not change when the session moves to another backend.
#
#   1. under 'fifo', a session that moved keeps its pid, is listed once with
#      it, and keeps its application_name once its backend has left it;
#   2. a session waiting for a lock: its wait event, pg_blocking_pids() and
#      pg_cancel_backend() all take the session's pid;
#   3. Ctrl-C, which sends the pid the client was told, cancels a statement;
#   4. pg_terminate_backend() ends an idle session and a running one;
#   5. pg_log_backend_memory_contexts() reaches a running session and refuses
#      an idle one;
#   6. a notification names its sender by the sender's pid;
#   7. two clients taking turns on one backend have a pid and a row each;
#   8. under 'disposable', ten statements on ten backends keep one row, one
#      pid and one backend_start, and pg_locks joins the row on pid;
#   9. a client of a dedicated database is listed, on an ordinary backend in
#      a slot a pooled backend has left;
#  10. log_lock_waits names a waiting session and its blocker by their pids,
#      and a session held as it moves to a new backend shows neither the wait
#      nor the blockers of the backend it left;
#  11. a signal permitted for a session does not reach a later one in its
#      slot;
#  12. pg_terminate_backend() waits for the session it signalled while that
#      session runs, and not for a later one in its slot.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_stat_activity_pid');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 8,
		extra => q{polar_np_dedicated_dbuser_names = 'd1/*'}));
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE d1');

my $np = PolarNativePooler->new($node);

# A session is found by its application_name, so that a wrong pid cannot hide
# its row.
sub named_session
{
	my ($name) = @_;
	my $session = $np->psql_session;

	$session->query_safe("SET application_name = '$name'");
	return $session;
}

sub session_pid
{
	my ($session) = @_;

	return $session->query_safe('SELECT pg_backend_pid()');
}

# Reconnect a new session until it gets $pid, the id of a session that has
# ended.  New sessions take the free slots in turn.  Returns the session and
# the last pid it got.
sub take_slot
{
	my ($pid) = @_;
	my $session = $np->psql_session;
	my $got = '';

	foreach (1 .. 2 * $node->safe_psql('postgres', 'SHOW max_connections'))
	{
		$got = $session->query_safe("\\c\nSELECT pg_backend_pid()");
		last if $got eq $pid;
	}
	return ($session, $got);
}

# Read in one statement: pg_backend_pid(), the pid and backend_start of each
# row named $name, how many rows have pg_backend_pid() and how many client
# backends are listed.
sub sample
{
	my ($session, $name) = @_;
	my %s;
	my $out = $session->query_safe(
		qq{SELECT pg_backend_pid(), $backend_pid_sql,
       (SELECT string_agg(pid::text, ' ') FROM pg_stat_activity
         WHERE application_name = '$name'),
       (SELECT string_agg(backend_start::text, ' ') FROM pg_stat_activity
         WHERE application_name = '$name'),
       (SELECT count(*) FROM pg_stat_activity WHERE pid = pg_backend_pid()),
       (SELECT count(*) FROM pg_stat_activity
         WHERE backend_type = 'client backend')});

	@s{qw(pid backend row_pids starts by_pid clients)} = split /\|/, $out;
	return \%s;
}

# 1. c2 holds the backend c1 started on, so c1 moves to a new one.
my $c1 = named_session('c1');
my $first = backend_pid($c1);
my $c1_pid = session_pid($c1);
my $c2 = named_session('c2');

$c2->query_safe('BEGIN');
is(backend_pid($c2), $first, 'fifo: c2 holds the backend c1 started on');

my $s = sample($c1, 'c1');
isnt($s->{backend}, $first, 'fifo: c1 moved to another backend');
is($s->{pid}, $c1_pid, 'fifo: and kept its pid');
is($s->{row_pids}, $c1_pid, "fifo: c1's row has it");
is($s->{by_pid}, '1', 'fifo: one row has it');
is($s->{clients}, '2', 'fifo: one row per client');
is( $c1->query_safe(
		'SELECT count(*) FROM pg_stat_get_activity(pg_backend_pid())'),
	'1',
	'fifo: pg_stat_get_activity() finds the row by it');

my $idle = $c2->query_safe(
	q{SELECT count(*) FROM pg_stat_activity WHERE application_name = 'c1'});
is($idle, '1', 'fifo: idle c1 keeps its application_name');

$c2->query_safe('COMMIT');
$c1->quit;
$c2->quit;

# 2. The waiter's statement runs, blocked, on whichever backend it got.
my $observer = $np->psql_session;
my $holder = named_session('holder');
my $waiter = named_session('waiter');
my $holder_pid = session_pid($holder);
my $waiter_pid = session_pid($waiter);

$holder->query_safe('BEGIN');
$holder->query_safe('SELECT pg_advisory_xact_lock(15)');
$waiter->query_until(qr/waiting/,
	"\\echo waiting\nSELECT pg_advisory_xact_lock(15);\n");
$np->wait_for(
	q{SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted},
	'1');

my $wait_event = $observer->query_safe(
	"SELECT wait_event_type FROM pg_stat_activity WHERE pid = $waiter_pid");
is($wait_event, 'Lock', 'lock wait: the waiting session shows the wait');
is($observer->query_safe("SELECT pg_blocking_pids($waiter_pid)"),
	"{$holder_pid}", 'lock wait: pg_blocking_pids() names the holder');
is($observer->query_safe("SELECT pg_cancel_backend($waiter_pid)"),
	't', 'lock wait: pg_cancel_backend() accepts the pid');

$holder->query_safe('COMMIT');
$waiter->query('SELECT 1');
like(
	$waiter->{stderr},
	qr/canceling statement due to user request/,
	'lock wait: and cancels the waiting statement');
$waiter->{stderr} = '';
$holder->quit;
$waiter->quit;

# 3. A cancel request carries the pid and key the client got at connection.
#    psql running a script exits after Ctrl-C.  The sleep is short, so that a
#    build that drops the request fails here rather than timing out.
my $sleeper = named_session('sleeper');

$sleeper->query_until(qr/sleeping/,
	"\\echo sleeping\nSELECT pg_sleep(10);\n");
$np->wait_for(
	q{SELECT count(*) FROM pg_stat_activity
	  WHERE application_name = 'sleeper' AND query LIKE 'SELECT pg_sleep%'},
	'1');
$sleeper->{run}->signal('INT');
$sleeper->{run}->finish;
like(
	$sleeper->{stderr},
	qr/canceling statement due to user request/,
	'Ctrl-C cancels the statement');

# 4. An idle session is closed by its dispatcher, a running one is ended by
#    its backend.  Both are signalled from d1, whose backend is not pooled,
#    so that an unfixed build cannot end the caller instead.
my $killer = $np->psql_session(dbname => 'd1');
my $victim = named_session('victim');
my $victim_pid = session_pid($victim);

is($killer->query_safe("SELECT pg_terminate_backend($victim_pid, 30000)"),
	't', 'pg_terminate_backend() ends an idle session');
is( $killer->query_safe(
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE application_name = 'victim'}),
	'0',
	'its row is gone');
eval { $victim->quit };

# The sleep is short, so that a build that cannot end it fails here rather
# than timing out.
my $runner = named_session('runner');
my $runner_pid = session_pid($runner);

$runner->query_until(qr/running/, "\\echo running\nSELECT pg_sleep(10);\n");
$np->wait_for(
	q{SELECT count(*) FROM pg_stat_activity
	  WHERE application_name = 'runner' AND query LIKE 'SELECT pg_sleep%'},
	'1');
is($killer->query_safe("SELECT pg_terminate_backend($runner_pid, 30000)"),
	't', 'pg_terminate_backend() ends a running session');
is( $killer->query_safe(
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE application_name = 'runner'}),
	'0',
	'its row is gone');
$runner->{run}->finish;
like(
	$runner->{stderr},
	qr/terminating connection due to administrator command/,
	'its client is told why');
$killer->quit;

# 5.
my $logger = named_session('logger');
my $sleepy = named_session('sleepy');
my $sleepy_pid = session_pid($sleepy);

my $own = $logger->query_safe(
	'SELECT pg_log_backend_memory_contexts(pg_backend_pid())');
is($own, 't', 'memory contexts: logged for the running session');

my ($logged) =
  $logger->query("SELECT pg_log_backend_memory_contexts($sleepy_pid)");
is($logged, 'f', 'memory contexts: not for an idle one');
like(
	$logger->{stderr},
	qr/is a session that no backend is running/,
	'memory contexts: and the caller is told why');
$logger->{stderr} = '';
$logger->quit;
$sleepy->quit;

# 6. LISTEN dedicates the listener; the sender stays pooled.
my $listener = named_session('listener');
my $sender = named_session('sender');
my $sender_pid = session_pid($sender);

$listener->query_safe('LISTEN np_pid');
$sender->query_safe('NOTIFY np_pid');

my $note = '';
foreach my $i (1 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
{
	$note = $listener->query_safe('SELECT 1');
	last if $note =~ /Asynchronous notification/;
	usleep(100_000);
}
like(
	$note,
	qr/received from server process with PID \Q$sender_pid\E\./,
	'NOTIFY names the sending session');
$listener->quit;
$sender->quit;
$observer->quit;

# 7. One backend for the pool, so a and b take turns on it.
$node->append_conf('postgresql.conf', 'polar_np_backend_max_count = 1');
$node->restart;

my $ta = named_session('ta');
my $tb = named_session('tb');

is(backend_pid($ta), backend_pid($tb), 'one backend: ta and tb share it');
isnt(session_pid($ta), session_pid($tb),
	'one backend: ta and tb have a pid each');
is( $tb->query_safe(
		'SELECT count(*) FROM pg_stat_activity WHERE pid = pg_backend_pid()'),
	'1',
	'one backend: one row has the pid of tb');
$ta->quit;
$tb->quit;

# 8. 'disposable' moves the session after every statement.
$node->append_conf(
	'postgresql.conf', q{
polar_np_backend_max_count = 8
polar_np_session_schedule_policy = 'disposable'
});
$node->restart;

my $statements = 10;
my $session = named_session('np');
my @samples = map { sample($session, 'np') } 1 .. $statements;

my %backends = map { $_->{backend} => 1 } @samples;
my %pids = map { $_->{pid} => 1 } @samples;
cmp_ok(scalar(keys %backends), '>', 1, 'disposable: the session moved');
is(scalar(keys %pids), 1, 'disposable: its pid did not change');
is(scalar(grep { $_->{row_pids} eq $_->{pid} } @samples),
	$statements, 'disposable: its one row has its pid');
is(scalar(grep { $_->{by_pid} eq '1' } @samples),
	$statements, 'disposable: one row has its pid');
is(scalar(grep { $_->{clients} eq '1' } @samples),
	$statements, 'disposable: one client backend row');

my %starts = map { $_->{starts} => 1 } @samples;
is(scalar(keys %starts), 1, 'disposable: backend_start does not change');

# The transaction keeps the session on one backend until COMMIT.
$session->query_safe('BEGIN');
$session->query_safe('SELECT pg_advisory_xact_lock(1)');
my $joined = $session->query_safe(
	q{SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
	  WHERE l.locktype = 'advisory' AND a.application_name = 'np'});
$session->query_safe('COMMIT');
is($joined, '1', 'pg_locks joins the row on pid');

$session->quit;

# 9. The pooled backends above leave their slots hidden.
my $d1 = $np->psql_session(dbname => 'd1');
my $listed = $d1->query_safe(
	'SELECT count(*) FROM pg_stat_activity WHERE pid = pg_backend_pid()');
is($listed, '1', 'dedicated database: its backend is listed');
$d1->quit;

# 10. The mover last ran on a backend that now runs a statement blocked on a
#     lock, with log_lock_waits on.  The fault holds the mover's new backend
#     just after the session is marked active there.
SKIP:
{
	skip 'no fault injector', 3
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	$node->append_conf('postgresql.conf',
		q{polar_np_session_schedule_policy = 'fifo'});
	$node->restart;

	# An ordinary backend, so the fault cannot hold the observer.
	my $watch = $np->psql_session(dbname => 'd1');
	$watch->query_safe('CREATE EXTENSION faultinjector');

	my $locker = named_session('locker');
	my $locker_pid = session_pid($locker);
	$locker->query_safe('BEGIN');
	$locker->query_safe('SELECT pg_advisory_xact_lock(10)');

	my $mover = named_session('mover');
	my $mover_pid = session_pid($mover);
	my $left = backend_pid($mover);
	my ($blocked, @idle) = $np->hold_backend($left);
	die "no client holds backend $left" unless backend_pid($blocked) eq $left;
	my $blocked_pid = session_pid($blocked);

	$blocked->query_safe(
		q{SET log_lock_waits = on; SET deadlock_timeout = '10ms'});
	$blocked->query_until(qr/waiting/,
		"\\echo waiting\nSELECT pg_advisory_xact_lock(10);\n");
	$np->wait_for_in_session(
		$watch,
		q{SELECT count(*) FROM pg_locks
		  WHERE locktype = 'advisory' AND NOT granted},
		'1');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_activated', 'suspend')]);
	$mover->query_until(qr/moving/, "\\echo moving\nSELECT 1;\n");
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_np_session_activated', 1)]
	);

	my ($wait, $blockers) = split /\|/, $watch->query_safe(
		"SELECT wait_event_type, pg_blocking_pids($mover_pid)
		   FROM pg_stat_activity WHERE pid = $mover_pid");
	is($blockers, '{}', 'moving session: no blocker of the backend it left');
	isnt($wait, 'Lock', 'moving session: nor its wait');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_activated', 'reset')]);
	$locker->query_safe('COMMIT');
	$_->quit foreach ($locker, $mover, $blocked, @idle, $watch);

	# After the sessions quit, as an unfixed build makes it poll until the
	# timeout.  A waiter that is woken logs the wait again.
	my $lock_wait_re = qr/process \Q$blocked_pid\E still waiting .*\n.*/
	  . qr/holding the lock: \Q$locker_pid\E\. Wait queue: \Q$blocked_pid\E\./;
	cmp_ok($np->wait_log_count($lock_wait_re, 1),
		'>=', 1, 'log_lock_waits: waiter and holder named by their pids');
}

# 11. The caller is held after the permission check while a superuser's
#     session takes the slot of the one it may signal.
SKIP:
{
	skip 'no fault injector', 3
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	# Section 10 created faultinjector in d1.
	my $watch = $np->psql_session(dbname => 'd1');
	$node->safe_psql('postgres', 'CREATE ROLE np_user LOGIN');

	my $target = $np->psql_session(extra_params => [ '-U', 'np_user' ]);
	my $target_pid = session_pid($target);
	my $caller = $np->psql_session(extra_params => [ '-U', 'np_user' ]);

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_signal_permitted', 'suspend')]
	);
	$caller->query_until(qr/signalling/,
		"\\echo signalling\nSELECT pg_terminate_backend($target_pid, 30000);\n"
	);
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_np_session_signal_permitted', 1)]
	);

	$target->quit;
	$np->wait_for_in_session($watch,
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $target_pid", '0');

	my ($newcomer, $pid) = take_slot($target_pid);
	is($pid, $target_pid, 'slot reuse: a superuser session took the slot');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_signal_permitted', 'reset')]);
	pump_until(
		$caller->{run}, $caller->{timeout},
		\$caller->{stdout}, qr/^[tf]$/m);
	is($caller->{stdout}, "f\n", 'slot reuse: the signal is refused');
	is( $watch->query_safe(
			"SELECT count(*) FROM pg_stat_activity WHERE pid = $target_pid"),
		'1',
		'slot reuse: the superuser session is still there');

	$caller->quit;
	$watch->quit;
	eval { $newcomer->quit };
}

# 12. The target's backend is stopped in a statement, so its SIGTERM waits
#     and the caller polls for it.  The fault holds the caller in its poll
#     while the target ends and a new session takes the slot.
SKIP:
{
	skip 'no fault injector', 3
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $watch = $np->psql_session(dbname => 'd1');
	my $target = named_session('target');
	my $target_pid = session_pid($target);
	my $caller = $np->psql_session(dbname => 'd1');
	my $caller_pid = $caller->query_safe('SELECT pg_backend_pid()');

	$target->query_until(qr/running/,
		"\\echo running\nSELECT pg_sleep(600);\n");
	$np->wait_for_in_session(
		$watch,
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE application_name = 'target' AND query LIKE 'SELECT pg_sleep%'},
		'1');
	my $backend = $watch->query_safe(
		q{SELECT pid FROM pg_stat_get_activity(-2)
		  WHERE application_name = 'target' AND state = 'active'});
	die "no backend for target" unless $backend =~ /^[1-9]\d*$/;
	kill 'STOP', $backend;

	$caller->query_until(qr/terminating/,
		"\\echo terminating\nSELECT pg_terminate_backend($target_pid, 30000);\n"
	);
	is( $np->wait_for_in_session(
			$watch,
			"SELECT wait_event FROM pg_stat_activity WHERE pid = $caller_pid",
			'BackendTermination'),
		'BackendTermination',
		'terminate wait: waits while its session runs');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_terminate_wait', 'suspend')]);
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_np_terminate_wait', 1)]);
	kill 'CONT', $backend;
	$np->wait_for_in_session($watch,
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $target_pid", '0');

	my ($newcomer, $pid) = take_slot($target_pid);
	is($pid, $target_pid, 'terminate wait: a new session took the slot');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_terminate_wait', 'reset')]);
	pump_until(
		$caller->{run}, $caller->{timeout},
		\$caller->{stdout}, qr/^[tf]$/m);
	is($caller->{stdout}, "t\n",
		'terminate wait: ends with the session it signalled');

	eval { $target->quit };
	$caller->quit;
	$watch->quit;
	$newcomer->quit;
}

$np->assert_clean_log;

$node->stop;

done_testing();
