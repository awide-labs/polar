#!/usr/bin/env bash
#
# check_pgindent_excludes.sh - Warn if exclude_file_patterns or
# perl_exclude_file_patterns is modified
#
# This script checks if the PR modifies the exclude file of pgindent (C) or
# pgperltidy (Perl) and posts a warning if so. This helps reviewers pay
# attention to changes that exclude files from code style checks.
#
# Usage: .ci/check_pgindent_excludes.sh LANG BASE_REF [CURRENT_REF]
#
# Arguments:
#   LANG: C or Perl (required)
#   BASE_REF: Base commit/ref to compare against (required)
#   CURRENT_REF: Current commit/ref (optional, defaults to HEAD)
#

set -euo pipefail

# Source common functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.ci/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    echo "Usage: $0 LANG BASE_REF [CURRENT_REF]"
}

main() {
    local lang="${1:-}"
    local base_ref="${2:-}"
    local current_ref="${3:-HEAD}"
    local excludes_file linter

    case "${lang}" in
        C)
            excludes_file="src/tools/pgindent/exclude_file_patterns"
            linter="pgindent"
            ;;
        Perl)
            excludes_file="src/tools/pgindent/perl_exclude_file_patterns"
            linter="pgperltidy"
            ;;
        *)
            log_error "Error: LANG must be C or Perl"
            usage
            exit 1
            ;;
    esac

    if [ -z "${base_ref}" ]; then
        log_error "Error: BASE_REF is required"
        usage
        exit 1
    fi

    echo "Checking for changes to ${excludes_file}..."
    echo "Base ref: ${base_ref}"
    echo "Current ref: ${current_ref}"

    # Check if the file was modified in this PR. Diff from the merge base
    # (three dots): with two dots, changes that landed on the base branch
    # after the PR forked show up as reverted by the PR.
    if git diff --name-only "${base_ref}...${current_ref}" | grep -q "^${excludes_file}$"; then
        # Build warning message with details
        local warning_msg="**${excludes_file##*/} was modified**"
        warning_msg+=$'\n\n'
        warning_msg+="This PR modifies \`${excludes_file}\`, which excludes "
        warning_msg+="files from ${linter} checks."
        warning_msg+=$'\n\n'
        warning_msg+="**Please verify that:**"$'\n'
        warning_msg+="- The excluded files are appropriate (e.g. imported code, generated files)"$'\n'
        warning_msg+="- The exclusions are necessary to avoid merge conflicts or false failures"$'\n'
        warning_msg+=$'\n'
        warning_msg+="**Changes:**"$'\n'
        warning_msg+="\`\`\`diff"$'\n'
        warning_msg+="$(git diff "${base_ref}...${current_ref}" -- "${excludes_file}")"
        warning_msg+=$'\n'"\`\`\`"

        log_warning "${warning_msg}"
    fi

    log_success "=== ${linter} excludes check passed ==="
    exit 0
}

main "$@"
