# 023_flush_list_double_insert.pl
#	  A backend and a parallel replay worker that both mark the same page
#	  dirty must put its buffer into the flush list only once.
#
# A backend that reads a page in on a standby replays it while holding only
# BM_IO_IN_PROGRESS and then marks it dirty. Once it has cleared
# POLAR_REDO_REPLAYING, a record the startup parses for the page sets
# POLAR_REDO_OUTDATE, and polar_pin_buffer_for_replay() hands the still
# invalid buffer to a parallel replay worker. The worker takes the content
# lock, which the backend does not hold, and marks the buffer dirty as well.
# Both see an invalid oldest lsn, and both used to append the buffer to the
# flush list: an assertion failure in polar_flush.c with assertions enabled,
# a corrupted flush list and a crashing background writer without them.
#
# The worker is kept behind the first update of the page by parking it on
# another table, so that the backend replays that update itself. The backend
# is then parked between its oldest lsn check and the flush list insert while
# the worker replays the second update and inserts the buffer.
#
# IDENTIFICATION
#	  src/test/polar_consistency/t/023_flush_list_double_insert.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

if ($ENV{enable_fault_injector} eq 'no')
{
	plan skip_all => 'Fault injector not supported by this build';
}

my $db = 'postgres';

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
$node_primary->append_conf('postgresql.conf', 'synchronous_commit=on');
$node_primary->append_conf('postgresql.conf', 'autovacuum=off');

# Parallel replay is the default on a standby. One worker makes it handle the
# other table's page before the tested one.
my $node_standby = PostgreSQL::Test::Cluster->new('standby1');
$node_standby->polar_init_standby($node_primary);
$node_standby->append_conf('postgresql.conf', 'logging_collector=off');
$node_standby->append_conf('postgresql.conf', 'autovacuum=off');
$node_standby->append_conf('postgresql.conf',
	'polar_parallel_replay_proc_num=1');

$node_primary->start;
$node_primary->polar_create_slot($node_standby->name);

$node_primary->safe_psql($db, 'create extension faultinjector;');
$node_primary->safe_psql($db, 'create extension polar_monitor;');
$node_primary->safe_psql($db, 'create table test(id int, val text);');
$node_primary->safe_psql($db, 'create table other(id int, val text);');
$node_primary->safe_psql($db, "insert into test values(1, 'v0');");
$node_primary->safe_psql($db, "insert into other values(1, 'v0');");
$node_primary->safe_psql($db, 'checkpoint;');

my $test_relfilenode = $node_primary->safe_psql($db,
	"select relfilenode from pg_class where relname = 'test';");
my $other_relfilenode = $node_primary->safe_psql($db,
	"select relfilenode from pg_class where relname = 'other';");
print "test relfilenode: $test_relfilenode\n";
print "other relfilenode: $other_relfilenode\n";

$node_standby->start;

my $lsn = $node_primary->safe_psql($db, 'select pg_current_wal_insert_lsn();');
$node_standby->poll_query_until($db,
	"select pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn")
  or die 'standby did not catch up after initial load';

# Replaying the inserts leaves both pages in the buffer pool. Restart to empty
# it: the worker must read the other page in, and the backend the tested one.
$node_standby->restart;
$node_standby->poll_query_until($db, 'select true')
  or die 'standby did not come back';

# Park the worker before it reads the other page in. Background replay stays
# behind this record, so the backend replays the next one itself.
my $result = $node_standby->safe_psql($db,
	"select inject_fault('polar_worker_read_absent_page', 'suspend', '', '$other_relfilenode', 1, 1, 0);"
);
print "suspend polar_worker_read_absent_page: $result\n";

$node_primary->safe_psql($db, "update other set val = 'v1';");

$result = $node_standby->safe_psql($db,
	"select wait_until_triggered_fault('polar_worker_read_absent_page', 1);");
print "worker parked before reading the other page in: $result\n";

# R1: parsed by the startup, left to whoever reads the page first.
$node_primary->safe_psql($db, "update test set val = 'v1';");
$lsn = $node_primary->safe_psql($db, 'select pg_current_wal_insert_lsn();');
$node_standby->poll_query_until($db,
	"select pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn")
  or die 'standby did not parse R1';

# Park the backend after it has replayed R1 and found the buffer's oldest lsn
# invalid, before it puts the buffer into the flush list. Only the first hit
# parks; the worker's goes through.
$result = $node_standby->safe_psql($db,
	"select inject_fault('polar_stall_fake_oldest_lsn', 'suspend', '', '$test_relfilenode', 1, 1, 0);"
);
print "suspend polar_stall_fake_oldest_lsn: $result\n";

my $reader = $node_standby->background_psql($db, on_error_stop => 0);
$reader->{stdin} .= "select val from test;\n";
$reader->{run}->pump_nb();

$result = $node_standby->safe_psql($db,
	"select wait_until_triggered_fault('polar_stall_fake_oldest_lsn', 1);");
print "backend parked before the flush list insert: $result\n";

# R2: the startup finds the buffer read in but not yet valid and marks it
# OUTDATE, which lets the worker take it.
$node_primary->safe_psql($db, "update test set val = 'v2';");
$lsn = $node_primary->safe_psql($db, 'select pg_current_wal_insert_lsn();');
$node_standby->poll_query_until($db,
	"select pg_last_wal_replay_lsn() >= '$lsn'::pg_lsn")
  or die 'standby did not parse R2';

$result = $node_standby->safe_psql($db,
	"select inject_fault('polar_worker_read_absent_page', 'resume');");
print "resume polar_worker_read_absent_page: $result\n";
$result = $node_standby->safe_psql($db,
	"select inject_fault('polar_worker_read_absent_page', 'reset');");
print "reset polar_worker_read_absent_page: $result\n";

# The dispatcher forwards the background replayed lsn only once its tasks are
# done, so this waits for the worker to replay R2 on the buffer.
$node_standby->poll_query_until($db,
	"select polar_replica_bg_replay_lsn() >= '$lsn'::pg_lsn")
  or die 'worker did not replay R2';

# Proves the worker put the buffer into the flush list while the backend,
# still reading it in, was parked before doing the same.
$result = $node_standby->safe_psql($db,
	"select isvalid, oldest_lsn <> '0/0', oldest_lsn_is_fake from polar_normal_buffercache where relfilenode = $test_relfilenode and relforknumber = 0 and relblocknumber = 0;"
);
is($result, 'f|t|t',
	'the worker put the buffer being read in into the flush list');

$result = $node_standby->safe_psql($db,
	"select inject_fault('polar_stall_fake_oldest_lsn', 'resume');");
print "resume polar_stall_fake_oldest_lsn: $result\n";
$result = $node_standby->safe_psql($db,
	"select inject_fault('polar_stall_fake_oldest_lsn', 'reset');");
print "reset polar_stall_fake_oldest_lsn: $result\n";

# The regression assertion: the backend finishes its read instead of failing
# on the second flush list insert. Its snapshot predates R2.
my $read = eval { $reader->query_safe('select 1;') };
is($read, "v1\n1", 'backend finished its read');
eval { $reader->quit };

# A restartpoint walks the flush list, which a second insert corrupts.
my $ret = $node_standby->psql($db, 'checkpoint;');
is($ret, 0, 'standby survived a restartpoint');

$result = $node_standby->safe_psql($db, 'select val from test;');
is($result, 'v2', 'standby sees R2');

ok( !$node_standby->log_contains('TRAP:'),
	'no assertion failure in the standby log');

$node_standby->stop;
$node_primary->stop;

done_testing();
