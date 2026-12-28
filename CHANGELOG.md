# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [17.12.6] - 2026-12-28

### Fixed

- Fixed replica promotion silently skipping some transaction status data
  after a local cache read error. Promotion now fails instead. (XCOM-296)
- Fixed sessions hanging after an I/O error in the local cache of
  transaction status files (XCOM-296)
- Fixed issues that could cause unexpected lock errors or exhaust file
  descriptors after local cache I/O failures. (XCOM-296)

### Performance

- Improved throughput for concurrent queries that check transaction
  status or inspect rows locked by multiple transactions. (XCOM-296)
- Commits no longer wait for a 10 ms timer of the WAL pipeliner with
  `polar_wal_pipeline_mode = 4` (XCOM-295)
- Reduced the time of a primary shutdown or switchover from tens of seconds or
  more to a fraction of a second when `archive_mode` and
  `polar_wal_pipeline_enable` are on. The unused rest of the last WAL segment
  was written and flushed page by page, which was especially slow with large
  segments. `pg_switch_wal()` is faster for the same reason (XCOM-295)

## [17.12.5] - 2026-12-23

### Added

- Add Polar PX, a distributed query engine with its own optimizer that can
  run a single query on several nodes of a shared-storage cluster at once.
  Disabled by default (`polar_enable_px = off`) and not yet supported for
  production use; while it is off, queries are planned and run as before.
  Its settings are named `polar_px_*`, plus `polar_instance_name` (XCOM-285)
- Added `io_max_combine_limit`, a limit on `io_combine_limit` that can only
  be set at server start, and raised the largest value of both from 256kB
  (32 blocks) to 1MB (128 blocks) on most platforms. `io_combine_limit` is
  now silently capped at `io_max_combine_limit`, whose default is 128kB, so
  a server that sets `io_combine_limit` above 128kB must raise
  `io_max_combine_limit` as well to keep its larger reads. (XCOM-283)

### Changed

- The server packages now depend on the Xerces-C XML library and the C++
  standard library, which the Polar PX optimizer needs (XCOM-285)
- **BREAKING** Extensions written in C must be rebuilt against this
  release: Polar PX changes the layout of most planner and executor
  structures, such as `Query`, `PlannedStmt`, `QueryDesc`, `Plan`,
  `PlanState`, `EState`, `ExplainState` and `Instrumentation`, as well
  as `ReplicationSlot` and `PGPROC`.  Extensions built for an earlier
  17.x release can crash or return wrong results (XCOM-285)
- **BREAKING** The x86-64 packages now require an x86-64-v3 CPU (Intel
  Haswell, AMD Excavator or newer), as PolarFS already does. On an older CPU,
  or in a virtual machine that hides AVX2 and other x86-64-v3 instructions,
  the server and the client tools can crash with an illegal instruction
  error. (XCOM-287)

### Fixed

- Fixed Native Pooler statements that use a sequence for the first time in
  a session, such as `nextval()` or adding an identity column, failing with
  `ERROR: out of memory` when session memory was full. The client now gets
  a dedicated backend instead (XCOM-289)
- Fixed a fast shutdown with the Native Pooler crashing the pooled backends
  that were running a statement or a login, which made the shutdown abnormal
  and the next start run crash recovery. The clients cut by a shutdown now
  get `terminating connection due to administrator command`, and stopping a
  dispatcher with SIGTERM no longer restarts the server (XCOM-289)
- Fixed VACUUM failing with "Failed to read page=... from
  .../pg_csnlog/... local file cache, offset=..." when polar_csn_enable is on
  and a checkpoint ran during a long table scan (XCOM-289)
- Fixed a shutdown hang after promoting a shared-storage replica that
  stayed online while the previous primary restarted and reset the
  shared logindex. If the previous primary has written new logindex
  data that overlaps the replica’s retained logindex tables, promotion
  fails with an error. Restart the replica before retrying promotion
  (XCOM-289)
- Fixed a replica failing with "could not read blocks ... read only 0 of
  8192 bytes" after a restart when reading a relation that vacuum on the
  primary had truncated (XCOM-289)
- Fixed a replica sometimes failing to start under heavy system load with
  `FATAL: async lock replay: startup@polar_alr_launch_worker:
  launch worker failed` (XCOM-289)
- Fixed `pg_wal_replay_pause()` on a replica taking effect only after
  the next WAL record arrived, so with an idle primary
  `pg_get_wal_replay_pause_state()` kept reporting `pause requested`
  instead of `paused` until the next periodic checkpoint (XCOM-289)
