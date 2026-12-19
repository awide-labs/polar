# Native Pooler: the sequence cache of a pooled session outgrows session
# memory.  The backend is dedicated, and the cache goes on in its private
# memory.  The cache is a hash table, and dynahash allocates with
# MCXT_ALLOC_NO_OOM, so this checks that the flag does not skip the fallback.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarNativePooler;

my $node = PostgreSQL::Test::Cluster->new('np_sequence_cache_memory');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	np_conf(
		backend_max_count => 2,
		extra => "polar_np_shared_memory_size = '80kB'"));
$node->start;

my $np = PolarNativePooler->new($node);

# The cache entries of this many sequences take more than the whole pool.
my $n = 2000;

my $session = $np->psql_session;
my $out = $session->query(
	qq{SELECT format('CREATE SEQUENCE s%s', i) FROM generate_series(1, $n) i \\gexec
SELECT 'count', count(nextval(format('s%s', i)::regclass))
  FROM generate_series(1, $n) i;
SELECT 'currval', currval('s1'), currval('s$n');
DISCARD SEQUENCES;
SELECT 'discarded', nextval('s1');});

my %row = map { /^(\w+)\|(.*)$/ ? ($1, $2) : () } split /\n/, $out;

is($session->{stderr}, '', 'no error');
is($row{count}, $n, 'every sequence gives a value');
is($row{currval}, '1|1', 'cache keeps the first and the last sequence');
is($row{discarded}, '2', 'cache rebuilt after DISCARD SEQUENCES');

$np->log_barrier($session);
is($np->log_count(qr/set dedicated from shared memory oom\(\d+-dynahash-/),
	1, 'backend dedicated by the sequence cache');

$session->quit;
$np->assert_clean_log;

$node->stop;

done_testing();
