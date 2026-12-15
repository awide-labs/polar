/*-------------------------------------------------------------------------
 *
 * polar_logindex.c
 *	  Implementation of parse xlog states and replay.
 *
 * Copyright (c) 2022, Alibaba Group Holding Limited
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
 *	  src/backend/access/logindex/polar_logindex.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <sys/stat.h>
#include <unistd.h>

#include "access/hash.h"
#include "access/polar_fullpage.h"
#include "access/polar_logindex.h"
#include "access/slru.h"
#include "access/timeline.h"
#include "access/transam.h"
#include "access/xlogdefs.h"
#include "common/hashfn.h"
#include "miscadmin.h"
#include "pgstat.h"
#include "port/atomics.h"
#include "port/pg_crc32c.h"
#include "postmaster/startup.h"
#include "storage/fd.h"
#include "utils/injection_point.h"
#include "utils/memutils.h"

log_index_table_flushable_hook_type polar_logindex_table_flushable_hook = NULL;

int			polar_logindex_table_batch_size = 100;
int			polar_max_logindex_files;
int			polar_trace_logindex_messages = LOG;

static log_index_io_err_t logindex_io_err = 0;
static int	logindex_errno = 0;

static void log_index_insert_new_item(log_index_lsn_info lsn_info, log_index_mem_table table, uint32 key, log_seg_id_t new_item_id);
static void log_index_insert_new_seg(log_index_mem_table table, log_seg_id_t head, log_seg_id_t seg_id, log_index_lsn_info lsn_info);

bool
polar_logindex_check_state(log_index_snapshot logindex_snapshot, uint32 state)
{
	return pg_atomic_read_u32(&logindex_snapshot->state) & state;
}

MemoryContext
polar_logindex_memory_context(void)
{
	static MemoryContext context = NULL;

	if (context == NULL)
	{
		context = AllocSetContextCreate(TopMemoryContext,
										"logindex snapshot mem context",
										ALLOCSET_DEFAULT_SIZES);
		MemoryContextAllowInCriticalSection(context, true);
	}

	return context;
}

XLogRecPtr
log_index_item_max_lsn(log_index_table_t *table, log_item_head_t *item)
{
	log_item_seg_t *seg;

	if (item->head_seg == item->tail_seg)
		return LOG_INDEX_SEG_MAX_LSN(table, item);

	seg = log_index_item_seg(table, item->tail_seg);
	POLAR_ASSERT_PANIC(seg != NULL);

	return LOG_INDEX_SEG_MAX_LSN(table, seg);
}

static Size
log_index_mem_tbl_shmem_size(uint64 logindex_mem_tbl_size)
{
	Size		size = offsetof(log_index_snapshot_t, mem_table);

	size = add_size(size, mul_size(sizeof(log_index_mem_table_t), logindex_mem_tbl_size));

	size = MAXALIGN(size);

	/* The number of logindex memory table is at least 3 */
	if (logindex_mem_tbl_size < 3)
		elog(FATAL, "The number=%ld of logindex memory table is less than 3", logindex_mem_tbl_size);
	else
		ereport(LOG, (errmsg("The total log index memory table size is %ld", size)));

	return size;
}

static Size
log_index_bloom_shmem_size(int bloom_blocks)
{
	Size		size = SimpleLruShmemSize(bloom_blocks, 0);

	return MAXALIGN(size);
}

static Size
log_index_lwlock_shmem_size(uint64 logindex_mem_tbl_size)
{
	Size		size = mul_size(sizeof(LWLockPadded), LOG_INDEX_LWLOCK_NUM(logindex_mem_tbl_size));

	return MAXALIGN(size);
}

Size
polar_logindex_shmem_size(uint64 logindex_mem_tbl_size, int bloom_blocks)
{
	Size		size = 0;

	size = add_size(size, log_index_mem_tbl_shmem_size(logindex_mem_tbl_size));

	size = add_size(size, log_index_bloom_shmem_size(bloom_blocks));

	size = add_size(size, log_index_lwlock_shmem_size(logindex_mem_tbl_size));

	return CACHELINEALIGN(size);
}

static bool
log_index_table_saved_before_promote(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	log_index_promoted_info_t *promoted_info = &logindex_snapshot->promoted_info;
	bool		saved = false;

	if (unlikely(promoted_info->old_primary_saved_max_tid != LOG_INDEX_TABLE_INVALID_ID))
	{
		saved = LOG_INDEX_MEM_TBL_TID(table) <= promoted_info->old_primary_saved_max_tid;

		if (LOG_INDEX_MEM_TBL_TID(table) == promoted_info->old_primary_saved_max_tid)
		{
			if (table->data.max_lsn != promoted_info->old_primary_saved_max_lsn)
				elog(PANIC, "promote last table max_lsn=%lX, max lsn saved by old primary is %lX",
					 table->data.max_lsn, promoted_info->old_primary_saved_max_lsn);
		}

	}

	return saved;
}

bool
polar_logindex_table_flushable(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	if (!RecoveryInProgress())
		return GetFlushRecPtr(NULL) > table->data.max_lsn;
	else
		return polar_get_xlog_replay_recptr_nolock() > table->data.max_lsn;

}

static bool
log_index_table_flushable(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	if (polar_logindex_table_flushable_hook)
		return polar_logindex_table_flushable_hook(logindex_snapshot, table);
	else
		return polar_logindex_table_flushable(logindex_snapshot, table);
}

static bool
log_index_flush_table(log_index_snapshot logindex_snapshot, XLogRecPtr checkpoint_lsn, bool flush_active)
{
	log_index_mem_table table;
	LWLock	   *lock;
	log_index_meta_t *meta = &logindex_snapshot->meta;
	uint32		mid;
	bool		need_flush;
	bool		succeed = true;
	int			flushed = 0;
	bool		write_done = false;
	static XLogRecPtr last_flush_max_lsn = InvalidXLogRecPtr;

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	mid = meta->max_idx_table_id % logindex_snapshot->mem_tbl_size;
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

	do
	{
		log_idx_table_id_t tid = LOG_INDEX_TABLE_INVALID_ID;
		XLogRecPtr	table_min_lsn,
					table_max_lsn;

		table = LOG_INDEX_MEM_TBL(mid);

		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE ||
			(flush_active &&
			 LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE &&
			 !LOG_INDEX_MEM_TBL_IS_NEW(table)))
		{
			lock = LOG_INDEX_MEM_TBL_LOCK(table);
			LWLockAcquire(lock, LW_EXCLUSIVE);

			/* Nothing to change since last flush table */
			if (flush_active &&
				LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE &&
				last_flush_max_lsn == table->data.max_lsn &&
				!LOG_INDEX_MEM_TBL_IS_NEW(table))
			{
				LWLockRelease(lock);
				write_done = true;
				break;
			}

			/*
			 * Check state again, it may be force flushed by other process.
			 * During crash recovery GetFlushRecPtr return invalid value, so
			 * we compare with GetXLogReplayRecPtr().
			 */
			if ((LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE ||
				 LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE)
				&& log_index_table_flushable(logindex_snapshot, table))
			{
				/*
				 * After promoting don't write table which was flushed by
				 * previous primary
				 */
				if (log_index_table_saved_before_promote(logindex_snapshot, table))
				{
					/* Only inactive table can set FLUSHED */
					if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE)
						LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_FLUSHED);

					succeed = true;
				}
				else
					succeed = log_index_write_table(logindex_snapshot, table);

				if (succeed)
				{
					/* save last flush logindex max_lsn for active table */
					if (flush_active)
						last_flush_max_lsn = table->data.max_lsn;

					flushed++;
					tid = LOG_INDEX_MEM_TBL_TID(table);
					table_max_lsn = table->data.max_lsn;
					table_min_lsn = table->data.min_lsn;

					ereport(polar_trace_logindex(DEBUG4), (errmsg("flush logindex tid=%ld,min_lsn=%lX,max_lsn=%lX", tid, table_min_lsn, table_max_lsn),
														   errhidestmt(true),
														   errhidecontext(true)));
				}
			}

			LWLockRelease(lock);
		}

		/*
		 * If checkpoint lsn is valid we will flush all table which state is
		 * INACTIVE and table's lsn is smaller than checkpoint lsn. If
		 * consistent lsn is larger than max saved logindex lsn, we will try
		 * to flush table until saved logindex lsn is larger than consistent
		 * lsn. Otherwise we will try to flush all INACTIVE table, but don't
		 * flush table number more than polar_logindex_table_batch_size.
		 */
		SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
		table = LOG_INDEX_MEM_TBL_ACTIVE();

		need_flush = LOG_INDEX_MEM_TBL_TID(table) > (meta->max_idx_table_id + 1);

		if (need_flush)
		{
			if (XLogRecPtrIsInvalid(checkpoint_lsn))
			{
				need_flush = flushed < polar_logindex_table_batch_size;
			}
			else
			{
				need_flush = (checkpoint_lsn > meta->max_lsn
							  && !(checkpoint_lsn >= table->data.min_lsn && checkpoint_lsn <= table->data.max_lsn));
			}
		}
		else
			write_done = true;

		mid = meta->max_idx_table_id;
		SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

		mid %= logindex_snapshot->mem_tbl_size;
	}
	while (need_flush);

	return write_done;
}

static bool
log_index_primary_bg_write(log_index_snapshot logindex_snapshot)
{
	return log_index_flush_table(logindex_snapshot, InvalidXLogRecPtr, false);
}

void
polar_logindex_flush_table(log_index_snapshot logindex_snapshot, XLogRecPtr checkpoint_lsn, bool flush_active)
{
	log_index_flush_table(logindex_snapshot, checkpoint_lsn, flush_active);
}

void
polar_logindex_invalid_bloom_cache(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid)
{
	int			pageno = LOG_INDEX_TBL_BLOOM_PAGE_NO(tid);

	polar_slru_invalid_page(&logindex_snapshot->bloom_ctl, pageno);
}

static bool
polar_logindex_local_cache_scan_callback(polar_local_cache cache, char *cache_file, uint64 segno)
{
	uint64		cur_segno = 0;
	char		suffix[5] = {0};
	polar_cache_io_error io_error;

	if (sscanf(cache_file, "%016lX%4s", &cur_segno, suffix) == 2 && strcmp(suffix, ".tbl") == 0)
	{
		if (cur_segno > 0 && cur_segno < segno)
		{
			if (!polar_local_cache_remove(cache, cur_segno, &io_error))
				polar_local_cache_report_error(cache, &io_error, LOG);
		}
	}

	return true;
}

static void
polar_logindex_truncate_local_cache(log_index_snapshot logindex_snapshot, uint64 segno)
{
	static uint64_t last_min_segno = 0;

	if (segno != 0 && logindex_snapshot->segment_cache)
	{
		if (last_min_segno < segno)
		{
			polar_local_cache_scan(
								   logindex_snapshot->segment_cache,
								   polar_logindex_local_cache_scan_callback,
								   segno);
			last_min_segno = segno;
		}
	}
}