- Fixed a server stop taking tens of seconds or more on slow disks when
  it was requested while the server was preparing WAL or full-page
  snapshot files in the background, typically soon after start (XCOM-281)
- Fixed Native Pooler keeping a client's backend after a failed
  `COPY ... FROM STDIN` until the client's next statement finished. A
  client that disconnected in the middle of `COPY ... FROM STDIN` also
  made its backend exit (XCOM-281)
- Fixed an issue in Native Pooler where a client's backend could be
  handed over to another client while responses to the first client's
  pipelined queries were still pending. The client could wait forever
  for the rest of its results, another client could receive them, or the
  server could crash. A client that loaded data with `COPY ... FROM STDIN`
  also kept its backend until it disconnected (XCOM-281)
- Fixed cases where reads routed through a proxy returned older data
  than earlier queries in the same session (XCOM-281)
- Fixed `pg_ctl promote` returning while a replica promotion was still
  finishing, so a connection or query issued immediately after it could be
  rejected (XCOM-281)
- Fixed the Native Pooler sometimes refusing a valid connection with
  `invalid length of startup packet` on a busy server, when the connection
  had to wait for a new pooled backend to start (XCOM-281)
- Fixed a proxy connection being able to register a session id already
  held by a live backend (XCOM-281)
- Fixed `pg_create_logical_replication_slot()` called from a PL/pgSQL
  function or procedure failing with `ERROR: snapshot reference ... is not
  owned by resource owner TopTransaction` when other sessions changed the
  catalog while the slot was being created (XCOM-281)

### Performance

- Locking a row that many other transactions have already locked in a shared
  mode is now much faster on servers with many connections. The most common
  case is inserting rows with a foreign key to a small, heavily referenced
  table, where sessions queued up on `BufferContent` locks. With 7000
  connections and 100 transactions holding the lock, such inserts ran about
  12 times faster in our tests. (XCOM-286)
- Build the x86-64 packages for x86-64-v3 CPUs, which lets the compiler use
  AVX2 and BMI2 instructions throughout the server, the client tools and the
  extensions. This speeds up CPU-bound queries slightly. (XCOM-287)
- Add `polar_read_through_max_holes` to let multi-block reads from, VACUUM,
  sequential scans and ANALYZE continue across short runs of cached blocks.
  This reduces read requests on partly cached tables at the cost of reading
  some blocks again. The default is 8. (XCOM-288)
- VACUUM now uses streaming reads in both heap passes and sequential B-tree,
  GiST, and SP-GiST index scans so consecutive pages can share storage
  requests. (XCOM-283)
- Compute page checksums with AVX2 on x86-64 CPUs that support it, chosen at run
  time. (XCOM-282)

## [17.12.4] - 2026-12-11

### Added

- Add Native Pooler, a connection pool built into the server: many client
  connections share a small pool of backends. Disabled by default (XCOM-274)
- Add the `unflushed` counter to the `polar_stat_proxy_info` view in
  `polar_monitor`: the number of statements whose WAL was not immediately
  flushed to storage, so the proxy kept the next query on the primary
  for a while. These statements remain included in the general `splittable`
  count (XCOM-278)

### Changed

- **BREAKING** `polar_resource_manager` is no longer loaded by default, so
  backends are no longer terminated when the instance nears its cgroup
  memory limit. To keep that, add `polar_resource_manager` to
  `shared_preload_libraries` (XCOM-275).
- **BREAKING** `pg_cron` is no longer loaded by default. To use the job
  scheduler, add `pg_cron` to `shared_preload_libraries`; otherwise
  `CREATE EXTENSION pg_cron` fails and existing jobs do not run
  (XCOM-275).

### Fixed

- Fixed possibly wrong data returned by multi-block reads on PolarFS when
  the read ended before the requested length (XCOM-277)
- Fixed a fast shutdown of a shared-storage primary hanging until the
  replicas disconnected when an online checkpoint was still waiting for
  them. WAL written after the checkpoint started, by a transaction the
  shutdown terminated or by a replication=database session, was never
  flushed, so the replicas could not replay it (XCOM-273)
- Fixed `pg_ctl promote` of a shared-storage replica reporting
  completion too early (XCOM-273)
- Fixed a crash of a standby with parallel replay when a session read a
  page while that page's WAL was applied (XCOM-273)
- Fixed a startup process crash on read-only replicas with
  polar_enable_ro_resolve_conflict enabled that could occur
  when GIS data was inserted or deleted (XCOM-255)
