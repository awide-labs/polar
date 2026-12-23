# 020_read_through_cached_blocks.pl
#	  Multi-block reads that cover blocks already in shared buffers.
#
# With polar_read_through_max_holes > 0, a read stream read that meets a short
# run of cached blocks reads over them into a scratch page instead of stopping.
# The cached buffers must be left alone: they may be dirty and newer than
# storage.  Check that on the primary (sequential scan, ANALYZE and VACUUM)
# and on a replica that must replay the blocks it reads from shared storage.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $db = 'postgres';
my $nrows = 300000;
my $sum_sql = 'SELECT count(*), sum(id), sum(k) FROM t';

# Tids of the first tuple on every 10th page, starting at page $first.
sub page_tids
{
	my ($npages, $first) = @_;
	my @tids;

	for (my $p = $first; $p < $npages; $p += 10)
	{
		push @tids, qq{"($p,1)"};
	}
	return "'{" . join(',', @tids) . "}'::tid[]";
}

# Restart with empty shared buffers, then cache every 10th page starting at
# each of @cached (default 5, 7 and 8: single cached pages and pairs).  If
# $dirty_first is given, also dirty every 10th page from there with a change
# not yet on storage; it must name pages whose first tuple has not been
# updated before.  TID scans read only the pages they name.  Returns the
# number of rows updated.
sub cold_cache_with_holes
{
	my ($node, $npages, $dirty_first, @cached) = @_;
	my $updated = 0;

	@cached = (5, 7, 8) unless @cached;

	$node->restart;
	if (defined $dirty_first)
	{
		$updated = $node->safe_psql($db,
				'WITH u AS (UPDATE t SET k = k + 1000000 WHERE ctid = ANY('
			  . page_tids($npages, $dirty_first)
			  . ') RETURNING 1) SELECT count(*) FROM u');
	}
	foreach my $first (@cached)
	{
		$node->safe_psql($db,
				'SELECT count(*) FROM t WHERE ctid = ANY('
			  . page_tids($npages, $first)
			  . ')');
	}
	return $updated;
}

# Run $sql with read-through set to $holes and DEBUG2 sent to the client.
sub run_with_holes
{
	my ($node, $holes, $sql) = @_;
	my ($out, $err);

	$node->psql(
		$db,
		"SET polar_read_through_max_holes = $holes; SET client_min_messages = debug2; $sql",
		stdout => \$out,
		stderr => \$err,
		on_error_die => 1);
	return ($out, $err);
}

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);

foreach my $node ($node_primary, $node_replica)
{
	# Keep dirty pages in shared buffers until we restart.
	$node->append_conf(
		'postgresql.conf', q[
autovacuum = off
shared_buffers = 256MB
checkpoint_timeout = 1h
max_wal_size = 4GB
bgwriter_lru_maxpages = 0
io_combine_limit = 16
max_parallel_workers_per_gather = 0
]);
}

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;

is($node_primary->safe_psql($db, 'SHOW polar_read_through_max_holes'),
	'8', 'read-through covers up to 8 cached blocks by default');
is( $node_primary->safe_psql(
		$db,
		'SET polar_read_through_max_holes = 1; SHOW polar_read_through_max_holes'
	),
	'1',
	'read-through setting is a count of blocks');

$node_primary->safe_psql($db,
	'CREATE EXTENSION amcheck; CREATE EXTENSION pg_buffercache;');
$node_primary->safe_psql(
	$db, qq[
CREATE TABLE t (id int, k int, pad text) WITH (autovacuum_enabled = off, fillfactor = 90);
INSERT INTO t SELECT g, g % 1000, repeat('p', 60) FROM generate_series(1, $nrows) g;
CHECKPOINT;
]);
my $npages = $node_primary->safe_psql($db,
	"SELECT pg_relation_size('t') / current_setting('block_size')::int");
cmp_ok($npages, '>', 1000, 'table spans enough pages');
my $filenode =
  $node_primary->safe_psql($db, "SELECT pg_relation_filenode('t')");
my $heap_read = qr{relation [0-9]+/[0-9]+/$filenode fork 0 from block [0-9]+};

### 1. Sequential scan over dirty and clean cached pages

my $updated = cold_cache_with_holes($node_primary, $npages, 5);
cmp_ok($updated, '>', 0, 'dirtied every 10th page');

my $sum_id = $nrows * ($nrows + 1) / 2;
my $sum_k = 0;
$sum_k += $_ % 1000 foreach (1 .. $nrows);
$sum_k += 1000000 * $updated;
my $expected = "$nrows|$sum_id|$sum_k";

my ($out, $err) = run_with_holes($node_primary, 1, $sum_sql);
is($out, $expected,
	'holes=1: scan reading over cached pages sees their unflushed changes');
like(
	$err,
	qr/reading over \d+ cached/,
	'holes=1: scan read over cached pages');

# The scan above cached everything; recreate the mixed cache.
cold_cache_with_holes($node_primary, $npages);
($out, $err) = run_with_holes($node_primary, 0, $sum_sql);
is($out, $expected, 'holes=0: same rows');
unlike($err, qr/reading over/, 'holes=0: no read-through');

