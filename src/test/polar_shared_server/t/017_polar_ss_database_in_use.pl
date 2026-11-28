# Shared Server: a database is in use exactly while it has sessions,
# wherever they run.  DROP DATABASE and the commands with the same check
# count idle sessions, which are on no backend, and terminate only pooled
# backends that hold no session.  A pooled backend stays in its database
# after its client leaves, so a session not released with its client keeps
# DROP DATABASE failing with "being accessed by other users".
#
#   1-4. DROP DATABASE succeeds after an idle client quits, after a client
#        quits or is killed inside a transaction, and after a client with a
#        dedicated backend quits;
#   5. idle clients and one in a transaction block DROP DATABASE, ALTER
#      DATABASE ... RENAME and CREATE DATABASE ... TEMPLATE, the transaction
#      survives, and the DETAIL counts sessions;
#   6. DROP DATABASE ... WITH (FORCE) terminates an idle client;
#   7. FORCE fails over a superuser's client, which keeps being served;
#   8. FORCE terminates a client whose transaction ends after the sessions
#      were listed, which takes it off its backend;
#   9. a client that connects while FORCE runs finds no pooled backend, waits
#      for the database lock, and is refused once the database is gone;
#  10. FORCE checks the role of a session listed as soon as it starts;
#  11. FORCE leaves alone a session that took a listed one's slot;
#  12. a client of a database in polar_ss_dedicated_dbuser_names, in a
#      transaction, blocks DROP DATABASE;
#  13. pg_terminate_backend() of a session bound to a backend that has left
#      it, before or after the dispatcher has read its ReadyForQuery: the
#      FATAL follows the answer;
#  14. of one bound to a backend that has not switched to it yet: the
#      statement never runs and the client gets only the FATAL; the database
#      can then be dropped;
#  15. with Shared Server off but polar_enable_shm_aset on, an idle client
#      and one in a transaction block DROP DATABASE;
#  16. a new pooled backend exits before its dispatcher marks it pooled, and
#      an ordinary backend in a transaction that takes its PGPROC blocks
#      DROP DATABASE;
#  17. a FORCE that fails terminates no client, though the dispatcher gives
#      the next statement of one to an idle pooled backend while FORCE runs;
#  18. a client that connects once FORCE has the database lock, before its
#      checks, finds no pooled backend, waits for the lock, and is refused
#      once the database is gone;
#  19. a DROP DATABASE that found only an idle pooled backend leaves it alone
#      once the dispatcher has bound a client to it: the client is served and
#      the drop is refused;
#  20. a FORCE that fails leaves the pool as it found it: the backend a
#      superuser's transaction held stays and serves it, and so does an idle
#      one.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use IO::Select;
use IPC::Run;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('ss_db_in_use');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	ss_conf(
		backend_max_count => 2,
		extra => q{polar_ss_dedicated_dbuser_names = 'd_own/*'}));
# Its workers would wait for a held DROP's database lock, as a client does.
$node->append_conf('postgresql.conf', "autovacuum = off\n");
$node->start;

my $ss = PolarSharedServer->new($node);

# The error of a statement run from postgres, '' if it succeeded.
sub error_of
{
	my ($n, $sql, %opt) = @_;
	my $stderr = '';

	$n->psql('postgres', $sql, stderr => \$stderr, %opt);
	return $stderr;
}

# A client's statement: its output, or its error, such as the one that ended
# the connection.
sub run_in
{
	my ($c, $sql) = @_;

	$c->{stderr} = '';
	my $out = eval { scalar $c->query($sql) };
	return $c->{stderr} eq '' ? $out : $c->{stderr};
}

sub next_statement
{
	return run_in($_[0], 'SELECT current_database()');
}

sub in_use
{
	my ($db, $n) = @_;

	return
	  qr/database "$db" is being accessed by other users\n.*There (is|are) $n other session/;
}

# DROP DATABASE of a database its clients have left.
sub drop_database
{
	my ($db, $name) = @_;
	my $stderr = '';

	my $ret =
	  $node->psql('postgres', "DROP DATABASE $db", stderr => \$stderr);
	is($ret, 0, $name);
	unlike(
		$stderr,
		qr/is being accessed by other users/,
		"$db: no session left in the database");
	return;
}

my $poll_tries = 10 * $PostgreSQL::Test::Utils::timeout_default;

# Starts DROP DATABASE ... WITH (FORCE), to be held at $fault, by default
# once it has listed the sessions to terminate.
sub start_force_drop
{
	my ($watch, $dropper, $db, $fault) = @_;

	$fault //= 'polar_ss_db_sessions_listed';
	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);
	$dropper->query_until(qr/dropping/,
		"\\echo dropping\nDROP DATABASE $db WITH (FORCE);\n");
	return;
}

sub hold_force_drop
{
	my ($watch, $dropper, $db, $fault) = @_;

	$fault //= 'polar_ss_db_sessions_listed';
	start_force_drop($watch, $dropper, $db, $fault);
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);
	return;
}

