/*-------------------------------------------------------------------------
 *
 * test_polar_px_gucs.c
 *	  Lists built-in GUC parameters, including the hidden ones.
 *
 * pg_settings and SHOW ALL omit parameters marked GUC_NO_SHOW_ALL, so a
 * test cannot see from SQL whether every built-in parameter appears in the
 * PX synchronization lists.  This module walks get_guc_variables() and
 * returns the names of all built-in parameters whose context is above
 * PGC_SIGHUP, which is the set px_assign_sync_flag() processes.
 *
 * IDENTIFICATION
 *	  src/test/modules/test_polar_px_gucs/test_polar_px_gucs.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "fmgr.h"
#include "funcapi.h"
#include "nodes/pg_list.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/guc_tables.h"

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(test_polar_px_gucs_get_gucs);

/*
 * Returns the names of all built-in GUC parameters that px_assign_sync_flag()
 * classifies.  Custom parameters and placeholders are defined after
 * px_assign_sync_flag() runs, and parameters with context <= PGC_SIGHUP are
 * never classified, so both are skipped.
 */
Datum
test_polar_px_gucs_get_gucs(PG_FUNCTION_ARGS)
{
	FuncCallContext *funcctx;
	List	   *names;

	if (SRF_IS_FIRSTCALL())
	{
		MemoryContext oldcontext;
		struct config_generic **guc_vars;
		int			num_vars;

		funcctx = SRF_FIRSTCALL_INIT();
		oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

		guc_vars = get_guc_variables(&num_vars);
		names = NIL;
		for (int i = 0; i < num_vars; i++)
		{
			struct config_generic *conf = guc_vars[i];

			if (conf->group == CUSTOM_OPTIONS ||
				(conf->flags & GUC_CUSTOM_PLACEHOLDER))
				continue;
			if (conf->context <= PGC_SIGHUP)
				continue;

			names = lappend(names, pstrdup(conf->name));
		}
		pfree(guc_vars);

		funcctx->user_fctx = names;
		funcctx->max_calls = list_length(names);
		MemoryContextSwitchTo(oldcontext);
	}

	funcctx = SRF_PERCALL_SETUP();

	if (funcctx->call_cntr < funcctx->max_calls)
	{
		char	   *name = (char *) list_nth((List *) funcctx->user_fctx,
											 funcctx->call_cntr);

		SRF_RETURN_NEXT(funcctx, CStringGetTextDatum(name));
	}

	SRF_RETURN_DONE(funcctx);
}
