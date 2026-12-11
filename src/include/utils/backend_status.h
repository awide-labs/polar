/* ----------
 * backend_status.h
 *	  Definitions related to backend status reporting
 *
 * Portions Copyright (c) 2024, Alibaba Group Holding Limited
 * Copyright (c) 2001-2024, PostgreSQL Global Development Group
 *
 * src/include/utils/backend_status.h
 * ----------
 */
#ifndef BACKEND_STATUS_H
#define BACKEND_STATUS_H

#include "datatype/timestamp.h"
#include "libpq/pqcomm.h"
#include "miscadmin.h"			/* for BackendType */
#include "storage/procnumber.h"
#include "utils/backend_progress.h"
#include "storage/polar_session_context.h"


/* ----------
 * Backend states
 * ----------
 */
typedef enum BackendState
{
	STATE_UNDEFINED,
	STATE_IDLE,
	STATE_RUNNING,
	STATE_IDLEINTRANSACTION,
	STATE_FASTPATH,
	STATE_IDLEINTRANSACTION_ABORTED,
	STATE_DISABLED,
} BackendState;


/* ----------
 * Shared-memory data structures
 * ----------
 */

/*
 * PgBackendSSLStatus
 *
 * For each backend, we keep the SSL status in a separate struct, that
 * is only filled in if SSL is enabled.
 *
 * All char arrays must be null-terminated.
 */
typedef struct PgBackendSSLStatus
{
	/* Information about SSL connection */
	int			ssl_bits;
	char		ssl_version[NAMEDATALEN];
	char		ssl_cipher[NAMEDATALEN];
	char		ssl_client_dn[NAMEDATALEN];

	/*
	 * serial number is max "20 octets" per RFC 5280, so this size should be
	 * fine
	 */
	char		ssl_client_serial[NAMEDATALEN];

	char		ssl_issuer_dn[NAMEDATALEN];
} PgBackendSSLStatus;

/*
 * PgBackendGSSStatus
 *
 * For each backend, we keep the GSS status in a separate struct, that
 * is only filled in if GSS is enabled.
 *
 * All char arrays must be null-terminated.
 */
typedef struct PgBackendGSSStatus
{
	/* Information about GSSAPI connection */
	char		gss_princ[NAMEDATALEN]; /* GSSAPI Principal used to auth */
	bool		gss_auth;		/* If GSSAPI authentication was used */
	bool		gss_enc;		/* If encryption is being used */
	bool		gss_delegation; /* If credentials delegated */

} PgBackendGSSStatus;


/* ----------
 * PgBackendStatus
 *
 * Each live backend maintains a PgBackendStatus struct in shared memory
 * showing its current activity.  (The structs are allocated according to
 * ProcNumber, but that is not critical.)  Note that this is unrelated to the
 * cumulative stats system (i.e. pgstat.c et al).
 *
 * Each auxiliary process also maintains a PgBackendStatus struct in shared
 * memory.
 * ----------
 */
