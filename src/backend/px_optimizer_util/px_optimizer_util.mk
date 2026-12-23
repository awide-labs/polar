override CPPFLAGS := -I$(top_srcdir)/src/backend/px_optimizer/libgpos/include $(CPPFLAGS)
override CPPFLAGS := -I$(top_srcdir)/src/backend/px_optimizer/libgpopt/include $(CPPFLAGS)
override CPPFLAGS := -I$(top_srcdir)/src/backend/px_optimizer/libnaucrates/include $(CPPFLAGS)
override CPPFLAGS := -I$(top_srcdir)/src/backend/px_optimizer/libgpdbcost/include $(CPPFLAGS)
override CPPFLAGS := -std=c++11 -fno-omit-frame-pointer $(CPPFLAGS)
# Makefile.global only appends COPT (e.g. -Werror from CI) to CFLAGS and
# LDFLAGS, so append it to CXXFLAGS here as well, in the same position, to
# keep the C++ code under the same warning policy.
override CXXFLAGS := -std=c++11 -fno-omit-frame-pointer $(CXXFLAGS) $(COPT)