static void
log_index_update_replica_table_state(log_index_snapshot logindex_snapshot, log_idx_table_id_t max_saved_tid)
{
	uint32		mid,
				start_mid;
	log_index_mem_table table;
	LWLock	   *lock;
	bool		need_flush = false;

	if (max_saved_tid == LOG_INDEX_TABLE_INVALID_ID)
		return;

	start_mid = (max_saved_tid - 1) % logindex_snapshot->mem_tbl_size;
	mid = start_mid;

	/* Update table state from maximum saved table to maximum table in memory */
	do
	{
		table = LOG_INDEX_MEM_TBL(mid);
		lock = LOG_INDEX_MEM_TBL_LOCK(table);

		need_flush = LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE;

		if (need_flush)
		{
			LWLockAcquire(lock, LW_EXCLUSIVE);

			/* Check state again, it may be force flushed by other process */
			if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE
				&& LOG_INDEX_MEM_TBL_TID(table) <= max_saved_tid)
			{
				polar_logindex_invalid_bloom_cache(logindex_snapshot, LOG_INDEX_MEM_TBL_TID(table));
				LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_FLUSHED);
			}

			LWLockRelease(lock);
		}
		/* All the inactive tables in memory are arranged one by one. */
		else
			break;

		mid = LOG_INDEX_MEM_TBL_PREV_ID(mid);
	}
	while (mid != start_mid);
}

static bool
log_index_replica_bg_write(log_index_snapshot logindex_snapshot)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_idx_table_id_t max_tid,
				max_saved_tid = LOG_INDEX_TABLE_INVALID_ID;
	static log_idx_table_id_t last_max_table_id = 0;
	uint64		fresh_min_segno = 0;

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	max_tid = logindex_snapshot->max_idx_table_id;
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

	if (max_tid == last_max_table_id)
	{
		/*
		 * Return true if no new table is added and no table state need to be
		 * updated
		 */
		return true;
	}

	last_max_table_id = max_tid;

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	if (log_index_get_meta(logindex_snapshot, meta))
	{
		max_saved_tid = meta->max_idx_table_id;
		fresh_min_segno = meta->min_segment_info.segment_no;
	}
	else
		elog(WARNING, "Failed to get logindex meta from storage");

	LWLockRelease(LOG_INDEX_IO_LOCK);

	log_index_update_replica_table_state(logindex_snapshot, max_saved_tid);
	polar_logindex_truncate_local_cache(logindex_snapshot, fresh_min_segno);

	/* Return true because we updated all table state which we can update */
	return true;
}

bool
polar_logindex_bg_write(log_index_snapshot logindex_snapshot)
{
	bool		write_done = true;

	if (likely(polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_ADDING)))
	{
		if (!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_WRITABLE))
			write_done &= log_index_replica_bg_write(logindex_snapshot);
		else
			write_done &= log_index_primary_bg_write(logindex_snapshot);
	}

	return write_done;
}

void
polar_logindex_init_lwlock_array(log_index_snapshot logindex_snapshot, int offset, int size, int tranche_id)
{
	for (int i = offset; i < offset + size; i++)
		LWLockInitialize(&(logindex_snapshot->lwlock_array[i].lock), tranche_id);
}

static void
polar_logindex_snapshot_remove_data(log_index_snapshot logindex_snapshot)
{
	char		path[MAXPGPATH] = {0};

	/* We cannot remove logindex files if it's not writable */
	if (!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_WRITABLE))
		return;

	if (strlen(logindex_snapshot->dir) > 0)
	{
		POLAR_FILE_PATH(path, logindex_snapshot->dir);
		rmtree(path, false);
	}
}

static void
logindex_snapshot_init_promoted_info(log_index_snapshot logindex_snapshot)
{
	log_index_promoted_info_t *info = &logindex_snapshot->promoted_info;

	info->old_primary_saved_max_lsn = InvalidXLogRecPtr;
	info->old_primary_max_inserted_lsn = InvalidXLogRecPtr;
	info->old_primary_max_tid = LOG_INDEX_TABLE_INVALID_ID;
	info->old_primary_saved_max_tid = LOG_INDEX_TABLE_INVALID_ID;
}

static XLogRecPtr
polar_logindex_snapshot_base_init(log_index_snapshot logindex_snapshot, XLogRecPtr checkpoint_lsn,
								  TimeLineID replay_tli)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	XLogRecPtr	start_lsn = checkpoint_lsn;
	List	   *expected_tles = readTimeLineHistory(replay_tli);

	POLAR_ASSERT_PANIC(!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_INITIALIZED));
	POLAR_ASSERT_PANIC(!XLogRecPtrIsInvalid(checkpoint_lsn));

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	/*
	 * Reset logindex when we can not get correct logindex meta from storage
	 * or meta->start_lsn is in different timeline with checkpoint_lsn.
	 */
	if (!log_index_get_meta(logindex_snapshot, meta) ||
		replay_tli != tliOfPointInHistory(meta->start_lsn, expected_tles))
	{
		polar_logindex_snapshot_remove_data(logindex_snapshot);
		MemSet(meta, 0, sizeof(log_index_meta_t));
	}

	POLAR_LOG_LOGINDEX_META_INFO(meta);

	logindex_snapshot_init_promoted_info(logindex_snapshot);
	logindex_snapshot->max_idx_table_id = meta->max_idx_table_id;
	LOG_INDEX_MEM_TBL_ACTIVE_ID = meta->max_idx_table_id % logindex_snapshot->mem_tbl_size;

	logindex_snapshot->max_lsn = meta->max_lsn;
	MemSet(logindex_snapshot->mem_table, 0,
		   sizeof(log_index_mem_table_t) * logindex_snapshot->mem_tbl_size);

	/*
	 * If meta->start_lsn is invalid, we will not parse xlog and save it to
	 * logindex. Replica will check logindex meta again when parse checkpoint
	 * xlog. Primary will set logindex meta start lsn and save to storage when
	 * create new checkpoint. This will make replica and primary to create
	 * logindex from the same checkpoint.
	 */

	if (!XLogRecPtrIsInvalid(meta->start_lsn)
		&& meta->start_lsn < checkpoint_lsn)
		start_lsn = meta->start_lsn;

	/*
	 * When we start to truncate lsn , latest_page_number may not be set up;
	 * insert a suitable value to bypass the sanity test in SimpleLruTruncate.
	 */
	pg_atomic_write_u64(&logindex_snapshot->bloom_ctl.shared->latest_page_number, UINT64_MAX);

	LWLockRelease(LOG_INDEX_IO_LOCK);

	/*
	 * When initialize log index snapshot, we load max table id's data to
	 * memory. When first insert lsn to memory table, need to check whether it
	 * already exists in previous table
	 */
	polar_load_logindex_snapshot_from_storage(logindex_snapshot, checkpoint_lsn);

	pg_atomic_fetch_or_u32(&logindex_snapshot->state, POLAR_LOGINDEX_STATE_INITIALIZED);

	list_free_deep(expected_tles);
	return start_lsn;
}

XLogRecPtr
polar_logindex_snapshot_init(log_index_snapshot logindex_snapshot, XLogRecPtr checkpoint_lsn,
							 TimeLineID checkpoint_tli, bool read_only, bool flush_active_table)
{
	XLogRecPtr	start_lsn = InvalidXLogRecPtr;

	if (!read_only)
	{
		char		dir[MAXPGPATH];

		snprintf(dir, MAXPGPATH, "%s/%s", POLAR_DATA_DIR(), logindex_snapshot->dir);
		polar_validate_dir(dir);

		pg_atomic_fetch_or_u32(&logindex_snapshot->state, POLAR_LOGINDEX_STATE_WRITABLE);
	}

	start_lsn = polar_logindex_snapshot_base_init(logindex_snapshot, checkpoint_lsn, checkpoint_tli);

	logindex_snapshot->flush_active_table = flush_active_table;
	ereport(LOG, (errmsg("Init %s succeed", logindex_snapshot->dir)));

	return start_lsn;
}

static bool
log_index_page_precedes(int64 page1, int64 page2)
{
	return page1 < page2;
}

log_index_snapshot
polar_logindex_snapshot_shmem_init(const char *name, uint64 logindex_mem_tbl_size, int bloom_blocks,
								   log_index_init_lwlock_func init_lwlock_func,
								   int tranche_buffer_id, int tranche_bank_id)
{
#define LOGINDEX_SNAPSHOT_SUFFIX "_snapshot"
#define LOGINDEX_LOCK_SUFFIX "_lock"
#define LOGINDEX_BLOOM_SUFFIX "_bloom"

	log_index_snapshot logindex_snapshot = NULL;
	bool		found_snapshot;
	bool		found_locks;
	Size		size;
	char		item_name[POLAR_MAX_SHMEM_NAME];

	size = log_index_mem_tbl_shmem_size(logindex_mem_tbl_size);

	StaticAssertStmt(sizeof(log_item_head_t) == LOG_INDEX_TBL_SEG_SIZE,
					 "log_item_head_t size is not same as LOG_INDEX_MEM_TBL_SEG_SIZE");
	StaticAssertStmt(sizeof(log_item_seg_t) == LOG_INDEX_TBL_SEG_SIZE,
					 "log_item_seg_t size is not same as LOG_INDEX_MEM_TBL_SEG_SIZE");

	StaticAssertStmt(LOG_INDEX_FILE_TBL_BLOOM_SIZE > sizeof(log_index_table_bloom_t),
					 "LOG_INDEX_FILE_TBL_BLOOM_SIZE is not enough for log_index_table_bloom_t");

	snprintf(item_name, POLAR_MAX_SHMEM_NAME, "%s%s", name, LOGINDEX_SNAPSHOT_SUFFIX);

	logindex_snapshot = (log_index_snapshot)
		ShmemInitStruct(item_name, size, &found_snapshot);
	POLAR_ASSERT_PANIC(logindex_snapshot != NULL);

	snprintf(item_name, POLAR_MAX_SHMEM_NAME, "%s%s", name, LOGINDEX_LOCK_SUFFIX);

	/* Align lwlocks to cacheline boundary */
	logindex_snapshot->lwlock_array = (LWLockPadded *)
		ShmemInitStruct(item_name, log_index_lwlock_shmem_size(logindex_mem_tbl_size),
						&found_locks);

	if (!IsUnderPostmaster)
	{
		POLAR_ASSERT_PANIC(!found_snapshot && !found_locks);
		logindex_snapshot->mem_tbl_size = logindex_mem_tbl_size;

		pg_atomic_init_u32(&logindex_snapshot->state, 0);

		init_lwlock_func(logindex_snapshot);

		logindex_snapshot->max_allocated_seg_no = 0;
		pg_atomic_init_u64(&logindex_snapshot->flush_active_table_lsn, InvalidXLogRecPtr);

		SpinLockInit(LOG_INDEX_SNAPSHOT_LOCK);

		strlcpy(logindex_snapshot->dir, name, NAMEDATALEN);
		logindex_snapshot->segment_cache = NULL;
	}
	else
		POLAR_ASSERT_PANIC(found_snapshot && found_locks);

	logindex_snapshot->bloom_ctl.PagePrecedes = log_index_page_precedes;
	snprintf(item_name, POLAR_MAX_SHMEM_NAME, " %s%s", name, LOGINDEX_BLOOM_SUFFIX);

	SimpleLruInit(&logindex_snapshot->bloom_ctl, item_name,
				  bloom_blocks, 0, name,
				  tranche_buffer_id, tranche_bank_id,
				  SYNC_HANDLER_NONE, true, true);
	return logindex_snapshot;
}

static bool
log_index_handle_update_v1_to_v2(log_index_meta_t *meta)
{
	if (polar_is_standby())
		return false;

	return true;
}