# Waits until a started FORCE is held once it has listed the sessions, or has
# failed before: '' or its error.
sub force_held
{
	my ($watch, $dropper) = @_;
	my $status =
	  q[SELECT inject_fault('polar_ss_db_sessions_listed', 'status')];

	foreach (1 .. $poll_tries)
	{
		$dropper->{run}->pump_nb if $dropper->{run}->pumpable;
		return $dropper->{stderr} if $dropper->{stderr} ne '';
		return '' if $watch->query_safe($status) =~ /num times hit:'1'/;
		usleep(100_000);
	}
	return 'FORCE neither held nor failed';
}

# Terminates session $sid and returns once the dispatcher has acted on it:
# after passing on the reply, so before the next one.
sub terminate_session
{
	my ($sid) = @_;
	my $killer = $ss->psql_session;

	$killer->query_safe("SELECT pg_terminate_backend($sid)");
	$killer->query_safe('SELECT 1');
	$killer->quit;
	return;
}

# The message types a wire client reads, an ErrorResponse as
# E:<severity>:<code>, then EOF if the server closes the connection.
sub read_to_eof
{
	my ($sock) = @_;
	my $sel = IO::Select->new($sock);
	my ($in, @got) = ('');

	while ($sel->can_read($PostgreSQL::Test::Utils::timeout_default))
	{
		if (!sysread($sock, $in, 65536, length($in)))
		{
			push @got, 'EOF';
			last;
		}
		while (length($in) >= 5)
		{
			my ($type, $len) = unpack('a N', $in);

			last if length($in) < $len + 1;
			my $body = substr($in, 5, $len - 4);
			substr($in, 0, $len + 1, '');
			if ($type eq 'E')
			{
				my %field = $body =~ /(.)([^\0]*)\0/g;

				$type = "E:$field{V}:$field{C}";
			}
			push @got, $type;
		}
	}
	return join(' ', @got);
}

# Lets the held DROP DATABASE go on: its error, '' if it succeeded.
sub release_force_drop
{
	my ($watch, $dropper, $fault) = @_;

	$fault //= 'polar_ss_db_sessions_listed';
	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	$dropper->query('');
	return $dropper->{stderr};
}

#
# 1. An idle client quits, and its pooled backend stays in the pool.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_quit');
my $c = $ss->psql_session(dbname => 'd_quit');
my $pid = backend_pid($c);
$c->quit;

ok(kill(0, $pid), 'the pooled backend outlives its client');
drop_database('d_quit', 'DROP DATABASE after an idle client quit');

#
# 2. The client quits in the middle of a transaction.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_quit_xact');
$c = $ss->psql_session(dbname => 'd_quit_xact');
$c->query_safe('BEGIN');
$c->query_safe('CREATE TABLE t(i int)');
$c->quit;

drop_database('d_quit_xact',
	'DROP DATABASE after a client quit inside a transaction');

#
# 3. The client is killed in the middle of a transaction, so no Terminate
#    message is ever sent.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_kill_xact');
$c = $ss->psql_session(dbname => 'd_kill_xact');
$c->query_safe('BEGIN');
$c->query_safe('CREATE TABLE t(i int)');
$c->{run}->kill_kill;

drop_database('d_kill_xact',
	'DROP DATABASE after a client was killed inside a transaction');

#
# 4. The client's backend was dedicated to it.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_dedicated');
$c = $ss->psql_session(dbname => 'd_dedicated');
$c->query_safe('CREATE TEMP TABLE t(i int)');
is( $ss->wait_log_count(
		qr/polar shared server set dedicated from non ONCOMMIT_DROP temp table/,
		1),
	1,
	'the temporary table dedicated the backend');
$c->quit;

drop_database('d_dedicated', 'DROP DATABASE after a dedicated client quit');

#
# 5. Idle clients.  The DETAIL counts the client in a transaction once,
#    though both its backend and its session are in the database.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_idle');
my @idle = map { $ss->psql_session(dbname => 'd_idle') } 1 .. 2;
$_->query_safe('SELECT 1') foreach @idle;
my $xact = $ss->psql_session(dbname => 'd_idle');
$xact->query_safe('BEGIN');
$xact->query_safe('CREATE TABLE t(i int)');

like(
	error_of($node, 'DROP DATABASE d_idle'),
	in_use('d_idle', 3),
	'DROP DATABASE refused, three sessions');
is(run_in($xact, 'COMMIT'), '', 'the transaction survived');

like(
	error_of($node, 'ALTER DATABASE d_idle RENAME TO d_renamed'),
	in_use('d_idle', 3),
	'RENAME refused with only idle clients');
like(
	error_of($node, 'CREATE DATABASE d_copy TEMPLATE d_idle'),
	in_use('d_idle', 3),
	'TEMPLATE refused with only idle clients');

is(next_statement($_), 'd_idle', 'idle client still connected')
  foreach @idle, $xact;
eval { $_->quit } foreach @idle, $xact;

is(error_of($node, 'DROP DATABASE d_idle'),
	'', 'DROP DATABASE once the clients left');

