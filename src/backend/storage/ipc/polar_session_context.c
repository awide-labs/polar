/*-------------------------------------------------------------------------
 *
 * polar_session_context.c
 *    Polardb session context interface routines.
 *
 *
 * Copyright (c) 2020, Alibaba inc.
 *
 * src/backend/storage/ipc/polar_session_context.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "fmgr.h"
#include "storage/polar_session_context.h"
#include "storage/polar_memutils.h"
#include "catalog/namespace.h"
#include "utils/memutils.h"
#include "utils/backend_status.h"
#include "utils/portal.h"
#include "pgstat.h"
#include "miscadmin.h"
#include "postmaster/polar_dispatcher.h"
#include "postmaster/postmaster.h"
#include "nodes/bitmapset.h"
#include "access/xact.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "utils/faultinjector.h"

#define SESSION_MAGIC    0xDEFA1234U

/* Pointer to the active session */
PolarSessionContext *polar_current_session = NULL;
PolarSessionContext *polar_private_session = NULL;

/* Set while a backend leaving a shared session restores its own settings */
bool		polar_restoring_backend_gucs = false;

/*
 * The session lock polar_switch_to_session() holds.  A FATAL under it skips
 * PG_CATCH, so shmem_exit() releases it through polar_release_switch_lock().
 */
static slock_t *held_switch_lock = NULL;

/*
 * Set while the settings of the session switched to are put in place.  An
 * ERROR in between leaves some of the backend's own, which leaving the
 * session must not save as the session's.
 */
static bool session_restore_pending = false;

static Bitmapset *session_id_bitmapset = NULL;
PolarSessionContext *polar_session_contexts = NULL;

#define GET_LOCAL_ID_FROM_SESSION_ID(session_id)		(session_id % MaxPolarSessionsPerDispatcher)

static MemoryContext polar_get_next_memory_context(MemoryContext context);

static PolarSessionInfo *
polar_session_info_create(MemoryContext mctx)
{
	PolarSessionInfo *info;

	if (mctx != NULL)
	{
		info = (PolarSessionInfo *) MemoryContextAllocZero(mctx, sizeof(PolarSessionInfo));
		info->ns = polar_session_namespace_create(mctx);
		/* info->portalmem = polar_session_portalmem_create(mctx); */
		info->superuser = polar_session_superuser_create(mctx);
		info->acl = polar_session_acl_create(mctx);
	}
	else
	{
		info = (PolarSessionInfo *) malloc(sizeof(PolarSessionInfo));
		memset(info, 0, sizeof(PolarSessionInfo));

		info->ns = polar_session_namespace_create(NULL);
		/* info->portalmem = polar_session_portalmem_create(NULL); */
		info->superuser = polar_session_superuser_create(NULL);
		info->acl = polar_session_acl_create(NULL);
	}

	info->magic = SESSION_MAGIC;
	/* prepared statement */
	dlist_init(&info->m_saved_plan_list);
	dlist_init(&info->m_saved_guc_list);
	dlist_init(&info->m_reported_guc_list);

	return info;
}

