/*-------------------------------------------------------------------------
 *
 * test_local_cache.c
 *
 * Copyright (c) 2024, Alibaba Group Holding Limited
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
 *	  src/test/modules/test_local_cache/test_local_cache.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <stdlib.h>
#include <unistd.h>

#include "fmgr.h"
#include "miscadmin.h"
#include "pgstat.h"
#include "postmaster/bgworker.h"
#include "postmaster/postmaster.h"
#include "storage/fd.h"
#include "storage/ipc.h"
#include "storage/polar_fd.h"
#include "storage/proc.h"
#include "storage/spin.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/injection_point.h"
#include "utils/polar_local_cache.h"

#ifdef Assert
#undef Assert
#endif
#define Assert(condition) POLAR_ASSERT_PANIC(condition)

#define LOCAL_TEST_DIR "local_cache_local_dir"

#define BLOCK_SIZE BLCKSZ
#define BLOCK_PER_SEGMENT (32)
#define LOOP_MAX_SEGMENT  (3)
#define MAX_SEGMENTS (5)
#define NUM_READ_WORKERS (2)
#define NUM_WRITE_WORKERS (2)

#define LOCAL_CACHE_STAT_INIT (0)
#define LOCAL_CACHE_STAT_START (1)
#define LOCAL_CACHE_STAT_STOP (2)

extern PGDLLEXPORT void _PG_init(void);
extern PGDLLEXPORT void test_local_cache_write_worker(Datum main_arg);
extern PGDLLEXPORT void test_local_cache_read_worker(Datum main_arg);
extern PGDLLEXPORT void test_local_cache_flush_worker(Datum main_arg);
extern PGDLLEXPORT void test_local_cache_remove_worker(Datum main_arg);

#ifdef USE_INJECTION_POINTS
extern PGDLLEXPORT void test_local_cache_io_error_worker(Datum main_arg);
extern PGDLLEXPORT void test_local_cache_raise_io_error(const char *name, const void *private_data);
extern PGDLLEXPORT void test_before_slot_wait(const char *name, const void *private_data);
extern PGDLLEXPORT void test_before_shared_flush(const char *name, const void *private_data);
#endif

typedef struct test_local_cache_meta
{
	slock_t		lock;
	uint64		curr_page;
	uint64		min_page;
	uint64		max_page;
	uint64		read_min_page;
	int			status;
	uint64		del_seg;
	polar_local_cache cache;
#ifdef USE_INJECTION_POINTS
	pg_atomic_uint32 io_error_caught;
#endif
	uint64		reader_active_page[NUM_READ_WORKERS];
	uint64		writer_active_page[NUM_WRITE_WORKERS];
}			test_local_cache_meta;


PG_MODULE_MAGIC;

static shmem_request_hook_type prev_shmem_request_hook = NULL;
static shmem_startup_hook_type prev_shmem_startup_hook = NULL;

static void
test_prepare_dir(void)
{
	char		path[MAXPGPATH];

	Assert(polar_datadir && polar_enable_shared_storage_mode);

	Assert(MakePGDirectory(LOCAL_TEST_DIR) == 0);

	snprintf(path, MAXPGPATH, "%s/%s", polar_datadir, LOCAL_TEST_DIR);
	Assert(MakePGDirectory(path) == 0);
}

static void
test_set_block_data(uint64 block, uint64 *data)
{
	uint64		range = BLOCK_SIZE / sizeof(uint64);
	uint64		start = block * range;
	uint64		i;

	for (i = 0; i < range; i++)
		data[i] = start + i;
}

static void
test_verify_block_data(uint64 block, uint64 *data)
{
	uint64		range = BLOCK_SIZE / sizeof(uint64);
	uint64		start = block * range;
	uint64		i;

	for (i = 0; i < range; i++)
		Assert(data[i] == start + i);
}

static void
test_verify_block_zero(uint64 *data)
{
	uint64		range = BLOCK_SIZE / sizeof(uint64);
	int			i;

	for (i = 0; i < range; i++)
		Assert(data[i] == 0);
}

static void
test_verify_block_cleard(uint64 *data)
{
	uint64		range = BLOCK_SIZE / sizeof(uint64);
	uint64		i;

	for (i = 0; i < range; i++)
		Assert(data[i] == 0);
}

static void
test_local_cache_write(polar_local_cache cache, int max_segment)
{
	char		buf[BLOCK_SIZE];
	int			i,
				segno;
	int			test_blocks;
	uint32		offset;
	polar_cache_io_error io_error;
	bool		result;

	test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;

	for (i = 0; i < test_blocks; i++)
	{
		test_set_block_data(i, (uint64 *) buf);
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_write(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result == true);
	}
}

static void
test_local_cache_clear_segments(polar_local_cache cache, int max_segment)
{
	char		buf[BLOCK_SIZE] = {0};
	int			i,
				segno;
	int			test_blocks;
	uint32		offset;
	polar_cache_io_error io_error;
	bool		result;

	test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;

	for (i = 0; i < test_blocks; i++)
	{
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_write(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result == true);
	}
}

static void
test_local_cache_check_segments_cleard(polar_local_cache cache, int max_segment)
{
	char		buf[BLOCK_SIZE];
	int			i,
				segno;
	int			test_blocks;
	uint32		offset;
	polar_cache_io_error io_error;
	bool		result;

	test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;

	for (i = 0; i < test_blocks; i++)
	{
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_read(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result == true);
		test_verify_block_cleard((uint64 *) buf);
	}
}

static void
test_local_cache_read_asc(polar_local_cache cache, int max_segment)
{
	char		buf[BLOCK_SIZE];
	int			i,
				segno;
	int			test_blocks;
	uint32		offset;
	polar_cache_io_error io_error;
	bool		result;

	test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;

	for (i = 0; i < test_blocks; i++)
	{
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_read(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result == true);
		test_verify_block_data(i, (uint64 *) buf);
	}

	/* read one page from the end offset of segment with errno 11 left before */
	errno = 11;
	segno = (test_blocks - 1) / BLOCK_PER_SEGMENT;
	offset = BLOCK_PER_SEGMENT * BLOCK_SIZE;
	result = polar_local_cache_read(cache, segno, offset, buf, BLOCK_SIZE, &io_error);
	polar_local_cache_report_error(cache, &io_error, WARNING);
	Assert(result == false);
	Assert(io_error.io_return == 0);
	Assert(io_error.file_type == POLAR_LOCAL_CACHE_FILE);
	Assert(io_error.errcause == POLAR_CACHE_READ_FAILED);
	Assert(io_error.save_errno == ERANGE);
}