- Fixed `pg_ctl stop` hanging when a smart or fast shutdown was
  requested while the server was restarting after a process crash
  (XCOM-273)
- Fixed a recovery failure that could prevent a standby from restarting after a
  table's visibility map was truncated. During WAL replay, the standby could
  report `PANIC: WAL contains references to invalid pages` for a page the
  truncation had already removed (XCOM-273)

### Performance

- Reduced WALWrite lock waits under heavy write load with
  `polar_wal_pipeline_enable = on`, especially with small wal_buffers (XCOM-273)
- Reduced latency of multi-block reads and writes on PolarFS (XCOM-277)
- `polar_resource_manager` no longer reads the `/proc/<pid>/stat` file of
  every process twice a second when `pfsdaemon` is not running, and does
  nothing when the cgroup has no memory limit. Before, with many processes
  on the host this took noticeable CPU time, and in parallel test runs
  about a third of the busy CPU (XCOM-275)
- Reduced lock manager contention for queries that lock many relations,
  such as joins over many tables or queries on partitioned tables with
  many partitions or indexes. If you still see `LockManager` waits,
  increase `max_locks_per_transaction` (requires a restart) (XCOM-276)

## [17.12.3] - 2026-12-04

### Fixed

- Fixed a replica failing to start with "replica counld not write in
  shared storage by dio" after it was moved onto the storage of a
  promoted standby (XCOM-264)
- Fix a CSN visibility bug on shared-storage replicas that could cause
  queries to skip an updated row and `count(*)` to undercount (XCOM-264)

## [17.12.2] - 2026-12-03

## [17.12.1] - 2026-11-30

### Added

- Add the negotiated `W` extended-protocol message (used by proxies for
  LSN consistency replay). (XCOM-250)
- Add `polar_stat_proxy_lsn_wait()` function in `polar_monitor` (1.4 -> 1.5)
  exposing replay wait counts, outcomes, durations, and initial WAL gaps.
  (XCOM-250)
- The pg_partman extension has been re-enabled (XCOM-251)

### Fixed

- Fixed false "Checkpoint blocked" warnings on a shared-storage primary
  when no replica held the checkpoint back, for example at startup or
  during shutdown after the replicas disconnected (XCOM-258)
- Fixed possible data loss with `polar_csn_xid_snapshot` enabled. An
  incorrect visibility check on concurrent subtransactions marked
  not-yet-committed rows as invalid, making them invisible to all
  future queries and eligible for vacuum cleanup. (XCOM-258)
- Fixed a shutdown hang that could occur in the small window after an
  online promote but before the parallel replay pool had started
  (XCOM-258)
- `pg_checksums` no longer fails with "invalid segment number 0" on the
  `global/polar_settings.conf.tmp` file that a crash during
  `ALTER SYSTEM FOR CLUSTER` can leave on the shared storage (XCOM-258)
- Fixed a hang on clean shutdown with `archive_mode = on` and the shared
  data directory on PolarFS. The archiver never marked archived WAL
  segments as done, kept archiving the same segment and did not exit.
  (XCOM-252)
- Fixed the `polar_monitor` view `polar_stat_io_info` showing I/O under
  the wrong file type when the file path contained the name of a Polar
  internal subdirectory, for example `base` in `/srv/database`.
  Compression accounting in `polar_worker` also counted system tables by
  same mistake when the path to the data directory contained `base/`.
  (XCOM-252)
- Fixed replica LSN waits for Polar Proxy lasting longer than
  polar_proxy_wait_timeout_ms when the backend is delayed by the OS scheduler.
  (XCOM-250)
- `polar_tools datamax-get-wal` now refuses to run while the datamax node
  is up, so it cannot overwrite `polar_datamax_meta` at the same time as
  walreceiver (XCOM-252)

## [17.12.0] - 2026-11-18

### Changed

- Rebased on PostgreSQL 17.12, which includes fixes for several security
  vulnerabilities (XCOM-241)
- Increase the default value of `polar_wal_buffer_insert_locks` from 8 to
  256. A higher number of WAL insertion locks can improve throughput when
  many sessions commit at once, particularly with WAL pipelining enabled and
  fast storage. Changing the setting requires a server restart. (XCOM-238)

### Fixed

- Fixed Patroni discarding valid PolarDB settings supplied through its
  distributed configuration. Exposed 59 operational and diagnostic
  parameters to configuration discovery, including connection limits,
  log retention, and replication controls (XCOM-242).