#
# 6. FORCE
#
$node->safe_psql('postgres', 'CREATE DATABASE d_force');
$c = $ss->psql_session(dbname => 'd_force');
$c->query_safe('SELECT 1');

is(error_of($node, 'DROP DATABASE d_force WITH (FORCE)'),
	'', 'DROP DATABASE WITH (FORCE)');
like(
	next_statement($c),
	qr/FATAL:  terminating connection due to administrator command/,
	'the idle client was terminated');
eval { $c->quit };

#
# 7. The owner's FORCE fails over a superuser's idle client.  It leaves the
#    client's idle pooled backend in the pool: the mark that kept it from
#    taking a session while FORCE ran is taken back, and it serves the client
#    again.
#
$node->safe_psql('postgres', 'CREATE ROLE ss_owner LOGIN');
$node->safe_psql('postgres', 'CREATE DATABASE d_super OWNER ss_owner');
$c = $ss->psql_session(dbname => 'd_super');
$pid = backend_pid($c);
my $super_sid = $c->query_safe('SELECT pg_backend_pid()');

like(
	error_of(
		$node,
		'DROP DATABASE d_super WITH (FORCE)',
		extra_params => [ '-U', 'ss_owner' ]),
	qr/must be a superuser to terminate superuser process/,
	"FORCE: refused over a superuser's client");
is(next_statement($c), 'd_super', "FORCE: the superuser's client is served");
is(backend_pid($c), $pid, "FORCE: by its idle pooled backend, which stayed");
eval { $c->quit };

$ss->wait_for("SELECT count(*) FROM pg_stat_activity WHERE pid = $super_sid",
	'0');
is( error_of(
		$node,
		'DROP DATABASE d_super WITH (FORCE)',
		extra_params => [ '-U', 'ss_owner' ]),
	'',
	"FORCE: DROP DATABASE over a superuser's empty pool");

#
# 8. FORCE is held once it has listed the sessions, and a client's
#    transaction ends meanwhile.  The watcher is pooled: the dispatcher takes
#    the client off its backend before it passes the watcher's next statement.
#
SKIP:
{
	skip 'no fault injector', 2
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	$node->safe_psql('postgres', 'CREATE EXTENSION faultinjector');
	my $watch = $ss->psql_session;
	my $dropper = $ss->psql_session;

	$node->safe_psql('postgres', 'CREATE DATABASE d_leave');
	my $leaver = $ss->psql_session(dbname => 'd_leave');
	$leaver->query_safe('BEGIN');
	$leaver->query_safe('CREATE TABLE t(i int)');

	hold_force_drop($watch, $dropper, 'd_leave');
	$leaver->query_safe('COMMIT');

	is(release_force_drop($watch, $dropper),
		'', 'FORCE: DROP DATABASE after a client left its backend');
	like(
		next_statement($leaver),
		qr/FATAL:  terminating connection due to administrator command/,
		'FORCE: the client that left its backend was terminated');
	eval { $leaver->quit };
	$_->quit foreach $watch, $dropper;
}

#
# 9. FORCE is held once it has listed the sessions, and a client connects
#    meanwhile.  The pooled backend an earlier client left must take no
#    client until then: marked closing, it refuses the client, which waits
#    for the database lock, and it is terminated once FORCE's checks passed.
#
SKIP:
{
	skip 'no fault injector', 4
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	# A failing wait_gone() polls to the timeout; these must outlive it.
	my $watch = $ss->psql_session;
	my $dropper = $ss->psql_session;
	$_->set_query_timer_restart foreach $watch, $dropper;

	$node->safe_psql('postgres', 'CREATE DATABASE d_rejoin');
	my $oid = $node->safe_psql('postgres',
		q{SELECT oid FROM pg_database WHERE datname = 'd_rejoin'});
	my $earlier = $ss->psql_session(dbname => 'd_rejoin');
	my $pooled = backend_pid($earlier);
	$earlier->quit;

	hold_force_drop($watch, $dropper, 'd_rejoin');

	my $late = $ss->psql_session(dbname => 'd_rejoin', wait => 0);
	$late->{stdin} .= "SELECT current_database();\n";

	# Until the client is in, refused, or its backend waits for the lock.
	my $lock_waits = qq{SELECT count(*) FROM pg_locks
	  WHERE locktype = 'object' AND classid = 'pg_database'::regclass
		AND objid = $oid AND NOT granted};
	foreach (1 .. $poll_tries)
	{
		$late->{run}->pump_nb if $late->{run}->pumpable;
		last if $late->{stdout} ne '' || $late->{stderr} ne '';
		last if $watch->query_safe($lock_waits) ne '0';
		usleep(100_000);
	}

	is(release_force_drop($watch, $dropper),
		'', 'FORCE: DROP DATABASE while a client connects');
	ok($ss->wait_gone($pooled),
		'FORCE: the idle pooled backend was terminated with the drop');
	$late->{run}->pump
	  until $late->{stdout} ne ''
	  || $late->{stderr} =~ /FATAL/
	  || !$late->{run}->pumpable;
	is($late->{stdout}, '', 'FORCE: the connecting client did not get in');
	like(
		$late->{stderr},
		qr/FATAL:  database "d_rejoin" does not exist/,
		'FORCE: it was refused once the database was gone');
	$late->{stdin} .= "\\q\n" if $late->{stdout} ne '';
	eval { $late->{run}->finish };
	$_->quit foreach $watch, $dropper;
}

