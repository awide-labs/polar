/* ----------
 * backend_status.c
 *	  Backend status reporting infrastructure.
 *
 * Portions Copyright (c) 2024, Alibaba Group Holding Limited
 * Copyright (c) 2001-2024, PostgreSQL Global Development Group
 *
 *
 * IDENTIFICATION
 *	  src/backend/utils/activity/backend_status.c
 * ----------
 */
#include "postgres.h"

#include <unistd.h>

#include "access/xact.h"
#include "libpq/libpq-be.h"
#include "miscadmin.h"
#include "pg_trace.h"
#include "pgstat.h"
#include "port/atomics.h"		/* for memory barriers */
#include "storage/ipc.h"
#include "storage/proc.h"		/* for MyProc */
#include "storage/procarray.h"	/* for BackendPidGetProc */
#include "storage/sinvaladt.h"
#include "storage/spin.h"
#include "utils/ascii.h"
#include "utils/guc.h"			/* for application_name */
#include "utils/memutils.h"
#include "utils/wait_event.h"	/* for PG_WAIT_IO etc. */

/* POLAR */
#include "access/parallel.h"
#include "access/xlog.h"
#include "tcop/tcopprot.h"

/* POLAR: Native Pooler */
#include "nodes/bitmapset.h"
#include "postmaster/polar_dispatcher.h"
#include "storage/polar_session_context.h"

/* ----------
 * GUC parameters
 * ----------
 */
bool		pgstat_track_activities = false;
int			pgstat_track_activity_query_size = 1024;

/* POLAR */
/* GUCs for proxy */
bool		polar_enable_debug_proxy;
int			polar_session_id_display_method;

/* stats for proxy */
PolarStat_Proxy *polar_stat_proxy = NULL;
bool		polar_stat_need_update_proxy_info;

/* POLAR: stats for logindex applier (startup process writes, SQL reads) */
PolarStat_LogindexApplier *polar_stat_logindex_applier = NULL;

typedef struct PolarProxyLsnWaitStatsData
{
	slock_t		mutex;
	PolarProxyLsnWaitStats stats;
} PolarProxyLsnWaitStatsData;

typedef union PolarProxyLsnWaitStatsSlot
{
	PolarProxyLsnWaitStatsData data;
#ifdef pg_attribute_aligned
				pg_attribute_aligned(PG_CACHE_LINE_SIZE)
#endif
	char		padding[CACHELINEALIGN(sizeof(PolarProxyLsnWaitStatsData))];
} PolarProxyLsnWaitStatsSlot;

StaticAssertDecl(sizeof(PolarProxyLsnWaitStatsSlot) % PG_CACHE_LINE_SIZE == 0,
				 "proxy LSN wait stat slots must be cache-line separated");

static PolarProxyLsnWaitStatsSlot *polar_proxy_lsn_wait_stats = NULL;

/* exposed so that backend_progress.c can access it */
PgBackendStatus *MyBEEntry = NULL;


PgBackendStatus *BackendStatusArray = NULL;

static char *BackendAppnameBuffer = NULL;
static char *BackendClientHostnameBuffer = NULL;
static char *BackendActivityBuffer = NULL;
static Size BackendActivityBufferSize = 0;
#ifdef USE_SSL
static PgBackendSSLStatus *BackendSslStatusBuffer = NULL;
#endif
#ifdef ENABLE_GSS
static PgBackendGSSStatus *BackendGssStatusBuffer = NULL;
#endif


/* Status for backends including auxiliary */
static LocalPgBackendStatus *localBackendStatusTable = NULL;

/* Total number of backends including auxiliary */
static int	localNumBackends = 0;

static MemoryContext backendStatusSnapContext;


static void pgstat_beshutdown_hook(int code, Datum arg);
static void pgstat_read_current_status(void);
static void pgstat_setup_backend_status_context(void);


/*
 * Report shared-memory space needed by CreateSharedBackendStatus.
 */
Size
BackendStatusShmemSize(void)
{
	Size		size;

	/* BackendStatusArray: */
	size = mul_size(sizeof(PgBackendStatus), NumBackendStatSlots);
	/* BackendAppnameBuffer: */
	size = add_size(size,
					mul_size(NAMEDATALEN, NumBackendStatSlots));
	/* BackendClientHostnameBuffer: */
	size = add_size(size,
					mul_size(NAMEDATALEN, NumBackendStatSlots));
	/* BackendActivityBuffer: */
	size = add_size(size,
					mul_size(pgstat_track_activity_query_size, NumBackendStatSlots));
#ifdef USE_SSL
	/* BackendSslStatusBuffer: */
	size = add_size(size,
					mul_size(sizeof(PgBackendSSLStatus), NumBackendStatSlots));
#endif
#ifdef ENABLE_GSS
	/* BackendGssStatusBuffer: */
	size = add_size(size,
					mul_size(sizeof(PgBackendGSSStatus), NumBackendStatSlots));
#endif
	size = add_size(size, sizeof(PolarStat_Proxy));
	size = add_size(size, sizeof(PolarStat_LogindexApplier));
	size = add_size(size,
					mul_size(sizeof(PolarProxyLsnWaitStatsSlot), MaxBackends));
	return size;
}

/*
 * Initialize the shared status array and several string buffers
 * during postmaster startup.
 */
void
CreateSharedBackendStatus(void)
{
	Size		size;
	bool		found;
	int			i;
	char	   *buffer;

	/* Create or attach to the shared array */
	size = mul_size(sizeof(PgBackendStatus), NumBackendStatSlots);
	BackendStatusArray = (PgBackendStatus *)
		ShmemInitStruct("Backend Status Array", size, &found);

	if (!found)
	{
		/*
		 * We're the first - initialize.
		 */
		MemSet(BackendStatusArray, 0, size);
	}

	/* Create or attach to the shared appname buffer */
	size = mul_size(NAMEDATALEN, NumBackendStatSlots);
	BackendAppnameBuffer = (char *)
		ShmemInitStruct("Backend Application Name Buffer", size, &found);

	if (!found)
	{
		MemSet(BackendAppnameBuffer, 0, size);

		/* Initialize st_appname pointers. */
		buffer = BackendAppnameBuffer;
		for (i = 0; i < NumBackendStatSlots; i++)
		{
			BackendStatusArray[i].st_appname = buffer;
			buffer += NAMEDATALEN;
		}
	}

	/* Create or attach to the shared client hostname buffer */
	size = mul_size(NAMEDATALEN, NumBackendStatSlots);
	BackendClientHostnameBuffer = (char *)
		ShmemInitStruct("Backend Client Host Name Buffer", size, &found);

	if (!found)
	{
		MemSet(BackendClientHostnameBuffer, 0, size);

		/* Initialize st_clienthostname pointers. */
		buffer = BackendClientHostnameBuffer;
		for (i = 0; i < NumBackendStatSlots; i++)
		{
			BackendStatusArray[i].st_clienthostname = buffer;
			buffer += NAMEDATALEN;
		}
	}

	/* Create or attach to the shared activity buffer */
	BackendActivityBufferSize = mul_size(pgstat_track_activity_query_size,
										 NumBackendStatSlots);
	BackendActivityBuffer = (char *)
		ShmemInitStruct("Backend Activity Buffer",
						BackendActivityBufferSize,
						&found);

	if (!found)
	{
		MemSet(BackendActivityBuffer, 0, BackendActivityBufferSize);

		/* Initialize st_activity pointers. */
		buffer = BackendActivityBuffer;
		for (i = 0; i < NumBackendStatSlots; i++)
		{
			BackendStatusArray[i].st_activity_raw = buffer;
			buffer += pgstat_track_activity_query_size;
		}
	}

#ifdef USE_SSL
	/* Create or attach to the shared SSL status buffer */
	size = mul_size(sizeof(PgBackendSSLStatus), NumBackendStatSlots);
	BackendSslStatusBuffer = (PgBackendSSLStatus *)
		ShmemInitStruct("Backend SSL Status Buffer", size, &found);

	if (!found)
	{
		PgBackendSSLStatus *ptr;

		MemSet(BackendSslStatusBuffer, 0, size);

		/* Initialize st_sslstatus pointers. */
		ptr = BackendSslStatusBuffer;
		for (i = 0; i < NumBackendStatSlots; i++)
		{
			BackendStatusArray[i].st_sslstatus = ptr;
			ptr++;
		}
	}
#endif

#ifdef ENABLE_GSS
	/* Create or attach to the shared GSSAPI status buffer */
	size = mul_size(sizeof(PgBackendGSSStatus), NumBackendStatSlots);
	BackendGssStatusBuffer = (PgBackendGSSStatus *)
		ShmemInitStruct("Backend GSS Status Buffer", size, &found);

	if (!found)
	{
		PgBackendGSSStatus *ptr;

		MemSet(BackendGssStatusBuffer, 0, size);

		/* Initialize st_gssstatus pointers. */
		ptr = BackendGssStatusBuffer;
		for (i = 0; i < NumBackendStatSlots; i++)
		{
			BackendStatusArray[i].st_gssstatus = ptr;
			ptr++;
		}
	}
#endif

	/* Create or attach to the shared Proxy Stats buffer */
	size = sizeof(PolarStat_Proxy);
	polar_stat_proxy = (PolarStat_Proxy *)
		ShmemInitStruct("Proxy Stats Buffer", size, &found);

	if (!found)
		MemSet(polar_stat_proxy, 0, size);

	/* POLAR: logindex applier stats (written by startup process, read by SQL) */
	size = sizeof(PolarStat_LogindexApplier);
	polar_stat_logindex_applier = (PolarStat_LogindexApplier *)
		ShmemInitStruct("LogIndex Applier Stats Buffer", size, &found);

	if (!found)
		MemSet(polar_stat_logindex_applier, 0, size);

	size = mul_size(sizeof(PolarProxyLsnWaitStatsSlot), MaxBackends);
	polar_proxy_lsn_wait_stats = (PolarProxyLsnWaitStatsSlot *)
		ShmemInitStruct("Proxy LSN Wait Stats Buffer", size, &found);

	if (!found)
	{
		MemSet(polar_proxy_lsn_wait_stats, 0, size);
		for (i = 0; i < MaxBackends; i++)
			SpinLockInit(&polar_proxy_lsn_wait_stats[i].data.mutex);
	}
}

