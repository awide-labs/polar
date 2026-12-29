#!/usr/bin/perl
# 054_shutdown_redirected_checkpoint.pl
#	  Fast shutdown hangs when it redirects a blocked online checkpoint
#	  into polar_flush_buffer_for_shutdown().
#
#	  An online checkpoint that cannot reach its redo point waits in
#	  polar_wait_consistent_lsn().  When the shutdown request arrives it
#	  calls polar_flush_buffer_for_shutdown(checkPoint.redo), which calls
#	  XLogFlush(redo).  If WAL past the redo is already flushed, as after
#	  any commit since the redo, that is a no-op.  By then the postmaster
#	  has stopped the backends, walwriter and bgwriter, so no one else
#	  flushes WAL.  (When the flushed WAL is still behind the redo,
#	  XLogFlush usually flushes all inserted WAL and the hang does not
#	  happen; it stops short only at a stale logInsertResult.)
#
#	  A page that is dirty since before the redo and was changed again
#	  after it by a transaction that fast shutdown kills has its latest
#	  change in WAL nobody flushes.  The replica cannot receive that WAL,
#	  its apply lsn stays below the page lsn, the page can never be
#	  written, and the flush-wait loop spins while the replica stays
#	  connected.
#
#	  The test pauses the replica's startup process so the online
#	  checkpoint blocks with a "Checkpoint blocked" warning, which marks
#	  that it is past CheckPointGuts and waiting.  The replica is resumed
#	  before the stop, so it can replay all flushed WAL.  The open
#	  transaction's WAL stays unflushed: the walwriter flushes only
#	  completed WAL pages or up to the async commit lsn.  Copy buffers are
#	  disabled, see configure_quiet().
#
#	  Whether the hang happens depends on a race at shutdown.  The killed
#	  transaction's abort record sets the async commit lsn.  If the
#	  walwriter sees it before its own SIGTERM, it writes the tail (without
#	  a flush), LogwrtRqst.Write moves to the end of it, and XLogFlush(redo)
#	  then flushes all of it.  The bgwriter's standby snapshots also ask the
#	  walwriter to flush.  The test pauses the walwriter from before the
#	  post-redo change until the backend has exited, so it never writes or
#	  flushes the tail.
#
#	  Subtests:
#	    - control:     the open transaction changes the page only before
#	                   the checkpoint redo.  Shutdown flushes WAL to the
#	                   redo, the replica catches up, the page is written
#	                   and shutdown completes.  Best effort: if that change
#	                   gets flushed before the stop, the checkpoint ends on
#	                   its own and the redirect check is skipped.
#	    - post-redo:   the transaction changes the same page again after
#	                   the redo.  Expected to complete as well; on the
#	                   affected code it hangs until PGCTLTIMEOUT.
#	    - walsender:   the page is changed by a replication=database
#	                   session while the redirected checkpoint is already
#	                   in its flush-wait loop.  The postmaster does not stop
#	                   walsenders before the shutdown checkpoint, and they
#	                   enter stopping mode only in ShutdownXLOG(), after the
#	                   redirected checkpoint, so such a session can still
#	                   write WAL.  The loop must flush that WAL too.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(time usleep);
use POSIX       ();

my $db = 'postgres';
my $shutdown_timeout = 30;
$ENV{PGCTLTIMEOUT} = $shutdown_timeout;

my @nodes_for_cleanup;

END
{
	for my $n (@nodes_for_cleanup)
	{
		next unless defined $n && $n->polar_postmaster_is_alive;
		# An immediate stop leaves pg_control in production, so skip the
		# harness's END pg_checksums sweep for this node.
		$n->{_enable_data_checksums} = 0;
		$n->stop('immediate', fail_ok => 1);
	}
}

