# Xid-less WAL must not advance the LSN sent to the proxy.  Use psql's \lsn
# to inspect ReadyForQuery and nontransactional logical messages to generate
# WAL without depending on heap pruning or background-process timing.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init(allows_streaming => 1);
$node->append_conf('postgresql.conf', 'max_prepared_transactions = 1');
$node->start;
$node->safe_psql('postgres', q(
	CREATE TABLE rfq_writes(i int);
	CREATE SEQUENCE rfq_sequence;
));

my $session;
{
	local $ENV{_polar_proxy_client_host} = '127.0.0.1';
	local $ENV{_polar_proxy_client_port} = '12345';
	local $ENV{_polar_proxy_send_lsn} = 'true';
	$session = $node->background_psql('postgres');
}

my $xidless_wal =
  q(SELECT pg_logical_emit_message(false, 'rfq', 'test', false));
is($session->query_safe('\lsn'), '0/0',
	'fresh session has no data WAL target');
$session->query_safe($xidless_wal);
is($session->query_safe('\lsn'), '0/0',
	'xid-less autocommit does not advance the session target');

$session->query_safe('BEGIN; SELECT 1');
is($session->query_safe('\lsn'), '0/0',
	'first read after xid-less autocommit has no data target');
$session->query_safe($xidless_wal);
is($session->query_safe('SELECT pg_current_xact_id_if_assigned() IS NULL'),
	't', 'nontransactional message emits WAL without assigning an xid');
is($session->query_safe('\lsn'), '0/0',
	'xid-less WAL inside a transaction does not advance the session target');
$session->query_safe('COMMIT');

# Commit another session's prepared writes without acquiring an xid ourselves.
# Exercise both an empty session target and one left by a previous commit.
for my $attempt (1 .. 2)
{
	$node->safe_psql('postgres', q(
		BEGIN;
		INSERT INTO rfq_writes VALUES (2);
		PREPARE TRANSACTION 'rfq_prepared';
	));
	my $prepare_lsn =
	  $node->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');
	$session->query_safe("COMMIT PREPARED 'rfq_prepared'");
	my $commit_lsn = $session->query_safe('\lsn');
	is($node->safe_psql('postgres',
			"SELECT '$commit_lsn'::pg_lsn > '$prepare_lsn'::pg_lsn"),
		't', "$attempt: prepared commit advances the session data target");
	$session->query_safe($xidless_wal);
	is($session->query_safe('\lsn'), $commit_lsn,
		"$attempt: xid-less WAL preserves the prepared commit target");
}

$session->query_safe('BEGIN; INSERT INTO rfq_writes VALUES (1)');
my $write_lsn = $session->query_safe('\lsn');
isnt($write_lsn, '0/0', 'live data WAL target is sent');
$session->query_safe('COMMIT');
my $commit_lsn = $session->query_safe('\lsn');
is($node->safe_psql('postgres',
		"SELECT '$commit_lsn'::pg_lsn > '$write_lsn'::pg_lsn"),
	't', 'commit advances the data target');

$session->query_safe($xidless_wal);
is($session->query_safe('\lsn'), $commit_lsn,
	'xid-less autocommit preserves the data target');
$session->query_safe('BEGIN; SELECT 1');
is($session->query_safe('\lsn'), $commit_lsn,
	'next transaction retains the data target');
$session->query_safe($xidless_wal);
is($session->query_safe('\lsn'), $commit_lsn,
	'xid-less WAL preserves the previous data target');
$session->query_safe('COMMIT');
is($session->query_safe('\lsn'), $commit_lsn,
	'xid-less commit preserves the data target');

# Sequences are data writes too, despite not using MVCC tuple visibility.
$session->query_safe("BEGIN; SELECT nextval('rfq_sequence')");
is($session->query_safe('SELECT pg_current_xact_id_if_assigned() IS NOT NULL'),
	't', 'nextval assigns an xid');
my $sequence_lsn = $session->query_safe('\lsn');
$session->query_safe('COMMIT');
my $sequence_commit_lsn = $session->query_safe('\lsn');
is($node->safe_psql('postgres',
		"SELECT '$sequence_commit_lsn'::pg_lsn > '$sequence_lsn'::pg_lsn"),
	't', 'sequence commit advances the session target');
$session->query_safe('SELECT 1');
is($session->query_safe('\lsn'), $sequence_commit_lsn,
	'xid-less non-WAL commit preserves the sequence target');

$session->quit;
$node->stop;
done_testing();