static void
test_local_cache_read_desc(polar_local_cache cache, int max_segment)
{
	char		buf[BLOCK_SIZE];
	int			i,
				segno;
	int			test_blocks;
	uint32		offset;
	polar_cache_io_error io_error;
	bool		result;

	test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;

	for (i = test_blocks - 1; i >= 0; i--)
	{
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_read(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result == true);
		test_verify_block_data(i, (uint64 *) buf);
	}
}

static void
test_local_cache_not_exists(polar_local_cache cache, int max_segment)
{
	uint64		i,
				segno;
	polar_cache_io_error io_error;
	uint64		test_blocks = max_segment * BLOCK_PER_SEGMENT * LOOP_MAX_SEGMENT;
	uint32		offset;
	char		buf[BLOCK_SIZE];
	bool		result;

	for (i = 0; i < test_blocks; i++)
	{
		segno = i / BLOCK_PER_SEGMENT;
		offset = (i % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

		result = polar_local_cache_read(cache, segno, offset, buf, BLOCK_SIZE, &io_error);

		Assert(result == false);
		Assert(POLAR_SEGMENT_NOT_EXISTS(&io_error));
	}
}

static void
test_local_cache_remove(polar_local_cache cache, int max_segment)
{
	uint64		i;
	polar_cache_io_error io_error;

	for (i = 0; i < max_segment * LOOP_MAX_SEGMENT; i++)
	{
		bool		ret = polar_local_cache_remove(cache, i, &io_error);

		if (!ret)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(ret == true);
	}
}

static void
test_local_cache_shared_exists(polar_local_cache cache, uint32 max_segment)
{
	int			i;
	char		path[MAXPGPATH];
	char	   *local_buf,
			   *shared_buf;
	size_t		seg_size = BLOCK_SIZE * BLOCK_PER_SEGMENT;

	local_buf = malloc(seg_size);
	shared_buf = malloc(seg_size);

	for (i = 0; i < max_segment * LOOP_MAX_SEGMENT; i++)
	{
		int			fd;

		POLAR_LOCAL_FILE_PATH(path, cache, i);
		fd = polar_open(path, PG_BINARY | O_RDONLY, 0);
		Assert(fd >= 0);
		Assert(polar_read(fd, local_buf, seg_size) == seg_size);
		polar_close(fd);

		POLAR_SHARED_FILE_PATH(path, cache, i);

		fd = polar_open(path, PG_BINARY | O_RDONLY, 0);
		Assert(fd >= 0);
		Assert(polar_read(fd, shared_buf, seg_size) == seg_size);
		polar_close(fd);

		Assert(memcmp(local_buf, shared_buf, seg_size) == 0);
	}

	free(local_buf);
	free(shared_buf);
}

static void
test_local_cache_shared_not_exists(polar_local_cache cache, uint32 max_segment)
{
	struct stat st;
	int			i;
	char		path[MAXPGPATH];
	size_t		seg_size = BLOCK_SIZE * BLOCK_PER_SEGMENT;

	for (i = 0; i < max_segment * LOOP_MAX_SEGMENT; i++)
	{
		POLAR_LOCAL_FILE_PATH(path, cache, i);
		Assert(stat(path, &st) == 0);
		Assert(st.st_size == seg_size);

		POLAR_SHARED_FILE_PATH(path, cache, i);
		Assert(stat(path, &st) < 0);
		Assert(errno == ENOENT);
	}
}

static void
test_local_cache_check_consistent(polar_local_cache cache, uint32 max_segment, uint32 io_permission)
{
	if (io_permission & POLAR_CACHE_SHARED_FILE_WRITE)
		test_local_cache_shared_exists(cache, max_segment);
	else
		test_local_cache_shared_not_exists(cache, max_segment);
}

static void
test_local_cache_flushlist_exists(polar_local_cache cache)
{
	char		path[MAXPGPATH];
	struct stat st;

	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times - 1);
	Assert(stat(path, &st) == 0);

	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times - 2);
	Assert(stat(path, &st) == 0);

	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times - 3);
	Assert(stat(path, &st) < 0 && errno == ENOENT);

}

/* Test shared storage with rw permission */
static void
test_local_cache_io(polar_local_cache cache, int max_segment, uint32 io_permission)
{
	polar_cache_io_error io_error;
	bool		ret;
	uint64		prev_flushed_times = cache->local_flushed_times;

	polar_local_cache_set_io_permission(cache, io_permission, &io_error);

	test_local_cache_write(cache, max_segment);
	test_local_cache_read_asc(cache, max_segment);
	test_local_cache_read_desc(cache, max_segment);

	test_local_cache_remove(cache, max_segment);
	test_local_cache_not_exists(cache, max_segment);

	test_local_cache_write(cache, max_segment);
	test_local_cache_read_desc(cache, max_segment);
	test_local_cache_read_asc(cache, max_segment);

	test_local_cache_remove(cache, max_segment);
	test_local_cache_not_exists(cache, max_segment);

	test_local_cache_write(cache, max_segment);

	ret = polar_local_cache_flush_all(cache, &io_error);

	if (!ret)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(ret == true);

	/* A checkpoint makes all slots available for the next set of writes. */
	Assert(hash_get_num_entries(cache->hash_io_seg) == 0);

	if (!(io_permission & POLAR_CACHE_SHARED_FILE_WRITE))
		Assert(prev_flushed_times == cache->local_flushed_times - 1);

	test_local_cache_read_asc(cache, max_segment);
	test_local_cache_read_desc(cache, max_segment);

	test_local_cache_check_consistent(cache, max_segment, io_permission);

	/* Test rewrite segments */
	test_local_cache_clear_segments(cache, max_segment);
	test_local_cache_check_segments_cleard(cache, max_segment);

	ret = polar_local_cache_flush_all(cache, &io_error);

	if (!ret)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(ret == true);

	if (!(io_permission & POLAR_CACHE_SHARED_FILE_WRITE))
		Assert(prev_flushed_times == cache->local_flushed_times - 2);

	test_local_cache_write(cache, max_segment);

	ret = polar_local_cache_flush_all(cache, &io_error);

	if (!ret)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(ret == true);

	if (!(io_permission & POLAR_CACHE_SHARED_FILE_WRITE))
	{
		Assert(prev_flushed_times == cache->local_flushed_times - 3);
		test_local_cache_flushlist_exists(cache);
	}

	test_local_cache_read_asc(cache, max_segment);
	test_local_cache_read_desc(cache, max_segment);

	test_local_cache_check_consistent(cache, max_segment, io_permission);

	test_local_cache_remove(cache, max_segment);
}

/*
 * Without shared write permission a flush only appends the segment number to
 * the flush list.  Make that append fail while eviction has to flush a dirty
 * segment: the failed write must return false with the cache lock released
 * exactly once, and the cache must work again once the flush list can be
 * opened.
 */
