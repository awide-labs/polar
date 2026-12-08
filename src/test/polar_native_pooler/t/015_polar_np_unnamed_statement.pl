# Native Pooler: the unnamed statement belongs to the session, not to the
# backend that parsed it.
#
#   1. a statement executed again after its session moved runs again;
#   2. a client that binds its own statement on the backend another client
#      parsed one on runs its own;
#   3. a statement described after its session moved is described;
#   4. a simple query, a failed Parse and a Close each drop the statement,
#      although they run on another backend than the Parse;
#   5. a literal keeps the standard_conforming_strings it was parsed with;
#   6. a statement whose result columns changed since Parse is refused, as
#      without Native Pooler;
#   7. settings changed after the Parse, by the session or by a reload, do
#      not reach the statement, and a 'now' literal keeps the Parse's time;
#   8. on a single backend, another client's query in between does not drop
#      it;
#   9. a session that closes in a transaction block leaves no statement for
#      the next client.
#
# psql cannot bind the unnamed statement, so the clients speak the protocol
# themselves.  1 to 7 run in a pool of two backends, which consecutive round
# trips take in turn; 8 and 9 in a pool of one, kept apart by the startup
# packet's application_name.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

my $node = PostgreSQL::Test::Cluster->new('np_unnamed_statement');
$node->polar_init_primary;
$node->append_conf('postgresql.conf', np_conf(backend_max_count => 2));
$node->start;

my $np = PolarNativePooler->new($node);
my $user = $node->safe_psql('postgres', 'SELECT current_user');

sub backend_of
{
	my ($sock) = @_;

	return wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
}

my $missing = qr/unnamed prepared statement does not exist/;

$node->safe_psql('postgres', 'CREATE TABLE np_unnamed (who text)');

my $ca = wire_connect($node, $user);
my $cb = wire_connect($node, $user);
my $cc = wire_connect($node, $user);

# c's statement holds the pool's backend, so a has to wait for one, and the
# dispatcher starts the second.
defined syswrite($cc, wire_query('SELECT pg_sleep(1)'))
  or die "could not send: $!";
wire_exchange($ca, wire_query('SELECT 1'));
wire_reply($cc);

# Two simple queries, one on each backend, which drop whatever unnamed
# statement either holds.  The next round trip goes to the first one again.
sub on_both_backends
{
	my ($case) = @_;
	my $first = backend_of($cc);

	isnt(backend_of($cc), $first, "$case: round trips alternate backends");
	return;
}

# 1. Executed again after the move.
on_both_backends('again');
my $res = wire_exchange($ca,
	    wire_parse("SELECT \$1::int + 1, $backend_pid_sql")
	  . wire_bind('41')
	  . wire_execute()
	  . wire_sync());
my ($sum, $parsed_on) = split /\|/, $res->{rows}[0];

