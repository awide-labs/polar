# 001_logindex_monitor.pl
#
# Copyright (c) 2024, Alibaba Group Holding Limited
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# IDENTIFICATION
#	  src/test/modules/test_logindex/t/001_logindex_monitor.pl
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use PolarDB::DCRegression;
my $regress_db = 'postgres';

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;

my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);

my $node_standby = PostgreSQL::Test::Cluster->new('standby');
$node_standby->polar_init_standby($node_primary);

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_primary->polar_create_slot($node_standby->name);

$node_replica->start;
$node_standby->start;

$node_standby->polar_drop_all_slots;

my $result =
  $node_primary->safe_psql('postgres', "create extension polar_monitor;");

$node_primary->safe_psql('postgres',
	"create table test_logindex(i int); insert into test_logindex select generate_series(1,200000);"
);

$node_replica->restart;

$node_primary->wait_for_catchup($node_replica);
$node_primary->wait_for_catchup($node_standby);

$node_standby->safe_psql('postgres', "select * from test_logindex ;");
$node_primary->safe_psql('postgres', "update test_logindex set i = 1");

$node_primary->wait_for_catchup($node_replica);
$node_primary->wait_for_catchup($node_standby);

$node_replica->safe_psql('postgres', "select * from test_logindex ;");
$node_standby->safe_psql('postgres', "select * from test_logindex ;");

$node_primary->safe_psql('postgres',
	"insert into test_logindex select generate_series(1,1000000);");

$node_primary->wait_for_catchup($node_replica);
$node_primary->wait_for_catchup($node_standby);

# Verify polar_xlog_queue_stat_detail() returns sensible values for a queue
# that has been used. We deliberately do NOT check `total_written > total_read`:
# in TP17 those are the ring buffer's pwrite/pread positions (not cumulative
# byte counters as in TP15), so the comparison only holds while packets are
# in flight and is racy. After wait_for_catchup the replica's queue is fully
# drained (pwrite == pread) and stays so unless the primary keeps writing WAL,
# making the check unreliable on a quiescent system. `total_written > 0` is
# monotonic until polar_ringbuf_reset (only called on promote, after which the
# test always issues another insert), so it remains a meaningful check that
# the queue was used at all.
sub wait_for_mon_stat
{
	my ($node) = @_;
	my $sql =
	  "select free_up_cnt >= 0, total_written > 0, recv_phys_io_cnt >= 0, evict_ref_cnt >= 0 from polar_xlog_queue_stat_detail();";

	for (1 .. 30)
	{
		my $res = $node->safe_psql('postgres', $sql);
		return $res if $res eq 't|t|t|t';
		sleep 1;
	}

	return $node->safe_psql('postgres', $sql);
}

$result = wait_for_mon_stat($node_primary);
is($result, qq(t|t|t|t), 'check 1');

$result = wait_for_mon_stat($node_replica);
is($result, qq(t|t|t|t), 'check 1');

$result = wait_for_mon_stat($node_standby);
is($result, qq(t|t|t|t), 'check 1');

$node_primary->teardown_node();

{
	local $ENV{PGCTLTIMEOUT} = 300;
	$node_replica->promote;
}
$node_replica->poll_query_until('postgres', "SELECT NOT pg_is_in_recovery()")
  or die "replica did not leave recovery after promote";

$node_replica->safe_psql('postgres',
	"insert into test_logindex select generate_series(1,1000000);");

$result = wait_for_mon_stat($node_replica);
is($result, qq(t|t|t|t), 'check 1');

$node_replica->polar_drop_all_slots;
$node_replica->stop;

# promote standby
{
	local $ENV{PGCTLTIMEOUT} = 300;
	$node_standby->promote;
}
$node_standby->poll_query_until('postgres', "SELECT NOT pg_is_in_recovery()")
  or die "standby did not leave recovery after promote";

$node_standby->safe_psql('postgres',
	"insert into test_logindex select generate_series(1,1000000);");

$result = wait_for_mon_stat($node_standby);
is($result, qq(t|t|t|t), 'check 1');

$node_standby->stop;
done_testing();