static void
test_flushlist_open_failed(polar_local_cache cache)
{
#define FLUSHLIST_TEST_FIRST_SEGNO (100)
	char		path[MAXPGPATH];
	char		buf[BLOCK_SIZE];
	polar_cache_io_error io_error;
	uint64		segno;
	bool		result;
	int			i;

	polar_local_cache_set_io_permission(cache,
										POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE,
										&io_error);

	/* Every slot must be free, so that eviction finds nothing clean */
	for (i = 0; i < cache->max_segments; i++)
		Assert(cache->io_seg_items[i].status == 0);

	/* Fill every slot with a dirty segment */
	for (i = 0; i < cache->max_segments; i++)
	{
		segno = FLUSHLIST_TEST_FIRST_SEGNO + i;
		test_set_block_data(segno, (uint64 *) buf);
		result = polar_local_cache_write(cache, segno, 0, buf, BLOCK_SIZE, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result);
	}

	/* A directory in place of the flush list makes its open fail */
	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times);
	Assert(unlink(path) == 0 || errno == ENOENT);
	Assert(MakePGDirectory(path) == 0);

	segno = FLUSHLIST_TEST_FIRST_SEGNO + cache->max_segments;
	test_set_block_data(segno, (uint64 *) buf);
	result = polar_local_cache_write(cache, segno, 0, buf, BLOCK_SIZE, &io_error);
	Assert(result == false);
	Assert(io_error.file_type == POLAR_LOCAL_CACHE_META);
	Assert(io_error.segno == cache->local_flushed_times);
	Assert(io_error.errcause == POLAR_CACHE_OPEN_FAILED);
	Assert(!LWLockHeldByMe(POLAR_LOCAL_CACHE_LOCK(cache)));

	Assert(rmdir(path) == 0);

	/* The cache recovers once the flush list can be opened again. */
	result = polar_local_cache_write(cache, segno, 0, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);

	result = polar_local_cache_read(cache, segno, 0, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);
	test_verify_block_data(segno, (uint64 *) buf);

	for (segno = FLUSHLIST_TEST_FIRST_SEGNO;
		 segno <= FLUSHLIST_TEST_FIRST_SEGNO + cache->max_segments; segno++)
	{
		result = polar_local_cache_remove(cache, segno, &io_error);

		if (!result)
			polar_local_cache_report_error(cache, &io_error, PANIC);

		Assert(result);
	}

	polar_local_cache_set_io_permission(cache,
										POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE |
										POLAR_CACHE_SHARED_FILE_READ | POLAR_CACHE_SHARED_FILE_WRITE,
										&io_error);
}

/*
 * A failed seek must close the file it opened.  Repeat the failure more
 * times than a backend may hold transient files open: if the file leaked,
 * OpenTransientFile() would raise "exceeded maxAllocatedDescs".
 *
 * The seek fails because polar_cache_file_open() passes the offset to
 * polar_lseek() as an int, so an offset of 2^31 becomes negative.
 */
static void
test_seek_failed_closes_file(polar_local_cache cache)
{
#define SEEK_TEST_LOOPS (2000)
	char		buf[BLOCK_SIZE];
	polar_cache_io_error io_error;
	bool		result;
	int			i;

	test_set_block_data(0, (uint64 *) buf);
	result = polar_local_cache_write(cache, 0, 0, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);

	for (i = 0; i < SEEK_TEST_LOOPS; i++)
	{
		result = polar_local_cache_read(cache, 0, (uint32) 1 << 31, buf, BLOCK_SIZE, &io_error);
		Assert(result == false);
		Assert(io_error.file_type == POLAR_LOCAL_CACHE_FILE);
		Assert(io_error.errcause == POLAR_CACHE_SEEK_FAILED);
		Assert(io_error.save_errno == EINVAL);
	}

	result = polar_local_cache_remove(cache, 0, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);
}

static void
test_local_cache_sigterm(SIGNAL_ARGS)
{
	int			save_errno = errno;

	SetLatch(MyLatch);
	errno = save_errno;
}

static bool start_test = false;

static void
test_local_cache_sigusr2(SIGNAL_ARGS)
{
	int			save_errno = errno;

	start_test = true;
	SetLatch(MyLatch);
	errno = save_errno;
}

#define TEST_LOOP_TIMES 100

typedef void (*test_worker_func) (Datum);

void
test_local_cache_write_worker(Datum main_arg)
{
	uint64		write_page = 0;
	char		buf[BLOCK_SIZE];
	test_local_cache_meta *test_meta;
	bool		found;
	int			writer_idx;

	/* Get my writer index */
	writer_idx = DatumGetInt32(main_arg);

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == true);

	pqsignal(SIGTERM, test_local_cache_sigterm);
	pqsignal(SIGUSR2, test_local_cache_sigusr2);

	/* We're now ready to receive signals */
	BackgroundWorkerUnblockSignals();

	for (;;)
	{
		int			status;
		uint64		segno;
		uint32		offset;
		bool		result;
		bool		need_sleep = false;
		polar_cache_io_error io_error;

		SpinLockAcquire(&test_meta->lock);

		/* Mark ourselves as idle so remover won't wait for us */
		test_meta->writer_active_page[writer_idx] = PG_UINT64_MAX;
		status = test_meta->status;

		if (status == LOCAL_CACHE_STAT_START)
		{
			/*
			 * We need to make sure that the last block of the previous
			 * segment file is already written down. Otherwise, read workers
			 * may be failed to get that block.
			 */
			if (test_meta->curr_page % BLOCK_PER_SEGMENT == 0 &&
				test_meta->max_page + 1 < test_meta->curr_page)
			{
				need_sleep = true;
			}
			else
			{
				write_page = test_meta->curr_page;
				test_meta->curr_page++;
				/* Publish before releasing lock so remover sees it */
				test_meta->writer_active_page[writer_idx] = write_page;
			}
		}

		SpinLockRelease(&test_meta->lock);

		if (status == LOCAL_CACHE_STAT_INIT || need_sleep)
		{
			pg_usleep(100);
			continue;
		}
		else if (status == LOCAL_CACHE_STAT_STOP)
			proc_exit(1);
		else
		{
			test_set_block_data(write_page, (uint64 *) buf);
			segno = write_page / BLOCK_PER_SEGMENT;
			offset = (write_page % BLOCK_PER_SEGMENT) * BLOCK_SIZE;
			result = polar_local_cache_write(test_meta->cache, segno, offset, buf, BLOCK_SIZE, &io_error);

			if (!result)
				polar_local_cache_report_error(test_meta->cache, &io_error, PANIC);

			Assert(result == true);

			SpinLockAcquire(&test_meta->lock);
			test_meta->max_page = Max(test_meta->max_page, write_page);
			SpinLockRelease(&test_meta->lock);
		}
	}
}