/*
 * Initialize pgstats backend activity state, and set up our on-proc-exit
 * hook.  Called from InitPostgres and AuxiliaryProcessMain.  MyProcNumber must
 * be set, but we must not have started any transaction yet (since the exit
 * hook must run after the last transaction exit).
 *
 * NOTE: MyDatabaseId isn't set yet; so the shutdown hook has to be careful.
 */
void
pgstat_beinit(void)
{
	/* Initialize MyBEEntry */
	Assert(MyProcNumber != INVALID_PROC_NUMBER);
	Assert(MyProcNumber >= 0 && MyProcNumber < NumBackendStatSlots);
	MyBEEntry = &BackendStatusArray[MyProcNumber];

	/* Set up a process-exit hook to clean up */
	on_shmem_exit(pgstat_beshutdown_hook, 0);
}


/* ----------
 * pgstat_bestart() -
 *
 *	Initialize this backend's entry in the PgBackendStatus array.
 *	Called from InitPostgres.
 *
 *	Apart from auxiliary processes, MyDatabaseId, session userid, and
 *	application_name must already be set (hence, this cannot be combined
 *	with pgstat_beinit).  Note also that we must be inside a transaction
 *	if this isn't an aux process, as we may need to do encoding conversion
 *	on some strings.
 *----------
 */
void
pgstat_bestart(void)
{
	volatile PgBackendStatus *vbeentry = MyBEEntry;
	PgBackendStatus lbeentry;
#ifdef USE_SSL
	PgBackendSSLStatus lsslstatus;
#endif
#ifdef ENABLE_GSS
	PgBackendGSSStatus lgssstatus;
#endif

	/* POLAR: Native Pooler - use session's backend status entry */
	Port	   *current_port = MyProcPort;

	if (IS_POLAR_SESSION_SHARED())
	{
		vbeentry->session_local_id = -1;
		vbeentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		current_port = polar_session_info()->client_port;
		vbeentry->session_local_id = polar_session()->id;
		vbeentry->dispatcher_pid = polar_dispatcher_proc[polar_my_dispatcher_id].pid;
	}
#define MyProcPort current_port
	/* POLAR end */

	/* pgstats state must be initialized from pgstat_beinit() */
	Assert(vbeentry != NULL);

	/*
	 * To minimize the time spent modifying the PgBackendStatus entry, and
	 * avoid risk of errors inside the critical section, we first copy the
	 * shared-memory struct to a local variable, then modify the data in the
	 * local variable, then copy the local variable back to shared memory.
	 * Only the last step has to be inside the critical section.
	 *
	 * Most of the data we copy from shared memory is just going to be
	 * overwritten, but the struct's not so large that it's worth the
	 * maintenance hassle to copy only the needful fields.
	 */
	memcpy(&lbeentry,
		   unvolatize(PgBackendStatus *, vbeentry),
		   sizeof(PgBackendStatus));

	/* A pooled backend that used this slot before may have hidden it */
	if (!IS_POLAR_SESSION_SHARED())
		lbeentry.session_local_id = 0;

	/* These structs can just start from zeroes each time, though */
#ifdef USE_SSL
	memset(&lsslstatus, 0, sizeof(lsslstatus));
#endif
#ifdef ENABLE_GSS
	memset(&lgssstatus, 0, sizeof(lgssstatus));
#endif

	/*
	 * Now fill in all the fields of lbeentry, except for strings that are
	 * out-of-line data.  Those have to be handled separately, below.
	 */
	lbeentry.st_procpid = MySessionPid;
	lbeentry.st_backendType = MyBackendType;
	lbeentry.st_proc_start_timestamp = MyStartTimestamp;
	lbeentry.st_activity_start_timestamp = 0;
	lbeentry.st_state_start_timestamp = 0;
	lbeentry.st_xact_start_timestamp = 0;
	lbeentry.st_databaseid = MyDatabaseId;

	/* We have userid for client-backends, wal-sender and bgworker processes */
	if (lbeentry.st_backendType == B_BACKEND
		|| lbeentry.st_backendType == B_WAL_SENDER
		|| lbeentry.st_backendType == B_BG_WORKER)
		lbeentry.st_userid = GetSessionUserId();
	else
		lbeentry.st_userid = InvalidOid;

	/*
	 * We may not have a MyProcPort (eg, if this is the autovacuum process).
	 * If so, use all-zeroes client address, which is dealt with specially in
	 * pg_stat_get_backend_client_addr and pg_stat_get_backend_client_port.
	 */
	if (MyProcPort)
		memcpy(&lbeentry.st_clientaddr, &MyProcPort->raddr,
			   sizeof(lbeentry.st_clientaddr));
	else
		MemSet(&lbeentry.st_clientaddr, 0, sizeof(lbeentry.st_clientaddr));

	/* POLAR */
	if (MyProcPort && MyProcPort->polar_proxy)
	{
		lbeentry.polar_proxy = true;
		lbeentry.polar_proxy_client_raddr = MyProcPort->polar_proxy_client_raddr;
		lbeentry.polar_proxy_session_id = 0;
		lbeentry.polar_proxy_cancel_key = 0;

		if (MyProcPort->polar_proxy_session_id != 0)
		{
			polar_proxy_set_sid(MyProcPort->polar_proxy_session_id, &lbeentry);
			polar_proxy_set_cancel_key(MyProcPort->polar_proxy_cancel_key, &lbeentry);
		}
		else if (polar_is_primary())
		{
			lbeentry.polar_proxy_session_id = MyProcPid + POLAR_BASE_PROXY_SID;
			lbeentry.polar_proxy_cancel_key = MyCancelKey;
		}
		else
		{
			lbeentry.polar_proxy_session_id = 0;
			lbeentry.polar_proxy_cancel_key = 0;
		}
	}
	else
	{
		lbeentry.polar_proxy = false;
		memset(&lbeentry.polar_proxy_client_raddr, 0, sizeof(SockAddr));
		lbeentry.polar_proxy_session_id = 0;
		lbeentry.polar_proxy_cancel_key = 0;
	}
	/* POLAR end */

#ifdef USE_SSL
	if (MyProcPort && MyProcPort->ssl_in_use)
	{
		lbeentry.st_ssl = true;
		lsslstatus.ssl_bits = be_tls_get_cipher_bits(MyProcPort);
		strlcpy(lsslstatus.ssl_version, be_tls_get_version(MyProcPort), NAMEDATALEN);
		strlcpy(lsslstatus.ssl_cipher, be_tls_get_cipher(MyProcPort), NAMEDATALEN);
		be_tls_get_peer_subject_name(MyProcPort, lsslstatus.ssl_client_dn, NAMEDATALEN);
		be_tls_get_peer_serial(MyProcPort, lsslstatus.ssl_client_serial, NAMEDATALEN);
		be_tls_get_peer_issuer_name(MyProcPort, lsslstatus.ssl_issuer_dn, NAMEDATALEN);
	}
	else
	{
		lbeentry.st_ssl = false;
	}
#else
	lbeentry.st_ssl = false;
#endif

#ifdef ENABLE_GSS
	if (MyProcPort && MyProcPort->gss != NULL)
	{
		const char *princ = be_gssapi_get_princ(MyProcPort);

		lbeentry.st_gss = true;
		lgssstatus.gss_auth = be_gssapi_get_auth(MyProcPort);
		lgssstatus.gss_enc = be_gssapi_get_enc(MyProcPort);
		lgssstatus.gss_delegation = be_gssapi_get_delegation(MyProcPort);
		if (princ)
			strlcpy(lgssstatus.gss_princ, princ, NAMEDATALEN);
	}
	else
	{
		lbeentry.st_gss = false;
	}
#else
	lbeentry.st_gss = false;
#endif

	lbeentry.st_state = STATE_UNDEFINED;
	lbeentry.st_progress_command = PROGRESS_COMMAND_INVALID;
	lbeentry.st_progress_command_target = InvalidOid;
	lbeentry.st_query_id = UINT64CONST(0);

	/*
	 * we don't zero st_progress_param here to save cycles; nobody should
	 * examine it until st_progress_command has been set to something other
	 * than PROGRESS_COMMAND_INVALID
	 */

	/*
	 * We're ready to enter the critical section that fills the shared-memory
	 * status entry.  We follow the protocol of bumping st_changecount before
	 * and after; and make sure it's even afterwards.  We use a volatile
	 * pointer here to ensure the compiler doesn't try to get cute.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(vbeentry);

	/* make sure we'll memcpy the same st_changecount back */
	lbeentry.st_changecount = vbeentry->st_changecount;

	memcpy(unvolatize(PgBackendStatus *, vbeentry),
		   &lbeentry,
		   sizeof(PgBackendStatus));

	/*
	 * We can write the out-of-line strings and structs using the pointers
	 * that are in lbeentry; this saves some de-volatilizing messiness.
	 */
	lbeentry.st_appname[0] = '\0';
	if (MyProcPort && MyProcPort->remote_hostname)
		strlcpy(lbeentry.st_clienthostname, MyProcPort->remote_hostname,
				NAMEDATALEN);
	else
		lbeentry.st_clienthostname[0] = '\0';
	lbeentry.st_activity_raw[0] = '\0';
	/* Also make sure the last byte in each string area is always 0 */
	lbeentry.st_appname[NAMEDATALEN - 1] = '\0';
	lbeentry.st_clienthostname[NAMEDATALEN - 1] = '\0';
	lbeentry.st_activity_raw[pgstat_track_activity_query_size - 1] = '\0';

#ifdef USE_SSL
	memcpy(lbeentry.st_sslstatus, &lsslstatus, sizeof(PgBackendSSLStatus));
#endif
#ifdef ENABLE_GSS
	memcpy(lbeentry.st_gssstatus, &lgssstatus, sizeof(PgBackendGSSStatus));
#endif

	PGSTAT_END_WRITE_ACTIVITY(vbeentry);

	/* Update app name to current GUC setting */
	if (application_name)
		pgstat_report_appname(application_name);

#undef MyProcPort				/* POLAR: Native Pooler */
}

