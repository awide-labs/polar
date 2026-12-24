/*-------------------------------------------------------------------------
 *
 * polar_local_cache.c
 *	  Cache shared storage segments in local files.
 *
 * Local files and writeback tracking
 *
 * The local files hold the cached data. The writeback tracker keeps
 * metadata in shared memory. Its hash table maps each tracked segment
 * number to one of max_segments slots. Only writers allocate slots.
 * Each slot records whether a segment is dirty and where to start flushing.
 *
 * A flush copies dirty data to shared storage or, on a replica, records
 * the segment in a flush list for promotion. Checkpoint and eviction
 * return flushed slots to the free list. The local files stay in place,
 * so the cache can hold more than max_segments files.
 *
 * File stripes separate reader synchronization from the cache-wide
 * ctl_lock. Counting readers in tracker slots would serialize updates
 * under ctl_lock before and after each read. Even a local hit could then
 * force a dirty eviction just to make room for a reader.
 *
 * Locking
 *
 * The segment number selects a file stripe independently of the tracker.
 * Readers share the stripe, so a complete local read never takes ctl_lock.
 * Writers, refills and removals take the stripe exclusively before changing
 * the file.
 *
 * ctl_lock protects the tracker hash, free list and flush-list updates.
 * A slot's exclusive io_lock pins its hash entry and protects its dirty
 * range across I/O. Writeback during checkpoint or eviction only reads the
 * local file, so it can run alongside readers without taking a stripe.
 * It drops ctl_lock during shared storage I/O and reacquires it before
 * marking the slot clean. PostgreSQL releases these LWLocks on ERROR.
 *
 * A full scan takes flush_lock, then maintenance_lock shared. Eviction
 * also takes maintenance_lock shared and can flush another slot during
 * the scan. Promotion takes maintenance_lock exclusively, then all stripes
 * in ascending order to stabilize permissions and drain file operations.
 *
 * File operations take the stripe before ctl_lock. A writer that needs
 * eviction drops both locks before acquiring maintenance_lock.
 *
 * While holding ctl_lock, only try to acquire io_lock. Before waiting
 * for a busy slot, release ctl_lock and any stripe, then redo the lookup
 * or recheck the slot after waking.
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
 *	  src/backend/utils/cache/polar_local_cache.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "miscadmin.h"
#include "pgstat.h"
#include "storage/fd.h"
#include "storage/polar_fd.h"
#include "storage/shmem.h"
#include "utils/guc.h"
#include "utils/injection_point.h"
#include "utils/polar_local_cache.h"

int			polar_clog_max_local_cache_segments = 0;
int			polar_commit_ts_max_local_cache_segments = 0;
int			polar_multixact_max_local_cache_segments = 0;
int			polar_csnlog_max_local_cache_segments = 0;

#define POLAR_CACHE_IS_OCCUPIED_SEGMENT(seg)    ((seg)->status & POLAR_CACHE_SEG_OCCUPIED)
#define POLAR_CACHE_IS_CLEAN_SEGMENT(seg)       (!((seg)->status & POLAR_CACHE_SEG_DIRTY))
#define POLAR_CACHE_STRIPE(segno) ((segno) % POLAR_LOCAL_CACHE_STRIPES)

#define POLAR_LOG_IO_ERROR(__segno, __file_type, __offset, __size, __io_return, __errcause) \
	do { \
		if (io_error) \
		{ \
			io_error->segno = (__segno); \
			io_error->file_type = (__file_type); \
			io_error->offset = (__offset); \
			io_error->size = (__size); \
			io_error->io_return = (__io_return); \
			io_error->save_errno = errno; \
			io_error->errcause = (__errcause); \
		} \
	} while (0)

typedef enum polar_copy_direction
{
	LOCAL_TO_SHARED,
	SHARED_TO_LOCAL
}			polar_copy_direction;

static bool polar_local_cache_flush(polar_local_cache cache, polar_io_segment * io_seg, polar_cache_io_error * io_error);

static void
polar_default_convert_seg2str(char *buf, uint64 segno, bool long_segment_names)
{
	if (long_segment_names)
		sprintf(buf, "%015llX", (long long unsigned int) segno);
	else
		sprintf(buf, "%04lX", segno);
}

static bool
polar_record_local_flushed_seg(polar_local_cache cache, polar_io_segment * seg, polar_cache_io_error * io_error)
{
	char		path[MAXPGPATH];
	int			fd;
	ssize_t		write_size;
	uint64		segno = seg->segno;
	uint64		flushed_times = cache->local_flushed_times;

	POLAR_LOCAL_CACHE_META_PATH(path, cache, flushed_times);

	pgstat_report_wait_start(WAIT_EVENT_CACHE_LOCAL_OPEN);
	INJECTION_POINT("polar-local-cache-before-flush-list-open");
	fd = OpenTransientFile(path, O_RDWR | O_CREAT | O_APPEND | PG_BINARY);
	pgstat_report_wait_end();

	if (fd < 0)
	{
		POLAR_LOG_IO_ERROR(flushed_times, POLAR_LOCAL_CACHE_META, POLAR_UNKNOWN_CACHE_OFFSET,
						   POLAR_UNKNOWN_CACHE_SIZE, fd, POLAR_CACHE_OPEN_FAILED);

		/*
		 * The caller holds the cache lock and still owns it on return, see
		 * polar_local_cache_flush().
		 */
		return false;
	}

	/* clean errno left before */
	errno = 0;
	pgstat_report_wait_start(WAIT_EVENT_CACHE_LOCAL_WRITE);
	write_size = polar_write(fd, (void *) &segno, sizeof(segno));
	pgstat_report_wait_end();

	if (write_size != sizeof(segno))
	{
		/* if write didn't set errno, assume problem is no disk space */
		if (errno == 0)
			errno = ENOSPC;
		POLAR_LOG_IO_ERROR(flushed_times, POLAR_LOCAL_CACHE_META, POLAR_UNKNOWN_CACHE_OFFSET,
						   POLAR_UNKNOWN_CACHE_SIZE, write_size, POLAR_CACHE_WRITE_FAILED);
	}

	CloseTransientFile(fd);

	return write_size == sizeof(segno);
}