PolarSessionContext *
polar_session_create(bool is_shared)
{
	PolarSessionContext *session;
	MemoryContext mctx;

	if (is_shared)
	{
		int			id = polar_session_id_alloc();

		mctx = polar_shmem_alloc_set_context_create_extended(NULL, TopMemoryContext, "polar shared session",
															 ALLOCSET_DEFAULT_SIZES);
		Assert(mctx != NULL);
		session = &polar_session_contexts[id];
		Assert(pg_atomic_read_u32(&session->status) == PNPE_RELEASED);
		memset(session, 0, offsetof(PolarSessionContext, status));

		session->id = id;
		session->session_id = POLAR_MAX_PROCESS_COUNT + id;

		session->info = polar_session_info_create(mctx);
		session->info->id = id;
		if (!RandomCancelKey(&session->info->cancel_key))
		{
			ereport(LOG,
					(errcode(ERRCODE_INTERNAL_ERROR),
					 errmsg("could not generate random cancel key")));
			session->info->cancel_key = MyCancelKey;
		}
	}
	else
	{
		if (POLAR_NATIVE_POOLER_RUNNING())
			mctx = AllocSetContextCreate(TopMemoryContext, "polar private session",
										 ALLOCSET_DEFAULT_SIZES);
		else
			mctx = TopMemoryContext;
		session = (PolarSessionContext *) malloc(sizeof(PolarSessionContext));
		memset(session, 0, sizeof(PolarSessionContext));
		SpinLockInit(&session->holding_lock);
		session->id = -1;
		session->session_id = MyProcPid;

		session->info = polar_session_info_create(NULL);
		session->info->id = -1;

	}

	pg_atomic_write_u32(&session->is_shared_backend_exit, 0);
	pg_atomic_write_u64(&session->finished_command_count, 0);

	session->is_shared = is_shared;
	session->memory_context = mctx;
	session->current_pid = MyProcPid;

	/*
	 * A signaller passes over a released slot and matches a session by its
	 * key: a shared session becomes idle only once it has one.
	 */
	if (is_shared)
	{
		SIMPLE_FAULT_INJECTOR("polar_np_session_create_locking");
		SpinLockAcquire(&session->holding_lock);
		pg_atomic_write_u32(&session->status, PNPE_IDLE);
		SpinLockRelease(&session->holding_lock);
	}
	else
		pg_atomic_write_u32(&session->status, PNPE_IDLE);
	return session;
}

void
polar_session_delete(PolarSessionContext *session)
{
	if (session->is_shared)
	{
		polar_session_id_free(session->id);

		/*
		 * A signaller holding the lock is done with info and signal before
		 * they go, and one taking it once pg_stat_activity has dropped the
		 * session finds the slot released.
		 */
		SpinLockAcquire(&session->holding_lock);
		polar_pgstat_beshutdown(session->id);
		pg_atomic_write_u32(&session->status, PNPE_RELEASED);
		session->session_id = 0;
		session->info = NULL;
		session->signal = -1;
		SpinLockRelease(&session->holding_lock);
		ELOG_PNP(DEBUG1, "polar_pgstat_beshutdown %d", session->id);

		MemoryContextDelete(session->memory_context);
		session->memory_context = NULL;
	}
}

bool
polar_send_signal(int pid, int *cancelAuthCode, int sig)
{
	int			id = GET_ID_FROM_SESSION_ID(pid);
	int			status;
	PolarSessionContext *session = &polar_session_contexts[id];
	PolarSessionInfo *info;

	if (!POLAR_IS_SESSION_ID(pid))
		return false;

	SIMPLE_FAULT_INJECTOR("polar_np_send_signal_locking");

	/*
	 * The key is compared under the lock the delete takes, so the session it
	 * matched is the one signalled, and its info is not yet freed.
	 */
	SpinLockAcquire(&session->holding_lock);
	status = pg_atomic_read_u32(&session->status);
	info = session->info;
	if (status > PNPE_ACTIVE || !info)
	{
		SpinLockRelease(&session->holding_lock);
		/* a closing session ends anyway; a released or new slot has none */
		return status == PNPE_CLOSED;
	}

	if (cancelAuthCode != NULL && *cancelAuthCode != info->cancel_key)
	{
		SpinLockRelease(&session->holding_lock);
		return false;
	}

	/* fast handle */
	if (status == PNPE_ACTIVE)
	{
		bool		ret = true;

		if (sig > __SIGRTMAX)
		{
			ret = SendProcSignal(session->current_pid, sig - __SIGRTMAX, INVALID_PROC_NUMBER);
		}
		else
			ret = (polar_np_kill(session->current_pid, sig) == 0);
		SpinLockRelease(&session->holding_lock);
		ELOG_PNP(LOG, "polar_send_signal active %d %d, %d", pid, session->current_pid, sig);
		return ret;
	}

	/* forward to dispatcher, only active session handle SIGINT */
	if (status == PNPE_IDLE && sig != SIGINT)
	{
		int			dispatcher_id = id / MaxPolarSessionsPerDispatcher;
		int			local_id = id % MaxPolarSessionsPerDispatcher;
		PolarDispatcherProc *dispatcher_proc = &polar_dispatcher_proc[dispatcher_id];

		session->signal = sig;
		SpinLockRelease(&session->holding_lock);

		SpinLockAcquire(&dispatcher_proc->signalling_session_lock);

		if (!polar_bms_is_member(dispatcher_proc->signalling_sessions, local_id))
		{
			polar_bms_add_member(dispatcher_proc->signalling_sessions, local_id);
			dispatcher_proc->n_signalling_clients++;
		}

		Assert(polar_bms_num_members(dispatcher_proc->signalling_sessions) ==
			   dispatcher_proc->n_signalling_clients);

		SpinLockRelease(&dispatcher_proc->signalling_session_lock);
		ELOG_PNP(LOG, "polar_send_signal inactive %d %d, %d, %d",
				 pid, id, dispatcher_proc->n_signalling_clients, sig);
		return true;
	}
	SpinLockRelease(&session->holding_lock);
	return true;
}

