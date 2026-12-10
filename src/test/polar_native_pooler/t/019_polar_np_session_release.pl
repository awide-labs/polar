# Native Pooler: a session's slot is released under the session's lock, so
# a signaller that found the session reads and signals either it or nothing,
# never its freed memory or the next session in the slot.
#
#   1. pg_terminate_backend() of an idle session is held before it takes the
#      lock to signal it; the session quits and a new one takes its slot,
#      which is left alone;
#   2. held there too, the session quits and no session takes the slot: it
#      finds no session;
#   3. pg_terminate_backend() is held before it takes the lock to read the
#      session's role; the session quits, and it finds no session.
#   4. A new client's session is held before the dispatcher publishes it:
#      pg_terminate_backend() of its id finds no session, and the client is
#      left alone.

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

my $node = PostgreSQL::Test::Cluster->new('np_session_release');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 2,
		extra => q{polar_np_dedicated_dbuser_names = 'd_obs/*'}));
$node->start;

my $np = PolarNativePooler->new($node);

$node->safe_psql('postgres', 'CREATE DATABASE d_obs');

# An ordinary backend, which takes no session slot.
my $watch = $np->psql_session(dbname => 'd_obs');
$watch->query_safe('CREATE EXTENSION faultinjector');

# Pooled: holds one backend while held, and leaves the other to the rest.
my $signaller = $np->psql_session;

# Starts pg_terminate_backend($sid) and returns once it is held at $fault.
sub hold_terminate
{
	my ($sid, $fault) = @_;

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'suspend')]);
	$signaller->query_until(qr/signalling/,
		"\\echo signalling\nSELECT pg_terminate_backend($sid);\n");
	$watch->query_safe(qq[SELECT wait_until_triggered_fault('$fault', 1)]);
	return;
}

# Releases the held pg_terminate_backend() and returns its result and
# warning.
sub release_terminate
{
	my ($fault) = @_;

	$watch->query_safe(qq[SELECT inject_fault('$fault', 'reset')]);
	$signaller->{stderr} = '';
	my $out = $signaller->query('');
	my $warning = $signaller->{stderr};
	$signaller->{stderr} = '';
	return ($out, $warning);
}

sub quit_session
{
	my ($c, $sid) = @_;

	$c->quit;
	$np->wait_for_in_session($watch,
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0');
	return;
}

#
# 1. The session quits after the key was read, and a new one takes the slot
#    before the signal is queued.
#
my $c = $np->psql_session;
my $old_sid = $c->query_safe('SELECT pg_backend_pid()');

hold_terminate($old_sid, 'polar_np_send_signal_locking');
quit_session($c, $old_sid);

# New sessions take the free slots in turn.
my $newcomer = $np->psql_session;
my $sid = '';
foreach (1 .. 2 * $node->safe_psql('postgres', 'SHOW max_connections'))
{
	$sid = $newcomer->query_safe("\\c\nSELECT pg_backend_pid()");
	last if $sid eq $old_sid;
}
is($sid, $old_sid, 'slot reuse: a new session took the slot');

my ($out, $warning) = release_terminate('polar_np_send_signal_locking');
is($out, 'f', 'slot reuse: pg_terminate_backend() refused');
like(
	$warning,
	qr/PID $old_sid is not a PostgreSQL backend process/,
	'slot reuse: the session is gone');

# The dispatcher has acted on a queued SIGTERM once it passes this on.
$signaller->query_safe('SELECT 1');
$newcomer->{stderr} = '';
$out = eval { scalar $newcomer->query('SELECT current_database()') };
is($newcomer->{stderr} eq '' ? $out : $newcomer->{stderr},
	'postgres', 'slot reuse: the session that took the slot is untouched');
eval { $newcomer->quit };

#
# 2. The session quits after its role was read, and its slot stays free.
#
$c = $np->psql_session;
$sid = $c->query_safe('SELECT pg_backend_pid()');

hold_terminate($sid, 'polar_np_send_signal_locking');
quit_session($c, $sid);

($out, $warning) = release_terminate('polar_np_send_signal_locking');
is($out, 'f', 'released after the role read: pg_terminate_backend() refused');
like(
	$warning,
	qr/PID $sid is not a PostgreSQL backend process/,
	'released after the role read: the session is gone');

#
# 3. The session quits before its role is read.
#
$c = $np->psql_session;
$sid = $c->query_safe('SELECT pg_backend_pid()');

hold_terminate($sid, 'polar_np_get_roleid_locking');
quit_session($c, $sid);

($out, $warning) = release_terminate('polar_np_get_roleid_locking');
is($out, 'f',
	'released before the role read: pg_terminate_backend() refused');
like(
	$warning,
	qr/PID $sid is not a PostgreSQL backend process/,
	'released before the role read: the session is gone');

#
# 4. A new client's session has its slot, id and key, and is held before the
#    dispatcher publishes it.
#
# Dedicated, so it runs while the dispatcher is held.
my $dedicated = $np->psql_session(dbname => 'd_obs');
my $user = $dedicated->query_safe('SELECT current_user');

# Slots are taken in turn: the next client takes the one after this.
$c = $np->psql_session;
$sid = $c->query_safe('SELECT pg_backend_pid()');
quit_session($c, $sid);
my $next = $sid + 1;

$watch->query_safe(
	q[SELECT inject_fault('polar_np_session_create_locking', 'suspend')]);
my $sock = wire_open($node);
$watch->query_safe(
	q[SELECT wait_until_triggered_fault('polar_np_session_create_locking', 1)]
);

$dedicated->{stderr} = '';
$out = $dedicated->query("SELECT pg_terminate_backend($next)");
is($out, 'f', 'unpublished session: pg_terminate_backend() refused');
like(
	$dedicated->{stderr},
	qr/PID $next is not a PostgreSQL backend process/,
	'unpublished session: no session found');

$watch->query_safe(
	q[SELECT inject_fault('polar_np_session_create_locking', 'reset')]);
my $res = eval {
	wire_login($sock, $user);
	wire_exchange($sock, wire_query('SELECT pg_backend_pid()'));
} // { error => $@ };
is($res->{error} // $res->{rows}[0],
	$next, 'unpublished session: the client is left alone');
close $sock;

$_->quit foreach $watch, $signaller, $dedicated;

is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$np->assert_clean_log;
$node->stop;

done_testing();
