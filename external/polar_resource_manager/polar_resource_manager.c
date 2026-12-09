/*-------------------------------------------------------------------------
 *
 * polar_resource_manager.c
 *	  implemention of polar resource manager
 *
 * Copyright (c) 2026, Alibaba Group Holding Limited
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 * IDENTIFICATION
 *	  external/polar_resource_manager/polar_resource_manager.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include <sys/time.h>
#include <sys/vfs.h>
#include <unistd.h>

#include "miscadmin.h"
#include "pgstat.h"
#include "postmaster/bgworker.h"
#include "postmaster/interrupt.h"
#include "throttle_mem.h"
#include "tcop/tcopprot.h"
#include "storage/ipc.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/resowner.h"
#include "utils/timestamp.h"

PG_MODULE_MAGIC;

typedef enum rm_mem_policy
{
	NONE = 0,					/* do nothing */
	DEFAULT,					/* alternately release the memory of idle and
								 * active backends */
	CANCEL_ACTIVE,				/* terminate active backend or cancel query */
	TERMINATE_IDLE,				/* terminate idle backend */
	TERMINATE_ANY,				/* terminate any backend */
	TERMINATE_ANY_RANDOM		/* terminate any backend without checking rss */
} rm_mem_policy;

static const struct config_enum_entry policy_options[] =
{
	{"none", NONE, false},		/* do nothing */
	{"default", DEFAULT, false},	/* terminate idle sessions first and then
									 * terminate active sessions */
	{"cancel_query", CANCEL_ACTIVE, false}, /* cancel query active sessions */
	{"terminate_idle_backend", TERMINATE_IDLE, false},	/* only terminate idle
														 * sessions */
	{"terminate_any_backend", TERMINATE_ANY, false},	/* terminate any
														 * sessions */
	{"terminate_random_backend", TERMINATE_ANY_RANDOM, false},	/* terminate sessions
																 * without getting
																 * processes rss */
	{NULL, 0, false}
};

void		_PG_init(void);
void		polar_check_mem_exceed(void);

PGDLLEXPORT void polar_resource_manager_main(Datum arg);

static void polar_throttle_mem(Size mem_usage, Size mem_limit, bool force_evict);

static bool check_cgroupmem_prefix(char **newval, void **extra, GucSource source);

int			stat_interval = 500;
int			total_mem_request_rate = 80;
int			total_mem_limit_rate = 95;
int			total_mem_limit_remain_size = 262144;
int			idle_mem_limit_rate = 20;
bool		enable_terminate_active = true;
bool		enable_log = true;
int			idle_terminate_num = 50;
int			active_terminate_num = 10;
bool		enable_log_time = false;
bool		enable_resource_manager = true;
char	   *cgroup_mem_prefix_path = NULL;
int			mem_release_policy = DEFAULT;
int			pfsd_pid = InvalidPid;
bool		enable_account_otherproc = true;

bool
check_cgroupmem_prefix(char **newval, void **extra, GucSource source)
{
	char	   *rawname;

	/* support a null policy parameter */
	if (*newval == NULL || strlen(*newval) == 0)
	{
		GUC_check_errdetail("[polar_resource_manager] cgroup_mem_prefix_path could not be NULL.");
		return false;
	}

	/* Need a modifiable copy of string */
	rawname = pstrdup(*newval);
	sprintf(polar_cgroup_mem_path, "%s%s", rawname, CGROUPMEMFILE);
	sprintf(polar_cgroup_mem_limit_path, "%s%s", rawname, CGROUPMEM_LIMIT_FILE);

	/*
	 * Re-sync the cgroup version flag with the provided path before building
	 * the usage path.  When the default path is used, polar_cgroup_v2 is
	 * already set correctly by detect_cgroup_mem_prefix().  This assignment
	 * is only meaningful when the user overrides cgroup_mem_prefix_path
	 * manually: presence of memory.max (cgroup v2 only) determines the
	 * correct parsing mode for polar_get_ins_memorystat() and the correct
	 * usage file for polar_get_ins_memoryusage().
	 */
	polar_cgroup_v2 = (access(polar_cgroup_mem_limit_path, F_OK) == 0);

	/*
	 * cgroup v1 tracks per-cgroup memory use in memory.usage_in_bytes; cgroup
	 * v2 renamed that file to memory.current.
	 */
	sprintf(polar_cgroup_mem_usage_path, "%s%s", rawname,
			polar_cgroup_v2 ? CGROUPMEMUSAGEFILE_V2 : CGROUPMEMUSAGEFILE);

	pfree(rawname);

	return true;
}

