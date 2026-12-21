# PolarNativePooler.pm
#	  Helpers shared by the Native Pooler TAP tests.
package PolarNativePooler;

use strict;
use warnings;

use Exporter 'import';
use IO::Select;
use IO::Socket::UNIX;
use PostgreSQL::Test::Utils;
use Socket qw(SOCK_STREAM);
use Test::More;
use Time::HiRes qw(usleep);

our @EXPORT = qw(
  $backend_pid_sql
  backend_pid
  query_fails
  run_per_path_generation
  np_conf
);

our @EXPORT_OK = qw(
  wire_backend_pid
  wire_bind
  wire_cancel
  wire_close
  wire_connect
  wire_describe
  wire_exchange
  wire_execute
  wire_login
  wire_msg
  wire_open
  wire_parse
  wire_query
  wire_read_message
  wire_reply
  wire_sync
);
our %EXPORT_TAGS = (wire => \@EXPORT_OK);

sub new
{
	my ($class, $node) = @_;

	return bless { node => $node }, $class;
}

# The settings every file in this suite runs with.
#
# pool_min_size 1 keeps one backend alive to be reused, which is what makes
# the co-location assertions meaningful, and the two timeouts at 0 stop it
# from being retired out from under them.
#
# backend_max_count is the one value that is not the same everywhere, so it
# has to be passed.  1 pins every client to a single backend.  Anything a test
# does that dedicates a backend needs more than 1: the dedicated backend
# leaves the pool, and the next client needs a new one to arrive.
#
# session_wait_timeout is the test timeout rather than its 5 s default: the
# dispatcher hangs up a client that waits longer for a backend, and a backend
# can take that long to start on a loaded host, or to get past a lock a test
# holds on purpose.
#
# restart_after_crash is off so that a backend that dies takes the instance
# with it.  Otherwise the rest of a file would go on passing against a server
# that had quietly restarted underneath it.
#
# "extra" is appended as one further line, for the few tests that need one.
sub np_conf
{
	my (%opt) = @_;

	my $wait_timeout = $PostgreSQL::Test::Utils::timeout_default;
	my $conf = <<"NP_CONF";

polar_enable_shm_aset = true
polar_enable_native_pooler = true
polar_np_dispatcher_count = 1
polar_np_backend_max_count = $opt{backend_max_count}
polar_np_backend_pool_min_size = 1
polar_np_backend_idle_timeout = 0
polar_np_backend_keepalive_timeout = 0
polar_np_session_wait_timeout = '${wait_timeout}s'
restart_after_crash = off
NP_CONF

	$conf .= "$opt{extra}\n" if exists $opt{extra};

	return $conf;
}

# Opens a psql session against this node.
#
# Every client in this suite wants the same two things: the postgres database,
# and on_error_stop off, so that a statement meant to fail is an assertion
# rather than the end of the file.  Anything else -- another database, a
# different role, a timeout -- is passed straight through to background_psql().
sub psql_session
{
	my ($self, %opt) = @_;
	my $dbname = 'postgres';

	$dbname = delete $opt{dbname} if exists $opt{dbname};

	return $self->{node}->background_psql($dbname, on_error_stop => 0, %opt);
}

# SQL for the pid of the backend process running the statement.
#
# pg_backend_pid() is the session's id, which stays the same when the session
# moves.  pg_stat_get_activity(-2) shows each row's backend pid instead, and
# the row wanted is the one running this very statement, so the statement must
# fit in track_activity_query_size.  It is core SQL and loads no library --
# loading one with a _PG_init() would dedicate the pooled backend and destroy
# the co-location every file in this suite depends on.
our $backend_pid_sql = q{(SELECT pid FROM pg_stat_get_activity(-2)
  WHERE state = 'active' AND query = current_query())};

# Returns the pid of the backend currently serving this session.
sub backend_pid
{
	my ($session) = @_;
	my $pid = $session->query_safe("SELECT $backend_pid_sql");

	chomp $pid;
	return $pid;
}

# Runs a statement that is meant to fail, and checks that it did.
#
# A background psql accumulates stderr across statements, so the buffer has to
# be emptied before the statement and again after it, or the next test to look
# at it reads an error left by some earlier one.  That bookkeeping is why this
# is a helper: getting it wrong leaves a check that passes without looking at
# anything.
#
# $pattern and $pattern_name are optional; without them only the failure
# itself is asserted.
sub query_fails
{
	my ($session, $sql, $name, $pattern, $pattern_name) = @_;

	$session->{stderr} = '';
	my (undef, $failed) = $session->query($sql);

	ok($failed, $name);
	like($session->{stderr}, $pattern, $pattern_name) if defined $pattern;
	$session->{stderr} = '';

	return;
}

