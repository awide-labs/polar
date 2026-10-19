# Shared Server: clients during and after a crash restart, and when a
# dispatcher is gone.
#
#   1. a replica restarts into hot standby and serves clients again, which
#      under Shared Server needs a new dispatcher;
#   2. a client connecting while the postmaster waits for its children to
#      exit is refused with a reason;
#   3. a dispatcher that does not exit holds the restart back until the
#      postmaster SIGKILLs it;
#   4. the restarts leak no descriptor in the postmaster;
#   5. no client was sent to a dispatcher that wasn't running;
#   6. a client the postmaster cannot pass to a dispatcher is told why;
#   7. with two dispatchers, a client goes to the one that is running.
#
# The replica goes first and is stopped before the primary crashes: after a
# primary crash, replica reads fail with "Read a future page" until replay
# catches up.
#
# polar_enable_send_stop holds window 2 open: after a crash the postmaster
# SIGSTOPs its children instead of killing them, and waits until the setting
# is turned off again.
#
# Sections 6 and 7 inject faults: a send to a dispatcher that fails, and a
# dispatcher fork that fails.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

# ss_conf() turns restart_after_crash off.
my $ss_conf = ss_conf(
	backend_max_count => 4,
	extra => 'restart_after_crash = on');

# A primary and a replica on its storage, both under Shared Server.
my $primary = PostgreSQL::Test::Cluster->new('ss_crash_primary');
$primary->polar_init_primary;
$primary->append_conf('postgresql.conf', $ss_conf);

my $replica = PostgreSQL::Test::Cluster->new('ss_crash_replica');
$replica->polar_init_replica($primary);
$replica->append_conf('postgresql.conf', $ss_conf);

$primary->start;
$primary->polar_create_slot($replica->name);
$replica->start;

my $ss_primary = PolarSharedServer->new($primary);
my $ss_replica = PolarSharedServer->new($replica);

# For polar_stat_dispatcher.
$primary->safe_psql('postgres', 'CREATE EXTENSION polar_monitor');

# SIGKILL an idle pooled backend.  Any child killed by a signal is a crash
# to the postmaster.
sub crash_pooled_backend
{
	my ($ss) = @_;

	PostgreSQL::Test::Utils::system_or_bail('pg_ctl', 'kill', 'KILL',
		$ss->pooled_backend_pid());
	return;
}

# The number of descriptors the postmaster has open, or undef without /proc.
sub fd_count
{
	my ($node) = @_;

	opendir(my $dir, "/proc/$node->{_pid}/fd") or return undef;
	my $n = grep { !/^\./ } readdir($dir);
	closedir($dir);
	return $n;
}

# 1. Replica: restarts into hot standby, not PM_RUN.
crash_pooled_backend($ss_replica);

# Only a dispatcher serves clients, so being served means the restart
# started one.
my $served = $replica->poll_query_until('postgres', 'SELECT 1', '1');
ok($served, 'replica: serves after restart');

SKIP:
{
	skip 'replica not served', 1 unless $served;

	# Served without passing through PM_RUN.
	is($replica->safe_psql('postgres', 'SELECT pg_is_in_recovery()'),
		't', 'replica: in hot standby');
}

# Before the primary crashes; see the header.
$replica->stop;

my $fds = fd_count($primary);

# 2. Postmaster waiting for its stopped children.  From now on a crash stops
#    them instead of killing them.
$ss_primary->reload_setting('polar_enable_send_stop', 'on');
crash_pooled_backend($ss_primary);

# Logged as the postmaster stops its children, in the same signal handler,
# so a client accepted afterwards finds them stopped.
my $crash_handled = qr/terminating any other active server processes/;
$ss_primary->wait_log_count($crash_handled, 1);

# One client inside the window.  On a broken build it is never answered.
my ($stdout, $stderr, $timed_out);
$primary->psql(
	'postgres', 'SELECT 1',
	stdout => \$stdout,
	stderr => \$stderr,
	timeout => $PostgreSQL::Test::Utils::timeout_default,
	timed_out => \$timed_out);

# What a dead-end child says after a crash.  libpq puts two spaces after
# "FATAL:".
like(
	$timed_out ? 'no answer' : $stderr,
	qr/FATAL:  the database system is in recovery mode/,
	'waiting for children: client refused with a reason');

# End the window: with the setting off, the postmaster SIGKILLs its stopped
# children itself, 5 s after the crash.
$primary->append_conf('postgresql.conf', 'polar_enable_send_stop = off');
$primary->reload;

ok($primary->poll_query_until('postgres', 'SELECT 1', '1'),
	'primary: serves after first restart');

# 3. A dispatcher that does not exit.  The postmaster must not re-create
#    shared memory under it, so it waits until its SIGKILL timer frees it.
#    The backend pid is read first: a client needs the dispatcher.
my $dispatcher =
  $primary->safe_psql('postgres', 'SELECT pid FROM polar_stat_dispatcher');
