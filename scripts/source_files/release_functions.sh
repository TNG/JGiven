#!/usr/bin/env bash
#
# Shared release helpers: version validation and ordering, artifact probes,
# publication and push helpers.
#
# The version grammar and ordering are canonical in version_compare.py beside
# this file (three numeric components, optional "-"-prefixed pre-release
# suffix, no "v" prefix); the wrappers below keep the documented shell API and
# exit codes (11 = missing argument, 12 = malformed version). release.sh,
# release-preflight.sh and publishReleaseOnGithub.sh all go through them.

# Locate the canonical implementation relative to this file, so the helpers
# also work when sourced from another directory.
JGiven_RELEASE_FUNCTIONS_PATH=${BASH_SOURCE[0]}
if command -v readlink >/dev/null 2>&1 &&
  JGiven_RELEASE_FUNCTIONS_RESOLVED=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null); then
  JGiven_RELEASE_FUNCTIONS_PATH=${JGiven_RELEASE_FUNCTIONS_RESOLVED}
fi
JGiven_VERSION_COMPARE_PY="$(dirname -- "${JGiven_RELEASE_FUNCTIONS_PATH}")/version_compare.py"

# Runs the canonical implementation. Returns 127 with a clear message when
# Python 3 or the module is unavailable.
function _version_compare_run(){
  [ -r "${JGiven_VERSION_COMPARE_PY}" ] || {
    printf 'Error: version implementation not found at %s\n' "${JGiven_VERSION_COMPARE_PY}" >&2
    return 127
  }
  local python
  if ! python=$(command -v python3 2>/dev/null); then
    printf 'Error: python3 is required for version validation and ordering (implementation: %s)\n' \
      "${JGiven_VERSION_COMPARE_PY}" >&2
    return 127
  fi
  "${python}" "${JGiven_VERSION_COMPARE_PY}" "$@"
}