void
test_local_cache_read_worker(Datum main_arg)
{
	char		buf[BLOCK_SIZE];
	int			i = 0;
	test_local_cache_meta *test_meta;
	bool		found;
	uint64		read_page = 0;
	uint64		segno;
	uint32		offset;
	int			reader_idx;

	/* Get my reader index */
	reader_idx = DatumGetInt32(main_arg);

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == true);

	pqsignal(SIGTERM, test_local_cache_sigterm);
	pqsignal(SIGUSR2, test_local_cache_sigusr2);

	/* We're now ready to receive signals */
	BackgroundWorkerUnblockSignals();

	for (;;)
	{
		int			status;
		polar_cache_io_error io_error;
		int			r = rand();
		bool		need_read = false;
		bool		result;

		i++;

		SpinLockAcquire(&test_meta->lock);

		/* Mark ourselves as idle so remover won't wait for us */
		test_meta->reader_active_page[reader_idx] = PG_UINT64_MAX;
		status = test_meta->status;

		if (status == LOCAL_CACHE_STAT_START)
		{
			if (test_meta->max_page > test_meta->read_min_page)
			{
				read_page = r % (test_meta->max_page - test_meta->read_min_page);
				read_page += test_meta->read_min_page;

				if (i % 3 == 0 && test_meta->read_min_page < test_meta->max_page)
					test_meta->read_min_page++;

				/* Publish page before releasing lock so remover sees it */
				test_meta->reader_active_page[reader_idx] = read_page;
				need_read = true;
			}
		}

		SpinLockRelease(&test_meta->lock);

		if (status == LOCAL_CACHE_STAT_STOP)
			proc_exit(1);
		else if (status == LOCAL_CACHE_STAT_INIT || !need_read)
		{
			pg_usleep(100);
			continue;
		}
		else
		{
			segno = read_page / BLOCK_PER_SEGMENT;
			offset = (read_page % BLOCK_PER_SEGMENT) * BLOCK_SIZE;

			result = polar_local_cache_read(test_meta->cache, segno, offset, buf, BLOCK_SIZE, &io_error);

			if (!result && io_error.save_errno != ERANGE)
				polar_local_cache_report_error(test_meta->cache, &io_error, PANIC);

			/* It could be all zero if we write larger page first */
			if (((uint64 *) buf)[1] == 0)
				test_verify_block_zero((uint64 *) buf);
			else if (io_error.save_errno != ERANGE)
				test_verify_block_data(read_page, (uint64 *) buf);
		}
	}
}

void
test_local_cache_flush_worker(Datum main_arg)
{
	test_local_cache_meta *test_meta;
	bool		found;

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == true);

	pqsignal(SIGTERM, test_local_cache_sigterm);
	pqsignal(SIGUSR2, test_local_cache_sigusr2);

	/* We're now ready to receive signals */
	BackgroundWorkerUnblockSignals();

	for (;;)
	{
		polar_cache_io_error io_error;
		int			status;
		bool		result;

		SpinLockAcquire(&test_meta->lock);
		status = test_meta->status;
		SpinLockRelease(&test_meta->lock);

		if (status == LOCAL_CACHE_STAT_INIT)
		{
			pg_usleep(100);
			continue;
		}

		if (status == LOCAL_CACHE_STAT_STOP)
			proc_exit(1);

		result = polar_local_cache_flush_all(test_meta->cache, &io_error);

		if (!result)
			polar_local_cache_report_error(test_meta->cache, &io_error, PANIC);

		Assert(result == true);
		pg_usleep(1000);
	}
}

void
test_local_cache_remove_worker(Datum main_arg)
{
	test_local_cache_meta *test_meta;
	bool		found;

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == true);

	pqsignal(SIGTERM, test_local_cache_sigterm);
	pqsignal(SIGUSR2, test_local_cache_sigusr2);

	/* We're now ready to receive signals */
	BackgroundWorkerUnblockSignals();

	for (;;)
	{
		polar_cache_io_error io_error;
		int			status;
		bool		result,
					need_remove = false;
		uint64		segno;

		SpinLockAcquire(&test_meta->lock);
		status = test_meta->status;

		if (status == LOCAL_CACHE_STAT_START)
		{
			if (test_meta->max_page > test_meta->read_min_page)
			{
				if (test_meta->read_min_page - test_meta->min_page > BLOCK_PER_SEGMENT)
				{
					segno = test_meta->min_page / BLOCK_PER_SEGMENT;

					/*
					 * Safe to remove only if no reader or writer has an
					 * in-flight operation on this segment.
					 */
					need_remove = true;
					for (int r = 0; r < NUM_READ_WORKERS; r++)
					{
						if (test_meta->reader_active_page[r] < (segno + 1) * BLOCK_PER_SEGMENT)
						{
							need_remove = false;
							break;
						}
					}
					if (need_remove)
					{
						for (int w = 0; w < NUM_WRITE_WORKERS; w++)
						{
							if (test_meta->writer_active_page[w] < (segno + 1) * BLOCK_PER_SEGMENT)
							{
								need_remove = false;
								break;
							}
						}
					}
				}
			}
		}

		SpinLockRelease(&test_meta->lock);

		if (status == LOCAL_CACHE_STAT_INIT)
		{
			pg_usleep(100);
			continue;
		}

		if (status == LOCAL_CACHE_STAT_STOP)
			proc_exit(1);

		if (!need_remove)
		{
			pg_usleep(100);
			continue;
		}

		result = polar_local_cache_remove(test_meta->cache, segno, &io_error);

		if (!result)
			polar_local_cache_report_error(test_meta->cache, &io_error, PANIC);

		Assert(result == true);

		SpinLockAcquire(&test_meta->lock);
		test_meta->min_page += BLOCK_PER_SEGMENT;
		SpinLockRelease(&test_meta->lock);
	}
}

static BackgroundWorkerHandle *
test_local_cache_launch_worker(BackgroundWorker *worker, char *func,
							   int32 worker_id)
{
	BackgroundWorkerHandle *handler = NULL;

	memset(worker, 0, sizeof(BackgroundWorker));
	worker->bgw_flags = BGWORKER_SHMEM_ACCESS |
		BGWORKER_BACKEND_DATABASE_CONNECTION;
	worker->bgw_start_time = BgWorkerStart_RecoveryFinished;
	worker->bgw_restart_time = BGW_NEVER_RESTART;
	sprintf(worker->bgw_library_name, "test_local_cache");
	sprintf(worker->bgw_function_name, "%s", func);

	if (worker_id != -1)
		worker->bgw_main_arg = Int32GetDatum(worker_id);

	worker->bgw_notify_pid = MyProcPid;
	snprintf(worker->bgw_name, BGW_MAXLEN, "%s", func);
	snprintf(worker->bgw_type, BGW_MAXLEN, "test_local_cache");

	Assert(RegisterDynamicBackgroundWorker(worker, &handler));

	return handler;
}