sub configure_quiet
{
	my ($node) = @_;

	$node->append_conf(
		'postgresql.conf', q[
autovacuum = off
checkpoint_timeout = 1h
polar_force_flush_buffer = off
logging_collector = off
log_checkpoints = on
bgwriter_delay = 10
]);
	# Without this the bgwriter copies block 0 right after its first,
	# pre-redo change.  Once the replica replays to the redo that copy may
	# be written, and the consistent lsn passes the redo however far the
	# page itself is ahead.  With copy buffers on, the hang needs the page
	# to change after the redo before the bgwriter copies or writes it
	# (not shown by this test).
	$node->append_conf('postgresql.conf', 'polar_copy_buffers = 0');
}

sub lsn_lt
{
	my ($node, $a, $b) = @_;
	return $node->safe_psql($db, qq[SELECT '$a'::pg_lsn < '$b'::pg_lsn]) eq
	  't';
}

sub block_of_row
{
	my ($session) = @_;
	my $blk = $session->query_safe(
		q[SELECT (ctid::text::point)[0]::int FROM t WHERE id = 1]);
	chomp $blk;
	return $blk;
}

# Set up a primary and a replica, and leave an online checkpoint waiting
# in polar_wait_consistent_lsn() for block 0 of t, which an open
# transaction changed before the checkpoint's redo.  The replica's
# startup process is left paused.
sub start_blocked_checkpoint
{
	my ($tag) = @_;

	my $primary = PostgreSQL::Test::Cluster->new("${tag}_primary");
	$primary->polar_init_primary;
	configure_quiet($primary);
	# polar_worker preallocates WAL and fullpage files when the shutdown
	# wakes it, and ignores SIGTERM until done: about 2s per stop.
	$primary->append_conf('postgresql.conf',
		'polar_worker.enable_polar_worker = off');
	push @nodes_for_cleanup, $primary;

	my $replica = PostgreSQL::Test::Cluster->new("${tag}_replica");
	$replica->polar_init_replica($primary);
	configure_quiet($replica);
	push @nodes_for_cleanup, $replica;

	$primary->start;
	$primary->polar_create_slot($replica->name);
	$primary->safe_psql($db, 'CREATE EXTENSION polar_monitor');
	# A low fillfactor keeps every update of the row HOT on block 0.
	$primary->safe_psql($db,
		'CREATE TABLE t (id int, v int) WITH (fillfactor = 10)');
	$primary->safe_psql($db, 'INSERT INTO t VALUES (1, 0)');
	$replica->start;

	# Leave no dead catalog tuples: a later query could prune a catalog
	# page (likely pg_class) without flushing that WAL.  The apply lsn would
	# then freeze exactly at the page's oldest lsn, and the checkpoint would
	# block without the warning we wait for.
	$primary->safe_psql($db, 'VACUUM');

	# Write out block 0 so the open transaction below is what dirties it
	# first, after the apply lsn gets frozen.
	$primary->safe_psql($db, 'CHECKPOINT');
	$primary->wait_for_catchup($replica->name, 'replay',
		$primary->lsn('insert'));
	ok( $primary->poll_query_until(
			$db, q[SELECT polar_oldest_apply_lsn() <> '0/0'::pg_lsn]),
		"[$tag] replica feedback recorded an apply lsn");

	# From here on nothing may commit a write on the primary: a commit
	# flushes WAL and would let the replica catch up.

	# 1. Freeze the replica's apply lsn so the online checkpoint below
	#    blocks with a "Checkpoint blocked" warning we can wait for.
	$replica->stop_child('startup');
	my $frozen = $replica->safe_psql($db, q[SELECT pg_last_wal_replay_lsn()]);
	$primary->poll_query_until($db,
		qq[SELECT polar_oldest_apply_lsn() >= '$frozen'::pg_lsn])
	  or die "[$tag] apply lsn never reached $frozen";
	# Move WAL past the frozen apply lsn without dirtying a shared
	# buffer, so block 0 gets an oldest lsn strictly above it.  Only then
	# does the blocked checkpoint warn.
	$primary->safe_psql($db, 'SELECT pg_current_xact_id()');

	# 2. Open transaction: change block 0, leave the WAL unflushed.
	my $txn = $primary->background_psql($db);
	$txn->query_safe('BEGIN');
	$txn->query_safe('UPDATE t SET v = v + 1 WHERE id = 1');
	my $blk_before = block_of_row($txn);

	# 3. Online checkpoint.  It gets past CheckPointGuts and waits in
	#    polar_wait_consistent_lsn(): block 0 is dirty since before its
	#    redo and cannot be written past the frozen apply lsn.
	my $before_redo = $primary->lsn('insert');
	my $log_offset = -s $primary->logfile;
	my $ckpt = $primary->background_psql($db);
	$ckpt->query_until(qr/starting_checkpoint/,
		"\\echo starting_checkpoint\nCHECKPOINT;\n");
	$primary->wait_for_log(qr/Checkpoint blocked/, $log_offset);

	return {
		primary => $primary,
		replica => $replica,
		txn => $txn,
		ckpt => $ckpt,
		blk_before => $blk_before,
		before_redo => $before_redo,
		log_offset => $log_offset,
	};
}

