# Copyright (c) 2026, PostgreSQL Global Development Group
#
# Regression test for a symbol collision between postgres and libpq: the
# postgres binary links the frontend half of libpq for the PX dispatcher and
# used to export its entry points.  A shared library that also links libpq.so
# then resolved those symbols to the postgres copy, and the two are not
# interchangeable: PQExpBuffer allocates with malloc() in the frontend and
# with palloc() in the backend.
#
# The visible symptom was an endless restart loop of a logical replication
# apply worker authenticated with SCRAM:
#
#   ResourceOwnerEnlarge <- pg_hmac_create <- scram_exchange <- PQconnectPoll
#
# src/backend/Makefile now hides the libpq exports in postgres with a linker
# version script, keeping pqsignal and the server-side pg_* helpers.  This
# test checks the symbol table and the replication paths that crashed: a
# physical standby whose walreceiver authenticates with SCRAM, and a logical
# subscriber whose apply worker does the same.
#
# The symbol check needs elfish tools, so the test runs on Linux only.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use IPC::Run qw(run);

plan skip_all => 'built for the Linux linker version script'
  unless $^O eq 'linux';

# Two separate roles, so that the publisher log tells the walreceiver and the
# apply worker apart: both authenticate over libpq, but from different
# processes, and the test checks each of them.
my $wal_user = 'scram_wal';
my $sub_user = 'scram_sub';
my $repl_password = 'scram_repl_password';

my $publisher = PostgreSQL::Test::Cluster->new('publisher');
$publisher->init(allows_streaming => 'logical');
$publisher->append_conf(
	'postgresql.conf', qq(
log_connections = on
password_encryption = 'scram-sha-256'
));
$publisher->start;

$publisher->safe_psql(
	'postgres', qq(
SET password_encryption = 'scram-sha-256';
CREATE ROLE $wal_user WITH LOGIN SUPERUSER REPLICATION PASSWORD '$repl_password';
CREATE ROLE $sub_user WITH LOGIN SUPERUSER REPLICATION PASSWORD '$repl_password';
CREATE TABLE scram_tab (id int PRIMARY KEY, payload text);
INSERT INTO scram_tab VALUES (1, 'before');
CREATE PUBLICATION scram_pub FOR TABLE scram_tab;
));

# Demand SCRAM for the test roles and keep trust for everything else,
# so that the test's own psql sessions continue to work without passwords.
my $hba = $publisher->data_dir . '/pg_hba.conf';
open(my $hba_fh, '>', $hba) or BAIL_OUT("could not write $hba: $!");
print $hba_fh <<"EOF";
local all         $wal_user  scram-sha-256
local all         $sub_user  scram-sha-256
local replication $wal_user  scram-sha-256
local replication $sub_user  scram-sha-256
local all         all         trust
local replication all         trust
EOF
close($hba_fh);
$publisher->reload;

# The connection strings used by the walreceiver and by the apply worker.  The
# password is spelled out because the harness normally relies on trust
# authentication over the Unix socket.
my $wal_connstr = $publisher->connstr
  . " dbname=postgres user=$wal_user password=$repl_password";
my $sub_connstr = $publisher->connstr
  . " dbname=postgres user=$sub_user password=$repl_password";

my $standby = PostgreSQL::Test::Cluster->new('standby');
$publisher->backup('backup');
$standby->init_from_backup($publisher, 'backup', has_streaming => 1);

# enable_streaming() wrote a password-less primary_conninfo; the last setting
# in postgresql.conf wins, so append the SCRAM one.
$standby->append_conf(
	'postgresql.conf', qq(
primary_conninfo = '$wal_connstr'
restart_after_crash = on
wal_receiver_status_interval = '100ms'
));

# Record where the publisher log ends before the standby connects, so that
# the check below only sees the walreceiver's own authentication.
my $walreceiver_log_offset = -s $publisher->logfile;
$standby->start;

$publisher->wait_for_catchup($standby, 'replay');

ok( $publisher->log_contains(
		qr/connection authenticated: identity="$wal_user" method=scram-sha-256/,
		$walreceiver_log_offset),
	'walreceiver authenticated against the publisher with SCRAM');

# Tearing the walreceiver down exercises the libpq teardown and reconnect
# paths inside postgres, where the SCRAM exchange used to corrupt the heap.
my $old_walreceiver = $standby->find_child('walreceiver');
ok($old_walreceiver > 0, 'found the walreceiver process');

kill('TERM', $old_walreceiver);
$standby->poll_query_until(
	'postgres', qq(
SELECT count(*) = 1 FROM pg_stat_activity
  WHERE backend_type = 'walreceiver' AND pid <> $old_walreceiver
)) or die "walreceiver did not restart after SIGTERM";