static bool
log_index_data_compatible(log_index_meta_t *meta)
{
	switch (meta->version)
	{
		case 1:
			return log_index_handle_update_v1_to_v2(meta);

		case LOG_INDEX_VERSION:
			return true;

		default:
			return false;
	}
}

bool
log_index_get_meta(log_index_snapshot logindex_snapshot, log_index_meta_t *meta)
{
	int			r;
	char		meta_path[MAXPGPATH];
	pg_crc32	crc;
	int			fd;

	MemSet(meta, 0, sizeof(log_index_meta_t));

	snprintf(meta_path, MAXPGPATH, "%s/%s/%s", POLAR_DATA_DIR(), logindex_snapshot->dir, LOG_INDEX_META_FILE);

	if ((fd = PathNameOpenFile(meta_path, O_RDONLY | PG_BINARY)) < 0)
		return false;


	r = FileRead(fd, (char *) meta, sizeof(log_index_meta_t), 0, WAIT_EVENT_LOGINDEX_META_READ);
	logindex_errno = errno;

	FileClose(fd);

	if (r != sizeof(log_index_meta_t))
	{
		ereport(WARNING,
				(errmsg("could not read file \"%s\": read %d of %d and errno=%d",
						meta_path, r, (int) sizeof(log_index_meta_t), logindex_errno)));

		return false;
	}

	crc = meta->crc;

	if (meta->magic != LOG_INDEX_MAGIC)
	{
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(WARNING,
				(errmsg("The magic number of meta file is incorrect, got %d, expect %d",
						meta->magic, LOG_INDEX_MAGIC)));

		return false;
	}

	meta->crc = 0;
	meta->crc = log_index_calc_crc((unsigned char *) meta, sizeof(log_index_meta_t));

	if (crc != meta->crc)
	{
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(WARNING,
				(errmsg("The crc of file %s is incorrect, got %d but expect %d", meta_path,
						crc, meta->crc)));

		return false;
	}

	if (meta->version != LOG_INDEX_VERSION
		&& !log_index_data_compatible(meta))
	{
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(WARNING,
				(errmsg("The version is incorrect and incompatible, got %d, expect %d",
						meta->version, LOG_INDEX_VERSION)));

		return false;
	}

	return true;
}

XLogRecPtr
polar_logindex_start_lsn(log_index_snapshot logindex_snapshot)
{
	XLogRecPtr	start_lsn = InvalidXLogRecPtr;

	if (logindex_snapshot != NULL)
	{
		LWLockAcquire(LOG_INDEX_IO_LOCK, LW_SHARED);
		start_lsn = logindex_snapshot->meta.start_lsn;
		LWLockRelease(LOG_INDEX_IO_LOCK);
	}

	return start_lsn;
}

static void
log_index_write_meta(log_index_snapshot logindex_snapshot, log_index_meta_t *meta, bool update)
{
	File		fd;
	char		meta_path[MAXPGPATH];
	int			flag = O_RDWR | PG_BINARY;
	int			save_errno;

	snprintf(meta_path, MAXPGPATH, "%s/%s/%s", POLAR_DATA_DIR(), logindex_snapshot->dir, LOG_INDEX_META_FILE);

	if (meta->max_lsn != InvalidXLogRecPtr)
		meta->start_lsn = meta->max_lsn;

	meta->magic = LOG_INDEX_MAGIC;
	meta->version = LOG_INDEX_VERSION;
	meta->crc = 0;
	meta->crc = log_index_calc_crc((unsigned char *) meta, sizeof(log_index_meta_t));

	if (!update)
		flag |= O_CREAT;

	if ((fd = PathNameOpenFile(meta_path, flag)) == -1)
	{
		save_errno = errno;
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(PANIC, (errmsg("could not open file \"%s\": \"%s\"", meta_path, strerror(save_errno))));
	}

	if (FileWrite(fd, (char *) meta, sizeof(log_index_meta_t), 0x0, WAIT_EVENT_LOGINDEX_META_WRITE)
		!= sizeof(log_index_meta_t))
	{
		/* if write didn't set errno, assume problem is no disk space */
		if (errno == 0)
			errno = ENOSPC;

		save_errno = errno;
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(PANIC, (errmsg("could not write file \"%s\": \"%s\"", meta_path, strerror(save_errno))));
	}

	if (FileSync(fd, WAIT_EVENT_LOGINDEX_META_FLUSH) != 0)
	{
		save_errno = errno;
		POLAR_LOG_LOGINDEX_META_INFO(meta);
		ereport(PANIC, (errmsg("could not flush file \"%s\": \"%s\"", meta_path, strerror(save_errno))));
	}

	FileClose(fd);
}

/*
 * Save table if it's running in primary node's recovery process.
 * During primary recovery, bgwriter is not started and we have to
 * synchronized save table to get active table.
 */
void
log_index_force_save_table(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	static log_idx_table_id_t force_table = LOG_INDEX_TABLE_INVALID_ID;
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_idx_table_id_t tid = LOG_INDEX_MEM_TBL_TID(table);

	if (force_table != tid)
	{
		elog(LOG, "force save table %ld", tid);
		force_table = tid;
	}

	if (!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_WRITABLE))
	{
		log_idx_table_id_t max_tid;

		LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

		if (log_index_get_meta(logindex_snapshot, meta))
			max_tid = meta->max_idx_table_id;
		else
			elog(FATAL, "Failed to get logindex meta from storage");

		LWLockRelease(LOG_INDEX_IO_LOCK);

		if (max_tid >= LOG_INDEX_MEM_TBL_TID(table))
		{
			polar_logindex_invalid_bloom_cache(logindex_snapshot, LOG_INDEX_MEM_TBL_TID(table));
			LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_FLUSHED);
		}
	}
	else
	{
		if (log_index_table_flushable(logindex_snapshot, table))
		{
			bool		succeed = false;

			if (log_index_table_saved_before_promote(logindex_snapshot, table))
			{
				succeed = true;
				LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_FLUSHED);
			}
			else if (log_index_write_table(logindex_snapshot, table))
				succeed = true;

			if (!succeed)
			{
				POLAR_LOG_LOGINDEX_META_INFO(meta);
				elog(FATAL, "Failed to save logindex table, table id=%ld", LOG_INDEX_MEM_TBL_TID(table));
			}
		}
	}

	/* Notify background process to flush logindex table */
	NOTIFY_LOGINDEX_BG_WORKER(logindex_snapshot->bg_worker_latch);
}

static void
log_index_wait_active(log_index_snapshot logindex_snapshot, log_index_mem_table table, XLogRecPtr lsn)
{
	LWLock	   *lock;
	bool		end = false;

	POLAR_ASSERT_PANIC(table != NULL);
	lock = LOG_INDEX_MEM_TBL_LOCK(table);

	for (;;)
	{
		/*
		 * Wait table state changed from INACTIVE to ACTIVE.
		 */
		LWLockAcquire(lock, LW_EXCLUSIVE);

		/*
		 * We only save table to storage when polar_streaming_xlog_meta is
		 * true. If the table we are waiting is inactive then force to save it
		 * in this process.
		 */
		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_INACTIVE)
			log_index_force_save_table(logindex_snapshot, table);

		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_FLUSHED)
			MemSet(table, 0, sizeof(log_index_mem_table_t));

		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_FREE)
			LOG_INDEX_MEM_TBL_NEW_ACTIVE(table, lsn);

		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE
			&& !LOG_INDEX_MEM_TBL_FULL(table))
			end = true;

		LWLockRelease(lock);

		if (end)
			break;

		if (InRecovery)
			HandleStartupProcInterrupts();
		else
			CHECK_FOR_INTERRUPTS();

		pg_usleep(10);
	}
}

static log_seg_id_t
log_index_mem_tbl_exists_page(BufferTag *tag,
							  log_index_table_t *table, uint32 key)
{
	log_seg_id_t exists = LOG_INDEX_TBL_SLOT_VALUE(table, key);
	log_item_head_t *item;

	item = log_index_item_head(table, exists);

	while (item != NULL &&
		   !BufferTagsEqual(&item->tag, tag))
	{
		exists = item->next_item;
		item = log_index_item_head(table, exists);
	}

	return exists;
}

static bool
log_index_mem_seg_full(log_index_mem_table table, log_seg_id_t head)
{
	log_item_head_t *item;
	log_item_seg_t *seg;

	POLAR_ASSERT_PANIC(head != LOG_INDEX_TBL_INVALID_SEG);

	item = log_index_item_head(&table->data, head);

	if (item->tail_seg == head)
	{
		if (item->number == LOG_INDEX_ITEM_HEAD_LSN_NUM)
			return true;
	}
	else
	{
		seg = log_index_item_seg(&table->data, item->tail_seg);
		POLAR_ASSERT_PANIC(seg != NULL);

		if (seg->number == LOG_INDEX_ITEM_SEG_LSN_NUM)
			return true;
	}

	return false;
}

static void
log_index_insert_new_item(log_index_lsn_info lsn_info,
						  log_index_mem_table table, uint32 key,
						  log_seg_id_t new_item_id)
{
	log_item_head_t *new_item = log_index_item_head(&table->data, new_item_id);
	log_seg_id_t *slot;

	POLAR_ASSERT_PANIC(key < LOG_INDEX_MEM_TBL_HASH_NUM);
	slot = LOG_INDEX_TBL_SLOT(&table->data, key);

	new_item->head_seg = new_item_id;
	new_item->next_item = LOG_INDEX_TBL_INVALID_SEG;
	new_item->next_seg = LOG_INDEX_TBL_INVALID_SEG;
	new_item->tail_seg = new_item_id;
	memcpy(&(new_item->tag), lsn_info->tag, sizeof(BufferTag));
	new_item->number = 1;
	new_item->prev_page_lsn = lsn_info->prev_lsn;
	LOG_INDEX_INSERT_LSN_INFO(new_item, 0, lsn_info);

	if (*slot == LOG_INDEX_TBL_INVALID_SEG)
		*slot = new_item_id;
	else
	{
		new_item->next_item = *slot;
		*slot = new_item_id;
	}
}

static void
log_index_insert_new_seg(log_index_mem_table table, log_seg_id_t head,
						 log_seg_id_t seg_id, log_index_lsn_info lsn_info)
{
	log_item_head_t *item = log_index_item_head(&table->data, head);
	log_item_seg_t *seg = log_index_item_seg(&table->data, seg_id);

	seg->head_seg = head;

	if (item->tail_seg == head)
		item->next_seg = seg_id;
	else
	{
		log_item_seg_t *pre_seg = log_index_item_seg(&table->data, item->tail_seg);

		if (pre_seg == NULL)
		{
			POLAR_LOG_LOGINDEX_MEM_TABLE_INFO(table);
			ereport(PANIC, (errmsg("The log index table is corrupted, the segment %d is NULL;head=%d, seg_id=%d",
								   item->tail_seg, head, seg_id)));
		}

		pre_seg->next_seg = seg_id;
	}

	seg->prev_seg = item->tail_seg;
	item->tail_seg = seg_id;

	seg->next_seg = LOG_INDEX_TBL_INVALID_SEG;
	seg->number = 1;
	LOG_INDEX_INSERT_LSN_INFO(seg, 0, lsn_info);
}

