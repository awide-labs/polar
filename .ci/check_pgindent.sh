#!/usr/bin/env bash
#
# check_pgindent.sh - Check C or Perl code style compliance using pgindent
# or pgperltidy
#
# This script runs pgindent (CHECK_LANG=C, the default) or pgperltidy
# (CHECK_LANG=Perl) on the codebase and fails if:
# - the formatter reports any errors (e.g., "Failure in ./file.c: Error@...")
# - the formatter makes any changes to the code (detected via git diff)
#
# Files listed in src/tools/pgindent/exclude_file_patterns (C) or
# src/tools/pgindent/perl_exclude_file_patterns (Perl) are skipped.
#
# Usage: [CHECK_LANG=C|Perl] .ci/check_pgindent.sh
#
# Requirements:
# - pg_bsd_indent (C) or perltidy (Perl) must be installed and available
#   in PATH
# - Must be run from the root of the repository
#

set -euo pipefail

# Source common functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.ci/common.sh
source "${SCRIPT_DIR}/common.sh"

# Script directory and repo root
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$REPO_ROOT"

# Fix git directory path when running in a container
# In Docker containers, git might not recognize .git, so we set GIT_DIR
if [ -d ".git" ] && ! git rev-parse --git-dir > /dev/null 2>&1; then
    export GIT_DIR="$REPO_ROOT/.git"
    export GIT_WORK_TREE="$REPO_ROOT"
fi

CHECK_LANG="${CHECK_LANG:-C}"
if [ "$CHECK_LANG" = "C" ]; then
    LINTER="pg_bsd_indent"
    PG_LINTER="pgindent"
    # pgindent checks the pg_bsd_indent version itself.
    REQUIRED_LINTER_VERSION=
elif [ "$CHECK_LANG" = "Perl" ]; then
    LINTER="perltidy"
    PG_LINTER="pgperltidy"
    # Version from src/tools/pgindent/README
    REQUIRED_LINTER_VERSION="20230309"
else
    log_error "Unsupported CHECK_LANG ${CHECK_LANG}, use C or Perl instead"
    exit 1
fi

echo "=== Checking ${CHECK_LANG} code style with ${PG_LINTER} ==="

# Verify the formatter is available
if ! command -v "${LINTER}" &> /dev/null; then
    log_error "Error: ${LINTER} is not installed or not in PATH"
    exit 1
fi

LINTER_VERSION=$("${LINTER}" --version 2>&1 | head -1)
if [ -n "$REQUIRED_LINTER_VERSION" ]; then
    case "$LINTER_VERSION" in
        *"v$REQUIRED_LINTER_VERSION"*)
            ;;
        *)
            log_error "Expected ${LINTER} version v${REQUIRED_LINTER_VERSION}," \
                      "got: ${LINTER_VERSION}"
            exit 1
            ;;
    esac
fi

echo "Using ${LINTER} version: ${LINTER_VERSION}"

# Create a temporary file for capturing stderr
STDERR_FILE=$(mktemp)
trap "rm -f '$STDERR_FILE'" EXIT

# Run the formatter, capturing stderr to check for errors
# pgindent and pgperltidy return 0 even when they make changes or report
# errors
echo "Running ${PG_LINTER}..."
if ! "$REPO_ROOT/src/tools/pgindent/${PG_LINTER}" . 2> "$STDERR_FILE"; then
    log_error "${PG_LINTER} exited with non-zero status"
    cat "$STDERR_FILE"
    exit 1
fi

# Check if the formatter reported any errors
PG_LINTER_ERRORS=0
if [ -s "$STDERR_FILE" ]; then
    # Check for "Failure" messages which indicate errors
    if grep -q "Failure" "$STDERR_FILE"; then
        PG_LINTER_ERRORS=1
        log_error "=== ${PG_LINTER} reported errors ==="
        cat "$STDERR_FILE"
    else
        # Other stderr output (warnings, info) - just display it
        echo "${PG_LINTER} output:"
        cat "$STDERR_FILE"
    fi
fi

# Check if any files were modified
CHANGED_FILES=$(git diff --name-only)
if [ -n "$CHANGED_FILES" ]; then
    log_error "=== ${PG_LINTER} found code style issues ==="
    echo
    echo "The following files need formatting:"
    echo "$CHANGED_FILES"
    echo
    echo "=== Diff of required changes ==="
    echo
    # Show colorized diff
    # Use --color=always to force color output even when not in a terminal
    git diff --color=always
    echo
    log_error "Please run 'src/tools/pgindent/${PG_LINTER}' locally and commit."
    exit 1
fi

# Final status check
if [ "$PG_LINTER_ERRORS" -eq 1 ]; then
    log_error "${PG_LINTER} reported errors (see above)"
    exit 1
fi

log_success "=== ${CHECK_LANG} code style check passed ==="
exit 0