/*
 * Clear out our entry in the PgBackendStatus array.
 */
static void
pgstat_beshutdown_hook(int code, Datum arg)
{
	volatile PgBackendStatus *beentry = MyBEEntry;

	/*
	 * Use session's backend status entry.  Cleared before ProcKill, so
	 * CountOtherDBBackends() loses the session here; it stays bound to this
	 * backend, and its client is closed after the exit.
	 */
	if (IS_POLAR_SESSION_SHARED())
		beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];

	/*
	 * Clear my status entry, following the protocol of bumping st_changecount
	 * before and after.  We use a volatile pointer here to ensure the
	 * compiler doesn't try to get cute.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);

	beentry->st_procpid = 0;	/* mark invalid */

	PGSTAT_END_WRITE_ACTIVITY(beentry);

	/* so that functions can check if backend_status.c is up via MyBEEntry */
	MyBEEntry = NULL;
}

/*
 * Shutdown backend status for a specific session slot.  Called under the
 * session's spinlock.
 */
void
polar_pgstat_beshutdown(int id)
{
	volatile PgBackendStatus *beentry = &BackendStatusArray[id + NumBackendStatSlots_base];

	/*
	 * Clear the status entry, following the protocol of bumping
	 * st_changecount before and after.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
	beentry->st_procpid = 0;	/* mark invalid */
	beentry->session_local_id = 0;
	beentry->last_backend_pid = 0;
	beentry->dispatcher_pid = 0;
	beentry->saved_guc_count = 0;
	PGSTAT_END_WRITE_ACTIVITY(beentry);
}

/*
 * The current session, started on another backend, has moved to this one.
 * This backend's own entry is hidden, as pgstat_bestart() does for a new
 * session; the session's keeps its pid.
 */
void
polar_pgstat_report_session_backend(void)
{
	volatile PgBackendStatus *beentry = MyBEEntry;

	Assert(IS_POLAR_SESSION_SHARED());

	if (beentry->session_local_id >= 0)
	{
		PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
		beentry->session_local_id = -1;
		PGSTAT_END_WRITE_ACTIVITY(beentry);
	}

	beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];

	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
	beentry->last_backend_pid = MyProcPid;
	PGSTAT_END_WRITE_ACTIVITY(beentry);
}

/*
 * The pid of the process an entry describes: for a shared session the backend
 * running it, or 0 while it runs on none.
 */
int
polar_pgstat_get_backend_pid(PgBackendStatus *beentry)
{
	if (polar_is_session_id(beentry->st_procpid))
		return polar_get_session_backend_pid(beentry->st_procpid);
	return beentry->st_procpid;
}

/* The session in slot id and its database */
static void
polar_pgstat_read_session(int id, int *pid, Oid *dbid)
{
	volatile PgBackendStatus *beentry =
		&BackendStatusArray[id + NumBackendStatSlots_base];

	for (;;)
	{
		int			before_changecount;
		int			after_changecount;

		pgstat_begin_read_activity(beentry, before_changecount);
		*pid = beentry->st_procpid;
		*dbid = beentry->st_databaseid;
		pgstat_end_read_activity(beentry, after_changecount);

		if (pgstat_read_activity_complete(before_changecount,
										  after_changecount))
			break;

		CHECK_FOR_INTERRUPTS();
	}
}

/*
 * The slot ids of the sessions in a database, other than the caller's.  A
 * session keeps its slot while it runs on no backend.
 */
Bitmapset *
polar_pgstat_get_db_sessions(Oid databaseId)
{
	Bitmapset  *result = NULL;
	int			id;

	for (id = 0; id < MaxPolarSessions; id++)
	{
		int			pid;
		Oid			dbid;

		polar_pgstat_read_session(id, &pid, &dbid);
		if (pid != 0 && pid != MySessionPid && dbid == databaseId)
			result = bms_add_member(result, id);
	}

	return result;
}

/* Whether slot id still holds a session in the database */
bool
polar_pgstat_session_in_db(int id, Oid databaseId)
{
	int			pid;
	Oid			dbid;

	polar_pgstat_read_session(id, &pid, &dbid);
	return pid != 0 && dbid == databaseId;
}

/*
 * Discard any data collected in the current transaction.  Any subsequent
 * request will cause new snapshots to be read.
 *
 * This is also invoked during transaction commit or abort to discard the
 * no-longer-wanted snapshot.
 */
void
pgstat_clear_backend_activity_snapshot(void)
{
	/* Release memory, if any was allocated */
	if (backendStatusSnapContext)
	{
		MemoryContextDelete(backendStatusSnapContext);
		backendStatusSnapContext = NULL;
	}

	/* Reset variables */
	localBackendStatusTable = NULL;
	localNumBackends = 0;
}

static void
pgstat_setup_backend_status_context(void)
{
	if (!backendStatusSnapContext)
		backendStatusSnapContext = AllocSetContextCreate(TopMemoryContext,
														 "Backend Status Snapshot",
														 ALLOCSET_SMALL_SIZES);
}


/* ----------
 * pgstat_report_activity() -
 *
 *	Called from tcop/postgres.c to report what the backend is actually doing
 *	(but note cmd_str can be NULL for certain cases).
 *
 * All updates of the status entry follow the protocol of bumping
 * st_changecount before and after.  We use a volatile pointer here to
 * ensure the compiler doesn't try to get cute.
 * ----------
 */
void
pgstat_report_activity(BackendState state, const char *cmd_str)
{
	volatile PgBackendStatus *beentry = MyBEEntry;
	TimestampTz start_timestamp;
	TimestampTz current_timestamp;
	TimestampTz last_wait_start_timestamp = 0;
	int			len = 0;
	int			saved_guc_count = 0;

	if (IS_POLAR_SESSION_SHARED())
	{
		beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		saved_guc_count = polar_session_info()->saved_guc_count;
		last_wait_start_timestamp = polar_session()->last_wait_start_timestamp;
	}

	TRACE_POSTGRESQL_STATEMENT_STATUS(cmd_str);

	if (!beentry)
		return;

	if (!pgstat_track_activities)
	{
		if (beentry->st_state != STATE_DISABLED)
		{
			volatile PGPROC *proc = MyProc;

			/*
			 * track_activities is disabled, but we last reported a
			 * non-disabled state.  As our final update, change the state and
			 * clear fields we will not be updating anymore.
			 */
			PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
			beentry->st_state = STATE_DISABLED;
			beentry->st_state_start_timestamp = 0;
			beentry->st_activity_raw[0] = '\0';
			beentry->st_activity_start_timestamp = 0;
			/* st_xact_start_timestamp and wait_event_info are also disabled */
			beentry->st_xact_start_timestamp = 0;
			beentry->st_query_id = UINT64CONST(0);
			proc->wait_event_info = 0;
			PGSTAT_END_WRITE_ACTIVITY(beentry);
		}
		return;
	}

	/* POLAR: count audit log information */
	if (state == STATE_RUNNING)
	{
		MemSet(&polar_audit_log, 0, sizeof(Pg_audit_log));
		polar_audit_log.examined_row_count = polar_pgstat_get_current_examined_row_count();
	}
	/* POLAR end */

	/*
	 * To minimize the time spent modifying the entry, and avoid risk of
	 * errors inside the critical section, fetch all the needed data first.
	 */
	start_timestamp = GetCurrentStatementStartTimestamp();
	if (cmd_str != NULL)
	{
		/*
		 * Compute length of to-be-stored string unaware of multi-byte
		 * characters. For speed reasons that'll get corrected on read, rather
		 * than computed every write.
		 */
		len = Min(strlen(cmd_str), pgstat_track_activity_query_size - 1);
	}
	current_timestamp = GetCurrentTimestamp();

	/*
	 * If the state has changed from "active" or "idle in transaction",
	 * calculate the duration.
	 */
	if ((beentry->st_state == STATE_RUNNING ||
		 beentry->st_state == STATE_FASTPATH ||
		 beentry->st_state == STATE_IDLEINTRANSACTION ||
		 beentry->st_state == STATE_IDLEINTRANSACTION_ABORTED) &&
		state != beentry->st_state)
	{
		long		secs;
		int			usecs;

		TimestampDifference(beentry->st_state_start_timestamp,
							current_timestamp,
							&secs, &usecs);

		if (beentry->st_state == STATE_RUNNING ||
			beentry->st_state == STATE_FASTPATH)
			pgstat_count_conn_active_time((PgStat_Counter) secs * 1000000 + usecs);
		else
			pgstat_count_conn_txn_idle_time((PgStat_Counter) secs * 1000000 + usecs);
	}

	/*
	 * Now update the status entry
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);

	beentry->last_backend_pid = MyProcPid;	/* POLAR: Native Pooler */
	beentry->saved_guc_count = saved_guc_count;
	beentry->st_state = state;
	beentry->st_state_start_timestamp = current_timestamp;
	beentry->last_wait_start_timestamp = last_wait_start_timestamp;

	/*
	 * If a new query is started, we reset the query identifier as it'll only
	 * be known after parse analysis, to avoid reporting last query's
	 * identifier.
	 */
	if (state == STATE_RUNNING)
		beentry->st_query_id = UINT64CONST(0);

	if (cmd_str != NULL)
	{
		memcpy((char *) beentry->st_activity_raw, cmd_str, len);
		beentry->st_activity_raw[len] = '\0';
		beentry->st_activity_start_timestamp = start_timestamp;
	}

	PGSTAT_END_WRITE_ACTIVITY(beentry);
}

