# src/test/modules/test_polar_ss_encoding/Makefile

MODULES = test_polar_ss_encoding
PGFILEDESC = "test_polar_ss_encoding - WIN1251 and KOI8U conversions for Shared Server tests"

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_polar_ss_encoding
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
