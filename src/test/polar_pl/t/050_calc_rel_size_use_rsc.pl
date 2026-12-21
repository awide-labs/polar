#!/usr/bin/perl

# 050_calc_rel_size_use_rsc.pl
#
# Copyright (c) 2025, Alibaba Group Holding Limited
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
#	  src/test/polar_pl/t/050_calc_rel_size_use_rsc.pl

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use Test::More;

# init primary
my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->polar_init_primary;
$node_primary->append_conf('postgresql.conf',
	'polar_enable_rel_size_cache = on');
# RSC counters are global, keep background lookups out of them
$node_primary->append_conf('postgresql.conf', 'autovacuum = off');
$node_primary->append_conf('postgresql.conf',
	'polar_rsc_shared_relations = 16384');

# init replica
my $node_replica = PostgreSQL::Test::Cluster->new('replica');
$node_replica->polar_init_replica($node_primary);
$node_replica->append_conf('postgresql.conf',
	"polar_enable_rel_size_cache = on");
$node_replica->append_conf('postgresql.conf',
	"polar_enable_replica_rel_size_cache = on");
$node_replica->append_conf('postgresql.conf',
	'polar_rsc_shared_relations = 16384');

# init standby
my $node_standby = PostgreSQL::Test::Cluster->new('standby');
$node_standby->polar_init_standby($node_primary);
$node_standby->append_conf('postgresql.conf',
	"polar_enable_rel_size_cache = on");
$node_standby->append_conf('postgresql.conf',
	"polar_enable_standby_rel_size_cache = on");
$node_standby->append_conf('postgresql.conf',
	'polar_rsc_shared_relations = 16384');

$node_primary->start;
$node_primary->polar_create_slot($node_replica->name);
$node_primary->polar_create_slot($node_standby->name);
$node_replica->start;
$node_standby->start;

#
# prepare objects of different relkinds
#

# view
$node_primary->safe_psql(
	'postgres', qq(
	CREATE VIEW test_view AS SELECT oid FROM pg_class
));
# partitioned table / partitioned index
# table / index / toast table
$node_primary->safe_psql(
	'postgres', qq(
	CREATE TABLE test_p (id int primary key, txt text) PARTITION BY RANGE (id);
	CREATE TABLE test_p0 PARTITION OF test_p FOR VALUES FROM (0) TO (2000);
	CREATE TABLE test_p1 PARTITION OF test_p FOR VALUES FROM (2000) TO (12000);
	CREATE TABLE test_p2 PARTITION OF test_p FOR VALUES FROM (12000) TO (20000);
	INSERT INTO test_p (id, txt) SELECT oid, relname FROM pg_class;
));
# sequence
$node_primary->safe_psql(
	'postgres', qq(
	CREATE SEQUENCE test_sequence;
));
# matview
$node_primary->safe_psql(
	'postgres', qq(
	CREATE MATERIALIZED VIEW test_matview AS SELECT oid FROM pg_class;
));

$node_primary->safe_psql('postgres', 'CREATE EXTENSION polar_monitor;');

$node_primary->wait_for_catchup($node_replica);
$node_primary->wait_for_catchup($node_standby);

#
# Each call to the size functions looks up RSC once per fork it serves from
# the cache, on every node at least the main fork of each relation with
# storage. Planning and catalog access add a few lookups per query, not per
# round, so $round only has to be well above them.
#
my $round = 1000;
my $nrels = $node_primary->safe_psql(
	'postgres', qq(
	SELECT count(*) FROM pg_class
	WHERE relname LIKE 'test%' AND relkind IN ('r', 'i', 'S', 't', 'm')
));

sub rsc_lookups
{
	my ($node) = @_;

	return $node->safe_psql(
		'postgres', qq(
		SELECT nblocks_pointer_hit + nblocks_mapping_hit + nblocks_mapping_miss
		FROM polar_rsc_stat_counters()
	));
}

# Return SUM($func) over $round repetitions and the RSC lookups it made. The
# relations are unnested from an array, so no heap rescan per round can look
# up RSC whatever the join order.
sub sum_and_lookups
{
	my ($node, $optimize, $func) = @_;
	my $before = rsc_lookups($node);
	my $size = $node->safe_psql(
		'postgres', qq(
		SET polar_rsc_optimize_rel_size_udf TO $optimize;
		SELECT SUM($func)
		FROM unnest(ARRAY(SELECT oid FROM pg_class WHERE relname LIKE 'test%')) AS t(oid),
			generate_series(1, $round)
	));

	return ($size, rsc_lookups($node) - $before);
}

foreach my $node ($node_primary, $node_replica, $node_standby)
{
	my $name = $node->name;
	my ($size_slow, $lookups_slow) =
	  sum_and_lookups($node, 'off', 'pg_total_relation_size(oid)');
	my ($size_fast, $lookups_fast) =
	  sum_and_lookups($node, 'on', 'pg_total_relation_size(oid)');

	ok( $size_fast == $size_slow,
		"pg_total_relation_size ($name) w/wo RSC is the same: $size_fast/$size_slow."
	);
	ok( $lookups_slow < $round,
		"pg_total_relation_size ($name) without RSC does not use it: $lookups_slow lookups."
	);
	ok( $lookups_fast >= $round * $nrels,
		"pg_total_relation_size ($name) with RSC uses it: $lookups_fast lookups, expected at least $round * $nrels."
	);
}

$node_primary->stop('fast');
$node_replica->stop('fast');
$node_standby->stop('fast');

done_testing();