/*
 * polar_resource_manager_main is the main entry-point for the background worker
 */
void
polar_resource_manager_main(Datum arg)
{
	/* Establish signal handlers before unblocking signals. */
	pqsignal(SIGHUP, SignalHandlerForConfigReload);
	pqsignal(SIGTERM, SignalHandlerForShutdownRequest);
	pqsignal(SIGINT, SIG_IGN);

	/* We're now ready to receive signals */
	BackgroundWorkerUnblockSignals();

	/* Set up a memory context and resource owner. */
	Assert(CurrentResourceOwner == NULL);

	CurrentResourceOwner = ResourceOwnerCreate(NULL, "resource manager");

	CurrentMemoryContext = AllocSetContextCreate(TopMemoryContext,
												 "resource manager", ALLOCSET_DEFAULT_SIZES);

	/* Make polar_resource_manager recognizable in pg_stat_activity */
	pgstat_report_appname("resource manager manager");

	ereport(LOG, (errmsg("[polar_resource_manager] resource manager started")));

	for (;;)
	{
		HandleMainLoopInterrupts();

		(void) WaitLatch(&MyProc->procLatch,
						 WL_LATCH_SET | WL_TIMEOUT | WL_EXIT_ON_PM_DEATH,
						 stat_interval,
						 PG_WAIT_EXTENSION);

		ResetLatch(&MyProc->procLatch);

		CHECK_FOR_INTERRUPTS();

		polar_check_mem_exceed();
	}

	ereport(LOG, (errmsg("[polar_resource_manager] resource manager shutting down")));

	proc_exit(0);
}

/*
 * Detect the cgroup version in use and return the appropriate
 * cgroup_mem_prefix_path default value.
 *
 * cgroup v1: memory stats are under /sys/fs/cgroup/memory/
 * cgroup v2: the process's actual cgroup is read from /proc/self/cgroup;
 *            memory.stat and memory.max live directly in that directory.
 *
 * Version is detected via statfs(2) on /sys/fs/cgroup: if the filesystem
 * type is CGROUP2_SUPER_MAGIC (0x63677270) it is v2, otherwise v1.
 * This is equivalent to: stat -fc %T /sys/fs/cgroup/ == "cgroup2fs"
 */
static const char *
detect_cgroup_mem_prefix(void)
{
#define CGROUP_MOUNT        "/sys/fs/cgroup"
#define CGROUP_SELF_FILE    "/proc/self/cgroup"
#define CGROUP2_SUPER_MAGIC 0x63677270

	static char cgroup_v2_prefix[MAXPGPATH];
	struct statfs buf;

	/*
	 * Check the filesystem type of /sys/fs/cgroup.  This is equivalent to
	 * `stat -fc %T /sys/fs/cgroup/`: cgroup2fs → v2, tmpfs → v1.
	 */
	if (statfs(CGROUP_MOUNT, &buf) != 0 || buf.f_type != CGROUP2_SUPER_MAGIC)
	{
		/* cgroup v1: memory controller is under /sys/fs/cgroup/memory/ */
		polar_cgroup_v2 = false;
		return "/sys/fs/cgroup/memory/";
	}

	/*
	 * cgroup v2 unified hierarchy: read the actual cgroup path of this
	 * process from /proc/self/cgroup.  Each line has the form:
	 * "0::/path/to/cgroup". The full path on disk is /sys/fs/cgroup + that
	 * relative path.
	 */
	{
		FILE	   *fp = fopen(CGROUP_SELF_FILE, "r");

		if (fp != NULL)
		{
			/*
			 * Each line has the form: "0::/path/to/cgroup, so MAXPGPATH
			 * buffer should be enough.
			 */
			char		line[MAXPGPATH];

			while (fgets(line, sizeof(line), fp) != NULL)
			{
				if (strncmp(line, "0::", 3) == 0)
				{
					char	   *cgroup_rel = line + 3;
					char	   *nl = strchr(cgroup_rel, '\n');
					char		stat_path[MAXPGPATH];

					if (nl)
						*nl = '\0';

					if (strcmp(cgroup_rel, "/") == 0)
						snprintf(cgroup_v2_prefix, MAXPGPATH,
								 "/sys/fs/cgroup/");
					else
						snprintf(cgroup_v2_prefix, MAXPGPATH,
								 "/sys/fs/cgroup%s/", cgroup_rel);

					snprintf(stat_path, MAXPGPATH, "%s%s",
							 cgroup_v2_prefix, CGROUPMEMFILE);

					if (access(stat_path, F_OK) == 0)
					{
						fclose(fp);
						polar_cgroup_v2 = true;
						return cgroup_v2_prefix;
					}
					break;
				}
			}
			fclose(fp);
		}
	}

	/*
	 * Fallback: statfs confirmed cgroup v2 but we couldn't resolve the
	 * process's specific cgroup path — use the root cgroup directory.
	 */
	polar_cgroup_v2 = true;
	snprintf(cgroup_v2_prefix, MAXPGPATH, "/sys/fs/cgroup/");
	return cgroup_v2_prefix;
}

