# Native Pooler: when a dispatcher stops, it must not free a session while a
# backend still uses it.  Before the fix, the dispatcher freed all sessions at
# once.  A backend that ran a statement or a login in a session then crashed
# with SIGSEGV when it aborted its transaction.
#   1. A statement.  The test stops the backend with SIGSTOP, runs
#      pg_ctl stop -m fast, and checks that the dispatcher waits.
#   2. A login that waits for the client in the SASL exchange.  The backend
#      is stopped in the same way.
#   3. The same login, but the backend is not stopped.
#   4. A statement whose client does not read the result.  The backend is
#      stopped in the same way.
#   5. An idle client.
#   6. kill -TERM of the dispatcher while a statement runs.  The server stays
#      up, and the new dispatcher starts with zero counts.
#   7. kill -TERM of one of two dispatchers while a statement runs.  New
#      clients go to the other dispatcher, and to the new one after the
#      restart.
#   8. kill -TERM of the dispatcher while a client has sent no startup packet.
#      The session slot of this client is released.
#   9. A login on a backend that was idle when the shutdown started.  The
#      backend is stopped in the same way.  The client gets one error.
#  10. kill -TERM of the dispatcher while a client does not read its result.
#      The new dispatcher does not count the old client and backend.
#  11. An idle backend that is blocked in a write to its client.  It does not
#      run its exit inside the signal handler.
#  12. Clients in other states: a dedicated backend, an open transaction,
#      COPY FROM STDIN, waiting for a backend.  Each gets one error, at a
#      fast shutdown and at kill -TERM of the dispatcher.
#  13. kill -TERM of the dispatcher while a login waits for a backend that
#      is still starting.  The dispatcher learns the pid of a backend only at
#      the end of its start.  So it ends the backend after that.
#  14. The backend of case 11, held by a fault right after its first
#      SIGTERM.  A second SIGTERM comes from the test, and for another such
#      backend from the dispatcher.  Neither makes the backend run its exit
#      inside the signal handler.
#  15. kill -TERM of the dispatcher while a message of its own to a client is
#      half written, because the client's socket is full: the FATAL of a
#      terminated client, and the error of a backend that failed to start.
#      A fault stands in for the full socket.  The client gets the whole
#      message, and nothing else.
#  16. kill -TERM of the dispatcher while a client does not read its result,
#      and a fault holds its backend at the end of its exit.  The PGPROC of
#      the backend is free then, but its exit is not marked done.  The
#      dispatcher waits for the mark.  The backend is pooled, then dedicated.
#  17. A backend that calls exit() itself.  Its exit callbacks run from an
#      atexit callback, and proc_exit() does not run.  The backend still
#      marks its exit done, so the dispatcher lets it go.

use strict;
use warnings;
use IO::Select;
use IO::Socket::INET;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $timeout = $PostgreSQL::Test::Utils::timeout_default;
my $fatal = 'terminating connection due to administrator command';
my $sleep = 'SELECT pg_sleep(600)';

