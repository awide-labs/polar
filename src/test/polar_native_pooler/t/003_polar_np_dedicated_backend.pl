# Native Pooler: a client that needs backend-private state gets its own backend.
#
# A pooled backend serves one client after another and does not exit in
# between, so any per-client state that lives in the process rather than in
# PolarSessionContext would be inherited by the next client.  For the kinds of
# state that cannot reasonably be moved into the session, Native Pooler takes
# the backend out of the pool instead: it sets
# MyProc->polar_is_backend_dedicated, and the dispatcher then never hands that
# backend to anybody else.
#
# This covers every such escalation that a TAP test on Linux can reach.  Four
# of them were missing from the port and are what this test was written for;
# the rest already worked and are pinned here because they are exactly as easy
# to lose -- the four that went missing did so by being edited out of files
# nobody re-read.
#
#   tablecmds.c              CREATE TEMP TABLE, unless ON COMMIT DROP
#   async.c                  LISTEN
#   portalcmds.c             DECLARE ... WITH HOLD
#   lock.c                   a session-level advisory lock
#   dfmgr.c                  loading a library that has _PG_init()
#   guc.c                    a custom (placeholder) variable
#   guc.c                    a GUC_SESSION_DEDICATED variable
#   guc.c                    turning polar_enable_native_pooler off
#   guc.c                    a GUC named in polar_np_dedicated_guc_names
#   guc.c                    a function from polar_np_dedicated_extension_names
#   guc.c                    a db/user pair in polar_np_dedicated_dbuser_names
#   polar_session_context.c  polar_np_session_schedule_policy = dedicated
#
# The remaining ones in the tree are out of reach here, for reasons that are
# not going to change:
#
#   pg_locale.c              pg_perm_setlocale(), inside #ifdef WIN32
#   guc.c "unknown extenal variable"
#                            a non-placeholder custom GUC is defined from an
#                            extension's _PG_init(), and internal_load_library()
#                            has already dedicated the backend by then, so the
#                            POLAR_NP_NOT_DEDICATED() guard keeps this one quiet
#   guc.c "session makeDefault"
#                            an internal invariant; it carries Assert(false)
#   polar_session_context.c  four sites that fire on shared-memory exhaustion
#                            or on a memory context of the wrong type surviving
#                            a transaction.  That is what check_np_oom is for,
#                            and a separate defect makes that suite write about
#                            175 MB of log per second.
#
# The cases that must *not* escalate -- ON COMMIT DROP temp tables,
# transaction-scoped advisory locks, VACUUM, cursors without WITH HOLD -- are
# checked as well, because dedicating on those would quietly disable pooling
# rather than break anything visible.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_dedicated');
$node->polar_init_primary;

my $np = PolarNativePooler->new($node);

$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 8,
		extra => q{shared_preload_libraries = 'polar_monitor'}));

$node->start;

# Only section 12 needs polar_monitor.  Everything else reads the backend pid
# with backend_pid(), which is core SQL and loads nothing.  That is
# deliberate: internal_load_library() dedicates a pooled backend as soon as it
# loads a library with a _PG_init() (section 7), so a co-location check that
# had to call into an extension would stop proving anything the day that
# extension gained one.  In section 12 polar_session_backend_pid() would even
# be one of the calls under test.
#
# Section 12 has no such choice: it has to call a function out of a real
# library.  polar_monitor is named in shared_preload_libraries above, so the
# postmaster loads it once and every backend inherits it on file_list -- the
# _PG_init() branch of internal_load_library() is never reached in a backend,
# whether or not polar_monitor ever gains one, and section 12 measures the rule
# it means to measure.  Section 7 uses plpgsql, which is not preloaded, so the
# _PG_init() rule itself is still checked.
$node->safe_psql('postgres', 'CREATE EXTENSION polar_monitor');

# The co-location checks need a pool of exactly one backend.  psql quits
# before its backend has closed the session, and a dedicated backend is counted
# until it exits.  A client that arrives in that window finds no idle backend,
# the dispatcher starts another one, and from then on the pool hands its
# clients to both in turn.  settle() waits the window out.
#
# The watcher gets a pool of its own, because the pool key includes
# application_name.  It dedicates its backend first, so it never queues and
# none of the rules below logs an escalation for it.
my $watcher;
{
	local $ENV{PGAPPNAME} = 'np_watcher';
	$watcher = $np->psql_session();
}
$watcher->query_safe('SET polar_enable_native_pooler = off');

