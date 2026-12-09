# Native Pooler: a backend switching into a session restores the session's
# settings without the session's lock.  Restoring a client_encoding that
# needs a conversion reads pg_proc, which here waits while another client has
# it locked.  Meanwhile a cancel request for the session is answered, and the
# dispatcher, which acts on such requests itself, goes on serving its other
# clients.

use strict;
use warnings;
use IO::Select;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('np_switch_table_lock');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', np_conf(backend_max_count => 4));
# Its workers could wait for pg_proc too.
$node->append_conf('postgresql.conf', "autovacuum = off\n");
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');
$node->safe_psql('postgres',
	"CREATE DATABASE np_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");

# Each in a pool of its own.
my ($client, $login) = wire_connect($node, $user, database => 'np_utf8');
my $other = wire_connect($node, $user);
my $locker = $np->psql_session(dbname => 'np_utf8');

wire_exchange($client, wire_query(q{SET client_encoding = 'LATIN1'}));

# VACUUM FULL empties every backend's pg_proc cache, so whichever backend
# the client moves to reads the conversion functions again.
$locker->query_safe('VACUUM FULL pg_proc');
$locker->query_safe('BEGIN');
my $locker_pid = backend_pid($locker);
$locker->query_safe('LOCK TABLE pg_proc');

defined syswrite($client, wire_query('SELECT pg_client_encoding()'))
  or die "could not send: $!";
is( $np->wait_for_in_session(
		$locker,
		q{SELECT count(*) FROM pg_locks
		  WHERE relation = 'pg_proc'::regclass AND NOT granted},
		'1'),
	'1',
	'the switch waits for pg_proc');

my $wait = 10;
my $answered = wire_cancel($node, $login->{pid}, $login->{key}, $wait);
ok($answered, 'the cancel request is answered meanwhile');

defined syswrite($other, wire_query('SELECT 1'))
  or die "could not send: $!";
ok( IO::Select->new($other)->can_read($wait),
	'another client is served meanwhile');

# A dispatcher stuck on the session's lock would not pass a COMMIT on.
if ($answered)
{
	$locker->query_safe('COMMIT');
}
else
{
	kill 'TERM', $locker_pid;
}

my $res = wire_reply($client);
is($res->{rows}[0], 'LATIN1',
	'the statement runs in the session\'s encoding');
is($res->{error}, undef,
	'the cancel request sent during the switch is dropped');
is(wire_reply($other)->{rows}[0], '1', 'the other client gets its answer');

foreach my $sock ($client, $other)
{
	syswrite($sock, wire_msg('X', ''));
	close($sock);
}
eval { $locker->quit };

$np->assert_clean_log([ qr/stuck spinlock/, 'no stuck spinlock' ]);
$node->stop;

done_testing();