my $backend = $ss_primary->pooled_backend_pid();

kill 'STOP', $dispatcher;
PostgreSQL::Test::Utils::system_or_bail('pg_ctl', 'kill', 'KILL', $backend);

# The attempts made during recovery are clients in the next window; section 5
# checks where they went.
ok($primary->poll_query_until('postgres', 'SELECT 1', '1'),
	'primary: serves after second restart');

my $outlived = kill 0, $dispatcher;
ok(!$outlived, 'stopped dispatcher: gone before the restart');
kill 'KILL', $dispatcher if $outlived;

# 4. The postmaster closes a dispatcher's socket pair when it exits.
SKIP:
{
	skip 'no /proc', 1 unless defined $fds;

	is(fd_count($primary), $fds, 'primary: no descriptor leaked');
}

# 5. Logs.  "was terminated by signal" is logged once per crash, for the
#    process that crashed, not for those killed after it.  FailedAssertion is
#    a failed Assert().  "could not send socket to connection pool" is a
#    client the accept path could not hand over.
my @nodes = ([ 'primary', $ss_primary, 2 ], [ 'replica', $ss_replica, 1 ]);

foreach my $case (@nodes)
{
	my ($name, $ss, $crashes) = @$case;

	is($ss->log_count(qr/was terminated by signal/),
		$crashes, "$name: only the induced crashes");
	is($ss->log_count(qr/FailedAssertion/), 0, "$name: no assertion failure");
	is($ss->log_count(qr/could not send socket to connection pool/),
		0, "$name: no send to a missing dispatcher");
}

$primary->stop;

# Sections 6 and 7, on a node with two dispatchers.
SKIP:
{
	skip 'no fault injector', 3
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $two = PostgreSQL::Test::Cluster->new('ss_two_dispatchers');
	$two->polar_init_primary;
	$two->append_conf(
		'postgresql.conf',
		ss_conf(
			backend_max_count => 4,
			extra => 'polar_ss_dispatcher_count = 2'));
	$two->start;
	$two->safe_psql('postgres',
		'CREATE EXTENSION polar_monitor; CREATE EXTENSION faultinjector');

	my $ss_two = PolarSharedServer->new($two);
	my ($gone, $other) = split /\n/,
	  $two->safe_psql('postgres',
		'SELECT pid FROM polar_stat_dispatcher ORDER BY id');
	die "dispatchers not running: '$gone', '$other'"
	  unless $gone =~ /^[1-9][0-9]*\z/ && $other =~ /^[1-9][0-9]*\z/;

	# 6. The fault fails one send to a dispatcher.
	$two->safe_psql('postgres',
		q[SELECT inject_fault('polar_ss_send_sock_fail', 'skip')]);
	my ($stdout, $stderr);
	$two->psql(
		'postgres', 'SELECT 1',
		stdout => \$stdout,
		stderr => \$stderr);
	like(
		$stderr,
		qr/could not pass the connection to a dispatcher/,
		'failed send: client told why');

	is($two->safe_psql('postgres', 'SELECT 1'),
		'1', 'failed send: next client served');

	# 7. Dispatcher 0 exits and cannot be restarted.  A session held on
	#    dispatcher 1 leaves dispatcher 0 the least loaded.
	#
	#    The least loaded dispatcher takes each new session, so one of the
	#    first two lands on dispatcher 1.
	my ($held, @extra);
	foreach my $i (1 .. 4)
	{
		my $session = $ss_two->psql_session;
		my $pid = $session->query_safe('SELECT polar_dispatcher_pid()');

		chomp $pid;
		if ($pid == $other)
		{
			$held = $session;
			last;
		}
		push @extra, $session;
	}
	$_->quit foreach @extra;
	die 'no session on dispatcher 1' unless $held;

	# Disconnect cleanup is asynchronous, and dispatcher 0 must not exit in the
	# middle of it.
	my $n = $ss_two->wait_for_in_session($held,
		'SELECT n_clients FROM polar_stat_dispatcher WHERE id = 0', '0');
	die "dispatcher 0 kept $n clients" unless $n eq '0';

	$held->query_safe(
		q[SELECT inject_fault_infinite('polar_ss_dispatcher_fork_fail', 'skip')]
	);
	kill 'TERM', $gone;
	$held->query_safe(
		q[SELECT wait_until_triggered_fault('polar_ss_dispatcher_fork_fail', 1)]
	);

	$two->psql(
		'postgres', 'SELECT 1',
		stdout => \$stdout,
		stderr => \$stderr);
	is($stdout, '1', 'dispatcher 0 down: client served by dispatcher 1')
	  or diag($stderr);

	$held->query_safe(
		q[SELECT inject_fault('polar_ss_dispatcher_fork_fail', 'reset')]);
	$held->quit;

	$two->stop;
}

done_testing();
