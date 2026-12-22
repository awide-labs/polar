#!/usr/bin/perl
# 057_multixact_expand.pl
#	  Check which members survive when a multixact with many of them is
#	  expanded.
#
#	  MultiXactIdExpand() looks for all the members in the ProcArray at once
#	  if there are more than a few.  Put transactions of every kind that is
#	  looked up differently into one multixact: top-level transactions,
#	  subtransactions with and without an overflowed subxid cache, prepared
#	  transactions, and those that have committed or aborted.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $LOCK = 'SELECT id FROM parent WHERE id = 1 FOR KEY SHARE';

# Every subtransaction needs an xid of its own, and we need to know it.
my $SUBXID = 'INSERT INTO scratch VALUES (1) RETURNING xmin';

# Returns "xid:mode" of the members of the row's multixact, after adding the
# calling transaction to it.  That transaction itself is reported as "me".
sub expand_and_get_members
{
	my ($node) = @_;

	my $out = $node->safe_psql(
		'postgres', qq[
		BEGIN;
		SELECT pg_current_xact_id()::xid AS me \\gset
		\\o /dev/null
		$LOCK;
		\\o
		SELECT CASE WHEN m.xid = :'me'::xid THEN 'me' ELSE m.xid::text END
			   || ':' || m.mode
		FROM parent p, pg_get_multixact_members(p.xmax) m
		WHERE p.id = 1;
		ROLLBACK;]);

	return [ sort split(/\n/, $out) ];
}

sub run_test
{
	my ($csn) = @_;
	my $node = PostgreSQL::Test::Cluster->new("csn_$csn");
	my (%session, %xid);

	$node->init;
	$node->append_conf(
		'postgresql.conf', qq[
		polar_csn_enable = $csn
		max_prepared_transactions = 10
		autovacuum = off]);
	$node->start;

	$node->safe_psql(
		'postgres', q[
		CREATE TABLE parent (id int PRIMARY KEY, val int);
		CREATE TABLE scratch (i int);
		INSERT INTO parent VALUES (1, 0);]);

	my $begin = sub {
		my ($name) = @_;
		$session{$name} = $node->background_psql('postgres');
		$session{$name}->query_safe('BEGIN');
		$xid{$name} =
		  $session{$name}->query_safe('SELECT pg_current_xact_id()::xid');
	};

	# Lock the row in a new subtransaction, and use its xid from now on
	my $lock_in_subxact = sub {
		my ($name) = @_;
		$session{$name}->query_safe('SAVEPOINT s');
		$xid{$name} = $session{$name}->query_safe($SUBXID);
		$session{$name}->query_safe($LOCK);
	};

	my $expected = sub {
		return [ sort('me:keysh', map { "$xid{$_}:keysh" } @_) ];
	};

	# All four lockers have xids newer than latestCompletedXid.  The
	# expanding transaction's rollback then advances it past all four.
	my @live = qw(live1 live2 live3 live4);
	foreach my $name (@live)
	{
		$begin->($name);
		$session{$name}->query_safe($LOCK);
	}
	is_deeply(expand_and_get_members($node),
		$expected->(@live), "csn $csn: all four new lockers survive");

	# Subsequent expansions must keep both older and newer lockers.
	foreach my $name (qw(committed1 committed2 aborted1 aborted2))
	{
		$begin->($name);
		$session{$name}->query_safe($LOCK);
	}

	# A subtransaction that is still open, one that is released, and one that
	# is rolled back below while its parent goes on
	foreach my $name (qw(subxact released rolledback))
	{
		$begin->($name);
		$lock_in_subxact->($name);
	}
	$session{released}->query_safe('RELEASE SAVEPOINT s');

	# Prepared transactions
	foreach my $name (qw(prepared prepared_committed))
	{
		$begin->($name);
		$session{$name}->query_safe($LOCK);
		$session{$name}->query_safe("PREPARE TRANSACTION '$name'");
	}

	push @live, qw(subxact released prepared);

	is_deeply(
		expand_and_get_members($node),
		$expected->(
			@live, qw(committed1 committed2 aborted1 aborted2 rolledback
			  prepared_committed)),
		"csn $csn: all members are kept while they are running");

	$session{$_}->query_safe('COMMIT')   foreach qw(committed1 committed2);
	$session{$_}->query_safe('ROLLBACK') foreach qw(aborted1 aborted2);
	$session{rolledback}->query_safe('ROLLBACK TO SAVEPOINT s');
	$node->safe_psql('postgres', "COMMIT PREPARED 'prepared_committed'");

	is_deeply(expand_and_get_members($node),
		$expected->(@live), "csn $csn: finished members are removed");

	# Now with subtransactions that don't fit into the subxid cache, which
	# holds 64 of them
	foreach my $name (qw(overflowed overflowed_rolledback))
	{
		$begin->($name);
		$session{$name}->query_safe(
			q[DO $$
			BEGIN
				FOR i IN 1..70 LOOP
					BEGIN
						INSERT INTO scratch VALUES (i);
					EXCEPTION WHEN division_by_zero THEN
						NULL;
					END;
				END LOOP;
			END $$]);
		$lock_in_subxact->($name);
	}

	is_deeply(
		expand_and_get_members($node),
		$expected->(@live, qw(overflowed overflowed_rolledback)),
		"csn $csn: subtransactions missing from the subxid cache are kept");

	$session{overflowed_rolledback}->query_safe('ROLLBACK TO SAVEPOINT s');
	$session{live1}->query_safe('COMMIT');
	shift @live;

	is_deeply(
		expand_and_get_members($node),
		$expected->(@live, 'overflowed'),
		"csn $csn: finished members are removed with an overflowed cache");

	# An aborted update must go, a lock taken by the same transaction stays
	$begin->('updater');
	$session{updater}->query_safe($LOCK);
	$session{updater}->query_safe('SAVEPOINT s');
	$session{updater}->query_safe('UPDATE parent SET val = 1 WHERE id = 1');
	$session{updater}->query_safe('ROLLBACK TO SAVEPOINT s');

	is_deeply(
		expand_and_get_members($node),
		$expected->(@live, 'overflowed', 'updater'),
		"csn $csn: aborted update is removed");

	# The locks must have worked for all that time
	my ($ret, $stdout, $stderr) = $node->psql('postgres',
		"SET lock_timeout = '100ms'; DELETE FROM parent WHERE id = 1");
	like(
		$stderr,
		qr/canceling statement due to lock timeout/,
		"csn $csn: row is still locked");

	$_->quit foreach values %session;
	$node->safe_psql('postgres', "ROLLBACK PREPARED 'prepared'");
	$node->safe_psql('postgres', 'DELETE FROM parent WHERE id = 1');
	is($node->safe_psql('postgres', 'SELECT count(*) FROM parent'),
		'0', "csn $csn: row is not locked when everybody is gone");

	$node->stop;
}

run_test('on');
run_test('off');

done_testing();
