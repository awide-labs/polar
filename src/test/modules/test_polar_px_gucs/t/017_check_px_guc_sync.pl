# Check that every built-in GUC that PX may synchronize is listed in
# px_sync_guc_name.h or px_unsync_guc_name.h.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

plan skip_all => 'PX support is not compiled in'
  unless check_pg_config('#define USE_PX 1');

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->start;

my $includedir_server = $node->config_data('--includedir-server');

sub read_px_guc_list
{
	my ($filename) = @_;
	my $contents = slurp_file("$includedir_server/utils/$filename");

	# GUC names are case-insensitive, and some entries in the lists use
	# mixed case.
	return map { lc } $contents =~ /"([^"]+)"/g;
}

my @sync_gucs = read_px_guc_list('px_sync_guc_name.h');
my @unsync_gucs = read_px_guc_list('px_unsync_guc_name.h');

my %sync = map { $_ => 1 } @sync_gucs;
my %unsync = map { $_ => 1 } @unsync_gucs;

# pg_settings omits parameters marked GUC_NO_SHOW_ALL, so list the built-in
# GUCs through a C helper that walks get_guc_variables().
$node->safe_psql(
	'postgres', qq(
CREATE FUNCTION test_polar_px_gucs_get_gucs()
RETURNS SETOF text
AS '\$libdir/test_polar_px_gucs', 'test_polar_px_gucs_get_gucs'
LANGUAGE C VOLATILE;
));

my $settings = $node->safe_psql(
	'postgres',
	"SELECT lower(g.name)
	   FROM test_polar_px_gucs_get_gucs() AS g(name)
	  ORDER BY 1");

ok(length($settings) > 0, 'the C helper returned built-in GUCs');

like(
	$settings,
	qr/^polar_px_interconnect_full_crc$/m,
	'hidden GUCs are included, unlike in pg_settings');

my @unclassified;
for my $name (split /\n/, $settings)
{
	push @unclassified, $name
	  if !$sync{$name} && !$unsync{$name};
}

my @ambiguous = grep { $sync{$_} && $unsync{$_} } keys %sync;

is_deeply(\@unclassified, [],
	'all built-in GUCs are listed in a PX synchronization list');
is_deeply([ sort @ambiguous ],
	[], 'no GUC is listed as both synchronized and unsynchronized');

ok($unsync{'polar_read_through_max_holes'},
	'polar_read_through_max_holes is not synchronized');

done_testing();