# How many times $pattern appears in everything this node has logged.
#
# polar_init_primary runs a logging collector, so most of what a backend
# writes -- the dedication messages this suite reads, among them -- lands in
# the collector's files under the data directory rather than in
# $node->logfile, where the postmaster's own output goes.  Both are read: a
# caller should not have to know which half its message came out of.
sub log_count
{
	my ($self, $pattern) = @_;
	my $node = $self->{node};
	my $n = 0;

	foreach
	  my $file ($node->logfile, sort glob($node->data_dir . '/log/*.log'))
	{
		next unless -f $file;
		my $text = PostgreSQL::Test::Utils::slurp_file($file);
		$n += () = $text =~ /$pattern/g;
	}
	return $n;
}

# The check every file in this suite ends with: nothing in the log says a
# backend died.  Further [$pattern, $name] pairs are checked the same way, for
# the per-file resource limits a test can exhaust.
sub assert_clean_log
{
	my ($self, @extra) = @_;

	is($self->log_count(qr/FailedAssertion/),
		0, 'no assertion failure in the log');
	is($self->log_count(qr/was terminated by signal/),
		0, 'no backend was killed by a signal');

	foreach my $check (@extra)
	{
		my ($pattern, $name) = @$check;
		is($self->log_count($pattern), 0, $name);
	}
	return;
}

# How long the wait_* helpers poll before giving up and letting the caller's
# assertion fail: timeout_default seconds, as poll_query_until() does, in
# tries a tenth of a second apart.  A busy machine can need minutes.
my $poll_tries = 10 * $PostgreSQL::Test::Utils::timeout_default;
my $poll_delay = 100_000;

# Serial number for the markers log_barrier() writes.  One test file is one
# process, so it only has to be unique within that.
my $barrier_seq = 0;

# The collector writes what the backend sent down a pipe, so a line can be a
# moment late.  Wait for it rather than sampling once.
sub wait_log_count
{
	my ($self, $pattern, $want) = @_;
	my $n = 0;

	foreach my $i (1 .. $poll_tries)
	{
		$n = $self->log_count($pattern);
		return $n if $n >= $want;
		usleep($poll_delay);
	}
	return $n;
}

# Ordering barrier for the "must not escalate" checks.  The given session logs
# a marker of its own; once that marker has arrived, anything the same backend
# logged earlier has arrived too, so a count taken afterwards cannot be short
# by a line that is merely late.  A failing statement is used because it logs
# from a pooled backend without dedicating it, which LISTEN or a plpgsql DO
# block would not.
sub log_barrier
{
	my ($self, $session) = @_;
	my $marker = 'np_log_barrier_' . ++$barrier_seq;

	$session->{stderr} = '';
	$session->query("SELECT $marker");
	$session->{stderr} = '';
	$self->wait_log_count(qr/\Q$marker\E/, 1);
	return;
}

# Applies a SIGHUP setting and waits until a new session reports it, so that
# whatever runs next cannot run against the old value.  $value is given as
# SHOW prints it and quoted here for the file, which suits the string and enum
# settings this is used for; one with units would print differently.
sub reload_setting
{
	my ($self, $name, $value) = @_;
	my $node = $self->{node};

	(my $quoted = $value) =~ s/'/''/g;
	$node->append_conf('postgresql.conf', "$name = '$quoted'\n");
	$node->reload;

	is($self->wait_for("SHOW $name", $value),
		$value, "reload: $name = '$value'");
	return;
}

# Polls $sql until it answers $want, and returns whatever it last answered so
# that the caller can assert on it.  Disconnect cleanup is asynchronous -- the
# dispatcher may still be fetching a backend to run it on -- so a test that
# sampled once would be racing it.
sub wait_for
{
	my ($self, $sql, $want) = @_;
	my $got = '';

	foreach my $i (1 .. $poll_tries)
	{
		$got = $self->{node}->safe_psql('postgres', $sql);
		return $got if $got eq $want;
		usleep($poll_delay);
	}
	return $got;
}

# wait_for() on an open session, for when a new connection would disturb what
# is waited for: it lands on a dispatcher and counts as one of its clients.
sub wait_for_in_session
{
	my ($self, $session, $sql, $want) = @_;
	my $got = '';

	foreach my $i (1 .. $poll_tries)
	{
		$got = $session->query_safe($sql);
		chomp $got;
		return $got if $got eq $want;
		usleep($poll_delay);
	}
	return $got;
}