- A transaction that imports a snapshot with `SET TRANSACTION SNAPSHOT`,
  such as a parallel `pg_dump` worker, now sees the data as of the export.
  Before, with `polar_csn_enable` on, it also saw transactions committed
  between the export and the import (XCOM-242)
- Fixed WAL streaming failures after a crash for clients that start from
  a replication slot's position. This could occur if the slot was created
  and advanced during the same checkpoint. For example, `pg_receivewal`
  with an empty directory could fail with "requested WAL segment ... has
  already been removed". Standbys and replicas were not affected. (XCOM-240)
- Fixed query failures on replicas when a node created a replication slot
  during a checkpoint that started with no existing slots. The checkpoint
  could invalidate the new slot and remove required WAL, causing
  "requested WAL segment ... has already been removed" errors. (XCOM-240)
- Fixed false crash reports during smart and fast shutdown: the WAL
  pipeliner's normal exit after the shutdown checkpoint was treated as a
  crash, causing the postmaster to report an abnormal shutdown and exit
  with status 1 (XCOM-240)
- Fixed `postgres -C shared_memory_size_in_huge_pages` (and
  `-C shared_memory_size`) aborting at startup on a shared-storage node
  with `PANIC: control file ".../global/pg_control" not exist`. These
  values are computed from the control file on shared storage, which is
  now mounted read-only before it is read. (XCOM-235)
- Fixed incorrect operation of the XLog queue when it becomes
  completely full: a reader could mistake a stale entry for a new one
  and consume invalid WAL data instead of waiting (XCOM-235)
- Fixed `pg_ctl promote` of a standby returning before recovery finished,
  so a query right after promote could still fail or see the server in
  recovery (XCOM-240)
- Fixed a bug where a checkpoint could clear the status flags of another
  backend. This happened when the checkpoint invalidated a replication
  slot that kept too much WAL (`max_slot_wal_keep_size`). As a result,
  VACUUM on the primary could remove rows that were still needed by a
  standby using `hot_standby_feedback` without a replication slot, and
  queries on that standby were cancelled. Backported from upstream
  PostgreSQL (XCOM-235)
- Fixed a race on weakly ordered CPUs, such as ARM, in which a session
  writing to the in-memory WAL queue could overwrite WAL that the logindex
  saver or a walsender was still reading from the queue (XCOM-237).
- Fixed a rare failure of the in-memory WAL queue when sessions waiting
  for queue space had reserved most of it. The primary could restart with
  `PANIC: For xlog send queue there should be only WAL META`, all writing
  sessions could hang, or a replica could stop replaying WAL and fail
  queries with `Read a future page due to timeout` (XCOM-237).
- Fixed `huge_pages_status` showing `unknown` instead of `on` or `off` when
  zero-copy I/O (`polar_enable_zero_copy`) is in use on shared storage
  (XCOM-236)
- The LSN-based session-consistency wait now respects large
  `polar_proxy_wait_timeout_ms` values. Before, a timeout above
  2147483 ms (about 35 minutes) made a replica give up on its first
  check instead of waiting, so strict mode raised a spurious "LSN wait
  timeout" error and best-effort mode returned stale data (XCOM-234).
- The `polar_smgrperf` read and write benchmarks now report a clear error when
  the I/O size is larger than the block range being tested. Before, they failed
  with a confusing "floating-point exception" error or read blocks outside the
  requested range. (XCOM-221)

### Performance

- Speed up catch-up for shared-storage replicas by sending WAL metadata
  in larger batches: up to 128kB instead of 1kB (XCOM-239)
- Reduce CPU overhead for WAL streaming to shared-storage replicas
  and logindex saving on the primary by avoiding repeated parsing of
  WAL queue headers (XCOM-239)
- Reduce contention when many sessions insert WAL concurrently by removing
  the global spinlock from WAL space reservation. (XCOM-238)
- Eliminated multi-second transaction commit stalls under heavy write
  load when the in-memory WAL queue is full (XCOM-237).
- Reduced CPU overhead of logindex saving and WAL streaming to shared-storage
  replicas (XCOM-240)
- Prefault huge-page shared memory in a background worker during startup to
  reduce memory-allocation work during query processing without blocking the
  postmaster. Enabled by default with `polar_shmem_prefault` (XCOM-236)
- Interleave the main shared-memory area across available NUMA nodes with
  CPUs on multi-NUMA-node Linux servers for more predictable memory access,
  excluding memory-only CXL, HBM and PMEM nodes. Explicit `numactl` policies
  are preserved. Enabled by default with
  `polar_shmem_numa_interleave` (XCOM-236)

