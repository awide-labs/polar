# Shared Server: every client is sent its ParameterStatus values.
#
#   1. a new client is told the server version, on a fresh backend and on a
#      reused one, and psql's \d works;
#   2. a client is told about its own SET and RESET, although under fifo its
#      session leaves the backend before ReadyForQuery;
#   3. a client is told a value the backend last sent to another client;
#   4. a client is not told another client's value;
#   5. a standby's client is told in_hot_standby went off after a promotion,
#      although the backend turned it off in another client's turn.
#
# psql shows two ParameterStatus values: SERVER_VERSION_NUM, set at connect,
# and ENCODING, updated from client_encoding after every query.  It shows no
# in_hot_standby, so 5 reads ParameterStatus itself.  One backend serves
# each pool, so its clients take turns on it.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use IO::Select;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

my $node = PostgreSQL::Test::Cluster->new('ss_parameter_status');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', ss_conf(backend_max_count => 1));
$node->start;

my $ss = PolarSharedServer->new($node);

# Reads $n bytes from $sock.
sub read_bytes
{
	my ($sock, $n) = @_;
	my $sel = IO::Select->new($sock);
	my $buf = '';

	while (length($buf) < $n)
	{
		$sel->can_read($PostgreSQL::Test::Utils::timeout_default)
		  or die 'timed out waiting for the server';
		sysread($sock, $buf, $n - length($buf), length($buf))
		  or die "connection lost: $!";
	}
	return $buf;
}

# Sends $msg and reads up to ReadyForQuery.  Returns the ParameterStatus
# values that came back in "told", and the first column of each row in
# "rows".
sub exchange
{
	my ($sock, $msg) = @_;
	my %res = (told => {}, rows => []);

	defined syswrite($sock, $msg) or die "could not send: $!";
	while (1)
	{
		my ($type, $len) = unpack('a N', read_bytes($sock, 5));
		my $body = read_bytes($sock, $len - 4);

		die "server error: $body" if $type eq 'E';
		if ($type eq 'S')
		{
			my ($name, $value) = split(/\0/, $body, -1);

			$res{told}{$name} = $value;
		}
		push @{ $res{rows} }, unpack('x2 N/a', $body) if $type eq 'D';
		return \%res if $type eq 'Z';
	}
}

# Connects without libpq.  Every such client has the same startup packet,
# so they all share one pool.
sub raw_connect
{
	my ($node, $user) = @_;
	my $sock = IO::Socket::UNIX->new(
		Type => SOCK_STREAM,
		Peer => $node->host . '/.s.PGSQL.' . $node->port
	) or die "could not connect to the node: $!";
	my $startup = pack('N', 3 << 16) . "user\0$user\0database\0postgres\0\0";

	return ($sock,
		exchange($sock, pack('N', length($startup) + 4) . $startup));
}

sub raw_query
{
	my ($sock, $sql) = @_;

	return exchange($sock, 'Q' . pack('N', length($sql) + 5) . "$sql\0");
}

$node->safe_psql('postgres', 'CREATE TABLE ps_t (a int)');

# 1. Server version, which psql picks its catalog queries by.
my $first = $ss->psql_session();
my $second = $ss->psql_session();
my $version = $first->query_safe('SHOW server_version_num');

is($first->query_safe('\echo :SERVER_VERSION_NUM'),
	$version, 'first client: told the server version');
is($second->query_safe('\echo :SERVER_VERSION_NUM'),
	$version, 'second client: told the server version');
is(backend_pid($second), backend_pid($first),
	'both clients served by one backend');

my ($described) = $first->query('\d ps_t');
like($described, qr/^a\|integer\|/, '\d describes a table');
$first->{stderr} = '';

# 2. The client's own SET.
my $encoding = $first->query_safe('SHOW client_encoding');

$first->query_safe("SET client_encoding = 'LATIN1'");
is($first->query_safe('\echo :ENCODING'), 'LATIN1', 'SET: client told');

# 3. LATIN1 is what the backend last sent, to the first client.
$second->query_safe("SET client_encoding = 'LATIN1'");
is($second->query_safe('\echo :ENCODING'),
	'LATIN1', 'SET of a value sent to another client: client told');

$first->query_safe('SELECT 1');
is($first->query_safe('\echo :ENCODING'),
	'LATIN1', 'value kept across the other client\'s turn');

$first->query_safe('RESET client_encoding');
is($first->query_safe('\echo :ENCODING'), $encoding, 'RESET: client told');

# 4. Both clients were sent LATIN1 by this backend before this one came.
my $third = $ss->psql_session();

is(backend_pid($third), backend_pid($first),
	'third client on the same backend');
is($third->query_safe('\echo :ENCODING'),
	$encoding, 'third client: not told another client\'s value');

$_->quit foreach ($first, $second, $third);

# 5. After a promotion, the first idle point on each backend turns
# in_hot_standby off.  On this backend that is the first client's.  The poll
# runs in psql's pool, on another backend.
my $standby = PostgreSQL::Test::Cluster->new('ss_parameter_status_standby');

$node->polar_create_slot($standby->name);
$standby->polar_init_standby($node);
$standby->append_conf('postgresql.conf', ss_conf(backend_max_count => 1));
$standby->start;

my $user = $node->safe_psql('postgres', 'SELECT current_user');
my ($taker, $at_start) = raw_connect($standby, $user);
my ($waiter) = raw_connect($standby, $user);
my $told;

is($at_start->{told}{in_hot_standby},
	'on', 'standby client: told in_hot_standby on');
is( raw_query($waiter, "SELECT $backend_pid_sql")->{rows}[0],
	raw_query($taker, "SELECT $backend_pid_sql")->{rows}[0],
	'both standby clients served by one backend');

$standby->promote;
$standby->poll_query_until('postgres', 'SELECT NOT pg_is_in_recovery()')
  or die 'timed out waiting for the promotion';

$told = raw_query($taker, 'SELECT 1')->{told};
is($told->{in_hot_standby},
	'off', 'promotion: client whose turn turned it off told');
$told = raw_query($waiter, 'SELECT 1')->{told};
is($told->{in_hot_standby},
	'off', 'promotion: client told though another\'s turn turned it off');
$told = raw_query($waiter, 'SELECT 1')->{told};
ok(!exists $told->{in_hot_standby}, 'promotion: told only once');

foreach my $sock ($taker, $waiter)
{
	syswrite($sock, 'X' . pack('N', 4));
	close($sock);
}

$ss->assert_clean_log();
PolarSharedServer->new($standby)->assert_clean_log();

$standby->stop;
$node->stop;

done_testing();