/*
 * The cancel key tells polar_send_signal() whether the slot still holds the
 * session whose role was checked.
 */
bool
polar_get_session_roleid(int pid, Oid *roleid, int *cancel_key)
{
	int			id = GET_ID_FROM_SESSION_ID(pid);
	PolarSessionContext *session = &polar_session_contexts[id];
	PolarSessionInfo *info;
	bool		found;

	if (!POLAR_IS_SESSION_ID(pid))
		return false;

	SIMPLE_FAULT_INJECTOR("polar_np_get_roleid_locking");

	/* the delete frees info only after it has held the lock */
	SpinLockAcquire(&session->holding_lock);
	info = session->info;
	found = info && pg_atomic_read_u32(&session->status) <= PNPE_ACTIVE;
	if (found)
	{
		*roleid = info->roleid;
		*cancel_key = info->cancel_key;
	}
	SpinLockRelease(&session->holding_lock);

	return found;
}

/*
 * A shared session's id is the pid it shows wherever a client or a view
 * sees it, whichever backend runs it.
 */
bool
polar_is_session_id(int id)
{
	return id >= POLAR_MAX_PROCESS_COUNT &&
		id < POLAR_MAX_PROCESS_COUNT + MaxPolarSessions;
}

/* The pid of the backend running a session, or 0 while it runs on none. */
int
polar_get_session_backend_pid(int session_id)
{
	PolarSessionContext *session;

	Assert(polar_is_session_id(session_id));
	session = &polar_session_contexts[GET_ID_FROM_SESSION_ID(session_id)];

	if (session->session_id != session_id ||
		pg_atomic_read_u32(&session->status) != PNPE_ACTIVE)
		return 0;
	/* pairs with the barrier in polar_switch_to_session() */
	pg_read_barrier();
	return session->current_pid;
}

bool
polar_session_exists(int session_id)
{
	PolarSessionContext *session;

	Assert(polar_is_session_id(session_id));
	session = &polar_session_contexts[GET_ID_FROM_SESSION_ID(session_id)];

	return session->session_id == session_id &&
		pg_atomic_read_u32(&session->status) < PNPE_RELEASED;
}

/*
 * Whether the slot still holds the session with this cancel key: once that
 * session is released, a later one can take its slot and so its id.
 */
bool
polar_session_exists_with_key(int session_id, int cancel_key)
{
	PolarSessionContext *session;
	bool		found;

	if (!polar_session_exists(session_id))
		return false;

	session = &polar_session_contexts[GET_ID_FROM_SESSION_ID(session_id)];

	/* the delete frees info only after it has held the lock */
	SpinLockAcquire(&session->holding_lock);
	found = session->info && session->info->cancel_key == cancel_key;
	SpinLockRelease(&session->holding_lock);

	return found;
}