#
# 10. A new session's pg_stat_activity slot is published, and its first
#     activation held there, when FORCE lists it.
#
SKIP:
{
	skip 'no fault injector', 4
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	# A failing wait_gone() polls to the timeout; the clients must outlive it.
	my $watch = $ss->psql_session;
	my $dropper = $ss->psql_session(extra_params => [ '-U', 'ss_owner' ]);
	$_->set_query_timer_restart foreach $watch, $dropper;

	$node->safe_psql('postgres', 'CREATE DATABASE d_unset OWNER ss_owner');
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_session_slot_published', 'suspend')]);
	my $new = $ss->psql_session(
		dbname => 'd_unset',
		extra_params => [ '-U', 'ss_owner' ],
		wait => 0);
	$new->set_query_timer_restart;
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_ss_session_slot_published', 1)]
	);
	my $started_on = $watch->query_safe(
		q{SELECT pid FROM pg_stat_get_activity(-2)
		  WHERE datid = (SELECT oid FROM pg_database WHERE datname = 'd_unset')}
	);
	die "no backend for d_unset" unless $started_on =~ /^[1-9]\d*$/;

	# The activation holds the session's lock, which FORCE takes to read
	# the role.
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_get_roleid_locking', 'skip')]);
	start_force_drop($watch, $dropper, 'd_unset');
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_ss_get_roleid_locking', 1)]
	);
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_session_slot_published', 'reset')]);
	is(force_held($watch, $dropper),
		'', 'FORCE: the role of a session just started is checked');
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_get_roleid_locking', 'reset')]);

	# Busy when FORCE took the database lock, it takes no session after this
	# one, so the session is off it before FORCE terminates it.
	ok($ss->wait_gone($started_on),
		'FORCE: the backend the session started on took no other');

	is(release_force_drop($watch, $dropper),
		'', 'FORCE: DROP DATABASE over a session just started');
	like(
		next_statement($new),
		qr/FATAL:  terminating connection due to administrator command/,
		'FORCE: the session just started was terminated');
	eval { $new->quit };
	$_->quit foreach $watch, $dropper;
}