# Nobody is queued, and every backend but the watcher's is idle.
sub settle
{
	is( $np->wait_for_in_session(
			$watcher,
			'SELECT n_pending_clients = 0 AND n_backends - n_idle_backends = 1 '
			  . 'FROM polar_stat_dispatcher()',
			't'),
		't',
		'the pool is idle');
	return;
}

settle();

#
# 0. Control: with none of these actions, consecutive clients do share one
#    backend.  Every case below says "a different backend", which would be
#    trivially true if the pool never reused one.
#
my $control = $np->psql_session();
my $pooled_pid = backend_pid($control);
$control->quit;
settle();

my $control2 = $np->psql_session();
is(backend_pid($control2), $pooled_pid,
	'control: a client that needs nothing private reuses the pooled backend');
$control2->quit;
settle();

# Runs $action in a fresh client and checks that its backend left the pool.
# Returns the pid the pool serves from afterwards, so the next case can assert
# co-location against it.
#
#   $log_re  the escalation the action must log
#   $check   optional sub run on the next client, to show the state is gone
sub dedicates
{
	my ($name, $action, $log_re, $check) = @_;

	my $before = $np->log_count($log_re);

	my $doer = $np->psql_session();
	my $doer_pid = backend_pid($doer);
	is($doer_pid, $pooled_pid,
		"$name: the client started on the pooled backend");

	$doer->query_safe($action);
	is( $np->wait_log_count($log_re, $before + 1),
		$before + 1,
		"$name: escalation logged exactly once");
	$doer->quit;
	settle();

	my $next = $np->psql_session();
	my $next_pid = backend_pid($next);
	isnt($next_pid, $doer_pid,
		"$name: the next client landed on a different backend");

	$check->($next, $name) if defined $check;
	$next->quit;
	settle();

	return $next_pid;
}

# Builds a $check that runs $probe on the next client and requires it to fail
# with $probe_re.
sub must_fail
{
	my ($probe, $probe_re) = @_;

	return sub {
		my ($next, $name) = @_;

		query_fails($next, $probe,
			"$name: the next client cannot reach the state",
			$probe_re, "$name: and fails for the right reason");
	};
}

#
# 1. CREATE TEMP TABLE.  The temporary schema is named pg_temp_<MyBackendId>,
#    after the process, so it cannot follow the session anywhere.
#
my $temp_re =
  qr/polar native pooler set dedicated from non ONCOMMIT_DROP temp table/;

$pooled_pid = dedicates(
	'CREATE TEMP TABLE',
	'CREATE TEMP TABLE atmp(i int)',
	$temp_re, must_fail('SELECT * FROM pg_temp.atmp', qr/does not exist/));

#
# 2. The same table, created through search_path, without the word TEMP.
#    RangeVarGetAndCheckCreationNamespace() is what makes this a temp table, so
#    an escalation tested before that call -- which is where PolarDB 11 puts
#    it -- never fires here.
#
$pooled_pid = dedicates(
	'CREATE TABLE under search_path = pg_temp',
	'SET search_path = pg_temp, public; CREATE TABLE probe2(i int)',
	$temp_re,
	must_fail(
		'SET search_path = pg_temp, public; SELECT * FROM probe2',
		qr/relation "probe2" does not exist/));

#
# 3. ON COMMIT DROP is exempt, and has to stay exempt.  Such a table is gone
#    when the transaction ends, and a backend only changes client between
#    transactions, so there is nothing left to leak.
#
my $before_oncommit = $np->log_count($temp_re);

my $oncommit = $np->psql_session();
is(backend_pid($oncommit), $pooled_pid,
	'ON COMMIT DROP: the client started on the pooled backend');
$oncommit->query_safe(
	'BEGIN; CREATE TEMP TABLE dropme(i int) ON COMMIT DROP; COMMIT');
$np->log_barrier($oncommit);
is($np->log_count($temp_re),
	$before_oncommit, 'ON COMMIT DROP temp table did not escalate');