static void
test_local_cache_bgworker(polar_local_cache cache)
{
#define MAX_BACK_PROCESS (NUM_READ_WORKERS + NUM_WRITE_WORKERS + 2)
	bool		found;
	test_local_cache_meta *test_meta = NULL;
	BackgroundWorkerHandle *handler[MAX_BACK_PROCESS];
	BackgroundWorker worker[MAX_BACK_PROCESS];
	char	   *back_read_func = "test_local_cache_read_worker";
	char	   *back_write_func = "test_local_cache_write_worker";
	char	   *back_func[] =
	{
		"test_local_cache_flush_worker",
		"test_local_cache_remove_worker"
	};

	int32		i = 0;

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == true);

	SpinLockInit(&test_meta->lock);

	/* PG_UINT64_MAX means "not active" — won't block remover */
	for (i = 0; i < NUM_READ_WORKERS; i++)
		test_meta->reader_active_page[i] = PG_UINT64_MAX;
	for (i = 0; i < NUM_WRITE_WORKERS; i++)
		test_meta->writer_active_page[i] = PG_UINT64_MAX;

	/* Launch read workers with unique indices for active page tracking */
	for (i = 0; i < NUM_READ_WORKERS; i++)
		handler[i] = test_local_cache_launch_worker(&worker[i], back_read_func,
													i);

	/* Launch write workers with unique indices for active page tracking */
	for (i = NUM_READ_WORKERS; i < NUM_READ_WORKERS + NUM_WRITE_WORKERS; i++)
		handler[i] = test_local_cache_launch_worker(&worker[i], back_write_func,
													i - NUM_READ_WORKERS);

	/* Launch other workers */
	for (i = NUM_READ_WORKERS + NUM_WRITE_WORKERS; i < MAX_BACK_PROCESS; i++)
		handler[i] = test_local_cache_launch_worker(&worker[i],
													back_func[i - NUM_READ_WORKERS - NUM_WRITE_WORKERS],
													-1);

	for (i = 0; i < MAX_BACK_PROCESS; i++)
	{
		pid_t		pid;
		BgwHandleStatus status = WaitForBackgroundWorkerStartup(handler[i], &pid);

		Assert(status == BGWH_STARTED);
	}

	SpinLockAcquire(&test_meta->lock);
	test_meta->status = LOCAL_CACHE_STAT_START;
	SpinLockRelease(&test_meta->lock);

	pg_usleep(30 * 1000 * 1000);

	SpinLockAcquire(&test_meta->lock);
	test_meta->status = LOCAL_CACHE_STAT_STOP;
	SpinLockRelease(&test_meta->lock);

	for (i = 0; i < MAX_BACK_PROCESS; i++)
		Assert(WaitForBackgroundWorkerShutdown(handler[i]) == BGWH_STOPPED);
}

static bool
test_local_cache_dir_empty(const char *dirname)
{
	DIR		   *dir;
	struct dirent *de;
	int			i = 0;

	dir = AllocateDir(dirname);

	if (dir == NULL)
	{
		int			save_errno = errno;

		elog(PANIC, "Could not open dir %s, %d", dirname, save_errno);
	}

	while ((de = ReadDir(dir, dirname)) != NULL)
	{
		i++;

		if (i > 2)
			break;
	}

	FreeDir(dir);

	return i <= 2;
}

static void
test_local_cache_move_trash(polar_local_cache cache)
{
	struct stat st;

	Assert(!test_local_cache_dir_empty(cache->dir_name));
	Assert(polar_local_cache_move_trash(cache->dir_name));
	Assert(stat(cache->dir_name, &st) == 0);
	Assert(test_local_cache_dir_empty(cache->dir_name));
	Assert(polar_local_cache_empty_trash());
	Assert(test_local_cache_dir_empty(POLAR_CACHE_TRASH_DIR));
}

static void
test_eviction_order(polar_local_cache cache)
{
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];
	char		path[MAXPGPATH];
	struct stat st;

	/* A failed first write must give its clean slot back. */
	POLAR_LOCAL_FILE_PATH(path, cache, 0);
	Assert(MakePGDirectory(path) == 0);
	test_set_block_data(0, buf);
	Assert(!polar_local_cache_write(cache, 0, 0, (char *) buf, sizeof(buf), &error));
	Assert(rmdir(path) == 0);
	Assert(hash_get_num_entries(cache->hash_io_seg) == 0);

	/* Filling the tracker must not force any writes to shared storage. */
	for (int i = 0; i < MAX_SEGMENTS; i++)
		Assert(polar_local_cache_write(cache, i, 0, (char *) buf, sizeof(buf), &error));
	for (int i = 0; i < MAX_SEGMENTS; i++)
	{
		POLAR_SHARED_FILE_PATH(path, cache, i);
		Assert(polar_stat(path, &st) < 0 && errno == ENOENT);
	}

	/* One full turn must flush every original slot exactly once. */
	for (int i = MAX_SEGMENTS; i < 2 * MAX_SEGMENTS; i++)
		Assert(polar_local_cache_write(cache, i, 0, (char *) buf, sizeof(buf), &error));
	for (int i = 0; i < 2 * MAX_SEGMENTS; i++)
	{
		POLAR_SHARED_FILE_PATH(path, cache, i);
		if (i < MAX_SEGMENTS)
			Assert(polar_stat(path, &st) == 0);
		else
			Assert(polar_stat(path, &st) < 0 && errno == ENOENT);
		Assert(polar_local_cache_remove(cache, i, &error));
	}
}

static void
test_local_cache_write_before_read(polar_local_cache cache)
{
	char		path[MAXPGPATH];
	char		buf[BLOCK_SIZE];
	int			fd;
	bool		result;
	polar_cache_io_error io_error;

	POLAR_SHARED_FILE_PATH(path, cache, 0);
	test_set_block_data(0, (uint64 *) buf);
	fd = OpenTransientFile(path, O_RDWR | O_CREAT | PG_BINARY);
	Assert(fd >= 0);

	Assert(polar_write(fd, buf, BLOCK_SIZE) == BLOCK_SIZE);
	CloseTransientFile(fd);

	test_set_block_data(1, (uint64 *) buf);
	result = polar_local_cache_write(cache, 0, BLOCK_SIZE, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);

	result = polar_local_cache_read(cache, 0, 0, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result == true);
	test_verify_block_data(0, (uint64 *) buf);

	result = polar_local_cache_remove(cache, 0, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);
}