/* The pid a process shows: the session it is running, or its own. */
int
polar_process_session_pid(int pid)
{
	PGPROC	   *proc;

	if (pid == MyProcPid)
		return MySessionPid;
	if (MaxPolarSessions == 0)
		return pid;

	proc = BackendPidGetProc(pid);
	return proc ? proc->polar_session_pid : pid;
}

void
polar_private_session_initialize(void)
{
	Assert(polar_private_session == NULL);
	if (!polar_private_session)
	{
		polar_private_session = polar_session_create(false);
		polar_current_session = polar_private_session;
		pg_atomic_write_u32(&polar_current_session->status, PNPE_ACTIVE);
	}
}


void
polar_session_id_generator_initialize(void)
{
	session_id_bitmapset = bms_add_range(NULL, 0, MaxPolarSessionsPerDispatcher - 1);
}

bool
polar_is_backend_shared(void)
{
	return MyProc && !MyProc->polar_is_backend_dedicated;
}

bool
polar_session_id_full(void)
{
	return bms_is_empty(session_id_bitmapset);
}

int
polar_session_id_alloc(void)
{
	int			result;
	static int	last_session_id = 0;

	Assert(IsPolarDispatcher);
	result = bms_next_member(session_id_bitmapset, last_session_id);
	if (result < 0)
	{
		/* retry from first member */
		result = bms_next_member(session_id_bitmapset, -1);
	}

	Assert(result >= 0);
	Assert(result < MaxPolarSessionsPerDispatcher);

	if (bms_is_member(result, session_id_bitmapset))
		session_id_bitmapset = bms_del_member(session_id_bitmapset, result);

	last_session_id = result;
	return result + polar_my_dispatcher_id * MaxPolarSessionsPerDispatcher;
}

void
polar_session_id_free(int id)
{
	Assert(IsPolarDispatcher);
	session_id_bitmapset = bms_add_member(session_id_bitmapset,
										  GET_LOCAL_ID_FROM_SESSION_ID(id));
}

/*
 * The MurmurHash 2 from Austin Appleby, faster and better mixed (but weaker
 * crypto-wise with one pair of obvious differential) than both Lookup3 and
 * SuperFastHash. Not-endian neutral for speed
 */
uint32
polar_murmurhash2(const void *key, int32_t len, uint32 seed)
{
	/* 'm' and 'r' are mixing constants generated offline. */
	/* They're not really 'magic', they just happen to work well. */
	const uint32 m = 0x5bd1e995;
	const int32_t r = 24;

	/* Initialize the hash to a 'random' value */
	uint32		h = seed ^ len;

	/* Mix 4 bytes at a time into the hash */
	const unsigned char *data = (const unsigned char *) (key);

	while (len >= 4)
	{
		uint32		k =
			((uint32) data[0]) | (((uint32) data[1]) << 8) |
			(((uint32) data[2]) << 16) | (((uint32) data[3]) << 24);

		k *= m;
		k ^= k >> r;
		k *= m;

		h *= m;
		h ^= k;

		data += 4;
		len -= 4;
	}

	/* Handle the last few bytes of the input array */
	switch (len)
	{
		case 3:
			h ^= data[2] << 16;
			/* FALLTHROUGH */
		case 2:
			h ^= data[1] << 8;
			/* FALLTHROUGH */
		case 1:
			h ^= data[0];
			h *= m;
	};

	/* Do a few final mixes of the hash to ensure the last few */
	/* bytes are well-incorporated. */
	h ^= h >> 13;
	h *= m;
	h ^= h >> 15;

	return h;
}

