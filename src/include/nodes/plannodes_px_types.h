/*-------------------------------------------------------------------------
 *
 * plannodes_px_types.h
 *	  definitions for PX-specific types used by common plan nodes
 *
 * IDENTIFICATION
 *	  src/include/nodes/plannodes_px_types.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef PLANNODES_PX_TYPES_H
#define PLANNODES_PX_TYPES_H

#include "nodes/pg_list.h"

typedef struct DirectDispatchInfo
{
	/**
	 * if true then this Slice requires an n-gang but the gang can be targeted to
	 *   fewer segments than the entire cluster.
	 *
	 * When true, directDispatchContentId and directDispathCount will combine to indicate
	 *    the content ids that need segments.
	 */
	bool		isDirectDispatch;
	List	   *contentIds;

	/* only used while planning, in createplan.c */
	bool		haveProcessedAnyCalculations;
} DirectDispatchInfo;

typedef enum PlanGenerator
{
	PLANGEN_PG = 0,				/* plan produced by the planner */
	PLANGEN_PX,					/* plan produced by the optimizer */
} PlanGenerator;

#endif							/* PLANNODES_PX_TYPES_H */