# Returns 0 for a valid version, 1 for an invalid one and 11 when the
# argument is missing.
function version_is_well_formed(){
  [ $# -eq 1 ] || return 11
  _version_compare_run validate "$1"
}

# Historical entry point. Kept because release.sh and the GitHub release
# script document these exit codes (11 = missing, 12 = malformed).
function verify_version_present_and_formatted(){
  if [ $# -ne 1 ];then
    printf "Error parsing version, version does not seem to be set\n" 1>&2
    return 11
  elif ! version_is_well_formed "$1"; then
    printf "Error: Invalid version: expected x.y.z or x.y.z-suffix, without the v prefix (e.g. 0.14.0).\n" 1>&2
    return 12
  fi
  return 0
}

# Compares two well-formed versions and echoes -1 (left older), 0 (equal) or
# 1 (left newer). Callers must validate the input first.
function version_compare(){
  [ $# -eq 2 ] || return 11
  local result
  result=$(_version_compare_run compare "$1" "$2") || return $?
  printf '%s' "${result}"
}

# Returns 0 when candidate is strictly newer than current.
function version_is_newer(){
  [ $# -eq 2 ] || return 11
  _version_compare_run newer "$1" "$2"
}

# Echoes the highest of the given well-formed versions.
function version_highest(){
  [ $# -ge 1 ] || return 11
  printf '%s\n' "$@" | _version_compare_run highest
}

# Reads the version from a gradle.properties file (or a commit's copy of it).
function version_from_gradle_properties(){
  [ $# -eq 1 ] || return 11
  sed -n 's/^version=//p' "$1" | head -n 1
}

# ---------------------------------------------------------------------------
# Artifact probes
# ---------------------------------------------------------------------------

# Redacts userinfo from URLs in captured git output (for example a legacy
# token-bearing origin URL) before it is printed.
function redact_urls(){
  sed -E 's#([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@[:space:]]+@#\1<redacted>@#g'
}

# HTTP status of a public URL. Echoes 000 when curl fails, so callers never
# turn a network failure into "absent". GH_TOKEN is deliberately NOT attached
# here: the release PAT is scoped to api.github.com (see api_http_status in
# release-preflight.sh), never to Maven Central or the plugin portal.
function http_status(){
  [ $# -eq 1 ] || return 11
  local url="$1" code
  if code=$(curl --disable --silent --show-error --max-time "${HTTP_TIMEOUT:-30}" \
    -o /dev/null -w '%{http_code}' "${url}"); then
    printf '%s' "${code:-000}"
  else
    printf '%s' 000
  fi
}

function central_artifact_url(){
  [ $# -eq 1 ] || return 11
  printf 'https://repo1.maven.org/maven2/com/tngtech/jgiven/jgiven-core/%s/jgiven-core-%s.pom' "$1" "$1"
}

function plugin_artifact_url(){
  [ $# -eq 1 ] || return 11
  printf 'https://plugins.gradle.org/m2/com/tngtech/jgiven/gradle-plugin/com.tngtech.jgiven.gradle-plugin.gradle.plugin/%s/com.tngtech.jgiven.gradle-plugin.gradle.plugin-%s.pom' "$1" "$1"
}

# Maps an HTTP status to the shared present/absent/unknown vocabulary.
function artifact_state_for_status(){
  case "$1" in
    200) printf '%s' present ;;
    404) printf '%s' absent ;;
    *) printf 'unknown(http %s)' "$1" ;;
  esac
}

function central_artifact_state(){
  artifact_state_for_status "$(http_status "$(central_artifact_url "$1")")"
}

function plugin_artifact_state(){
  artifact_state_for_status "$(http_status "$(plugin_artifact_url "$1")")"
}

# ---------------------------------------------------------------------------
# Publication helpers
# ---------------------------------------------------------------------------

function gradle_user_home(){
  printf '%s' "${GRADLE_USER_HOME:-${HOME}/.gradle}"
}

# Writes gradle.publish.key/secret into the existing GRADLE_USER_HOME in a
# mode-0600 gradle.properties, backing up any existing file. release.sh and
# releaseRepository install cleanup_gradle_publish_properties as an EXIT trap.
function prepare_gradle_publish_properties(){
  if [ -z "${GRADLE_PLUGIN_RELEASE_KEY:-}" ] || [ -z "${GRADLE_PLUGIN_RELEASE_SECRET:-}" ]; then
    printf 'Error: GRADLE_PLUGIN_RELEASE_KEY and GRADLE_PLUGIN_RELEASE_SECRET must be set to publish the Gradle plugin.\n' >&2
    return 23
  fi
  local directory
  directory=$(gradle_user_home) || return 23
  mkdir -p "${directory}" || return 23
  GRADLE_PROPERTIES_FILE="${directory}/gradle.properties"
  GRADLE_PROPERTIES_BACKUP="${directory}/gradle.properties.jgiven-release.$$"
  GRADLE_PROPERTIES_EXISTED=false
  if [ -e "${GRADLE_PROPERTIES_FILE}" ]; then
    cp -p "${GRADLE_PROPERTIES_FILE}" "${GRADLE_PROPERTIES_BACKUP}" || return 23
    GRADLE_PROPERTIES_EXISTED=true
  fi
  if ! ( umask 077
    {
      if [ "${GRADLE_PROPERTIES_EXISTED}" = true ]; then
        cat "${GRADLE_PROPERTIES_BACKUP}"
      fi
      printf 'gradle.publish.key=%s\ngradle.publish.secret=%s\n' \
        "${GRADLE_PLUGIN_RELEASE_KEY}" "${GRADLE_PLUGIN_RELEASE_SECRET}"
    } > "${GRADLE_PROPERTIES_FILE}"
  ); then
    return 23
  fi
  chmod 600 "${GRADLE_PROPERTIES_FILE}" || return 23
  return 0
}

function cleanup_gradle_publish_properties(){
  if [ -z "${GRADLE_PROPERTIES_FILE:-}" ]; then
    return 0
  fi
  if [ "${GRADLE_PROPERTIES_EXISTED:-false}" = true ] && [ -f "${GRADLE_PROPERTIES_BACKUP:-}" ]; then
    mv -f "${GRADLE_PROPERTIES_BACKUP}" "${GRADLE_PROPERTIES_FILE}"
  else
    rm -f "${GRADLE_PROPERTIES_FILE}"
  fi
  rm -f "${GRADLE_PROPERTIES_BACKUP:-}"
  GRADLE_PROPERTIES_FILE=""
  GRADLE_PROPERTIES_BACKUP=""
  return 0
}

# Publishes the Maven Central bundle. Credentials come from the environment
# (ORG_GRADLE_PROJECT_*); no secret is ever passed in argv.
function publish_central(){
  ./gradlew publishAllPublicationsToMavenCentralRepository || return 21
}

# Publishes to the Gradle Plugin Portal. The portal reads gradle.publish.key
# and gradle.publish.secret from GRADLE_USER_HOME/gradle.properties, hence the
# temporary property file instead of -P arguments.
function publish_plugin(){
  prepare_gradle_publish_properties || return 23
  ./gradlew jgiven-gradle-plugin:publishPlugins || return 23
}

# Historical combined entry point used by the default release.sh order.
function releaseRepository()
{
  echo publishing...
  publish_central || return $?

  echo Publishing Gradle Plugin to Gradle Plugin repository...
  publish_plugin || return $?
}

# Pushes the version commit and the tag atomically. Never forces. The branch
# and tag push can no longer fail independently: a tag push failure fails the
# whole atomic push, and a branch push failure fails it too.
function pushVersion(){
  local branch="${RELEASE_BRANCH:-master}" push_output
  echo "Pushing ${VERSION_PREFIXED} and ${branch} atomically to origin..."
  if ! push_output=$(git push --atomic origin "HEAD:refs/heads/${branch}" \
    "refs/tags/${VERSION_PREFIXED}" 2>&1); then
    printf 'release: error: atomic push of the release commit and tag failed\n' >&2
    printf '%s\n' "${push_output}" | redact_urls >&2
    return 25
  fi
  return 0
}
