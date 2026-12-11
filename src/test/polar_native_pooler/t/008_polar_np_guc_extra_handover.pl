# Native Pooler: a session that has changed a GUC with an "extra" survives
# being handed to another backend.
#
# What is checked here:
#
#   1. the handover really happens, so that nothing below passes vacuously;
#   2. the settings that have an extra survive it;
#   3. the value that arrives is the one that was set, and the one in effect;
#   4. the settings that have no extra, which never reached the broken call,
#      still work;
#   5. a command is never read in an encoding the client did not choose:
#      client_encoding arrives with the conversion functions it was set up
#      with, whatever became of the conversion or search_path since;
#   6. a setting that cannot be made again ends the session with a FATAL,
#      and its backend with it: nothing the client pipelined is run, and a
#      client waiting for that backend is still answered; a Terminate cut
#      short by an error saves nothing of the backend's mixed settings as the
#      session's;
#   7. a backend's own client_encoding keeps its own conversion functions
#      after a session that brought others has left;
#   8. the same on 'fifo', the default policy, with two clients taking turns
#      on one backend -- where the switch is between sessions rather than
#      between processes, and reaches the same code;
#   9. nothing in the log was killed by a signal, and no backend was
#      dedicated.
#
# Sections 1 to 4 run in a UTF8 database, so that client_encoding needs a
# conversion; in SQL_ASCII every client encoding is accepted as is.  Sections
# 5 and 6 run in KOI8U, with WIN1251 conversions from test_polar_np_encoding:
# PostgreSQL has none for that pair, so they can be dropped.

use strict;
use warnings;
use IO::Select;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler qw(:DEFAULT :wire);

# A crash takes psql's connection with it, and with restart_after_crash off
# the instance does not come back, so every probe below is wrapped.  The
# timeout covers the whole psql session, connecting included, which alone can
# take most of 30 s on a loaded host, so it is the default one.
my $probe_timeout = $PostgreSQL::Test::Utils::timeout_default;

my $node = PostgreSQL::Test::Cluster->new('np_guc_extra');
$node->polar_init_primary;

my $np = PolarNativePooler->new($node);

# 'disposable' hands the session to another backend after every statement,
# which forces the handover with one client and no timing games.
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 8,
		extra => q{polar_np_session_schedule_policy = 'disposable'}));

$node->start;

$node->safe_psql('postgres',
	"CREATE DATABASE np_utf8 TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");

# Opens a session, runs $set, and then asks more questions on the same
# session.  It is those later statements that pay for the SET: the handover
# happens between them, and the restore of the setting is the first thing the
# arriving backend does.
#
# Returns a hash reference with whatever the session lived long enough to
# answer, the answer to the last of @queries in "shown", so that a dead
# session fails an assertion here rather than aborting the file.
sub set_then_move
{
	my ($set, @queries) = @_;
	my %r;

	$np->ensure_up();
	eval {
		my $session =
		  $np->psql_session(dbname => 'np_utf8', timeout => $probe_timeout);

		$r{before} = backend_pid($session);
		$session->query_safe($set);
		$r{after} = backend_pid($session);
		$r{shown} = $session->query_safe($_) foreach @queries;
		chomp $r{shown};
		$session->quit;
		1;
	} or do { $r{error} = $@ };

	return \%r;
}

#
# 1. Control: the session really is moved between statements.  Every case
#    below would pass on its own if it were not.
#
my $control = set_then_move("SELECT 'control'", 'SHOW search_path');
ok(defined $control->{shown}, 'control: the session answered')
  or diag("session did not answer: $control->{error}");
isnt($control->{after}, $control->{before},
	'control: consecutive statements of one session run on different backends'
);

#
# 2 and 3.  Settings that have an extra; timezone_abbreviations is checked
#    below.  Before the fix each of these killed the backend on the statement
#    after the SET.
#
my @with_extra = (
	[
		'TimeZone', "SET TimeZone = 'Europe/Moscow'",
		'TimeZone', 'Europe/Moscow'
	],
	[ 'DateStyle', "SET DateStyle = 'ISO, DMY'", 'DateStyle', 'ISO, DMY' ],
	[
		'client_encoding', "SET client_encoding = 'LATIN1'",
		'client_encoding', 'LATIN1'
	]);