## [17.11.2] - 2026-11-06

### Added

- Add DataMax standalone mode, a dedicated log-storage node that streams
  WAL from an upstream primary and durably retains and archives it
  without applying it, so it holds no primary data (XCOM-195)
- Add `'w'` back-pressure marker in ReadyForQuery and switch the
  proxy LSN from the global WAL tip to per-session
  `XactLastRecEnd`/`XactLastCommitEnd`, so the proxy never asks a
  replica to wait for WAL the primary has not yet flushed
  (XCOM-195)
- Add `polar_query_delay_us` and `polar_replay_min_lag_size` GUCs for
  end-to-end testing of the proxy session-consistency wait.
  (XCOM-195)
- Add `polar_stat_node_metrics()` view in `polar_monitor` (1.3 → 1.4)
  exposing DB-PSI signals, LogIndex applier stats, and cgroup-v2 CPU
  metrics for proxy routing (XCOM-195)
- Report `transaction_isolation` and `default_transaction_isolation`
  to clients via GUC_REPORT so connection proxies can read the
  current isolation level via the libpq ParameterStatus stream
  (XCOM-195)
- Add LSN-based session-consistency wait for connection proxies:
  replicas block at snapshot acquisition until WAL replay reaches a
  target LSN, with configurable timeout and best-effort/strict modes
  (XCOM-195)
- Wrapped the `pgbulkload` extension call with the native `COPY FROM`
  command (XCOM-195):
  - Added the following new `COPY FROM` options:
    - **DIRECT**: Enables the `pgbulkload` extension for data appends. This
	option is restricted to the **CSV** format and is an analogue of
	`WRITTER=DIRECT` with `MULTI_PROCESS=YES` `pgbulkload` options.
	- **WAL_LOGGED**: Enables routing data through shared buffers with WAL
    logging for standard PostgreSQL crash recovery, can be used only with
	**DIRECT** option. This option maps to `WRITTER=BUFFERED` `pgbulkload`
	option.
    - **BULKLOAD**: Allows passing a string of comma-separated "key=value"
	pairs to `pgbulkload`. This requires the **DIRECT** option and enables
	access to specific extension features not available in native `COPY`.
    Multi-process mode can be disabled using `BULKLOAD="MULTI_PROCESS=NO"`.
  - Added support for the **WHERE** clause and progress update.
  - Compatible **CSV** options (`DELIMITER`, `NULL`, `QUOTE`, `ESCAPE`,
    `FORCE_NOT_NULL`, `ENCODING`, `HEADER` as `SKIP=1`) are forwarded to
	`pgbulkload` extension; `FREEZE`, `FORCE_NULL`, `FORCE_QUOTE`, `BINARY`,
	`CONVERT_SELECTIVELY`, and `HEADER MATCH` are rejected with clear errors.
  - **`COPY FROM stdin` with `DIRECT`** is supported for normal client
    connections (psql, libpq): input uses the standard copy-in protocol and
    pg_bulkload `INPUT=stdin`. Not supported when the server reads from its
    own standard input (no client).
- The `pgbulkload` extension now utilizes PostgreSQL’s lock group mechanism to
  prevent table lock conflicts between Reader and Writer processes in
  multi-process mode. This eliminates the gap between the Reader releasing the
  lock and the Writer acquiring it, preventing DDL statements from modifying
  the relation during that window (XCOM-195).
- **Postmaster** now performs `pg_bulkload` recovery on startup. After acquiring
  the data directory lock, it searches for Load Status Files (`*.loadstatus`). 
  If any are found and the `pg_bulkload` extension is loaded, the corresponding
  recovery function is invoked. If the extension is missing or an older version
  is used that lacks the recovery function, the postmaster process will
  terminate with an error message in the log (XCOM-195).
- Expose 69 PolarDB-specific GUCs in `pg_settings` and
  `postgres --describe-config` so that Patroni can enumerate,
  validate, and track `pending_restart` for them (XCOM-124)
- Add pg_bulkload v3.1.23, a high-speed bulk data loading utility,
  as an in-tree extension with full PolarDB shared storage support
  (XCOM-99)

### Changed

- Rebased on PolarDB for PostgreSQL 17.11.1.0, which includes all changes
  from the PostgreSQL 17.11 minor release (XCOM-206)
- Added exponential backoff for the `Failed to get the instance memory
  usage` warning that previously flooded the logs when memory statistics
  were temporarily unavailable (XCOM-195)

