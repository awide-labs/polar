# Shared Server: a session ends with its dedicated backend.
#
# A dedicated backend keeps the session's state in its own memory: plans it
# prepared, the search path, chunks that went to a fallback when the pool was
# full.  When the backend exits, that memory is gone, so the session must end
# with it, as it does with an ordinary backend.  It must not be reattached to
# another backend, which the dispatcher does to drop the temporary tables of a
# session left open.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

plan skip_all => 'no fault injector'
  unless check_pg_config('#define FAULT_INJECTOR 1');

my $node = PostgreSQL::Test::Cluster->new('ss_dedicated_backend_exit');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	ss_conf(
		backend_max_count => 4,
		extra => q{polar_ss_dedicated_dbuser_names = 'd1/*'}));
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE d1');

my $ss = PolarSharedServer->new($node);

# On an ordinary backend, which switches to no shared session, so its
# statements do not hit the fault point counted below.
my $watch = $ss->psql_session(dbname => 'd1');
$watch->query_safe('CREATE EXTENSION faultinjector');

# The temporary table dedicates the backend and gives the session a
# temporary schema, which the exiting backend leaves recorded.
my $client = $ss->psql_session;
$client->query_safe('CREATE TEMP TABLE t(i int)');
is( $ss->wait_log_count(
		qr/polar shared server set dedicated from non ONCOMMIT_DROP temp table/,
		1),
	1,
	'backend dedicated');
my $sid = $client->query_safe('SELECT pg_backend_pid()');

# From here on, a hit is a backend switching to a shared session, and the
# client's session is the only one left.
$watch->query_safe(
	q[SELECT inject_fault_infinite('polar_ss_session_activated', 'skip')]);

is($watch->query_safe("SELECT pg_terminate_backend($sid)"),
	't', 'backend terminated');

# The dispatcher releases the session last, after any backend it was
# reattached to has closed it.
is( $ss->wait_for_in_session(
		$watch, "SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0'
	),
	'0',
	'session released');

my ($hits) = $watch->query_safe(
	q[SELECT inject_fault('polar_ss_session_activated', 'status')]) =~
  /num times hit:'(\d+)'/;
is($hits, 0, 'session not reattached to another backend');

$watch->query_safe(
	q[SELECT inject_fault('polar_ss_session_activated', 'reset')]);

# The idle client reads what was sent to it at its next command.
$client->{stderr} = '';
$client->{stdin} .= "SELECT 1;\n";
$client->{run}->finish;
like(
	$client->{stderr},
	qr/FATAL:  terminating connection due to administrator command/,
	'client told why');

is( $node->safe_psql(
		'postgres',
		q{SELECT count(*) FROM pg_class
		  WHERE relname = 't' AND relpersistence = 't'}),
	'0',
	'temporary table dropped');

$watch->quit;

$ss->assert_clean_log;

$node->stop;

done_testing();
