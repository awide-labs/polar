#-------------------------------------------------------------------------
#
# Makefile--
#    Makefile for libpq subsystem (backend half of libpq interface)
#
# IDENTIFICATION
#    src/backend/libpq/Makefile
#
#-------------------------------------------------------------------------

subdir = src/backend/libpq
top_builddir = ../../..
include $(top_builddir)/src/Makefile.global

# The postgres backend links the frontend half of libpq, because PX dispatches
# queries to segments over libpq connections.
override CPPFLAGS := -I$(srcdir) -I$(libpq_srcdir) -I$(top_builddir)/src/port -I$(top_srcdir)/src/port $(CPPFLAGS)

# be-fsstubs is here for historical reasons, probably belongs elsewhere

OBJS = \
	auth-sasl.o \
	auth-scram.o \
	auth.o \
	be-fe-helpers.o \
	be-fsstubs.o \
	be-secure-common.o \
	be-secure.o \
	crypt.o \
	hba.o \
	ifaddr.o \
	pqcomm.o \
	pqformat.o \
	pqmq.o \
	pqsignal.o \
	polar_network_stats.o

# PolarPX compiles the frontend half of libpq into the backend, because the
# dispatcher talks to the segments over regular libpq connections.
ifeq ($(enable_polar_px),yes)
OBJS += \
	fe-trace.o \
	fe-protocol3.o \
	fe-connect.o \
	fe-cancel.o \
	fe-auth-scram.o \
	libpq-events.o \
	fe-exec.o \
	pqexpbuffer.o \
	fe-auth.o \
	fe-misc.o \
	fe-secure.o \
	px_fe_alloc_compat.o \
	$(filter getpeereid.o, $(LIBOBJS))

# The backend links against libpgcommon_srv.a, which only exports the
# "xxx_private" names of the encoding lookup functions.
fe-connect.o fe-exec.o fe-misc.o fe-cancel.o: CPPFLAGS += -DUSE_PRIVATE_ENCODING_FUNCS

# fe-auth-scram.c frees the results of pg_saslprep() and scram_build_secret()
# with free(), as the frontend halves of src/common allocate with malloc.  In
# this binary those names resolve to the server copies from libpgcommon_srv.a,
# which palloc(), so route the calls through the malloc'ing wrappers in
# px_fe_alloc_compat.c.
fe-auth-scram.o: CPPFLAGS += -Dpg_saslprep=px_fe_saslprep -Dscram_build_secret=px_fe_scram_build_secret
endif

ifeq ($(with_ssl),openssl)
OBJS += be-secure-openssl.o

ifeq ($(enable_polar_px),yes)
OBJS += polar_px_auth_tls.o
OBJS += fe-secure-common.o \
		fe-secure-openssl.o
endif
endif

ifeq ($(with_gssapi),yes)
OBJS += be-gssapi-common.o be-secure-gssapi.o

ifeq ($(enable_polar_px),yes)
OBJS += fe-gssapi-common.o fe-secure-gssapi.o

# The backend now links both halves of the GSSAPI code.  The frontend
# pg_GSS_error() takes a PGconn and fills its error buffer, the backend one
# reports via ereport; sharing a name would make the link fail with a
# duplicate symbol, so rename the frontend variant in the objects that call
# it.
fe-gssapi-common.o fe-secure-gssapi.o fe-auth.o: CPPFLAGS += -Dpg_GSS_error=px_fe_GSS_error
endif
endif

ifeq ($(enable_polar_px),yes)
fe-trace.c fe-protocol3.c fe-connect.c fe-cancel.c fe-auth-scram.c libpq-events.c fe-exec.c pqexpbuffer.c fe-auth.c fe-misc.c fe-secure.c fe-secure-common.c fe-secure-openssl.c fe-gssapi-common.c fe-secure-gssapi.c: % : $(top_srcdir)/src/interfaces/libpq/%
	rm -f $@ && $(LN_S) $< .

getpeereid.c: % : $(top_srcdir)/src/port/%
	rm -f $@ && $(LN_S) $< .

fe-connect.o: fe-connect.c $(top_builddir)/src/port/pg_config_paths.h
fe-misc.o: fe-misc.c $(top_builddir)/src/port/pg_config_paths.h

$(top_builddir)/src/port/pg_config_paths.h:
	$(MAKE) -C $(top_builddir)/src/port pg_config_paths.h

clean distclean: clean-symlinks

clean-symlinks:
	rm -f fe-trace.c fe-protocol3.c fe-connect.c fe-cancel.c fe-auth-scram.c libpq-events.c fe-exec.c pqexpbuffer.c fe-auth.c fe-misc.c fe-secure.c fe-secure-common.c fe-secure-openssl.c fe-gssapi-common.c fe-secure-gssapi.c getpeereid.c
endif

include $(top_srcdir)/src/backend/common.mk
