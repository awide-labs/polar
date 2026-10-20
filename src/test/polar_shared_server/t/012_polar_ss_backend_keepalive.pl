# Shared Server: polar_ss_backend_keepalive_timeout retires a backend that has
# outlived it, and its client goes on on a new one.
#
#   1. under 'fifo', the backend is replaced once it is too old;
#   2. under 'disposable', where the dispatcher used to crash on the backend
#      it had just retired, the client gets both of its answers.
#
# One backend serves the pool, so a new pid means the old one is gone.  2 is
# last: without the fix the crash stops the node.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use PolarSharedServer;

my $node = PostgreSQL::Test::Cluster->new('ss_backend_keepalive');
$node->polar_init_primary;
$node->append_conf(
	'postgresql.conf',
	ss_conf(
		backend_max_count => 1,
		extra => q{polar_ss_backend_keepalive_timeout = '1s'}));
$node->start;

my $ss = PolarSharedServer->new($node);

# 1. The age is checked as the backend goes idle, so the statement that takes
#    it past the timeout is its last.
my $session = $ss->psql_session;
my $pid = backend_pid($session);

$session->query_safe('SELECT pg_sleep(2)');
isnt(backend_pid($session), $pid, 'fifo: old backend replaced');
$session->quit;

# 2. The first statement leaves the backend both too old and done with its
#    session, so both retirement rules apply to it.
$node->append_conf('postgresql.conf',
	q{polar_ss_session_schedule_policy = 'disposable'});
$node->restart;

my ($out, $err);
$node->psql(
	'postgres',
	"SELECT 'slept' FROM pg_sleep(2);\nSELECT 'after';",
	stdout => \$out,
	stderr => \$err,
	on_error_stop => 0);

is($err, '', 'disposable: no error');
is($out, "slept\nafter", 'disposable: both statements answered');

$ss->assert_clean_log;

$node->stop;

done_testing();