static Size
polar_local_cache_size(uint32 max_segments)
{
	Size		sz = MAXALIGN(sizeof(polar_local_cache_data));

	sz += MAXALIGN(sizeof(LWLockPadded));	/* ctl_lock */
	sz += MAXALIGN(max_segments * sizeof(polar_io_segment));	/* io_seg_items[] */
	sz += MAXALIGN(POLAR_SUCCESSOR_LIST_SIZE(max_segments));	/* free_items_list */

	return sz;
}

Size
polar_local_cache_shmem_size(uint32 max_segments)
{
	Size		sz = polar_local_cache_size(max_segments);

	sz += hash_estimate_size(max_segments, sizeof(polar_io_seg_entry));

	return MAXALIGN(sz);
}

static int
polar_segment_compare(const void *seg1, const void *seg2, size_t size)
{
	uint64	   *left = (uint64 *) seg1;
	uint64	   *right = (uint64 *) seg2;

	return *left == *right ? 0 : 1;
}

static void
polar_local_cache_attach_hashmap(polar_local_cache cache)
{
	HASHCTL		info;

	memset(&info, 0, sizeof(info));

	info.keysize = sizeof(uint64);
	info.entrysize = sizeof(polar_io_seg_entry);
	info.match = polar_segment_compare;

	cache->hash_io_seg = ShmemInitHash(cache->hash_name, cache->max_segments,
									   cache->max_segments, &info, HASH_ELEM | HASH_BLOBS | HASH_COMPARE);

}

static void
polar_local_cache_hash_init(polar_local_cache cache, const char *name)
{
#define LOCAL_CACHE_HASH_SUFFIX " local cache hash"

	snprintf(cache->hash_name, POLAR_LOCAL_CACHE_HASH_LEN, "%s%s", name, LOCAL_CACHE_HASH_SUFFIX);
	cache->hash_name[POLAR_LOCAL_CACHE_HASH_LEN - 1] = '\0';
	polar_local_cache_attach_hashmap(cache);
}

polar_local_cache
polar_create_local_cache(const char *cache_name, const char *dir_name,
						 uint32 max_segments, Size segment_size,
						 int tranche_id, uint32 io_permission, bool long_segment_names,
						 polar_segment_file_path seg_path)
{
#define LOCAL_CACHE_SUFFIX "_local_cache"
	polar_local_cache cache;
	bool		found;
	char	   *name;
	size_t		size = strlen(cache_name) + strlen(LOCAL_CACHE_SUFFIX) + 1;

	name = palloc(size);
	snprintf(name, size, "%s%s", cache_name, LOCAL_CACHE_SUFFIX);

	cache = (polar_local_cache) ShmemInitStruct(name, polar_local_cache_size(max_segments), &found);

	if (!IsUnderPostmaster)
	{
		char	   *ptr = (char *) cache;
		Size		offset = MAXALIGN(sizeof(polar_local_cache_data));

		POLAR_ASSERT_PANIC(!found);
		memset(cache, 0, sizeof(polar_local_cache_data));

		strlcpy(cache->dir_name, dir_name, sizeof(cache->dir_name));

		cache->ctl_lock = (LWLockPadded *) (ptr + offset);
		offset += MAXALIGN(sizeof(LWLockPadded));

		cache->io_seg_items = (polar_io_segment *) (ptr + offset);
		MemSet(cache->io_seg_items, 0, max_segments * sizeof(polar_io_segment));
		offset += MAXALIGN(max_segments * sizeof(polar_io_segment));

		cache->free_items_list = polar_successor_list_init((void *) (ptr + offset), max_segments);
		offset += MAXALIGN(POLAR_SUCCESSOR_LIST_SIZE(max_segments));

		POLAR_ASSERT_PANIC(offset == polar_local_cache_size(max_segments));

		if (seg_path == NULL)
			cache->seg_path = polar_default_convert_seg2str;
		else
			cache->seg_path = seg_path;

		cache->long_segment_names = long_segment_names;
		cache->max_segments = max_segments;
		cache->segment_size = segment_size;

		cache->io_permission = io_permission & POLAR_CACHE_IO_PERMISSION_MASK;
		cache->local_flushed_times = 1;

		LWLockInitialize(POLAR_LOCAL_CACHE_LOCK(cache), tranche_id);
		LWLockInitialize(&cache->flush_lock, tranche_id);
		LWLockInitialize(&cache->maintenance_lock, tranche_id);
		for (int i = 0; i < POLAR_LOCAL_CACHE_STRIPES; i++)
			LWLockInitialize(&cache->stripes[i].lock, tranche_id);
		for (uint32 i = 0; i < max_segments; i++)
			LWLockInitialize(&cache->io_seg_items[i].io_lock, tranche_id);

		polar_local_cache_hash_init(cache, cache_name);
	}
	else
		POLAR_ASSERT_PANIC(found);

	pfree(name);

	return cache;
}