# Whether process $pid is gone, which it is once the postmaster reaped it.
sub wait_gone
{
	my ($self, $pid) = @_;

	foreach my $i (1 .. $poll_tries)
	{
		return 1 unless kill(0, $pid);
		usleep($poll_delay);
	}
	return 0;
}

# Which backend a client that does nothing special is served by right now.
# Ask again after anything that dedicates a backend: that one is out of the
# pool for good, and the pool then settles on a different one.
sub pooled_backend_pid
{
	my ($self, %opt) = @_;
	my $probe = $self->psql_session(%opt);
	my $pid = backend_pid($probe);

	$probe->quit;
	return $pid;
}

# Puts the node back if a backend crash took it down.
#
# restart_after_crash is off throughout this suite, so one backend crash takes
# the postmaster with it, and every case after it would fail for want of a
# server rather than on its own merits.  On a build where nothing crashes this
# never fires.
#
# Not $node->stop first: that reports a missing pidfile through BAIL_OUT,
# which no eval can catch, and the postmaster that went down with the backend
# has already removed it.  _update_pid(-1) is how Cluster itself notices a
# postmaster that is gone, and start() bails without it.
sub ensure_up
{
	my ($self) = @_;
	my $node = $self->{node};

	return if eval { $node->safe_psql('postgres', 'SELECT 1'); 1 };

	$node->_update_pid(-1);
	$node->start;
	return;
}

# For each name, creates that schema with a table t holding the schema name,
# so a query on unqualified t shows where it resolved.
sub create_path_tables
{
	my ($self, @schemas) = @_;

	$self->{node}->safe_psql(
		'postgres',
		join(
			'',
			map {
					"CREATE SCHEMA $_; CREATE TABLE $_.t(v text); "
				  . "INSERT INTO $_.t VALUES ('$_');\n"
			} @schemas));
	return;
}

# Runs $stmt->($i) for $i in 1..$count, each under a new path generation, and
# returns the output lines.  The path alternates between "$schema" and
# "$schema, public": it changes every time, and t still resolves to
# $schema.t.  The generation moves on the first name lookup after SET, so
# $stmt must do one.
sub run_per_path_generation
{
	my ($session, $schema, $count, $stmt) = @_;
	my @sql;

	foreach my $i (1 .. $count)
	{
		push @sql,
		  'SET search_path = ' . ($i % 2 ? $schema : "$schema, public");
		push @sql, $stmt->($i);
	}
	return split(/\n/, $session->query_safe(join(";\n", @sql) . ';'));
}

# Opens clients until one holds backend $pid in an open transaction.  The
# others are rolled back, freeing their backends, but stay connected.
# Returns the holder first; the caller rolls it back and quits them all.
sub hold_backend
{
	my ($self, $pid) = @_;
	my @clients;

	foreach my $i (1 .. 5)
	{
		my $h = $self->psql_session();

		$h->query_safe('BEGIN');
		push @clients, $h;
		last if backend_pid($h) eq $pid;
	}

	my $holder = pop @clients;
	$_->query_safe('ROLLBACK') foreach @clients;
	return ($holder, @clients);
}

# A client that speaks the protocol itself, for what psql cannot send: Bind,
# Execute, and a statement used in a later round trip than its Parse.  The
# wire_* names are exported on request, with the :wire tag.

sub _read_bytes
{
	my ($sock, $n) = @_;
	my $sel = IO::Select->new($sock);
	my $buf = '';

	while (length($buf) < $n)
	{
		$sel->can_read($PostgreSQL::Test::Utils::timeout_default)
		  or die 'timed out waiting for the server';
		sysread($sock, $buf, $n - length($buf), length($buf))
		  or die "connection lost: $!";
	}
	return $buf;
}

# Reads one message.  Returns its type and body.
sub wire_read_message
{
	my ($sock) = @_;
	my ($type, $len) = unpack('a N', _read_bytes($sock, 5));

	return ($type, _read_bytes($sock, $len - 4));
}

