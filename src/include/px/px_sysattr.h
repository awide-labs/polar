/*-------------------------------------------------------------------------
 *
 * px_sysattr.h
 *	  Synthetic system attributes used by the PolarPX planner metadata.
 *
 * PolarPX describes two system columns on top of the ones that the core
 * server exposes, so that the DXL metadata exchanged between the query
 * coordinator and the PX workers can carry the worker identity and the
 * root tuple id of a row.
 *
 * They deliberately do not live in access/sysattr.h: the core server keeps
 * FirstLowInvalidHeapAttributeNumber = -7 because that offset is baked into
 * on-disk column bitmaps (pg_rewrite, prosqlbody, pg_policy), so shifting it
 * for PX would change how the server reads already stored data.
 *
 *
 * IDENTIFICATION
 *	    src/include/px/px_sysattr.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef PX_SYSATTR_H
#define PX_SYSATTR_H

#include "access/sysattr.h"

/* _px_worker_id: the id of the worker that produced the row */
#define PxWorkerIdAttributeNumber			(-7)

/* _root_ctid: the tuple id in the root partition */
#define RootSelfItemPointerAttributeNumber	(-8)

/*
 * Lower bound for the attribute numbers above.  The core
 * FirstLowInvalidHeapAttributeNumber stops at -7 and therefore cannot be
 * used to range-check them.
 */
#define PxFirstLowInvalidHeapAttributeNumber	(-9)

#endif							/* PX_SYSATTR_H */