static int
polar_cache_file_open(polar_local_cache cache, polar_cache_file_type file_type, uint64 segno,
					  uint32 offset, int file_flags, polar_cache_io_error * io_error)
{
	char		path[MAXPGPATH];
	int			fd;
	int			event;
	off_t		seek_ret;

	switch (file_type)
	{
		case POLAR_LOCAL_CACHE_FILE:
			INJECTION_POINT("polar-local-cache-before-local-open");
			POLAR_LOCAL_FILE_PATH(path, cache, segno);
			break;

		case POLAR_SHARED_STORAGE_FILE:
			INJECTION_POINT("polar-local-cache-before-shared-open");
			POLAR_SHARED_FILE_PATH(path, cache, segno);
			break;

		default:
			POLAR_LOG_BACKTRACE();
			elog(FATAL, "Incorrect filetype=%d for %s", file_type, __func__);
	}

	event = (file_type == POLAR_LOCAL_CACHE_FILE) ? WAIT_EVENT_CACHE_LOCAL_OPEN : WAIT_EVENT_CACHE_SHARED_OPEN;

	pgstat_report_wait_start(event);
	fd = OpenTransientFile(path, file_flags);
	pgstat_report_wait_end();

	if (fd < 0)
	{
		POLAR_LOG_IO_ERROR(segno, file_type, POLAR_UNKNOWN_CACHE_OFFSET, POLAR_UNKNOWN_CACHE_SIZE,
						   fd, POLAR_CACHE_OPEN_FAILED);

		return -1;
	}

	event = (file_type == POLAR_LOCAL_CACHE_FILE) ? WAIT_EVENT_CACHE_LOCAL_LSEEK : WAIT_EVENT_CACHE_SHARED_LSEEK;
	pgstat_report_wait_start(event);
	seek_ret = polar_lseek(fd, (int) offset, SEEK_SET);
	pgstat_report_wait_end();

	if (seek_ret < 0)
	{
		POLAR_LOG_IO_ERROR(segno, file_type, offset, POLAR_UNKNOWN_CACHE_SIZE,
						   seek_ret, POLAR_CACHE_SEEK_FAILED);
		CloseTransientFile(fd);
		return -1;
	}

	return fd;
}

/*
 * A copy can pass a NULL buffer.  Allocate only after opening the source:
 * the first write to a new segment normally finds no shared file at all.
 * The caller owns the buffer even if a subsequent read or write fails.
 */
static ssize_t
polar_cache_file_read(polar_local_cache cache, polar_cache_file_type file_type, uint64 segno,
					  uint32 offset, char **buf, uint32 size, polar_cache_io_error * io_error)
{
	int			fd;
	ssize_t		read_size;
	int			event;

	MemSet(io_error, 0, sizeof(polar_cache_io_error));
	fd = polar_cache_file_open(cache, file_type, segno, offset, O_RDWR | PG_BINARY, io_error);

	if (fd < 0)
		return -1;
	if (*buf == NULL)
		*buf = polar_palloc_in_crit(cache->segment_size);

	/* clean errno left before */
	errno = 0;
	event = (file_type == POLAR_LOCAL_CACHE_FILE) ? WAIT_EVENT_CACHE_LOCAL_READ : WAIT_EVENT_CACHE_SHARED_READ;
	pgstat_report_wait_start(event);
	read_size = polar_read(fd, *buf, size);
	pgstat_report_wait_end();

	if (read_size != size)
		POLAR_LOG_IO_ERROR(segno, file_type, offset, size, read_size, POLAR_CACHE_READ_FAILED);

	CloseTransientFile(fd);

	return read_size;
}

static ssize_t
polar_cache_file_write(polar_local_cache cache, polar_cache_file_type file_type, uint64 segno,
					   uint32 offset, char *buf, uint32 size, polar_io_segment * dirty,
					   polar_cache_io_error * io_error)
{
	int			fd;
	ssize_t		write_size = 0;
	int			event;

	MemSet(io_error, 0, sizeof(polar_cache_io_error));

	/* Never recreate a missing file containing unflushed data. */
	fd = polar_cache_file_open(cache, file_type, segno, offset,
							   O_RDWR | PG_BINARY | (dirty && !POLAR_CACHE_IS_CLEAN_SEGMENT(dirty) ? 0 : O_CREAT),
							   io_error);

	if (fd < 0)
		return -1;

	/* Record the range before a possibly partial write, but only after open. */
	if (dirty)
	{
		Assert(LWLockHeldByMe(&dirty->io_lock));
		if (POLAR_CACHE_IS_CLEAN_SEGMENT(dirty))
			dirty->min_write_offset = offset;
		else
			dirty->min_write_offset = Min(dirty->min_write_offset, offset);

		dirty->status |= POLAR_CACHE_SEG_DIRTY;
	}

	/* clean errno left before */
	errno = 0;
	event = (file_type == POLAR_LOCAL_CACHE_FILE) ? WAIT_EVENT_CACHE_LOCAL_WRITE : WAIT_EVENT_CACHE_SHARED_WRITE;
	pgstat_report_wait_start(event);
	write_size = polar_write(fd, buf, size);
	pgstat_report_wait_end();

	if (write_size != size)
	{
		/* if write didn't set errno, assume problem is no disk space */
		if (errno == 0)
			errno = ENOSPC;
		POLAR_LOG_IO_ERROR(segno, file_type, offset, size, write_size, POLAR_CACHE_WRITE_FAILED);
	}
	else if (file_type == POLAR_SHARED_STORAGE_FILE)
	{
		int			ret;

		/* sync file data when is shared storage file */
		pgstat_report_wait_start(WAIT_EVENT_CACHE_SHARED_SYNC);
		ret = polar_fsync(fd);
		pgstat_report_wait_end();

		if (ret < 0)
		{
			POLAR_LOG_IO_ERROR(segno, file_type, POLAR_UNKNOWN_CACHE_OFFSET, POLAR_UNKNOWN_CACHE_SIZE,
							   ret, POLAR_CACHE_SYNC_FAILED);

			CloseTransientFile(fd);
			return -1;
		}
	}

	CloseTransientFile(fd);

	return write_size;
}

