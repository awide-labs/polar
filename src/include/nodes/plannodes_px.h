/*-------------------------------------------------------------------------
 *
 * plannodes_px.h
 *	  definitions for query plan nodes for px
 *
 *
 * Portions Copyright (c) 1996-2018, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/nodes/plannodes_px.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef PLANNODES_PX_H
#define PLANNODES_PX_H

#include "nodes/plannodes.h"
#include "nodes/plannodes_px_types.h"

typedef enum DMLAction
{
	DML_DELETE,
	DML_INSERT
} DMLAction;

/*
 * Serialized form of ParamExternData. This is used when query parameters
 * are serialized, when dispatching a query from QC to PXs.
 */
typedef struct SerializedParamExternData
{
	pg_node_attr(nodetag_number(500), nodetag_only)

	NodeTag		type;

	/* Fields from ParamExternData */
	Datum		value;			/* parameter value */
	bool		isnull;			/* is it NULL? */
	uint16		pflags;			/* flag bits, see above */
	Oid			ptype;			/* parameter's datatype, or 0 */

	/* Extra information about the type */
	int16		plen;
	bool		pbyval;
} SerializedParamExternData;

/*
 * FlowType - kinds of tuple flows in parallelized plans.
 *
 * This enum is a PX extension.
 */
typedef enum FlowType
{
	FLOW_UNDEFINED,				/* used prior to calculation of type of
								 * derived flow */
	FLOW_SINGLETON,				/* flow has single stream */
	FLOW_REPLICATED,			/* flow is replicated across IOPs */
	FLOW_PARTITIONED,			/* flow is partitioned across IOPs */
} FlowType;

/*----------
 * Flow - describes a tuple flow in a parallelized plan
 *
 * This node type is a PX extension.
 *
 * Plan nodes contain a reference to a Flow that characterizes the output
 * tuple flow of the node.
 *----------
 */
typedef struct Flow
{
	pg_node_attr(nodetag_number(501), nodetag_only)

	NodeTag		type;			/* T_Flow */
	FlowType	flotype;		/* Type of flow produced by the plan. */

	/*
	 * If flotype is FLOW_SINGLETON, then this is the segment (-1 for entry)
	 * on which tuples occur.
	 */
	int			worker_idx;		/* Segment index of singleton flow. */
	int			numsegments;
} Flow;


/* GangType enumeration is used in several structures related to PX
 * slice plan support.
 */
typedef enum GangType
{
	GANGTYPE_UNALLOCATED,		/* a root slice executed by the qDisp */
	GANGTYPE_ENTRYDB_READER,	/* a 1-gang with read access to the entry db */
	GANGTYPE_SINGLETON_READER,	/* a 1-gang to read the segment dbs */
	GANGTYPE_PRIMARY_READER,	/* a 1-gang or N-gang to read the segment dbs */
	GANGTYPE_PRIMARY_WRITER		/* the N-gang that can update the segment dbs */
} GangType;

/*
 * PlanSlice represents one query slice, to be executed by a separate gang
 * of executor processes.
 */
typedef struct PlanSlice
{
	pg_node_attr(nodetag_number(502), nodetag_only)

	NodeTag		type;
	int			sliceIndex;
	int			parentIndex;

	GangType	gangType;

	/* # of segments in the gang, for PRIMARY_READER/WRITER slices */
	int			numsegments;
	/* segment to execute on, for SINGLETON_READER slices */
	int			worker_idx;

	/* direct dispatch information, for PRIMARY_READER/WRITER slices */
	DirectDispatchInfo directDispatch;
} PlanSlice;


/*
 * Share type of sharing a node.
 */
typedef enum ShareType
{
	SHARE_NOTSHARED,
	SHARE_MATERIAL,				/* Sharing a material node */
	SHARE_MATERIAL_XSLICE,		/* Sharing a material node, across slice */
	SHARE_SORT,					/* Sharing a sort */
	SHARE_SORT_XSLICE			/* Sharing a sort, across slice */
	/* Other types maybe added later, like sharing a hash */
} ShareType;


/* -------------------------
 *		motion node structs
 * -------------------------
 */
typedef enum MotionType
{
	MOTIONTYPE_GATHER,			/* Send tuples from N senders to one receiver */
	MOTIONTYPE_GATHER_SINGLE,	/* Execute subplan on N nodes, but only send
								 * the tuples from one */
	MOTIONTYPE_HASH,			/* Use hashing to select a worker_idx
								 * destination */
	MOTIONTYPE_BROADCAST,		/* Send tuples from one sender to a fixed set
								 * of worker_idxes */
	MOTIONTYPE_EXPLICIT,		/* Send tuples to the segment explicitly
								 * specified in their segid column */
	MOTIONTYPE_OUTER_QUERY		/* Gather or Broadcast to outer query's slice,
								 * don't know which one yet */
} MotionType;


/* ----------------
 *		index type information
 */
typedef enum LogicalIndexType
{
	INDTYPE_BTREE = 0,
	INDTYPE_BITMAP = 1,
	INDTYPE_GIST = 2,
	INDTYPE_GIN = 3
} LogicalIndexType;

