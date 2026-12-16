#-------------------------------------------------------------------------
#
# Makefile--
#    Makefile for utils/misc
#
# IDENTIFICATION
#    src/backend/utils/misc/Makefile
#
#-------------------------------------------------------------------------

subdir = src/backend/utils/misc
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global

override CPPFLAGS := -I. -I$(srcdir) $(CPPFLAGS)

OBJS = \
	conffiles.o \
	guc.o \
	guc-file.o \
	guc_funcs.o \
	guc_tables.o \
	help_config.o \
	injection_point.o \
	pg_config.o \
	pg_controldata.o \
	pg_rusage.o \
	polar_feature_utilization.o \
	ps_status.o \
	queryenvironment.o \
	rls.o \
	sampling.o \
	superuser.o \
	timeout.o \
	tzparser.o 

ifeq ($(enable_fault_injector),yes)
OBJS += faultinjector.o 
endif

# PolarPX reads its settings from its own table in guc_px.c.
ifeq ($(enable_polar_px),yes)
OBJS += guc_px.o
guc_px.o: $(top_srcdir)/src/include/utils/px_sync_guc_name.h $(top_srcdir)/src/include/utils/px_unsync_guc_name.h
endif

# This location might depend on the installation directories. Therefore
# we can't substitute it into pg_config.h.
ifdef krb_srvtab
override CPPFLAGS += -DPG_KRB_SRVTAB='"$(krb_srvtab)"'
endif

include $(top_srcdir)/src/backend/common.mk

clean:
	rm -f guc-file.c
