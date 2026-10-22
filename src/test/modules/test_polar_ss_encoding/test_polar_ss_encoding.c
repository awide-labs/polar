/*-------------------------------------------------------------------------
 *
 * test_polar_ss_encoding.c
 *	  Conversions between WIN1251 and KOI8U for the Shared Server tests.
 *
 * PostgreSQL has no conversion for this pair, so a test can create one, set
 * a client encoding that needs it, and drop it again.  The tables are built
 * from the built-in conversions to and from UTF8.
 *
 * IDENTIFICATION
 *	  src/test/modules/test_polar_ss_encoding/test_polar_ss_encoding.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "fmgr.h"
#include "mb/pg_wchar.h"

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(win1251_to_koi8u);
PG_FUNCTION_INFO_V1(koi8u_to_win1251);
PG_FUNCTION_INFO_V1(win1251_to_koi8u_marked);

/* Upper halves, as local2local() takes them; 0 is a character dst lacks. */
static unsigned char win1251_koi8u[128];
static unsigned char koi8u_win1251[128];
static bool tables_built = false;

static void
build_table(unsigned char *tab, int src, PGFunction to_utf8,
			int dst, PGFunction from_utf8)
{
	for (int i = 0; i < 128; i++)
	{
		unsigned char in[2] = {HIGHBIT + i, '\0'};
		unsigned char utf8[MAX_CONVERSION_GROWTH + 1];
		unsigned char out[MAX_CONVERSION_GROWTH + 1];
		int			len;

		tab[i] = 0;
		if (DatumGetInt32(DirectFunctionCall6(to_utf8,
											  Int32GetDatum(src),
											  Int32GetDatum(PG_UTF8),
											  CStringGetDatum((char *) in),
											  CStringGetDatum((char *) utf8),
											  Int32GetDatum(1),
											  BoolGetDatum(true))) != 1)
			continue;

		len = strlen((char *) utf8);
		if (DatumGetInt32(DirectFunctionCall6(from_utf8,
											  Int32GetDatum(PG_UTF8),
											  Int32GetDatum(dst),
											  CStringGetDatum((char *) utf8),
											  CStringGetDatum((char *) out),
											  Int32GetDatum(len),
											  BoolGetDatum(true))) == len)
			tab[i] = out[0];
	}
}

static void
build_tables(void)
{
	PGFunction	win_to_utf8;
	PGFunction	utf8_to_win;
	PGFunction	koi8u_to_utf8;
	PGFunction	utf8_to_koi8u;

	if (tables_built)
		return;

	win_to_utf8 = (PGFunction)
		load_external_function("$libdir/utf8_and_win", "win_to_utf8",
							   true, NULL);
	utf8_to_win = (PGFunction)
		load_external_function("$libdir/utf8_and_win", "utf8_to_win",
							   true, NULL);
	koi8u_to_utf8 = (PGFunction)
		load_external_function("$libdir/utf8_and_cyrillic", "koi8u_to_utf8",
							   true, NULL);
	utf8_to_koi8u = (PGFunction)
		load_external_function("$libdir/utf8_and_cyrillic", "utf8_to_koi8u",
							   true, NULL);

	build_table(win1251_koi8u, PG_WIN1251, win_to_utf8, PG_KOI8U, utf8_to_koi8u);
	build_table(koi8u_win1251, PG_KOI8U, koi8u_to_utf8, PG_WIN1251, utf8_to_win);
	tables_built = true;
}

Datum
win1251_to_koi8u(PG_FUNCTION_ARGS)
{
	unsigned char *src = (unsigned char *) PG_GETARG_CSTRING(2);
	unsigned char *dest = (unsigned char *) PG_GETARG_CSTRING(3);
	int			len = PG_GETARG_INT32(4);
	bool		noError = PG_GETARG_BOOL(5);

	CHECK_ENCODING_CONVERSION_ARGS(PG_WIN1251, PG_KOI8U);
	build_tables();

	PG_RETURN_INT32(local2local(src, dest, len, PG_WIN1251, PG_KOI8U,
								win1251_koi8u, noError));
}

Datum
koi8u_to_win1251(PG_FUNCTION_ARGS)
{
	unsigned char *src = (unsigned char *) PG_GETARG_CSTRING(2);
	unsigned char *dest = (unsigned char *) PG_GETARG_CSTRING(3);
	int			len = PG_GETARG_INT32(4);
	bool		noError = PG_GETARG_BOOL(5);

	CHECK_ENCODING_CONVERSION_ARGS(PG_KOI8U, PG_WIN1251);
	build_tables();

	PG_RETURN_INT32(local2local(src, dest, len, PG_KOI8U, PG_WIN1251,
								koi8u_win1251, noError));
}

/*
 * As win1251_to_koi8u(), then capital A (0xE1 in KOI8U) becomes ASCII 'A',
 * so that a test can tell which conversion a backend used.
 */
Datum
win1251_to_koi8u_marked(PG_FUNCTION_ARGS)
{
	unsigned char *dest = (unsigned char *) PG_GETARG_CSTRING(3);
	int			len = PG_GETARG_INT32(4);
	Datum		converted = win1251_to_koi8u(fcinfo);

	for (int i = 0; i < len; i++)
		if (dest[i] == 0xE1)
			dest[i] = 'A';
	PG_RETURN_DATUM(converted);
}