static ssize_t
polar_cache_copy(polar_local_cache cache, polar_copy_direction direct, uint64 segno,
				 size_t from_offset, char **seg_buf, polar_cache_io_error * io_error)
{
	ssize_t		write_size;
	ssize_t		read_size;
	polar_cache_file_type from,
				to;

	if (direct == LOCAL_TO_SHARED)
	{
		from = POLAR_LOCAL_CACHE_FILE;
		to = POLAR_SHARED_STORAGE_FILE;
	}
	else
	{
		from = POLAR_SHARED_STORAGE_FILE;
		to = POLAR_LOCAL_CACHE_FILE;
	}

	read_size = polar_cache_file_read(cache, from, segno, from_offset, seg_buf, cache->segment_size - from_offset, io_error);

	if (read_size < 0)
		return read_size;

	write_size = polar_cache_file_write(cache, to, segno, from_offset, *seg_buf, read_size, NULL, io_error);

	if (write_size != read_size)
	{
		elog(LOG, "Copy size for local cache %s is mismatch, direct=%d, segno=%ld, offset=%ld, write_size=%ld, read_size=%ld",
			 cache->dir_name, direct, segno, from_offset, write_size, read_size);

		if (direct == SHARED_TO_LOCAL)
		{
			char		path[MAXPGPATH];

			POLAR_LOCAL_FILE_PATH(path, cache, segno);
			polar_unlink(path);
		}
		return -1;
	}

	return read_size;
}

static bool
polar_cache_prepare_write(polar_local_cache cache, polar_io_segment * seg,
						  polar_cache_io_error * io_error)
{
	char		path[MAXPGPATH];
	struct stat st;
	char	   *seg_buf = NULL;
	ssize_t		copy_size;
	uint64		segno = seg->segno;

	POLAR_LOCAL_FILE_PATH(path, cache, segno);

	if (polar_stat(path, &st) == 0)
	{
		if (S_ISREG(st.st_mode))
			return true;
		errno = EIO;
	}
	if (errno != ENOENT || !POLAR_CACHE_IS_CLEAN_SEGMENT(seg))
	{
		POLAR_LOG_IO_ERROR(segno, POLAR_LOCAL_CACHE_FILE, POLAR_UNKNOWN_CACHE_OFFSET,
						   POLAR_UNKNOWN_CACHE_SIZE, -1, POLAR_CACHE_STAT_FAILED);
		return false;
	}

	copy_size = polar_cache_copy(cache, SHARED_TO_LOCAL, segno, 0, &seg_buf, io_error);
	if (seg_buf)
		pfree(seg_buf);

	return (copy_size >= 0 && POLAR_SEGMENT_IO_SUCCESS(io_error)) ||
		(io_error->file_type == POLAR_SHARED_STORAGE_FILE && POLAR_SEGMENT_NOT_EXISTS(io_error));
}

static bool
polar_cache_read(polar_local_cache cache, uint64 segno, polar_io_segment * seg, uint32 offset,
				 char *buf, uint32 size, polar_cache_io_error * io_error)
{
	char	   *seg_buf;
	ssize_t		local_read_size;
	ssize_t		shared_read_size;

	local_read_size = polar_cache_file_read(cache, POLAR_LOCAL_CACHE_FILE, segno, offset, &buf, size, io_error);

	if (local_read_size == size)
		return true;
	if (local_read_size < 0 && !POLAR_SEGMENT_NOT_EXISTS(io_error))
		return false;

	/*
	 * Redo can recreate a short segment and then read past its end.  Let SLRU
	 * handle EOF instead of refilling over unflushed local changes.
	 */
	if ((seg && !POLAR_CACHE_IS_CLEAN_SEGMENT(seg)) ||
		!(cache->io_permission & POLAR_CACHE_SHARED_FILE_READ) ||
		(local_read_size >= 0 && local_read_size + offset == cache->segment_size))
	{
		if (local_read_size >= 0)
		{
			errno = ERANGE;
			POLAR_LOG_IO_ERROR(segno, POLAR_LOCAL_CACHE_FILE, offset, size,
							   local_read_size, POLAR_CACHE_READ_FAILED);
		}
		return false;
	}

	seg_buf = polar_palloc_in_crit(cache->segment_size);
	shared_read_size = polar_cache_copy(cache, SHARED_TO_LOCAL, segno, 0, &seg_buf, io_error);

	if (shared_read_size < 0 || !POLAR_SEGMENT_IO_SUCCESS(io_error))
	{
		pfree(seg_buf);
		return false;
	}

	if (shared_read_size < (uint64) offset + size)
	{
		errno = ERANGE;
		POLAR_LOG_IO_ERROR(segno, POLAR_SHARED_STORAGE_FILE, offset, size,
						   shared_read_size, POLAR_CACHE_READ_FAILED);
		pfree(seg_buf);
		return false;
	}

	memcpy(buf, seg_buf + offset, size);
	pfree(seg_buf);
	return true;
}

static bool
polar_shared_file_flush(polar_local_cache cache, polar_io_segment * seg, polar_cache_io_error * io_error)
{
	ssize_t		copy_size;
	char	   *buf;

	buf = polar_palloc_in_crit(cache->segment_size);

	copy_size = polar_cache_copy(cache, LOCAL_TO_SHARED, seg->segno, seg->min_write_offset,
								 &buf, io_error);

	pfree(buf);

	return copy_size >= 0 && POLAR_SEGMENT_IO_SUCCESS(io_error);
}

static void
polar_wait_for_slot(polar_local_cache cache, polar_io_segment * seg, LWLock *stripe)
{
	LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
	if (stripe)
	{
		LWLockRelease(stripe);
		INJECTION_POINT("polar-local-cache-before-slot-wait");
	}
	LWLockAcquire(&seg->io_lock, LW_SHARED);
	LWLockRelease(&seg->io_lock);
	if (stripe)
		LWLockAcquire(stripe, LW_EXCLUSIVE);
	LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
}

static void
polar_free_segment(polar_local_cache cache, polar_io_segment * seg)
{
	Assert(LWLockHeldByMe(POLAR_LOCAL_CACHE_LOCK(cache)));
	Assert(LWLockHeldByMe(&seg->io_lock));

	if (hash_search(cache->hash_io_seg, &seg->segno, HASH_REMOVE, NULL) == NULL)
		elog(FATAL, "local cache hash table for %s is corrupted", cache->dir_name);
	seg->status = 0;
	polar_successor_list_push(cache->free_items_list, seg - cache->io_seg_items);
}