MemoryContext
polar_shmem_alloc_set_context_create_extended(MemoryContext parent,
											  MemoryContext parent_fallback,
											  const char *name,
											  Size minContextSize,
											  Size initBlockSize,
											  Size maxBlockSize)
{
	MemoryContext ret;

	if (IsPolarDispatcher || POLAR_NP_NOT_DEDICATED())
	{
		ELOG_PNP(LOG, "parent(%d-%s-%s), parent_fallback(%s-%s), name(%s)",
				 parent ? parent->type : 0,
				 parent ? parent->name : "null",
				 parent && parent->ident ? parent->ident : "null",
				 parent_fallback->name ? parent_fallback->name : "null",
				 parent_fallback->ident ? parent_fallback->ident : "null",
				 name ? name : "null");

		ret = ShmAllocSetContextCreate(parent,
									   name,
									   minContextSize,
									   initBlockSize,
									   maxBlockSize,
									   &shm_aset_ctl[SHM_ASET_TYPE_NATIVE_POOLER]);

		if (ret == NULL)
		{
			if (parent_fallback != NULL)
			{
				MyProc->polar_is_backend_dedicated = true;
				elog(LOG, "polar native pooler set dedicated from shared memory oom(%d-%s-%s), use (%s-%s) instead",
					 parent ? parent->type : 0, parent ? parent->name : "null",
					 parent && parent->ident ? parent->ident : "null",
					 parent_fallback->name ? parent_fallback->name : "null",
					 parent_fallback->ident ? parent_fallback->ident : "null");

				ret = AllocSetContextCreateExtended(parent_fallback,
													name,
													minContextSize,
													initBlockSize,
													maxBlockSize);
			}
		}
		else
		{
			ret->fallback.parent_name = parent_fallback->name;
			ret->fallback.parent_ident = parent_fallback->ident;
			ret->fallback.minContextSize = minContextSize;
			ret->fallback.initBlockSize = initBlockSize;
			ret->fallback.maxBlockSize = maxBlockSize;
			ret->fallback.mcxt = NULL;
		}
	}
	else
	{
		return AllocSetContextCreateExtended(parent_fallback,
											 name,
											 minContextSize,
											 initBlockSize,
											 maxBlockSize);
	}

	return ret;
}

MemoryContext
polar_session_alloc_set_context_create(MemoryContext parent,
									   MemoryContext parent_fallback,
									   const char *name,
									   Size minContextSize,
									   Size initBlockSize,
									   Size maxBlockSize)
{
	if (POLAR_NP_NOT_DEDICATED())
		return polar_shmem_alloc_set_context_create_extended(parent,
															 parent_fallback,
															 name,
															 minContextSize,
															 initBlockSize,
															 maxBlockSize);
	else
		return AllocSetContextCreateExtended(parent_fallback,
											 name,
											 minContextSize,
											 initBlockSize,
											 maxBlockSize);
}


bool
polar_set_dedicate_from_oom(MemoryContext context)
{
	if (POLAR_NP_NOT_DEDICATED() &&
		context->type == T_ShmAllocSetContext)
	{
		MyProc->polar_is_backend_dedicated = true;
		elog(LOG, "polar native pooler set dedicated from shared memory oom(%d-%s-%s)",
			 context->type, context->name, context->ident ? context->ident : "null");
		return true;
	}
	return false;
}

/*
 * The private context that stands in for a shared one once the backend is
 * dedicated.  It goes under TopMemoryContext rather than under a context of
 * the fallback parent's name, which can be a statement's context, reset while
 * the shared one lives on.  It is reset and deleted with the shared one.
 */
bool
polar_get_local_memory_context(MemoryContext context)
{
	if (context->fallback.mcxt != NULL)
		return true;

	if (IsPolarDispatcher || context->fallback.parent_name == NULL)
		return false;

	context->fallback.mcxt = AllocSetContextCreateExtended(TopMemoryContext,
														   context->name,
														   context->fallback.minContextSize,
														   context->fallback.initBlockSize,
														   context->fallback.maxBlockSize);
	elog(DEBUG1, "polar native pooler use fallback memory %p for (%d-%s-%s)",
		 context->fallback.mcxt,
		 context->type, context->name, context->ident ? context->ident : "null");
	return true;
}