### Removed

- Removed the `polar_replay_min_lag_size` GUC; use identical
  `polar_startup_replay_delay_size` instead. (XCOM-225)
- The following third-party extensions have been removed (XCOM-195):
  - pldebugger
  - prefix
- The pg_partman extension has been temporarily disabled due to broken
  regression tests (XCOM-195)
- The pg_repack extension has been temporarily disabled due to broken
  regression tests (XCOM-195)
- The following third-party extensions have been removed (XCOM-61):
  - hll
  - ip4r
  - log_fdw
  - pase
  - pg_bigm
  - pg_jieba
  - roaringbitmap

### Fixed

- Fixed a race in async lock replay on a replica that could result in a
  fake deadlock with recovery after the primary ran consecutive
  transactions that took `ACCESS EXCLUSIVE` locks on different tables,
  cancelling user queries (XCOM-232)
- Fixed `polar_resource_manager.mem_release_policy` being ignored when
  instance memory exceeded the limit: sessions were always released by the
  `default` policy (idle sessions terminated first, then active ones), so
  `none`, `cancel_query`, `terminate_idle_backend` and
  `terminate_any_backend` had no effect. Instances using the default
  setting are not affected (XCOM-232)
- Fixed an out-of-memory failure after crash restart with zero-copy
  I/O. The syslogger kept the previous shared-memory generation alive,
  so two full copies stayed resident. The fix requires PolarFS 3.2.0
  or later (XCOM-189)
- Fixed a pg_bulkload load into a table, including `COPY FROM ... DIRECT`,
  sometimes failing with "could not create loadstatus file ... File exists"
  right after a failed parallel (`MULTI_PROCESS = YES`) load into the same
  table (XCOM-215).
- Fixed pg_bulkload `WRITER = BINARY` loads on shared storage reporting
  success while leaving the binary output file and its sample control file
  empty, so the rows were silently lost (XCOM-218).
- Fixed severe replay slowdown on a standby with parallel replay when
  `polar_logindex_replay_delay_threshold` was set to 2 TB or more, including
  its maximum value (XCOM-215).
- Fixed `polar_tools block-header-dump` failing or silently printing the
  header of the wrong block for block numbers at or beyond the 2 GB offset
  within a data file (XCOM-215).
- Fixed checkpoints on an idle shared-storage primary taking up to 10
  seconds instead of about 0.1 second, and logging "Checkpoint blocked"
  warnings every 100 ms meanwhile, because they waited for the
  hibernating background writer to wake up by itself. The checkpoint now
  wakes it up, as it did in version 15 (XCOM-207)
- Fixed logical replication from a cascading standby breaking when the
  standby it follows is promoted. Subscribers and other clients reading
  from a replication slot on such a node were disconnected with "invalid
  record length at ..." and did not receive changes made after the
  promotion, until they reconnected. Only affected setups with the
  read-ahead of WAL enabled, which is the default
  (`polar_logical_repl_xlog_bulk_read_size`). (XCOM-205)
- Fixed a bug in the in-memory WAL queue that could cause previously
  consumed records to be read again when the queue became full, leading
  to replication errors (XCOM-199)
- Fixed `polar_ignore_coredump_functions` not matching functions that the
  compiler renamed (for example, static functions in LTO-enabled release
  builds), so the coredump was not ignored (XCOM-198)
- Fixed a race where a shared-storage replica, or a standby with parallel
  replay enabled (`polar_enable_parallel_replay_standby_mode`, on by
  default), could sporadically return stale data: a page replayed while its
  WAL record was still being parsed was left stale with no retry (XCOM-195)
- Fixed a crash in `polar_tools logindex-page` when the required
  `table_path` argument was omitted. The tool now prints usage help
  and exits with an error code. (XCOM-195)
- Fixed a crash in `polar_tools control-data-change` when the control
  data file was empty or unreadable. The tool now prints an error
  message and exits with an error code. (XCOM-195)
- Fixed pg_bulkload client errors reporting a bare "ERROR:" with no message text (XCOM-186)
- Fixed ignored fsync errors during WAL file sync on shared storage —
  fsync failures now trigger a PANIC. Added proper WAL fsync statistics
  collection (wait events, I/O timing, sync counter). (XCOM-195)
