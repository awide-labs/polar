# Native Pooler: a backend leaving a session must not request a safe snapshot
# while holding the session's spinlock.  The snapshot can wait for a writer,
# while that same writer's pg_cancel_backend() waits for the spinlock.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;
use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_switch_out_snapshot');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 1,
		extra => q{polar_np_dedicated_dbuser_names = 'postgres/*'
shared_preload_libraries = 'polar_monitor'}));
$node->start;
$node->safe_psql('postgres',
	q{CREATE DATABASE np_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'});
$node->safe_psql(
	'np_utf8', q{
	CREATE EXTENSION polar_monitor;
	CREATE TABLE snapshot_writer (n integer);
});

my $np = PolarNativePooler->new($node);

sub marked
{
	my ($text, $marker) = @_;

	return $text =~ /^$marker\r?$/m;
}

# Whether a background psql has printed a marker placed after its query.
# query_until() returns and clears everything already read, so include that
# output rather than losing a fast answer.
sub answered
{
	my ($session, $marker, $seconds, $already_read) = @_;

	$already_read //= '';
	return 1 if marked($already_read, $marker);
	foreach (1 .. 10 * $seconds)
	{
		$session->{run}->pump_nb;
		return 1 if marked($already_read . $session->{stdout}, $marker);
		usleep(100_000);
	}
	return 0;
}

# Control on ordinary backends. Observe the reader waiting for this writer
# using PostgreSQL's safe-snapshot blocker list, then let the writer finish.
{
	$node->safe_psql('postgres', 'CREATE TABLE snapshot_control (n integer)');
	my $writer = $np->psql_session;
	my $reader = $np->psql_session;
	my $reader_pid = backend_pid($reader);
	$writer->query_safe('BEGIN ISOLATION LEVEL SERIALIZABLE READ WRITE');
	$writer->query_safe('INSERT INTO snapshot_control VALUES (1)');
	$reader->query_safe(
		'BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY DEFERRABLE');
	$reader->query_until(qr/requesting snapshot/,
		"\\echo requesting snapshot\nSELECT 42;\n");
	is( $np->wait_for_in_session(
			$writer,
			"SELECT pg_backend_pid() = ANY(pg_safe_snapshot_blocking_pids($reader_pid))",
			't'),
		't',
		'control: the reader is waiting for the open writer to finish');
	$writer->query_safe('COMMIT');
	is($reader->query_safe('COMMIT'),
		'42', 'control: the reader completes once the writer commits');
	$_->quit foreach $writer, $reader;
}

my $writer;
{
	local $ENV{PGAPPNAME} = 'np_snapshot_writer';
	$writer = $np->psql_session(dbname => 'np_utf8');
}
# Serializable transaction entries use MySessionPid, which is the shared
# session's ID rather than the executor's PID.
my $writer_sid = $writer->query_safe('SELECT pg_backend_pid()');

my $client;
{
	local $ENV{PGAPPNAME} = 'np_snapshot_victim';
	local $ENV{PGCLIENTENCODING} = 'UTF8';
	# These remain the backend's own reset settings.  The SET commands below
	# make the session read committed, so only putting the backend's settings
	# back during switch-out needs a safe snapshot.
	local $ENV{PGOPTIONS} = '-c default_transaction_isolation=serializable '
	  . '-c default_transaction_read_only=on -c default_transaction_deferrable=on';
	$client = $np->psql_session(dbname => 'np_utf8');
}
$client->query_safe(
	q{
	SET default_transaction_isolation = 'read committed';
	SET default_transaction_read_only = off;
	SET default_transaction_deferrable = off;
	SET client_encoding = 'LATIN1';
});
is( $client->query_safe(
		q{SELECT pg_client_encoding(),
	  current_setting('transaction_isolation'),
	  current_setting('transaction_read_only'),
	  current_setting('transaction_deferrable')}),
	'LATIN1|read committed|off|off',
	'the session differs from the backend\'s serializable deferrable defaults'
);
my $sid = $client->query_safe('SELECT pg_backend_pid()');
my $client_pid = backend_pid($client);

$writer->query_safe('BEGIN ISOLATION LEVEL SERIALIZABLE READ WRITE');
$writer->query_safe('INSERT INTO snapshot_writer VALUES (1)');

# The statement itself runs read committed.  Its switch-out restores the
# backend's serializable read-only deferrable defaults before client_encoding,
# whose GUC_ASSIGN_IN_TRANS transaction can request a safe snapshot.  A fix
# may instead avoid that snapshot, so client completion is also a pass.
my $client_output = $client->query_until(qr/switching/,
	"\\echo switching\nSELECT pg_client_encoding();\n\\echo client_finished\n"
);
my $waiting = '';
if (!marked($client_output, 'client_finished'))
{
	foreach (1 .. 100)
	{
		$waiting = $writer->query_safe(
			"SELECT $writer_sid = ANY(pg_safe_snapshot_blocking_pids($sid))");
		last if $waiting eq 't';
		$client->{run}->pump_nb;
		last if marked($client_output . $client->{stdout}, 'client_finished');
		usleep(100_000);
	}
}
if (marked($client_output . $client->{stdout}, 'client_finished'))
{
	# query('') waits for banners on stdout and stderr, so earlier diagnostics
	# cannot still be in the other pipe.
	$client_output .= $client->query('');
	like($client_output, qr/^LATIN1\r?$/m,
		'switch-out finished with the session\'s encoding');
	is($client->{stderr}, '', 'switch-out finished without diagnostics');
	# The writer's open transaction keeps its backend busy.  The one idle
	# pooled backend must therefore be the one this client just released.
	is( $writer->query_safe(
			q{SELECT n_idle_backends = 1
		  AND n_dedicated_backends = 0 FROM polar_stat_dispatcher()}),
		't',
		'the completed client released its pooled backend');
}
else
{
	is($waiting, 't', 'switch-out is waiting for the writer to finish');
}

# The writer cannot COMMIT until its own statement returns.  If switch-out
# holds the session lock, this cancel cannot acquire it and the two backends
# wait for each other.  PostgreSQL's deadlock detector does not cover this
# spinlock, so bound the check and break a deadlock with SIGTERM below.
my $cancel_output = $writer->query_until(qr/cancelling/,
	"\\echo cancelling\nSELECT pg_cancel_backend($sid);\n\\echo cancel_finished\n"
);
my $cancelled = answered($writer, 'cancel_finished', 10, $cancel_output);
ok($cancelled,
	'the writer can signal the session without waiting for its lock');

if ($cancelled)
{
	$cancel_output .= $writer->query('');
	like($cancel_output, qr/^t\r?$/m, 'the cancel returned true');
	is($writer->{stderr}, '', 'the cancel produced no diagnostics');
}
else
{
	kill 'TERM', $client_pid;
	ok($np->wait_gone($client_pid),
		'cleanup: terminating the snapshot waiter breaks the deadlock');
	ok( answered($writer, 'cancel_finished', 10),
		'cleanup: the signaller returns once the exiting backend releases the lock'
	);
}

eval { $client->{run}->kill_kill };
# A cancel that found the session exiting can warn; it is not the ROLLBACK's.
$writer->query('ROLLBACK');
$writer->{stderr} = '';
$writer->quit;

$np->assert_clean_log([ qr/stuck spinlock/, 'no stuck spinlock' ]);
$node->stop;
done_testing();