/*
 * A failed write can leave a newly allocated slot clean. A failed unlink
 * can also leave a clean slot after flushing the file. Recycle either one
 * so the next writer need not evict a dirty segment to make room.
 */
static void
polar_release_segment(polar_local_cache cache, polar_io_segment * seg, bool removed)
{
	if (removed || POLAR_CACHE_IS_CLEAN_SEGMENT(seg))
	{
		LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
		polar_free_segment(cache, seg);
		LWLockRelease(&seg->io_lock);
		LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
	}
	else
		LWLockRelease(&seg->io_lock);
}

/* Rotate past each candidate to avoid repeatedly flushing the newest slot. */
static bool
polar_evict_io_segment(polar_local_cache cache, polar_cache_io_error * io_error)
{
	while (POLAR_SUCCESSOR_LIST_EMPTY(cache->free_items_list))
	{
		for (uint32 i = 0; i < cache->max_segments; i++)
		{
			polar_io_segment *seg = &cache->io_seg_items[cache->next_victim];
			bool		flushed;

			if (++cache->next_victim == cache->max_segments)
				cache->next_victim = 0;
			if (!LWLockConditionalAcquire(&seg->io_lock, LW_EXCLUSIVE))
				continue;

			Assert(POLAR_CACHE_IS_OCCUPIED_SEGMENT(seg));
			flushed = POLAR_CACHE_IS_CLEAN_SEGMENT(seg) ||
				polar_local_cache_flush(cache, seg, io_error);
			if (flushed)
				polar_free_segment(cache, seg);
			LWLockRelease(&seg->io_lock);
			return flushed;
		}

		/* All slots are busy. The free list can change while we sleep. */
		polar_wait_for_slot(cache, &cache->io_seg_items[cache->next_victim], NULL);
	}
	return true;
}

static polar_io_seg_entry *
polar_create_new_seg_entry(polar_local_cache cache, uint64 segno)
{
	int			index;
	polar_io_seg_entry *entry;
	bool		found;

	if (POLAR_SUCCESSOR_LIST_EMPTY(cache->free_items_list))
		return NULL;

	entry = hash_search(cache->hash_io_seg, (void *) &segno, HASH_ENTER, &found);

	if (!found)
	{
		index = polar_successor_list_pop(cache->free_items_list);

		if (index == POLAR_SUCCESSOR_LIST_NIL || cache->io_seg_items[index].status != 0)
			elog(FATAL, "%s local cache free list is corrupted", cache->dir_name);

		entry->index = index;
		cache->io_seg_items[index].segno = segno;
		cache->io_seg_items[index].status = POLAR_CACHE_SEG_OCCUPIED;
		cache->io_seg_items[index].min_write_offset = 0;
	}

	return entry;
}

/*
 * Called with the file stripe held exclusively. Drop it while waiting for
 * writeback so readers of this stripe can still make progress. Repeat the
 * lookup after sleeping, since the slot may have been recycled. Check write
 * permission before insertion. Other callers check on return.
 */
static polar_io_segment *
polar_lock_segment(polar_local_cache cache, uint64 segno, bool create)
{
	polar_io_segment *seg = NULL;
	LWLock	   *stripe = &cache->stripes[POLAR_CACHE_STRIPE(segno)].lock;

	Assert(LWLockHeldByMeInMode(stripe, LW_EXCLUSIVE));
	LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
	for (;;)
	{
		polar_io_seg_entry *entry;

		if (create && !(cache->io_permission & POLAR_CACHE_LOCAL_FILE_WRITE))
			elog(FATAL, "Write is not allowed for local cache %s, permission=%x",
				 cache->dir_name, cache->io_permission);
		entry = hash_search(cache->hash_io_seg, &segno, HASH_FIND, NULL);
		if (!entry && create)
			entry = polar_create_new_seg_entry(cache, segno);
		if (!entry)
		{
			seg = NULL;
			break;
		}

		seg = &cache->io_seg_items[entry->index];
		Assert(seg->segno == segno);
		if (LWLockConditionalAcquire(&seg->io_lock, LW_EXCLUSIVE))
			break;
		polar_wait_for_slot(cache, seg, stripe);
	}
	LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
	return seg;
}

/*
 * A full local read needs no tracking entry. The stripe protects the local
 * file against concurrent changes, including refills and removal.
 */
bool
polar_local_cache_read(polar_local_cache cache, uint64 segno,
					   uint32 offset, char *buf, uint32 size, polar_cache_io_error * io_error)
{
	LWLock	   *lock = &cache->stripes[POLAR_CACHE_STRIPE(segno)].lock;
	ssize_t		nread;
	polar_io_segment *seg;
	bool		ret;

	LWLockAcquire(lock, LW_SHARED);
	POLAR_ASSERT_PANIC(cache->io_permission & POLAR_CACHE_LOCAL_FILE_READ);
	nread = polar_cache_file_read(cache, POLAR_LOCAL_CACHE_FILE, segno, offset, &buf, size, io_error);
	LWLockRelease(lock);

	if (nread == size)
		return true;
	if (nread < 0 && !POLAR_SEGMENT_NOT_EXISTS(io_error))
		return false;

	/* Recheck after switching lock modes. Only a refill may change the file. */
	LWLockAcquire(lock, LW_EXCLUSIVE);
	seg = polar_lock_segment(cache, segno, false);
	POLAR_ASSERT_PANIC(cache->io_permission & POLAR_CACHE_LOCAL_FILE_READ);
	ret = polar_cache_read(cache, segno, seg, offset, buf, size, io_error);
	if (seg)
		LWLockRelease(&seg->io_lock);
	LWLockRelease(lock);
	return ret;
}

