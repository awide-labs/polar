# src/test/modules/test_polar_ss_memory/Makefile

MODULES = test_polar_ss_memory
PGFILEDESC = "test_polar_ss_memory - test code for Shared Server session memory"

EXTENSION = test_polar_ss_memory
DATA = test_polar_ss_memory--1.0.sql

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_polar_ss_memory
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
