#-------------------------------------------------------------------------
#
# Makefile for src/test/polar_native_pooler
#
# Portions Copyright (c) 1996-2018, PostgreSQL Global Development Group
# Portions Copyright (c) 1994, Regents of the University of California
#
# src/test/polar_native_pooler/Makefile
#
#-------------------------------------------------------------------------

EXTRA_INSTALL=contrib/hstore external/polar_monitor external/faultinjector \
	src/test/modules/test_polar_np_encoding src/test/modules/test_polar_np_memory

subdir = src/test/polar_native_pooler
top_builddir = ../../..
include $(top_builddir)/src/Makefile.global

export with_tcl

check:
	$(prove_check)

installcheck:
	$(prove_installcheck)

clean distclean maintainer-clean:
	rm -rf tmp_check