/*
 * _PG_init gets called when the extension is loaded.
 */
void
_PG_init(void)
{
	BackgroundWorker worker;

	if (IsBinaryUpgrade)
	{
		return;
	}

	if (!process_shared_preload_libraries_in_progress)
	{
		ereport(ERROR, (errmsg("[polar_resource_manager] can only be loaded via shared_preload_libraries"),
						errhint("Add polar_resource_manager to the shared_preload_libraries "
								"configuration variable in postgresql.conf.")));
	}

	DefineCustomIntVariable(
							"polar_resource_manager.stat_interval",
							gettext_noop("stat interval ms of polar_resource_manager."),
							NULL,
							&stat_interval,
							500,
							10,
							10000,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | GUC_UNIT_MS | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.total_mem_request_rate",
							gettext_noop("evict resource manager which exceed limit when reach total_mem_request_rate."),
							NULL,
							&total_mem_request_rate,
							80,
							0,
							100,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.total_mem_limit_rate",
							gettext_noop("evict resource manager force limit when reach total_mem_limit_rate."),
							NULL,
							&total_mem_limit_rate,
							95,
							0,
							100,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.total_mem_limit_remain_size",
							gettext_noop("minimum memory size reserved by the instance."),
							NULL,
							&total_mem_limit_remain_size,
							262144,
							0,
							MAX_KILOBYTES,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | GUC_UNIT_KB | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.idle_mem_limit_rate",
							gettext_noop("evict idle backends force limit when reach idle_mem_limit_rate."),
							NULL,
							&idle_mem_limit_rate,
							20,
							0,
							100,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomBoolVariable(
							 "polar_resource_manager.enable_terminate_active",
							 "whether to terminate the active process or cancel query.",
							 NULL,
							 &enable_terminate_active,
							 true,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable(
							 "polar_resource_manager.enable_log",
							 "whether to open log.",
							 NULL,
							 &enable_log,
							 true,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.idle_terminate_num",
							gettext_noop("terminate idle process number."),
							NULL,
							&idle_terminate_num,
							50,
							0,
							INT32_MAX,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomIntVariable(
							"polar_resource_manager.active_terminate_num",
							gettext_noop("terminate active process number."),
							NULL,
							&active_terminate_num,
							10,
							0,
							INT32_MAX,
							PGC_SIGHUP,
							GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							NULL, NULL, NULL);

	DefineCustomBoolVariable(
							 "polar_resource_manager.enable_log_time",
							 "whether to open log time.",
							 NULL,
							 &enable_log_time,
							 true,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable(
							 "polar_resource_manager.enable_resource_manager",
							 "whether to open the resource manager process.",
							 NULL,
							 &enable_resource_manager,
							 true,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	DefineCustomStringVariable(
							   "polar_resource_manager.cgroup_mem_prefix_path",
							   gettext_noop("Directory containing cgroup memory statistics files."),
							   NULL,
							   &cgroup_mem_prefix_path,
							   detect_cgroup_mem_prefix(),
							   PGC_POSTMASTER,
							   GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							   check_cgroupmem_prefix, NULL, NULL);

	DefineCustomEnumVariable(
							 "polar_resource_manager.mem_release_policy",
							 gettext_noop("Memory release policy when the memory exceeds the limit.\n"
										  "Supports the following five policies: default, "
										  "terminate_idle_backend, "
										  "terminate_any_backend, terminate_random_backend."),
							 NULL,
							 &mem_release_policy,
							 DEFAULT,
							 policy_options,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable(
							 "polar_resource_manager.enable_account_otherproc",
							 "whether to account other processes rss, like pfsdaemon.",
							 NULL,
							 &enable_account_otherproc,
							 true,
							 PGC_SIGHUP,
							 GUC_SUPERUSER_ONLY | POLAR_GUC_IS_VISIBLE | POLAR_GUC_IS_CHANGABLE,
							 NULL, NULL, NULL);

	/* set up common data for all our workers */
	if (enable_resource_manager)
	{
		memset(&worker, 0, sizeof(BackgroundWorker));
		worker.bgw_flags = BGWORKER_SHMEM_ACCESS | BGWORKER_BACKEND_DATABASE_CONNECTION;
		worker.bgw_start_time = BgWorkerStart_ConsistentState;
		worker.bgw_restart_time = 1;

		worker.bgw_main_arg = Int32GetDatum(0);
		worker.bgw_notify_pid = 0;
		sprintf(worker.bgw_library_name, "polar_resource_manager");
		sprintf(worker.bgw_function_name, "polar_resource_manager_main");
		snprintf(worker.bgw_name, BGW_MAXLEN, "polar resource manager");
		snprintf(worker.bgw_type, BGW_MAXLEN, "polar resource manager");

		RegisterBackgroundWorker(&worker);
	}
}

/*
 * In order to minimize the number of processes be terminated,
 * we need to sort the processes by rss.
 */
static int
compare_proc_statm(const void *p, const void *q)
{
	const PolarProcStatm *a = (const PolarProcStatm *) p;
	const PolarProcStatm *b = (const PolarProcStatm *) q;

	if (*(a->procnorss) < *(b->procnorss))
		return 1;
	else if (*(a->procnorss) > *(b->procnorss))
		return -1;
	else
		return 0;
}

/*
 * Terminate backend and return the process rss.
 * Send SIGUSR2 to the process to detect interrupts during palloc.
 * Send SIGTERM to the process to terminate the process.
 */
void
terminate_backend(PolarProcStatm *cur_proc, Size *rss_release)
{
	if (PidIsInvalid(cur_proc->pid) || *cur_proc->procnorss == 0)
		return;

	/* Enable alloc check interrupts */
	kill(cur_proc->pid, SIGUSR2);

	/* Release memory with terminate process */
	kill(cur_proc->pid, SIGTERM);

	*rss_release = *cur_proc->procnorss;

	if (enable_log)
		ereport(LOG, (errmsg("[polar_resource_manager] terminate process %d release memory %lu bytes", cur_proc->pid, *rss_release)));
}

/*
 * Cancel query and return the process rss.
 * Due to the interval between sending the signal and releasing the memory,
 * the rss here is not the actual freed memory size.
 * Send SIGUSR2 to the process to detect interrupts during palloc.
 * Send SIGINT to the process to cancel query.
 */
void
cancel_query(PolarProcStatm *cur_proc, Size *rss_release)
{
	if (PidIsInvalid(cur_proc->pid) || *cur_proc->procnorss == 0)
		return;

	/* Enable alloc check interrupts */
	kill(cur_proc->pid, SIGUSR2);

	/* Release memory with terminate process */
	kill(cur_proc->pid, SIGINT);

	*rss_release = *cur_proc->procnorss;

	if (enable_log)
		ereport(LOG, (errmsg("[polar_resource_manager] cancel query for process %d release memory %lu bytes", cur_proc->pid, *rss_release)));
}

/*
 * Release process memory according to the memory release policy.
 */
Size
mem_release(PolarProcStatm *allprocs, int num_allprocs, Size exceed_size, int policy)
{
	int			i = 0;
	Size		release_rsssize = 0;

	switch (policy)
	{
		case DEFAULT:

			/*
			 * The idle process will be released first, as is the default
			 * policy. If the memory limit is exceeded after all idle
			 * processes have released memory, the active process will be
			 * released until the memory limit is not exceeded.
			 */
			for (i = 0; i < num_allprocs; i++)
			{
				PolarProcStatm *curproc = &allprocs[i];
				Size		curp_rss = 0;

				/* Terminate the idle sessions */
				if (curproc->procstate == RM_TBLOCK_DEFAULT)
				{
					terminate_backend(curproc, &curp_rss);
					release_rsssize += curp_rss;

					/*
					 * Stop freeing memory if memory is no longer exceeding
					 * the limit
					 */
					if (exceed_size < release_rsssize)
						break;
				}
			}

			/* Check if the memory limit is exceeded */
			if (exceed_size < release_rsssize)
				break;

			for (i = 0; i < num_allprocs; i++)
			{
				PolarProcStatm *curproc = &allprocs[i];
				Size		curp_rss = 0;

				/* Terminate the active sessions */
				if (curproc->procstate == RM_TBLOCK_INPROGRESS)
				{
					terminate_backend(curproc, &curp_rss);
					release_rsssize += curp_rss;

					/*
					 * Stop freeing memory if memory is no longer exceeding
					 * the limit
					 */
					if (exceed_size < release_rsssize)
						break;
				}
			}

			break;

		case CANCEL_ACTIVE:
			/* cancel the active backends */
			for (i = 0; i < num_allprocs; i++)
			{
				PolarProcStatm *curproc = &allprocs[i];
				Size		curp_rss = 0;

				/* Cancel query the active sessions */
				if (curproc->procstate == RM_TBLOCK_INPROGRESS)
				{
					cancel_query(curproc, &curp_rss);
					release_rsssize += curp_rss;

					/*
					 * Stop freeing memory if memory is no longer exceeding
					 * the limit
					 */
					if (exceed_size < release_rsssize)
						break;
				}
			}

			break;

		case TERMINATE_IDLE:
			/* terminate the idle backends */
			for (i = 0; i < num_allprocs; i++)
			{
				PolarProcStatm *curproc = &allprocs[i];
				Size		curp_rss = 0;

				/* Terminate the idle sessions */
				if (curproc->procstate == RM_TBLOCK_DEFAULT)
				{
					terminate_backend(curproc, &curp_rss);
					release_rsssize += curp_rss;

					/*
					 * Stop freeing memory if memory is no longer exceeding
					 * the limit
					 */
					if (exceed_size < release_rsssize)
						break;
				}
			}

			break;

		case TERMINATE_ANY:
			/* terminate all the backends */
			for (i = 0; i < num_allprocs; i++)
			{
				PolarProcStatm *curproc = &allprocs[i];
				Size		curp_rss = 0;

				/* Terminate the all sessions */
				terminate_backend(curproc, &curp_rss);
				release_rsssize += curp_rss;

				/*
				 * Stop freeing memory if memory is no longer exceeding the
				 * limit
				 */
				if (exceed_size < release_rsssize)
					break;
			}

			break;

		case NONE:				/* do nothing */
			break;
		default:				/* do nothing */
			break;
	}

	if (enable_log)
		ereport(LOG, (errmsg("[polar_resource_manager] Under the memory release policy %d,"
							 " a total of %lu bytes of memory is released.", policy, release_rsssize)));

	return release_rsssize;
}

/*
 * Terminate sessions without getting processes rss.
 */
static void
polar_throttle_mem_random(Size mem_usage, Size mem_limit, int procstate, int num_backends)
{
	int			curr_backend = 0;
	Size	   *procrss = NULL;
	PolarProcStatm *allprocs = NULL;
	int			num_allprocs = 0;
	int			num_backend_proc = 0;

	procrss = (Size *) palloc0(sizeof(Size) * POLAR_TOTALPROCS);
	allprocs = (PolarProcStatm *) palloc0(sizeof(PolarProcStatm) * POLAR_TOTALPROCS);

	/* Get user session informations */
	polar_get_all_backendid_memstatm(allprocs, procrss, &num_allprocs);

	/* Release memory for processes according to user settings */
	for (curr_backend = 0; curr_backend < num_allprocs; curr_backend++)
	{
		PolarProcStatm *curproc = &allprocs[curr_backend];

		if (curproc->procstate == procstate)
		{
			/* Enable alloc check interrupts */
			kill(curproc->pid, SIGUSR2);

			/* Release memory with terminate process */
			kill(curproc->pid, SIGTERM);

			num_backend_proc++;
		}

		/* Stop freeing memory after exceeding user settings */
		if (num_backend_proc >= num_backends)
			break;
	}

	pfree(allprocs);
	pfree(procrss);
}

static void
polar_throttle_mem(Size mem_usage, Size mem_limit, bool force_evict)
{
	int			curr_backend = 0;
	Size	   *procrss = NULL;
	PolarProcStatm *allprocs = NULL;
	int			num_allprocs = 0;
	Size		exceed_size = mem_usage - mem_limit;

	procrss = (Size *) palloc0(sizeof(Size) * POLAR_TOTALPROCS);
	allprocs = (PolarProcStatm *) palloc0(sizeof(PolarProcStatm) * POLAR_TOTALPROCS);

	/* Get user session informations */
	polar_get_all_backendid_memstatm(allprocs, procrss, &num_allprocs);

	/* Get rss of all user sessions */
	for (curr_backend = 0; curr_backend < num_allprocs; curr_backend++)
	{
		PolarProcStatm *aprocstat = &allprocs[curr_backend];

		if (polar_get_procrss_by_pidstatm(aprocstat->pid, aprocstat->procstate, aprocstat->procnorss))
		{
			elog(DEBUG1, "[polar_resource_manager] Failed to get backend pid %d mem info", aprocstat->pid);
		}
	}

	pg_qsort(allprocs, num_allprocs, sizeof(PolarProcStatm), compare_proc_statm);

	if (force_evict)
	{
		/*
		 * In order to avoid all connection disconnections caused by OOM,
		 * perform forced release of memory
		 */
		mem_release(allprocs, num_allprocs, exceed_size, mem_release_policy);
	}

	pfree(allprocs);
	pfree(procrss);
}

/*
 * Backoff state for "Failed to get the instance memory usage" warnings.
 * The first failure is reported immediately; subsequent failures are
 * reported with exponentially increasing intervals (30s, 60s, 120s, ...)
 * up to a maximum of 600s (10 minutes).  A successful read resets the
 * backoff so the next failure is reported immediately again.
 */
#define MEM_WARN_BACKOFF_INIT_MS	(30 * 1000)
#define MEM_WARN_BACKOFF_MAX_MS		(600 * 1000)

static TimestampTz mem_warn_last_report = 0;
static int	mem_warn_backoff_ms = 0;
static int	mem_warn_suppressed = 0;

/*
 * Report a memory-stat read failure with exponential backoff.
 */
static void
report_memstat_failure(void)
{
	TimestampTz now = GetCurrentTimestamp();

	if (mem_warn_last_report == 0 ||
		TimestampDifferenceExceeds(mem_warn_last_report, now, mem_warn_backoff_ms))
	{
		if (mem_warn_suppressed > 0)
			elog(WARNING, "Failed to get the instance memory usage "
				 "(%d identical warnings suppressed since last report)",
				 mem_warn_suppressed);
		else
			elog(WARNING, "Failed to get the instance memory usage");

		mem_warn_suppressed = 0;
		mem_warn_last_report = now;

		/* Exponential backoff: 30s -> 60s -> 120s -> 240s -> 480s -> 600s */
		if (mem_warn_backoff_ms == 0)
			mem_warn_backoff_ms = MEM_WARN_BACKOFF_INIT_MS;
		else
			mem_warn_backoff_ms = Min(mem_warn_backoff_ms * 2,
									  MEM_WARN_BACKOFF_MAX_MS);
	}
	else
		mem_warn_suppressed++;
}

/*
 * Finding pfsdaemon by name reads /proc/<pid>/stat of every process on the
 * host (or in the container), so while it is not running, look for it again
 * only after this interval rather than on every check.
 */
#define PFSD_RESCAN_INTERVAL_MS		(60 * 1000)

static TimestampTz pfsd_next_scan = 0;

/*
 * Return the pfsdaemon rss, or 0 if it is not accounted or not running.
 */
static Size
get_pfsd_rss(void)
{
	Size		rss = 0;

	if (!enable_account_otherproc)
		return 0;

	if (PidIsInvalid(pfsd_pid) && pfsd_next_scan != 0 &&
		GetCurrentTimestamp() < pfsd_next_scan)
		return 0;

	if (polar_get_procrss_by_name("(pfsdaemon)", &pfsd_pid, &rss) != 0)
	{
		pfsd_pid = InvalidPid;
		pfsd_next_scan = TimestampTzPlusMilliseconds(GetCurrentTimestamp(),
													 PFSD_RESCAN_INTERVAL_MS);
		elog(DEBUG1, "Failed to get the pfsdaemon rss");
		return 0;
	}

	return rss;
}

/*
 * check ins memory
 */
void
polar_check_mem_exceed(void)
{
	Size		pfsd_rss = 0;
	Size		ins_rss_limit = 0;
	Size		ins_mem_limit = 0;
	Size		db_engine_mem_usage = 0;
	Size		ins_mem_usage = 0;
	Size		ins_rss = 0;
	Size		ins_mapped_file = 0;

	/* memory.usage_in_bytes (v1) / memory.current (v2) */
	Size		cgroup_memory_usage = 0;

	/* Get instance memory limit and memory usage */
	if (polar_get_ins_memorystat(&ins_rss, &ins_mapped_file, &ins_rss_limit) != 0)
	{
		report_memstat_failure();
		return;
	}

	/* Success — reset backoff so the next failure is reported immediately */
	mem_warn_last_report = 0;
	mem_warn_backoff_ms = 0;
	mem_warn_suppressed = 0;

	/* Without a cgroup memory limit there is nothing to enforce */
	if (ins_rss_limit >= POLAR_CGROUP_MEM_UNLIMITED)
		return;

	if (polar_get_ins_memoryusage(&cgroup_memory_usage) != 0)
	{
		elog(WARNING, "Failed to get the instance memory usage");
		return;
	}

	pfsd_rss = get_pfsd_rss();

	/* Calculate memory limit, memory request and memory usage */
	ins_mem_limit = Min(ins_rss_limit / 100 * total_mem_limit_rate, ins_rss_limit - total_mem_limit_remain_size * 1024);
	/* mapped_file is generated by DSM */
	db_engine_mem_usage = ins_rss + ins_mapped_file;
	ins_mem_usage = ins_rss + ins_mapped_file + pfsd_rss;

	/* Instance memory usage include pfsd. */
	ins_mem_usage = db_engine_mem_usage + pfsd_rss;

	/*
	 * The existence of an OS kernel bug can cause accounting leaks in
	 * mapped_file, leading to the resource manager mistakenly killing
	 * processes. Therefore, when the combined size of mapped_file and RSS
	 * exceeds memory usage, no restriction handling will be applied.
	 */
	if (db_engine_mem_usage > cgroup_memory_usage)
		return;

	/*
	 * total mem usage reach mem limit evict resource manager to release
	 * exceed_rss memory
	 */
	/* priority to release resource manager which exceed limit */
	/* After setting the random policy, other release methods will be shielded */
	if (mem_release_policy == TERMINATE_ANY_RANDOM && ins_mem_usage > ins_mem_limit)
	{
		if (enable_log)
			ereport(LOG, (errmsg("[polar_resource_manager] For Random Policy: Instance memory usage database memory %lu bytes, "
								 "database dynamic shared memory %lu bytes, pfsd memory %lu bytes",
								 ins_rss, ins_mapped_file, pfsd_rss)));

		/* The idle process will be released first */
		polar_throttle_mem_random(ins_mem_usage, ins_mem_limit, RM_TBLOCK_DEFAULT, idle_terminate_num);

		/*
		 * Since the memory size of the process is not obtained under the
		 * random policy, it is necessary to obtain the instance memory usage
		 * again to determine whether to release the active sessions.
		 */
		if (polar_get_ins_memorystat(&ins_rss, &ins_mapped_file, &ins_rss_limit) != 0)
		{
			report_memstat_failure();
			return;
		}

		pfsd_rss = get_pfsd_rss();

		ins_mem_usage = ins_rss + ins_mapped_file + pfsd_rss;

		/* If the memory still exceeds the limit, release the active session */
		if (ins_mem_usage > ins_mem_limit)
			polar_throttle_mem_random(ins_mem_usage, ins_mem_limit, RM_TBLOCK_INPROGRESS, active_terminate_num);
	}
	else if (ins_mem_usage > ins_mem_limit)
	{
		/*
		 * When the memory is larger than the memory limit, it will perform
		 * the forced release memory mode.
		 */
		if (enable_log)
			ereport(LOG, (errmsg("[polar_resource_manager] For Limit: Instance memory usage database memory %lu bytes, "
								 "database dynamic shared memory %lu bytes, pfsd memory %lu bytes",
								 ins_rss, ins_mapped_file, pfsd_rss)));

		polar_throttle_mem(ins_mem_usage, ins_mem_limit, true);
	}
}