typedef struct PgBackendStatus
{
	/*
	 * To avoid locking overhead, we use the following protocol: a backend
	 * increments st_changecount before modifying its entry, and again after
	 * finishing a modification.  A would-be reader should note the value of
	 * st_changecount, copy the entry into private memory, then check
	 * st_changecount again.  If the value hasn't changed, and if it's even,
	 * the copy is valid; otherwise start over.  This makes updates cheap
	 * while reads are potentially expensive, but that's the tradeoff we want.
	 *
	 * The above protocol needs memory barriers to ensure that the apparent
	 * order of execution is as it desires.  Otherwise, for example, the CPU
	 * might rearrange the code so that st_changecount is incremented twice
	 * before the modification on a machine with weak memory ordering.  Hence,
	 * use the macros defined below for manipulating st_changecount, rather
	 * than touching it directly.
	 */
	int			st_changecount;

	/* The entry is valid iff st_procpid > 0, unused if st_procpid == 0 */
	int			st_procpid;

	/* Type of backends */
	BackendType st_backendType;

	/* Times when current backend, transaction, and activity started */
	TimestampTz st_proc_start_timestamp;
	TimestampTz st_xact_start_timestamp;
	TimestampTz st_activity_start_timestamp;
	TimestampTz st_state_start_timestamp;

	/* Database OID, owning user's OID, connection client address */
	Oid			st_databaseid;
	Oid			st_userid;
	SockAddr	st_clientaddr;
	char	   *st_clienthostname;	/* MUST be null-terminated */

	/* Information about SSL connection */
	bool		st_ssl;
	PgBackendSSLStatus *st_sslstatus;

	/* Information about GSSAPI connection */
	bool		st_gss;
	PgBackendGSSStatus *st_gssstatus;

	/* current state */
	BackendState st_state;

	/* application name; MUST be null-terminated */
	char	   *st_appname;

	/*
	 * Current command string; MUST be null-terminated. Note that this string
	 * possibly is truncated in the middle of a multi-byte character. As
	 * activity strings are stored more frequently than read, that allows to
	 * move the cost of correct truncation to the display side. Use
	 * pgstat_clip_activity() to truncate correctly.
	 */
	char	   *st_activity_raw;

	/*
	 * Command progress reporting.  Any command which wishes can advertise
	 * that it is running by setting st_progress_command,
	 * st_progress_command_target, and st_progress_param[].
	 * st_progress_command_target should be the OID of the relation which the
	 * command targets (we assume there's just one, as this is meant for
	 * utility commands), but the meaning of each element in the
	 * st_progress_param array is command-specific.
	 */
	ProgressCommandType st_progress_command;
	Oid			st_progress_command_target;
	int64		st_progress_param[PGSTAT_NUM_PROGRESS_PARAM];

	/* query identifier, optionally computed using post_parse_analyze_hook */
	uint64		st_query_id;
	/* POLAR: this backend index in backend array */
	int			backendid;

	/*
	 * POLAR: proxy infomations. Including whether using proxy, client raddr,
	 * session id, cancel key, and ssl infomation.
	 */
	bool		polar_proxy;
	SockAddr	polar_proxy_client_raddr;
	int			polar_proxy_session_id;
	int32		polar_proxy_cancel_key;
	bool		polar_proxy_ssl_in_use;
	char		polar_proxy_ssl_cipher_name[NAMEDATALEN];
	char		polar_proxy_ssl_version[NAMEDATALEN];

	/* POLAR: Native Pooler */
	int32		dispatcher_pid;
	int32		session_local_id;
	int32		last_backend_pid;
	int32		saved_guc_count;
	TimestampTz last_wait_start_timestamp;
	/* POLAR end */
} PgBackendStatus;


/*
 * Macros to load and store st_changecount with appropriate memory barriers.
 *
 * Use PGSTAT_BEGIN_WRITE_ACTIVITY() before, and PGSTAT_END_WRITE_ACTIVITY()
 * after, modifying the current process's PgBackendStatus data.  Note that,
 * since there is no mechanism for cleaning up st_changecount after an error,
 * THESE MACROS FORM A CRITICAL SECTION.  Any error between them will be
 * promoted to PANIC, causing a database restart to clean up shared memory!
 * Hence, keep the critical section as short and straight-line as possible.
 * Aside from being safer, that minimizes the window in which readers will
 * have to loop.
 *
 * Reader logic should follow this sketch:
 *
 *		for (;;)
 *		{
 *			int before_ct, after_ct;
 *
 *			pgstat_begin_read_activity(beentry, before_ct);
 *			... copy beentry data to local memory ...
 *			pgstat_end_read_activity(beentry, after_ct);
 *			if (pgstat_read_activity_complete(before_ct, after_ct))
 *				break;
 *			CHECK_FOR_INTERRUPTS();
 *		}
 *
 * For extra safety, we generally use volatile beentry pointers, although
 * the memory barriers should theoretically be sufficient.
 */
#define PGSTAT_BEGIN_WRITE_ACTIVITY(beentry) \
	do { \
		START_CRIT_SECTION(); \
		(beentry)->st_changecount++; \
		pg_write_barrier(); \
	} while (0)

#define PGSTAT_END_WRITE_ACTIVITY(beentry) \
	do { \
		pg_write_barrier(); \
		(beentry)->st_changecount++; \
		Assert(((beentry)->st_changecount & 1) == 0); \
		END_CRIT_SECTION(); \
	} while (0)

#define pgstat_begin_read_activity(beentry, before_changecount) \
	do { \
		(before_changecount) = (beentry)->st_changecount; \
		pg_read_barrier(); \
	} while (0)

#define pgstat_end_read_activity(beentry, after_changecount) \
	do { \
		pg_read_barrier(); \
		(after_changecount) = (beentry)->st_changecount; \
	} while (0)

#define pgstat_read_activity_complete(before_changecount, after_changecount) \
	((before_changecount) == (after_changecount) && \
	 ((before_changecount) & 1) == 0)


/* ----------
 * LocalPgBackendStatus
 *
 * When we build the backend status array, we use LocalPgBackendStatus to be
 * able to add new values to the struct when needed without adding new fields
 * to the shared memory. It contains the backend status as a first member.
 * ----------
 */