static void
test_copy_to_local_failed(polar_local_cache cache)
{
	char		path[MAXPGPATH];
	char		buf[BLOCK_SIZE];
	int			fd;
	bool		result;
	polar_cache_io_error io_error;
	int			i;

	POLAR_SHARED_FILE_PATH(path, cache, 0);
	fd = OpenTransientFile(path, O_RDWR | O_CREAT | PG_BINARY);
	Assert(fd >= 0);

	for (i = 0; i < BLOCK_PER_SEGMENT; i++)
	{
		test_set_block_data(i, (uint64 *) buf);
		Assert(polar_write(fd, buf, BLOCK_SIZE) == BLOCK_SIZE);
	}

	CloseTransientFile(fd);

	i = BLOCK_PER_SEGMENT / 2;
	result = polar_local_cache_read(cache, 0, i * BLOCK_SIZE, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result == true);
	test_verify_block_data(i, (uint64 *) buf);

	POLAR_LOCAL_FILE_PATH(path, cache, 0);

	Assert(truncate(path, BLOCK_SIZE) == 0);
	result = polar_local_cache_read(cache, 0, i * BLOCK_SIZE, buf, BLOCK_SIZE, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result == true);
	test_verify_block_data(i, (uint64 *) buf);

	/* The same short read must not refill over a newer local page. */
	Assert(truncate(path, BLOCK_SIZE) == 0);
	test_set_block_data(1, (uint64 *) buf);
	Assert(polar_local_cache_write(cache, 0, 0, buf, BLOCK_SIZE, &io_error));
	Assert(!polar_local_cache_read(cache, 0, i * BLOCK_SIZE, buf, BLOCK_SIZE, &io_error));
	Assert(io_error.file_type == POLAR_LOCAL_CACHE_FILE);
	Assert(POLAR_SEGMENT_BEYOND_END(&io_error));
	Assert(polar_local_cache_read(cache, 0, 0, buf, BLOCK_SIZE, &io_error));
	test_verify_block_data(1, (uint64 *) buf);

	result = polar_local_cache_remove(cache, 0, &io_error);

	if (!result)
		polar_local_cache_report_error(cache, &io_error, PANIC);

	Assert(result);
}

static void
test_create_local_page(polar_local_cache cache, uint64 segno, uint64 value)
{
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];
	char		path[MAXPGPATH];
	int			fd;

	POLAR_LOCAL_FILE_PATH(path, cache, segno);
	fd = OpenTransientFile(path, O_CREAT | O_EXCL | O_RDWR | PG_BINARY);
	Assert(fd >= 0);
	test_set_block_data(value, buf);
	Assert(polar_write(fd, buf, sizeof(buf)) == sizeof(buf));
	CloseTransientFile(fd);
}

/* A failed promotion must retain the previous permissions. */
static void
test_retry_promotion(polar_local_cache cache)
{
	const uint32 local = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE;
	const uint32 shared = POLAR_CACHE_SHARED_FILE_READ | POLAR_CACHE_SHARED_FILE_WRITE;
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];
	char		path[MAXPGPATH];
	uint64		segno;

	Assert(polar_local_cache_set_io_permission(cache, local, &error));

	/* An unreadable list must identify the older checkpoint that failed. */
	Assert(cache->local_flushed_times > 2);
	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times - 2);
	Assert(unlink(path) == 0 || errno == ENOENT);
	Assert(MakePGDirectory(path) == 0);
	Assert(!polar_local_cache_set_io_permission(cache, local | shared, &error));
	Assert(error.file_type == POLAR_LOCAL_CACHE_META);
	Assert(error.segno == cache->local_flushed_times - 2);
	Assert(error.errcause == POLAR_CACHE_READ_FAILED && cache->io_permission == local);
	Assert(rmdir(path) == 0);

	/* A partial record in the next list is also a read error. */
	POLAR_LOCAL_CACHE_META_PATH(path, cache, cache->local_flushed_times - 1);
	Assert(unlink(path) == 0 || errno == ENOENT);
	{
		int			fd = OpenTransientFile(path, O_CREAT | O_EXCL | O_RDWR | PG_BINARY);

		Assert(fd >= 0);
		Assert(polar_write(fd, "x", 1) == 1);
		CloseTransientFile(fd);
	}
	Assert(!polar_local_cache_set_io_permission(cache, local | shared, &error));
	Assert(error.file_type == POLAR_LOCAL_CACHE_META);
	Assert(error.segno == cache->local_flushed_times - 1);
	Assert(error.save_errno == EIO && cache->io_permission == local);
	Assert(unlink(path) == 0);

	for (segno = 0; segno < 3; segno++)
	{
		test_set_block_data(segno, buf);
		Assert(polar_local_cache_write(cache, segno, 0, (char *) buf, sizeof(buf), &error));
	}
	Assert(polar_local_cache_flush_all(cache, &error));

	/* Truncation can remove a local segment after it was listed. */
	Assert(polar_local_cache_remove(cache, 2, &error));

	/* The second segment cannot be copied to shared storage. */
	POLAR_SHARED_FILE_PATH(path, cache, (uint64) 1);
	Assert(polar_mkdir(path, S_IRWXU) == 0);
	Assert(!polar_local_cache_set_io_permission(cache, local | shared, &error));
	Assert(cache->io_permission == local);
	for (segno = 0; segno < 2; segno++)
	{
		Assert(polar_local_cache_read(cache, segno, 0, (char *) buf, sizeof(buf), &error));
		test_verify_block_data(segno, buf);
	}

	Assert(polar_rmdir(path) == 0);
	Assert(polar_local_cache_set_io_permission(cache, local | shared, &error));
	for (segno = 0; segno < 2; segno++)
	{
		int			fd;

		POLAR_SHARED_FILE_PATH(path, cache, segno);
		fd = polar_open(path, O_RDONLY | PG_BINARY, 0);
		Assert(fd >= 0);
		Assert(polar_read(fd, buf, sizeof(buf)) == sizeof(buf));
		polar_close(fd);
		test_verify_block_data(segno, buf);
		Assert(polar_local_cache_remove(cache, segno, &error));
	}
}

#ifdef USE_INJECTION_POINTS
static polar_local_cache flushing_cache;
static polar_io_segment * busy_slot;

/* Finish a simulated concurrent flush before the waiter goes to sleep. */
void
test_before_slot_wait(const char *name, const void *private_data)
{
	polar_local_cache cache = flushing_cache;
	polar_cache_io_error error;

	if (!busy_slot)
		return;
	Assert(!LWLockHeldByMe(POLAR_LOCAL_CACHE_LOCK(cache)));
	Assert(!LWLockHeldByMe(&cache->stripes[busy_slot->segno % POLAR_LOCAL_CACHE_STRIPES].lock));
	LWLockRelease(&busy_slot->io_lock);
	busy_slot = NULL;
	Assert(polar_local_cache_flush_all(cache, &error));
}

