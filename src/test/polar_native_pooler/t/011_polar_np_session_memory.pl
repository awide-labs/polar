# Native Pooler: running out of session memory dedicates the backend, and the
# session goes on in its private memory.
#
#   1. a statement prepared with a literal larger than all session memory
#      runs, keeps its text, and frees the literal when it is deallocated;
#   2. a statement that runs session memory out while it is being prepared
#      gives its memory back when the session ends, also when its backend
#      is terminated;
#   3. a chunk of session memory that is resized leaves the pool when the
#      pool has no room for it, and in a dedicated backend in any case, and a
#      reset of a shared context empties its fallback;
#   4. 4000 prepared statements, which fill the default 1MB, all succeed and
#      leave a short log;
#   5. a client whose SET cannot be kept in session memory gets an answer,
#      although the copy fails as its session leaves the backend.
#
# 5 is last: without a fallback its backend retries the copy forever.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_session_memory');
$node->polar_init_primary;
# log_statement off, so that the log holds only what the server adds.
# log_min_error_statement keeps the statement out of the dedication LOG: it
# is the megabyte literal, and a backend writing that much to the log waits
# for the logger, which on a host with a saturated disk waits for minutes.
# The pool is fixed, as the cases below are sized against it.
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 3,
		extra => "log_statement = none\nlog_min_error_statement = fatal\n"
		  . "polar_np_shared_memory_size = '1MB'"));
$node->start;

my $np = PolarNativePooler->new($node);

# Larger than the pool.
my $big = 2 * 1024 * 1024;

my $dedicated_re =
  qr/polar native pooler set dedicated from shared memory oom/;

# Runs $sql as one client, a statement at a time.  Returns stdout, stderr,
# and whether it timed out.
sub run_client
{
	my ($sql) = @_;
	my ($out, $err, $timed_out);

	$node->psql(
		'postgres', $sql,
		stdout => \$out,
		stderr => \$err,
		on_error_stop => 0,
		timeout => $PostgreSQL::Test::Utils::timeout_default,
		timed_out => \$timed_out);
	return ($out, $err, $timed_out);
}

# Bytes this node has logged, wherever they went; see log_count().
sub log_size
{
	my $n = 0;

	foreach my $file ($node->logfile, glob($node->data_dir . '/log/*.log'))
	{
		$n += -s $file if -f $file;
	}
	return $n;
}

# 1. The literal is copied into the plan's shared context after the context
#    was created there, so it lands in the context's fallback, the only
#    CachedPlanSource under TopMemoryContext.
my $literal = 'x' x $big;
my $fallbacks = q{SELECT count(*) FROM pg_backend_memory_contexts
  WHERE name = 'CachedPlanSource' AND parent = 'TopMemoryContext';};
my ($out, $err, $timed_out) = run_client(
	qq{PREPARE big AS SELECT length('$literal');
EXECUTE big;
SELECT statement LIKE 'PREPARE big AS SELECT length(''$literal'')%'
  FROM pg_prepared_statements WHERE name = 'big';
$fallbacks
DEALLOCATE big;
$fallbacks
});
my @out = split /\n/, $out;

is($err, '', 'large literal: no error');
is("@out[0, 1]", "$big t", 'large literal: statement runs and keeps its text');
is("@out[2, 3]", '1 0', 'large literal: freed when deallocated');
ok( $np->wait_log_count($dedicated_re, 1) >= 1,
	'large literal: backend dedicated');

# 2. Of three literals, each 40% of the pool, the third runs the pool out
#    while the plan's shared context holds the other two.  The context has to
#    stay in the session for the session's end to free them.
$node->safe_psql('postgres', 'CREATE EXTENSION polar_monitor');

my $part = int(
	$node->safe_psql('postgres',
		q{SELECT pg_size_bytes(current_setting('polar_np_shared_memory_size'))}
	) * 0.4);
my $parts = 'y' x $part;