# The largest setting depends on the platform's IOV_MAX.
my $max_holes = $node_primary->safe_psql($db,
	"SELECT max_val FROM pg_settings WHERE name = 'polar_read_through_max_holes'"
);
cmp_ok($max_holes, '>=', 2, 'read-through allows runs of at least 2');

foreach my $holes (2, $max_holes)
{
	cold_cache_with_holes($node_primary, $npages);
	($out, $err) = run_with_holes($node_primary, $holes, $sum_sql);
	is($out, $expected, "holes=$holes: same rows");
	like(
		$err,
		qr/reading over \d+ cached/,
		"holes=$holes: scan read over cached pages");
}

# With only pairs of cached pages (7 and 8), holes=1 must stop at each pair
# and holes=2 must read over it.
foreach my $holes (1, 2)
{
	cold_cache_with_holes($node_primary, $npages, undef, 7, 8);
	($out, $err) = run_with_holes($node_primary, $holes, $sum_sql);
	is($out, $expected, "pairs only, holes=$holes: same rows");
	if ($holes == 1)
	{
		unlike(
			$err,
			qr/reading over/,
			'pairs only, holes=1: no read over a pair');
	}
	else
	{
		like(
			$err,
			qr/reading over \d+ cached/,
			'pairs only, holes=2: read over pairs');
	}
}

### 2. Buffer accounting matches read-through off

my %buffers;
foreach my $holes (0, 2)
{
	cold_cache_with_holes($node_primary, $npages);
	($out, $err) = run_with_holes($node_primary, $holes,
		"EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF) $sum_sql"
	);
	($buffers{$holes}) = $out =~ /(shared hit=\d+ read=\d+)/;
	ok(defined $buffers{$holes},
		"holes=$holes: EXPLAIN reports hits and reads");
}
is($buffers{2}, $buffers{0},
	'hits and reads are counted as with read-through off');

### 3. ANALYZE and VACUUM use maintenance read streams.

# Scan the whole heap.  ANALYZE samples up to 30000 pages at target 100,
# and VACUUM must visit even pages marked all-visible.
foreach my $case (
	[ 'ANALYZE', 3, 'SET default_statistics_target = 100; ANALYZE t (k)' ],
	[ 'VACUUM', 1, 'VACUUM (DISABLE_PAGE_SKIPPING) t' ])
{
	my ($command, $dirty_first, $sql) = @$case;

	# With holes=1, only the dirty single pages can be read over.
	$updated =
	  cold_cache_with_holes($node_primary, $npages, $dirty_first, 7, 8);
	cmp_ok($updated, '>', 0, "dirtied every 10th page before $command");
	$sum_k += 1000000 * $updated;
	$expected = "$nrows|$sum_id|$sum_k";

	($out, $err) = run_with_holes($node_primary, 1, $sql);
	like(
		$err,
		qr/$heap_read, reading over [1-9]\d* cached/,
		"$command read over cached pages of t");
	is($node_primary->safe_psql($db, $sum_sql),
		$expected, "$command preserved the dirty cached tuples");
}
is( $node_primary->safe_psql($db, "SELECT count(*) FROM verify_heapam('t')"),
	'0',
	'verify_heapam on the primary');

### 4. Replica reading pages the primary has not flushed

$node_primary->safe_psql($db, 'UPDATE t SET k = k + 7 WHERE id % 11 = 0');
$expected = $node_primary->safe_psql($db, $sum_sql);
cmp_ok(
	$node_primary->safe_psql(
		$db,
		"SELECT count(*) FROM pg_buffercache WHERE isdirty AND relfilenode = pg_relation_filenode('t')"
	),
	'>', 0,
	'primary still has unflushed pages of t');
$node_primary->wait_for_catchup($node_replica);

# Cold replica cache, then cache every 10th page there before the scan.
$node_replica->restart;
$node_replica->safe_psql($db,
	'SELECT count(*) FROM t WHERE ctid = ANY(' . page_tids($npages, 5) . ')');
($out, $err) = run_with_holes($node_replica, 1, $sum_sql);
is($out, $expected,
	'replica reading over cached pages sees the primary rows');
like($err, qr/reading over \d+ cached/,
	'replica scan read over cached pages');
is( $node_replica->safe_psql($db, "SELECT count(*) FROM verify_heapam('t')"),
	'0',
	'verify_heapam on the replica');

### 5. Reads at the largest combine size supported by this build

my $max_combine = $node_primary->safe_psql($db,
	"SELECT max_val FROM pg_settings WHERE name = 'io_combine_limit'");

# Raise the server-wide cap before cold_cache_with_holes restarts the node.
$node_primary->append_conf('postgresql.conf',
	"io_max_combine_limit = $max_combine");
cold_cache_with_holes($node_primary, $npages);
($out, $err) = run_with_holes($node_primary, 2,
	"SET io_combine_limit = $max_combine; $sum_sql");
is($out, $expected, "io_combine_limit=$max_combine: same rows");
like(
	$err,
	qr/read $max_combine blocks of $heap_read, reading over [1-9]\d* cached/,
	"a full $max_combine-block read crossed cached pages");

$node_replica->stop;
$node_primary->stop;

done_testing();
