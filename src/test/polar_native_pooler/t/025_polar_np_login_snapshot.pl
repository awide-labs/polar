# Native Pooler: a login, and a backend's first switch into a session that
# logged in on another backend, take their snapshot read committed, as
# InitPostgres() does.  The backend's own defaults can be serializable, read
# only and deferrable, whose snapshot waits for every serializable writer, or
# serializable on a replica, which refuses it.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

use FindBin;
use lib $FindBin::RealBin;
use PolarNativePooler;

my $deferrable = '-c default_transaction_isolation=serializable '
  . '-c default_transaction_read_only=on -c default_transaction_deferrable=on';

my $node = PostgreSQL::Test::Cluster->new('np_login_snapshot');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 2,
		extra => q{polar_np_dedicated_dbuser_names = 'postgres/*'}));
$node->start;
$node->safe_psql('postgres', 'CREATE TABLE w (n integer)');
$node->safe_psql('postgres', "CREATE DATABASE $_")
  foreach qw(np_options np_settings);
$node->safe_psql(
	'postgres', q{
	ALTER DATABASE np_settings SET default_transaction_isolation = 'serializable';
	ALTER DATABASE np_settings SET default_transaction_read_only = on;
	ALTER DATABASE np_settings SET default_transaction_deferrable = on;
});

my $np = PolarNativePooler->new($node);
my $watcher = $np->psql_session;
my $writer = $np->psql_session;

sub marked
{
	my ($session, $marker, $already) = @_;

	return (($already // '') . $session->{stdout}) =~ /^\Q$marker\E\r?$/m;
}

# Pumps $session until it prints $marker, or a session of $db waits for a
# safe snapshot.  The writer stays open meanwhile, so one of the two comes.
sub outcome
{
	my ($session, $marker, $db, $already) = @_;

	foreach (1 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
	{
		$session->{run}->pump_nb;
		return 'done' if marked($session, $marker, $already);
		return 'waits for a safe snapshot'
		  if $watcher->query_safe(
			"SELECT count(*) FROM pg_stat_activity
			 WHERE datname = '$db' AND wait_event = 'SafeSnapshot'") > 0;
		usleep(100_000);
	}
	return 'timeout';
}

# Pumps $session until it prints $marker.
sub answered
{
	my ($session, $marker, $already) = @_;

	foreach (1 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
	{
		$session->{run}->pump_nb;
		return 1 if marked($session, $marker, $already);
		usleep(100_000);
	}
	return 0;
}

sub open_writer
{
	$writer->query_safe('BEGIN ISOLATION LEVEL SERIALIZABLE READ WRITE');
	$writer->query_safe('INSERT INTO w VALUES (1)');
	return;
}

# 1. A login.  The pool's startup options become its backend's own at the
# first login, so the second login on the backend runs under them.
my $first;
{
	local $ENV{PGOPTIONS} = $deferrable;
	$first = $np->psql_session(dbname => 'np_options');
}
$first->query_safe(q{SET default_transaction_isolation = 'read committed'});
my $options_backend = backend_pid($first);

open_writer();
my $second;
{
	local $ENV{PGOPTIONS} = $deferrable;
	$second = $np->psql_session(dbname => 'np_options', wait => 0);
}
$second->{stdin} .= "\\echo logged_in\n";
is(outcome($second, 'logged_in', 'np_options'),
	'done', 'login does not wait for a serializable writer');
$writer->query_safe('COMMIT');
ok(answered($second, 'logged_in'), 'login completes');
$second->{stdout} = '';
is($second->query_safe('SHOW default_transaction_isolation'),
	'serializable', 'the login had the serializable defaults');
is(backend_pid($second), $options_backend,
	'the login ran on the backend that took them as its own');

# 2. A backend's first switch into a session that logged in on another
# backend.  A database setting is the new backend's own from its start.
my $holder = $np->psql_session(dbname => 'np_settings');
my $mover = $np->psql_session(dbname => 'np_settings');
$_->query_safe(q{SET default_transaction_isolation = 'read committed'})
  foreach $holder, $mover;
my $settings_backend = backend_pid($holder);
is(backend_pid($mover), $settings_backend,
	'both sessions logged in on one backend');
$holder->query_safe('BEGIN');
$holder->query_safe('SELECT 1');

open_writer();
my $out = $mover->query_until(qr/moving/, "\\echo moving\nSELECT 'moved';\n");
is(outcome($mover, 'moved', 'np_settings', $out),
	'done', 'first switch does not wait for a serializable writer');
$writer->query_safe('COMMIT');
ok(answered($mover, 'moved', $out), 'the moved statement completes');
$mover->{stdout} = '';
isnt(backend_pid($mover), $settings_backend,
	'the statement ran on a new backend');
$holder->query_safe('COMMIT');

$_->quit foreach $first, $second, $holder, $mover, $writer, $watcher;
$np->assert_clean_log;

# 3. A replica.  A client with a serializable default logs in, and its first
# query fails with the hint to change the default, as in PostgreSQL.
my $replica = PostgreSQL::Test::Cluster->new('np_login_snapshot_replica');
$replica->polar_init_replica($node);
$node->polar_create_slot($replica->name);
$replica->append_conf('postgresql.conf', np_conf(backend_max_count => 1));
$replica->start;

# Created once the replica runs, for its replay to make the local directories.
$node->safe_psql('postgres', "CREATE DATABASE $_")
  foreach qw(r_options r_settings);
$node->safe_psql('postgres',
	q{ALTER DATABASE r_settings SET default_transaction_isolation = 'serializable'}
);
$replica->poll_query_until(
	'postgres',
	q{SELECT count(*) > 0 FROM pg_db_role_setting s
	  JOIN pg_database d ON d.oid = s.setdatabase WHERE d.datname = 'r_settings'}
) or die 'timed out waiting for the replica';

foreach my $case (
	[ 'r_options', '-c default_transaction_isolation=serializable', 3 ],
	[ 'r_settings', '', 2 ])
{
	my ($db, $options, $clients) = @$case;

	foreach my $n (1 .. $clients)
	{
		my ($stdout, $stderr);
		local $ENV{PGOPTIONS} = $options;

		$replica->psql(
			$db,
			q{SELECT 1;
			  SET default_transaction_isolation = 'repeatable read';
			  SELECT 'after the hint';},
			stdout => \$stdout,
			stderr => \$stderr,
			on_error_stop => 0);
		like(
			$stderr,
			qr/cannot use serializable mode in a hot standby/,
			"replica, $db, client $n: first query refused");
		like(
			$stdout,
			qr/after the hint/,
			"replica, $db, client $n: logs in and follows the hint");
	}
}

PolarNativePooler->new($replica)->assert_clean_log;
$replica->stop;
$node->stop;
done_testing();
