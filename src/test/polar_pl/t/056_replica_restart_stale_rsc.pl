#!/usr/bin/perl

# 056_replica_restart_stale_rsc.pl
#
# IDENTIFICATION
#	  src/test/polar_pl/t/056_replica_restart_stale_rsc.pl
#
# A replica replays WAL from the logindex start LSN, which can be lower than
# the redo start LSN of the checkpoint it recovers from.  Records in that
# range are replayed but not parsed, so the logindex truncate handling that
# shrinks the relation size cache (RSC) on the replica does not run for them.
# The replica redo callbacks that bump the cached block count must be skipped
# for those records as well, otherwise an insert that grew the relation keeps
# a block count that a later truncation already removed, and the replica reads
# past the end of the file.
#
# The logindex meta only records the memtable segments that have been
# flushed, so its start LSN stays behind the redo point of the restartpoint
# the replica writes on shutdown.  Everything written since the logindex start
# LSN is replayed again on the next start, which is what makes the window
# deterministic: the insert into the last block and the vacuum truncation that
# removed it are both inside it.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $db = 'postgres';

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
$node_primary->append_conf('postgresql.conf', 'autovacuum = off');

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);
$node_replica->append_conf('postgresql.conf',
	"autovacuum = off\nhot_standby_feedback = off");

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;

$node_primary->safe_psql($db, 'CREATE EXTENSION polar_monitor;');

$node_primary->safe_psql($db,
	'CREATE TABLE rsc_stale (id int, pad text) WITH (autovacuum_enabled = off)'
);
$node_primary->safe_psql($db, 'CREATE INDEX ON rsc_stale (id);');
$node_primary->safe_psql($db,
	"INSERT INTO rsc_stale SELECT g, repeat('x', 200) FROM generate_series(1, 200) g;"
);

my $nblocks = $node_primary->safe_psql($db,
	"SELECT pg_relation_size('rsc_stale') / current_setting('block_size')::int;"
);
cmp_ok($nblocks, '>', 1, 'relation grew past one block');

# Land a row on the last block and remove every row.  Feedback is off on the
# replica, otherwise the slot would hold the xmin horizon back until the
# replica reports the deleting transaction, and VACUUM could not truncate the
# relation to zero blocks without waiting for the next feedback interval.
$node_primary->safe_psql($db, "INSERT INTO rsc_stale VALUES (0, 'tail');");
$node_primary->safe_psql($db, 'DELETE FROM rsc_stale;');
$node_primary->wait_for_catchup($node_replica->name);

# FREEZE makes the scan aggressive, so a page with tuples that still need
# freezing is not skipped: lazy_scan_noprune() returns false and VACUUM
# waits for the cleanup lock instead of leaving the dead tuples behind.
# That makes the truncation independent of a concurrent writer's pin.
$node_primary->safe_psql($db,
	'VACUUM (FREEZE, DISABLE_PAGE_SKIPPING, VERBOSE) rsc_stale;');

$nblocks = $node_primary->safe_psql($db,
	"SELECT pg_relation_size('rsc_stale') / current_setting('block_size')::int;"
);
is($nblocks, '0', 'vacuum truncated the relation to zero blocks');

# A checkpoint moves the redo pointer behind everything the relation went
# through.  The restartpoint the replica writes on shutdown copies that redo,
# so on the next start the create, the insert and the truncate are all
# replayed below the redo start LSN, while the logindex start LSN stays behind.
$node_primary->safe_psql($db, 'CHECKPOINT;');
$node_primary->wait_for_catchup($node_replica->name);

$node_replica->stop('fast');

my $logdir = $node_replica->data_dir . '/log';
my %before = map { $_ => -s $_ } glob("$logdir/*");
$node_replica->start;

# The window only exists if recovery starts below the redo point.
my $log = '';
foreach my $file (glob("$logdir/*"))
{
	# A file created by this start has no saved size; an existing file is
	# read from the saved size, so only what this start appended is seen.
	$log .= slurp_file($file, $before{$file} // 0);
}
my @window =
  $log =~ /PolarDB logindex change from ([0-9A-F]+) to ([0-9A-F]+)/g;
ok(@window >= 2, 'logindex start LSN is reported at startup');
my ($redo_start, $logindex_start) = @window[ 0, 1 ];
isnt($redo_start, $logindex_start,
	"recovery starts from logindex LSN $logindex_start below redo $redo_start"
);

# Check the cache before touching the relation: a lazy lookup would reload a
# stale entry from the real file size and hide the problem.
my $rsc = $node_replica->safe_psql($db,
	"SELECT main_cache, main_real FROM polar_stat_get_rsc_mem(false) WHERE rel_node = 'rsc_stale'::regclass::oid;"
);
my ($main_cache, $main_real) = split(/\|/, $rsc);
is($main_cache, $main_real,
	"replica RSC block count $main_cache matches the real relation size");
is($rsc, '0|0', 'relation is cached as empty');

# The replayed insert still refers to a block the primary truncated away.
# Without the fix it raises the cached block count for a file that no longer
# has it, and the scan below reads past the end of the file.
my ($rc, $stdout, $stderr) =
  $node_replica->psql($db, 'SELECT count(*) FROM rsc_stale;');
ok($rc == 0, 'replica scans the truncated relation') or diag $stderr;

$node_replica->stop;
$node_primary->polar_drop_all_slots;
$node_primary->stop;

done_testing();
