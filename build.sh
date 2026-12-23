#!/bin/bash

# build.sh
#	  Build and setup PolarDB demo cluster
#
# Copyright (c) 2024, Alibaba Group Holding Limited
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# IDENTIFICATION
#	  build.sh

#------------------------------------------------------------------------------
# 0.Logging and Error handling
#------------------------------------------------------------------------------
IC="" WC="" EC="" DC="" NC=""
COLORS=$(tput colors 2> /dev/null)
if [ $? = 0 ] && [ $COLORS -gt 2 ]; then
  IC='\033[0;32m' WC='\033[1;35m' EC='\033[1;31m' DC='\033[0;34m' NC='\033[0m'
fi
function info()  { echo -e ${IC}${@}${NC}; }
function warn()  { echo -e ${WC}${@}${NC}; }
function error() { echo -e ${EC}${@}${NC}; }
function debug() { echo -e ${DC}${@}${NC}; }

set -euo pipefail

#------------------------------------------------------------------------------
# 1.Functions
#------------------------------------------------------------------------------
function usage() {
cat <<EOF
build.sh is a script to compile and initialize PolarDB demo cluster.

Usage:
    --prefix=<prefix for PolarDB installation>
    --port=<port to run PolarDB on>, specifies which port to run PolarDB on
    --debug=[on|off], specifies whether to compile PolarDB with debug mode (affecting compiler flags)
    -m --minimal compile with minimal extention set
    --jobs=<jobs number for compile>, specifies CPU cores number for compiling
    --quiet=[on|off], configure with quiet mode or not, default on. more info for debug if off
    --pfsd=[on|off], build with PolarFS (--with-pfsd), default on. needs PolarFS installed in /usr/local/polarstore
    --clean, stop and clean existing cluster
    --nc,--nocompile, prevents recompile PolarDB
    --ni,--noinit, prevents init PolarDB cluster
    --noinstall, prevents installation of PolarDB binaries
    --ws,--withstandby init the database with standby
    --wr,--withreplica init the database with replica
    --ec,--extra-configure=<configure flag>, pass extra flag to configure
    --ei,--extra-initdb=<initdb flag>, pass extra flag to initdb
    --tde, TDE enable

  Please lookup the following secion to find the default values for above options.

  Typical command patterns to kick off this script:
  1) To just cleanup, re-compile, re-init PolarDB, -m is recommanded:
    build.sh -m
  2) To run with specific port, standby and replica
    build.sh --port=5432 --ws=1 --wr=1
EOF
  exit 0
}

function random_unused_port() {
  read LOWERPORT UPPERPORT < /proc/sys/net/ipv4/ip_local_port_range
  while true; do
    local port=`shuf -i $LOWERPORT-$UPPERPORT -n 1`
    ss -lpn | grep -q ":$port " || break
  done
  echo $port
}

function compile() {
  configure_flag+=" --prefix=$base_dir --with-pgport=$port ${extra_configure_flag-}"
  info "Begin configure, flags: $configure_flag"
  ./configure $configure_flag
  if [[ $install == "on" ]]; then
    info "Compiling and installing PolarDB, flags: $make_flag"
    make install-world-bin $make_flag
  else
    info "Compiling PolarDB, flags: $make_flag"
    make world-bin $make_flag
  fi
}

function init_primary() {
  primary_dir=$1
  data_dir=$2
  port=$3

  initdb_flag+=" -D $primary_dir ${extra_initdb_flag-}"
  info "Begin initdb, flags: $initdb_flag"
  eval "$base_dir/bin/initdb $initdb_flag"
  cat src/backend/utils/misc/polardb.conf.sample >> $primary_dir/postgresql.conf
  echo "port = $port" >> $primary_dir/postgresql.conf
  echo "polar_datadir = 'file-dio://$data_dir'" >> $primary_dir/postgresql.conf
  echo "host all all 0.0.0.0/0 md5" >> $primary_dir/pg_hba.conf
  mkdir -p $data_dir
  $base_dir/bin/polar-initdb.sh $primary_dir/ $data_dir/ primary localfs
  $base_dir/bin/pg_ctl -D $primary_dir start -c -o --cluster-name="${cluster_name-}primary"
  connstr+="psql -h127.0.0.1 -p$port postgres #primary\n"
}