typedef struct LocalPgBackendStatus
{
	/*
	 * Local version of the backend status entry.
	 */
	PgBackendStatus backendStatus;

	/*
	 * The proc number.
	 */
	ProcNumber	proc_number;

	/*
	 * The backend ID the SQL functions show.  For a Native Pooler session
	 * running on a backend, that backend's ProcNumber, the one its temporary
	 * schema is named after; otherwise proc_number.  The xid fields below are
	 * the process's it names.
	 */
	ProcNumber	polar_beid;

	/*
	 * The xid of the current transaction if available, InvalidTransactionId
	 * if not.
	 */
	TransactionId backend_xid;

	/*
	 * The xmin of the current session if available, InvalidTransactionId if
	 * not.
	 */
	TransactionId backend_xmin;

	/*
	 * Number of cached subtransactions in the current session.
	 */
	int			backend_subxact_count;

	/*
	 * The number of subtransactions in the current session which exceeded the
	 * cached subtransaction limit.
	 */
	bool		backend_subxact_overflowed;
} LocalPgBackendStatus;


/* ----------
 * Total number of backends including auxiliary
 *
 * We reserve a slot for each possible PGPROC entry, including aux processes.
 * (But not including PGPROC entries reserved for prepared xacts; they are not
 * real processes.)
 * ----------
 */
#define NumBackendStatSlots_base (MaxBackends + NUM_AUXILIARY_PROCS)

/* POLAR: Native Pooler - add slots for sessions */
#define NumBackendStatSlots (NumBackendStatSlots_base + MaxPolarSessions)


/* ----------
 * GUC parameters
 * ----------
 */
extern PGDLLIMPORT bool pgstat_track_activities;
extern PGDLLIMPORT int pgstat_track_activity_query_size;


/* ----------
 * Other global variables
 * ----------
 */
extern PGDLLIMPORT PgBackendStatus *MyBEEntry;
extern PGDLLIMPORT PgBackendStatus *BackendStatusArray;


/* ----------
 * Functions called from postmaster
 * ----------
 */
extern Size BackendStatusShmemSize(void);
extern void CreateSharedBackendStatus(void);


/* ----------
 * Functions called from backends
 * ----------
 */

/* Initialization functions */
extern void pgstat_beinit(void);
extern void pgstat_bestart(void);
extern void polar_pgstat_beshutdown(int id);	/* POLAR: Native Pooler */
extern void polar_pgstat_report_session_backend(void);
extern int	polar_pgstat_get_backend_pid(PgBackendStatus *beentry);
extern struct Bitmapset *polar_pgstat_get_db_sessions(Oid databaseId);
extern bool polar_pgstat_session_in_db(int id, Oid databaseId);
extern bool polar_pgstat_is_hidden_backend(PgBackendStatus *beentry);

extern void pgstat_clear_backend_activity_snapshot(void);

/* Activity reporting functions */
extern void pgstat_report_activity(BackendState state, const char *cmd_str);
extern void pgstat_report_query_id(uint64 query_id, bool force);
extern void pgstat_report_tempfile(size_t filesize);
extern void pgstat_report_appname(const char *appname);
extern void pgstat_report_xact_timestamp(TimestampTz tstamp);
extern const char *pgstat_get_backend_current_activity(int pid, bool checkUser);
extern const char *pgstat_get_crashed_backend_activity(int pid, char *buffer,
													   int buflen);
extern uint64 pgstat_get_my_query_id(void);


/* ----------
 * Support functions for the SQL-callable functions to
 * generate the pgstat* views.
 * ----------
 */
extern int	pgstat_fetch_stat_numbackends(void);
extern PgBackendStatus *pgstat_get_beentry_by_proc_number(ProcNumber procNumber);
extern LocalPgBackendStatus *pgstat_get_local_beentry_by_proc_number(ProcNumber procNumber);
extern LocalPgBackendStatus *pgstat_get_local_beentry_by_index(int idx);
extern char *pgstat_clip_activity(const char *raw_activity);

/* ----------
 * POLAR: Support functions for the proxy
 *
 * NOTE: three are 3 ids: pid, session id, proxy session id.
 *	Pid is the processs id, which is from OS
 *	Session id is the id identifies a session, which shows up in all kinds of views
 *	Proxy session id, is the session id used in proxy.
 *	A Native Pooler session shows its own session id as its pid instead of
 *	the pid of the backend running it.
 *
 * So, session id can be a pid or a proxy session id depends on the display method.
 *
 * SID/sid is the abbreviation of session id.
 * ----------
 */