$oncommit->quit;
settle();

my $after_oncommit = $np->psql_session();
is(backend_pid($after_oncommit),
	$pooled_pid, 'ON COMMIT DROP left the backend in the pool');
$after_oncommit->quit;
settle();

#
# 4. LISTEN.  The channel list is process state that outlives the transaction.
#
my $listen_re = qr/polar native pooler set dedicated from Async_Listen/;
my $before_listen = $np->log_count($listen_re);

my $listen = $np->psql_session();
my $listen_pid = backend_pid($listen);
is($listen_pid, $pooled_pid,
	'LISTEN: the client started on the pooled backend');

$listen->query_safe('LISTEN leaked_channel');
is( $np->wait_log_count($listen_re, $before_listen + 1),
	$before_listen + 1,
	'LISTEN: escalation logged exactly once');

# Still once after a second LISTEN: POLAR_NP_NOT_DEDICATED() keeps the flag,
# and the log line, from repeating.
$listen->query_safe('LISTEN another_channel');
$np->log_barrier($listen);
is( $np->log_count($listen_re),
	$before_listen + 1,
	'LISTEN: the second LISTEN did not log again');
$listen->quit;
settle();

my $after_listen = $np->psql_session();
$pooled_pid = backend_pid($after_listen);
isnt($pooled_pid, $listen_pid,
	'LISTEN: the next client landed on a different backend');
is( $after_listen->query_safe('SELECT count(*) FROM pg_listening_channels()'),
	'0', 'LISTEN: the next client is subscribed to nothing');
$after_listen->quit;
settle();

#
# 5. A session-level advisory lock.  It is held until the client releases it,
#    so it is still held at handover.
#
my $adv_re =
  qr/polar native pooler set dedicated from LockAcquireExtended lockmode/;
my $before_lock = $np->log_count($adv_re);

my $lock = $np->psql_session();
my $lock_pid = backend_pid($lock);
is($lock_pid, $pooled_pid,
	'session advisory lock: the client started on the pooled backend');

$lock->query_safe('SELECT pg_advisory_lock(4242)');
is( $np->wait_log_count($adv_re, $before_lock + 1),
	$before_lock + 1,
	'session advisory lock: escalation logged exactly once');
$lock->quit;
settle();

my $after_lock = $np->psql_session();
$pooled_pid = backend_pid($after_lock);
isnt($pooled_pid, $lock_pid,
	'session advisory lock: the next client landed on a different backend');
is( $after_lock->query_safe(
		"SELECT count(*) FROM pg_locks WHERE locktype = 'advisory'"),
	'0',
	'session advisory lock: the next client holds no advisory lock');

# A transaction-scoped advisory lock goes away with its transaction, so it is
# gone before the handover and must not cost the client its pooled backend.
my $before_xact = $np->log_count($adv_re);
$after_lock->query_safe('BEGIN; SELECT pg_advisory_xact_lock(4243); COMMIT');
$np->log_barrier($after_lock);
is($np->log_count($adv_re),
	$before_xact, 'xact advisory lock did not escalate');
$after_lock->quit;
settle();

my $after_xact = $np->psql_session();
is(backend_pid($after_xact),
	$pooled_pid, 'xact advisory lock left the backend in the pool');
$after_xact->quit;
settle();

# VACUUM takes session-level locks on the table and on its TOAST table, but
# releases them before the command ends, so it must not escalate either.
my $before_vacuum = $np->log_count($adv_re);

my $vacuum = $np->psql_session();
is(backend_pid($vacuum), $pooled_pid,
	'VACUUM: the client started on the pooled backend');
$vacuum->query_safe('CREATE TABLE vac_probe(i int, t text)');
$vacuum->query_safe('VACUUM vac_probe');
$np->log_barrier($vacuum);
is($np->log_count($adv_re), $before_vacuum, 'VACUUM did not escalate');
$vacuum->quit;
settle();

my $after_vacuum = $np->psql_session();
is(backend_pid($after_vacuum),
	$pooled_pid, 'VACUUM left the backend in the pool');
$after_vacuum->quit;
settle();

#
# 6. DECLARE ... WITH HOLD.  The cursor outlives the transaction that made it.
#
my $hold_re = qr/polar native pooler set dedicated from PerformCursorOpen/;
my $before_hold = $np->log_count($hold_re);

