# Native Pooler: a backend leaving a session saves the session's settings
# only when they are the session's, and puts its own back in any case.
#
# An ERROR while the backend switches into a session fails the client's
# statement and leaves the session's settings as they were, as an ERROR
# leaves a connection's settings in PostgreSQL.  Restoring a client_encoding
# that needs a conversion reads pg_proc; here it waits while another client
# has it locked, until the session's lock_timeout expires:
#
#   1. a simple query;
#   2. Parse, Bind, Execute and Sync in one write, the rest of which is
#      skipped up to the Sync after the error.
#
#   3. A client quits inside a transaction, so its backend handles its
#      Terminate; the next session on that backend has its own settings.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('np_leave_session_settings');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', np_conf(backend_max_count => 4));
# Its workers could wait for pg_proc too.
$node->append_conf('postgresql.conf', "autovacuum = off\n");
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');
$node->safe_psql('postgres',
	"CREATE DATABASE np_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");

my $client = wire_connect($node, $user, database => 'np_utf8');
my $locker = $np->psql_session(dbname => 'np_utf8');
my $settings = q{SELECT pg_client_encoding(), current_setting('search_path'),
  current_setting('work_mem'), current_setting('lock_timeout')};
my $expected = 'LATIN1|x|7MB|500ms';

sub backend_of
{
	my ($sock) = @_;

	return wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
}

# lock_timeout comes first in the session's list, so it is in force when the
# client_encoding check waits.
wire_exchange($client, wire_query($_))
  foreach (
	q{SET lock_timeout = '500ms'},
	q{SET work_mem = '7MB'},
	q{SET client_encoding = 'LATIN1'},
	q{SET search_path = 'x'});
is(wire_exchange($client, wire_query($settings))->{rows}[0],
	$expected, 'the session has its settings');

# VACUUM FULL empties every backend's pg_proc cache, so whichever backend
# the client moves to reads the conversion functions again.
sub lock_pg_proc
{
	$locker->query_safe('VACUUM FULL pg_proc');
	$locker->query_safe('BEGIN');
	$locker->query_safe('LOCK TABLE pg_proc');
	return;
}

# 1. A simple query.
lock_pg_proc();
like(
	wire_exchange($client, wire_query($settings))->{error},
	qr/canceling statement due to lock timeout/,
	'simple query: the switch fails with the lock timeout');
$locker->query_safe('COMMIT');
is(wire_exchange($client, wire_query($settings))->{rows}[0],
	$expected, 'simple query: the session keeps its settings');

# 2. A pipeline.
lock_pg_proc();
my $res = wire_exchange($client,
	wire_parse($settings) . wire_bind() . wire_execute() . wire_sync());
like(
	$res->{error},
	qr/canceling statement due to lock timeout/,
	'pipeline: the switch fails with the lock timeout');
is_deeply($res->{rows}, [], 'pipeline: the rest is skipped');
$locker->query_safe('COMMIT');
is(wire_exchange($client, wire_query($settings))->{rows}[0],
	$expected, 'pipeline: the session keeps its settings');

syswrite($client, wire_msg('X', ''));
close($client);
$locker->quit;

# 3. A client quits inside a transaction, in a pool of its own: the pool's
#    one backend serves the next client.
my %pool = (application_name => 'np_leave_quit');
my $show =
  q{SELECT current_setting('work_mem'), current_setting('search_path')};
my $quitter = wire_connect($node, $user, %pool);
my $backend = backend_of($quitter);
my $defaults = wire_exchange($quitter, wire_query($show))->{rows}[0];
my $sid =
  wire_exchange($quitter, wire_query('SELECT pg_backend_pid()'))->{rows}[0];

wire_exchange($quitter, wire_query($_))
  foreach (q{SET work_mem = '7MB'}, q{SET search_path = 'x'}, 'BEGIN');
syswrite($quitter, wire_msg('X', ''));
close($quitter);
# The dispatcher drops the session once the backend has answered the 'X'.
is( $np->wait_for(
		"SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0'),
	'0',
	'quit: the session is gone');

my $next = wire_connect($node, $user, %pool);
is(backend_of($next), $backend, 'quit: the next session has its backend');
is(wire_exchange($next, wire_query($show))->{rows}[0],
	$defaults, 'quit: the next session has its own settings');
syswrite($next, wire_msg('X', ''));
close($next);

$np->assert_clean_log();
$node->stop;

done_testing();