static uint8
log_index_append_lsn(log_index_mem_table table, log_seg_id_t head, log_index_lsn_info lsn_info)
{
	log_item_head_t *item;
	log_item_seg_t *seg;
	uint8		idx;

	POLAR_ASSERT_PANIC(head != LOG_INDEX_TBL_INVALID_SEG);

	item = log_index_item_head(&table->data, head);

	if (item->tail_seg == head)
	{
		POLAR_ASSERT_PANIC(item->number < LOG_INDEX_ITEM_HEAD_LSN_NUM);
		idx = item->number;
		LOG_INDEX_INSERT_LSN_INFO(item, idx, lsn_info);
		item->number++;
	}
	else
	{
		seg = log_index_item_seg(&table->data, item->tail_seg);
		POLAR_ASSERT_PANIC(seg != NULL);
		POLAR_ASSERT_PANIC(seg->number < LOG_INDEX_ITEM_SEG_LSN_NUM);
		idx = seg->number;
		LOG_INDEX_INSERT_LSN_INFO(seg, idx, lsn_info);
		seg->number++;
	}

	return idx;
}

static log_seg_id_t
log_index_next_free_seg(log_index_snapshot logindex_snapshot, XLogRecPtr lsn, log_index_mem_table *active_table)
{
	log_seg_id_t dst = LOG_INDEX_TBL_INVALID_SEG;
	log_index_mem_table active;
	int			next_mem_id = -1;

	for (;;)
	{
		active = LOG_INDEX_MEM_TBL_ACTIVE();

		if (LOG_INDEX_MEM_TBL_STATE(active) == LOG_INDEX_MEM_TBL_STATE_ACTIVE)
		{
			/*
			 * 1. However when we get a new active table, we don't know its
			 * data.prefix_lsn, we assign InvalidXLogRecPtr lsn to
			 * data.prefix_lsn, so we should distinguish which table is new
			 * without prefix_lsn, and reassign it 2. If active table is full
			 * or new lsn prefix is different than this table's lsn prefix we
			 * will allocate new active memory table.
			 */
			if (LOG_INDEX_MEM_TBL_IS_NEW(active))
			{
				LOG_INDEX_MEM_TBL_SET_PREFIX_LSN(active, lsn);
				dst = LOG_INDEX_MEM_TBL_UPDATE_FREE_HEAD(active);
			}
			else if (LOG_INDEX_MEM_TBL_FULL(active) ||
					 !LOG_INDEX_SAME_TABLE_LSN_PREFIX(&active->data, lsn))
			{
				LOG_INDEX_MEM_TBL_SET_STATE(active, LOG_INDEX_MEM_TBL_STATE_INACTIVE);
				next_mem_id = LOG_INDEX_MEM_TBL_NEXT_ID(LOG_INDEX_MEM_TBL_ACTIVE_ID);
			}
			else
				dst = LOG_INDEX_MEM_TBL_UPDATE_FREE_HEAD(active);
		}

		if (dst != LOG_INDEX_TBL_INVALID_SEG)
			return dst;

		if (next_mem_id != -1)
		{
			active = LOG_INDEX_MEM_TBL(next_mem_id);
			*active_table = active;

			NOTIFY_LOGINDEX_BG_WORKER(logindex_snapshot->bg_worker_latch);
		}

		pgstat_report_wait_start(WAIT_EVENT_LOGINDEX_WAIT_ACTIVE);
		log_index_wait_active(logindex_snapshot, active, lsn);
		pgstat_report_wait_end();

		if (next_mem_id != -1)
		{
			SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
			LOG_INDEX_MEM_TBL_ACTIVE_ID = next_mem_id;
			SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);
		}
	}

	/* never reach here */
	return LOG_INDEX_TBL_INVALID_SEG;
}

static log_index_table_bloom_t *
log_index_get_bloom_lru(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid, int *slot)
{
	int			pageno = LOG_INDEX_TBL_BLOOM_PAGE_NO(tid);
	int			offset = LOG_INDEX_TBL_BLOOM_PAGE_OFFSET(tid);
	SlruShared	shared = logindex_snapshot->bloom_ctl.shared;

	if (offset == 0)
		*slot = SimpleLruZeroPage(&logindex_snapshot->bloom_ctl, pageno);
	else
	{
		*slot = SimpleLruReadPage(&logindex_snapshot->bloom_ctl, pageno,
								  false, InvalidTransactionId);
	}

	return (log_index_table_bloom_t *) (shared->page_buffer[*slot] + offset);
}


log_index_table_bloom_t *
log_index_get_tbl_bloom(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid)
{
	int			pageno = LOG_INDEX_TBL_BLOOM_PAGE_NO(tid);
	int			offset = LOG_INDEX_TBL_BLOOM_PAGE_OFFSET(tid);
	SlruShared	shared = logindex_snapshot->bloom_ctl.shared;

	int			slot;

	slot = SimpleLruReadPage_ReadOnly(&logindex_snapshot->bloom_ctl, pageno,
									  InvalidTransactionId);

	return (log_index_table_bloom_t *) (shared->page_buffer[slot] + offset);
}


static void
log_index_calc_bloom(log_index_table_t *table_data, log_index_table_bloom_t *bloom)
{
	bloom_filter *filter;
	int			i;

	filter = polar_bloom_init_struct(bloom->bloom_bytes, bloom->buf_size,
									 LOG_INDEX_BLOOM_ELEMS_NUM, 0);

	for (i = 0; i < LOG_INDEX_MEM_TBL_HASH_NUM; i++)
	{
		log_seg_id_t id = LOG_INDEX_TBL_SLOT_VALUE(table_data, i);

		if (id != LOG_INDEX_TBL_INVALID_SEG)
		{
			log_item_head_t *item = log_index_item_head(table_data, id);

			while (item != NULL)
			{
				bloom->max_lsn = Max(bloom->max_lsn,
									 log_index_item_max_lsn(table_data, item));
				bloom->min_lsn =
					Min(bloom->min_lsn, LOG_INDEX_SEG_MIN_LSN(table_data, item));
				bloom_add_element(filter, (unsigned char *) &(item->tag),
								  sizeof(BufferTag));
				item = log_index_item_head(table_data, item->next_item);
			}
		}
	}
}

static bool
log_index_save_table(log_index_snapshot logindex_snapshot, log_index_table_t *table, File fd, log_index_table_bloom_t *bloom)
{
	int			ret = -1;
	uint64		segno = LOG_INDEX_FILE_TABLE_SEGMENT_NO(table->idx_table_id);
	off_t		offset = LOG_INDEX_FILE_TABLE_SEGMENT_OFFSET(table->idx_table_id);
	char		path[MAXPGPATH];

	table->min_lsn = bloom->min_lsn;
	table->max_lsn = bloom->max_lsn;

	table->crc = 0;
	table->crc = log_index_calc_crc((unsigned char *) table, sizeof(log_index_table_t));

	ret = FileWrite(fd, (char *) table, sizeof(*table), offset, WAIT_EVENT_LOGINDEX_TBL_WRITE);

	if (ret != sizeof(*table))
	{
		logindex_errno = errno;
		logindex_io_err = LOG_INDEX_WRITE_FAILED;

		LOG_INDEX_FILE_TABLE_NAME(path, segno);
		ereport(LOG,
				(errmsg("Could not write whole table to file \"%s\" at offset %lu, write size %d, errno %d",
						path, offset, ret, logindex_errno)));
		return false;
	}

	ret = FileSync(fd, WAIT_EVENT_LOGINDEX_TBL_FLUSH);

	if (ret != 0)
	{
		logindex_errno = errno;
		logindex_io_err = LOG_INDEX_FSYNC_FAILED;

		LOG_INDEX_FILE_TABLE_NAME(path, segno);
		ereport(LOG,
				(errmsg("Could not fsync file \"%s\", errno %d", path, logindex_errno)));

		return false;
	}

	return true;
}

static void
log_index_get_bloom_data(log_index_table_t *table_data, log_idx_table_id_t tid, log_index_table_bloom_t *bloom)
{
	bloom->idx_table_id = tid;
	bloom->max_lsn = InvalidXLogRecPtr;
	bloom->min_lsn = UINT64_MAX;
	bloom->buf_size = LOG_INDEX_FILE_TBL_BLOOM_SIZE -
		offsetof(log_index_table_bloom_t, bloom_bytes);

	log_index_calc_bloom(table_data, bloom);

	bloom->crc = 0;
	bloom->crc = log_index_calc_crc((unsigned char *) bloom, LOG_INDEX_FILE_TBL_BLOOM_SIZE);
}

static void
log_index_save_bloom(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid, log_index_table_bloom_t *bloom)
{
	int			slot;
	log_index_table_bloom_t *lru_bloom;
	SlruShared	shared = logindex_snapshot->bloom_ctl.shared;
	int			pageno = LOG_INDEX_TBL_BLOOM_PAGE_NO(tid);
	LWLock	   *lock;

	lock = SimpleLruGetBankLock(&logindex_snapshot->bloom_ctl, pageno);
	LWLockAcquire(lock, LW_EXCLUSIVE);
	lru_bloom = log_index_get_bloom_lru(logindex_snapshot, tid, &slot);
	memcpy(lru_bloom, bloom, LOG_INDEX_FILE_TBL_BLOOM_SIZE);
	shared->page_dirty[slot] = true;

	/*
	 * If this tid write from offset=0, then this segment file does not exits,
	 * O_CREAT flag will be set to open this file.Otherwise we will open this
	 * segment file without O_CREAT flag to append bloom data.
	 */
	polar_slru_append_page(&logindex_snapshot->bloom_ctl, slot, LOG_INDEX_FILE_TABLE_SEGMENT_OFFSET(tid) != 0);
	LWLockRelease(lock);
}

static int
log_index_open_table_file(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid, bool readonly, int elevel)
{
	char		path[MAXPGPATH];
	File		fd;
	int			flag;
	uint64		segno = LOG_INDEX_FILE_TABLE_SEGMENT_NO(tid);
	off_t		offset = LOG_INDEX_FILE_TABLE_SEGMENT_OFFSET(tid);

	LOG_INDEX_FILE_TABLE_NAME(path, segno);

	if (readonly)
		flag = O_RDONLY | PG_BINARY;
	else
	{
		flag = O_RDWR | PG_BINARY;

		if (offset == 0)
			flag |= O_CREAT;
	}

	fd = PathNameOpenFile(path, flag);

	if (fd < 0)
	{
		logindex_io_err = LOG_INDEX_OPEN_FAILED;
		logindex_errno = errno;

		ereport(elevel,
				(errmsg("Could not open file \"%s\", errno %d", path, logindex_errno)));
		return -1;
	}

	return fd;
}

bool
log_index_read_table_data(log_index_snapshot logindex_snapshot, log_index_table_t *table, log_idx_table_id_t tid, int elevel)
{
	File		fd;
	pg_crc32	crc;
	int			bytes;
	uint64		segno = LOG_INDEX_FILE_TABLE_SEGMENT_NO(tid);
	off_t		offset = LOG_INDEX_FILE_TABLE_SEGMENT_OFFSET(tid);
	static char path[MAXPGPATH];

	fd = log_index_open_table_file(logindex_snapshot, tid, true, elevel);

	if (fd < 0)
		return false;

	bytes = FileRead(fd, (char *) table, sizeof(log_index_table_t), offset, WAIT_EVENT_LOGINDEX_TBL_READ);

	if (bytes != sizeof(log_index_table_t))
	{
		logindex_io_err = LOG_INDEX_READ_FAILED;
		logindex_errno = errno;
		FileClose(fd);

		LOG_INDEX_FILE_TABLE_NAME(path, segno);
		ereport(elevel,
				(errmsg("Could not read whole table from file \"%s\" at offset %lu, read size %d, errno %d",
						path, offset, bytes, logindex_errno)));
		return false;
	}

	FileClose(fd);
	crc = table->crc;
	table->crc = 0;
	table->crc = log_index_calc_crc((unsigned char *) table, sizeof(log_index_table_t));

	if (crc != table->crc)
	{
		logindex_io_err = LOG_INDEX_CRC_FAILED;

		LOG_INDEX_FILE_TABLE_NAME(path, segno);
		ereport(elevel,
				(errmsg("The crc32 check failed in file \"%s\" at offset %lu, result crc %u, expected crc %u",
						path, offset, crc, table->crc)));
		return false;
	}

	return true;
}

