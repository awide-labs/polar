# src/test/modules/test_polar_np_memory/Makefile

MODULES = test_polar_np_memory
PGFILEDESC = "test_polar_np_memory - test code for Native Pooler session memory"

EXTENSION = test_polar_np_memory
DATA = test_polar_np_memory--1.0.sql

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_polar_np_memory
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