# Once the dispatcher counts no client but the one asking, it has freed the
# memory of every session that was before.
sub wait_clients_gone
{
	return $np->wait_for('SELECT n_clients FROM polar_stat_dispatcher', '1');
}

# A client prepares that statement and is ended by $end.  A second client then
# saves a setting as long as one literal, which fits only if the first one's
# memory is back: otherwise it dedicates its backend.
sub spill
{
	my ($name, $end) = @_;

	is(wait_clients_gone(), '1', "$name: no other client");

	# psql reads the statement from a file, written before the session's
	# timer starts: query() notes what it sends and what it gets back in the
	# regress log, here a megabyte, which on a host with a saturated disk can
	# take longer than the whole timeout.
	my $prepare = $node->basedir . "/$name.sql";
	append_to_file($prepare,
		"PREPARE $name AS SELECT '$parts', '$parts', '$parts';\n");

	my $dedicated = $np->log_count($dedicated_re);
	my $client = $np->psql_session;

	my (undef, $failed) = $client->query("\\i $prepare");
	ok(!$failed, "$name: prepared");
	$client->{stderr} = '';
	is( $np->wait_log_count($dedicated_re, $dedicated + 1),
		$dedicated + 1,
		"$name: backend dedicated");
	$end->($client);
	is(wait_clients_gone(), '1', "$name: client removed");

	# The value is not returned, as query() would note it too.
	$dedicated = $np->log_count($dedicated_re);
	my $probe = $np->psql_session;
	$probe->query_safe(
		qq{SELECT set_config('search_path', '"' || repeat('y', $part) || '"', false) IS NOT NULL}
	);
	$np->log_barrier($probe);
	is($np->log_count($dedicated_re),
		$dedicated, "$name: memory back in the pool");
	$probe->quit;
	return;
}

spill('spill_quit', sub { $_[0]->quit });
spill(
	'spill_terminated',
	sub {
		my ($client) = @_;
		my $sid = backend_pid($client);

		$node->safe_psql('postgres', "SELECT pg_terminate_backend($sid)");
		$client->{run}->kill_kill;
	});

# 3. No statement resizes a chunk of session memory, so a C function does.
$node->safe_psql('postgres', 'CREATE EXTENSION test_polar_np_memory');
is( $node->safe_psql('postgres', 'SELECT * FROM test_polar_np_repalloc()'),
	"full|t|t\ndedicated|t|t",
	'resized chunk: moved out of the pool, contents kept');
is( $node->safe_psql('postgres', 'SELECT * FROM test_polar_np_reset()'),
	"full|t\ndedicated|t",
	'reset shared context: fallback emptied');

# 4. Every allocation after the first failure comes from private memory.
my $statements = 4000;
my $before = log_size();

my $prepares =
  join('', map { "PREPARE p$_ AS SELECT $_;\n" } 1 .. $statements);

($out, $err, $timed_out) =
  run_client($prepares
	  . "SELECT count(*) FROM pg_prepared_statements;\n"
	  . "EXECUTE p1;\nEXECUTE p$statements;\n");

is($err, '', "$statements statements: no error");
is($out, "$statements\n1\n$statements",
	"$statements statements: all prepared and runnable");
cmp_ok(log_size() - $before,
	'<', 64 * 1024, "$statements statements: short log");

# 5. Restarted, so that the dispatcher has room for the new session.
$node->restart;

($out, $err, $timed_out) = run_client(
	qq{SELECT set_config('search_path', '"' || repeat('x', $big) || '"', false) IS NOT NULL;
SELECT length(current_setting('search_path'));
});

ok(!$timed_out, 'large SET: client answered');
is($err, '', 'large SET: no error');
is($out, "t\n" . ($big + 2), 'large SET: value kept');

$np->assert_clean_log(
	[ qr/TopMemoryContext: \d+ total/, 'no memory context dump' ]);

$node->stop;

done_testing();