/* The incoming segment shares a stripe with this untracked local file. */
void
test_before_shared_flush(const char *name, const void *private_data)
{
	polar_local_cache cache = flushing_cache;
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];

	if (!cache)
		return;
	Assert(!LWLockHeldByMe(POLAR_LOCAL_CACHE_LOCK(cache)));
	Assert(!LWLockHeldByMe(&cache->stripes[MAX_SEGMENTS % POLAR_LOCAL_CACHE_STRIPES].lock));
	Assert(polar_local_cache_read(cache, MAX_SEGMENTS, 0, (char *) buf, sizeof(buf), &error));
	test_verify_block_data(1, buf);
	flushing_cache = NULL;
}
#endif

/* A warm read must not need the tracker, even when all slots are dirty. */
static void
test_tracker_bypass(polar_local_cache cache)
{
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];

	test_set_block_data(0, buf);
	for (int i = 0; i < MAX_SEGMENTS; i++)
		Assert(polar_local_cache_write(cache, i, 0, (char *) buf, sizeof(buf), &error));
	test_create_local_page(cache, MAX_SEGMENTS, 1);
	LWLockAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE);
	for (int i = 0; i <= MAX_SEGMENTS; i++)
	{
		Assert(polar_local_cache_read(cache, i, 0, (char *) buf, sizeof(buf), &error));
		test_verify_block_data(i == MAX_SEGMENTS ? 1 : 0, buf);
	}
	LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
#ifdef USE_INJECTION_POINTS
	{
		const char *point = "polar-local-cache-before-shared-flush";
		uint64		target = MAX_SEGMENTS + POLAR_LOCAL_CACHE_STRIPES;

		flushing_cache = cache;
		InjectionPointAttach(point, "test_local_cache", "test_before_shared_flush", NULL, 0);
		Assert(polar_local_cache_write(cache, target, 0, (char *) buf, sizeof(buf), &error));
		Assert(InjectionPointDetach(point));
		Assert(flushing_cache == NULL);
		Assert(polar_local_cache_remove(cache, target, &error));

		/* Hold a dirty slot as if another process were writing it back. */
		point = "polar-local-cache-before-slot-wait";
		for (int i = 0; i < MAX_SEGMENTS; i++)
			if (cache->io_seg_items[i].status & POLAR_CACHE_SEG_DIRTY)
			{
				busy_slot = &cache->io_seg_items[i];
				break;
			}
		Assert(busy_slot);
		target = busy_slot->segno;
		LWLockAcquire(&busy_slot->io_lock, LW_EXCLUSIVE);
		flushing_cache = cache;
		InjectionPointAttach(point, "test_local_cache", "test_before_slot_wait", NULL, 0);
		Assert(polar_local_cache_write(cache, target, 0, (char *) buf, sizeof(buf), &error));
		Assert(InjectionPointDetach(point));
		Assert(!busy_slot);
		flushing_cache = NULL;
	}
#endif
	for (int i = 0; i <= MAX_SEGMENTS; i++)
		Assert(polar_local_cache_remove(cache, i, &error));
}

#ifdef USE_INJECTION_POINTS
typedef enum
{
	FAIL_READ,
	FAIL_REFILL,
	FAIL_WRITE,
	FAIL_SHARED_FLUSH,
	FAIL_FLUSH_LIST,
	FAIL_REMOVE_FLUSH,
	FAIL_TRACKED_UNLINK,
	FAIL_UNTRACKED_UNLINK,
	FAIL_PROMOTION,
	FAIL_FATAL_WRITE
}			TestIOFailure;

static test_local_cache_meta * fault_worker_meta;

void
test_local_cache_raise_io_error(const char *name, const void *private_data)
{
	TestIOFailure failure;

	if (!fault_worker_meta)
		return;
	memcpy(&failure, private_data, sizeof(failure));
	pg_atomic_write_u32(&fault_worker_meta->io_error_caught, 1);
	elog(failure == FAIL_FATAL_WRITE ? FATAL : ERROR, "injected local-cache I/O failure");
}

void
test_local_cache_io_error_worker(Datum main_arg)
{
	TestIOFailure failure = DatumGetInt32(main_arg);
	polar_local_cache cache;
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];
	bool		found;

	BackgroundWorkerUnblockSignals();
	fault_worker_meta = ShmemInitStruct("test_local_cache_meta", sizeof(*fault_worker_meta), &found);
	Assert(found);
	cache = fault_worker_meta->cache;
	test_set_block_data(0, buf);
	switch (failure)
	{
		case FAIL_READ:
		case FAIL_REFILL:
			polar_local_cache_read(cache, 0, failure == FAIL_REFILL ? BLOCK_SIZE : 0,
								   (char *) buf, sizeof(buf), &error);
			break;
		case FAIL_WRITE:
		case FAIL_FATAL_WRITE:
			polar_local_cache_write(cache, 0, 0, (char *) buf, sizeof(buf), &error);
			break;
		case FAIL_SHARED_FLUSH:
		case FAIL_FLUSH_LIST:
			polar_local_cache_flush_all(cache, &error);
			break;
		case FAIL_REMOVE_FLUSH:
		case FAIL_TRACKED_UNLINK:
		case FAIL_UNTRACKED_UNLINK:
			polar_local_cache_remove(cache, 0, &error);
			break;
		case FAIL_PROMOTION:
			polar_local_cache_set_io_permission(cache, POLAR_CACHE_IO_PERMISSION_MASK, &error);
			break;
	}
}

