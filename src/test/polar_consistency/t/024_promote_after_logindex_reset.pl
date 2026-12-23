# A replica that survives a primary restart can have FLUSHED logindex tables
# that the primary removed when it reset the shared logindex.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# Generate WAL in small batches until the first table reaches storage.
# The number of rows needed depends on the table capacity and WAL volume.
sub save_first_table
{
	my ($primary, $rows) = @_;
	my $dir = $primary->polar_get_datadir . '/pg_logindex';

	for (1 .. 100)
	{
		$primary->safe_psql(
			'postgres',
			"INSERT INTO t SELECT $rows + i FROM generate_series(1, 4000) i;
			 CHECKPOINT");
		$rows += 4000;
		return $rows if -s "$dir/0000.tbl";
	}
	die "primary did not save a logindex table";
}

for my $case (qw(reset reuse))
{
	my $primary = PostgreSQL::Test::Cluster->new("primary_$case");
	$primary->polar_init_primary;
	my $replica = PostgreSQL::Test::Cluster->new("replica_$case");
	$replica->polar_init_replica($primary);
	$replica->append_conf('postgresql.conf',
		"restart_after_crash=on\nlogging_collector=off")
	  if $case eq 'reuse';
	my $dir = $primary->polar_get_datadir . '/pg_logindex';
	my $meta =
	  [ 'polar_tools', 'logindex-meta', '-f', "$dir/log_index_meta" ];

	$primary->start;
	$primary->polar_create_slot($replica->name);
	$primary->safe_psql('postgres',
		'CREATE EXTENSION polar_monitor; CREATE TABLE t (i int PRIMARY KEY)');
	my $rows = save_first_table($primary, 0);
	command_like($meta, qr/max_table_id=1 /,
		'primary saved logindex table 1');
	my $first_table = slurp_file("$dir/0000.tbl");

	# Load the saved table, then put WAL into the replica's table 2.
	$replica->start;
	$rows++;
	$primary->safe_psql('postgres', "INSERT INTO t VALUES ($rows)");
	$primary->wait_for_catchup($replica);
	$primary->stop;

	# Force the same reset as a timeline mismatch, without two switchovers.
	rename $dir, "$dir.old" or die "could not move $dir: $!";
	mkdir $dir, 0700 or die "could not create $dir: $!";
	$primary->start;
	$primary->safe_psql('postgres', 'CHECKPOINT');
	$rows = save_first_table($primary, $rows) if $case eq 'reuse';
	$primary->wait_for_catchup($replica);
	$primary->stop;

	local $ENV{PGCTLTIMEOUT} = 30;
	if ($case eq 'reuse')
	{
		# The new table 1 overlaps the replica's old table 2.  Send the
		# request without waiting for pg_ctl's promotion timeout.
		command_like($meta, qr/max_table_id=1 /, 'primary reused table ID 1');
		my $before = slurp_file("$dir/log_index_meta");
		my $offset = -s $replica->logfile;
		command_ok([ 'pg_ctl', '-D', $replica->data_dir, '-W', 'promote' ],
			'sent promotion request');
		$replica->wait_for_log(
			qr/all server processes terminated; reinitializing/, $offset);
		ok( $replica->log_contains(
				qr/cannot promote logindex "pg_logindex": table 2 overlaps/,
				$offset),
			'promotion rejected the overlapping table');
		ok( $replica->poll_query_until(
				'postgres',
				q{SELECT pg_is_in_recovery() AND polar_node_type() = 'replica'
				    AND current_setting('transaction_read_only') = 'on'}),
			'crash recovery returned the node to read-only replica mode');
		ok( slurp_file("$dir/log_index_meta") eq $before,
			'rejected promotion left the shared metadata unchanged');

		# Crash recovery keeps the postmaster.  A full restart resets its
		# promotion state and the storage mount before a fresh request.
		$replica->restart;
	}
	else
	{
		command_like(
			$meta,
			qr/max_table_id=0 /,
			'primary reset the shared logindex');
	}

	$replica->promote;
	ok( $replica->poll_query_until(
			'postgres',
			"SELECT NOT pg_is_in_recovery() AND count(*) = $rows FROM t"),
		'promoted replica sees all rows');

	# A stuck flush loop prevents the logindex worker from processing shutdown.
	if (!ok($replica->stop('fast', fail_ok => 1),
			'promoted replica shuts down'))
	{
		$replica->stop('immediate');
		# pg_checksums cannot check the shared storage after an immediate stop.
		$primary->{_enable_data_checksums} = 0;
		$replica->{_enable_data_checksums} = 0;
		next;
	}

	if ($case eq 'reset')
	{
		command_like($meta, qr/max_table_id=[1-9]/,
			'promoted replica saved table 1');
		ok(index(slurp_file("$dir/0000.tbl"), $first_table) == 0,
			'restored table 1 matches the original');
	}
}

done_testing();