# Check from the log that the online checkpoint was started and was still
# waiting when the shutdown request arrived, i.e. it was redirected.
sub check_redirected
{
	my ($tag, $log) = @_;

	like(
		$log,
		qr/checkpoint starting: immediate force wait/,
		"[$tag] the online checkpoint was started");

	my $shutdown_pos =
	  $log =~ /received fast shutdown request/ ? $-[0] : length($log);
	return $log !~ /checkpoint complete/ || $-[0] > $shutdown_pos;
}

sub run_case
{
	my ($tag, $change_after_redo) = @_;

	my $c = start_blocked_checkpoint($tag);
	my ($primary, $replica, $txn, $ckpt) = @$c{qw(primary replica txn ckpt)};
	my ($blk_before, $before_redo, $log_offset) =
	  @$c{qw(blk_before before_redo log_offset)};

	# 4. Optionally change the same page again, after the redo.  Commit
	#    something else first, so WAL past the redo is flushed and the
	#    shutdown's XLogFlush(redo) has nothing to do.
	#
	#    Pause the walwriter before that change and keep it paused until
	#    the transaction's backend has exited at shutdown (step 6).
	#    Otherwise it can flush the change: the bgwriter logs a standby
	#    snapshot after it and asks the walwriter to flush through it.  On
	#    resume the walwriter handles the pending SIGTERM before any flush.
	my $txn_pid = $txn->query_safe('SELECT pg_backend_pid()');
	chomp $txn_pid;
	my $walwriter_pid = $primary->find_child('walwriter');
	die "[$tag] walwriter not found" unless $walwriter_pid;
	if ($change_after_redo)
	{
		# This commit writes no other WAL, so it is asynchronous: wait for
		# the walwriter to flush it before pausing the walwriter.
		$primary->safe_psql($db, 'SELECT pg_current_xact_id()');
		my $committed = $primary->lsn('insert');
		$primary->poll_query_until($db,
			qq[SELECT pg_current_wal_flush_lsn() >= '$committed'::pg_lsn])
		  or die "[$tag] the commit after the redo was not flushed";
	}
	$primary->stop_child('walwriter');
	if ($change_after_redo)
	{
		$txn->query_safe('UPDATE t SET v = v + 1 WHERE id = 1');
		is(block_of_row($txn), $blk_before,
			"[$tag] post-redo change stayed on block $blk_before");
	}

	my $tail = $primary->lsn('insert');
	my $flushed = $primary->lsn('flush');
	note "[$tag] insert before redo $before_redo, tail $tail, "
	  . "flushed $flushed";
	# The post-redo change must not be flushed.  The control case does
	# not depend on it: its only change is before the redo, and WAL is
	# flushed to the redo anyway.
	ok(lsn_lt($primary, $flushed, $tail),
		"[$tag] precondition: the post-redo change is not flushed")
	  if $change_after_redo;

	# 5. Let the replica replay all flushed WAL, then fast-stop.  The
	#    shutdown request redirects the waiting checkpoint into
	#    polar_flush_buffer_for_shutdown(redo).
	$replica->resume_child('startup');
	$primary->poll_query_until($db,
		qq[SELECT polar_oldest_apply_lsn() >= '$flushed'::pg_lsn])
	  or die "[$tag] replica did not replay the flushed WAL";

	# 6. Resume the walwriter only once the transaction's backend has
	#    exited, so it never writes the killed transaction's WAL.
	my $helper = fork();
	defined $helper or die "[$tag] fork failed: $!";
	if ($helper == 0)
	{
		my $deadline = time() + 60;
		usleep(10_000) while kill(0, $txn_pid) && time() < $deadline;
		kill 'CONT', $walwriter_pid;
		POSIX::_exit(0);
	}

	my $t0 = time();
	my $stop_ok = $primary->stop('fast', fail_ok => 1);
	my $elapsed = time() - $t0;
	waitpid($helper, 0);
	note sprintf("[%s] fast stop returned %s after %.1fs",
		$tag, $stop_ok ? 'success' : 'failure', $elapsed);

	my $log = slurp_file($primary->logfile, $log_offset);
	# The case only means something if the online checkpoint was
	# redirected.
	my $redirected = check_redirected($tag, $log);
  SKIP:
	{
		# The control's only change can get flushed before the stop (seen
		# once); then the checkpoint finishes on its own.
		skip "[$tag] online checkpoint finished before the shutdown", 1
		  if !$redirected && !$change_after_redo;
		ok($redirected,
			"[$tag] the online checkpoint was still waiting at shutdown");
	}

	ok($stop_ok,
		"[$tag] fast shutdown completed within ${shutdown_timeout}s");

	if (!$stop_ok)
	{
		# Show that this is the redirected-checkpoint hang: the shutdown
		# checkpoint never started, and the replica, still streaming,
		# replayed past the old redo but not to the end of the WAL.
		my $replayed =
		  $replica->safe_psql($db, q[SELECT pg_last_wal_replay_lsn()]);
		diag(   "[$tag] hang: replica replayed to $replayed, "
			  . "WAL before redo ended at $before_redo, "
			  . "unflushed tail ends at $tail");
		unlike(
			$log,
			qr/checkpoint starting: shutdown/,
			"[$tag] hang: the shutdown checkpoint never started");
		ok( !lsn_lt($replica, $replayed, $before_redo),
			"[$tag] hang: replica replayed up to the old redo");
		ok(lsn_lt($replica, $replayed, $tail),
			"[$tag] hang: replica is stuck before the unflushed tail");

		# Keep the END pg_checksums sweep off this unclean shutdown.
		$primary->{_enable_data_checksums} = 0;
		$primary->stop('immediate', fail_ok => 1);
	}

	# Both sessions were killed by the shutdown.
	eval { $txn->quit };
	eval { $ckpt->quit };
	$replica->stop('immediate', fail_ok => 1);
}