function init_follower() {
  local follower_name_prefix=$1
  local follower_type=$2
  local follower_num=$3
  local follower_dir_prefix=$4
  local primary_port=$5

  for i in `seq 1 $follower_num`; do
    follower_name=$follower_name_prefix$i
    follower_dir=$follower_dir_prefix$i
    follower_port=$(random_unused_port)
    if [[ $follower_type == "standby" ]]; then
      local follower_datadir_prefix=$6
      $base_dir/bin/pg_basebackup -h127.0.0.1 -p$primary_port -D$follower_dir --polardata=$follower_datadir_prefix$i -X stream -v
      echo "polar_datadir = 'file-dio://$follower_datadir_prefix$i'" >> $follower_dir/postgresql.conf
    else
    local primary_dir=$6
    local data_dir=$7
      mkdir -m 700 -p $follower_dir
      $base_dir/bin/polar-initdb.sh $follower_dir/ $pg_data_dir/ replica localfs
      cp $pg_primary_dir/*.conf $follower_dir/
    fi
    $base_dir/bin/psql -h127.0.0.1 -p$port postgres -c "SELECT pg_create_physical_replication_slot('$follower_name')"
    echo "port = $follower_port" >> $follower_dir/postgresql.conf
    echo "primary_conninfo = 'host=127.0.0.1 port=$port dbname=postgres application_name=$follower_name'" >> $follower_dir/postgresql.conf
    echo "primary_slot_name = $follower_name" >> $follower_dir/postgresql.conf
    touch $follower_dir/$follower_type.signal
    $base_dir/bin/pg_ctl -D $follower_dir start -c -o --cluster-name="${cluster_name-}$follower_name"
    connstr+="psql -h127.0.0.1 -p$follower_port postgres #$follower_name\n"

    if [[ $follower_type == "standby" && $replica_num > 0 ]]; then
      init_follower ${follower_name}_replica replica $replica_num ${follower_dir}_replica $follower_port $follower_dir $follower_datadir_prefix$i
    fi
  done
}

function init_cluster() {
  local primary_dir=$1
  local primary_data_dir=$2
  local primary_port=$3
  local standby_dir_prefix=$4
  local standby_data_dir_prefix=$5
  local replica_dir_prefix=$6

  init_primary $primary_dir $primary_data_dir $primary_port
  init_follower standby standby $standby_num $standby_dir_prefix $primary_port $standby_data_dir_prefix
  init_follower replica replica $replica_num $replica_dir_prefix $primary_port $primary_dir $primary_data_dir
}

#------------------------------------------------------------------------------
# 2.Options
#------------------------------------------------------------------------------
# 2.1 db options
prefix=$HOME
port=$(random_unused_port)

# 2.2 complie options
debug=on
minimal=off
pfsd=on
compiler_flag="-g -Wall -fno-omit-frame-pointer"
lto_flag=""
# disable origin rpath config because of our own rpath config in LDFLAGS
configure_flag="--enable-depend --with-uuid=e2fs --disable-rpath --with-segsize=128 --enable-polar-px"
make_flag=""
initdb_flag="-k -A trust"
jobs=`getconf _NPROCESSORS_ONLN`
quiet=on
linux_dist=$(awk -F= '/^ID=/{id=$2} /^VERSION_ID=/{vid=$2} END{print id vid}' /etc/os-release | tr -d '" ')

# 2.3 other options
clean=off
init=on
install=on
compile=on
replica_num=0
standby_num=0

#------------------------------------------------------------------------------
# 3.Process Script Options
#------------------------------------------------------------------------------
# 3.1 parse args
for arg do
  val=`echo "$arg" | sed -e 's;^--[^=]*=;;'`
  case "$arg" in
    --prefix=*)                 eval prefix="$val";
                                cluster_name="$(basename $prefix)_" ;;
    --port=*)                   port="$val" ;;
    -h|--help)                  usage ;;
    --clean)                    clean=on ;;
    --nc|--nocompile)           compile=off ;;
    --ni|--noinit)              init=off ;;
    --noinstall)                install=off ;;
    --debug=*)                  debug="$val" ;;
    --jobs=*)                   jobs="$val" ;;
    --quiet=*)                  quiet="$val" ;;
    --pfsd=*)                   pfsd="$val" ;;
    -m|--minimal)               minimal=on ;;
    --ws=*|--withstandby=*)     standby_num="$val" ;;
    --wr=*|--withreplica=*)     replica_num="$val" ;;
    --ec=*|--extra-configure=*) extra_configure_flag="$val" ;;
    --ei=*|--extra-initdb=*)    extra_initdb_flag="$val" ;;
    --tde)                      initdb_flag+=" -C 'echo \"asdfasdf\"' -e aes-256" ;;
    *)                          error "build.sh: invalid option $arg";
                                error "Try \"./build.sh --help\" for more information.";
                                exit 1 ;;
  esac
done

if [[ $install == "off" ]]; then
  info "--noinstall implies --noinit, will not initialize a cluster"
  init=off
fi

# 3.2 compiler and configure flags setting
make_flag="-j$jobs"
if [[ $debug == "on" ]]; then
  compiler_flag+=" -O0 -fstack-protector-strong --param=ssp-buffer-size=4"
  configure_flag+=" --enable-debug --enable-cassert --enable-tap-tests --enable-injection-points --enable-fault-injector"
else
  compiler_flag+=" -O2"
  # the CPU baseline of the x86-64 release packages; -ffp-contract=off keeps
  # floating-point results the same as in the generic build
  if [[ $(uname -m) == "x86_64" ]]; then
    compiler_flag+=" -march=x86-64-v3 -mtune=haswell -ffp-contract=off"
  fi
  cc_cmd=${CC:-gcc}
  if [[ $($cc_cmd -dM -E - </dev/null 2>/dev/null) != *__clang__* &&
        $($cc_cmd -dumpversion 2>/dev/null | cut -d. -f1) -ge 11 ]]; then
    lto_flag="-flto=auto -ffat-lto-objects"
  fi
fi

configure_flag+=" --with-linux-dist=$linux_dist"

if [[ $pfsd == "on" ]]; then
  configure_flag+=" --with-pfsd"
  if [[ $compile == "on" ]] && [[ ! -f /usr/local/polarstore/pfsd/lib/libpfsd.a ]]; then
    error "build.sh: PolarFS is not installed in /usr/local/polarstore."
    error "Install PolarFS, or build without it with --pfsd=off."
    exit 1
  fi
fi

# Compile PolarDB in minimal mode, this will discard some strange dependencies
# and make it much more convenient to develop
if [[ $minimal == "on" ]]; then
  configure_flag+=" --enable-minimal"
else
  configure_flag+=" --with-openssl --enable-nls --with-libxml --with-libxslt --with-icu --with-pam --with-gssapi --with-ldap --with-perl --with-python --with-tcl --with-llvm --with-lz4 --with-zstd"
  configure_flag+=" --with-tde --with-libunwind"
fi

# configure and make with quiet mode
if [[ $quiet == "on" ]]; then
  configure_flag+=" -q"
  make_flag+=" -s"
fi

# 3.3 setup envs, do it in the end of Process Script Options
base_dir=$prefix/tmp_polardb_pg_17_base
pg_primary_dir=$prefix/tmp_polardb_pg_17_primary
pg_data_dir=$prefix/tmp_polardb_pg_17_data
pg_standby_dir_prefix=$prefix/tmp_polardb_pg_17_standby
pg_standby_data_dir_prefix=$prefix/tmp_polardb_pg_17_data_standby
pg_replica_dir_prefix=$prefix/tmp_polardb_pg_17_replica

export PG_COLOR=auto
export LANG=en_US.UTF-8
export LANGUAGE=en_US.UTF-8
export LC_ALL=en_US.UTF-8
export CFLAGS="$compiler_flag${lto_flag:+ $lto_flag} ${CFLAGS-}"
export CXXFLAGS="$compiler_flag${lto_flag:+ $lto_flag} ${CXXFLAGS-}"
export LDFLAGS="-Wl,-rpath,'\$\$ORIGIN/../lib:$base_dir/lib',--build-id=sha1${lto_flag:+ $lto_flag} ${LDFLAGS-}"
if [[ -n $lto_flag ]] && command -v gcc-ar >/dev/null 2>&1; then
  export AR=gcc-ar RANLIB=gcc-ranlib NM=gcc-nm
fi
export PATH=$base_dir/bin:${PATH-}
if [[ "${COPT-}" != *-Wno-error* ]]; then
  export COPT="-Werror ${COPT-}"
fi

# For now, we have prepared all the options and envs, let's do the actual job.

#------------------------------------------------------------------------------
# 4.Cleanup
#------------------------------------------------------------------------------
if [[ $init == "on" ]] || [[ $clean == "on" ]]; then
  info "Begin stop and clean existing cluster, may raising errors, ignore them"
  for dir in $pg_primary_dir $pg_standby_dir_prefix* $pg_replica_dir_prefix*; do
    ([[ -d $dir ]] && $base_dir/bin/pg_ctl -D $dir stop -mi) || true
  done
  rm -rf $pg_primary_dir $pg_data_dir $pg_standby_dir_prefix* $pg_standby_data_dir_prefix* $pg_replica_dir_prefix*
  ipcrm -a || echo "WARN: ipcrm -a failed (IPC owned by another user?)"
fi

if [[ $compile == "on" ]] || [[ $clean == "on" ]]; then
  info "Begin clean existing installation, may raising errors, ignore them"
  make $make_flag maintainer-clean || true
  rm -rf $base_dir
fi

#------------------------------------------------------------------------------
# 5.Configure, Compile and Install
#------------------------------------------------------------------------------
if [[ $compile == "on" ]]; then
  compile
else
  warn "Skip compile and install PolarDB"
fi

#------------------------------------------------------------------------------
# 6.Init and Start DB
#------------------------------------------------------------------------------
if [[ $init == "on" ]]; then
  info "Begin init PolarDB cluster"
else
  warn "Skip init PolarDB cluster"
  exit 0
fi

# 6.1 Init and start PolarDB
init_cluster $pg_primary_dir $pg_data_dir $port $pg_standby_dir_prefix $pg_standby_data_dir_prefix $pg_replica_dir_prefix
echo "PGPORT=$port" >> src/Makefile.precheck

warn "Following command can be used to connect to PolarDB:"
info "export PATH=$base_dir/bin:\$PATH"
info $connstr