static bool
log_index_write_table_data(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	bool		ret = false;
	File		fd;
	log_index_table_bloom_t *bloom;
	log_idx_table_id_t tid = table->data.idx_table_id;
	log_index_table_t *table_data = NULL;

	fd = log_index_open_table_file(logindex_snapshot, tid, false, polar_trace_logindex(DEBUG4));

	if (fd < 0)
		return ret;

	/*
	 * When the checkpointer is writing the active logindex table, the wal
	 * writer may be inserting lsn into the logindex table, resulting in
	 * inconsistent crc, so use lwlock to prevent this case.
	 */
	if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE &&
		logindex_snapshot->flush_active_table)
	{
		table_data = palloc(sizeof(log_index_table_t));
		LWLockAcquire(LOG_INDEX_FLUSH_ACTIVE_TBL_LOCK, LW_EXCLUSIVE);
		memcpy(table_data, &table->data, sizeof(log_index_table_t));
		LWLockRelease(LOG_INDEX_FLUSH_ACTIVE_TBL_LOCK);
	}
	else
		table_data = &table->data;

	bloom = (log_index_table_bloom_t *) palloc0(LOG_INDEX_FILE_TBL_BLOOM_SIZE);

	log_index_get_bloom_data(table_data, tid, bloom);

	/*
	 * POLAR: we save bloom data before table data, in case that replica read
	 * bloom data with zero page
	 */
	log_index_save_bloom(logindex_snapshot, tid, bloom);
	ret = log_index_save_table(logindex_snapshot, table_data, fd, bloom);
	pfree(bloom);

	FileClose(fd);

	/* must pfree temporary active table memory */
	if (table_data != &table->data)
	{
		pfree(table_data);
		table_data = NULL;
	}
	return ret;
}

static void
log_index_report_io_error(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid)
{
	uint64		segno = LOG_INDEX_FILE_TABLE_SEGMENT_NO(tid);
	int			offset = LOG_INDEX_FILE_TABLE_SEGMENT_OFFSET(tid);
	char		path[MAXPGPATH];

	LOG_INDEX_FILE_TABLE_NAME(path, segno);
	errno = logindex_errno;

	switch (logindex_io_err)
	{
		case LOG_INDEX_OPEN_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not open file \"%s\" for tid=%ld", path, tid)));
			break;

		case LOG_INDEX_SEEK_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not seek in file \"%s\" to offset %u for tid=%ld",
							path, offset, tid)));
			break;

		case LOG_INDEX_READ_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not read from file \"%s\" at offset %u for tid=%ld",
							path, offset, tid)));
			break;

		case LOG_INDEX_WRITE_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not write to file \"%s\" at offset %u for tid=%ld",
							path, offset, tid)));
			break;

		case LOG_INDEX_FSYNC_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not fsync file \"%s\" for tid=%ld", path, tid)));
			break;

		case LOG_INDEX_CLOSE_FAILED:
			ereport(FATAL,
					(errcode_for_file_access(),
					 errmsg("Could not close file \"%s\" for tid=%ld", path, tid)));
			break;

		case LOG_INDEX_CRC_FAILED:
			ereport(FATAL,
					(errmsg("The crc32 check failed in file \"%s\" at offset %u for tid=%ld",
							path, offset, tid)));
			break;

		default:
			/* can't get here, we trust */
			elog(PANIC, "unrecognized LogIndex error cause: %d for tid=%ld",
				 (int) logindex_io_err, tid);
			break;
	}
}

static bool
log_index_read_seg_file(log_index_snapshot logindex_snapshot, log_table_cache_t *cache, uint64 segno)
{
	int			bytes;
	int			i;
	log_index_meta_t meta;
	uint64_t	delta_table;

	log_index_table_t *table_data;

	LOG_INDEX_COPY_META(&meta);
	cache->min_idx_table_id = LOG_INDEX_TABLE_INVALID_ID;
	cache->max_idx_table_id = LOG_INDEX_TABLE_INVALID_ID;

	delta_table = (meta.max_idx_table_id >= (segno * LOG_INDEX_TABLE_NUM_PER_FILE)) ?
		meta.max_idx_table_id - (segno * LOG_INDEX_TABLE_NUM_PER_FILE) : 0;

	if (logindex_snapshot->segment_cache && delta_table >= LOG_INDEX_TABLE_NUM_PER_FILE)
	{
		polar_cache_io_error io_error;

		if (!polar_local_cache_read(
									logindex_snapshot->segment_cache, segno, 0,
									cache->data, LOG_INDEX_TABLE_CACHE_SIZE, &io_error))
		{
			logindex_io_err = LOG_INDEX_READ_FAILED;
			logindex_errno = io_error.save_errno;
			polar_local_cache_report_error(logindex_snapshot->segment_cache, &io_error, LOG);
			return false;
		}

		bytes = LOG_INDEX_TABLE_CACHE_SIZE;
	}
	else
	{
		char		path[MAXPGPATH];
		File		fd;

		LOG_INDEX_FILE_TABLE_NAME(path, segno);
		fd = PathNameOpenFile(path, O_RDONLY | PG_BINARY);

		if (fd < 0)
		{
			logindex_io_err = LOG_INDEX_OPEN_FAILED;
			logindex_errno = errno;

			ereport(LOG, (errmsg("Could not open file \"%s\", errno %d", path, logindex_errno)));
			return false;
		}

		bytes = FileRead(fd, cache->data, LOG_INDEX_TABLE_CACHE_SIZE, 0x0, WAIT_EVENT_LOGINDEX_TBL_READ);

		if (bytes < sizeof(log_index_table_t))
		{
			logindex_io_err = LOG_INDEX_READ_FAILED;
			logindex_errno = errno;
			FileClose(fd);

			ereport(LOG, (errmsg("Could not read whole table from file \"%s\" at offset 0, read size %d, errno %d",
								 path, bytes, logindex_errno)));
			return false;
		}

		FileClose(fd);
	}

	/* segno start from 0, while log_index_table_id_t start from 1 */
	cache->min_idx_table_id = segno * LOG_INDEX_TABLE_NUM_PER_FILE + 1;
	table_data = (log_index_table_t *) cache->data;

	if (table_data->idx_table_id != cache->min_idx_table_id || cache->min_idx_table_id > meta.max_idx_table_id)
	{
		elog(WARNING, "Read unexpected logindex segment=%ld file, min_id=%ld, max_id=%ld, tid=%ld",
			 segno, cache->min_idx_table_id, meta.max_idx_table_id, table_data->idx_table_id);
		cache->min_idx_table_id = LOG_INDEX_TABLE_INVALID_ID;
		return false;
	}

	i = (bytes / sizeof(log_index_table_t)) - 1;

	/*
	 * If this segment file is renamed from previous segment file, maybe
	 * there're old tables in the end of the file. So we have to compare to
	 * get max table id, and compare with meta to check it's already full
	 * flushed to the storage.
	 */
	while (i >= 0)
	{
		table_data = (log_index_table_t *) (cache->data + sizeof(log_index_table_t) * i);

		if (table_data->idx_table_id >= cache->min_idx_table_id && table_data->idx_table_id <= meta.max_idx_table_id)
		{
			cache->max_idx_table_id = table_data->idx_table_id;
			break;
		}

		i--;
	}

	return true;
}


/*
 * Read logindex table base on tid and return the table content.
 * If the return table content is from the logindex memory table,
 * then the output param *mem_table point to the table in logindex memory table, otherwise *mem_table is NULL.
 */
log_index_table_t *
log_index_read_table(log_index_snapshot logindex_snapshot, log_idx_table_id_t tid, log_index_mem_table *mem_table)
{
	static log_table_cache_t table_cache;
	int			mid = (tid - 1) % logindex_snapshot->mem_tbl_size;
	log_index_mem_table table = LOG_INDEX_MEM_TBL(mid);
	LWLock	   *table_lock = LOG_INDEX_MEM_TBL_LOCK(table);
	log_index_table_t *data;

	*mem_table = NULL;

	/* Return table if it's already in shared memory */
	if (LWLockConditionalAcquire(table_lock, LW_SHARED))
	{
		if ((LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_FLUSHED) && (tid == LOG_INDEX_MEM_TBL_TID(table)))
		{
			*mem_table = table;
			return &table->data;
		}

		LWLockRelease(table_lock);
	}

	if ((strcmp(table_cache.name, logindex_snapshot->dir) != 0) ||
		tid < table_cache.min_idx_table_id || tid > table_cache.max_idx_table_id)
	{
		if (!log_index_read_seg_file(logindex_snapshot, &table_cache, LOG_INDEX_FILE_TABLE_SEGMENT_NO(tid)))
		{
			log_index_report_io_error(logindex_snapshot, tid);
			return NULL;
		}

		strcpy(table_cache.name, logindex_snapshot->dir);
	}

	if (tid < table_cache.min_idx_table_id || tid > table_cache.max_idx_table_id)
		elog(PANIC, "Failed to read tid = %ld, while min_tid = %ld and max_tid = %ld",
			 tid, table_cache.min_idx_table_id, table_cache.max_idx_table_id);

	data = LOG_INDEX_GET_CACHE_TABLE(&table_cache, tid);

	/*
	 * Replace the table with the same position in shared memory and its state
	 * is FLUSHED
	 */
	if (LWLockConditionalAcquire(table_lock, LW_EXCLUSIVE))
	{
		if (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_FLUSHED && tid != LOG_INDEX_MEM_TBL_TID(table))
			memcpy(&table->data, data, sizeof(log_index_table_t));

		LWLockRelease(table_lock);
	}

	return data;
}