my $hold = $np->psql_session();
my $hold_pid = backend_pid($hold);
is($hold_pid, $pooled_pid,
	'WITH HOLD cursor: the client started on the pooled backend');

$hold->query_safe('BEGIN; DECLARE c CURSOR WITH HOLD FOR SELECT 1; COMMIT');
is( $np->wait_log_count($hold_re, $before_hold + 1),
	$before_hold + 1,
	'WITH HOLD cursor: escalation logged exactly once');
$hold->quit;
settle();

my $after_hold = $np->psql_session();
$pooled_pid = backend_pid($after_hold);
isnt($pooled_pid, $hold_pid,
	'WITH HOLD cursor: the next client landed on a different backend');
is($after_hold->query_safe('SELECT count(*) FROM pg_cursors'),
	'0', 'WITH HOLD cursor: the next client has no cursors');
$after_hold->quit;
settle();

# A cursor without WITH HOLD dies with its transaction and must not escalate.
my $before_nohold = $np->log_count($hold_re);

my $nohold = $np->psql_session();
is(backend_pid($nohold), $pooled_pid,
	'plain cursor: the client started on the pooled backend');
$nohold->query_safe('BEGIN; DECLARE c_nohold CURSOR FOR SELECT 1; COMMIT');
$np->log_barrier($nohold);
is($np->log_count($hold_re), $before_nohold, 'plain cursor did not escalate');
$nohold->quit;
settle();

my $after_nohold = $np->psql_session();
is(backend_pid($after_nohold),
	$pooled_pid, 'plain cursor left the backend in the pool');
$after_nohold->quit;
settle();

#
# The four above are the ones this test was written for.  The rest already
# worked; they are pinned so that they cannot be lost the same way.
#

#
# 7. Loading a library that has a _PG_init().  Whatever that function sets up
#    is per-process C state the extension believes belongs to one client.  The
#    first plpgsql function in a backend loads plpgsql.so, which has one.
#
#    DO does not run plpgsql code directly, it
#    calls the language's inline handler, plpgsql_inline_handler, and that is
#    an ordinary C function declared LANGUAGE c AS 'MODULE_PATHNAME' in
#    plpgsql--1.0.sql, so its probin is $libdir/plpgsql.  Resolving its address
#    goes fmgr_info_C_lang() -> load_external_function() ->
#    internal_load_library(), which dlopen()s the file, finds _PG_init() with
#    dlsym(), and escalates before calling it (dfmgr.c:364-371).
#
$pooled_pid = dedicates(
	'library with _PG_init()',
	'DO $$ BEGIN NULL; END $$',
	qr/polar native pooler set dedicated from internal_load_library/);

#
# 8. A custom (placeholder) variable.  It is appended to the process-wide
#    guc_variables array, where the next client would find it.
#
$pooled_pid = dedicates(
	'custom variable',
	'SET np_probe.answer = 42',
	qr/polar native pooler set dedicated from custom variable 'np_probe\.answer'/,
	must_fail(
		'SHOW np_probe.answer',
		qr/unrecognized configuration parameter "np_probe\.answer"/));

#
# 9. A GUC_SESSION_DEDICATED variable.  Four carry that flag; temp_tablespaces
#    is the one that is USERSET and harmless to set.
#
$pooled_pid = dedicates(
	'session private guc',
	"SET temp_tablespaces = ''",
	qr/polar native pooler set dedicated from session private guc 'temp_tablespaces'/
);

#
# 10. Turning polar_enable_native_pooler off inside a session.  The client has
#     just asked not to be pooled.
#
$pooled_pid = dedicates(
	'polar_enable_native_pooler = off',
	'SET polar_enable_native_pooler = off',
	qr/polar native pooler set dedicated from disable 'polar_enable_native_pooler'/
);

#
# The last three are driven by SIGHUP settings that change what the whole
# instance does, so they run at the end, each one after the checks that would
# be disturbed by it.
#

#
# 11. A GUC named in polar_np_dedicated_guc_names.  Such a GUC is deliberately
#     not carried across a handover, so setting it costs the pool the backend.
#
$np->reload_setting('polar_np_dedicated_guc_names', 'statement_timeout');
settle();