$publisher->safe_psql('postgres',
	"INSERT INTO scram_tab VALUES (2, 'after the walreceiver restart')");
$publisher->wait_for_catchup($standby, 'replay');
is($standby->safe_psql('postgres', 'SELECT count(*) FROM scram_tab'),
	'2', 'standby replayed the rows written after the walreceiver restart');

my $subscriber = PostgreSQL::Test::Cluster->new('subscriber');
$subscriber->init;
$subscriber->start;

# CREATE SUBSCRIPTION connects to the publisher from a backend, i.e. through
# the copy of libpq linked into postgres, and the apply worker keeps doing so.
my $apply_log_offset = -s $publisher->logfile;
$subscriber->safe_psql(
	'postgres', qq(
CREATE TABLE scram_tab (id int PRIMARY KEY, payload text);
CREATE SUBSCRIPTION scram_sub CONNECTION '$sub_connstr'
  PUBLICATION scram_pub;
));
$subscriber->wait_for_subscription_sync($publisher, 'scram_sub');
is($subscriber->safe_psql('postgres', 'SELECT count(*) FROM scram_tab'),
	'2', 'logical subscriber copied the initial table contents');

ok( $publisher->log_contains(
		qr/connection authenticated: identity="$sub_user" method=scram-sha-256/,
		$apply_log_offset),
	'the apply worker authenticated with SCRAM');

$publisher->safe_psql('postgres',
	"INSERT INTO scram_tab VALUES (3, 'streamed by the apply worker')");
$subscriber->poll_query_until('postgres',
	'SELECT count(*) = 3 FROM scram_tab')
  or die "the apply worker did not stream the row";

# Make the apply worker reconnect so that it runs the SCRAM exchange again;
# this is the loop that used to abort the worker over and over.
$subscriber->safe_psql('postgres', 'ALTER SUBSCRIPTION scram_sub DISABLE');
$subscriber->safe_psql('postgres', 'ALTER SUBSCRIPTION scram_sub ENABLE');
$publisher->safe_psql('postgres',
	"INSERT INTO scram_tab VALUES (4, 'after the apply worker restart')");
$subscriber->poll_query_until('postgres',
	'SELECT count(*) = 4 FROM scram_tab')
  or die "the apply worker did not resume streaming after reconnecting";

for my $node ($publisher, $standby, $subscriber)
{
	unlike(
		PostgreSQL::Test::Utils::slurp_file($node->logfile),
		qr/TRAP:|PANIC:|was terminated by signal/,
		"no backend crashed on " . $node->name);
}

# Finally, inspect the artifact itself.  postgres must not export the libpq
# entry points that the version script turns into local symbols, while
# pqsignal and the pg_* server helpers stay visible.
my $postgres = $publisher->config_data('--bindir') . '/postgres';

my ($nm_stdout, $nm_stderr) = ('', '');
my $nm_status = run([ 'nm', '-D', '--defined-only', $postgres ],
	'>', \$nm_stdout, '2>', \$nm_stderr);
ok($nm_status, 'nm -D postgres succeeded') or diag "nm failed: $nm_stderr";

my %exported;
foreach my $line (split(/\n/, $nm_stdout))
{
	$exported{$1} = 1 if $line =~ /\s([A-Za-z_][A-Za-z0-9_]*)$/;
}

ok(scalar(keys %exported) > 0, 'nm reported the dynamic symbol table');

# The version script hides every PQ* name, including the three frontend
# routines that the PX dispatcher uses and that libpq.so keeps to itself
# (PQsendPxQuery_shared, PQsendQueryContinue, PQnfn).  They are therefore
# absent from exports.txt, so this check covers more than the next one.
my @pq_symbols = grep { /^PQ/ } sort keys %exported;
ok(!@pq_symbols, 'postgres exports no PQ* symbols')
  or diag 'unexpectedly exported: ' . join(', ', @pq_symbols);

ok( $exported{'pqsignal'} && $exported{'pg_hmac_create'},
	'postgres still exports pqsignal and the pg_* server helpers');

my $exports_file = $ENV{top_builddir} . '/src/interfaces/libpq/exports.txt';

SKIP:
{
	skip 'exports.txt not found', 1 unless -f $exports_file;

	my @leaked;
	foreach my $line (
		split(/\n/, PostgreSQL::Test::Utils::slurp_file($exports_file)))
	{
		next if $line =~ /^#/ || $line !~ /\S/;
		my ($name) = split(/\s+/, $line);
		next if $name =~ /^(pqsignal|pg_)/;
		push @leaked, $name if $exported{$name};
	}

	ok(!@leaked, 'postgres exports no other libpq-only symbols')
	  or diag 'unexpectedly exported: ' . join(', ', @leaked);
}

done_testing();