/* --------
 * pgstat_report_query_id() -
 *
 * Called to update top-level query identifier.
 * --------
 */
void
pgstat_report_query_id(uint64 query_id, bool force)
{
	volatile PgBackendStatus *beentry = MyBEEntry;
	int			saved_guc_count = 0;

	if (IS_POLAR_SESSION_SHARED())
	{
		beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		saved_guc_count = polar_session_info()->saved_guc_count;
	}

	/*
	 * if track_activities is disabled, st_query_id should already have been
	 * reset
	 */
	if (!beentry || !pgstat_track_activities)
		return;

	/*
	 * We only report the top-level query identifiers.  The stored query_id is
	 * reset when a backend calls pgstat_report_activity(STATE_RUNNING), or
	 * with an explicit call to this function using the force flag.  If the
	 * saved query identifier is not zero it means that it's not a top-level
	 * command, so ignore the one provided unless it's an explicit call to
	 * reset the identifier.
	 */
	if (beentry->st_query_id != 0 && !force)
		return;

	/*
	 * Update my status entry, following the protocol of bumping
	 * st_changecount before and after.  We use a volatile pointer here to
	 * ensure the compiler doesn't try to get cute.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
	beentry->st_query_id = query_id;
	beentry->last_backend_pid = MyProcPid;	/* POLAR: Native Pooler */
	beentry->saved_guc_count = saved_guc_count;
	PGSTAT_END_WRITE_ACTIVITY(beentry);
}


/* ----------
 * pgstat_report_appname() -
 *
 *	Called to update our application name.
 * ----------
 */
void
pgstat_report_appname(const char *appname)
{
	volatile PgBackendStatus *beentry = MyBEEntry;
	int			len;
	int			saved_guc_count = 0;

	/* A backend leaving its session gets its own name back */
	if (IS_POLAR_SESSION_SHARED() && !polar_restoring_backend_gucs)
	{
		beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		saved_guc_count = polar_session_info()->saved_guc_count;
	}

	if (!beentry)
		return;

	/* This should be unnecessary if GUC did its job, but be safe */
	len = pg_mbcliplen(appname, strlen(appname), NAMEDATALEN - 1);

	/*
	 * Update my status entry, following the protocol of bumping
	 * st_changecount before and after.  We use a volatile pointer here to
	 * ensure the compiler doesn't try to get cute.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
	beentry->last_backend_pid = MyProcPid;	/* POLAR: Native Pooler */
	beentry->saved_guc_count = saved_guc_count;

	memcpy((char *) beentry->st_appname, appname, len);
	beentry->st_appname[len] = '\0';

	PGSTAT_END_WRITE_ACTIVITY(beentry);
}

/*
 * Report current transaction start timestamp as the specified value.
 * Zero means there is no active transaction.
 */
void
pgstat_report_xact_timestamp(TimestampTz tstamp)
{
	volatile PgBackendStatus *beentry = MyBEEntry;
	int			saved_guc_count = 0;

	if (IS_POLAR_SESSION_SHARED())
	{
		beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		saved_guc_count = polar_session_info()->saved_guc_count;
	}

	if (!pgstat_track_activities || !beentry)
		return;

	/*
	 * Update my status entry, following the protocol of bumping
	 * st_changecount before and after.  We use a volatile pointer here to
	 * ensure the compiler doesn't try to get cute.
	 */
	PGSTAT_BEGIN_WRITE_ACTIVITY(beentry);
	beentry->last_backend_pid = MyProcPid;	/* POLAR: Native Pooler */
	beentry->saved_guc_count = saved_guc_count;

	beentry->st_xact_start_timestamp = tstamp;

	PGSTAT_END_WRITE_ACTIVITY(beentry);
}

/* ----------
 * pgstat_read_current_status() -
 *
 *	Copy the current contents of the PgBackendStatus array to local memory,
 *	if not already done in this transaction.
 * ----------
 */
static void
pgstat_read_current_status(void)
{
	volatile PgBackendStatus *beentry;
	LocalPgBackendStatus *localtable;
	LocalPgBackendStatus *localentry;
	char	   *localappname,
			   *localclienthostname,
			   *localactivity;
#ifdef USE_SSL
	PgBackendSSLStatus *localsslstatus;
#endif
#ifdef ENABLE_GSS
	PgBackendGSSStatus *localgssstatus;
#endif
	ProcNumber	procNumber;

	if (localBackendStatusTable)
		return;					/* already done */

	pgstat_setup_backend_status_context();

	/*
	 * Allocate storage for local copy of state data.  We can presume that
	 * none of these requests overflow size_t, because we already calculated
	 * the same values using mul_size during shmem setup.  However, with
	 * probably-silly values of pgstat_track_activity_query_size and
	 * max_connections, the localactivity buffer could exceed 1GB, so use
	 * "huge" allocation for that one.
	 */
	localtable = (LocalPgBackendStatus *)
		MemoryContextAlloc(backendStatusSnapContext,
						   sizeof(LocalPgBackendStatus) * NumBackendStatSlots);
	localappname = (char *)
		MemoryContextAlloc(backendStatusSnapContext,
						   NAMEDATALEN * NumBackendStatSlots);
	localclienthostname = (char *)
		MemoryContextAlloc(backendStatusSnapContext,
						   NAMEDATALEN * NumBackendStatSlots);
	localactivity = (char *)
		MemoryContextAllocHuge(backendStatusSnapContext,
							   (Size) pgstat_track_activity_query_size *
							   (Size) NumBackendStatSlots);
#ifdef USE_SSL
	localsslstatus = (PgBackendSSLStatus *)
		MemoryContextAlloc(backendStatusSnapContext,
						   sizeof(PgBackendSSLStatus) * NumBackendStatSlots);
#endif
#ifdef ENABLE_GSS
	localgssstatus = (PgBackendGSSStatus *)
		MemoryContextAlloc(backendStatusSnapContext,
						   sizeof(PgBackendGSSStatus) * NumBackendStatSlots);
#endif

	localNumBackends = 0;

	beentry = BackendStatusArray;
	localentry = localtable;
	for (procNumber = 0; procNumber < NumBackendStatSlots; procNumber++)
	{
		/*
		 * Follow the protocol of retrying if st_changecount changes while we
		 * copy the entry, or if it's odd.  (The check for odd is needed to
		 * cover the case where we are able to completely copy the entry while
		 * the source backend is between increment steps.)	We use a volatile
		 * pointer here to ensure the compiler doesn't try to get cute.
		 */
		for (;;)
		{
			int			before_changecount;
			int			after_changecount;

			pgstat_begin_read_activity(beentry, before_changecount);

			localentry->backendStatus.st_procpid = beentry->st_procpid;
			/* Skip all the data-copying work if entry is not in use */
			if (localentry->backendStatus.st_procpid > 0)
			{
				memcpy(&localentry->backendStatus, unvolatize(PgBackendStatus *, beentry), sizeof(PgBackendStatus));

				/*
				 * For each PgBackendStatus field that is a pointer, copy the
				 * pointed-to data, then adjust the local copy of the pointer
				 * field to point at the local copy of the data.
				 *
				 * strcpy is safe even if the string is modified concurrently,
				 * because there's always a \0 at the end of the buffer.
				 */
				strcpy(localappname, (char *) beentry->st_appname);
				localentry->backendStatus.st_appname = localappname;
				strcpy(localclienthostname, (char *) beentry->st_clienthostname);
				localentry->backendStatus.st_clienthostname = localclienthostname;
				strcpy(localactivity, (char *) beentry->st_activity_raw);
				localentry->backendStatus.st_activity_raw = localactivity;
#ifdef USE_SSL
				if (beentry->st_ssl)
				{
					memcpy(localsslstatus, beentry->st_sslstatus, sizeof(PgBackendSSLStatus));
					localentry->backendStatus.st_sslstatus = localsslstatus;
				}
#endif
#ifdef ENABLE_GSS
				if (beentry->st_gss)
				{
					memcpy(localgssstatus, beentry->st_gssstatus, sizeof(PgBackendGSSStatus));
					localentry->backendStatus.st_gssstatus = localgssstatus;
				}
#endif
				/* POLAR: we must know backend id here for stat */
				localentry->backendStatus.backendid = procNumber;
				/* POLAR end */
			}

			pgstat_end_read_activity(beentry, after_changecount);

			if (pgstat_read_activity_complete(before_changecount,
											  after_changecount))
				break;

			/* Make sure we can break out of loop if stuck... */
			CHECK_FOR_INTERRUPTS();
		}

		/* Only valid entries get included into the local array */
		if (localentry->backendStatus.st_procpid > 0)
		{
			/*
			 * The BackendStatusArray index is exactly the ProcNumber of the
			 * source backend.  Note that this means localBackendStatusTable
			 * is in order by proc_number. pgstat_get_beentry_by_proc_number()
			 * depends on that.
			 */
			localentry->proc_number = procNumber;

			/* a pooled session shows the backend it runs on */
			localentry->polar_beid = procNumber;
			if (procNumber >= NumBackendStatSlots_base)
			{
				int			pid = polar_pgstat_get_backend_pid(&localentry->backendStatus);
				PGPROC	   *proc = pid != 0 ? BackendPidGetProc(pid) : NULL;

				if (proc != NULL)
					localentry->polar_beid = GetNumberFromPGProc(proc);
			}

			ProcNumberGetTransactionIds(localentry->polar_beid,
										&localentry->backend_xid,
										&localentry->backend_xmin,
										&localentry->backend_subxact_count,
										&localentry->backend_subxact_overflowed);

			localentry++;
			localappname += NAMEDATALEN;
			localclienthostname += NAMEDATALEN;
			localactivity += pgstat_track_activity_query_size;
#ifdef USE_SSL
			localsslstatus++;
#endif
#ifdef ENABLE_GSS
			localgssstatus++;
#endif
			localNumBackends++;
		}

		beentry++;
	}

	/* Set the pointer only after completion of a valid table */
	localBackendStatusTable = localtable;
}