#define POLAR_BASE_PROXY_SID		10000000
#define POLAR_IS_PID(pid)			((pid) > 0 && (pid) < POLAR_BASE_PROXY_SID)
/* Native Pooler session ids share the range; they are never proxy sids */
#define POLAR_IS_PROXY_SID(pid)		((pid) > POLAR_BASE_PROXY_SID && !polar_is_session_id(pid))
#define POLAR_IS_VALID_SID(pid)		(POLAR_IS_PID(pid) || POLAR_IS_PROXY_SID(pid))

typedef enum polar_session_id_display_enum
{
	POLAR_SID_DISPLAY_PROXY,
	POLAR_SID_DISPLAY_FORCE_PROXY,
	POLAR_SID_DISPLAY_LOCAL
} polar_session_id_display_enum;

extern int	polar_proxy_get_pid(int proxy_sid, int32 cancel_key, bool auth_cancel_key);
extern int	polar_proxy_get_sid(int real_pid, int32 *cancel_key);
extern int	polar_get_session_id(int sid);
extern int	polar_get_session_id_by_beentry(PgBackendStatus *beentry);
extern void polar_proxy_set_sid(int proxy_sid, PgBackendStatus *lbeentry);
extern void polar_proxy_set_cancel_key(int32 cancel_key, PgBackendStatus *lbeentry);

/* ----------
 * PolarStat_Proxy
 *
 * Stats for proxy, including reason and count.
 * ----------
 */
/* Global stats for proxy, not atomic variables but that's fine */
typedef struct PolarStat_Proxy
{
	uint64		proxy_total;	/* Total count of SQL */
	uint64		proxy_splittable;	/* Total count of splittable SQL */
	uint64		proxy_disablesplit; /* Total count of disablesplit SQL */
	uint64		proxy_unflushed_wal;	/* Total count of SQL statements with
										 * unflushed WAL during RFQ */
	uint64		proxy_unsplittable; /* Total count of unsplittable SQL */
	uint64		proxy_error;	/* Total count of unsplittable for error SQL */
	uint64		proxy_lock;		/* Total count of unsplittable for lock SQL */
	uint64		proxy_combocid; /* Total count of unsplittable for combocid
								 * SQL */
	uint64		proxy_createenum;	/* Total count of unsplittable for create
									 * enum SQL */
	uint64		proxy_autoxact; /* Total count of unsplittable for autoxact
								 * SQL */
	uint64		proxy_implicit; /* Total count of proxy implicit xact SQL */
	uint64		proxy_readbeforewrite;	/* Total count of proxy
										 * readbeforewrite SQL */
	uint64		proxy_readafterwrite;	/* Total count of proxy readafterwrite
										 * SQL */
} PolarStat_Proxy;

/* proxy stats */
extern PolarStat_Proxy *polar_stat_proxy;
extern bool polar_stat_need_update_proxy_info;
#define polar_stat_update_proxy_info(variable) \
{if (polar_stat_need_update_proxy_info) {(variable)++;}}

/* GUCs */
extern PGDLLIMPORT bool polar_enable_debug_proxy;
extern PGDLLIMPORT int polar_session_id_display_method;

/* GUC hooks */
extern void polar_assign_virtual_pid(const int newval, void *extra);
extern void polar_assign_cancel_key(const int newval, void *extra);

/*
 * LogIndex applier stats — written by startup process (single writer,
 * plain stores every record/stall), read by SQL function for monitoring.
 * No atomics needed.
 */
typedef struct PolarStat_LogindexApplier
{
	uint64		records_parsed; /* total WAL records parsed */
	uint64		stall_spins;	/* spin iterations in mini_trans_end() waiting
								 * for backends */
	uint64		stall_records;	/* records that hit backend contention (spins
								 * > 1) */
} PolarStat_LogindexApplier;

extern PolarStat_LogindexApplier *polar_stat_logindex_applier;

typedef enum PolarProxyLsnWaitOutcome
{
	POLAR_PROXY_LSN_WAIT_COMPLETED,
	POLAR_PROXY_LSN_WAIT_STRICT_TIMEOUT,
	POLAR_PROXY_LSN_WAIT_BEST_EFFORT_TIMEOUT,
	POLAR_PROXY_LSN_WAIT_INTERRUPTED
} PolarProxyLsnWaitOutcome;

/*
 * List of proxy LSN metrics.  This list is used in multiple places,
 * so defining it via macros seems reasonable for synchronization.
 */