$pooled_pid = dedicates(
	'guc in polar_np_dedicated_guc_names',
	"SET statement_timeout = '5s'",
	qr/polar native pooler set dedicated from dedicated guc 'statement_timeout'/
);

#
# 12. A function from a library named in polar_np_dedicated_extension_names.
#     This is the one case that needs a real extension, and it needs one that
#     does not dedicate on load: load_external_function() runs before the list
#     is consulted, so a library that escalated on load would mask the rule
#     being checked here.  Preloading polar_monitor is what rules that out.
#
#     The list is PGC_SIGHUP, so it is checked on first resolution and again
#     before each command.  Cold, warm and type-cache-only cases follow.
#
my $ext_re =
  qr/polar native pooler set dedicated from dedicated extention '\$libdir\/polar_monitor'/;

# 12a. Warm the cache while the list is still empty.  Nothing above calls a
#      polar_monitor function, so this is the resolution.
my $before_warm = $np->log_count($ext_re);
my $ext_w = $np->psql_session();
is(backend_pid($ext_w), $pooled_pid,
	'dedicated extension: the warm-up client started on the pooled backend');

$ext_w->query_safe('SELECT polar_node_type()');
$np->log_barrier($ext_w);
is($np->log_count($ext_re),
	$before_warm,
	'dedicated extension: nothing escalates while the list is empty');
my $ext_w_pid = backend_pid($ext_w);
$ext_w->quit;
settle();

# 12b. Warm backend, held across the reload so reload_setting()'s connections
#      go elsewhere.  The next command must escalate without calling the
#      library.
my ($ext_a, @ext_a_others) = $np->hold_backend($ext_w_pid);
is(backend_pid($ext_a), $ext_w_pid,
	'dedicated extension: the warm backend is held across the reload');

my $before_hit = $np->log_count($ext_re);
$np->reload_setting('polar_np_dedicated_extension_names',
	q{"$libdir/polar_monitor"});

$ext_a->query_safe('SELECT 1');
is( $np->wait_log_count($ext_re, $before_hit + 1),
	$before_hit + 1,
	'dedicated extension: escalation logged before the next command');
$ext_a->query_safe('ROLLBACK');
$_->quit foreach ($ext_a, @ext_a_others);
settle();

# One transaction, so the pid read is the backend that resolves.
my $ext_b = $np->psql_session();
$ext_b->query_safe('BEGIN');
my $ext_b_pid = backend_pid($ext_b);
isnt($ext_b_pid, $ext_w_pid,
	'dedicated extension: the warm backend left the pool');

# 12c. Cold backend: first resolution.
my $before_miss = $np->log_count($ext_re);
$ext_b->query_safe('SELECT polar_node_type()');
is( $np->wait_log_count($ext_re, $before_miss + 1),
	$before_miss + 1,
	'dedicated extension: escalation logged on first resolution');
$ext_b->query_safe('COMMIT');
$ext_b->quit;
settle();

my $ext_c = $np->psql_session();
isnt(backend_pid($ext_c), $ext_b_pid,
	'dedicated extension: that backend left the pool too');
$ext_c->quit;
settle();

# 12d. Empty list: neither a first resolution nor a warm backend escalates,
#      so the checks above are not passing vacuously.  The flag is never
#      cleared, hence clients that arrive after the reload.
$np->reload_setting('polar_np_dedicated_extension_names', '');
settle();

my $before_off = $np->log_count($ext_re);
my $ext_d = $np->psql_session();
my $ext_d_pid = backend_pid($ext_d);
$ext_d->query_safe('SELECT polar_node_type()');
$ext_d->quit;
settle();

my $ext_e = $np->psql_session();
is(backend_pid($ext_e), $ext_d_pid,
	'dedicated extension: an empty list leaves the backend in the pool');
$ext_e->query_safe('SELECT polar_node_type()');
$np->log_barrier($ext_e);
is($np->log_count($ext_re),
	$before_off, 'dedicated extension: and escalates on neither');
$ext_e->quit;
settle();

