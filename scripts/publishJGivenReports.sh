#!/usr/bin/env bash
#
# publishJGivenReports.sh - build and publish the JGiven HTML report to gh-pages.
#
# Usage:
#   publishJGivenReports.sh [--build-only --output <dir>] [publishSite.sh options]
#
# Without --build-only the script runs the full build and publishes
# jgiven-tests' HTML report to gh-pages/jgiven-report/html5/ through
# publishSite.sh. Pass --version=<x.y.z> to also create the release post when
# it does not exist yet.
#
# --build-only runs "./gradlew clean build" at the current commit and copies the
# HTML report into <dir> without touching gh-pages. This is what the release
# workflow's docs-report job uses; it re-runs the tests at the release tag.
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

KIND=report
BUILD_ONLY=false
OUTPUT=""
FORWARD=()
while [ $# -gt 0 ]; do
  case "$1" in
    --build-only) BUILD_ONLY=true ;;
    --output=*) OUTPUT=${1#--output=} ;;
    --output)
      [ $# -ge 2 ] || { printf 'publishJGivenReports: error: --output needs a value\n' >&2; exit 2; }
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
  printf 'publishJGivenReports: error: --build-only needs --output <dir>\n' >&2
  exit 2
fi

source_directory=$(site_build_output "${KIND}")
read -r -a build_arguments <<< "$(site_build_task "${KIND}")"

./gradlew "${build_arguments[@]}" || exit $?

if [ "${BUILD_ONLY}" = true ]; then
  if [ ! -d "${source_directory}" ] || [ -z "$(ls -A "${source_directory}")" ]; then
    printf 'publishJGivenReports: error: build output %s is missing or empty\n' "${source_directory}" >&2
    exit 3
  fi
  mkdir -p "${OUTPUT}" || exit 3
  cp -a "${source_directory}/." "${OUTPUT}/" || exit 3
  exit 0
fi

exec "${SCRIPT_LOCATION}/publishSite.sh" "${FORWARD[@]+"${FORWARD[@]}"}" "${KIND}=${source_directory}"