#
# 11. FORCE is held once it has found a session's slot, and the session quits
#     and a session in postgres takes the slot meanwhile.
#
SKIP:
{
	skip 'no fault injector', 3
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $watch = $ss->psql_session;
	my $dropper = $ss->psql_session;

	$node->safe_psql('postgres', 'CREATE DATABASE d_reused');
	my $old = $ss->psql_session(dbname => 'd_reused');
	my $old_sid = $old->query_safe('SELECT pg_backend_pid()');

	hold_force_drop($watch, $dropper, 'd_reused',
		'polar_ss_db_session_found');
	$old->quit;
	$ss->wait_for_in_session($watch,
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $old_sid", '0');

	# New sessions take the free slots in turn.
	my $newcomer = $ss->psql_session;
	my $sid = '';
	foreach (1 .. 2 * $node->safe_psql('postgres', 'SHOW max_connections'))
	{
		$sid = $newcomer->query_safe("\\c\nSELECT pg_backend_pid()");
		last if $sid eq $old_sid;
	}
	is($sid, $old_sid, 'slot reuse: a session in postgres took the slot');

	is(release_force_drop($watch, $dropper, 'polar_ss_db_session_found'),
		'', 'slot reuse: DROP DATABASE');
	# The dispatcher has acted on a queued SIGTERM once it passes this on.
	$dropper->query_safe('SELECT 1');
	is(next_statement($newcomer),
		'postgres',
		'slot reuse: the session that took the slot is untouched');
	eval { $newcomer->quit };
	$_->quit foreach $watch, $dropper;
}

#
# 12. A client of a dedicated database has an ordinary backend.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_own');
$c = $ss->psql_session(dbname => 'd_own');
$c->query_safe('BEGIN');
$c->query_safe('CREATE TABLE t(i int)');

like(
	error_of($node, 'DROP DATABASE d_own'),
	in_use('d_own', 1),
	'DROP DATABASE refused, client of a dedicated database');
is(run_in($c, 'COMMIT'), '', 'its transaction survived');
eval { $c->quit };

#
# 13. A row larger than the socket holds: the dispatcher takes the whole
#     message, so the backend finishes and leaves the session, which stays
#     bound until the client has read the row.
#     pg_log_backend_memory_contexts() is false once no backend runs it.
#
$node->safe_psql('postgres', 'CREATE DATABASE d_term');
my $user = $node->safe_psql('postgres', 'SELECT current_user');
my $sock = wire_connect($node, $user, database => 'd_term');
my $sid =
  wire_exchange($sock, wire_query('SELECT pg_backend_pid()'))->{rows}[0];

syswrite($sock, wire_query(q{SELECT repeat('r', 4 << 20)}))
  or die "could not send the query: $!";
is( $ss->wait_for(
		qq{SET client_min_messages = error;
		   SELECT CASE WHEN state = 'idle' AND query LIKE 'SELECT repeat%'
		     THEN NOT pg_log_backend_memory_contexts(pid) END
		     FROM pg_stat_activity WHERE pid = $sid},
		't'),
	't',
	'slow reader: its backend left the session');
terminate_session($sid);
is( read_to_eof($sock),
	'T D C Z E:FATAL:57P01 EOF',
	'slow reader: the FATAL follows the row');
close($sock);

# The terminate arrives before the dispatcher has read the backend's
# ReadyForQuery: the backend is held after leaving the session and before
# sending it.  The command counters show the statement finished, so the
# client is ended through the epilogue and the backend stays.
SKIP:
{
	skip 'no fault injector', 5
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $watch = $ss->psql_session;

	$sock = wire_connect($node, $user, database => 'd_term');
	($sid, my $backend) = split /\|/,
	  wire_exchange($sock,
		wire_query("SELECT pg_backend_pid(), $backend_pid_sql"))->{rows}[0];

	# A backend wrongly killed here is held before its FATAL, so that the
	# dispatcher reads the ReadyForQuery alone and the failure is certain.
	# The watcher's own backend takes hit 1 of polar_ss_left_session as the
	# statement injecting it ends; hit 2 is the client's.
	$watch->query_safe(
		q[SELECT inject_fault('polar_proc_die_processing', 'suspend')]);
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_left_session', 'suspend', '', '', 2, 2, 0)]
	);
	syswrite($sock, wire_query(q{SELECT 'answered'}))
	  or die "could not send the query: $!";
	$watch->query_safe(
		q[SELECT wait_until_triggered_fault('polar_ss_left_session', 2)]);
	is( $node->safe_psql(
			'postgres', "SELECT state FROM pg_stat_activity WHERE pid = $sid"
		),
		'idle',
		'held before ReadyForQuery: the session is idle');
	terminate_session($sid);
	$watch->query_safe(
		q[SELECT inject_fault('polar_ss_left_session', 'reset')]);

	is(wire_reply($sock)->{rows}[0],
		'answered', 'held before ReadyForQuery: the answer arrives');
	is( read_to_eof($sock),
		'E:FATAL:57P01 EOF',
		'held before ReadyForQuery: the FATAL follows it');
	close($sock);
	$watch->query_safe(
		q[SELECT inject_fault('polar_proc_die_processing', 'reset')]);
	is( $ss->wait_for(
			"SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0'),
		'0',
		'held before ReadyForQuery: the session is gone');

	$sock = wire_connect($node, $user, database => 'd_term');
	is( wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
		  ->{rows}[0],
		$backend,
		'held before ReadyForQuery: the backend stays and serves the next client'
	);
	syswrite($sock, wire_msg('X', ''));
	close($sock);
	$watch->quit;
}

#
# 14. d_term's one backend is stopped.  The dispatcher reads the statement
#     before the killer's, and binds the session to that backend, which is
#     then terminated with the statement unread.
#
$sock = wire_connect($node, $user, database => 'd_term');
my $ids = wire_exchange($sock,
	wire_query("SELECT pg_backend_pid(), $backend_pid_sql"))->{rows}[0];
my $backend;
($sid, $backend) = split /\|/, $ids;
die "no backend for d_term" unless $backend =~ /^[1-9]\d*$/;

kill 'STOP', $backend;
syswrite($sock, wire_query('SELECT 42 AS unswitched'))
  or die "could not send the query: $!";
terminate_session($sid);
kill 'CONT', $backend;
is( read_to_eof($sock),
	'E:FATAL:57P01 EOF',
	'unswitched: only the FATAL, nothing before it');
close($sock);
ok($ss->wait_gone($backend), 'unswitched: the backend exited');

# the backend's log lines are in once a later one from this dispatcher is
my $probe = $ss->psql_session;
$ss->log_barrier($probe);
$probe->quit;
is($ss->log_count(qr/statement: SELECT 42 AS unswitched/),
	0, 'unswitched: the statement never ran');

# the pool replaces the backend it lost
$sock = wire_connect($node, $user, database => 'd_term');
is(wire_exchange($sock, wire_query(q{SELECT 'next'}))->{rows}[0],
	'next', 'unswitched: the pool serves the next client');
syswrite($sock, wire_msg('X', ''));
close($sock);
is( $ss->wait_for(
		q{SELECT count(*) FROM pg_stat_activity WHERE datname = 'd_term'},
		'0'),
	'0',
	'unswitched: no session left in d_term');

drop_database('d_term', 'DROP DATABASE after its sessions were terminated');

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$ss->assert_clean_log();
$node->stop;

#
# 15. Shared Server off: every client has an ordinary backend.
#
my $off = PostgreSQL::Test::Cluster->new('ss_off_db_in_use');
$off->polar_init_primary;
$off->append_conf('postgresql.conf', ss_conf(backend_max_count => 2));
$off->append_conf('postgresql.conf', "polar_enable_shared_server = off\n");
$off->start;

my $ss_off = PolarSharedServer->new($off);

$off->safe_psql('postgres', 'CREATE DATABASE d_off');
$c = $ss_off->psql_session(dbname => 'd_off');
$c->query_safe('SELECT 1');
$xact = $ss_off->psql_session(dbname => 'd_off');
$xact->query_safe('BEGIN');
$xact->query_safe('CREATE TABLE t(i int)');

like(
	error_of($off, 'DROP DATABASE d_off'),
	in_use('d_off', 2),
	'Shared Server off: DROP DATABASE refused');
is(run_in($xact, 'COMMIT'), '',
	'Shared Server off: the transaction survived');
is(next_statement($c), 'd_off', 'Shared Server off: idle client connected');
eval { $_->quit } foreach $c, $xact;

$ss_off->assert_clean_log();
$off->stop;

#
# 16. A dispatcher is held once it has its new backend's pid.  The backend
#     exits, an ordinary backend takes its PGPROC and opens a transaction,
#     and the dispatcher goes on.  Clients alternate between two
#     dispatchers, so one gets through while the other is held.
#
SKIP:
{
	skip 'no fault injector', 5
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $two = PostgreSQL::Test::Cluster->new('ss_two_db_in_use');
	$two->polar_init_primary;
	$two->append_conf(
		'postgresql.conf',
		ss_conf(
			backend_max_count => 4,
			extra => q{polar_ss_dedicated_dbuser_names = 'd_obs/*,d_ord/*'}));
	# No process but the clients' backends takes a PGPROC.
	$two->append_conf(
		'postgresql.conf', q{
polar_ss_dispatcher_count = 2
polar_ss_client_schedule_policy = 'round-robin'
autovacuum = off
});
	$two->start;

	my $ss_two = PolarSharedServer->new($two);

	$two->safe_psql('postgres', 'CREATE DATABASE d_obs');
	$two->safe_psql('postgres', 'CREATE DATABASE d_ord');
	$two->safe_psql('postgres', 'CREATE DATABASE d_pool');

	# An ordinary backend, which runs while a dispatcher is held.
	my $watch = $ss_two->psql_session(dbname => 'd_obs');
	$watch->query_safe('CREATE EXTENSION faultinjector');

	my $fault = 'polar_ss_mark_pooled_locking';
	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);

	# d_pool's first client makes its dispatcher start the pool's backend.
	my $client = IPC::Run::start(
		[ 'psql', '-XAtq', '-d', $two->connstr('d_pool'), '-c', 'SELECT 1' ],
		'>',
		\my $client_out,
		'2>',
		\my $client_err,
		IPC::Run::timeout($PostgreSQL::Test::Utils::timeout_default));
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);

	my $started = $watch->query_safe(
		q{SELECT pid FROM pg_stat_get_activity(-2)
		  WHERE datid = (SELECT oid FROM pg_database WHERE datname = 'd_pool')}
	);
	die "no backend for d_pool" unless $started =~ /^[1-9]\d*$/;

	kill 'TERM', $started;
	ok($ss_two->wait_gone($started), 'reused PGPROC: the new backend exited');

	# On the other dispatcher; its backend takes the PGPROC freed last.
	$xact = $ss_two->psql_session(dbname => 'd_ord');
	$xact->query_safe('BEGIN');
	$xact->query_safe('CREATE TABLE t(i int)');

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);

	# The client is answered only once its dispatcher has gone on.
	$client->finish;

	like(
		error_of($two, 'DROP DATABASE d_ord'),
		in_use('d_ord', 1),
		'reused PGPROC: DROP DATABASE refused');
	is(run_in($xact, 'COMMIT'), '',
		'reused PGPROC: the transaction survived');

	$watch->quit;
	eval { $xact->quit };

	$ss_two->assert_clean_log();
	$two->stop;
}

