/*-------------------------------------------------------------------------
 *
 * px_fe_alloc_compat.c
 *	  Allocation-compatible wrappers for the src/common functions that the
 *	  frontend libpq code calls out to.
 *
 * The frontend libpq sources compiled into the backend (see the Makefile)
 * are written against the frontend contract of src/common: they expect the
 * values handed back by functions such as pg_saslprep() and
 * scram_build_secret() to be malloc'd, and release them with free().  The
 * backend links libpgcommon_srv.a, though, whose copies of those functions
 * are compiled without FRONTEND and therefore palloc() their results.  Freeing
 * palloc'd memory with free() corrupts the libc heap and aborts the backend.
 *
 * These wrappers call the server-side implementation and hand the frontend
 * code an independent malloc'd copy, so that both halves use their own
 * allocator.  The Makefile redirects the references from fe-auth-scram.o to
 * the px_* names below.
 *
 * IDENTIFICATION
 *	  src/backend/libpq/px_fe_alloc_compat.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "common/saslprep.h"
#include "common/scram-common.h"

pg_saslprep_rc px_fe_saslprep(const char *input, char **output);
char	   *px_fe_scram_build_secret(pg_cryptohash_type hash_type,
									 int key_length,
									 const char *salt, int saltlen,
									 int iterations, const char *password,
									 const char **errstr);

/*
 * Frontend flavour of pg_saslprep(): the result is malloc'd, so that
 * scram_free() in fe-auth-scram.c can release it with free().
 */
pg_saslprep_rc
px_fe_saslprep(const char *input, char **output)
{
	char	   *result;
	char	   *copy;
	pg_saslprep_rc rc;

	rc = pg_saslprep(input, &result);
	if (rc != SASLPREP_SUCCESS)
		return rc;

	copy = strdup(result);
	pfree(result);

	if (copy == NULL)
		return SASLPREP_OOM;

	*output = copy;
	return SASLPREP_SUCCESS;
}

/*
 * Frontend flavour of scram_build_secret(): same reasoning as above, the
 * caller of pg_fe_scram_build_secret() releases the secret with free().
 */
char *
px_fe_scram_build_secret(pg_cryptohash_type hash_type, int key_length,
						 const char *salt, int saltlen, int iterations,
						 const char *password, const char **errstr)
{
	char	   *result;
	char	   *copy;

	result = scram_build_secret(hash_type, key_length, salt, saltlen,
								iterations, password, errstr);
	if (result == NULL)
		return NULL;

	copy = strdup(result);
	pfree(result);

	if (copy == NULL)
	{
		*errstr = _("out of memory");
		return NULL;
	}

	return copy;
}
