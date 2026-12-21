# Native Pooler: a client disconnects in the middle of COPY FROM STDIN, so
# the dispatcher ends its session with a Terminate of its own.  The pooled
# backend must roll the COPY back, close the session and stay in the pool.
#
#  1. The client half-closes its socket after two rows and reads to the end;
#  2. the same with a COPY sent as extended-protocol messages;
#  3. the client closes its socket after two rows;
#  4. the client sends a Terminate after two rows, as PQfinish() does.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('np_copy_disconnect');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', np_conf(backend_max_count => 1));
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');

$node->safe_psql('postgres', 'CREATE TABLE copy_target (i int)');

# Logs in to a pool of its own, starts the COPY and sends two rows.  Returns
# the connection, its session id and the pid of its backend.
sub start_copy
{
	my ($pool, $copy) = @_;
	my ($sock, $login) =
	  wire_connect($node, $user, application_name => $pool);
	my $pid = wire_backend_pid($sock);

	defined syswrite($sock, $copy) or die "could not send: $!";
	while (1)
	{
		my ($type) = wire_read_message($sock);

		last if $type eq 'G';
		die "COPY did not start: '$type'" if $type eq 'E' || $type eq 'Z';
	}
	defined syswrite($sock, wire_msg('d', "1\n") . wire_msg('d', "2\n"))
	  or die "could not send: $!";

	return ($sock, $login->{pid}, $pid);
}

# Reads until the server closes the connection.  Returns the errors read, as
# "severity: message", and why reading stopped.
sub read_to_end
{
	my ($sock) = @_;
	my @errors;

	while (1)
	{
		my ($type, $body) = eval { wire_read_message($sock) };

		return (\@errors, $@) unless defined $type;
		next unless $type eq 'E';

		my %field = $body =~ /(.)([^\0]*)\0/g;
		push @errors, "$field{V}: $field{M}";
	}
}

sub check_after
{
	my ($name, $pool, $sid, $pid) = @_;

	is( $np->wait_for(
			"SELECT count(*) FROM pg_stat_activity WHERE pid = $sid", '0'),
		'0',
		"$name: the session was closed");
	is($node->safe_psql('postgres', 'SELECT count(*) FROM copy_target'),
		'0', "$name: the COPY loaded nothing");

	my $next = wire_connect($node, $user, application_name => $pool);
	is(wire_backend_pid($next), $pid,
		"$name: the backend serves the pool again");
	close($next);
	return;
}

#
# 1, 2. Half-close.  After its error the extended-protocol COPY skips
#    messages up to a Sync, and the Terminate ends the skip.
#
my $copy = 'COPY copy_target FROM STDIN';

foreach my $case (
	[ 'half-close', 'np_copy_eof', wire_query($copy) ],
	[
		'extended half-close',
		'np_copy_eof_extended',
		wire_parse($copy) . wire_bind() . wire_execute() . wire_sync()
	])
{
	my ($name, $pool, $start) = @$case;
	my ($sock, $sid, $pid) = start_copy($pool, $start);

	shutdown($sock, 1) or die "could not shut down: $!";
	my ($errors, $end) = read_to_end($sock);
	like($end, qr/connection lost/,
		"$name: the server closed the connection");
	is_deeply([ grep { /^FATAL/ } @$errors ], [], "$name: no FATAL");
	close($sock);

	check_after($name, $pool, $sid, $pid);
}

#
# 3. Close.  The answers to the client are dropped.
#
my ($sock, $sid, $pid) = start_copy('np_copy_close', wire_query($copy));
close($sock);
check_after('close', 'np_copy_close', $sid, $pid);

#
# 4. Terminate.  Inside a COPY the backend does not accept one, so the
#    dispatcher drops it and sends its own, after a CopyFail.
#
($sock, $sid, $pid) = start_copy('np_copy_terminate', wire_query($copy));
defined syswrite($sock, wire_msg('X', '')) or die "could not send: $!";
my ($errors, $end) = read_to_end($sock);
like($end, qr/connection lost/,
	'terminate: the server closed the connection');
is_deeply([ grep { /^FATAL/ } @$errors ], [], 'terminate: no FATAL');
close($sock);
check_after('terminate', 'np_copy_terminate', $sid, $pid);

$np->assert_clean_log;
$node->stop;

done_testing();