bool
polar_local_cache_write(polar_local_cache cache, uint64 segno,
						uint32 offset, char *buf, uint32 size, polar_cache_io_error * io_error)
{
	LWLock	   *lock = &cache->stripes[POLAR_CACHE_STRIPE(segno)].lock;
	polar_io_segment *seg;
	bool		ret;

	memset(io_error, 0, sizeof(*io_error));
	for (;;)
	{
		LWLockAcquire(lock, LW_EXCLUSIVE);
		seg = polar_lock_segment(cache, segno, true);
		if (seg)
			break;
		LWLockRelease(lock);

		/*
		 * A victim flush can include a remote fsync. Keep the target stripe
		 * open during that wait. Maintenance protects permissions while no
		 * stripe is held. A peer may have inserted our segment or taken the
		 * free slot by the time we reacquire the stripe.
		 */
		LWLockAcquire(&cache->maintenance_lock, LW_SHARED);
		LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
		ret = hash_search(cache->hash_io_seg, &segno, HASH_FIND, NULL) != NULL ||
			polar_evict_io_segment(cache, io_error);
		LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
		LWLockRelease(&cache->maintenance_lock);
		if (!ret)
			return false;
	}

	ret = polar_cache_prepare_write(cache, seg, io_error) &&
		polar_cache_file_write(cache, POLAR_LOCAL_CACHE_FILE, segno,
							   offset, buf, size, seg, io_error) == size;
	polar_release_segment(cache, seg, false);
	LWLockRelease(lock);
	return ret;
}

/* Caller holds tracker and slot. Flush only reads the local file. */
static bool
polar_local_cache_flush(polar_local_cache cache, polar_io_segment * seg, polar_cache_io_error * io_error)
{
	bool		flushed;

	Assert(LWLockHeldByMe(&seg->io_lock));
	Assert(!POLAR_CACHE_IS_CLEAN_SEGMENT(seg));
	if (!(cache->io_permission & POLAR_CACHE_SHARED_FILE_WRITE))
		flushed = polar_record_local_flushed_seg(cache, seg, io_error);
	else
	{
		LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
		INJECTION_POINT("polar-local-cache-before-shared-flush");
		flushed = polar_shared_file_flush(cache, seg, io_error);
		LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
	}
	if (flushed)
		seg->status &= ~POLAR_CACHE_SEG_DIRTY;
	return flushed;
}

static uint64
polar_local_cache_update_flushed_times(polar_local_cache cache)
{
	uint64		dst_remove_flushed_times = 0;

	if (cache->io_permission & POLAR_CACHE_SHARED_FILE_WRITE)
		return 0;

	/*
	 * We update local_flushed_times when do checkpoint, and we keep last 3
	 * times flushed  lists. These flushed lists are used when do online
	 * promote. We copy files from local cache to shared storage base on these
	 * flush lists. See https://work.aone.alibaba-inc.com/issue/32297569 for
	 * more information.
	 */
	if (cache->local_flushed_times > 2)
		dst_remove_flushed_times = cache->local_flushed_times - 2;

	cache->local_flushed_times++;

	return dst_remove_flushed_times;
}

bool
polar_local_cache_flush_all(polar_local_cache cache, polar_cache_io_error * io_error)
{
	uint64		expired = 0;
	bool		flushed = false;

	memset(io_error, 0, sizeof(*io_error));

	/*
	 * Serialize full scans, but let eviction make progress during shared I/O.
	 * Maintenance keeps permissions stable. Flush-list appends and rotation
	 * both take the tracker lock.
	 *
	 * Visit every slot, waiting for busy ones.  An evictor cannot recycle a
	 * dirty slot until its flush succeeds, so each pre-scan dirty range is
	 * either flushed here or already covered by the evictor.  A failed
	 * eviction leaves the range dirty for us to retry.  Writes to a slot
	 * already visited may remain dirty for the next checkpoint.
	 */
	LWLockAcquire(&cache->flush_lock, LW_EXCLUSIVE);
	LWLockAcquire(&cache->maintenance_lock, LW_SHARED);
	LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
	for (uint32 i = 0; i < cache->max_segments; i++)
	{
		polar_io_segment *seg = &cache->io_seg_items[i];

		while (!LWLockConditionalAcquire(&seg->io_lock, LW_EXCLUSIVE))
			polar_wait_for_slot(cache, seg, NULL);
		if (!POLAR_CACHE_IS_CLEAN_SEGMENT(seg))
		{
			if (!polar_local_cache_flush(cache, seg, io_error))
				polar_local_cache_report_error(cache, io_error, ERROR);
			flushed = true;
		}
		if (POLAR_CACHE_IS_OCCUPIED_SEGMENT(seg))
			polar_free_segment(cache, seg);
		LWLockRelease(&seg->io_lock);
	}

	if (flushed)
		expired = polar_local_cache_update_flushed_times(cache);
	LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));

	if (expired)
	{
		char		path[MAXPGPATH];

		POLAR_LOCAL_CACHE_META_PATH(path, cache, expired);
		polar_unlink(path);
	}
	LWLockRelease(&cache->maintenance_lock);
	LWLockRelease(&cache->flush_lock);
	return true;
}

static bool
polar_cache_file_unlink(polar_local_cache cache, polar_cache_file_type file_type, uint64 segno, polar_cache_io_error * io_error)
{
	char		path[MAXPGPATH];

	switch (file_type)
	{
		case POLAR_LOCAL_CACHE_FILE:
			POLAR_LOCAL_FILE_PATH(path, cache, segno);
			break;

		case POLAR_SHARED_STORAGE_FILE:
			POLAR_SHARED_FILE_PATH(path, cache, segno);
			break;

		default:
			POLAR_LOG_BACKTRACE();
			elog(FATAL, "Incorrect filetype=%d for %s", file_type, __func__);

	}

	INJECTION_POINT("polar-local-cache-before-unlink");
	if (polar_unlink(path) < 0 && errno != ENOENT)
	{
		POLAR_LOG_IO_ERROR(segno, file_type, POLAR_UNKNOWN_CACHE_OFFSET, POLAR_UNKNOWN_CACHE_SIZE,
						   -1, POLAR_CACHE_UNLINK_FAILED);

		return false;
	}

	return true;
}