bool
log_index_write_table(log_index_snapshot logindex_snapshot, log_index_mem_table table)
{
	bool		succeed = false;
	uint64		segment_no;
	log_idx_table_id_t tid;
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_index_file_segment_t *min_seg = &meta->min_segment_info;
	MemoryContext oldcontext;

#ifdef USE_INJECTION_POINTS
	if (polar_injection_point_find("test_skip_write_logindex"))
		return true;
#endif

	oldcontext = MemoryContextSwitchTo(polar_logindex_memory_context());

	tid = LOG_INDEX_MEM_TBL_TID(table);

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	/*
	 * Save logindex table base on the table id order
	 */
	if (tid == meta->max_idx_table_id + 1)
	{
		bool		active_state_before_write = (LOG_INDEX_MEM_TBL_STATE(table) == LOG_INDEX_MEM_TBL_STATE_ACTIVE);

		if (!log_index_write_table_data(logindex_snapshot, table))
			log_index_report_io_error(logindex_snapshot, LOG_INDEX_MEM_TBL_TID(table));

		/*
		 * We don't update meta when flush active memtable, before the
		 * log_index_write_table_data function, the table maybe be active, but
		 * after write table, it has become inactive, so use
		 * active_state_before_write to record table status.
		 */
		else if (active_state_before_write)
		{
			/* Flush active memtable, update corresponding lsn */
			pg_atomic_write_u64(&logindex_snapshot->flush_active_table_lsn, table->data.max_lsn);
			succeed = true;
		}
		else
		{
			SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
			meta->max_idx_table_id = Max(meta->max_idx_table_id, tid);
			meta->max_lsn = Max(meta->max_lsn, table->data.max_lsn);
			SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

			segment_no = LOG_INDEX_FILE_TABLE_SEGMENT_NO(tid);

			min_seg->segment_no = Min(min_seg->segment_no, segment_no);

			if (min_seg->segment_no == segment_no)
			{
				min_seg->max_lsn = Max(table->data.max_lsn, min_seg->max_lsn);

				min_seg->max_idx_table_id = Max(tid, min_seg->max_idx_table_id);
				min_seg->min_idx_table_id = min_seg->segment_no * LOG_INDEX_TABLE_NUM_PER_FILE + 1;
			}

			log_index_write_meta(logindex_snapshot, meta, true);

			succeed = true;
			LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_FLUSHED);
		}
	}

	LWLockRelease(LOG_INDEX_IO_LOCK);

	MemoryContextSwitchTo(oldcontext);

	return succeed;
}

static void
log_index_update_min_segment(log_index_snapshot logindex_snapshot)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_index_file_segment_t *min_seg = &meta->min_segment_info;

	min_seg->segment_no++;
	min_seg->min_idx_table_id = min_seg->segment_no * LOG_INDEX_TABLE_NUM_PER_FILE + 1;

	if (LOG_INDEX_FILE_TABLE_SEGMENT_NO(meta->max_idx_table_id) == min_seg->segment_no)
	{
		min_seg->max_idx_table_id = meta->max_idx_table_id;
		min_seg->max_lsn = meta->max_lsn;
	}
	else
	{
		log_index_table_t *table = palloc(sizeof(log_index_table_t));

		min_seg->max_idx_table_id = (min_seg->segment_no + 1) * LOG_INDEX_TABLE_NUM_PER_FILE;

		if (log_index_read_table_data(logindex_snapshot, table, min_seg->max_idx_table_id, polar_trace_logindex(DEBUG4)) == false)
		{
			POLAR_LOG_LOGINDEX_META_INFO(meta);
			ereport(PANIC,
					(errmsg("Failed to read log index which tid=%ld when truncate logindex",
							min_seg->max_idx_table_id)));
		}
		else
			min_seg->max_lsn = table->max_lsn;

		pfree(table);
	}

	log_index_write_meta(logindex_snapshot, &logindex_snapshot->meta, true);
}

static bool
log_index_rename_segment_file(log_index_snapshot logindex_snapshot, char *old_file)
{
	char		new_file[MAXPGPATH];
	uint64		new_seg_no;
	uint64		max_seg_no;
	log_index_meta_t *meta = &logindex_snapshot->meta;
	int			ret;

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_SHARED);
	max_seg_no = LOG_INDEX_FILE_TABLE_SEGMENT_NO(meta->max_idx_table_id);
	max_seg_no = Max(max_seg_no, logindex_snapshot->max_allocated_seg_no);
	new_seg_no = max_seg_no + 1;
	LOG_INDEX_FILE_TABLE_NAME(new_file, new_seg_no);

	ret = durable_rename(old_file, new_file, LOG);

	if (ret == 0)
		logindex_snapshot->max_allocated_seg_no = new_seg_no;

	LWLockRelease(LOG_INDEX_IO_LOCK);

	if (ret == 0)
		elog(LOG, "logindex rename %s to %s", old_file, new_file);

	return ret == 0;
}

static void
log_index_truncate_tbl(log_index_snapshot logindex_snapshot, uint64 min_segment_no, uint64 max_segment_no)
{
	char		path[MAXPGPATH];

	LOG_INDEX_FILE_TABLE_NAME(path, min_segment_no);
	if (max_segment_no - min_segment_no < polar_max_logindex_files)
	{
		/* Rename unused file for next segment */
		if (log_index_rename_segment_file(logindex_snapshot, path))
			return;
	}
	durable_unlink(path, LOG);
}

static void
log_index_truncate_bloom(log_index_snapshot logindex_snapshot, log_idx_table_id_t max_unused_tid)
{
	uint64		bloom_page;

	if (max_unused_tid != LOG_INDEX_TABLE_INVALID_ID)
	{
		bloom_page = LOG_INDEX_TBL_BLOOM_PAGE_NO(max_unused_tid);
		SimpleLruTruncate(&logindex_snapshot->bloom_ctl, bloom_page);
		elog(LOG, "logindex truncate all blooms before the one whose id=%ld, page=%ld", max_unused_tid, bloom_page);
	}
}

static void
log_index_truncate(log_index_snapshot logindex_snapshot, XLogRecPtr lsn)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_index_file_segment_t *min_seg = &meta->min_segment_info;
	uint64		min_segment_no = 0;
	uint64		max_segment_no;
	log_idx_table_id_t max_unused_tid = LOG_INDEX_TABLE_INVALID_ID;

	while (true)
	{
		LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

		if (meta->crc == 0 || XLogRecPtrIsInvalid(meta->max_lsn) ||
			XLogRecPtrIsInvalid(min_seg->max_lsn) || min_seg->max_lsn >= lsn)
		{
			LWLockRelease(LOG_INDEX_IO_LOCK);
			break;
		}

		POLAR_ASSERT_PANIC(LOG_INDEX_FILE_TABLE_SEGMENT_NO(meta->max_idx_table_id) >= min_seg->segment_no);
		POLAR_ASSERT_PANIC(meta->max_idx_table_id >= min_seg->max_idx_table_id);

		/* Keep last saved segment file */
		if (LOG_INDEX_FILE_TABLE_SEGMENT_NO(meta->max_idx_table_id) == min_seg->segment_no)
		{
			LWLockRelease(LOG_INDEX_IO_LOCK);
			break;
		}

		/*
		 * Update meta first. If meta update succeed but fail to remove files,
		 * we will not read these files. Otherwise if we remove files succeed
		 * but fail to update meta, we will fail to read file base on meta
		 * data.
		 */
		max_segment_no = LOG_INDEX_FILE_TABLE_SEGMENT_NO(meta->max_idx_table_id);
		min_segment_no = min_seg->segment_no;
		max_unused_tid = min_seg->max_idx_table_id;
		log_index_update_min_segment(logindex_snapshot);
		max_segment_no = Max(logindex_snapshot->max_allocated_seg_no, max_segment_no);
		LWLockRelease(LOG_INDEX_IO_LOCK);
		log_index_truncate_tbl(logindex_snapshot, min_segment_no, max_segment_no);
	}
	log_index_truncate_bloom(logindex_snapshot, max_unused_tid);
	polar_logindex_truncate_local_cache(logindex_snapshot, min_segment_no);
}

void
polar_logindex_truncate(log_index_snapshot logindex_snapshot, XLogRecPtr lsn)
{
	if (!XLogRecPtrIsInvalid(lsn))
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(polar_logindex_memory_context());

		log_index_truncate(logindex_snapshot, lsn);

		MemoryContextSwitchTo(oldcontext);

		elog(LOG, "Truncate logindex %s from lsn=%lX", logindex_snapshot->dir, lsn);
	}
}

static bool
log_index_exists_in_saved_table(log_index_snapshot logindex_snapshot, log_index_lsn_info lsn_info)
{
	uint32		mid;
	uint32		i;
	BufferTag	tag;
	log_index_lsn_info_t saved_lsn;
	log_index_mem_table table;

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	mid = LOG_INDEX_MEM_TBL_PREV_ID(LOG_INDEX_MEM_TBL_ACTIVE_ID);
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

	table = LOG_INDEX_MEM_TBL(mid);

	if (LOG_INDEX_MEM_TBL_STATE(table) != LOG_INDEX_MEM_TBL_STATE_FLUSHED)
		return false;

	ClearBufferTag(&tag);

	saved_lsn.tag = &tag;

	for (i = table->data.last_order; i > 0; i--)
	{
		if (log_index_get_order_lsn(&table->data, i - 1, &saved_lsn) != lsn_info->lsn)
			return false;

		if (BufferTagsEqual(lsn_info->tag, saved_lsn.tag))
			return true;
	}

	return false;
}

void
log_index_insert_lsn(log_index_snapshot logindex_snapshot, log_index_lsn_info lsn_info, uint32 key)
{
	log_index_mem_table active = NULL;
	bool		new_item;
	bool		need_flush_lock = logindex_snapshot->flush_active_table;
	log_seg_id_t head = LOG_INDEX_TBL_INVALID_SEG;

	POLAR_ASSERT_PANIC(lsn_info->prev_lsn < lsn_info->lsn);

	active = LOG_INDEX_MEM_TBL_ACTIVE();

	/*
	 * 1. Logindex table state is atomic uint32, it's safe to change state
	 * without table lock 2. Only one process insert lsn, so it's safe to
	 * check exists page without hash lock
	 */
	if (LOG_INDEX_MEM_TBL_STATE(active) == LOG_INDEX_MEM_TBL_STATE_ACTIVE &&
		LOG_INDEX_SAME_TABLE_LSN_PREFIX(&active->data, lsn_info->lsn))
		head = log_index_mem_tbl_exists_page(lsn_info->tag, &active->data, key);

	new_item = (head == LOG_INDEX_TBL_INVALID_SEG);

	if (!new_item && !log_index_mem_seg_full(active, head))
	{
		uint8		idx;
		log_item_head_t *item;

		/*
		 * When adding lsn, the checkpointer may be flushing the active table
		 * to the disk, so we use a LWlock for concurrency control.
		 */
		if (need_flush_lock)
			LWLockAcquire(LOG_INDEX_FLUSH_ACTIVE_TBL_LOCK, LW_EXCLUSIVE);

		LWLockAcquire(LOG_INDEX_HASH_LOCK(key), LW_EXCLUSIVE);
		idx = log_index_append_lsn(active, head, lsn_info);
		item = log_index_item_head(&active->data, head);
		LOG_INDEX_MEM_TBL_ADD_ORDER(&active->data, item->tail_seg, idx);
		LWLockRelease(LOG_INDEX_HASH_LOCK(key));
	}
	else
	{
		log_seg_id_t dst;
		log_index_mem_table old_active = active;

		dst = log_index_next_free_seg(logindex_snapshot, lsn_info->lsn, &active);

		POLAR_ASSERT_PANIC(dst != LOG_INDEX_TBL_INVALID_SEG);

		/*
		 * When adding lsn, the checkpointer may be flushing the active table
		 * to the disk, so we use a LWlock for concurrency control.
		 */
		if (need_flush_lock)
			LWLockAcquire(LOG_INDEX_FLUSH_ACTIVE_TBL_LOCK, LW_EXCLUSIVE);

		LWLockAcquire(LOG_INDEX_HASH_LOCK(key), LW_EXCLUSIVE);

		if (new_item || active != old_active)
			log_index_insert_new_item(lsn_info, active, key, dst);
		else
			log_index_insert_new_seg(active, head, dst, lsn_info);

		LOG_INDEX_MEM_TBL_ADD_ORDER(&active->data, dst, 0);
		LWLockRelease(LOG_INDEX_HASH_LOCK(key));
	}

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	active->data.max_lsn = Max(lsn_info->lsn, active->data.max_lsn);
	active->data.min_lsn = Min(lsn_info->lsn, active->data.min_lsn);
	logindex_snapshot->max_lsn = active->data.max_lsn;
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

	/*
	 * It must be placed at the end, because modifying active->data.max_lsn
	 * will also affect the calculation of table CRC.
	 */
	if (need_flush_lock)
		LWLockRelease(LOG_INDEX_FLUSH_ACTIVE_TBL_LOCK);
}