foreach my $case (@with_extra)
{
	my ($name, $set, $show, $want) = @$case;
	my $r = set_then_move($set, "SHOW $show");

	ok(defined $r->{shown}, "$name: the session survived the handover")
	  or diag("session did not answer: $r->{error}");

  SKIP:
	{
		skip "$name: the session did not survive", 2
		  unless defined $r->{shown};

		isnt($r->{after}, $r->{before},
			"$name: and the statement after the SET ran on another backend");
		is($r->{shown}, $want, "$name: the value survived the move");
	}
}

#
# 3, continued.  SHOW reads only the string.  These read what the arriving
#    backend does with it, through extras that cannot be copied from another
#    backend: TimeZone's points into that backend's timezone cache,
#    timezone_abbreviations' caches such pointers, and client_encoding's
#    needs a conversion that backend has looked up.
#
#    MSK is a dynamic abbreviation: the first use caches its zone in the
#    table, and the second runs on the next backend.
#
my $msk = q{SELECT '2026-01-01 12:00 MSK'::timestamptz =
  '2026-01-01 09:00+00'::timestamptz};
my @in_effect = (
	[
		'TimeZone',
		"SET TimeZone = 'Europe/Moscow'",
		["SELECT '2026-01-01 00:00+00'::timestamptz"],
		'2026-01-01 03:00:00+03'
	],
	[
		'timezone_abbreviations', "SET timezone_abbreviations = 'Default'",
		[ $msk, $msk ], 't'
	],
	[
		'client_encoding', "SET client_encoding = 'LATIN1'",
		['SELECT pg_client_encoding()'], 'LATIN1'
	]);