- Fixed logical decoding on a cascading standby failing with an error
  ("invalid record length at ..." / "requested WAL segment has already
  been removed") during the upstream standby's promotion. This was a
  race in WAL-page timeline selection: in the promotion window where
  `RecoveryInProgress()` still returned true but the old timeline's WAL
  segments had already been removed, logical decoding could pick the old
  timeline and fail to read. Now the WAL insertion timeline is used as
  soon as it is set. (XCOM-195)
- Fixed another case where a standby or replica could hang on shutdown
  when it was stopped right after being promoted to primary, failing to
  shut down and requiring a forced stop. It was timing-dependent and
  seen mainly on busy or slow systems. (XCOM-195)
- Fixed incorrect query results on a hot standby when CSN-based
  snapshots were enabled. Under some conditions a query on the standby
  could treat rows as visible when they should not yet have been,
  returning data that its snapshot should not have seen. (XCOM-195)
- Fixed a snapshot-isolation violation with CSN xid snapshots (both
  `polar_csn_enable` and `polar_csn_xid_snapshot` on) under high
  concurrency. When more transactions were running than the snapshot's
  xid list could hold, the list overflowed and dropped the
  higher-numbered running xids, but visibility checks kept trusting the
  truncated list instead of the CSN log. A transaction that was in
  flight when the snapshot was taken could then have its rows wrongly
  become visible once it committed, with no crash or error. (XCOM-195)
- Fix `CREATEENUM` proxy events mis-attributed to the `combocid`
  counter (XCOM-195)
- Fixed a race in pg_bulkload's asynchronous input reader (used in
  MULTI_PROCESS mode) that could make a load occasionally read zero rows
  from the input file, finishing with nothing loaded and no parse errors
  reported (XCOM-195)
- Fixed LISTEN sessions silently stalling on the async-notify queue when CSN
  snapshots are enabled. A transaction that aborted after enqueuing a
  notification was treated as still in progress, so any session reading the
  NOTIFY queue would pin its read position at that notification and never
  deliver notifications enqueued afterward on that channel. (XCOM-195)
- Fixed a hang on fast or immediate shutdown of a standby or replica
  that was stopped right after being promoted: the logindex background
  worker could exit before the online promote finished, leaving the
  shutdown checkpoint unable to advance the consistent LSN to the
  checkpoint redo and looping on "Checkpoint blocked" until pg_ctl
  timed out (XCOM-195)
- Fixed desync between MyProc->xmin and TransactionXmin in SnapshotResetXmin
  when polar_csn_enable is on. This could lead to incorrect CSNLOG requests.
  (XCOM-195)
- Fix (enable) parsing of CSN snapshots from their text representation.
  (XCOM-195)
- pg_visible_in_snapshot() may now raise "snapshot too old for CSN visibility
  check" when asked about a transaction in an old CSN snapshot whose
  commit-order (CSN) data has been truncated. Previously it returned
  unreliable transaction status from CLOG. (XCOM-195)
- Fix inverted/erroneous logic in pg_visible_in_snapshot() for CSN snapshots.
  It was producing inverted results for transactions in the [xmin, xmax] range.
  (XCOM-195)
- Fix 32-bit truncation of 64-bit CSN value in pg_current_snapshot()
  function. (XCOM-195)
- Stopped spurious `could not open directory "polar_cache_trash"` and
  `Failed to empty trash dir for local cache` WARNINGs that flooded the
  log during initdb and startup when the local cache trash directory did
  not yet exist (XCOM-195)
- Fixed a race condition in consistent LSN calculation across flush-list
  partitions that caused the primary to crash with "Current consistent
  lsn X is great than next consistent lsn Y" PANIC under concurrent
  buffer writes (XCOM-195)
- Fixed primary hanging during shutdown when replicas were already stopped,
  repeatedly logging "Checkpoint blocked" warnings until killed (XCOM-153)
- Fixed `pg_bulkload` crash recovery so that disk space allocated by an
  interrupted bulk load is reclaimed: after both automatic (postmaster)
  and offline (`pg_bulkload -r`) recovery, the target relation returns to
  its pre-load size. Previously the partially loaded blocks remained on
  disk — the rows were invisible, but the space was never freed (XCOM-195)
- Prevented replica startup with disabled logindex (`polar_logindex_mem_size=0`
  or `polar_xlog_queue_buffers=0`) which would lead to crash during WAL replay
  (XCOM-195)
- Introduced support for cgroup v2 to fetch memory statistics, removing the
  `Failed to get instance memory` error that previously spammed the logs (XCOM-195)