bool
polar_local_cache_remove(polar_local_cache cache, uint64 segno, polar_cache_io_error * io_error)
{
	LWLock	   *lock = &cache->stripes[POLAR_CACHE_STRIPE(segno)].lock;
	polar_io_segment *seg;
	bool		success = true;

	memset(io_error, 0, sizeof(*io_error));
	LWLockAcquire(lock, LW_EXCLUSIVE);
	seg = polar_lock_segment(cache, segno, false);
	POLAR_ASSERT_PANIC(cache->io_permission & POLAR_CACHE_LOCAL_FILE_WRITE);

	if (cache->io_permission & POLAR_CACHE_SHARED_FILE_WRITE)
	{
		if (seg && !POLAR_CACHE_IS_CLEAN_SEGMENT(seg))
		{
			success = polar_shared_file_flush(cache, seg, io_error);
			if (success)
				seg->status &= ~POLAR_CACHE_SEG_DIRTY;
		}
		if (success)
			success = polar_cache_file_unlink(cache, POLAR_SHARED_STORAGE_FILE, segno, io_error);
	}
	if (success)
		success = polar_cache_file_unlink(cache, POLAR_LOCAL_CACHE_FILE, segno, io_error);

	if (seg)
		polar_release_segment(cache, seg, success);
	LWLockRelease(lock);
	return success;
}

void
polar_local_cache_report_error(polar_local_cache cache, polar_cache_io_error * io_error, int log_level)
{
	char		file_path[MAXPGPATH];

	POLAR_LOG_BACKTRACE();

	switch (io_error->file_type)
	{
		case POLAR_LOCAL_CACHE_FILE:
			POLAR_LOCAL_FILE_PATH(file_path, cache, io_error->segno);
			break;

		case POLAR_LOCAL_CACHE_META:
			POLAR_LOCAL_CACHE_META_PATH(file_path, cache, io_error->segno);
			break;

		case POLAR_SHARED_STORAGE_FILE:
			POLAR_SHARED_FILE_PATH(file_path, cache, io_error->segno);
			break;

		default:
			POLAR_LOG_BACKTRACE();
			elog(log_level < FATAL ? FATAL : log_level, "Incorret local cache filetype=%d", io_error->file_type);
	}

	elog(WARNING, "Failed to do io for local cache, file_type=%d, io_permission=%X",
		 io_error->file_type, cache->io_permission);

	switch (io_error->errcause)
	{
		case POLAR_CACHE_OPEN_FAILED:
			elog(log_level, "Failed to open file %s, errno=%d", file_path, io_error->save_errno);
			break;

		case POLAR_CACHE_SEEK_FAILED:
			elog(log_level, "Failed to seek file %s from offset=%ld and size=%ld, errno=%d, io_return=%ld",
				 file_path, io_error->offset, io_error->size, io_error->save_errno, io_error->io_return);
			break;

		case POLAR_CACHE_READ_FAILED:
			elog(log_level, "Failed to read file %s from offset=%ld and size=%ld, errno=%d, io_return=%ld",
				 file_path, io_error->offset, io_error->size, io_error->save_errno, io_error->io_return);
			break;

		case POLAR_CACHE_WRITE_FAILED:
			elog(log_level, "Failed to write file %s from offset=%ld and size=%ld, errno=%d, io_return=%ld",
				 file_path, io_error->offset, io_error->size, io_error->save_errno, io_error->io_return);
			break;

		case POLAR_CACHE_SYNC_FAILED:
			elog(log_level, "Failed to sync file %s, errno=%d", file_path, io_error->save_errno);
			break;

		case POLAR_CACHE_STAT_FAILED:
			elog(log_level, "Failed to stat file %s, errno=%d", file_path, io_error->save_errno);
			break;

		case POLAR_CACHE_UNLINK_FAILED:
			elog(log_level, "Failed to unlink file %s, errno=%d", file_path, io_error->save_errno);
			break;

		default:
			elog(PANIC, "Unknown local cache error cause %d", io_error->errcause);
			break;
	}
}

/*
 * Copy local flushed files to shared storage
 */
static bool
polar_copy_local_flushed(polar_local_cache cache, uint64 flushed_times, polar_cache_io_error * io_error)
{
	char		path[MAXPGPATH];
	int			fd;
	uint64		segno;
	char	   *seg_buf;
	bool		succeed = true;

	POLAR_LOCAL_CACHE_META_PATH(path, cache, flushed_times);

	fd = OpenTransientFile(path, O_RDONLY | PG_BINARY);

	if (fd < 0)
	{
		POLAR_LOG_IO_ERROR(flushed_times, POLAR_LOCAL_CACHE_META, POLAR_UNKNOWN_CACHE_OFFSET,
						   POLAR_UNKNOWN_CACHE_SIZE, fd, POLAR_CACHE_OPEN_FAILED);

		return POLAR_SEGMENT_NOT_EXISTS(io_error);
	}

	seg_buf = polar_palloc_in_crit(cache->segment_size);

	for (;;)
	{
		ssize_t		nread;

		nread = polar_read(fd, &segno, sizeof(segno));
		if (nread == 0)
			break;
		if (nread != sizeof(segno))
		{
			if (nread > 0)
				errno = EIO;
			POLAR_LOG_IO_ERROR(flushed_times, POLAR_LOCAL_CACHE_META, POLAR_UNKNOWN_CACHE_OFFSET,
							   sizeof(segno), nread, POLAR_CACHE_READ_FAILED);
			succeed = false;
			break;
		}

		INJECTION_POINT("polar-local-cache-before-replay");

		if (polar_cache_copy(cache, LOCAL_TO_SHARED, segno, 0, &seg_buf, io_error) < 0
			|| !POLAR_SEGMENT_IO_SUCCESS(io_error))
		{
			/* Truncation may have removed a previously listed segment. */
			if (io_error->file_type == POLAR_LOCAL_CACHE_FILE &&
				POLAR_SEGMENT_NOT_EXISTS(io_error))
			{
				char		file_path[MAXPGPATH];

#ifdef USE_ASSERT_CHECKING
				polar_io_seg_entry *entry;

				/* Truncation also removes the segment from the tracker. */
				entry = hash_search(cache->hash_io_seg, &segno, HASH_FIND, NULL);
				Assert(entry == NULL ||
					   POLAR_CACHE_IS_CLEAN_SEGMENT(&cache->io_seg_items[entry->index]));
#endif

				POLAR_LOCAL_FILE_PATH(file_path, cache, segno);

				elog(LOG, "skipping missing local cache file \"%s\" during promotion", file_path);
				continue;
			}
			succeed = false;
			break;
		}

		if (unlikely(polar_enable_debug))
			elog(LOG, "copy %s %ld from local to shared", cache->dir_name, segno);
	}

	pfree(seg_buf);
	CloseTransientFile(fd);

	return succeed;
}