# One backend per pool, or "backends" of them.  Clients of database d_obs get
# ordinary backends.  The observers use this database.  Role app logs in over
# TCP on an md5 line, and its password is a SCRAM secret.  So its login waits
# for the client in the SASL exchange.  "extra" is one more setting.
sub np_node
{
	my ($name, %opt) = @_;
	my $node = PostgreSQL::Test::Cluster->new($name);
	my $extra = "polar_np_dedicated_dbuser_names = 'd_obs/*'\n"
	  . "listen_addresses = '127.0.0.1'";

	$extra .= "\n$opt{extra}" if defined $opt{extra};
	$node->polar_init_primary;
	$node->append_conf('postgresql.conf',
		np_conf(backend_max_count => $opt{backends} // 1, extra => $extra));
	my $hba = $node->data_dir . '/pg_hba.conf';
	my $lines = slurp_file($hba);
	open(my $fh, '>', $hba) or die "could not write $hba: $!";
	print $fh "host all app 127.0.0.1/32 md5\n$lines";
	close($fh);
	$node->start;
	$node->safe_psql('postgres', 'CREATE DATABASE d_obs');
	$node->safe_psql('postgres', "CREATE ROLE app LOGIN PASSWORD 'secret'");
	return $node;
}

# The first capture of $pattern in the node's logs.  The collector writes a
# line a bit late, so poll.
sub log_capture
{
	my ($node, $pattern) = @_;

	foreach (1 .. 10 * $timeout)
	{
		foreach
		  my $file ($node->logfile, sort glob($node->data_dir . '/log/*.log'))
		{
			next unless -f $file;
			return $1 if slurp_file($file) =~ $pattern;
		}
		usleep(100_000);
	}
	return undef;
}

sub exits_within
{
	my ($pid, $secs) = @_;

	foreach (1 .. 10 * $secs)
	{
		return 1 unless kill(0, $pid);
		usleep(100_000);
	}
	return 0;
}

# Waits until the backend that runs pooled statement $sql waits on $event.
# Returns its pid.  A backend that is only "active" can be reading a catalog
# page.  SIGSTOP would then block all other readers of this page.
sub running_backend
{
	my ($obs, $sql, $event) = @_;

	foreach (1 .. 10 * $timeout)
	{
		my $pid =
		  $obs->query_safe("SELECT pid FROM pg_stat_get_activity(-2) "
			  . "WHERE state = 'active' AND query = '$sql' "
			  . "AND wait_event = '$event'");
		chomp $pid;
		return $pid if $pid ne '';
		usleep(100_000);
	}
	return undef;
}

# Reads one message.  Returns its type and body, or nothing at end of file.
sub read_msg
{
	my ($sock) = @_;
	my $sel = IO::Select->new($sock);
	my $buf = '';
	my $len = 5;

	while (length($buf) < $len)
	{
		return () unless $sel->can_read($timeout);
		sysread($sock, $buf, $len - length($buf), length($buf)) or return ();
		$len = 1 + unpack('N', substr($buf, 1, 4)) if length($buf) == 5;
	}
	return (substr($buf, 0, 1), substr($buf, 5));
}

# Starts a login as app.  Returns the socket and the code of the server's
# first authentication request.
sub start_login
{
	my ($node) = @_;
	my $sock = IO::Socket::INET->new(
		PeerAddr => '127.0.0.1',
		PeerPort => $node->port,
		Proto => 'tcp') or die "could not connect: $!";
	my $packet = pack('N', 3 << 16) . "user\0app\0database\0postgres\0\0";

	defined syswrite($sock, pack('N', length($packet) + 4) . $packet)
	  or die "could not send: $!";
	my ($type, $body) = read_msg($sock);
	return ($sock, (defined $type && $type eq 'R') ? unpack('N', $body) : -1);
}

# The error that closes the connection, or undef at end of file.
sub closing_error
{
	my ($sock) = @_;
	my $res = eval { wire_reply($sock) };

	return $res ? $res->{error} : undef;
}

# The SQLSTATE of each ErrorResponse up to the end of file.
sub error_codes
{
	my ($sock) = @_;
	my @codes;

	while (my ($type, $body) = read_msg($sock))
	{
		next unless $type eq 'E';
		my %field = $body =~ /(.)([^\0]*)\0/g;
		push @codes, $field{C};
	}
	return @codes;
}

# Sends the startup packet of wire_login() and does not wait for the answer.
sub send_startup
{
	my ($node, $user, %startup) = @_;
	my $sock = wire_open($node);

	$startup{database} //= 'postgres';
	my $packet =
		pack('N', 3 << 16)
	  . "user\0$user\0"
	  . join('', map { "$_\0$startup{$_}\0" } sort keys %startup) . "\0";
	defined syswrite($sock, pack('N', length($packet) + 4) . $packet)
	  or die "could not send: $!";
	return $sock;
}

# pg_ctl stop -m fast.  Cluster's stop() bails out if the shutdown is not
# clean, and this test checks exactly that.
sub fast_stop
{
	my ($node) = @_;

	system_log('pg_ctl', '-D', $node->data_dir, '-m', 'fast', 'stop');
	$node->_update_pid(-1);
	return;
}

# Stops backend $pid with SIGSTOP and runs pg_ctl stop -m fast.  Waits until
# dispatcher $dpid logs that it waits for its backends, or exits.  Either
# happens within a second.  Then continues the backend.
sub stop_held
{
	my ($node, $pid, $dpid, $case) = @_;
	my $np = PolarNativePooler->new($node);
	my $waits = 0;

	kill 'STOP', $pid;
	system_log('pg_ctl', '-D', $node->data_dir, '-m', 'fast', '-W', 'stop');
	foreach (1 .. 10 * $timeout)
	{
		$waits = $np->log_count(
			qr/dispatcher 0 is waiting for \d+ backends? to exit/);
		last if $waits || !kill(0, $dpid);
		usleep(100_000);
	}
	ok($waits && kill(0, $dpid),
		"$case: the dispatcher waits for the backend");
	kill 'CONT', $pid;

	ok(exits_within($node->{_pid}, $timeout), "$case: the postmaster exited");
	$node->_update_pid(-1);
	return;
}

# Checks that the shutdown was clean.  Then restarts the node and stops it
# cleanly.  The teardown runs pg_checksums, which refuses a data directory
# after a crash.
sub check_shutdown
{
	my ($node, $case) = @_;
	my $np = PolarNativePooler->new($node);

	is($np->log_count(qr/was terminated by signal/),
		0, "$case: no process was killed by a signal");
	is($np->log_count(qr/abnormal database system shutdown/),
		0, "$case: the shutdown was not abnormal");
	cmp_ok($np->log_count(qr/LOG:  shutting down$/m),
		'>', 0, "$case: the shutdown checkpoint ran");
	$node->start;
	$node->stop;
	return;
}

# Clients in the states that the other cases do not have, by state.  The pool
# needs three backends: all of them are taken then.
sub other_states
{
	my ($node, $user, $obs) = @_;
	my $np = PolarNativePooler->new($node);
	my %c;

	$node->safe_psql('postgres', 'CREATE TABLE t (i int)');

	# A login needs a backend too, so all log in first.
	$c{$_} = wire_connect($node, $user)
	  foreach qw(idle dedicated in_xact copy pending);
	wire_exchange($c{idle}, wire_query('SELECT 1'));
	wire_exchange($c{dedicated}, wire_query('CREATE TEMP TABLE tt (i int)'));
	wire_exchange($c{in_xact}, wire_query('BEGIN'));
	wire_exchange($c{in_xact}, wire_query('INSERT INTO t VALUES (1)'));
	defined syswrite($c{copy}, wire_query('COPY t FROM STDIN'))
	  or die "could not send: $!";
	running_backend($obs, 'COPY t FROM STDIN', 'ClientRead')
	  // die 'COPY did not start';
	defined syswrite($c{pending}, wire_query('SELECT 2'))
	  or die "could not send: $!";
	$np->wait_for_in_session($obs,
		'SELECT n_pending_clients FROM polar_stat_dispatcher WHERE id = 0',
		'1') eq '1'
	  or die 'no client waits for a backend';
	return %c;
}

# Checks that each client gets the FATAL error once.  Closes the clients.
sub told_once
{
	my ($clients, $case) = @_;

	foreach my $state (sort keys %$clients)
	{
		is_deeply([ error_codes($clients->{$state}) ],
			['57P01'], "$case: $state client told why once");
		close($clients->{$state});
	}
	return;
}

# Makes the backend of $client wait for a command while it is blocked in a
# write.  LISTEN gives the client a backend of its own, and the client does
# not read the notifications.  Returns the pid of the backend.
sub block_idle_backend
{
	my ($node, $obs, $client, $case) = @_;
	my $np = PolarNativePooler->new($node);
	my $pid =
	  wire_exchange($client, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];

	wire_exchange($client, wire_query('LISTEN ch'));
	$node->safe_psql('postgres',
			"SELECT count(pg_notify('ch', repeat('x', 7000) || i)) "
		  . 'FROM generate_series(1, 2000) i');
	is( $np->wait_for_in_session(
			$obs,
			"SELECT state || ' ' || wait_event FROM pg_stat_get_activity(-2) "
			  . "WHERE pid = $pid",
			'idle ClientWrite'),
		'idle ClientWrite',
		"$case: the idle backend is blocked");
	return $pid;
}

# Checks where the exit of backend $pid ran.  The backtrace of its FATAL
# shows it.  The backend logs its disconnection after the backtrace.
sub check_exit_trace
{
	my ($node, $pid, $case) = @_;
	my $np = PolarNativePooler->new($node);
	my $frame = qr/\[$pid\] \S+ BACKTRACE:[^\n]*(?:\n\t[^\n]*)*?\n\t[^\n]*\b/;

	$np->wait_log_count(qr/\[$pid\] \S+ LOG:  disconnection/, 1);
  SKIP:
	{
		skip 'no backtrace in the log', 2
		  unless $np->log_count(qr/\[$pid\] \S+ BACKTRACE:/);
		is($np->log_count(qr/${frame}ProcessClientWriteInterrupt\+/),
			1, "$case: the backend exited from the write");
		is($np->log_count(qr/${frame}die\+/),
			0, "$case: the exit did not run in the signal handler");
	}
	return;
}

# Sets post_auth_delay in the configuration file.  Each backend that starts
# later sleeps this long in its start.  Waits until the postmaster has the
# new value.
sub set_start_delay
{
	my ($node, $secs) = @_;
	my $np = PolarNativePooler->new($node);

	$node->append_conf('postgresql.conf', "post_auth_delay = $secs");
	$node->reload;
	$np->wait_log_count(qr/parameter "post_auth_delay" changed to "$secs"/, 1)
	  or die 'the postmaster did not reload';
	return;
}

# Ends the start delay of backend $pid.  A signal cuts the sleep short, and
# this one does nothing else.  It is sent again and again, because the
# backend may not sleep yet.  Returns whether the backend exits.
sub wake_until_gone
{
	my ($pid) = @_;

	foreach (1 .. 10 * $timeout)
	{
		return 1 unless kill('USR1', $pid);
		usleep(100_000);
	}
	return 0;
}

# Whether dispatcher $dpid waits for a backend to mark its exit done.  It
# reaches fault $fault then.  If it does not wait, it exits within a second.
sub awaits_exit
{
	my ($obs, $dpid, $fault) = @_;
	my $hit = '';

	foreach (1 .. 10 * $timeout)
	{
		$hit = $obs->query_safe("SELECT inject_fault('$fault', 'status') "
			  . "LIKE '%num times hit:''1''%'");
		chomp $hit;
		last if $hit eq 't' || !kill(0, $dpid);
		usleep(100_000);
	}
	return $hit eq 't' && kill(0, $dpid);
}

my $dispatcher_re = qr/Start dispatcher process id:0, pid:(\d+)/;
my $app_backend_re =
  qr/\[(\d+)\] \S+ LOG:  connection authorized: user=app database=postgres/;

# 1. a statement
my $node = np_node('statement');
my $user = $node->safe_psql('postgres', 'SELECT current_user');
my $obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
my $client = wire_connect($node, $user);

defined syswrite($client, wire_query($sleep)) or die "could not send: $!";
my $backend = running_backend($obs, $sleep, 'PgSleep')
  // die 'statement did not run';
my $dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
$obs->quit;
stop_held($node, $backend, $dispatcher, 'statement');
is(closing_error($client), $fatal, 'statement: client told why');
close($client);
check_shutdown($node, 'statement');

# 2. a login, its backend stopped
$node = np_node('login');
my ($login, $code) = start_login($node);
is($code, 10, 'login: SASL exchange started');
$backend = log_capture($node, $app_backend_re) // die 'no login backend';
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
stop_held($node, $backend, $dispatcher, 'login');
is(closing_error($login), $fatal, 'login: client told why');
close($login);
check_shutdown($node, 'login');

# 3. a login, its backend not stopped
$node = np_node('login_free');
($login, $code) = start_login($node);
is($code, 10, 'login, not held: SASL exchange started');
fast_stop($node);
close($login);
check_shutdown($node, 'login, not held');

# 4. a statement whose client does not read its result
my $flood = 'SELECT repeat(chr(120), 1000) FROM generate_series(1, 100000)';

$node = np_node('unread');
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$client = wire_connect($node, $user);
defined syswrite($client, wire_query($flood)) or die "could not send: $!";
$backend = running_backend($obs, $flood, 'ClientWrite')
  // die 'statement did not block';
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
$obs->quit;
stop_held($node, $backend, $dispatcher, 'unread result');
close($client);
check_shutdown($node, 'unread result');

# 5. an idle client
$node = np_node('idle');
$client = wire_connect($node, $user);
is(wire_exchange($client, wire_query('SELECT 1'))->{rows}[0],
	'1', 'idle: statement ran');
fast_stop($node);
is(closing_error($client), $fatal, 'idle: client told why');
close($client);
check_shutdown($node, 'idle');

# 6. kill -TERM of the dispatcher
$node = np_node('sigterm');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$client = wire_connect($node, $user);
defined syswrite($client, wire_query($sleep)) or die "could not send: $!";
$backend = running_backend($obs, $sleep, 'PgSleep')
  // die 'statement did not run';
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';

kill 'TERM', $dispatcher;
is(closing_error($client), $fatal, 'kill -TERM: client told why');
close($client);
ok(exits_within($backend, $timeout), 'kill -TERM: backend exited');
ok(exits_within($dispatcher, $timeout), 'kill -TERM: dispatcher exited');
ok( defined log_capture(
		$node, qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/),
	'kill -TERM: new dispatcher started');
my $counts = $obs->query_safe(
	'SELECT n_clients, n_backends FROM polar_stat_dispatcher WHERE id = 0');
is($counts, '0|0', 'kill -TERM: new dispatcher counts no client or backend');
$client = wire_connect($node, $user);
is(wire_exchange($client, wire_query('SELECT 1'))->{rows}[0],
	'1', 'kill -TERM: new client served');
close($client);
$obs->quit;
fast_stop($node);
check_shutdown($node, 'kill -TERM');

# 7. kill -TERM of one of two dispatchers
$node = np_node(
	'two',
	backends => 4,
	extra => 'polar_np_dispatcher_count = 2');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
my $np = PolarNativePooler->new($node);
$obs = $np->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$client = wire_connect($node, $user);
defined syswrite($client, wire_query($sleep)) or die "could not send: $!";
$backend = running_backend($obs, $sleep, 'PgSleep')
  // die 'statement did not run';
$np->wait_for_in_session($obs,
	'SELECT sum(n_clients) FROM polar_stat_dispatcher', '1') eq '1'
  or die 'other clients are still counted';
my $id;
($id, $dispatcher) = split /\|/,
  $obs->query_safe(
	'SELECT id, pid FROM polar_stat_dispatcher WHERE n_clients = 1');
defined $dispatcher or die 'no dispatcher has the statement';

# The postmaster chooses the dispatcher with the least clients.  Each
# dispatcher gets two of these four clients.  The stopped one then closes its
# idle client and keeps one, so it has the least.
my @idle = map { scalar wire_connect($node, $user) } 1 .. 3;
kill 'STOP', $backend;
kill 'TERM', $dispatcher;
my $least =
	'SELECT d.n_clients < o.n_clients '
  . 'FROM polar_stat_dispatcher d, polar_stat_dispatcher o '
  . "WHERE d.id = $id AND o.id <> $id";
is($np->wait_for_in_session($obs, $least, 't'),
	't', 'two dispatchers: the stopped one has the least clients');
my $served = eval {
	my $new = wire_connect($node, $user);
	my $row = wire_exchange($new, wire_query('SELECT 1'))->{rows}[0];

	close($new);
	$row;
};
is($served, '1', 'two dispatchers: new client served while one stops')
  or diag $@;
ok(kill(0, $dispatcher), 'two dispatchers: the stopped one still waits');
kill 'CONT', $backend;
ok( exits_within($dispatcher, $timeout),
	'two dispatchers: the stopped one exited');
ok( defined log_capture(
		$node,
		qr/Start dispatcher process id:$id, pid:((?!$dispatcher\b)\d+)/),
	'two dispatchers: new dispatcher started');

# The new dispatcher has no clients, so it has the least.
push @idle, scalar wire_connect($node, $user);
is( $obs->query_safe(
		"SELECT n_clients FROM polar_stat_dispatcher WHERE id = $id"),
	'1',
	'two dispatchers: the new one gets clients');
close($_) foreach $client, @idle;
$obs->quit;
fast_stop($node);
check_shutdown($node, 'two dispatchers');

# 8. kill -TERM of the dispatcher, a client that has sent no startup packet
$node = np_node('silent');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$np = PolarNativePooler->new($node);
$obs = $np->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
($client, my $reply) = wire_connect($node, $user);
my $silent = wire_open($node);
is( $np->wait_for_in_session(
		$obs,
		'SELECT n_startup_clients FROM polar_stat_dispatcher WHERE id = 0',
		'1'),
	'1',
	'silent client: the dispatcher has it');
kill 'TERM', $dispatcher;
ok(exits_within($dispatcher, $timeout), 'silent client: dispatcher exited');
ok( defined log_capture(
		$node, qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/),
	'silent client: new dispatcher started');

# A dispatcher gives out its session slots in order, from the first one.  The
# silent client had the slot after $client.  So the last of these clients
# gets the slot of the silent client.
my $slots = $reply->{pid} - 10_000_000 + 1;
$served = 0;
foreach (1 .. $slots)
{
	my $row = eval {
		my $new = wire_connect($node, $user);
		my $res = wire_exchange($new, wire_query('SELECT 1'));

		close($new);
		$res->{rows}[0];
	};
	last unless defined $row && $row eq '1';
	$served++;
}
is($served, $slots, 'silent client: its session slot is free again');
close($silent);
close($client);
$obs->quit;
fast_stop($node);
check_shutdown($node, 'silent client');

# 9. a login on a backend that was idle when the shutdown started
$node = np_node('login_idle');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$np = PolarNativePooler->new($node);
$obs = $np->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$client = wire_connect($node, $user);
$backend =
  wire_exchange($client, wire_query("SELECT $backend_pid_sql"))->{rows}[0];
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
my $busy = 'SELECT n_backends - n_idle_backends FROM polar_stat_dispatcher '
  . 'WHERE id = 0';
$np->wait_for_in_session($obs, $busy, '0') eq '0'
  or die 'backend is not idle';

# The backend does not read the login, so it stays idle.
kill 'STOP', $backend;
$login = send_startup($node, $user);
is($np->wait_for_in_session($obs, $busy, '1'),
	'1', 'login, idle backend: the login has the backend');
$obs->quit;
stop_held($node, $backend, $dispatcher, 'login, idle backend');
is_deeply([ error_codes($login) ],
	['57P01'], 'login, idle backend: client told why once');
close($login);
close($client);
check_shutdown($node, 'login, idle backend');

# 10. kill -TERM of the dispatcher, a client that does not read its result.
# The dispatcher does not see this backend exit, and frees the client only
# in its cleanup.
$node = np_node('unread_sigterm');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$client = wire_connect($node, $user);
defined syswrite($client, wire_query($flood)) or die "could not send: $!";
$backend = running_backend($obs, $flood, 'ClientWrite')
  // die 'statement did not block';
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
kill 'TERM', $dispatcher;
ok(exits_within($backend, $timeout),
	'unread result, kill -TERM: backend exited');
ok(exits_within($dispatcher, $timeout),
	'unread result, kill -TERM: dispatcher exited');
ok( defined log_capture(
		$node, qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/),
	'unread result, kill -TERM: new dispatcher started');
close($client);
$served = eval {
	$client = wire_connect($node, $user);
	wire_exchange($client, wire_query('SELECT 1'))->{rows}[0];
};
is($served, '1', 'unread result, kill -TERM: new client served');
$counts = eval {
	$obs->query_safe('SELECT n_clients, n_backends '
		  . 'FROM polar_stat_dispatcher WHERE id = 0');
};
is($counts, '1|1',
	'unread result, kill -TERM: new dispatcher counts only the new client');
close($client);
$obs->quit;
fast_stop($node);
check_shutdown($node, 'unread result, kill -TERM');

# 11. an idle backend that is blocked in a write
$node = np_node('blocked_write', backends => 2);
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$client = wire_connect($node, $user);
$backend = block_idle_backend($node, $obs, $client, 'blocked write');
$obs->quit;
fast_stop($node);
check_exit_trace($node, $backend, 'blocked write');
close($client);
check_shutdown($node, 'blocked write');

# 12. clients in other states
$node = np_node('states', backends => 3);
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
my %clients = other_states($node, $user, $obs);
$obs->quit;
fast_stop($node);
told_once(\%clients, 'other states');
check_shutdown($node, 'other states');

# the same, kill -TERM of the dispatcher
$node = np_node('states_sigterm', backends => 3);
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
%clients = other_states($node, $user, $obs);
$obs->quit;
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
kill 'TERM', $dispatcher;
told_once(\%clients, 'other states, kill -TERM');
ok(exits_within($dispatcher, $timeout),
	'other states, kill -TERM: dispatcher exited');
ok( defined log_capture(
		$node, qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/),
	'other states, kill -TERM: new dispatcher started');
is(eval { $node->safe_psql('postgres', 'SELECT count(*) FROM t') },
	'0', 'other states, kill -TERM: open transactions rolled back');
fast_stop($node);
check_shutdown($node, 'other states, kill -TERM');

# 13. kill -TERM of the dispatcher, a login that waits for a backend that is
# still starting.  The pool of app has no backend yet.  The delay holds the
# new one in its start, so the dispatcher has no pid to signal.
$node = np_node('starting');
$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
$np = PolarNativePooler->new($node);
$obs = $np->psql_session(dbname => 'd_obs');
$obs->set_query_timer_restart;
$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';
set_start_delay($node, 600);
$login = send_startup($node, 'app');
$backend = log_capture($node, $app_backend_re) // die 'no starting backend';
is( $np->wait_for_in_session(
		$obs,
		'SELECT n_pending_clients FROM polar_stat_dispatcher WHERE id = 0',
		'1'),
	'1',
	'starting backend: the login waits for it');
$obs->quit;
kill 'TERM', $dispatcher;
is_deeply([ error_codes($login) ],
	['57P01'], 'starting backend: client told why once');
close($login);

# The reload sets the delay back for the processes that start later.  Its
# SIGHUP also ends the sleep of this backend.  Only the dispatcher sends
# SIGTERM here, and only when it has the pid.
set_start_delay($node, 0);
ok(wake_until_gone($backend), 'starting backend: backend exited');
is($np->wait_log_count(qr/\[$backend\] \S+ FATAL:  $fatal/, 1),
	1, 'starting backend: the dispatcher ended it after its start');
ok(exits_within($dispatcher, $timeout),
	'starting backend: dispatcher exited');
ok( defined log_capture(
		$node, qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/),
	'starting backend: new dispatcher started');
$served = eval {
	$client = wire_connect($node, $user);
	wire_exchange($client, wire_query('SELECT 1'))->{rows}[0];
};
is($served, '1', 'starting backend: new client served');
close($client);
fast_stop($node);
check_shutdown($node, 'starting backend');

# 14. the backend of case 11, held by a fault before it raises FATAL
SKIP:
{
	skip 'no fault injector', 13
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $fault = 'polar_proc_die_processing';

	$node = np_node('held', backends => 2);
	$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
	$obs->set_query_timer_restart;
	$obs->query_safe('CREATE EXTENSION faultinjector');
	$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';

	foreach my $sender ('test', 'dispatcher')
	{
		my $case = "held backend, SIGTERM from the $sender";

		$client = wire_connect($node, $user);
		$backend = block_idle_backend($node, $obs, $client, $case);
		$obs->query_safe(
			"SELECT inject_fault('$fault', 'suspend', '', '', 1, 1, 0)");
		kill 'TERM', $backend;
		$obs->query_safe("SELECT wait_until_triggered_fault('$fault', 1)");

		# The second SIGTERM.  The dispatcher sends it in its first drain
		# call, before it logs that it waits.  The backend runs the signal
		# handler before it can see that the fault is reset.
		if ($sender eq 'test')
		{
			kill 'TERM', $backend;
		}
		else
		{
			kill 'TERM', $dispatcher;
			ok( defined log_capture(
					$node,
					qr/(dispatcher 0 is waiting for \d+ backends? to exit)/),
				"$case: the dispatcher waits for the backend");
		}
		$obs->query_safe("SELECT inject_fault('$fault', 'reset')");
		ok(exits_within($backend, $timeout), "$case: backend exited");
		check_exit_trace($node, $backend, $case);
		close($client);
	}
	ok(exits_within($dispatcher, $timeout),
		'held backend: dispatcher exited');
	$obs->quit;
	fast_stop($node);
	check_shutdown($node, 'held backend');
}

# 15. a message of the dispatcher itself is half written when it stops.  The
# stopped backend of another client keeps the dispatcher waiting.
SKIP:
{
	skip 'no fault injector', 9
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $fault = 'polar_np_client_socket_full';
	my @messages = (
		[
			'FATAL of a terminated client',
			'57P01',
			sub {
				my ($sock, $key) = wire_connect($node, $user);

				$obs->query_safe("SELECT pg_terminate_backend($key->{pid})");
				return $sock;
			}
		],
		[
			'error of a failed backend start',
			'3D000',
			sub { return send_startup($node, $user, database => 'nosuch'); }
		]);

	$node = np_node('own_message', backends => 2);
	$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
	$obs->set_query_timer_restart;
	$obs->query_safe('CREATE EXTENSION faultinjector');
	$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';

	foreach my $message (@messages)
	{
		my ($what, $code, $send) = @$message;
		my $case = "own message, $what";

		$client = wire_connect($node, $user);
		defined syswrite($client, wire_query($sleep))
		  or die "could not send: $!";
		$backend = running_backend($obs, $sleep, 'PgSleep')
		  // die 'statement did not run';
		kill 'STOP', $backend;

		# From now on the dispatcher finds the socket full.
		$obs->query_safe("SELECT inject_fault_infinite('$fault', 'enable')");
		my $sock = $send->();
		$obs->query_safe("SELECT wait_until_triggered_fault('$fault', 1)");
		kill 'TERM', $dispatcher;
		ok( defined log_capture(
				$node, qr/\[$dispatcher\] LOG:  (dispatcher 0 is waiting)/),
			"$case: the dispatcher waits for the backend");
		$obs->query_safe("SELECT inject_fault('$fault', 'reset')");
		is_deeply([ error_codes($sock) ],
			[$code], "$case: client gets the message, and only it");
		close($sock);
		kill 'CONT', $backend;
		ok(exits_within($dispatcher, $timeout), "$case: dispatcher exited");
		close($client);
		$dispatcher =
		  log_capture($node,
			qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/)
		  // die 'no new dispatcher';
	}
	$obs->quit;
	fast_stop($node);
	check_shutdown($node, 'own message');
}

# 16. a backend that exits while its client does not read its result.  The
# dispatcher does not read this backend, so it does not see its end of file.
# A dedicated backend has closed its session by the time it is held.
SKIP:
{
	skip 'no fault injector', 9
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $held = 'polar_np_exit_callbacks_done';
	my $awaited = 'polar_np_exit_awaited';

	$node = np_node('exit_mark');
	$obs = PolarNativePooler->new($node)->psql_session(dbname => 'd_obs');
	$obs->set_query_timer_restart;
	$obs->query_safe('CREATE EXTENSION faultinjector');
	$dispatcher = log_capture($node, $dispatcher_re) // die 'no dispatcher';

	foreach my $kind ('pooled', 'dedicated')
	{
		my $case = "exit of a $kind backend";

		$client = wire_connect($node, $user);
		wire_exchange($client, wire_query('CREATE TEMP TABLE tt (i int)'))
		  if $kind eq 'dedicated';
		defined syswrite($client, wire_query($flood))
		  or die "could not send: $!";
		$backend = running_backend($obs, $flood, 'ClientWrite')
		  // die 'statement did not block';
		$obs->query_safe("SELECT inject_fault('$held', 'suspend')");
		$obs->query_safe("SELECT inject_fault('$awaited', 'skip')");
		kill 'TERM', $dispatcher;
		$obs->query_safe("SELECT wait_until_triggered_fault('$held', 1)");
		ok(awaits_exit($obs, $dispatcher, $awaited),
			"$case: the dispatcher waits until the exit is marked done");
		$obs->query_safe("SELECT inject_fault('$held', 'reset')");
		$obs->query_safe("SELECT inject_fault('$awaited', 'reset')");
		ok(exits_within($backend, $timeout), "$case: backend exited");
		ok(exits_within($dispatcher, $timeout), "$case: dispatcher exited");
		close($client);
		$dispatcher =
		  log_capture($node,
			qr/Start dispatcher process id:0, pid:((?!$dispatcher\b)\d+)/)
		  // die 'no new dispatcher';
	}
	$obs->quit;
	fast_stop($node);
	check_shutdown($node, 'exit mark');
}

# 17. a backend that calls exit() itself.  PL/Tcl is preloaded, so that its
# function does not make the pooled backend dedicated.  The dispatcher waits
# for the exit mark of a pooled backend that was in a session.
SKIP:
{
	skip 'no PL/Tcl', 6 unless ($ENV{with_tcl} // '') eq 'yes';

	$node =
	  np_node('direct_exit', extra => "shared_preload_libraries = 'pltcl'");
	$node->safe_psql('d_obs', 'CREATE EXTENSION polar_monitor');
	$node->safe_psql('postgres', 'CREATE EXTENSION pltclu');
	$node->safe_psql('postgres',
		q{CREATE FUNCTION exit_now() RETURNS void LANGUAGE pltclu AS 'exit 0'}
	);
	$np = PolarNativePooler->new($node);
	$obs = $np->psql_session(dbname => 'd_obs');
	$obs->set_query_timer_restart;
	$client = wire_connect($node, $user);
	$backend =
	  wire_exchange($client, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
	defined syswrite($client, wire_query('SELECT exit_now()'))
	  or die "could not send: $!";
	ok(exits_within($backend, $timeout), 'direct exit: backend exited');

	# The backend logs its disconnection last.
	$np->wait_log_count(qr/\[$backend\] \S+ LOG:  disconnection/, 1);
	is($np->log_count(qr/\[$backend\] \S+ LOG:  [^\n]*set dedicated/),
		0, 'direct exit: the backend was pooled');
	is($np->wait_for_in_session($obs, $busy, '0'),
		'0', 'direct exit: the dispatcher let the backend go');
	close($client);
	$obs->quit;
	fast_stop($node);
	check_shutdown($node, 'direct exit');
}

done_testing();
