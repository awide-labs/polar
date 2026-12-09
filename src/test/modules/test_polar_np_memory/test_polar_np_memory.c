/*-------------------------------------------------------------------------
 *
 * test_polar_np_memory.c
 *	  Test code for Native Pooler session memory.
 *
 * IDENTIFICATION
 *	  src/test/modules/test_polar_np_memory/test_polar_np_memory.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "fmgr.h"
#include "funcapi.h"
#include "nodes/memnodes.h"
#include "storage/polar_session_context.h"
#include "storage/proc.h"
#include "utils/builtins.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;

#define CHUNK_SIZE	64

/*
 * Whether chunk, once filled with c over CHUNK_SIZE bytes in the session's
 * memory, is now in the private fallback with its bytes unchanged.
 */
static void
report(ReturnSetInfo *rsinfo, const char *path, MemoryContext session,
	   char *chunk, char c)
{
	Datum		values[3];
	bool		nulls[3] = {false, false, false};
	bool		intact = true;
	int			i;

	for (i = 0; i < CHUNK_SIZE; i++)
		intact &= chunk[i] == c;

	values[0] = CStringGetTextDatum(path);
	values[1] = BoolGetDatum(session->fallback.mcxt != NULL &&
							 GetMemoryChunkContext(chunk) == session->fallback.mcxt);
	values[2] = BoolGetDatum(intact);
	tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, values, nulls);
}

/*
 * Resizes two chunks of the shared session's memory, allocated while the
 * backend is pooled, the two ways a chunk leaves the pool: "full" grows past
 * the whole pool, which dedicates the backend; "dedicated" then grows by
 * what the pool still has room for.
 */
PG_FUNCTION_INFO_V1(test_polar_np_repalloc);
Datum
test_polar_np_repalloc(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	MemoryContext session;
	Size		pool = (Size) polar_np_shared_memory_size * 1024;
	char	   *full;
	char	   *dedicated;

	InitMaterializedSRF(fcinfo, 0);

	if (!IS_POLAR_SESSION_SHARED() || !IS_POLAR_BACKEND_SHARED())
		elog(ERROR, "must run in a shared session on a pooled backend");

	session = polar_session()->memory_context;
	if (session->type != T_ShmAllocSetContext)
		elog(ERROR, "session memory is not shared");
	if (!AllocSizeIsValid(pool + 1))
		elog(ERROR, "polar_np_shared_memory_size is too large for this test");

	full = MemoryContextAlloc(session, CHUNK_SIZE);
	dedicated = MemoryContextAlloc(session, CHUNK_SIZE);
	memset(full, 'f', CHUNK_SIZE);
	memset(dedicated, 'd', CHUNK_SIZE);

	full = repalloc(full, pool + 1);
	if (IS_POLAR_BACKEND_SHARED())
		elog(ERROR, "backend not dedicated");
	dedicated = repalloc(dedicated, 2 * CHUNK_SIZE);

	report(rsinfo, "full", session, full, 'f');
	report(rsinfo, "dedicated", session, dedicated, 'd');

	pfree(full);
	pfree(dedicated);

	return (Datum) 0;
}

static void
report_reset(ReturnSetInfo *rsinfo, const char *path, MemoryContext fallback)
{
	Datum		values[2];
	bool		nulls[2] = {false, false};

	values[0] = CStringGetTextDatum(path);
	values[1] = BoolGetDatum(fallback->isReset);
	tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, values, nulls);
}

/*
 * Whether a reset of a shared context empties its fallback, after the two
 * ways a chunk gets there: "full" is larger than the whole pool, which
 * dedicates the backend; "dedicated" is then allocated in the shared context.
 */
PG_FUNCTION_INFO_V1(test_polar_np_reset);
Datum
test_polar_np_reset(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	MemoryContext shared;
	Size		pool = (Size) polar_np_shared_memory_size * 1024;

	InitMaterializedSRF(fcinfo, 0);

	if (!IS_POLAR_SESSION_SHARED() || !IS_POLAR_BACKEND_SHARED())
		elog(ERROR, "must run in a shared session on a pooled backend");
	if (!AllocSizeIsValid(pool + 1))
		elog(ERROR, "polar_np_shared_memory_size is too large for this test");

	shared = polar_shmem_alloc_set_context_create_extended(polar_session()->memory_context,
														   TopMemoryContext,
														   "test_polar_np_reset",
														   ALLOCSET_SMALL_SIZES);
	if (shared->type != T_ShmAllocSetContext)
		elog(ERROR, "context is not shared");

	(void) MemoryContextAlloc(shared, pool + 1);
	if (IS_POLAR_BACKEND_SHARED() || shared->fallback.mcxt == NULL)
		elog(ERROR, "backend not dedicated");
	MemoryContextReset(shared);
	report_reset(rsinfo, "full", shared->fallback.mcxt);

	(void) MemoryContextAlloc(shared, CHUNK_SIZE);
	MemoryContextReset(shared);
	report_reset(rsinfo, "dedicated", shared->fallback.mcxt);

	MemoryContextDelete(shared);

	return (Datum) 0;
}