void
polar_delete_local_memory_context(MemoryContext context)
{
	MemoryContext last_context = context;

	while (NULL != context && MemoryContextIsValid(context))
	{
		if (context->type != T_ShmAllocSetContext)
		{
			elog(LOG, "polar_delete_local_memory_context(%s-%s)(%s-%s) before exist",
				 context->name, context->ident ? context->ident : "null",
				 last_context->name, last_context->ident ? last_context->ident : "null"
				);
			MemoryContextDelete(context);
			context = last_context;
		}
		last_context = context;
		context = polar_get_next_memory_context(context);
	}
}

MemoryContext
polar_get_next_memory_context(MemoryContext context)
{
	MemoryContext ret = NULL;

	Assert(MemoryContextIsValid(context));

	if (context->firstchild)
	{
		/* perfor first-depth search */
		ret = context->firstchild;
	}
	else if (context->nextchild)
	{
		/* goto next child if current context doesn't have a child */
		ret = context->nextchild;
	}
	else if (context->parent)
	{
		/*
		 * walk up on tree to first parent which has a next child, that parent
		 * context was already visited
		 */
		while (context)
		{
			context = context->parent;

			if (context == NULL)
			{
				/* we visited the whole context's tree */
				ret = NULL;
				break;
			}
			else if (context->nextchild)
			{
				ret = context->nextchild;
				break;
			}
		}
	}
	Assert(!ret || MemoryContextIsValid(ret));
	return ret;
}

static void
polar_check_memory_context(PolarSessionContext *session)
{
	MemoryContext context = session->memory_context;
	MemoryContext last_context = context;

	while (NULL != context && MemoryContextIsValid(context))
	{
		if (context->type != T_ShmAllocSetContext)
		{
			MyProc->polar_is_backend_dedicated = true;
			elog(LOG, "polar native pooler set dedicated from local memory(%s-%s)(%s-%s) under shared memory used after transaction finish",
				 context->name, context->ident ? context->ident : "null",
				 last_context->name, last_context->ident ? last_context->ident : "null"
				);
			return;
		}
		last_context = context;
		context = polar_get_next_memory_context(context);
	}

	context = TopMemoryContext;
	while (NULL != context && MemoryContextIsValid(context))
	{
		if (context->type == T_ShmAllocSetContext)
		{
			MyProc->polar_is_backend_dedicated = true;
			elog(LOG, "polar native pooler set dedicated from shared memory(%s-%s)(%s-%s) under local memory used after transaction finish",
				 context->name, context->ident ? context->ident : "null",
				 last_context->name, last_context->ident ? last_context->ident : "null"
				);
			return;
		}

		last_context = context;
		context = polar_get_next_memory_context(context);
	}
}

bool
polar_need_switch_session(void)
{
	if (!POLAR_NATIVE_POOLER_RUNNING())
		return false;

	if (IS_POLAR_SESSION_SHARED())
	{
		if (!IS_POLAR_BACKEND_SHARED())
			return false;

		/*
		 * The test behind the idle status of ReadyForQuery, on which the
		 * dispatcher frees the backend.  Not IsInTransactionBlock(): an
		 * extended-protocol Execute keeps that true until the next
		 * transaction starts.
		 */
		if (IsTransactionBlock())
			return false;

		polar_check_memory_context(polar_session());

		if (!IS_POLAR_BACKEND_SHARED())
			return false;
	}
	return true;
}

/*
 * Returns false if the settings of the session switched to could not all be
 * made again in this backend, which the session cannot go on without.
 */