/* ----------
 * pgstat_get_backend_current_activity() -
 *
 *	Return a string representing the current activity of the backend with
 *	the specified PID.  This looks directly at the BackendStatusArray,
 *	and so will provide current information regardless of the age of our
 *	transaction's snapshot of the status array.
 *
 *	It is the caller's responsibility to invoke this only for backends whose
 *	state is expected to remain stable while the result is in use.  The
 *	only current use is in deadlock reporting, where we can expect that
 *	the target backend is blocked on a lock.  (There are corner cases
 *	where the target's wait could get aborted while we are looking at it,
 *	but the very worst consequence is to return a pointer to a string
 *	that's been changed, so we won't worry too much.)
 *
 *	Note: return strings for special cases match pg_stat_get_backend_activity.
 * ----------
 */
const char *
pgstat_get_backend_current_activity(int pid, bool checkUser)
{
	PgBackendStatus *beentry;
	int			i;

	/* The session's entry has what its backend runs */
	pid = polar_process_session_pid(pid);

	beentry = BackendStatusArray;
	for (i = 1; i <= NumBackendStatSlots; i++)
	{
		/*
		 * Although we expect the target backend's entry to be stable, that
		 * doesn't imply that anyone else's is.  To avoid identifying the
		 * wrong backend, while we check for a match to the desired PID we
		 * must follow the protocol of retrying if st_changecount changes
		 * while we examine the entry, or if it's odd.  (This might be
		 * unnecessary, since fetching or storing an int is almost certainly
		 * atomic, but let's play it safe.)  We use a volatile pointer here to
		 * ensure the compiler doesn't try to get cute.
		 */
		volatile PgBackendStatus *vbeentry = beentry;
		bool		found;

		for (;;)
		{
			int			before_changecount;
			int			after_changecount;

			pgstat_begin_read_activity(vbeentry, before_changecount);

			found = (vbeentry->st_procpid == pid);

			pgstat_end_read_activity(vbeentry, after_changecount);

			if (pgstat_read_activity_complete(before_changecount,
											  after_changecount))
				break;

			/* Make sure we can break out of loop if stuck... */
			CHECK_FOR_INTERRUPTS();
		}

		if (found)
		{
			/* Now it is safe to use the non-volatile pointer */
			if (checkUser && !superuser() && beentry->st_userid != GetUserId())
				return "<insufficient privilege>";
			else if (*(beentry->st_activity_raw) == '\0')
				return "<command string not enabled>";
			else
			{
				/* this'll leak a bit of memory, but that seems acceptable */
				return pgstat_clip_activity(beentry->st_activity_raw);
			}
		}

		beentry++;
	}

	/* If we get here, caller is in error ... */
	return "<backend information not available>";
}

/* ----------
 * pgstat_get_crashed_backend_activity() -
 *
 *	Return a string representing the current activity of the backend with
 *	the specified PID.  Like the function above, but reads shared memory with
 *	the expectation that it may be corrupt.  On success, copy the string
 *	into the "buffer" argument and return that pointer.  On failure,
 *	return NULL.
 *
 *	This function is only intended to be used by the postmaster to report the
 *	query that crashed a backend.  In particular, no attempt is made to
 *	follow the correct concurrency protocol when accessing the
 *	BackendStatusArray.  But that's OK, in the worst case we'll return a
 *	corrupted message.  We also must take care not to trip on ereport(ERROR).
 * ----------
 */
const char *
pgstat_get_crashed_backend_activity(int pid, char *buffer, int buflen)
{
	volatile PgBackendStatus *beentry;
	int			i;

	beentry = BackendStatusArray;

	/*
	 * We probably shouldn't get here before shared memory has been set up,
	 * but be safe.
	 */
	if (beentry == NULL || BackendActivityBuffer == NULL)
		return NULL;

	for (i = 1; i <= MaxBackends; i++)
	{
		if (beentry->st_procpid == pid)
		{
			/* Read pointer just once, so it can't change after validation */
			const char *activity = beentry->st_activity_raw;
			const char *activity_last;

			/*
			 * We mustn't access activity string before we verify that it
			 * falls within the BackendActivityBuffer. To make sure that the
			 * entire string including its ending is contained within the
			 * buffer, subtract one activity length from the buffer size.
			 */
			activity_last = BackendActivityBuffer + BackendActivityBufferSize
				- pgstat_track_activity_query_size;

			if (activity < BackendActivityBuffer ||
				activity > activity_last)
				return NULL;

			/* If no string available, no point in a report */
			if (activity[0] == '\0')
				return NULL;

			/*
			 * Copy only ASCII-safe characters so we don't run into encoding
			 * problems when reporting the message; and be sure not to run off
			 * the end of memory.  As only ASCII characters are reported, it
			 * doesn't seem necessary to perform multibyte aware clipping.
			 */
			ascii_safe_strlcpy(buffer, activity,
							   Min(buflen, pgstat_track_activity_query_size));

			return buffer;
		}

		beentry++;
	}

	/* PID not found */
	return NULL;
}

/* ----------
 * pgstat_get_my_query_id() -
 *
 * Return current backend's query identifier.
 */
uint64
pgstat_get_my_query_id(void)
{
	if (!MyBEEntry)
		return 0;

	/*
	 * There's no need for a lock around pgstat_begin_read_activity /
	 * pgstat_end_read_activity here as it's only called from
	 * pg_stat_get_activity which is already protected, or from the same
	 * backend which means that there won't be concurrent writes.
	 */
	return MyBEEntry->st_query_id;
}

/* ----------
 * cmp_lbestatus
 *
 *	Comparison function for bsearch() on an array of LocalPgBackendStatus.
 *	The proc_number field is used to compare the arguments.
 * ----------
 */
static int
cmp_lbestatus(const void *a, const void *b)
{
	const LocalPgBackendStatus *lbestatus1 = (const LocalPgBackendStatus *) a;
	const LocalPgBackendStatus *lbestatus2 = (const LocalPgBackendStatus *) b;

	return lbestatus1->proc_number - lbestatus2->proc_number;
}

/* ----------
 * pgstat_get_beentry_by_proc_number() -
 *
 *	Support function for the SQL-callable pgstat* functions. Returns
 *	our local copy of the current-activity entry for one backend,
 *	or NULL if the given beid doesn't identify any known session.
 *
 *	The argument is the ProcNumber of the desired session
 *	(note that this is unlike pgstat_get_local_beentry_by_index()).
 *
 *	NB: caller is responsible for a check if the user is permitted to see
 *	this info (especially the querystring).
 * ----------
 */
PgBackendStatus *
pgstat_get_beentry_by_proc_number(ProcNumber procNumber)
{
	LocalPgBackendStatus *ret = pgstat_get_local_beentry_by_proc_number(procNumber);

	if (ret)
		return &ret->backendStatus;

	return NULL;
}


/* ----------
 * pgstat_get_local_beentry_by_proc_number() -
 *
 *	Like pgstat_get_beentry_by_proc_number() but with locally computed additions
 *	(like xid and xmin values of the backend)
 *
 *	The argument is the ProcNumber of the desired session
 *	(note that this is unlike pgstat_get_local_beentry_by_index()).
 *
 *	NB: caller is responsible for checking if the user is permitted to see this
 *	info (especially the querystring).
 * ----------
 */
