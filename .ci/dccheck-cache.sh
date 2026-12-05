#!/bin/bash
#
# Caches the result of 100_prepare_consistency_test_cases.pl between ci-full
# runs in the GitHub Actions cache, so the replay tests 101..106 do not wait
# for the preparation:
#
#   dccheck-cache.sh hash
#       print the key suffix that names which preparation this tree produces
#   dccheck-cache.sh unpack <archive>
#       before the tests, when a restored archive should be used
#   dccheck-cache.sh pack <archive>
#       after the tests, when test 100 prepared and passed
#   dccheck-cache.sh decide <matched-key> <restored> <new>
#       tell the workflow whether to save <new> (stdout: save= and content=)
#
# The preparation runs the regression scripts and records the SQLSTATE of
# every block, so it depends on the scripts, the schedules and the dccheck
# code, which make up the cache key, and on the behavior of the server,
# which does not. An Actions cache entry cannot be replaced, so a
# preparation that differs from the restored one is saved under a new key
# (the same inputs, a hash of the archive). The next run restores the
# newest entry for those inputs.
#
# A scheduled run restores the archive for that comparison but does not
# unpack it, so the preparation always runs and a server change is recorded.
# A failed run that did use the restored archive drops that entry, so the
# next run prepares instead of repeating a stale result. dccheck_env is not
# cached: it holds paths of the checkout, and test 100 writes it even when
# it skips itself.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DCCHECK_DIR="${ROOT_DIR}/src/test/polar_consistency"

# Written by test 100 when the preparation passed. Not part of the archive:
# a restored tree must not look like a preparation this job ran.
PASSED_MARKER=dccheck_prepare_passed

# Files of DCCHECK_DIR that make up the preparation.
CACHED_FILES=(sql parallel_schedule polar_check_schedule dccheck_schedule_list)

# Inputs of the preparation, as of HEAD.
KEY_INPUTS=(
  src/test/regress/sql
  src/test/regress/data
  src/test/regress/parallel_schedule
  src/test/regress/polar_check_schedule
  src/test/perl/PolarDB/DCRegression.pm
  src/test/perl/PostgreSQL/Test/Cluster.pm
  src/test/polar_consistency/Makefile
  src/test/polar_consistency/t/100_prepare_consistency_test_cases.pl
  .ci/dccheck-cache.sh
)

# Paths that belong to one checkout. A preparation that contains them cannot
# be reused in another one. The tests run in the build container.
CHECKOUT_PATHS=("${ROOT_DIR}" /home/postgres/polar)

usage() {
  echo "Usage: $0 hash" >&2
  echo "       $0 unpack <archive>" >&2
  echo "       $0 pack <archive>" >&2
  echo "       $0 decide <matched-key> <restored-archive> <new-archive>" >&2
  exit 1
}

log() {
  echo "dccheck cache: $*" >&2
}

hash_inputs() {
  local path rev tmp rc
  tmp="$(mktemp)"
  rc=0
  for path in "${KEY_INPUTS[@]}"; do
    if ! rev="$(git -C "${ROOT_DIR}" rev-parse --verify "HEAD:${path}" 2>/dev/null)"; then
      log "${path} is not in this commit"
      rc=1
      break
    fi
    [ "${rc}" -eq 0 ] || break
    printf '%s %s\n' "${path}" "${rev}" >>"${tmp}"
  done
  if [ "${rc}" -eq 0 ]; then
    rev="$(git hash-object "${tmp}")" || rc=$?
  fi
  rm -f "${tmp}"
  [ "${rc}" -eq 0 ] || return "${rc}"
  printf '%s\n' "${rev:0:16}"
}

# Hash of the archive bytes. pack makes those bytes depend on the file
# contents only, so the same preparation has the same hash.
content_hash() {
  sha256sum "$1" | cut -c1-16
}