#define GEN_POLAR_PROXY_LSN_METRICS						\
	POLAR_PROXY_LSN_METRIC(calls_total)				\
	POLAR_PROXY_LSN_METRIC(ready_immediately_total)	\
	POLAR_PROXY_LSN_METRIC(waited_total)				\
	POLAR_PROXY_LSN_METRIC(completed_after_wait_total)\
	POLAR_PROXY_LSN_METRIC(strict_timeout_total)		\
	POLAR_PROXY_LSN_METRIC(best_effort_timeout_total)	\
	POLAR_PROXY_LSN_METRIC(interrupted_total)			\
	POLAR_PROXY_LSN_METRIC(waiters_current)			\
	POLAR_PROXY_LSN_METRIC(sleep_loops_total)			\
	POLAR_PROXY_LSN_METRIC(requested_sleep_us_total)	\
	POLAR_PROXY_LSN_METRIC(actual_wait_us_total)		\
	POLAR_PROXY_LSN_METRIC(initial_gap_bytes_total)	\
														\
	/* Actual wait-time histogram. */					\
	POLAR_PROXY_LSN_METRIC(wait_us_le_100)			\
	POLAR_PROXY_LSN_METRIC(wait_us_100_1ms)			\
	POLAR_PROXY_LSN_METRIC(wait_us_1_2ms)				\
	POLAR_PROXY_LSN_METRIC(wait_us_2_5ms)				\
	POLAR_PROXY_LSN_METRIC(wait_us_5_10ms)			\
	POLAR_PROXY_LSN_METRIC(wait_us_10_50ms)			\
	POLAR_PROXY_LSN_METRIC(wait_us_50_100ms)			\
	POLAR_PROXY_LSN_METRIC(wait_us_100ms_1s)			\
	POLAR_PROXY_LSN_METRIC(wait_us_gt_1s)				\
														\
	/* Initial replay-LSN gap histogram. */				\
	POLAR_PROXY_LSN_METRIC(gap_bytes_le_4kb)			\
	POLAR_PROXY_LSN_METRIC(gap_bytes_4_64kb)			\
	POLAR_PROXY_LSN_METRIC(gap_bytes_64kb_1mb)		\
	POLAR_PROXY_LSN_METRIC(gap_bytes_1_8mb)			\
	POLAR_PROXY_LSN_METRIC(gap_bytes_gt_8mb)			\

/*
 * Cumulative proxy replay-wait statistics.  Writers update cache-line
 * separated per-backend copies; readers aggregate them.
 *
 * This struct should be treatable as u64[].
 */
typedef struct PolarProxyLsnWaitStats
{
#define POLAR_PROXY_LSN_METRIC(name) uint64 name;
	GEN_POLAR_PROXY_LSN_METRICS
#undef POLAR_PROXY_LSN_METRIC
} PolarProxyLsnWaitStats;

extern void polar_pgstat_report_proxy_lsn_wait_ready(uint64 initial_gap_bytes);
extern void polar_pgstat_report_proxy_lsn_wait_start(uint64 initial_gap_bytes);
extern void polar_pgstat_report_proxy_lsn_wait_end(PolarProxyLsnWaitOutcome outcome,
												   uint64 sleep_loops,
												   uint64 requested_sleep_us,
												   uint64 actual_wait_us);
extern void polar_pgstat_get_proxy_lsn_wait_stats(PolarProxyLsnWaitStats *out);

/* POLAR: combined node metrics for external monitoring (e.g. ProxySQL) */
typedef struct PolarNodeMetrics
{
	/* DB-PSI: per-domain stall counts (denominator = active_backends) */
	int			active_backends;	/* STATE_RUNNING client backends */
	int			wait_io_read;	/* data/buf file reads, prefetch (offloadable) */
	int			wait_io_write;	/* data/WAL writes, syncs, extends (fixed) */
	int			wait_lock;		/* PG_WAIT_LOCK + PG_WAIT_LWLOCK */
	int			wait_other;		/* BufferPin + IPC + everything else */
	/* LogIndex applier (zeros on primary) */
	int64		applier_records_parsed;
	int64		applier_stall_spins;
	int64		applier_stall_records;
	/* OS-level CPU metrics (cgroup v2 + sysconf) */
	int			num_cpus;		/* online CPUs (sysconf, cached) */
	int64		cpu_usage_usec; /* cgroup cpu.stat usage_usec (-1 if
								 * unavailable) */
	float8		cpu_psi_some_avg10; /* cgroup cpu.pressure some avg10 (-1.0 if
									 * unavailable) */
} PolarNodeMetrics;

extern void polar_pgstat_get_node_metrics(PolarNodeMetrics *out);

#endif							/* BACKEND_STATUS_H */