LocalPgBackendStatus *
pgstat_get_local_beentry_by_proc_number(ProcNumber procNumber)
{
	LocalPgBackendStatus key;
	LocalPgBackendStatus *ret;

	pgstat_read_current_status();

	/*
	 * Since the localBackendStatusTable is in order by proc_number, we can
	 * use bsearch() to search it efficiently.
	 */
	key.proc_number = procNumber;
	ret = bsearch(&key, localBackendStatusTable, localNumBackends,
				  sizeof(LocalPgBackendStatus), cmp_lbestatus);

	/*
	 * Under Native Pooler a pooled backend's own entry is hidden, and its
	 * ProcNumber is the session's it runs, if any; see polar_beid.  The
	 * session entries come last, after NumBackendStatSlots_base.
	 */
	if (ret != NULL && polar_pgstat_is_hidden_backend(&ret->backendStatus))
	{
		LocalPgBackendStatus *entry;

		ret = NULL;
		for (entry = localBackendStatusTable + localNumBackends - 1;
			 entry >= localBackendStatusTable &&
			 entry->proc_number >= NumBackendStatSlots_base;
			 entry--)
		{
			if (entry->polar_beid == procNumber)
			{
				ret = entry;
				break;
			}
		}
	}

	return ret;
}

/*
 * Whether an entry is a Native Pooler pooled backend's own, which the SQL
 * functions show through the session it runs instead.
 */
bool
polar_pgstat_is_hidden_backend(PgBackendStatus *beentry)
{
	return POLAR_NATIVE_POOLER_RUNNING() &&
		beentry->st_backendType == B_BACKEND &&
		beentry->session_local_id < 0;
}


/* ----------
 * pgstat_get_local_beentry_by_index() -
 *
 *	Like pgstat_get_beentry_by_proc_number() but with locally computed
 *	additions (like xid and xmin values of the backend)
 *
 *	The idx argument is a 1-based index in the localBackendStatusTable
 *	(note that this is unlike pgstat_get_beentry_by_proc_number()).
 *	Returns NULL if the argument is out of range (no current caller does that).
 *
 *	NB: caller is responsible for a check if the user is permitted to see
 *	this info (especially the querystring).
 * ----------
 */
LocalPgBackendStatus *
pgstat_get_local_beentry_by_index(int idx)
{
	pgstat_read_current_status();

	if (idx < 1 || idx > localNumBackends)
		return NULL;

	return &localBackendStatusTable[idx - 1];
}


/* ----------
 * pgstat_fetch_stat_numbackends() -
 *
 *	Support function for the SQL-callable pgstat* functions. Returns
 *	the number of sessions known in the localBackendStatusTable, i.e.
 *	the maximum 1-based index to pass to pgstat_get_local_beentry_by_index().
 * ----------
 */
int
pgstat_fetch_stat_numbackends(void)
{
	pgstat_read_current_status();

	return localNumBackends;
}

static PolarProxyLsnWaitStatsSlot *
polar_pgstat_proxy_lsn_wait_my_slot(void)
{
	Assert(MyProcNumber >= 0 && MyProcNumber < MaxBackends);

	return &polar_proxy_lsn_wait_stats[MyProcNumber];
}

static void
polar_pgstat_proxy_lsn_wait_gap_histogram(PolarProxyLsnWaitStats *stats,
										  uint64 initial_gap_bytes)
{
	if (initial_gap_bytes <= UINT64CONST(4096))
		stats->gap_bytes_le_4kb++;
	else if (initial_gap_bytes <= UINT64CONST(65536))
		stats->gap_bytes_4_64kb++;
	else if (initial_gap_bytes <= UINT64CONST(1048576))
		stats->gap_bytes_64kb_1mb++;
	else if (initial_gap_bytes <= UINT64CONST(8388608))
		stats->gap_bytes_1_8mb++;
	else
		stats->gap_bytes_gt_8mb++;
}

static void
polar_pgstat_proxy_lsn_wait_time_histogram(PolarProxyLsnWaitStats *stats,
										   uint64 actual_wait_us)
{
	if (actual_wait_us <= UINT64CONST(100))
		stats->wait_us_le_100++;
	else if (actual_wait_us <= UINT64CONST(1000))
		stats->wait_us_100_1ms++;
	else if (actual_wait_us <= UINT64CONST(2000))
		stats->wait_us_1_2ms++;
	else if (actual_wait_us <= UINT64CONST(5000))
		stats->wait_us_2_5ms++;
	else if (actual_wait_us <= UINT64CONST(10000))
		stats->wait_us_5_10ms++;
	else if (actual_wait_us <= UINT64CONST(50000))
		stats->wait_us_10_50ms++;
	else if (actual_wait_us <= UINT64CONST(100000))
		stats->wait_us_50_100ms++;
	else if (actual_wait_us <= UINT64CONST(1000000))
		stats->wait_us_100ms_1s++;
	else
		stats->wait_us_gt_1s++;
}

void
polar_pgstat_report_proxy_lsn_wait_ready(uint64 initial_gap_bytes)
{
	PolarProxyLsnWaitStatsSlot *slot = polar_pgstat_proxy_lsn_wait_my_slot();
	PolarProxyLsnWaitStats *stats;

	SpinLockAcquire(&slot->data.mutex);
	stats = &slot->data.stats;
	stats->calls_total++;
	stats->ready_immediately_total++;
	stats->initial_gap_bytes_total += initial_gap_bytes;
	polar_pgstat_proxy_lsn_wait_gap_histogram(stats, initial_gap_bytes);
	SpinLockRelease(&slot->data.mutex);
}

void
polar_pgstat_report_proxy_lsn_wait_start(uint64 initial_gap_bytes)
{
	PolarProxyLsnWaitStatsSlot *slot = polar_pgstat_proxy_lsn_wait_my_slot();
	PolarProxyLsnWaitStats *stats;

	SpinLockAcquire(&slot->data.mutex);
	stats = &slot->data.stats;
	stats->calls_total++;
	stats->waited_total++;
	stats->waiters_current++;
	stats->initial_gap_bytes_total += initial_gap_bytes;
	polar_pgstat_proxy_lsn_wait_gap_histogram(stats, initial_gap_bytes);
	SpinLockRelease(&slot->data.mutex);
}

void
polar_pgstat_report_proxy_lsn_wait_end(PolarProxyLsnWaitOutcome outcome,
									   uint64 sleep_loops,
									   uint64 requested_sleep_us,
									   uint64 actual_wait_us)
{
	PolarProxyLsnWaitStatsSlot *slot = polar_pgstat_proxy_lsn_wait_my_slot();
	PolarProxyLsnWaitStats *stats;

	SpinLockAcquire(&slot->data.mutex);
	stats = &slot->data.stats;

	switch (outcome)
	{
		case POLAR_PROXY_LSN_WAIT_COMPLETED:
			stats->completed_after_wait_total++;
			break;
		case POLAR_PROXY_LSN_WAIT_STRICT_TIMEOUT:
			stats->strict_timeout_total++;
			break;
		case POLAR_PROXY_LSN_WAIT_BEST_EFFORT_TIMEOUT:
			stats->best_effort_timeout_total++;
			break;
		case POLAR_PROXY_LSN_WAIT_INTERRUPTED:
			stats->interrupted_total++;
			break;
	}

	Assert(stats->waiters_current > 0);
	stats->waiters_current--;
	stats->sleep_loops_total += sleep_loops;
	stats->requested_sleep_us_total += requested_sleep_us;
	stats->actual_wait_us_total += actual_wait_us;
	polar_pgstat_proxy_lsn_wait_time_histogram(stats, actual_wait_us);
	SpinLockRelease(&slot->data.mutex);
}

void
polar_pgstat_get_proxy_lsn_wait_stats(PolarProxyLsnWaitStats *out)
{
	int			i;

	MemSet(out, 0, sizeof(*out));

	if (polar_proxy_lsn_wait_stats == NULL)
		return;

	for (i = 0; i < MaxBackends; i++)
	{
		PolarProxyLsnWaitStats snapshot;
		PolarProxyLsnWaitStatsSlot *slot = &polar_proxy_lsn_wait_stats[i];

		SpinLockAcquire(&slot->data.mutex);
		snapshot = slot->data.stats;
		SpinLockRelease(&slot->data.mutex);

#define POLAR_PROXY_LSN_METRIC(field) out->field += snapshot.field;
		GEN_POLAR_PROXY_LSN_METRICS
#undef POLAR_PROXY_LSN_METRIC
	}
}

/* ----------
 * polar_pgstat_get_node_metrics() -
 *
 *	Fill PolarNodeMetrics with per-domain DB-PSI counts and LogIndex
 *	applier stats.  Single pass over BackendStatusArray; classifies
 *	each STATE_RUNNING client backend by wait-event domain.
 *
 *	Designed for external monitors (ProxySQL autobalance) that need
 *	all node health signals in one cheap call.
 * ----------
 */
#define UINT32_ACCESS_ONCE(var)		((uint32) (*((volatile uint32 *) &(var))))

/*
 * Detect cgroup v2 path from /proc/self/cgroup.
 * Returns pointer to static buffer, or NULL if unavailable.
 * Cached after first call (stable for process lifetime).
 */