unpack() {
  local archive="$1"
  if [ ! -f "${archive}" ]; then
    return 0
  fi
  if [ -e "${DCCHECK_DIR}/dccheck_schedule_list" ]; then
    log "${DCCHECK_DIR}/dccheck_schedule_list exists, not unpacking ${archive}"
    return 0
  fi
  tar -C "${DCCHECK_DIR}" -xzf "${archive}"
  # The tests may run as another user than the one unpacking.
  (cd "${DCCHECK_DIR}" && chmod -R a+rwX "${CACHED_FILES[@]}")
  log "unpacked ${archive}, test 100 will skip the preparation"
}

pack() {
  local archive="$1"
  local path
  if [ ! -e "${DCCHECK_DIR}/${PASSED_MARKER}" ]; then
    log "test 100 did not prepare in this job or failed, nothing to save"
    return 0
  fi
  for path in "${CHECKOUT_PATHS[@]}"; do
    if (cd "${DCCHECK_DIR}" && grep -rqF "${path}" "${CACHED_FILES[@]}"); then
      log "the preparation holds the checkout path ${path}, not saving it"
      return 0
    fi
  done
  mkdir -p "$(dirname "${archive}")"
  # Fixed metadata, so the content hash does not change between identical
  # preparations. Actions cache keys cannot be overwritten.
  tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
    -C "${DCCHECK_DIR}" -czf "${archive}" "${CACHED_FILES[@]}"
  chmod a+rwx "$(dirname "${archive}")"
  chmod a+r "${archive}"
  log "packed ${archive}"
}

write_diff() {
  local old="$1"
  local new="$2"
  local log_file="$3"
  local tmp changed full n
  tmp="$(mktemp -d)"
  mkdir -p "${tmp}/cached" "${tmp}/new"
  tar -C "${tmp}/cached" -xzf "${old}"
  tar -C "${tmp}/new" -xzf "${new}"
  changed="${tmp}/changed"
  diff -rq "${tmp}/cached" "${tmp}/new" >"${changed}" || true
  full="${tmp}/full"
  diff -ru "${tmp}/cached" "${tmp}/new" >"${full}" || true
  n="$(wc -l <"${changed}")"
  n="${n//[[:space:]]/}"
  {
    echo "files differing: ${n}"
    cat "${changed}"
    echo
    head -c 200000 "${full}"
  } >"${log_file}"
  log "the preparation differs from the restored entry" \
    "(${n} files), saving a new one; see ${log_file}"
  sed -n '1,20p' "${changed}" >&2
  rm -rf "${tmp}"
}

# stdout is only the two assignments the workflow appends to GITHUB_OUTPUT.
decide() {
  local matched="$1"
  local old="$2"
  local new="$3"
  local content=""
  local old_content=""
  local diff_log
  diff_log="$(dirname "${new}")/diff.log"
  rm -f "${diff_log}"
  if [ ! -f "${new}" ]; then
    printf 'save=false\ncontent=\n'
    return 0
  fi
  content="$(content_hash "${new}")"
  old_content="${matched##*-}"
  if [ -n "${matched}" ] && [ -f "${old}" ] && [ "${old_content}" = "${content}" ]; then
    log "the preparation matches ${matched}"
    printf 'save=false\ncontent=%s\n' "${content}"
    return 0
  fi
  if [ -n "${matched}" ] && [ -f "${old}" ]; then
    write_diff "${old}" "${new}" "${diff_log}"
  fi
  mkdir -p "$(dirname "${old}")"
  mv -f "${new}" "${old}"
  printf 'save=true\ncontent=%s\n' "${content}"
}

[ $# -ge 1 ] || usage
ACTION="$1"
shift
case "${ACTION}" in
  hash)
    [ $# -eq 0 ] || usage
    hash_inputs
    ;;
  unpack)
    [ $# -eq 1 ] || usage
    unpack "$1"
    ;;
  pack)
    [ $# -eq 1 ] || usage
    pack "$1"
    ;;
  decide)
    [ $# -eq 3 ] || usage
    decide "$1" "$2" "$3"
    ;;
  *)
    usage
    ;;
esac