is($sum, 42, 'again: first execution');
$res = wire_exchange($ca, wire_bind('1') . wire_execute() . wire_sync());
is($res->{error}, undef, 'again: no error after the move');
my ($again, $moved_to) = split /\|/, ($res->{rows}[0] // '');
is($again, 2, 'again: executed with the new parameter');
isnt($moved_to, $parsed_on, 'again: executed on the other backend');

# 2. b binds on the backend a parsed its INSERT on.
on_both_backends('another client');
wire_exchange($ca,
	wire_parse(q{INSERT INTO np_unnamed VALUES ('a')}) . wire_sync());
wire_exchange($cb,
	wire_parse('SELECT count(*) FROM np_unnamed') . wire_sync());
$res = wire_exchange($cb, wire_bind() . wire_execute() . wire_sync());
is($res->{tag}, 'SELECT 1', 'another client: b runs its own statement');
is_deeply($res->{rows}, [0], 'another client: b counts no row');
$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
is($res->{tag}, 'INSERT 0 1', 'another client: a runs its own statement');
my $rows = q{SELECT coalesce(string_agg(who, ','), '') FROM np_unnamed};
is(wire_exchange($cc, wire_query($rows))->{rows}[0],
	'a', 'another client: the one row is a\'s');

# 3. Described after the move, as psql's \gdesc does.
on_both_backends('describe');
wire_exchange($ca, wire_parse('SELECT $1 + 1 AS n') . wire_sync());
$res = wire_exchange($ca, wire_describe() . wire_sync());
is($res->{error}, undef, 'describe: no error after the move');
is($res->{params}, '23', 'describe: parameter type as Parse resolved it');
is($res->{columns}, 'n:23', 'describe: result column');

# 4. Each drops the statement on the other backend from the Parse.
foreach my $drop (
	[ 'simple query', wire_query('SELECT 2') ],
	[ 'failed Parse', wire_parse('SELEC 2') . wire_sync() ],
	[ 'Close', wire_close() . wire_sync() ])
{
	my ($case, $msg) = @$drop;

	on_both_backends($case);
	wire_exchange($ca, wire_parse('SELECT 1') . wire_sync());
	wire_exchange($ca, $msg);
	$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
	like($res->{error} // '', $missing, "$case: statement dropped");
}

# 5. One literal with standard_conforming_strings off, two commands with it
# on.  A named statement turns it on without dropping the unnamed one.
on_both_backends('scanned as parsed');
my $scs_on = 'SET standard_conforming_strings = on';
wire_exchange($ca, wire_query('SET standard_conforming_strings = off'));
wire_exchange($ca,
	    wire_parse(q{SELECT 'a\'; SELECT 2 --'})
	  . wire_msg('P', "scs\0$scs_on\0" . pack('n', 0))
	  . wire_msg('B', "\0scs\0" . pack('n n n', 0, 0, 0))
	  . wire_execute()
	  . wire_sync());
$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
is($res->{error}, undef, 'scanned as parsed: no error');
is_deeply($res->{rows}, [q{a'; SELECT 2 --}],
	'scanned as parsed: one literal');

# 6. Another client adds a column between the Describe and the Bind, which
# runs on the other backend.
on_both_backends('result changed');
$res = wire_exchange($ca,
	wire_parse('SELECT * FROM np_unnamed') . wire_describe() . wire_sync());
is($res->{columns}, 'who:25', 'result changed: described with one column');
wire_exchange($cc,
	wire_query('ALTER TABLE np_unnamed ADD COLUMN extra int DEFAULT 7'));
my $changed = qr/cached plan must not change result type/;
$res = wire_exchange($ca, wire_describe() . wire_sync());
like($res->{error} // '', $changed, 'result changed: Describe refused');
$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
like($res->{error} // '', $changed, 'result changed: Bind refused');
is_deeply($res->{rows}, [], 'result changed: no row sent');

# 7. Each setting is changed between the Parse and the Bind, which run on the
# same backend, by a named statement in a round trip on the other one, or by
# a reload.  Each would make the text parse differently, or not at all.
my $named = 0;

sub set_by_named
{
	my ($sql) = @_;
	my $name = 'set' . ++$named;

	my $res = wire_exchange($ca,
		    wire_msg('P', "$name\0$sql\0" . pack('n', 0))
		  . wire_msg('B', "\0$name\0" . pack('n n n', 0, 0, 0))
		  . wire_execute()
		  . wire_sync());
	is($res->{tag}, 'SET', "$sql: applied");
	return;
}

sub parsed_before
{
	my ($case, $sql, $change, $want) = @_;

	on_both_backends($case);
	my $res = wire_exchange($ca, wire_parse($sql) . wire_sync());
	is($res->{error}, undef, "$case: parsed");
	$change->();
	$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
	is($res->{error}, undef, "$case: no error");
	is_deeply($res->{rows}, [$want], "$case: as parsed");
	return;
}

my $quote = q{SELECT E'it\'s'};
wire_exchange($ca, wire_query('SET backslash_quote = on'));
parsed_before('backslash_quote', $quote,
	sub { set_by_named('SET backslash_quote = off') }, "it's");
wire_exchange($ca, wire_query('RESET backslash_quote'));
parsed_before('client_encoding', $quote,
	sub { set_by_named(q{SET client_encoding = 'SJIS'}) }, "it's");
wire_exchange($ca, wire_query('RESET client_encoding'));

my $date = q{SELECT date '12/31/2020'};
parsed_before('DateStyle', $date,
	sub { set_by_named(q{SET DateStyle = 'ISO, DMY'}) }, '2020-12-31');
wire_exchange($ca, wire_query('RESET DateStyle'));
parsed_before('reload', $date,
	sub { $np->reload_setting('DateStyle', 'ISO, DMY') }, '2020-12-31');
$np->reload_setting('DateStyle', 'ISO, MDY');

# A literal takes its value at the Parse, a 'now' the Parse's time.
on_both_backends('now');
$res = wire_exchange($ca,
	    wire_parse(q{SELECT timestamptz 'now'})
	  . wire_bind()
	  . wire_execute()
	  . wire_sync());
my $parsed_at = $res->{rows}[0];
$res = wire_exchange($ca, wire_bind() . wire_execute() . wire_sync());
is($res->{rows}[0], $parsed_at, "now: the Parse's time");

# 8 and 9 run in a pool of one backend.
my $cd = wire_connect($node, $user, application_name => 'np_unnamed_one');
my $ce = wire_connect($node, $user, application_name => 'np_unnamed_one');

is(backend_of($ce), backend_of($cd), 'one backend: serves both clients');

# 8. The statement stays d's across e's turn on the same backend.
wire_exchange($cd, wire_parse(q{SELECT 'kept'}) . wire_sync());
wire_exchange($ce, wire_query('SELECT 1'));
$res = wire_exchange($cd, wire_bind() . wire_execute() . wire_sync());
is_deeply($res->{rows}, ['kept'], 'one backend: kept across another turn');

# 9. d closes while the backend still serves it, in a transaction block.
# Waiting for its session to be gone keeps e from queueing behind it, which
# would start another backend.
wire_exchange($cd, wire_query('BEGIN'));
wire_exchange($cd, wire_parse(q{SELECT 'left behind'}) . wire_sync());
syswrite($cd, wire_msg('X', ''));
close($cd);
is( $np->wait_for(
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE application_name = 'np_unnamed_one'}, 1),
	1,
	'closed: session gone');
$res = wire_exchange($ce, wire_bind() . wire_execute() . wire_sync());
like($res->{error} // '',
	$missing, 'closed: nothing left for the next client');

foreach my $sock ($ca, $cb, $cc, $ce)
{
	syswrite($sock, wire_msg('X', ''));
	close($sock);
}

$np->assert_clean_log();

$node->stop;

done_testing();
