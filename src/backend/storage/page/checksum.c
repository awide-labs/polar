/*-------------------------------------------------------------------------
 *
 * checksum.c
 *	  Checksum implementation for data pages.
 *
 * Portions Copyright (c) 1996-2024, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * IDENTIFICATION
 *	  src/backend/storage/page/checksum.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

/*
 * In "universal" macOS builds, configure may define
 * USE_AVX2_WITH_RUNTIME_CHECK if the build host is x86_64, but we mustn't try
 * to build that code when cross-compiling to aarch64.
 */
#if defined(USE_AVX2_WITH_RUNTIME_CHECK) && \
	!(defined(__x86_64__) || defined(_M_AMD64))
#undef USE_AVX2_WITH_RUNTIME_CHECK
#endif

#ifdef USE_AVX2_WITH_RUNTIME_CHECK
#if defined(HAVE__GET_CPUID) || defined(HAVE__GET_CPUID_COUNT)
#include <cpuid.h>
#endif
#if defined(HAVE__CPUID) || defined(HAVE__CPUIDEX)
#include <intrin.h>
#endif
#ifdef HAVE_XSAVE_INTRINSICS
#include <immintrin.h>
#endif
#endif							/* USE_AVX2_WITH_RUNTIME_CHECK */

#include "storage/checksum.h"
/*
 * The actual code is in storage/checksum_impl.h.  This is done so that
 * external programs can incorporate the checksum code by #include'ing
 * that file from the exported Postgres headers.  (Compare our legacy
 * CRC code in pg_crc.h.)
 * The PG_CHECKSUM_INTERNAL symbol allows core to use hardware-specific
 * coding without affecting external programs.
 */
#define PG_CHECKSUM_INTERNAL
#include "storage/checksum_impl.h"	/* IWYU pragma: keep */


static uint32
pg_checksum_block_fallback(const PGChecksummablePage *page)
{
#include "storage/checksum_block_internal.h"
}

/*
 * AVX2-optimized block checksum algorithm.
 */
#ifdef USE_AVX2_WITH_RUNTIME_CHECK
pg_attribute_target("avx2")
static uint32
pg_checksum_block_avx2(const PGChecksummablePage *page)
{
#include "storage/checksum_block_internal.h"
}

/*
 * Returns true if the CPU and the OS support AVX2.
 *
 * PostgreSQL 17 has no common x86 feature-detection facility (that arrived
 * with port/pg_cpu.h in a later release), so do the checks here:
 *
 * 1. CPUID leaf 1 reports OSXSAVE, i.e. the OS has enabled XGETBV;
 * 2. XCR0 says the OS saves and restores the XMM and YMM state;
 * 3. CPUID leaf 7 (subleaf 0) reports AVX2.
 *
 * If the required CPUID or XGETBV intrinsics are not available, report
 * that AVX2 is unavailable, and the fallback implementation is used.
 */
#ifdef HAVE_XSAVE_INTRINSICS
pg_attribute_target("xsave")
#endif
static bool
avx2_available(void)
{
	unsigned int exx[4] = {0, 0, 0, 0};

	/* 1. Does CPUID say the OS has enabled XSAVE (OSXSAVE)? */
#if defined(HAVE__GET_CPUID)
	if (!__get_cpuid(1, &exx[0], &exx[1], &exx[2], &exx[3]))
		return false;
#elif defined(HAVE__CPUID)
	__cpuid((int *) exx, 1);
#else
	return false;
#endif
	if ((exx[2] & (1 << 27)) == 0)
		return false;

	/* 2. Does XGETBV say the XMM and YMM registers are enabled? */
#ifdef HAVE_XSAVE_INTRINSICS
	if ((_xgetbv(0) & 0x06) != 0x06)
		return false;
#else
	return false;
#endif

	/* 3. Does CPUID say there's support for AVX2? */
	memset(exx, 0, sizeof(exx));
#if defined(HAVE__GET_CPUID_COUNT)
	if (!__get_cpuid_count(7, 0, &exx[0], &exx[1], &exx[2], &exx[3]))
		return false;
#elif defined(HAVE__CPUIDEX)
	__cpuidex((int *) exx, 7, 0);
#else
	return false;
#endif
	return (exx[1] & (1 << 5)) != 0;	/* avx2 */
}
#endif							/* USE_AVX2_WITH_RUNTIME_CHECK */

/*
 * Choose the best available checksum implementation.
 */
static uint32
pg_checksum_choose(const PGChecksummablePage *page)
{
	pg_checksum_block = pg_checksum_block_fallback;

#ifdef USE_AVX2_WITH_RUNTIME_CHECK
	if (avx2_available())
		pg_checksum_block = pg_checksum_block_avx2;
#endif

	return pg_checksum_block(page);
}

static uint32 (*pg_checksum_block) (const PGChecksummablePage *page) = pg_checksum_choose;