void
polar_logindex_add_lsn(log_index_snapshot logindex_snapshot, BufferTag *tag, XLogRecPtr prev, XLogRecPtr lsn)
{
	uint32		key = LOG_INDEX_MEM_TBL_HASH_PAGE(tag);
	log_index_meta_t *meta = NULL;
	log_index_lsn_info_t lsn_info;

	POLAR_ASSERT_PANIC(tag != NULL && lsn > prev);

	meta = &logindex_snapshot->meta;

	lsn_info.tag = tag;
	lsn_info.lsn = lsn;
	lsn_info.prev_lsn = prev;

	if (unlikely(!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_ADDING)))
	{
		/*
		 * Insert logindex from meta->start_lsn, so We don't save logindex
		 * which lsn is less then meta->start_lsn
		 */
		if (lsn < meta->start_lsn)
			return;

		/*
		 * If log index initialization is not finished we don't save lsn if
		 * it's less than max saved lsn, which means it's already in saved
		 * table
		 */
		if (lsn < meta->max_lsn)
			return;

		/*
		 * If lsn is equal to max saved lsn then we check whether the tag is
		 * in saved table
		 */
		if (meta->max_lsn == lsn
			&& log_index_exists_in_saved_table(logindex_snapshot, &lsn_info))
			return;

		/*
		 * If we come here which means complete to check lsn overlap then we
		 * can save lsn to logindex memory table
		 */
		pg_atomic_fetch_or_u32(&logindex_snapshot->state, POLAR_LOGINDEX_STATE_ADDING);
		elog(LOG, "%s log index is insert from %lX", logindex_snapshot->dir, lsn);
	}

	log_index_insert_lsn(logindex_snapshot, &lsn_info, key);

	if (unlikely(polar_trace_logindex_messages <= DEBUG4))
	{
		log_index_mem_table active = LOG_INDEX_MEM_TBL_ACTIVE();
		uint32		last_order = active->data.last_order;

		ereport(LOG, (errmsg("%s add %lX, t=%ld, o=%d, i=%d, f=%d, s=%d " POLAR_LOG_BUFFER_TAG_FORMAT,
							 logindex_snapshot->dir,
							 lsn,
							 active->data.idx_table_id,
							 last_order,
							 active->data.idx_order[last_order - 1],
							 active->free_head,
							 pg_atomic_read_u32(&active->state),
							 POLAR_LOG_BUFFER_TAG(tag)),
					  errhidestmt(true),
					  errhidecontext(true)));
	}
}

log_item_head_t *
log_index_tbl_find(BufferTag *tag,
				   log_index_table_t *table, uint32 key)
{
	log_seg_id_t item_id;

	POLAR_ASSERT_PANIC(table != NULL);

	item_id = log_index_mem_tbl_exists_page(tag, table, key);
	return log_index_item_head(table, item_id);
}

XLogRecPtr
polar_get_logindex_snapshot_max_lsn(log_index_snapshot logindex_snapshot)
{
	XLogRecPtr	max_lsn = InvalidXLogRecPtr;

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	max_lsn = logindex_snapshot->max_lsn;
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);
	return max_lsn;
}

/*
 * POLAR: load flushed/active tables from storages
 */
void
polar_load_logindex_snapshot_from_storage(log_index_snapshot logindex_snapshot, XLogRecPtr start_lsn)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_idx_table_id_t new_max_idx_table_id = LOG_INDEX_TABLE_INVALID_ID;
	log_index_mem_table active = LOG_INDEX_MEM_TBL_ACTIVE();
	log_index_mem_table mem_tbl = NULL;
	static log_index_table_t table;
	int			mid = 0;
	log_idx_table_id_t tid = 0,
				min_tid = 0;
	uint32		state = pg_atomic_read_u32(&logindex_snapshot->state);

	/*
	 * If it's Primary node, we only load tables whose min_lsn is less than
	 * start_lsn. But if we enable wal prefetch, we will create lsn iterator
	 * during recovery, so loading flushed table into memory can improve
	 * performance in some degree. If it's replica node, we will load all
	 * saved table from max_idx_table_id to memory table. It's optimization
	 * for the following page iterator, saving time to load table from
	 * storage.
	 */

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	if (log_index_get_meta(logindex_snapshot, meta))
		new_max_idx_table_id = meta->max_idx_table_id;

	LWLockRelease(LOG_INDEX_IO_LOCK);

	/* No table in storage */
	if (new_max_idx_table_id == LOG_INDEX_TABLE_INVALID_ID)
		return;

	/*
	 * POLAR: if we are initializing now, we load tables from big to small we
	 * cannot load all tables, because memtable is limited, so we should
	 * calculate min table to load
	 */
	if (!(state & POLAR_LOGINDEX_STATE_INITIALIZED))
	{
		POLAR_ASSERT_PANIC(!XLogRecPtrIsInvalid(start_lsn));

		/* we load at most mem_tbl_size tables */
		if (new_max_idx_table_id > logindex_snapshot->mem_tbl_size)
			min_tid = Max(new_max_idx_table_id - logindex_snapshot->mem_tbl_size + 1,
						  meta->min_segment_info.min_idx_table_id);
		else
			min_tid = meta->min_segment_info.min_idx_table_id;

		/* min_segment_info.min_idx_table_id = 0 ? */
		if (min_tid == LOG_INDEX_TABLE_INVALID_ID)
			min_tid = new_max_idx_table_id;
	}
	else
	{
		/*
		 * When db start, there is no table to load, so active table_id is
		 * still invalid, at this situation, we should assign tid to active
		 * table(tid = 1)
		 */
		if (LOG_INDEX_MEM_TBL_TID(active) == LOG_INDEX_TABLE_INVALID_ID)
			log_index_wait_active(logindex_snapshot, active, InvalidXLogRecPtr);

		min_tid = LOG_INDEX_MEM_TBL_TID(active);
		/* We cannot wrap active table slot, so limit max tid to load */
		new_max_idx_table_id = Min(new_max_idx_table_id,
								   min_tid + logindex_snapshot->mem_tbl_size - 1);
	}

	POLAR_ASSERT_PANIC(min_tid != LOG_INDEX_TABLE_INVALID_ID);

	/* If we have more flushed tables to loaded */
	if (new_max_idx_table_id >= min_tid)
	{
		/* tid from big to small */
		tid = new_max_idx_table_id;

		while (tid >= min_tid)
		{
			mid = (tid - 1) % logindex_snapshot->mem_tbl_size;
			mem_tbl = LOG_INDEX_MEM_TBL(mid);

			/* POLAR: mark current memory table FLUSHED */
			LWLockAcquire(LOG_INDEX_MEM_TBL_LOCK(mem_tbl), LW_EXCLUSIVE);
			if (!log_index_read_table_data(logindex_snapshot, &table, tid, LOG))
			{
				POLAR_LOG_LOGINDEX_META_INFO(meta);
				ereport(PANIC,
						(errmsg("Failed to read log index which tid=%ld when load logindex", tid)));
			}
			memcpy(&mem_tbl->data, &table, sizeof(log_index_table_t));
			LOG_INDEX_MEM_TBL_SET_STATE(mem_tbl, LOG_INDEX_MEM_TBL_STATE_FLUSHED);
			LOG_INDEX_MEM_TBL_FREE_HEAD(mem_tbl) = LOG_INDEX_MEM_TBL_SEG_NUM;
			polar_logindex_invalid_bloom_cache(logindex_snapshot, tid);
			LWLockRelease(LOG_INDEX_MEM_TBL_LOCK(mem_tbl));

			POLAR_ASSERT_PANIC(table.idx_table_id == tid);
			tid--;

			if (!XLogRecPtrIsInvalid(start_lsn) &&
				start_lsn >= table.min_lsn)
				break;
		}

		SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
		/* Switch to the old active table */
		LOG_INDEX_MEM_TBL_ACTIVE_ID = (new_max_idx_table_id - 1) % logindex_snapshot->mem_tbl_size;
		active = LOG_INDEX_MEM_TBL_ACTIVE();
		logindex_snapshot->max_idx_table_id = new_max_idx_table_id;
		logindex_snapshot->max_lsn = active->data.max_lsn;
		/* Switch to the new active table */
		LOG_INDEX_MEM_TBL_ACTIVE_ID = new_max_idx_table_id % logindex_snapshot->mem_tbl_size;
		active = LOG_INDEX_MEM_TBL_ACTIVE();
		SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

		/* wait active to become available */
		log_index_wait_active(logindex_snapshot, active, InvalidXLogRecPtr);
	}

	/*
	 * If logindex is initialized we will try to read active table data from
	 * storage. When we flush active table data to storage we will not update
	 * logindex meta
	 */
	if (!(state & POLAR_LOGINDEX_STATE_INITIALIZED))
		return;

	POLAR_ASSERT_PANIC(active->data.idx_table_id != LOG_INDEX_TABLE_INVALID_ID);

	/*
	 * Read active mem table, maybe table has been reused, so must make sure
	 * table.idx_table_id == read_idx_table_id
	 */
	if (log_index_read_table_data(logindex_snapshot, &table, LOG_INDEX_MEM_TBL_TID(active), polar_trace_logindex(DEBUG4)) &&
		table.idx_table_id == LOG_INDEX_MEM_TBL_TID(active))
	{
		/* Table data in storage is fresh */
		if (table.max_lsn > active->data.max_lsn)
		{
			LWLockAcquire(LOG_INDEX_MEM_TBL_LOCK(active), LW_EXCLUSIVE);
			memcpy(&active->data, &table, sizeof(log_index_table_t));
			LWLockRelease(LOG_INDEX_MEM_TBL_LOCK(active));
		}

		SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
		POLAR_ASSERT_PANIC(active->data.max_lsn >= logindex_snapshot->max_lsn);
		logindex_snapshot->max_idx_table_id = LOG_INDEX_MEM_TBL_TID(active);
		logindex_snapshot->max_lsn = active->data.max_lsn;
		SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

		/*
		 * When we read active memtable from storage, maybe free_head is too
		 * old
		 */
		while (!LOG_INDEX_MEM_TBL_FULL(active))
		{
			log_item_head_t *item = log_index_item_head(&active->data, LOG_INDEX_MEM_TBL_FREE_HEAD(active));

			if (item == NULL || item->head_seg == LOG_INDEX_TBL_INVALID_SEG)
				break;

			LOG_INDEX_MEM_TBL_UPDATE_FREE_HEAD(active);
		}
	}
}

uint64
polar_logindex_mem_tbl_size(log_index_snapshot logindex_snapshot)
{
	return logindex_snapshot != NULL ? logindex_snapshot->mem_tbl_size : 0;
}

