#!/usr/bin/env bash
#
# show-release-capabilities.sh - read the capability contract from a commit.
#
# Usage:
#   show-release-capabilities.sh [--commit=<sha>] [--path=<path>]
#
# Reads scripts/release-capabilities from the given commit with "git show" and
# prints the capability tokens (comments and blank lines removed). This is the
# read path the release workflow uses; it never invokes release.sh, so an old
# commit cannot misparse newer arguments.
#
# Exit codes:
#   0  the commit declares capabilities (tokens on stdout)
#   1  no capabilities: the file does not exist at that commit, or is empty
#   2  invalid invocation, unknown revision, or an unexpected git error
#
# Read-only: this script performs no writes.

set -uo pipefail

commit=HEAD
path=scripts/release-capabilities
while [ $# -gt 0 ]; do
  case "$1" in
    --commit=*) commit=${1#--commit=} ;;
    --path=*) path=${1#--path=} ;;
    --help|-h)
      sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set -uo pipefail$/d'
      exit 0
      ;;
    *) printf 'show-release-capabilities: error: unknown argument %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

if ! git rev-parse --verify --quiet "${commit}^{commit}" >/dev/null 2>&1; then
  printf 'show-release-capabilities: unknown revision %s\n' "${commit}" >&2
  exit 2
fi

if ! git cat-file -e "${commit}:${path}" 2>/dev/null; then
  printf 'no capabilities at %s:%s\n' "${commit}" "${path}" >&2
  exit 1
fi

if ! content=$(git show "${commit}:${path}" 2>/dev/null); then
  printf 'show-release-capabilities: could not read %s:%s\n' "${commit}" "${path}" >&2
  exit 2
fi

tokens=$(printf '%s\n' "${content}" | sed -e 's/#.*//' -e 's/[[:space:]]//g' | grep -v '^$')
if [ -z "${tokens}" ]; then
  printf 'no capabilities at %s:%s\n' "${commit}" "${path}" >&2
  exit 1
fi
printf '%s\n' "${tokens}"
exit 0