foreach my $case (@in_effect)
{
	my ($name, $set, $queries, $want) = @$case;
	my $r = set_then_move($set, @$queries);

	is($r->{shown}, $want, "$name: the value is in effect after the move")
	  or diag($r->{error} // '');
}

#
# 4. Control: the settings whose extra pointer is NULL.  They took the other
#    branch of polar_session_guc_copy_extra() and never reached the broken
#    call, so they worked throughout -- which is what made the three above
#    look like a problem with those three settings rather than with the copy.
#
my @without_extra = (
	[ 'search_path', "SET search_path = 'public'", 'search_path', 'public' ],
	[ 'work_mem', "SET work_mem = '5MB'", 'work_mem', '5MB' ],
	[
		'application_name', "SET application_name = 'np_guc_extra'",
		'application_name', 'np_guc_extra'
	]);

foreach my $case (@without_extra)
{
	my ($name, $set, $show, $want) = @$case;
	my $r = set_then_move($set, "SHOW $show");

	is($r->{shown}, $want,
		"$name: a setting with no extra still moves intact");
}

#
# 5. client_encoding in a KOI8U database, set to WIN1251 by clients that speak
#    the protocol themselves, so that the bytes they send are the ones read.
#    The backend a session moves to reads the command before it sets up the
#    session's client_encoding again.
#
my $koi8u = 'np_koi8u';
my $user = $node->safe_psql('postgres', 'SELECT current_user');

$node->safe_psql('postgres',
	"CREATE DATABASE $koi8u TEMPLATE template0 ENCODING 'KOI8U' LOCALE 'C'");
$node->safe_psql(
	$koi8u, q{
	CREATE TABLE probe (id int PRIMARY KEY, val text);
	CREATE SCHEMA elsewhere;
});
foreach my $name ('win1251_to_koi8u', 'koi8u_to_win1251')
{
	my ($from, $to) = map { uc } split /_to_/, $name;

	$node->safe_psql(
		$koi8u, qq{
		CREATE FUNCTION $name(integer, integer, cstring, internal, integer, boolean)
		  RETURNS integer AS '\$libdir/test_polar_np_encoding', '$name'
		  LANGUAGE C STRICT;
		CREATE DEFAULT CONVERSION $name FOR '$from' TO '$to' FROM $name;
	});
}

# 0xC0 is Cyrillic capital A in WIN1251 and small yu in KOI8U.
my $a_win1251 = "\xc0";

sub insert_a
{
	my ($sock, $id) = @_;

	return wire_exchange($sock,
		wire_query("INSERT INTO public.probe VALUES ($id, '$a_win1251')"));
}

# 't' if row $id holds capital A, 'f' if it holds anything else, '' if none.
sub stored_a
{
	my ($id) = @_;

	return $node->safe_psql($koi8u,
		"SELECT val = U&'\\0410' FROM probe WHERE id = $id");
}

sub backend_of
{
	my ($sock) = @_;

	return wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
}

sub closed_by_server
{
	my ($sock) = @_;

	return IO::Select->new($sock)
	  ->can_read($PostgreSQL::Test::Utils::timeout_default)
	  && !sysread($sock, my $buf, 1);
}

# A client with no client_encoding at startup starts in KOI8U, the database's
# encoding.
my $set_win1251 = "SET client_encoding = 'WIN1251'; SELECT $backend_pid_sql";

# Control: the statement after the SET runs on another backend, which reads
# it as WIN1251.
my $ca = wire_connect($node, $user, database => $koi8u);
my $set_pid = wire_exchange($ca, wire_query($set_win1251))->{rows}[0];
my $moved = wire_exchange(
	$ca,
	wire_query(
		"INSERT INTO probe VALUES (1, '$a_win1251') RETURNING $backend_pid_sql"
	));
isnt($moved->{rows}[0],
	$set_pid, 'WIN1251 control: the insert ran on another backend');
is(stored_a(1), 't', 'WIN1251 control: that backend read it as WIN1251');

# Each SET is a transaction of its own, so search_path is saved, and restored,
# before client_encoding.  Restored, it no longer reaches the conversion in
# public.
my $cb = wire_connect($node, $user, database => $koi8u);
wire_exchange($cb, wire_query($_))
  foreach (
	'SET search_path = public',
	"SET client_encoding = 'WIN1251'",
	'SET search_path = elsewhere');
insert_a($cb, 2);
is(stored_a(2), 't', 'search_path changed: insert read as WIN1251');

# The conversion is dropped while the client is idle.
$node->safe_psql($koi8u, 'DROP CONVERSION win1251_to_koi8u');
insert_a($ca, 3);
is(stored_a(3), 't', 'conversion dropped: insert read as WIN1251');

#
# 6. With its function dropped, the conversion cannot be set up at all.  The
#    client sends Parse, Bind, Execute and Sync in one write, which the
#    dispatcher passes on in one, so the backend that refuses the Parse has
#    the rest in its socket.  A second client of the same pool queues its
#    statement for that backend right behind.
#
$np->reload_setting('polar_np_session_schedule_policy', 'fifo');
$node->safe_psql($koi8u,
	"CREATE DEFAULT CONVERSION win1251_to_koi8u FOR 'WIN1251' TO 'KOI8U' FROM win1251_to_koi8u"
);

my %one = (database => $koi8u, application_name => 'np_encoding_one');
my $cc = wire_connect($node, $user, %one);
my $cd = wire_connect($node, $user, %one);

# For the cut-short Terminate below: a pool of its own, set up while the
# conversion still exists.
my %cut = (database => $koi8u, application_name => 'np_encoding_cut');
my $ce = wire_connect($node, $user, %cut);
wire_exchange($ce, wire_query("SET client_encoding = 'WIN1251'"));

my $one_pid = wire_exchange($cc, wire_query($set_win1251))->{rows}[0];
is(backend_of($cd), $one_pid,
	'function dropped: one backend serves both clients');

$node->safe_psql($koi8u, 'DROP FUNCTION win1251_to_koi8u CASCADE');
my $pipeline =
	wire_parse("INSERT INTO probe VALUES (4, '$a_win1251')")
  . wire_bind()
  . wire_execute()
  . wire_sync();
defined syswrite($cc, $pipeline) or die "could not send: $!";
defined syswrite($cd, wire_query("SELECT 'queued'"))
  or die "could not send: $!";

my $refused = wire_reply($cc);
like($refused->{error} // '',
	qr/client_encoding/,
	'function dropped: insert refused, naming client_encoding');
ok(defined $refused->{error} && closed_by_server($cc),
	'function dropped: connection closed');
is( $np->wait_log_count(
		qr/FATAL:  terminating connection because parameter "client_encoding" could not be restored/,
		1),
	1,
	'function dropped: the backend exits with the session');

# A backend that runs the rest can crash, taking the node down.
my $queued = eval { wire_reply($cd) };
is($queued->{rows}[0] // $queued->{error} // $@,
	'queued', 'function dropped: the queued client is answered');
is($np->log_count(qr/unnamed prepared statement does not exist/),
	0, 'function dropped: nothing after the Parse is read');
$np->ensure_up();
is(stored_a(4), '', 'function dropped: nothing stored');

close($cc);
is( $np->wait_for(
		q{SELECT count(*) FROM pg_stat_activity
		  WHERE application_name = 'np_encoding_one'}, 1),
	1,
	'function dropped: session gone');

close($_) foreach ($ca, $cb, $cd);

# The Terminate that ends a session whose restore was cut short is itself cut
# short by an injected error, before the session is closed.  The backend then
# leaves the session as after any error: it must not save its settings, a mix
# of the session's and its own, as the session's, so the session's next
# statement must be refused the same way.
SKIP:
{
	skip 'no fault injector', 4
	  unless check_pg_config('#define FAULT_INJECTOR 1');

	my $watch = $np->psql_session(dbname => $koi8u);
	$watch->query_safe('CREATE EXTENSION faultinjector');

	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_closing', 'error')]);
	my $cut = wire_exchange($ce,
		wire_query("INSERT INTO probe VALUES (5, '$a_win1251')"));
	like(
		$cut->{error} // '',
		qr/fault triggered/,
		'cut short: the Terminate ended in the error');
	$watch->query_safe(
		q[SELECT inject_fault('polar_np_session_closing', 'reset')]);

	my $again = wire_exchange($ce,
		wire_query("INSERT INTO probe VALUES (6, '$a_win1251')"));
	like($again->{error} // '',
		qr/client_encoding/,
		'cut short: the next statement is refused the same way');
	ok(defined $again->{error} && closed_by_server($ce),
		'cut short: connection closed');
	is(stored_a(5) . stored_a(6), '', 'cut short: nothing stored');
	close($ce);
	$watch->quit;
}

#
# 7. A backend's own client_encoding, the pool's startup setting, keeps its
#    own conversion functions after a session that brought others has left.
#    A resolves WIN1251 under a search_path that reaches a marked conversion,
#    on a backend of its own, then moves to B1, whose own functions are the
#    public ones.  V, which never set client_encoding, must still be converted
#    by the public functions on B1.  The marked conversion turns capital A
#    into ASCII 'A'.
#
$node->safe_psql(
	$koi8u, q{
	CREATE FUNCTION win1251_to_koi8u(integer, integer, cstring, internal, integer, boolean)
	  RETURNS integer AS '$libdir/test_polar_np_encoding', 'win1251_to_koi8u'
	  LANGUAGE C STRICT;
	CREATE DEFAULT CONVERSION win1251_to_koi8u FOR 'WIN1251' TO 'KOI8U'
	  FROM win1251_to_koi8u;
	CREATE SCHEMA marked;
	CREATE FUNCTION marked.conv(integer, integer, cstring, internal, integer, boolean)
	  RETURNS integer AS '$libdir/test_polar_np_encoding', 'win1251_to_koi8u_marked'
	  LANGUAGE C STRICT;
	CREATE DEFAULT CONVERSION marked.win_to_koi FOR 'WIN1251' TO 'KOI8U'
	  FROM marked.conv;
});

# Every client of this pool starts in WIN1251, so each of its backends
# prepares the public conversion at startup, as its own.
my %conv = (
	database => $koi8u,
	application_name => 'np_encoding_conv',
	client_encoding => 'WIN1251');

sub insert_a_on
{
	my ($sock, $id) = @_;

	return wire_exchange(
		$sock,
		wire_query(
				"INSERT INTO public.probe VALUES ($id, '$a_win1251') "
			  . "RETURNING $backend_pid_sql"))->{rows}[0];
}

my $conv_v = wire_connect($node, $user, %conv);
my $conv_b1 = insert_a_on($conv_v, 10);
is(stored_a(10), 't', 'own conversion: V stored capital A on B1');

# A resolves the pair on a backend of its own: B1 is busy with V's sleep.
my $conv_a = wire_connect($node, $user, %conv);
defined syswrite($conv_v, wire_query('SELECT pg_sleep(2)'))
  or die "could not send: $!";
my $conv_b2 = wire_exchange(
	$conv_a,
	wire_query(
			"SET search_path = marked, public; "
		  . "SET client_encoding = 'WIN1251'; SELECT $backend_pid_sql")
)->{rows}[0];
wire_reply($conv_v);
isnt($conv_b2, $conv_b1, 'own conversion: A set WIN1251 on another backend');

# A holder keeps B2 in a transaction, so that the rest goes to B1.  Clients
# that land on B1 stay in theirs until the holder is found.
my ($conv_h, @conv_others);
foreach my $i (1 .. 5)
{
	my $c = wire_connect($node, $user, %conv);

	wire_exchange($c, wire_query('BEGIN'));
	if (backend_of($c) eq $conv_b2)
	{
		$conv_h = $c;
		last;
	}
	push @conv_others, $c;
}
ok(defined $conv_h, 'own conversion: a holder keeps B2 busy');
wire_exchange($_, wire_query('ROLLBACK')) foreach @conv_others;

is(backend_of($conv_a), $conv_b1, 'own conversion: A moved to B1');
is(insert_a_on($conv_v, 11),
	$conv_b1, 'own conversion: V inserted on B1 after A');
is(stored_a(11), 't',
	'own conversion: V still goes through the public conversion');

foreach my $sock ($conv_v, $conv_a, $conv_h, @conv_others)
{
	syswrite($sock, wire_msg('X', ''));
	close($sock);
}

#
# 8. The default policy.  'fifo' moves a session only when someone else wants
#    the backend, so this pins the pool to one and has two clients take turns
#    on it.  polar_switch_to_session() runs on every turn -- the session
#    changes even though the process does not -- so the restore, and the call
#    that used to be NULL, run just as they do above.
#
$np->ensure_up();
$node->stop;
$node->append_conf(
	'postgresql.conf', q{
polar_np_backend_max_count = 1
polar_np_session_schedule_policy = 'fifo'
});
$node->start;

my $fifo = eval {
	my $a = $np->psql_session(timeout => $probe_timeout);
	my $b = $np->psql_session(timeout => $probe_timeout);

	my %r;
	$r{a_pid} = backend_pid($a);
	$a->query_safe("SET TimeZone = 'Europe/Moscow'");

	# b takes the backend from a, and a takes it back.
	$r{b_pid} = backend_pid($b);
	$r{a_again} = backend_pid($a);
	$r{alive} = $a->query_safe("SELECT 'alive'");
	chomp $r{alive};

	$a->quit;
	$b->quit;
	\%r;
};
my $fifo_error = $@;

ok( defined $fifo && $fifo->{alive} eq 'alive',
	'fifo: a session that set TimeZone survives giving the backend up and taking it back'
) or diag("session did not answer: $fifo_error");

SKIP:
{
	skip 'fifo: the session did not survive', 1 unless defined $fifo;

	is($fifo->{b_pid}, $fifo->{a_pid},
		'fifo: both clients were served by the one backend the pool allows');
}

#
# 9. Nothing crashed along the way.  The log is read before the node is put
#    back, so a crash cannot be tidied away by ensure_up().  No backend was
#    dedicated either, as a dedicated session stops moving and every case
#    above would pass on it.
#
$np->assert_clean_log(
	[
		qr/polar native pooler set dedicated/,
		'no backend was dedicated, so every session kept moving'
	]);

$np->ensure_up();
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');

$node->stop;

done_testing();