bool
polar_local_cache_set_io_permission(polar_local_cache cache, uint32 io_permission, polar_cache_io_error * io_error)
{
	bool		succeed = true;

	MemSet(io_error, 0, sizeof(polar_cache_io_error));
	io_permission &= POLAR_CACHE_IO_PERMISSION_MASK;

	/* Drain mutators in a fixed order. */
	LWLockAcquire(&cache->maintenance_lock, LW_EXCLUSIVE);
	for (int i = 0; i < POLAR_LOCAL_CACHE_STRIPES; i++)
		LWLockAcquire(&cache->stripes[i].lock, LW_EXCLUSIVE);

	if (!(cache->io_permission & POLAR_CACHE_SHARED_FILE_WRITE) &&
		(io_permission & POLAR_CACHE_SHARED_FILE_WRITE))
	{
		/*
		 * Copy flushed segments by the last 2 checkpoint See
		 * https://work.aone.alibaba-inc.com/issue/32297569 for more
		 * information
		 */
		if (cache->local_flushed_times > 2)
			succeed = polar_copy_local_flushed(cache, cache->local_flushed_times - 2, io_error);

		if (succeed && cache->local_flushed_times > 1)
			succeed = polar_copy_local_flushed(cache, cache->local_flushed_times - 1, io_error);

		/* Copy flushed segments which have been evicted recently */
		if (succeed)
			succeed = polar_copy_local_flushed(cache, cache->local_flushed_times, io_error);
	}

	if (succeed)
	{
		cache->io_permission = io_permission;
		MemSet(io_error, 0, sizeof(*io_error));
	}
	for (int i = POLAR_LOCAL_CACHE_STRIPES - 1; i >= 0; i--)
		LWLockRelease(&cache->stripes[i].lock);
	LWLockRelease(&cache->maintenance_lock);

	return succeed;
}

bool
polar_local_cache_move_trash(const char *dir_name)
{
	uint32		i;
	bool		moved = false;
	char		new_dirname[MAXPGPATH];

	polar_validate_data_dir(POLAR_CACHE_TRASH_DIR);

	for (i = 0; (i < MAXPGPATH - 1) && (dir_name[i] != '\0'); i++)
		new_dirname[i] = dir_name[i] == '/' ? '_' : dir_name[i];
	new_dirname[i] = '\0';

	/*
	 * Move dir with number as suffix to the trash dir. Update the suffix
	 * number if previous moved dir was not deleted. We only try 5 times,
	 * otherwise it means the instance is crashed during the restarting. If we
	 * move the same dir to the trash dir more than 3 times, we will force to
	 * empty the tash
	 */
	for (i = 0; i < 5; i++)
	{
		char		new_path[MAXPGPATH];
		int			errnum = 0;
		int			ret = 0;

		snprintf(new_path, MAXPGPATH, "%s/%s_%04X", POLAR_CACHE_TRASH_DIR, new_dirname, i);

		ret = rename(dir_name, new_path);
		errnum = ret ? errno : 0;

		if (ret == 0 || errnum == ENOENT)
		{
			elog(LOG, "rename %s to local cache trash %s, errno=%d", dir_name, new_path, errnum);
			moved = true;
			break;
		}

		if (errnum != ENOTEMPTY && errnum != EEXIST)
			elog(WARNING, "Failed to move %s to local trash dir %s, errno=%d",
				 dir_name, POLAR_CACHE_TRASH_DIR, errnum);

		/*
		 * Force to clean trash dir if move same dir to the trash dir too much
		 * times
		 */
		if (i == 3)
		{
			elog(LOG, "Force to clean trash dir because move the same dir %s to the trash dir too much times", dir_name);
			rmtree(POLAR_CACHE_TRASH_DIR, false);
		}
	}

	/* Create new dir after move it to trash */
	if (moved)
		polar_validate_data_dir(dir_name);

	return moved;
}

bool
polar_local_cache_empty_trash(void)
{
	DIR		   *dir = polar_opendir(POLAR_CACHE_TRASH_DIR);

	if (dir == NULL)
	{
		if (errno == ENOENT)
			return true;
	}
	else
	{
		polar_closedir(dir);
	}

	return rmtree(POLAR_CACHE_TRASH_DIR, false);
}

void
polar_local_cache_scan(polar_local_cache cache, polar_local_cache_scan_callback callback, uint64 segno)
{
	DIR		   *cldir;
	struct dirent *clde;

	cldir = AllocateDir(cache->dir_name);

	while ((clde = ReadDir(cldir, cache->dir_name)) != NULL)
	{
		if (!callback(cache, clde->d_name, segno))
			break;
	}

	FreeDir(cldir);
}