sub run_walsender_case
{
	my ($tag) = @_;

	my $c = start_blocked_checkpoint($tag);
	my ($primary, $replica, $txn, $ckpt) = @$c{qw(primary replica txn ckpt)};
	my ($blk_before, $log_offset) = @$c{qw(blk_before log_offset)};

	# A database walsender session.  Fast shutdown does not kill it before
	# the shutdown checkpoint, so it can still change block 0 while the
	# redirected checkpoint waits.
	my $wsnd = $primary->background_psql($db, replication => 'database');

	# The fault logs from inside the flush-wait loop, i.e. after the
	# loop's entry flush.  The replica stays paused, so the loop spins
	# until the test resumes it.
	$primary->safe_psql($db, 'CREATE EXTENSION faultinjector');
	$primary->safe_psql($db,
		q[SELECT inject_fault('polar_shutdown_flush_loop', 'enable', '', '', 1, 1, 0)]
	);

	# pg_ctl stop waits, so request the stop without waiting and watch the
	# postmaster from here.
	my $pgdata = $primary->data_dir;
	my $pidfile = "$pgdata/postmaster.pid";
	my $t0 = time();
	PostgreSQL::Test::Utils::system_or_bail('pg_ctl', '-D', $pgdata,
		'-m', 'fast', '-W', 'stop');
	$primary->wait_for_log(qr/POLAR fault: polar_shutdown_flush_loop reached/,
		$log_offset);

	# Change block 0 again and leave the WAL unflushed: no commit.  The
	# open transaction above was killed, so its row lock is gone.
	#
	# Sample the flush lsn before the change: with the fix the loop can
	# flush the change at any moment after it.  The change ending past
	# that lsn shows it was written after the loop's entry flush.
	my $flushed = $wsnd->query_safe(q[SELECT pg_current_wal_flush_lsn()]);
	chomp $flushed;
	$wsnd->query_safe('BEGIN');
	$wsnd->query_safe('UPDATE t SET v = v + 1 WHERE id = 1');
	my $tail = $wsnd->query_safe(q[SELECT pg_current_wal_insert_lsn()]);
	chomp $tail;
	is(block_of_row($wsnd), $blk_before,
		"[$tag] walsender change stayed on block $blk_before");
	note "[$tag] during the flush loop: flushed before the change "
	  . "$flushed, change ends at $tail";
	ok( $wsnd->query_safe(qq[SELECT '$flushed'::pg_lsn < '$tail'::pg_lsn]) =~
		  /^t/,
		"[$tag] precondition: the walsender change was written after "
		  . "the entry flush");

	# Let the replica replay whatever gets flushed.
	$replica->resume_child('startup');

	usleep(100_000) while -e $pidfile && time() < $t0 + $shutdown_timeout;
	my $stop_ok = !-e $pidfile;
	note sprintf(
		"[%s] fast stop %s after %.1fs",
		$tag,
		$stop_ok ? 'completed' : 'still running',
		time() - $t0);

	my $log = slurp_file($primary->logfile, $log_offset);
	ok(check_redirected($tag, $log),
		"[$tag] the online checkpoint was still waiting at shutdown");
	ok($stop_ok,
		"[$tag] fast shutdown completed within ${shutdown_timeout}s");

	if ($stop_ok)
	{
		$primary->_update_pid(0);
	}
	else
	{
		my $replayed =
		  $replica->safe_psql($db, q[SELECT pg_last_wal_replay_lsn()]);
		diag(   "[$tag] hang: replica replayed to $replayed, "
			  . "walsender change ends at $tail");
		unlike(
			$log,
			qr/checkpoint starting: shutdown/,
			"[$tag] hang: the shutdown checkpoint never started");
		ok(lsn_lt($replica, $replayed, $tail),
			"[$tag] hang: replica is stuck before the walsender change");

		# Keep the END pg_checksums sweep off this unclean shutdown.
		$primary->{_enable_data_checksums} = 0;
		$primary->stop('immediate', fail_ok => 1);
	}

	# All three sessions were killed by the shutdown.
	eval { $txn->quit };
	eval { $ckpt->quit };
	eval { $wsnd->quit };
	$replica->stop('immediate', fail_ok => 1);
}

subtest 'open transaction changes the page only before the redo' => sub {
	run_case('control', 0);
};

subtest 'open transaction changes the page again after the redo' => sub {
	run_case('post_redo', 1);
};

subtest 'walsender session changes the page during the flush loop' => sub {
	# The test syncs on the polar_shutdown_flush_loop fault.
	plan skip_all => 'requires a --enable-fault-injector build'
	  unless ($ENV{enable_fault_injector} // '') eq 'yes';
	run_walsender_case('walsender');
};

done_testing();