#
# 17. The dispatcher is held once it has taken the owner's idle pooled
#     backend for the next statement of the owner's client, before it gives
#     the backend the session.  The owner's FORCE then fails over a
#     superuser's client.  The backend takes no session while FORCE runs;
#     FORCE fails and takes its mark back, so the statement runs on it after
#     all and the client is served.
#
SKIP:
{
	skip 'no fault injector', 12
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $closing = PostgreSQL::Test::Cluster->new('ss_closing_db_in_use');
	$closing->polar_init_primary;
	$closing->append_conf(
		'postgresql.conf',
		ss_conf(
			backend_max_count => 2,
			extra => q{polar_ss_dedicated_dbuser_names = 'd_obs/*'}));
	$closing->append_conf('postgresql.conf', "autovacuum = off\n");
	$closing->start;

	my $ss_closing = PolarSharedServer->new($closing);

	$closing->safe_psql('postgres', 'CREATE ROLE ss_owner LOGIN');
	$closing->safe_psql('postgres', 'CREATE DATABASE d_obs');
	$closing->safe_psql('postgres',
		'CREATE DATABASE d_closing OWNER ss_owner');

	# Ordinary backends, which run while the dispatcher is held.
	my $watch = $ss_closing->psql_session(dbname => 'd_obs');
	$watch->query_safe('CREATE EXTENSION faultinjector');
	my $dropper = $ss_closing->psql_session(
		dbname => 'd_obs',
		extra_params => [ '-U', 'ss_owner' ]);
	# A failing wait_gone() polls to the timeout; these must outlive it.
	$_->set_query_timer_restart foreach $watch, $dropper;

	my $super = $ss_closing->psql_session(dbname => 'd_closing');
	$super->query_safe('SELECT 1');
	my $owner = $ss_closing->psql_session(
		dbname => 'd_closing',
		extra_params => [ '-U', 'ss_owner' ]);
	my $owner_backend = backend_pid($owner);

	my $fault = 'polar_ss_bind_locking';
	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);
	$owner->{stdin} .= "SELECT current_database();\n";
	$owner->{run}->pump_nb;
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);

	like(
		run_in($dropper, 'DROP DATABASE d_closing WITH (FORCE)'),
		qr/must be a superuser to terminate superuser process/,
		"closing backend: FORCE refused over a superuser's client");
	ok(kill(0, $owner_backend),
		'closing backend: the idle pooled backend stays');

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	$owner->{run}->pump
	  until $owner->{stdout} =~ /\n/
	  || $owner->{stderr} ne ''
	  || !$owner->{run}->pumpable;
	is($owner->{stdout}, "d_closing\n",
		"closing backend: the owner's client got its answer");
	is($owner->{stderr}, '',
		"closing backend: the owner's client was not terminated");
	$owner->{stdout} = '';
	is(backend_pid($owner), $owner_backend,
		"closing backend: the owner's client is on that backend");
	is(next_statement($super),
		'd_closing', "closing backend: the superuser's client is served");
	eval { $_->quit } foreach $owner, $super;

	#
	# 18. FORCE waits for pg_subscription, which DROP DATABASE reads once it
	#     has the database lock, and a superuser connects meanwhile.  The
	#     superuser's pool has an idle backend in the database.
	#
	my $oid = $closing->safe_psql('postgres',
		q{SELECT oid FROM pg_database WHERE datname = 'd_closing'});
	my $c = $ss_closing->psql_session(dbname => 'd_closing');
	my $pooled = backend_pid($c);
	$c->quit;

	$watch->query_safe('BEGIN');
	$watch->query_safe('LOCK TABLE pg_subscription IN ACCESS EXCLUSIVE MODE');
	$dropper->{stderr} = '';
	$dropper->query_until(qr/dropping/,
		"\\echo dropping\nDROP DATABASE d_closing WITH (FORCE);\n");
	$ss_closing->wait_for_in_session(
		$watch,
		q{SELECT count(*) FROM pg_locks
		  WHERE relation = 'pg_subscription'::regclass AND NOT granted},
		'1');

	my $late = $ss_closing->psql_session(dbname => 'd_closing', wait => 0);
	$late->{stdin} .= "SELECT current_database();\n";

	# Until the client is in, refused, or its backend waits for the lock.
	my $lock_waits = qq{SELECT count(*) FROM pg_locks
	  WHERE locktype = 'object' AND classid = 'pg_database'::regclass
		AND objid = $oid AND NOT granted};
	foreach (1 .. $poll_tries)
	{
		$late->{run}->pump_nb if $late->{run}->pumpable;
		last if $late->{stdout} ne '' || $late->{stderr} ne '';
		last if $watch->query_safe($lock_waits) ne '0';
		usleep(100_000);
	}

	$watch->query_safe('COMMIT');
	$dropper->query('');
	is($dropper->{stderr}, '',
		'held FORCE: DROP DATABASE while a superuser connects');
	ok($ss_closing->wait_gone($pooled),
		'held FORCE: the idle pooled backend exited with the drop');
	$late->{run}->pump
	  until $late->{stdout} ne ''
	  || $late->{stderr} =~ /FATAL/
	  || !$late->{run}->pumpable;
	is($late->{stdout}, '', 'held FORCE: the superuser did not get in');
	like(
		$late->{stderr},
		qr/FATAL:  database "d_closing" does not exist/,
		'held FORCE: it was refused once the database was gone');
	$late->{stdin} .= "\\q\n" if $late->{stdout} ne '';
	eval { $late->{run}->finish };
	$_->quit foreach $watch, $dropper;

	$ss_closing->assert_clean_log();
	$closing->stop;
}

