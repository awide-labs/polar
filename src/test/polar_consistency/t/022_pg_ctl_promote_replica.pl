# 022_pg_ctl_promote_replica.pl
#	  Test that pg_ctl promote of a replica returns only after recovery ends
#
# IDENTIFICATION
#	  src/test/polar_consistency/t/022_pg_ctl_promote_replica.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use Test::More;

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->start;

is($node_replica->safe_psql('postgres', 'SELECT pg_is_in_recovery()'),
	't', 'replica is in recovery before promotion');

$node_primary->safe_psql('postgres',
	'CREATE TABLE pg_ctl_promote_restart_check(id int)');
$node_primary->safe_psql('postgres',
	'INSERT INTO pg_ctl_promote_restart_check(id) VALUES (1)');
$node_primary->wait_for_catchup($node_replica);

$node_primary->stop;
$node_replica->promote;

is($node_replica->safe_psql('postgres', 'SELECT pg_is_in_recovery()'),
	'f', 'replica is not in recovery immediately after pg_ctl promote');
is( $node_replica->safe_psql(
		'postgres', 'SELECT id FROM pg_ctl_promote_restart_check'),
	'1',
	'promoted replica sees the row written before promotion');

# Check that a replica stopped after promotion can be started as a replica
# again. First restore the original roles: attach the stopped primary to the
# promoted node, then promote it back.
$node_replica->polar_create_slot($node_primary->name);
$node_primary->polar_replica_set_recovery($node_replica);
$node_primary->start;
$node_replica->wait_for_catchup($node_primary);

# The promoted node is stopped with the local pg_control written at the end of
# promote. Make the old primary primary again and point the promoted data
# directory back to it.
$node_replica->stop;
$node_primary->promote;

$node_primary->polar_drop_all_slots;
$node_primary->polar_create_slot($node_replica->name);
$node_replica->polar_replica_set_recovery($node_primary);
$node_replica->start;
$node_primary->wait_for_catchup($node_replica);

# Now that the node is a replica again, check that it is usable: it is in
# recovery and still sees the row written before the role swap.
is($node_replica->safe_psql('postgres', 'SELECT pg_is_in_recovery()'),
	't', 'data directory is in recovery after starting as a replica again');
is( $node_replica->safe_psql(
		'postgres', 'SELECT id FROM pg_ctl_promote_restart_check'),
	'1',
	'replica reads the row after restart');

$node_replica->stop;
$node_primary->polar_drop_all_slots;
$node_primary->stop;
done_testing();
