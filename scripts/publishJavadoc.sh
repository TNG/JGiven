#!/usr/bin/env bash
#
# publishJavadoc.sh - build and publish the JGiven javadoc to gh-pages.
#
# Usage:
#   publishJavadoc.sh [--build-only --output <dir>] [publishSite.sh options]
#
# Without --build-only the script builds jgiven-core's javadoc and publishes it
# to gh-pages/javadoc/ through publishSite.sh. The default invocation keeps the
# historical behaviour (one commit containing the new javadoc); the working
# tree is no longer checked out to gh-pages.
#
# --build-only builds the javadoc and copies it into <dir> without touching
# gh-pages. It is the entry point the release workflow's docs-javadoc job uses.
#
# Exit codes: 0 success, 2 invalid invocation, 3 missing/empty build output,
# plus the publishSite.sh codes for the publishing path.

set -uo pipefail

# settings.gradle includes :jgiven-android only when RELEASE (or ANDROID) is
# true and ANDROID_SDK_ROOT is set. The release build needs the historic value.
export RELEASE=true

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=source_files/site_publish_functions.sh
source "${SCRIPT_LOCATION}/source_files/site_publish_functions.sh"

KIND=javadoc
BUILD_ONLY=false
OUTPUT=""
FORWARD=()
while [ $# -gt 0 ]; do
  case "$1" in
    --build-only) BUILD_ONLY=true ;;
    --output=*) OUTPUT=${1#--output=} ;;
    --output)
      [ $# -ge 2 ] || { printf 'publishJavadoc: error: --output needs a value\n' >&2; exit 2; }
      OUTPUT=$2
      shift
      ;;
    --help|-h)
      sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set -uo pipefail$/d'
      exit 0
      ;;
    *) FORWARD+=("$1") ;;
  esac
  shift
done

if [ "${BUILD_ONLY}" = true ] && [ -z "${OUTPUT}" ]; then
  printf 'publishJavadoc: error: --build-only needs --output <dir>\n' >&2
  exit 2
fi

source_directory=$(site_build_output "${KIND}")
read -r -a build_arguments <<< "$(site_build_task "${KIND}")"

./gradlew "${build_arguments[@]}" || exit $?

if [ "${BUILD_ONLY}" = true ]; then
  if [ ! -d "${source_directory}" ] || [ -z "$(ls -A "${source_directory}")" ]; then
    printf 'publishJavadoc: error: build output %s is missing or empty\n' "${source_directory}" >&2
    exit 3
  fi
  mkdir -p "${OUTPUT}" || exit 3
  cp -a "${source_directory}/." "${OUTPUT}/" || exit 3
  exit 0
fi

exec "${SCRIPT_LOCATION}/publishSite.sh" "${FORWARD[@]+"${FORWARD[@]}"}" "${KIND}=${source_directory}"
