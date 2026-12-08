# Native Pooler: a backend leaves its session after an extended-protocol
# Execute, as it does after a simple query.
#
#   1. the backend stays pooled, and the next client's statement runs in its
#      own session, not in the one whose Execute the backend ran last;
#   2. a session's client_encoding is restored on a backend whose last round
#      trip ended with another session's Execute.
#
# 1 runs in a pool of one backend.  2 runs in a UTF8 database, where
# client_encoding needs a conversion, in a pool of two that consecutive round
# trips take in turn.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('np_switch_after_execute');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', np_conf(backend_max_count => 2));
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');
my $execute =
  wire_parse('SELECT 1') . wire_bind() . wire_execute() . wire_sync();

sub backend_of
{
	my ($sock) = @_;

	return wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
}

# 1. Whose session the next statement runs in, and on which backend.
my $ca = wire_connect($node, $user, application_name => 'np_switch_one');
my $cb = wire_connect($node, $user, application_name => 'np_switch_one');
my $whose = q{SELECT pg_backend_pid(), current_setting('work_mem')};
my $backend = backend_of($ca);

is(backend_of($cb), $backend, 'one backend: serves both clients');
wire_exchange($ca, wire_query(q{SET work_mem = '7MB'}));
my $a_own = wire_exchange($ca, wire_query($whose))->{rows}[0];
my $b_own = wire_exchange($cb, wire_query($whose))->{rows}[0];

isnt($a_own, $b_own, 'one backend: the two sessions differ');
wire_exchange($ca, $execute);
is(wire_exchange($cb, wire_query($whose))->{rows}[0],
	$b_own, 'after an Execute: the next client runs in its own session');
is(wire_exchange($ca, wire_query($whose))->{rows}[0],
	$a_own, 'after an Execute: the client that ran it keeps its session');
is(backend_of($cb), $backend, 'after an Execute: the backend stays pooled');

# 2. client_encoding restored on the backend of another session's Execute.
$node->safe_psql('postgres',
	"CREATE DATABASE np_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");

my $cc = wire_connect($node, $user, database => 'np_utf8');
my $cd = wire_connect($node, $user, database => 'np_utf8');
my $ce = wire_connect($node, $user, database => 'np_utf8');

# e's statement holds the pool's backend, so c has to wait for one, and the
# dispatcher starts the second.
defined syswrite($ce, wire_query('SELECT pg_sleep(1)'))
  or die "could not send: $!";
wire_exchange($cc, wire_query('SELECT 1'));
wire_reply($ce);

my $first = backend_of($ce);

isnt(backend_of($ce), $first, 'encoding: round trips alternate backends');

# c sets it on the first backend, d's Execute is the other's last round trip,
# and c arrives there after e's turn on the first.
wire_exchange($cc, wire_query(q{SET client_encoding = 'LATIN1'}));
wire_exchange($cd, $execute);
wire_exchange($ce, wire_query('SELECT 1'));
my $res = wire_exchange($cc, wire_query('SELECT pg_client_encoding()'));

is($res->{rows}[0], 'LATIN1', 'encoding: restored after an Execute');
is($res->{error}, undef, 'encoding: no error');

foreach my $sock ($ca, $cb, $cc, $cd, $ce)
{
	syswrite($sock, wire_msg('X', ''));
	close($sock);
}

$np->assert_clean_log();

$node->stop;

done_testing();