uint64
polar_logindex_used_mem_tbl_size(log_index_snapshot logindex_snapshot)
{
	log_idx_table_id_t mem_tbl_size = 0;

	if (logindex_snapshot != NULL)
	{
		LWLockAcquire(LOG_INDEX_IO_LOCK, LW_SHARED);
		SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
		mem_tbl_size = logindex_snapshot->max_idx_table_id -
			logindex_snapshot->meta.max_idx_table_id;
		SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);
		LWLockRelease(LOG_INDEX_IO_LOCK);
	}

	return mem_tbl_size;
}

uint64
polar_logindex_convert_mem_tbl_size(uint64 mem_size)
{
	return (mem_size * 1024L * 1024L) / (sizeof(log_index_mem_table_t) + sizeof(LWLockPadded));
}

const char *
polar_get_logindex_snapshot_dir(log_index_snapshot logindex_snapshot)
{
	return logindex_snapshot->dir;
}

XLogRecPtr
polar_get_logindex_snapshot_storage_min_lsn(log_index_snapshot logindex_snapshot)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	log_index_file_segment_t *min_seg = &meta->min_segment_info;
	log_index_table_t *table = NULL;
	XLogRecPtr	min_lsn = InvalidXLogRecPtr;

	table = palloc(sizeof(log_index_table_t));

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_SHARED);

	if (min_seg->min_idx_table_id != LOG_INDEX_TABLE_INVALID_ID)
	{
		if (log_index_read_table_data(logindex_snapshot, table, min_seg->min_idx_table_id, LOG) == false)
		{
			POLAR_LOG_LOGINDEX_META_INFO(meta);
			ereport(PANIC,
					(errmsg("Failed to read log index which tid=%ld when truncate logindex",
							min_seg->min_idx_table_id)));
		}

		min_lsn = table->min_lsn;
	}

	LWLockRelease(LOG_INDEX_IO_LOCK);
	pfree(table);

	return min_lsn;
}

/*
 * The primary can reset the shared logindex on restart while the replica
 * keeps running.  FLUSHED then no longer implies that the table is on disk.
 * Requeue every such table before allowing writes, or the writer will keep
 * looking for the same next table and the inserter could reuse its slot.
 *
 * Startup can still insert WAL and switch tables during promotion.  Snapshot
 * the upper bound, then recheck each slot under its table lock.  New tables
 * beyond that bound cannot have been flushed before the reset.  Once a slot
 * is INACTIVE, startup cannot reuse it without first saving the table.
 * Take table locks without the I/O lock, as in the flush path.
 */
static void
log_index_requeue_unsaved_tables(log_index_snapshot logindex_snapshot,
								 log_idx_table_id_t max_saved_tid)
{
	log_idx_table_id_t active_tid;

	SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
	active_tid = LOG_INDEX_MEM_TBL_TID(LOG_INDEX_MEM_TBL_ACTIVE());
	SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

	for (log_idx_table_id_t tid = max_saved_tid + 1; tid <= active_tid; tid++)
	{
		int			mid = (tid - 1) % logindex_snapshot->mem_tbl_size;
		log_index_mem_table table = LOG_INDEX_MEM_TBL(mid);
		LWLock	   *lock = LOG_INDEX_MEM_TBL_LOCK(table);
		uint32		state;
		XLogRecPtr	min_lsn;

		LWLockAcquire(lock, LW_EXCLUSIVE);
		state = LOG_INDEX_MEM_TBL_STATE(table);

		/* The sampled active table may already have become inactive. */
		if (LOG_INDEX_MEM_TBL_TID(table) != tid ||
			(state != LOG_INDEX_MEM_TBL_STATE_FLUSHED &&
			 state != LOG_INDEX_MEM_TBL_STATE_INACTIVE &&
			 !(tid == active_tid && state == LOG_INDEX_MEM_TBL_STATE_ACTIVE)))
			ereport(FATAL,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot promote logindex \"%s\": table %llu is missing from memory and shared storage",
							logindex_snapshot->dir, (unsigned long long) tid),
					 errhint("Stop and start the postmaster to reset the storage mount and promotion state before requesting promotion again.")));

		/* Inserts update the active table's LSNs under the snapshot lock. */
		SpinLockAcquire(LOG_INDEX_SNAPSHOT_LOCK);
		min_lsn = table->data.min_lsn;
		SpinLockRelease(LOG_INDEX_SNAPSHOT_LOCK);

		/* The primary may already have reused table IDs after the reset. */
		if (min_lsn < logindex_snapshot->promoted_info.old_primary_saved_max_lsn)
			ereport(FATAL,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("cannot promote logindex \"%s\": table %llu overlaps the saved logindex",
							logindex_snapshot->dir, (unsigned long long) tid),
					 errhint("Stop and start the postmaster to reset the storage mount and promotion state before requesting promotion again.")));

		if (state == LOG_INDEX_MEM_TBL_STATE_FLUSHED)
			LOG_INDEX_MEM_TBL_SET_STATE(table, LOG_INDEX_MEM_TBL_STATE_INACTIVE);

		LWLockRelease(lock);
	}
}

void
polar_replica_promote_logindex(log_index_snapshot logindex_snapshot, bool missing_ok)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	SlruShared	shared = logindex_snapshot->bloom_ctl.shared;
	log_index_promoted_info_t *promoted_info = &logindex_snapshot->promoted_info;
	log_idx_table_id_t max_saved_tid;

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	if (!log_index_get_meta(logindex_snapshot, meta))
	{
		if (!missing_ok)
			elog(FATAL, "Failed to read logindex meta from shared storage");

		/* An absent fullpage index has no saved tables or LSN boundary. */
		elog(WARNING, "Failed to get logindex meta from storage");
		polar_logindex_snapshot_remove_data(logindex_snapshot);
		MemSet(meta, 0, sizeof(log_index_meta_t));
	}

	max_saved_tid = meta->max_idx_table_id;
	promoted_info->old_primary_saved_max_lsn = meta->max_lsn;
	promoted_info->old_primary_saved_max_tid = max_saved_tid;
	promoted_info->old_primary_max_tid = max_saved_tid;

	LWLockRelease(LOG_INDEX_IO_LOCK);

	/* Reconcile both sides of the saved table boundary before going writable. */
	log_index_requeue_unsaved_tables(logindex_snapshot, max_saved_tid);
	log_index_update_replica_table_state(logindex_snapshot, max_saved_tid);

	shared->polar_replica_promoting = true;
	pg_atomic_fetch_or_u32(&logindex_snapshot->state, POLAR_LOGINDEX_STATE_WRITABLE);

	elog(LOG, "Logindex %s is promoted", logindex_snapshot->dir);
	POLAR_LOG_LOGINDEX_META_INFO(meta);
}

XLogRecPtr
polar_logindex_check_valid_start_lsn(log_index_snapshot logindex_snapshot)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;
	XLogRecPtr	start_lsn = InvalidXLogRecPtr;

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);

	if (!XLogRecPtrIsInvalid(meta->start_lsn))
		start_lsn = meta->start_lsn;
	else if (InRecovery && reachedConsistency)
	{
		/*
		 * When reach consistency in replica node, read meta from storage is
		 * meta start lsn is invalid
		 */
		if (!polar_logindex_check_state(logindex_snapshot, POLAR_LOGINDEX_STATE_WRITABLE))
		{
			if (log_index_get_meta(logindex_snapshot, meta))
				start_lsn = meta->start_lsn;
			else
				elog(FATAL, "Failed to read logindex meta from shared storage");
		}
	}

	LWLockRelease(LOG_INDEX_IO_LOCK);

	return start_lsn;
}

void
polar_logindex_set_start_lsn(log_index_snapshot logindex_snapshot, XLogRecPtr start_lsn)
{
	log_index_meta_t *meta = &logindex_snapshot->meta;

	POLAR_ASSERT_PANIC(!XLogRecPtrIsInvalid(start_lsn));

	LWLockAcquire(LOG_INDEX_IO_LOCK, LW_EXCLUSIVE);
	meta->start_lsn = start_lsn;
	log_index_write_meta(logindex_snapshot, meta, false);
	LWLockRelease(LOG_INDEX_IO_LOCK);
}

void
polar_logindex_set_bgworker_latch(log_index_snapshot logindex_snapshot, struct Latch *latch)
{
	logindex_snapshot->bg_worker_latch = latch;
}

int
polar_trace_logindex(int trace_level)
{
	if (trace_level < LOG &&
		trace_level >= polar_trace_logindex_messages)
		return LOG;

	return trace_level;
}

void
polar_logindex_update_promoted_info(log_index_snapshot logindex_snapshot, XLogRecPtr last_replayed_lsn)
{
	log_index_promoted_info_t *info = &logindex_snapshot->promoted_info;

	info->old_primary_max_inserted_lsn = last_replayed_lsn;
	info->old_primary_max_tid = logindex_snapshot->max_idx_table_id;

	ereport(LOG, errmsg("update logindex snapshot %s's promoted info as"
						" max saved lsn %X/%X at saved tid %ld,"
						" max inserted lsn %X/%X at tid %ld for old primary",
						logindex_snapshot->dir,
						LSN_FORMAT_ARGS(info->old_primary_saved_max_lsn),
						info->old_primary_saved_max_tid,
						LSN_FORMAT_ARGS(info->old_primary_max_inserted_lsn),
						info->old_primary_max_tid));
}

static void
polar_logindex_local_cache_seg2str(char *seg_str, uint64 segno, bool long_segment_names)
{
	LOG_INDEX_LOCAL_CACHE_SEG_NAME(seg_str, segno);
}

void
polar_logindex_create_local_cache(log_index_snapshot logindex_snapshot, const char *cache_name, uint32 max_segments)
{
	uint32		io_permission = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE |
		POLAR_CACHE_SHARED_FILE_READ;

	logindex_snapshot->segment_cache = polar_create_local_cache(cache_name, logindex_snapshot->dir,
																max_segments, LOG_INDEX_TABLE_NUM_PER_FILE * sizeof(log_index_table_t),
																LWTRANCHE_POLAR_LOGINDEX_LOCAL_CACHE, io_permission, false,
																polar_logindex_local_cache_seg2str);
	/* POLAR: remove local cache file after create local cache */
	if (logindex_snapshot->segment_cache)
		polar_local_cache_move_trash(logindex_snapshot->segment_cache->dir_name);
}

/*
 * POLAR: total_segment_size just an estimated value, it's very expensive
 * to get real total_segment_size, but it's no need real value, it's just
 * a hint(we will try again later)
 */
uint64
polar_get_estimate_fullpage_segment_size(log_index_snapshot logindex_snapshot)
{
	uint64		estimate_total_segment_size = 0;
	log_idx_table_id_t max_tid = 0,
				min_tid = 0;

	/* read without logindex snapshot spinlock */
	min_tid = pg_atomic_read_u64((pg_atomic_uint64 *) &(logindex_snapshot->meta.min_segment_info.min_idx_table_id));
	max_tid = pg_atomic_read_u64((pg_atomic_uint64 *) &(logindex_snapshot->max_idx_table_id));

	if (unlikely(max_tid < min_tid))
		return 0;

	/*
	 * NOTE: we assume a logindex table contains 4096 fullpages, so segment
	 * size is 4096 * 8192 * table_num
	 */
	estimate_total_segment_size = 1L * (LOG_INDEX_MEM_TBL_SEG_NUM * BLCKSZ / (1024 * 1024L))
		* (max_tid - min_tid);
	return estimate_total_segment_size;
}