typedef struct LogicalIndexInfo
{
	Oid			logicalIndexOid;	/* OID of the logical index */
	int			nColumns;		/* Number of columns in the index */
	AttrNumber *indexKeys;		/* column numbers of index keys */
	List	   *indPred;		/* predicate if partial index, or NIL */
	List	   *indExprs;		/* index on expressions */
	bool		indIsUnique;	/* unique index */
	LogicalIndexType indType;	/* index type: btree or bitmap */
	Node	   *partCons;		/* concatenated list of check constraints of
								 * each partition on which this index is
								 * defined */
	List	   *defaultLevels;	/* Used to identify a default partition */
} LogicalIndexInfo;

/* ----------------
 * POLAR px: Motion Node
 * ----------------
 */
typedef struct Motion
{
	pg_node_attr(nodetag_number(503))

	Plan		plan;

	MotionType	motionType;
	bool		sendSorted;		/* if true, output should be sorted */
	int			motionID;		/* required by AMS  */
	int			numHashFuncs;

	/* For Hash */
	List	   *hashExprs;		/* list of hash expressions */
	Oid		   *hashFuncs pg_node_attr(array_size(numHashFuncs));

	/* For Explicit */
	AttrNumber	segidColIdx;	/* index of the segid column in the target
								 * list */

	/* The following field is only used when sendSorted == true */
	int			numSortCols;	/* number of sort-key columns */
	AttrNumber *sortColIdx pg_node_attr(array_size(numSortCols));
	Oid		   *sortOperators pg_node_attr(array_size(numSortCols));
	Oid		   *collations pg_node_attr(array_size(numSortCols));
	bool	   *nullsFirst pg_node_attr(array_size(numSortCols));

	/* sender slice info */
	PlanSlice  *senderSliceInfo pg_node_attr(read_write_ignore, read_as(NULL), copy_as_scalar);
} Motion;

/* ----------------
 * POLAR px: AssertOp node
 * ----------------
 */
typedef struct AssertOp
{
	pg_node_attr(nodetag_number(504))

	Plan		plan;
	int			errcode;		/* SQL error code */
	List	   *errmessage;		/* error message */
} AssertOp;

/* ----------------
 * POLAR px: SplitUpdate node
 * ----------------
 */
typedef struct SplitUpdate
{
	pg_node_attr(nodetag_number(505))

	Plan		plan;
	AttrNumber	actionColIdx;	/* index of action column into the target list */
	AttrNumber	tupleoidColIdx; /* index of tuple oid column into the target
								 * list */
	List	   *insertColIdx;	/* list of columns to INSERT into the target
								 * list */
	List	   *deleteColIdx;	/* list of columns to DELETE into the target
								 * list */

} SplitUpdate;

/* ----------------
 * POLAR px: shareinputscan node
 * ----------------
 */
typedef struct ShareInputScan
{
	pg_node_attr(nodetag_number(506))

	Scan		scan;			/* The ShareInput */
	bool		cross_slice;
	int			share_id;

	/*
	 * Slice that produces the tuplestore for this shared scan.
	 *
	 * As a special case, in a plan that has only one slice, this may be left
	 * to -1. The executor node ignores this when there is only one slice.
	 */
	int			producer_slice_id;

	/*
	 * Slice id that this ShareInputScan node runs in. If it's different from
	 * current slice ID, this ShareInputScan is "alien" to the current slice
	 * and doesn't need to be executed at all (in this slice). It is used to
	 * skip IPC in alien nodes.
	 *
	 * Like producer_slice_id, this can be left to -1 if there is only one
	 * slice in the plan tree.
	 */
	int			this_slice_id;

	/* Number of consumer slices participating, not including the producer. */
	int			nconsumers;
} ShareInputScan;

/* ----------------
 * POLAR px: Repeat node
 *   Repeatly output the results of the subplan.
 *
 * The repetition for each result tuple from the subplan is determined
 * by the value from a specified column.
 * ----------------
 */
typedef struct Repeat
{
	pg_node_attr(nodetag_number(507))

	Plan		plan;

	/*
	 * An expression to represent the number of times an input tuple to be
	 * repeatly outputted by this node.
	 *
	 * Currently, this expression should result in an integer.
	 */
	Expr	   *repeatCountExpr;

	/*
	 * The GROUPING value. This is used for grouping extension
	 * distinct-qualified queries. The distinct-qualified plan generated
	 * through dqgroup.c may have a Join Plan node on the top, which can not
	 * properly handle GROUPING values. We let the Repeat node to handle this
	 * case.
	 */
	uint64		grouping;
} Repeat;

/*
 * POLAR px: Sequence node
 *   Execute a list of subplans in the order of left-to-right, and return
 * the results of the last subplan.
 */
typedef struct Sequence
{
	pg_node_attr(nodetag_number(508))

	Plan		plan;
	List	   *subplans;
} Sequence;

/* ----------------
 *	 PartitionSelector node
 *
 *	 PartitionSelector performs partition pruning based on rows seen on
 *	 the "other" side of a join. It performs partition pruning similar to
 *	 run-time partition pruning in an Append node, but it is performed based
 *	 on the rows seen, instead of executor params. The set of surviving
 *	 partitions is made available to the Append node, by storing it in a
 *	 special executor param, identified by 'paramid' field.
 * ----------------
 */
typedef struct PartitionSelector
{
	pg_node_attr(nodetag_number(509))

	Plan		plan;

	struct PartitionPruneInfo *part_prune_info;
	int32		paramid;		/* result is stored here */

} PartitionSelector;


#endif							/* PLANNODES_PX_H */