static const char *
polar_get_cgroup_path(void)
{
	static char cgroup_path[MAXPGPATH];
	static bool detected = false;
	static bool available = false;

	if (detected)
		return available ? cgroup_path : NULL;

	detected = true;

	{
		FILE	   *fp;
		char		line[1024];

		fp = fopen("/proc/self/cgroup", "r");
		if (fp == NULL)
			return NULL;

		while (fgets(line, sizeof(line), fp) != NULL)
		{
			/* cgroup v2 line: "0::<path>\n" */
			if (strncmp(line, "0::", 3) == 0)
			{
				char	   *nl;

				strlcpy(cgroup_path, line + 3, sizeof(cgroup_path));
				nl = strchr(cgroup_path, '\n');
				if (nl)
					*nl = '\0';
				available = true;
				break;
			}
		}
		fclose(fp);
	}

	return available ? cgroup_path : NULL;
}

/*
 * Read cpu_usage_usec from cgroup cpu.stat.
 * Returns usage_usec value, or -1 if unavailable.
 */
static int64
polar_read_cgroup_cpu_usage(const char *cgroup_path)
{
	char		path[MAXPGPATH];
	FILE	   *fp;
	char		line[256];
	int64		result = -1;

	snprintf(path, sizeof(path), "/sys/fs/cgroup%s/cpu.stat", cgroup_path);

	fp = fopen(path, "r");
	if (fp == NULL)
		return -1;

	while (fgets(line, sizeof(line), fp) != NULL)
	{
		int64		val;

		if (sscanf(line, "usage_usec " INT64_FORMAT, &val) == 1)
		{
			result = val;
			break;
		}
	}
	fclose(fp);

	return result;
}

/*
 * Read PSI some avg10 from cgroup cpu.pressure.
 * Returns avg10 value, or -1.0 if unavailable (file missing = PSI disabled).
 */
static float8
polar_read_cgroup_cpu_psi(const char *cgroup_path)
{
	char		path[MAXPGPATH];
	FILE	   *fp;
	char		line[256];
	float8		result = -1.0;

	snprintf(path, sizeof(path), "/sys/fs/cgroup%s/cpu.pressure", cgroup_path);

	fp = fopen(path, "r");
	if (fp == NULL)
		return -1.0;

	while (fgets(line, sizeof(line), fp) != NULL)
	{
		double		avg10;

		if (strncmp(line, "some ", 5) == 0 &&
			sscanf(line, "some avg10=%lf", &avg10) == 1)
		{
			result = avg10;
			break;
		}
	}
	fclose(fp);

	return result;
}

void
polar_pgstat_get_node_metrics(PolarNodeMetrics *out)
{
	static int	cached_num_cpus = 0;
	int			num_backends;
	int			i;
	const char *cgpath;

	MemSet(out, 0, sizeof(PolarNodeMetrics));

	pgstat_read_current_status();
	num_backends = localNumBackends;

	for (i = 1; i <= num_backends; i++)
	{
		LocalPgBackendStatus *local_beentry = pgstat_get_local_beentry_by_index(i);
		PgBackendStatus *beentry;
		PGPROC	   *proc;
		uint32		wei;

		if (local_beentry == NULL)
			continue;

		beentry = &local_beentry->backendStatus;

		if (beentry->st_backendType != B_BACKEND)
			continue;
		if (beentry->st_state != STATE_RUNNING)
			continue;

		out->active_backends++;

		proc = BackendPidGetProc(polar_pgstat_get_backend_pid(beentry));
		if (proc == NULL)
			continue;

		wei = UINT32_ACCESS_ONCE(proc->wait_event_info);
		if (wei == 0)
			continue;			/* on CPU — no stall */

		switch (wei & 0xFF000000U)
		{
			case PG_WAIT_IO:
				switch ((WaitEventIO) wei)
				{
					case WAIT_EVENT_DATA_FILE_READ:
					case WAIT_EVENT_DATA_FILE_PREFETCH:
					case WAIT_EVENT_BUFFILE_READ:
					case WAIT_EVENT_SLRU_READ:
					case WAIT_EVENT_WAL_READ:
						out->wait_io_read++;
						break;
					default:
						/* writes, syncs, extends, WAL flushes */
						out->wait_io_write++;
						break;
				}
				break;
			case PG_WAIT_LOCK:
			case PG_WAIT_LWLOCK:
				out->wait_lock++;
				break;
			default:
				out->wait_other++;
				break;
		}
	}

	/* Applier stats: plain reads from shared memory (zeros on primary) */
	out->applier_records_parsed = (int64) polar_stat_logindex_applier->records_parsed;
	out->applier_stall_spins = (int64) polar_stat_logindex_applier->stall_spins;
	out->applier_stall_records = (int64) polar_stat_logindex_applier->stall_records;

	/* OS-level CPU metrics */
	if (cached_num_cpus == 0)
		cached_num_cpus = sysconf(_SC_NPROCESSORS_ONLN);
	out->num_cpus = cached_num_cpus;

	cgpath = polar_get_cgroup_path();
	if (cgpath != NULL)
	{
		out->cpu_usage_usec = polar_read_cgroup_cpu_usage(cgpath);
		out->cpu_psi_some_avg10 = polar_read_cgroup_cpu_psi(cgpath);
	}
	else
	{
		out->cpu_usage_usec = -1;
		out->cpu_psi_some_avg10 = -1.0;
	}
}

/*
 * Convert a potentially unsafely truncated activity string (see
 * PgBackendStatus.st_activity_raw's documentation) into a correctly truncated
 * one.
 *
 * The returned string is allocated in the caller's memory context and may be
 * freed.
 */
char *
pgstat_clip_activity(const char *raw_activity)
{
	char	   *activity;
	int			rawlen;
	int			cliplen;

	/*
	 * Some callers, like pgstat_get_backend_current_activity(), do not
	 * guarantee that the buffer isn't concurrently modified. We try to take
	 * care that the buffer is always terminated by a NUL byte regardless, but
	 * let's still be paranoid about the string's length. In those cases the
	 * underlying buffer is guaranteed to be pgstat_track_activity_query_size
	 * large.
	 */
	activity = pnstrdup(raw_activity, pgstat_track_activity_query_size - 1);

	/* now double-guaranteed to be NUL terminated */
	rawlen = strlen(activity);

	/*
	 * All supported server-encodings make it possible to determine the length
	 * of a multi-byte character from its first byte (this is not the case for
	 * client encodings, see GB18030). As st_activity is always stored using
	 * server encoding, this allows us to perform multi-byte aware truncation,
	 * even if the string earlier was truncated in the middle of a multi-byte
	 * character.
	 */
	cliplen = pg_mbcliplen(activity, rawlen,
						   pgstat_track_activity_query_size - 1);

	activity[cliplen] = '\0';

	return activity;
}

/*
 * POLAR: log beentry infomation of proxy for debug purpose.
 * Just log, no changecount check here.
 */
static void
polar_proxy_log_beentry_state(volatile PgBackendStatus *beentry, const char *func)
{
	if (!polar_enable_debug_proxy)
		return;
	if (beentry)
		elog(LOG, "[Proxy] %s: pid: %d, in_proxy: %d, proxy sid: %d, cancel key: %d",
			 func, beentry->st_procpid, beentry->polar_proxy,
			 beentry->polar_proxy_session_id, beentry->polar_proxy_cancel_key);
	else
		elog(LOG, "[Proxy] %s: beentry is NULL", func);
}

/*
 * POLAR: check and set proxy sid.
 */
void
polar_proxy_set_sid(int proxy_sid, PgBackendStatus *lbeentry)
{
	volatile PgBackendStatus *beentry = NULL;
	int			i;

	if (lbeentry == NULL)
		lbeentry = MyBEEntry;

	if (proxy_sid == 0)
		return;

	if (!lbeentry->polar_proxy)
		elog(ERROR, "POLAR: Unable to set proxy sid when not under proxy mode");
	if (!POLAR_IS_PROXY_SID(proxy_sid))
		elog(ERROR, "POLAR: Invalid proxy sid: %d, should between (10^7, INT_MAX]", proxy_sid);

	polar_proxy_log_beentry_state(lbeentry, __func__);
	if (polar_enable_debug_proxy)
		elog(LOG, "[Proxy] %s: new proxy sid: %d", __func__, proxy_sid);

	/* The proxy sid has already been set to this session */
	if (lbeentry->polar_proxy_session_id == proxy_sid)
		return;

	beentry = BackendStatusArray;
	for (i = 1; i <= MaxBackends; i++)
	{
		int			save_procpid = 0;
		int			save_polar_proxy_sid = InvalidPid;

		/*
		 * Follow the protocol of retrying if st_changecount changes while we
		 * copy the entry, or if it's odd.  (The check for odd is needed to
		 * cover the case where we are able to completely copy the entry while
		 * the source backend is between increment steps.)	We use a volatile
		 * pointer here to ensure the compiler doesn't try to get cute.
		 */
		for (;;)
		{
			int			before_changecount;
			int			after_changecount;

			pgstat_begin_read_activity(beentry, before_changecount);
			save_procpid = beentry->st_procpid;
			save_polar_proxy_sid = beentry->polar_proxy_session_id;
			pgstat_end_read_activity(beentry, after_changecount);

			if (pgstat_read_activity_complete(before_changecount, after_changecount))
				break;

			/* Make sure we can break out of loop if stuck... */
			CHECK_FOR_INTERRUPTS();
		}

		/*
		 * Found a conflict proxy sid, report ERROR.
		 */
		if (save_procpid > 0 && unlikely(save_polar_proxy_sid == proxy_sid))
		{
			polar_proxy_log_beentry_state(beentry, __func__);
			elog(ERROR, "POLAR: The proxy sid %d is already in use", proxy_sid);
		}
		beentry++;
	}

	PGSTAT_BEGIN_WRITE_ACTIVITY(lbeentry);
	lbeentry->polar_proxy_session_id = proxy_sid;
	PGSTAT_END_WRITE_ACTIVITY(lbeentry);
}