#
# 19. DROP DATABASE without FORCE is held once it has found only an idle
#     pooled backend in the database, which it is about to terminate.  The
#     backend is stopped, and a new client's statement is bound to it: the
#     client's session is on no list yet.  The drop goes on with the backend
#     bound and must be refused; the backend, resumed, must serve the client.
#
SKIP:
{
	skip 'no fault injector', 10
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $window = PostgreSQL::Test::Cluster->new('ss_window_db_in_use');
	$window->polar_init_primary;
	$window->append_conf('postgresql.conf', ss_conf(backend_max_count => 3));
	$window->append_conf('postgresql.conf', "autovacuum = off\n");
	$window->start;

	my $ss_window = PolarSharedServer->new($window);
	my $fault = 'polar_ss_db_idle_pooled_only';
	my $in_db = q{SELECT count(*) FROM pg_stat_activity
	  WHERE datname = 'd_window'};

	$window->safe_psql('postgres', 'CREATE DATABASE d_window');
	my $watch = $ss_window->psql_session;
	$watch->query_safe('CREATE EXTENSION faultinjector');
	my $dropper = $ss_window->psql_session;
	$_->set_query_timer_restart foreach $watch, $dropper;

	# The first client leaves its pool one idle backend in d_window.
	my $sock = wire_connect($window, $user, database => 'd_window');
	my $backend =
	  wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))->{rows}[0];
	syswrite($sock, wire_msg('X', ''));
	close($sock);
	is($ss_window->wait_for($in_db, '0'),
		'0', 'window: the first client is gone');
	ok(kill(0, $backend), 'window: its pooled backend stays');

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);
	$dropper->query_until(qr/dropping/,
		"\\echo dropping\nDROP DATABASE d_window;\n");
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);

	# A new client logs in through the pool's backend, which takes no
	# database lock.  The backend is then stopped, and the dispatcher binds it
	# to the client's statement and writes it to the backend's socket.
	# Nothing switches the session in, so no list the drop reads has it.
	$sock = wire_connect($window, $user, database => 'd_window');
	kill 'STOP', $backend;
	syswrite($sock, wire_query(q{SELECT 'alive'}))
	  or die "could not send the query: $!";
	usleep(300_000);

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	$dropper->query('');
	like(
		$dropper->{stderr},
		in_use('d_window', 1),
		'window: DROP DATABASE refused over the bound client');
	kill 'CONT', $backend;

	my $res = wire_reply($sock);
	is($res->{error}, undef, 'window: the client was not terminated')
	  or diag("client error: $res->{error}");
	is($res->{rows}[0], 'alive', 'window: the client got its answer');
	my $again =
	  defined $res->{error}
	  ? undef
	  : wire_exchange($sock, wire_query(q{SELECT 'again'}))->{rows}[0];
	is($again, 'again', 'window: the client goes on');
	syswrite($sock, wire_msg('X', '')) unless defined $res->{error};
	close($sock);
	is($ss_window->wait_for($in_db, '0'), '0', 'window: the client is gone');

	my $stderr = '';
	is( $window->psql(
			'postgres',
			'DROP DATABASE d_window',
			stderr => \$stderr),
		0,
		'window: DROP DATABASE once the client left');
	$_->quit foreach $watch, $dropper;

	$ss_window->assert_clean_log();
	$window->stop;
}