# Reads up to ReadyForQuery, or to an error that closes the connection
# instead.  Returns the error and the last notice message, the rows with their
# columns joined by '|' and a NULL as an empty one, the command tag, the
# parameter types of a ParameterDescription, the name:type columns of a
# RowDescription and the pid and key of a BackendKeyData.
sub wire_reply
{
	my ($sock) = @_;
	my %res = (rows => []);

	while (1)
	{
		my ($type, $body) = wire_read_message($sock);

		if ($type eq 'E' || $type eq 'N')
		{
			my %field = $body =~ /(.)([^\0]*)\0/g;

			$res{ $type eq 'E' ? 'error' : 'notice' } = $field{M};

			# A dispatcher's own refusal has no severity, and closes too.
			return \%res
			  if $type eq 'E'
			  && (!defined $field{V} || $field{V} =~ /^(?:FATAL|PANIC)$/);
		}
		elsif ($type eq 'D')
		{
			my @cols;
			my $pos = 2;

			foreach (1 .. unpack('n', $body))
			{
				my $collen = unpack('l>', substr($body, $pos, 4));

				$collen = 0 if $collen < 0;
				push @cols, substr($body, $pos + 4, $collen);
				$pos += 4 + $collen;
			}
			push @{ $res{rows} }, join('|', @cols);
		}
		elsif ($type eq 'C')
		{
			($res{tag}) = unpack('Z*', $body);
		}
		elsif ($type eq 't')
		{
			my (undef, @types) = unpack('n N*', $body);

			$res{params} = join(',', @types);
		}
		elsif ($type eq 'T')
		{
			my (undef, %types) = unpack('n (Z* x6 N x8)*', $body);

			$res{columns} =
			  join(',', map { "$_:$types{$_}" } sort keys %types);
		}
		elsif ($type eq 'K')
		{
			@res{qw(pid key)} = unpack('N N', $body);
		}
		return \%res if $type eq 'Z';
	}
}

sub wire_exchange
{
	my ($sock, $msg) = @_;

	defined syswrite($sock, $msg) or die "could not send: $!";
	return wire_reply($sock);
}

# The pid of the backend that runs the session of raw connection $sock.
# backend_pid() does the same for a psql session.
sub wire_backend_pid
{
	my ($sock) = @_;

	return wire_exchange($sock, wire_query("SELECT $backend_pid_sql"))
	  ->{rows}[0];
}

sub wire_msg
{
	my ($type, $body) = @_;

	return $type . pack('N', length($body) + 4) . $body;
}

# These address the unnamed statement and the unnamed portal.
sub wire_parse    { return wire_msg('P', "\0$_[0]\0" . pack('n', 0)); }
sub wire_describe { return wire_msg('D', "S\0"); }
sub wire_close    { return wire_msg('C', "S\0"); }
sub wire_execute  { return wire_msg('E', "\0" . pack('N', 0)); }
sub wire_sync     { return wire_msg('S', ''); }
sub wire_query    { return wire_msg('Q', "$_[0]\0"); }

sub wire_bind
{
	my (@params) = @_;

	return wire_msg('B',
			"\0\0"
		  . pack('n n', 0, scalar @params)
		  . join('', map { pack('N/a', $_) } @params)
		  . pack('n', 0));
}

# wire_open() and wire_login() in one.
sub wire_connect
{
	my ($node, $user, %startup) = @_;

	return wire_login(wire_open($node), $user, %startup);
}

# Connects without logging in.  The postmaster passes the socket on to a
# dispatcher, which creates the client's session, before any startup packet.
sub wire_open
{
	my ($node) = @_;
	my $sock = IO::Socket::UNIX->new(
		Type => SOCK_STREAM,
		Peer => $node->host . '/.s.PGSQL.' . $node->port
	) or die "could not connect to the node: $!";

	return $sock;
}

# Logs in to the postgres database, or to the one given as "database".  The
# startup packet is what the pool is chosen by, so clients with the same
# options share one.  In list context, also returns the login's wire_reply().
sub wire_login
{
	my ($sock, $user, %startup) = @_;

	$startup{database} //= 'postgres';
	my $packet =
		pack('N', 3 << 16)
	  . "user\0$user\0"
	  . join('', map { "$_\0$startup{$_}\0" } sort keys %startup) . "\0";
	my $res = wire_exchange($sock, pack('N', length($packet) + 4) . $packet);

	die "could not log in: $res->{error}" if defined $res->{error};
	return wantarray ? ($sock, $res) : $sock;
}

# Sends a cancel request for session $pid, and returns whether the server
# closed the connection within $secs seconds, which it does once it has acted
# on the request.
sub wire_cancel
{
	my ($node, $pid, $key, $secs) = @_;
	my $sock = wire_open($node);

	defined syswrite($sock, pack('N4', 16, 80877102, $pid, $key))
	  or die "could not send: $!";
	my $closed = IO::Select->new($sock)->can_read($secs)
	  && !sysread($sock, my $buf, 1);
	close($sock);
	return $closed ? 1 : 0;
}

1;