/*
 * POLAR: set proxy cancel key.
 */
void
polar_proxy_set_cancel_key(int32 cancel_key, PgBackendStatus *lbeentry)
{
	int			saved_guc_count = 0;

	if (lbeentry == NULL)
		lbeentry = MyBEEntry;

	if (IS_POLAR_SESSION_SHARED())
	{
		lbeentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];
		saved_guc_count = polar_session_info()->saved_guc_count;
	}

	if (!lbeentry->polar_proxy)
		elog(ERROR, "POLAR: Unable to set cancel key when not under proxy mode");

	polar_proxy_log_beentry_state(lbeentry, __func__);
	if (polar_enable_debug_proxy)
		elog(LOG, "[Proxy] %s: new cancel key: %d", __func__, cancel_key);

	PGSTAT_BEGIN_WRITE_ACTIVITY(lbeentry);
	lbeentry->last_backend_pid = MyProcPid;
	lbeentry->saved_guc_count = saved_guc_count;
	lbeentry->polar_proxy_cancel_key = cancel_key;
	PGSTAT_END_WRITE_ACTIVITY(lbeentry);
}

/*
 * POLAR: get pid for proxy.
 * Search proxy session id in PgBackendStatus.
 * Every proc can get the pid through it's proxy sid, which
 * means every proc can cancel/terminate a proxy sid.
 *
 * Return:	= 0 stand for not find pid through this proxy sid
 * 			= -1 (InvalidPid) stand for the cancel_key is not correct!
 * 			> 0 stand for a pid
 */
int
polar_proxy_get_pid(int proxy_sid, int32 cancel_key, bool auth_cancel_key)
{
	volatile PgBackendStatus *beentry = NULL;
	int			i = 0;
	int			save_procpid = 0;
	long		save_polar_cancel_key = 0;
	int			save_polar_proxy_sid = InvalidPid;

	if (polar_enable_debug_proxy)
		elog(LOG, "[Proxy] %s, proxy_sid: %d, cancel_key: %d, auth_cancel_key: %d",
			 __func__, proxy_sid, cancel_key, auth_cancel_key);

	Assert(POLAR_IS_VALID_SID(proxy_sid));

	beentry = BackendStatusArray;
	for (i = 1; i <= MaxBackends; i++)
	{
		/*
		 * Follow the protocol of retrying if st_changecount changes while we
		 * copy the entry, or if it's odd.  (The check for odd is needed to
		 * cover the case where we are able to completely copy the entry while
		 * the source backend is between increment steps.)	We use a volatile
		 * pointer here to ensure the compiler doesn't try to get cute.
		 */
		for (;;)
		{
			int			before_changecount;
			int			after_changecount;

			pgstat_begin_read_activity(beentry, before_changecount);
			save_procpid = beentry->st_procpid;
			save_polar_proxy_sid = beentry->polar_proxy_session_id;
			save_polar_cancel_key = beentry->polar_proxy_cancel_key;
			pgstat_end_read_activity(beentry, after_changecount);

			if (pgstat_read_activity_complete(before_changecount, after_changecount))
				break;

			/* Make sure we can break out of loop if stuck... */
			CHECK_FOR_INTERRUPTS();
		}

		/*
		 * Found a match process id, but cancel key is wrong, so we return -1,
		 * mark it
		 */
		if (save_procpid > 0 && save_polar_proxy_sid == proxy_sid)
		{
			polar_proxy_log_beentry_state(beentry, __func__);
			/* Found a match, return the pid, also check cancel key here */
			if (!auth_cancel_key || save_polar_cancel_key == cancel_key)
				return save_procpid;

			return InvalidPid;
		}
		beentry++;
	}
	/* Not found, so we return 0 which is not a correct pid , mark it */
	return 0;
}

/*
 * POLAR: get proxy sid.
 * Search pid in PgBackendStatus, and return the proxy sid.
 * If not found, return original pid.
 *
 * Return:	< 10000000 and > 1 stand for pid
 *			> 10000000 stand for a proxy sid
 */
int
polar_proxy_get_sid(int pid, int32 *cancel_key)
{
	volatile PgBackendStatus *my_beentry = MyBEEntry;
	volatile PgBackendStatus *beentry = NULL;
	int			i = 0;

	if (IS_POLAR_SESSION_SHARED())
		my_beentry = &BackendStatusArray[polar_session()->id + NumBackendStatSlots_base];

	polar_proxy_log_beentry_state(my_beentry, __func__);
	if (polar_enable_debug_proxy)
		elog(LOG, "[Proxy] %s, pid: %d", __func__, pid);

	Assert(POLAR_IS_PID(pid));

	/* This is the proc, no need for search */
	if (my_beentry && pid == MyProcPid)
	{
		if (my_beentry->polar_proxy && my_beentry->polar_proxy_session_id != 0)
		{
			if (cancel_key)
				*cancel_key = my_beentry->polar_proxy_cancel_key;
			return my_beentry->polar_proxy_session_id;
		}
		else
			return pid;
	}

	beentry = BackendStatusArray;
	for (i = 1; i <= MaxBackends; i++)
	{
		int			save_procpid = 0;
		int			save_polar_proxy_cancel_key = 0;
		int			save_polar_proxy_sid = InvalidPid;

		/*
		 * Follow the protocol of retrying if st_changecount changes while we
		 * copy the entry, or if it's odd.  (The check for odd is needed to
		 * cover the case where we are able to completely copy the entry while
		 * the source backend is between increment steps.)	We use a volatile
		 * pointer here to ensure the compiler doesn't try to get cute.
		 */
		for (;;)
		{
			int			before_changecount;
			int			after_changecount;

			pgstat_begin_read_activity(beentry, before_changecount);
			save_procpid = beentry->st_procpid;
			save_polar_proxy_cancel_key = beentry->polar_proxy_cancel_key;
			save_polar_proxy_sid = beentry->polar_proxy_session_id;
			pgstat_end_read_activity(beentry, after_changecount);

			if (pgstat_read_activity_complete(before_changecount, after_changecount))
				break;

			/* Make sure we can break out of loop if stuck... */
			CHECK_FOR_INTERRUPTS();
		}
		/* find process id, so return */
		if (save_procpid > 0 && save_procpid == pid)
		{
			polar_proxy_log_beentry_state(beentry, __func__);

			/* Found a match; return current proxy session id */
			if (save_polar_proxy_sid != 0)
			{
				if (cancel_key)
					*cancel_key = save_polar_proxy_cancel_key;
				return save_polar_proxy_sid;
			}
			return pid;
		}
		beentry++;
	}
	/* Not found, we return the original pid */
	return pid;
}

/*
 * POLAR: get proper session id by display method.
 */
int
polar_get_session_id(int sid)
{
	/* A backend shows the session it is running */
	if (POLAR_IS_PID(sid))
		sid = polar_process_session_pid(sid);
	if (polar_is_session_id(sid))
	{
		PgBackendStatus *beentry =
			&BackendStatusArray[GET_ID_FROM_SESSION_ID(sid) + NumBackendStatSlots_base];

		return beentry->st_procpid == sid ?
			polar_get_session_id_by_beentry(beentry) : sid;
	}

	if (!POLAR_IS_VALID_SID(sid))
		return sid;

	if (polar_session_id_display_method == POLAR_SID_DISPLAY_PROXY && superuser())
		polar_session_id_display_method = POLAR_SID_DISPLAY_LOCAL;

	switch (polar_session_id_display_method)
	{
		case POLAR_SID_DISPLAY_PROXY:
		case POLAR_SID_DISPLAY_FORCE_PROXY:
			return POLAR_IS_PROXY_SID(sid) ? sid : polar_proxy_get_sid(sid, NULL);
		case POLAR_SID_DISPLAY_LOCAL:
			return POLAR_IS_PID(sid) ? sid : polar_proxy_get_pid(sid, 0, false);
	}

	/* should not reach here */
	Assert(false);
	return 0;
}

/*
 * POLAR: get proxy sid for proxy by beentry.
 */
int
polar_get_session_id_by_beentry(PgBackendStatus *beentry)
{
	Assert(beentry != NULL);

	polar_proxy_log_beentry_state(beentry, __func__);

	if (polar_session_id_display_method == POLAR_SID_DISPLAY_PROXY && superuser())
		polar_session_id_display_method = POLAR_SID_DISPLAY_LOCAL;

	switch (polar_session_id_display_method)
	{
		case POLAR_SID_DISPLAY_PROXY:
		case POLAR_SID_DISPLAY_FORCE_PROXY:
			return beentry->polar_proxy_session_id != 0 ? beentry->polar_proxy_session_id : beentry->st_procpid;
		case POLAR_SID_DISPLAY_LOCAL:
			return beentry->st_procpid;
	}

	/* should not reach here */
	Assert(false);
	return 0;
}

/*
 * POLAR: GUC hooks.
 */
void
polar_assign_virtual_pid(const int newval, void *extra)
{
	if (IsUnderPostmaster && !IsParallelWorker())
		polar_proxy_set_sid(newval, NULL);
}

void
polar_assign_cancel_key(const int newval, void *extra)
{
	if (IsUnderPostmaster && !IsParallelWorker())
		polar_proxy_set_cancel_key(newval, NULL);
}