# 12e. Library reached only through the type cache: array_eq() calls
#      hstore's equality via its cached FmgrInfo.  hstore has no _PG_init(),
#      so loading it does not dedicate.
my $hs_re =
  qr/polar native pooler set dedicated from dedicated extention '\$libdir\/hstore'/;

my $hs_w = $np->psql_session();
my $hs_w_pid = backend_pid($hs_w);
$hs_w->query_safe(
	q{CREATE EXTENSION hstore;
	  CREATE TABLE hs_probe(a hstore[], b hstore[]);
	  INSERT INTO hs_probe
	    VALUES (ARRAY['x=>1'::hstore], ARRAY['x=>2'::hstore])});
$hs_w->query_safe('SELECT a = b FROM hs_probe');
$hs_w->quit;
settle();

my ($hs_a, @hs_a_others) = $np->hold_backend($hs_w_pid);
is(backend_pid($hs_a), $hs_w_pid,
	'dedicated extension, type cache: the warm backend is held');

my $before_hs = $np->log_count($hs_re);
$np->reload_setting('polar_np_dedicated_extension_names',
	q{"$libdir/hstore"});

$hs_a->query_safe('SELECT a = b FROM hs_probe');
is( $np->wait_log_count($hs_re, $before_hs + 1),
	$before_hs + 1,
	'dedicated extension, type cache: escalation logged');
$hs_a->query_safe('ROLLBACK');
$_->quit foreach ($hs_a, @hs_a_others);

my $hs_b = $np->psql_session();
isnt(backend_pid($hs_b), $hs_w_pid,
	'dedicated extension, type cache: the warm backend left the pool');
$hs_b->quit;

$np->reload_setting('polar_np_dedicated_extension_names', '');

#
# 13. polar_np_session_schedule_policy = dedicated, which dedicates every
#     session as it is switched in.  This is the configuration the
#     check_np_dedicated regression run uses.
#
my $policy_re =
  qr/polar native pooler set dedicated from polar_np_session_schedule_policy/;
$np->reload_setting('polar_np_session_schedule_policy', 'dedicated');

# reload_setting()'s own connections were dedicated too, and their lines can
# still be on the way.  A marker logged after they answered lands behind them,
# and so does the barrier session's own escalation.
my $pol_barrier = $np->psql_session();
$np->log_barrier($pol_barrier);
$pol_barrier->quit;

my $before_policy = $np->log_count($policy_re);
my $pol_a = $np->psql_session();
my $pol_a_pid = backend_pid($pol_a);
is( $np->wait_log_count($policy_re, $before_policy + 1),
	$before_policy + 1,
	'schedule policy dedicated: escalation logged');
$pol_a->quit;

my $pol_b = $np->psql_session();
isnt(backend_pid($pol_b), $pol_a_pid,
	'schedule policy dedicated: the next client landed on a different backend'
);
$pol_b->quit;

#
# 14. A db/user pair in polar_np_dedicated_dbuser_names.  This one is decided
#     by the dispatcher rather than by the backend, so it makes the session
#     private instead of setting the backend flag, and no later case could see
#     any of the others fire.
#
my $dbuser_re =
  qr{polar native pooler set dedicated from dedicated dbuser 'postgres/\*'};
$np->reload_setting('polar_np_dedicated_dbuser_names', q{"postgres/*"});

# Counted after the reload and a barrier: reload_setting() connects to read the
# new value back, that connection already matches, and its line can still be
# on the way.
my $dbu_barrier = $np->psql_session();
$np->log_barrier($dbu_barrier);
$dbu_barrier->quit;

my $before_dbuser = $np->log_count($dbuser_re);

my $dbu_a = $np->psql_session();
my $dbu_a_pid = backend_pid($dbu_a);
is( $np->wait_log_count($dbuser_re, $before_dbuser + 1),
	$before_dbuser + 1,
	'dedicated dbuser: the dispatcher logged the match');
$dbu_a->quit;

my $dbu_b = $np->psql_session();
isnt(backend_pid($dbu_b), $dbu_a_pid,
	'dedicated dbuser: the next client landed on a different backend');
$dbu_b->quit;

#
# 15. Nothing crashed along the way.
#
is($node->safe_psql('postgres', 'SELECT 1'), '1', 'node is still up');
$np->assert_clean_log();

$watcher->quit;
$node->stop;

done_testing();
