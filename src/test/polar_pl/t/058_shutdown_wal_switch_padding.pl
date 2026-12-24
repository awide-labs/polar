#!/usr/bin/perl
#
# 058_shutdown_wal_switch_padding.pl
#
# With archiving enabled, a shutdown switches to a new WAL segment before the
# shutdown checkpoint.  The unused rest of the old segment is padded with zero
# pages, which polar_skip_padding_zero_wal_pages (on by default) must keep
# from being written: with 1 GB segments on shared storage writing them takes
# tens of seconds, and the shutdown waits for it.
#
# Timing the shutdown would depend on the disk.  Instead, stamp the unused
# pages of the current segment with a pattern while the server is idle and
# look at them after the shutdown.  A padding page that was written is zeroed,
# a skipped one keeps the pattern.
#
# Skipping the writes is not enough with the WAL pipeliner: the process that
# pads the segment must not wait for the pipeliner once per page either.  Count
# the write rounds of the pipeliner during a segment switch to check that.
#
# IDENTIFICATION
#	  src/test/polar_pl/t/058_shutdown_wal_switch_padding.pl

use strict;
use warnings;
use Fcntl qw(SEEK_SET);
use IO::Handle;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $db = 'postgres';

# Overwrite the pages of a WAL segment from $start to its end.
sub stamp_pages
{
	my ($path, $start, $segsize, $stamp) = @_;

	open my $fh, '+<:raw', $path or die "could not open $path: $!";
	sysseek($fh, $start, SEEK_SET) or die "could not seek in $path: $!";
	for (my $off = $start; $off < $segsize; $off += length($stamp))
	{
		my $written = syswrite($fh, $stamp);
		die "could not write to $path: $!"
		  unless defined $written && $written == length($stamp);
	}
	$fh->sync or die "could not fsync $path: $!";
	close $fh or die "could not close $path: $!";
	return;
}

# Count the pages of a WAL segment from $start to its end that lost the stamp.
sub count_overwritten_pages
{
	my ($path, $start, $segsize, $stamp) = @_;
	my $overwritten = 0;

	open my $fh, '<:raw', $path or die "could not open $path: $!";
	sysseek($fh, $start, SEEK_SET) or die "could not seek in $path: $!";
	for (my $off = $start; $off < $segsize; $off += length($stamp))
	{
		my $nread = sysread($fh, my $page, length($stamp));
		die "could not read $path: $!"
		  unless defined $nread && $nread == length($stamp);
		$overwritten++ if $page ne $stamp;
	}
	close $fh;
	return $overwritten;
}

sub test_shutdown
{
	my ($name, $pipeline_mode) = @_;
	my $conf =
	  $pipeline_mode
	  ? "polar_wal_pipeline_enable = on\npolar_wal_pipeline_mode = $pipeline_mode"
	  : 'polar_wal_pipeline_enable = off';

	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->polar_init_primary(extra => ['--wal-segsize=16']);

	# wal_buffers is much smaller than a segment, because the padding pages
	# still in WAL buffers when the switch record is flushed are written even
	# where skipping works.  Everything else keeps the idle server from
	# writing WAL or switching segments on its own.
	$node->append_conf(
		'postgresql.conf', qq[
archive_mode = on
archive_command = 'true'
archive_timeout = 0
wal_buffers = 1MB
polar_skip_padding_zero_wal_pages = on
autovacuum = off
checkpoint_timeout = 1h
logging_collector = off
$conf
]);
	$node->start;

	$node->safe_psql($db, 'CREATE EXTENSION polar_monitor');

	# Move to the beginning of a new segment, to have a lot to pad.
	$node->safe_psql($db, 'SELECT pg_switch_wal()');
	$node->safe_psql($db, 'CREATE TABLE t AS SELECT 1 AS a');

	if ($pipeline_mode)
	{
		my $writes_sql = 'SELECT total_writes FROM polar_wal_pipeline_stats';
		my $segment_pages = $node->safe_psql(
			$db, q[
SELECT pg_size_bytes(current_setting('wal_segment_size')) /
	   current_setting('wal_block_size')::int]);

		my $writes = -$node->safe_psql($db, $writes_sql);
		$node->safe_psql($db, 'SELECT pg_switch_wal()');
		$writes += $node->safe_psql($db, $writes_sql);
		note "$name: $writes write rounds for $segment_pages pages";
		cmp_ok(
			$writes, '<',
			$segment_pages / 4,
			"$name: a segment switch does not wait for every page");
	}

	$node->safe_psql($db, 'CREATE TABLE t2 AS SELECT 1 AS a');
	$node->safe_psql($db, 'CHECKPOINT');

	my ($segment, $offset, $segsize, $blcksz) = split /\|/, $node->safe_psql(
		$db, q[
SELECT file_name, file_offset,
	   pg_size_bytes(current_setting('wal_segment_size')),
	   current_setting('wal_block_size')
FROM pg_walfile_name_offset(pg_current_wal_insert_lsn())]);
	my $path = $node->polar_get_datadir . "/pg_wal/$segment";

	# Leave room for WAL that is written before the switch.
	my $start = (int($offset / $blcksz) + 1) * $blcksz + 1024 * 1024;
	my $npages = ($segsize - $start) / $blcksz;
	cmp_ok(
		$npages * $blcksz,
		'>',
		$segsize / 2,
		"$name: most of the segment is unused");

	my $stamp = 'P' x $blcksz;
	stamp_pages($path, $start, $segsize, $stamp);
	is(count_overwritten_pages($path, $start, $segsize, $stamp),
		0, "$name: the unused pages are stamped");

	$node->stop('fast');

	my $overwritten =
	  count_overwritten_pages($path, $start, $segsize, $stamp);
	note "$name: shutdown wrote $overwritten of $npages padding pages";
	cmp_ok(
		$overwritten, '<',
		$npages / 4,
		"$name: shutdown does not write the WAL segment padding");

	# The result means nothing if the shutdown did not switch segments.
	my ($stdout) = run_command([ 'pg_controldata', $node->data_dir ]);
	my ($checkpoint_segment) =
	  $stdout =~ /^Latest checkpoint's REDO WAL file:\s*([0-9A-F]{24})$/m;
	cmp_ok($checkpoint_segment // '',
		'gt', $segment,
		"$name: the shutdown checkpoint is in a later segment");
	return;
}

# The checkpointer writes the padding itself.
test_shutdown('no_pipeline', 0);

# The WAL pipeliner writes the padding, and the checkpointer waits for it.  The
# modes divide the work between the threads of the pipeliner differently.
test_shutdown("pipeline_mode_$_", $_) foreach (1 .. 5);

done_testing();