- VACUUM FULL/CLUSTER/REINDEX/TRUNCATE of mapped system catalogs recreates
  relfilenodes and commits the switch by updating pg_filenode.map. The relmap
  update is WAL-logged and flushed before the updated map file is guaranteed to
  be visible on shared storage. A fast replica can therefore replay the relmap
  WAL record and start resolving mapped OIDs while still reading an old
  pg_filenode.map from shared storage, producing stale filenodes that may have
  already been removed and leading to intermittent catalog/relcache failures
  (XCOM-195)
- Fixed replica promotion failure (FATAL: "WAL segment has already been removed")
  when primary crashed while creating a new WAL segment file (XCOM-114)
- Fixed non-working log rotation via pg_ctl logrotate (XCOM-87)

### Performance

- Release builds are now linked with link-time optimization (LTO) enabled,
  producing smaller and faster binaries (XCOM-198)
- Fixed occasional slow commits on lightly loaded instances,
  because of lost wakeups of pipeline workers (XCOM-162)
- Eliminate the per-I/O memory copy on shared storage: PolarDB now reads and
  writes directly from its shared-memory buffers instead of copying every page
  through the pfsdaemon's shared pool. Enabled by default via
  `polar_enable_zero_copy` (XCOM-195)
- Speed up statements that must wait for WAL to reach disk (synchronous
  commits, DDL, and similar durable writes) when `polar_wal_pipeline_mode`
  is 3 or 5, cutting idle-system latency from ~100ms to single-digit
  milliseconds (XCOM-160)
- Avoid unconditional full scan of shared_buffers in the buffer-pool
  invalidation path when RSC is enabled.  This speeds up every
  command that drops or truncates relation storage, including
  DROP TABLE/INDEX/MATERIALIZED VIEW, TRUNCATE, VACUUM/autovacuum
  tail truncation, CLUSTER, VACUUM FULL, REFRESH MATERIALIZED VIEW,
  REINDEX, and rewriting forms of ALTER TABLE, as well as replay of
  smgr truncate records on replicas (XCOM-159)
- Replace spinlock-protected reads of `RedoRecPtr` and
  `curr_primary_consistent_lsn` with lock-free `pg_atomic_uint64` ops,
  eliminating two hot spinlocks (`info_lck`, `WalRcv->mutex`) from the
  per-buffer-read path on replicas (XCOM-128)
- Port CSN (Commit Sequence Number) feature from PolarDB 11 to improve MVCC
  scalability (XCOM-100)
- Increase the number of WAL insertion locks (NUM_XLOGINSERT_LOCKS) from 8 to 64
  to improve WAL insertion scalability (XCOM-59)
- Port WAL pipeline feature from PolarDB 11 to improve write throughput
  (XCOM-59)
- Increase the number of buffer partitions and the number of logindex hash locks
  (XCOM-35)
- Bump the maximum number of parallel bgwriters from 16 to 64 (XCOM-35)
- Avoid mini transaction overhead by the startup process when replayed WAL record
  updates a single page (XCOM-35)
- Optimize asynchronous DDL processing by the startup process when
  `polar_enable_async_ddl_lock_replay` is enabled (XCOM-35)
- Reduce replica lag by avoiding a contended spinlock and publishing replay LSN
  updates with optimized locking primitives (XCOM-35)
- Improve RW performance with logindex enabled by optimizing the XLOG queue
  space reservation process, eliminating a major bottleneck where packets were
  marked as free by writing into the queue while holding a global spinlock
  (XCOM-39)
- Reduce contention on the flush list on RW node by splitting it into multiple
  partitions (currently 64), with each partition having its own lock, control
  structure and statistics (XCOM-38)

[unreleased]: https://github.com/awide-labs/polar/compare/v17.12.6..POLARDB_17_STABLE
[17.12.6]: https://github.com/awide-labs/polar/compare/v17.12.5..v17.12.6
[17.12.5]: https://github.com/awide-labs/polar/compare/v17.12.4..v17.12.5
[17.12.4]: https://github.com/awide-labs/polar/compare/v17.12.3..v17.12.4
[17.12.3]: https://github.com/awide-labs/polar/compare/v17.12.2..v17.12.3
[17.12.2]: https://github.com/awide-labs/polar/compare/v17.12.1..v17.12.2
[17.12.1]: https://github.com/awide-labs/polar/compare/v17.12.0..v17.12.1
[17.12.0]: https://github.com/awide-labs/polar/compare/v17.11.2..v17.12.0
[17.11.2]: https://github.com/awide-labs/polar/compare/248cd221718..v17.11.2
