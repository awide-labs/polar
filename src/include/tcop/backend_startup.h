/*-------------------------------------------------------------------------
 *
 * backend_startup.h
 *	  prototypes for backend_startup.c.
 *
 *
 * Portions Copyright (c) 1996-2024, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/tcop/backend_startup.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef BACKEND_STARTUP_H
#define BACKEND_STARTUP_H

/*
 * CAC_state is passed from postmaster to the backend process, to indicate
 * whether the connection should be accepted, or if the process should just
 * send an error to the client and close the connection.  Note that the
 * connection can fail for various reasons even if postmaster passed CAC_OK.
 */
typedef enum CAC_state
{
	CAC_OK,
	CAC_STARTUP,
	CAC_SHUTDOWN,
	CAC_RECOVERY,
	CAC_NOTCONSISTENT,
	CAC_TOOMANY,
} CAC_state;

/* Information passed from postmaster to backend process in 'startup_data' */
typedef struct BackendStartupData
{
	CAC_state	canAcceptConnections;

	/*
	 * Native Pooler: a connection passed by a dispatcher comes with the
	 * startup packet the dispatcher has already read.
	 */
	int			polar_dispatcher_id;	/* -1 if not from a dispatcher */
	bool		polar_pooled;	/* launched for the dispatcher's pool */
	int32		polar_startup_len;	/* length of polar_startup_packet */
	char		polar_startup_packet[FLEXIBLE_ARRAY_MEMBER];
} BackendStartupData;

extern void BackendMain(char *startup_data, size_t startup_data_len) pg_attribute_noreturn();

/* POLAR: Native Pooler */
extern PGDLLIMPORT bool polar_np_pooled_backend;

extern int	polar_parse_startup_packet(struct Port *port, MemoryContext memctx,
									   char *buf, int len, bool ssl_done,
									   bool gss_done);

/* POLAR end */

#endif							/* BACKEND_STARTUP_H */