static void
test_io_errors(polar_local_cache cache)
{
	test_local_cache_meta *meta;
	polar_cache_io_error error;
	uint64		buf[BLOCK_SIZE / sizeof(uint64)];
	bool		found;

	meta = ShmemInitStruct("test_local_cache_meta", sizeof(*meta), &found);
	Assert(found);
	for (TestIOFailure failure = FAIL_READ; failure <= FAIL_FATAL_WRITE; failure++)
	{
		const char *point = "polar-local-cache-before-local-open";
		uint32		permissions = POLAR_CACHE_IO_PERMISSION_MASK;
		BackgroundWorker worker;
		BackgroundWorkerHandle *handle;

		if (failure == FAIL_REFILL)
			point = "polar-local-cache-before-shared-open";
		else if (failure == FAIL_FLUSH_LIST || failure == FAIL_PROMOTION)
		{
			point = failure == FAIL_FLUSH_LIST ? "polar-local-cache-before-flush-list-open" :
				"polar-local-cache-before-replay";
			permissions = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE;
		}
		else if (failure == FAIL_TRACKED_UNLINK || failure == FAIL_UNTRACKED_UNLINK)
			point = "polar-local-cache-before-unlink";

		Assert(polar_local_cache_set_io_permission(cache, permissions, &error));
		test_set_block_data(0, buf);
		if (failure == FAIL_UNTRACKED_UNLINK || failure == FAIL_REFILL)
			test_create_local_page(cache, 0, 0);
		else
			Assert(polar_local_cache_write(cache, 0, 0, (char *) buf, sizeof(buf), &error));
		if (failure == FAIL_PROMOTION)
			Assert(polar_local_cache_flush_all(cache, &error));

		pg_atomic_write_u32(&meta->io_error_caught, 0);
		InjectionPointAttach(point, "test_local_cache", "test_local_cache_raise_io_error",
							 &failure, sizeof(failure));
		handle = test_local_cache_launch_worker(&worker, "test_local_cache_io_error_worker", failure);
		Assert(WaitForBackgroundWorkerShutdown(handle) == BGWH_STOPPED);
		Assert(InjectionPointDetach(point));
		Assert(pg_atomic_read_u32(&meta->io_error_caught));
		Assert(cache->io_permission == permissions);

		/* Fail immediately if a dead worker stranded a lock. */
		Assert(LWLockConditionalAcquire(&cache->flush_lock, LW_EXCLUSIVE));
		LWLockRelease(&cache->flush_lock);
		Assert(LWLockConditionalAcquire(&cache->maintenance_lock, LW_EXCLUSIVE));
		LWLockRelease(&cache->maintenance_lock);
		Assert(LWLockConditionalAcquire(POLAR_LOCAL_CACHE_LOCK(cache), LW_EXCLUSIVE));
		LWLockRelease(POLAR_LOCAL_CACHE_LOCK(cache));
		for (int i = 0; i < POLAR_LOCAL_CACHE_STRIPES; i++)
		{
			Assert(LWLockConditionalAcquire(&cache->stripes[i].lock, LW_EXCLUSIVE));
			LWLockRelease(&cache->stripes[i].lock);
		}
		for (int i = 0; i < MAX_SEGMENTS; i++)
		{
			polar_io_segment *seg = &cache->io_seg_items[i];

			Assert(LWLockConditionalAcquire(&seg->io_lock, LW_EXCLUSIVE));
			if (seg->status & POLAR_CACHE_SEG_OCCUPIED)
				Assert(!!(seg->status & POLAR_CACHE_SEG_DIRTY) ==
					   (failure != FAIL_TRACKED_UNLINK && failure != FAIL_PROMOTION));
			LWLockRelease(&seg->io_lock);
		}
		Assert(polar_local_cache_set_io_permission(cache, POLAR_CACHE_IO_PERMISSION_MASK, &error));
		Assert(polar_local_cache_read(cache, 0, 0, (char *) buf, sizeof(buf), &error));
		test_verify_block_data(0, buf);
		Assert(polar_local_cache_write(cache, 0, 0, (char *) buf, sizeof(buf), &error));
		Assert(polar_local_cache_flush_all(cache, &error));
		Assert(polar_local_cache_remove(cache, 0, &error));
	}
}
#endif

PG_FUNCTION_INFO_V1(test_local_cache);

/*
 * SQL-callable entry point to perform all tests.
 *
 * If a 1% false positive threshold is not met, emits WARNINGs.
 *
 * See README for details of arguments.
 */
Datum
test_local_cache(PG_FUNCTION_ARGS)
{
	polar_local_cache cache;
	uint32		io_permission;

	io_permission = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE;

	cache = polar_create_local_cache("test_local_cache", LOCAL_TEST_DIR,
									 MAX_SEGMENTS, BLOCK_SIZE * BLOCK_PER_SEGMENT, LWTRANCHE_FIRST_USER_DEFINED,
									 io_permission, false, NULL);

	test_local_cache_io(cache, MAX_SEGMENTS, io_permission);

	io_permission = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE |
		POLAR_CACHE_SHARED_FILE_READ | POLAR_CACHE_SHARED_FILE_WRITE;
	test_local_cache_io(cache, MAX_SEGMENTS, io_permission);

	test_eviction_order(cache);
	test_local_cache_write_before_read(cache);
	test_copy_to_local_failed(cache);
	test_tracker_bypass(cache);
	test_retry_promotion(cache);
	test_flushlist_open_failed(cache);
	test_seek_failed_closes_file(cache);

#ifdef USE_INJECTION_POINTS
	test_io_errors(cache);
#endif

	test_local_cache_bgworker(cache);
	test_local_cache_move_trash(cache);

	PG_RETURN_VOID();
}

static void
test_local_cache_shmem_request(void)
{
	if (prev_shmem_request_hook)
		prev_shmem_request_hook();

	RequestAddinShmemSpace(polar_local_cache_shmem_size(MAX_SEGMENTS));
	RequestAddinShmemSpace(sizeof(test_local_cache_meta));
}

static void
test_local_cache_shmem_startup(void)
{
	bool		found;
	polar_local_cache cache;
	uint32		io_permission;
	test_local_cache_meta *test_meta;

	if (prev_shmem_startup_hook)
		prev_shmem_startup_hook();

	io_permission = POLAR_CACHE_LOCAL_FILE_READ | POLAR_CACHE_LOCAL_FILE_WRITE;

	test_prepare_dir();
	cache = polar_create_local_cache("test_local_cache", LOCAL_TEST_DIR,
									 MAX_SEGMENTS, BLOCK_SIZE * BLOCK_PER_SEGMENT, LWTRANCHE_FIRST_USER_DEFINED,
									 io_permission, false, NULL);
	if (cache)
		polar_local_cache_move_trash(cache->dir_name);

	test_meta = (test_local_cache_meta *) ShmemInitStruct("test_local_cache_meta", sizeof(test_local_cache_meta), &found);
	Assert(found == false && test_meta);
	MemSet(test_meta, 0, sizeof(test_local_cache_meta));
#ifdef USE_INJECTION_POINTS
	pg_atomic_init_u32(&test_meta->io_error_caught, 0);
#endif
	test_meta->cache = cache;
}

void
_PG_init(void)
{
	if (!process_shared_preload_libraries_in_progress)
		ereport(FATAL, errmsg("module should be in shared_preload_libraries"));

	prev_shmem_request_hook = shmem_request_hook;
	shmem_request_hook = test_local_cache_shmem_request;
	prev_shmem_startup_hook = shmem_startup_hook;
	shmem_startup_hook = test_local_cache_shmem_startup;
}