bool
polar_switch_to_session(PolarSessionContext *session)
{
	bool		session_restored = true;

	if (polar_current_session != session)
	{
		PolarSessionContext *old_session = polar_current_session;
		slock_t    *lock = old_session->is_shared ?
			&old_session->holding_lock : &session->holding_lock;

		ELOG_PNP(DEBUG1, "polar_switch_to_session %p->%p, %d->%d, ntrans:%lu->%lu",
				 old_session, session,
				 old_session->session_id, session->session_id,
				 old_session->n_transactions, session->n_transactions);


		PG_TRY();
		{
			/*
			 * No interrupt may be pending once the lock is held, so that a
			 * cancel sent to the session being left is raised before it is
			 * left.  It is raised without the lock: a FATAL is reported to a
			 * client that may not be reading, while signallers spin.
			 */
			for (;;)
			{
				SpinLockAcquire(lock);
				held_switch_lock = lock;

				/*
				 * Inside the lock on purpose: t/018 holds a backend here to
				 * test exiting with it held.  A hold past the stuck-spinlock
				 * timeout, about two minutes, PANICs whoever spins on it.
				 */
				SIMPLE_FAULT_INJECTOR("polar_np_switch_locked");

				if (!INTERRUPTS_PENDING_CONDITION() ||
					!INTERRUPTS_CAN_BE_PROCESSED())
					break;

				polar_release_switch_lock();
				CHECK_FOR_INTERRUPTS();
			}

			if (old_session->is_shared)
			{
				bool		restored PG_USED_FOR_ASSERTS_ONLY;

				/*
				 * The backend's own values go back in any case; the session's
				 * are saved unless it closes or its restore was cut short.
				 * Saving fails only if a copy into the session's memory
				 * returns NULL, which MemoryContextAlloc() never does.
				 */
				polar_restoring_backend_gucs = true;
				restored = polar_session_guc_restore(old_session, false,
													 !old_session->will_close &&
													 !session_restore_pending);
				polar_restoring_backend_gucs = false;
				session_restore_pending = false;
				Assert(restored);

				session->current_pid = -1;
				MySessionPid = MyProcPid;
				MyProc->polar_session_pid = MySessionPid;
			}

			polar_current_session = session;
			pg_atomic_write_u32(&old_session->status, PNPE_IDLE);

			/*
			 * polar_get_session_backend_pid() takes no lock, so an active
			 * session must already name this backend.
			 */
			if (session->is_shared)
			{
				session->current_pid = MyProcPid;
				pg_write_barrier();
			}
			pg_atomic_write_u32(&session->status, PNPE_ACTIVE);

			if (session->is_shared)
			{
				MySessionPid = session->session_id;
				MyProc->polar_session_pid = MySessionPid;
			}
			polar_release_switch_lock();
		}
		PG_CATCH();
		{
			polar_restoring_backend_gucs = false;
			polar_release_switch_lock();
			PG_RE_THROW();
		}
		PG_END_TRY();

		/*
		 * Without the lock: this can read catalogs, and so wait for a table
		 * lock for as long as it is held, while signallers would spin.  The
		 * backend is still reading the command, so a cancel sent meanwhile is
		 * dropped, as one sent before the switch, and SIGTERM ends it as it
		 * would after.
		 */
		if (session->is_shared)
		{
			SIMPLE_FAULT_INJECTOR("polar_np_session_activated");

			/*
			 * Stays up after a restore cut short, until the leave that
			 * follows: the backend's settings are then a mix the session must
			 * not be saved with, whichever way the leave is reached.
			 */
			session_restore_pending = true;
			polar_session_info_init(session, old_session);
			session_restored = polar_session_guc_restore(session, true, false);
			if (session_restored)
				session_restore_pending = false;

			if (session_restored &&
				polar_np_session_schedule_policy == SESSION_SCHEDULE_DEDICATED &&
				POLAR_NP_NOT_DEDICATED())
			{
				MyProc->polar_is_backend_dedicated = true;
				elog(LOG, "polar native pooler set dedicated from polar_np_session_schedule_policy");
			}

			/*
			 * A library preloaded at backend startup could not be acted on
			 * when it was loaded, because the backend had no client yet. This
			 * is the first moment it has one.
			 */
			if (session_restored)
				polar_np_dedicate_for_preloaded_library();
		}
	}

	return session_restored;
}

/*
 * Releases the session lock polar_switch_to_session() holds, if any.
 */
void
polar_release_switch_lock(void)
{
	slock_t    *lock = held_switch_lock;

	if (lock != NULL)
	{
		held_switch_lock = NULL;
		SpinLockRelease(lock);
	}
}
