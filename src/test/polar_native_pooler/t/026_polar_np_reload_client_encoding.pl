# Native Pooler: a configuration reload that sets client_encoding is checked
# against the pooled backend's own conversion functions only.  A session's,
# which leave with the session, must not let the value pass: the backend could
# not put it in place at a later leave, and would go on converting nothing.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;
use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_reload_client_encoding');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 1,
		extra =>
		  q{polar_np_dedicated_dbuser_names = 'postgres/*,ordinary_utf8/*'}));
$node->start;

sub create_database
{
	my ($db) = @_;

	$node->safe_psql('postgres',
		qq{CREATE DATABASE $db TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'}
	);
	$node->safe_psql($db, 'CREATE TABLE t (who text, v text)');
	return;
}

create_database($_) foreach qw(set_latin1 in_block ordinary_utf8);

my $np = PolarNativePooler->new($node);
my $failed = qr/SetClientEncoding\(\d+\) failed/;

# Checks that $s gets chr(233) in the encoding SHOW reports, that
# pg_client_encoding() agrees, and that an e-acute sent in that encoding is
# stored as UTF8 c3a9.
sub check_client
{
	my ($s, $db, $who) = @_;
	my $enc = $s->query_safe('SHOW client_encoding');
	my $byte = $enc eq 'LATIN1' ? "\xe9" : "\xc3\xa9";

	is($s->query_safe('SELECT pg_client_encoding()'),
		$enc, "$who: pg_client_encoding() is $enc");
	is( unpack('H*', $s->query_safe('SELECT chr(233)')),
		$enc eq 'LATIN1' ? 'e9' : 'c3a9',
		"$who: chr(233) arrives in $enc");
	$s->{stderr} = '';
	$s->query("INSERT INTO t VALUES ('$who', '$byte')");
	is($s->{stderr}, '', "$who: an e-acute sent in $enc is accepted");
	$s->{stderr} = '';
	is( $node->safe_psql(
			$db, "SELECT encode(v::bytea, 'hex') FROM t WHERE who = '$who'"),
		'c3a9',
		"$who: an e-acute sent in $enc is stored as UTF8");
	return;
}

# psql sends no client_encoding here, without a terminal and without
# PGCLIENTENCODING, so each pool's backend has the database's UTF8 as its own.
# Client "set" of each database sets an encoding, client "plain" none.
my %set_to = (
	set_latin1 => 'LATIN1',
	in_block => 'UTF8',
	ordinary_utf8 => 'LATIN1');
my %c;
foreach my $db (sort keys %set_to)
{
	$c{$db}{set} = $np->psql_session(dbname => $db);
	$c{$db}{set}->query_safe("SET client_encoding = '$set_to{$db}'");
	$c{$db}{plain} = $np->psql_session(dbname => $db);
}
foreach my $db (qw(set_latin1 in_block))
{
	is( backend_pid($c{$db}{plain}),
		backend_pid($c{$db}{set}),
		"$db: one backend serves both clients");
}

# in_block's backend takes the reload in this transaction block, where a
# lookup of the conversion would make an entry of the session's.
$c{in_block}{plain}->query_safe('BEGIN');
$c{in_block}{plain}->query_safe('SELECT 1');

$np->reload_setting('client_encoding', 'LATIN1');

# set_latin1's backend takes the reload with the session that set LATIN1
# current, so that session's entry is in the list.
$c{$_}{set}->query_safe('SELECT 1') foreach qw(set_latin1 ordinary_utf8);
$c{in_block}{plain}->query_safe('SELECT 1');
$c{in_block}{plain}->query_safe('COMMIT');
$c{in_block}{set}->query_safe('SELECT 1');

foreach my $db (sort keys %set_to)
{
	check_client($c{$db}{set}, $db, "$db, client that set $set_to{$db}");
	check_client($c{$db}{plain}, $db, "$db, client that set nothing");
	my $new = $np->psql_session(dbname => $db);
	check_client($new, $db, "$db, client that logged in after the reload");
	$new->quit;
}
$np->log_barrier($c{$_}{set}) foreach qw(set_latin1 in_block);
is($np->log_count($failed),
	0, 'no backend failed to put its client_encoding back');
$_->quit foreach map { values %$_ } values %c;

# A backend started while the file says LATIN1 has the conversion as its own,
# so it takes LATIN1 back after a reload to another value.  The table's
# creation starts the pool's backend.
create_database('own_entry');
my $own = $np->psql_session(dbname => 'own_entry');
check_client($own, 'own_entry', 'own_entry, started with LATIN1');
foreach my $enc (qw(UTF8 LATIN1))
{
	$np->reload_setting('client_encoding', $enc);
	$own->query_safe('SELECT 1');
	is($own->query_safe('SHOW client_encoding'),
		$enc, "own_entry: the backend takes $enc from the reload");
	check_client($own, 'own_entry', "own_entry, after a reload to $enc");
}
$np->log_barrier($own);
is($np->log_count($failed), 0,
	'still no failure to put client_encoding back');
$own->quit;

$np->assert_clean_log;
$node->stop;
done_testing();