#
# 20. A FORCE that fails leaves the pool as it found it.  A superuser's client
#     holds a pooled backend in a transaction and another superuser's client
#     has left one idle; the owner's FORCE fails over them.  The idle backend
#     must stay, and the held one must stay and serve its client once the
#     transaction ends.
#
my $keep = PostgreSQL::Test::Cluster->new('ss_keep_db_in_use');
$keep->polar_init_primary;
$keep->append_conf('postgresql.conf', ss_conf(backend_max_count => 2));
$keep->start;

my $ss_keep = PolarSharedServer->new($keep);
$keep->safe_psql('postgres', 'CREATE ROLE ss_owner LOGIN');
$keep->safe_psql('postgres', 'CREATE DATABASE d_keep OWNER ss_owner');

# Both hold a backend while the other connects, so each gets its own.
my $left = $ss_keep->psql_session(dbname => 'd_keep');
$left->query_safe('BEGIN');
my $left_backend = backend_pid($left);
my $held = $ss_keep->psql_session(dbname => 'd_keep');
$held->query_safe('BEGIN');
my $held_backend = backend_pid($held);
isnt($held_backend, $left_backend,
	'kept pool: the clients hold two backends');
$left->query_safe('ROLLBACK');

like(
	error_of(
		$keep,
		'DROP DATABASE d_keep WITH (FORCE)',
		extra_params => [ '-U', 'ss_owner' ]),
	qr/must be a superuser to terminate superuser process/,
	"kept pool: FORCE refused over the superuser's clients");
is(run_in($held, 'COMMIT'), '', 'kept pool: the transaction survived');
# Both backends are free now, so which serves whom is the policy's choice.
is( join(',', sort(backend_pid($held), backend_pid($left))),
	join(',', sort($held_backend, $left_backend)),
	'kept pool: the two backends serve the clients again');
$_->quit foreach $left, $held;

$ss_keep->wait_for(
	q{SELECT count(*) FROM pg_stat_activity WHERE datname = 'd_keep'}, '0');
my $keep_err = '';
is($keep->psql('postgres', 'DROP DATABASE d_keep', stderr => \$keep_err),
	0, 'kept pool: DROP DATABASE once the clients left');

$ss_keep->assert_clean_log();
$keep->stop;

done_testing();
