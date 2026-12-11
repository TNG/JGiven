#!/usr/bin/env bash
#
# Shared release helpers: version grammar and ordering, artifact probes,
# publication and push helpers.
#
# Version grammar (the single canonical definition used by release.sh,
# release-preflight.sh and publishReleaseOnGithub.sh):
#
#   <major>.<minor>.<patch>[-<identifier>(.<identifier>|-<identifier>)*]
#
# - three numeric components, leading zeros allowed (1.00.1 is valid)
# - an optional "-" separated pre-release suffix
# - identifiers are alphanumeric and separated by "." or "-"
# - no leading "v", no underscores, no empty identifiers, no trailing "-"
#
# Ordering (used by release-preflight.sh version-newer):
#   1. the numeric triple is compared numerically;
#   2. at an equal triple, a version without a suffix is newer than any
#      suffixed version;
#   3. otherwise the dot/hyphen separated identifiers are compared
#      left-to-right, numeric identifiers numerically and alphanumeric
#      identifiers case-insensitively; a shorter list that is a prefix of a
#      longer one sorts lower.

# The one version grammar. Kept in a variable so callers and tests can point
# at a single definition instead of restating the regular expression.
JGiven_VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9]+([.-][A-Za-z0-9]+)*)?$'

# Shell implementation of the grammar above. Returns 0 for a valid version.
function version_is_well_formed(){
  [ $# -eq 1 ] || return 11
  [[ "$1" =~ ${JGiven_VERSION_PATTERN} ]]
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

# Internal numeric comparison with base 10 so leading zeros do not become
# octal numbers. Echoes -1, 0 or 1.
function _version_compare_number(){
  local left=$((10#$1))
  local right=$((10#$2))
  if [ "${left}" -lt "${right}" ]; then
    printf '%s' -1
  elif [ "${left}" -gt "${right}" ]; then
    printf '%s' 1
  else
    printf '%s' 0
  fi
}

# Compares two well-formed versions and echoes -1 (left older), 0 (equal) or
# 1 (left newer). Callers must validate the input first.
function version_compare(){
  [ $# -eq 2 ] || return 11
  # Keep the alphanumeric comparison independent of the caller's locale.
  local LC_ALL=C
  local left_core="${1%%-*}" right_core="${2%%-*}"
  local left_suffix="" right_suffix=""
  if [[ "$1" == *-* ]]; then
    left_suffix="${1#*-}"
  fi
  if [[ "$2" == *-* ]]; then
    right_suffix="${2#*-}"
  fi

  local -a left_parts right_parts
  IFS=. read -r -a left_parts <<< "${left_core}"
  IFS=. read -r -a right_parts <<< "${right_core}"
  local i result
  for i in 0 1 2; do
    result=$(_version_compare_number "${left_parts[$i]}" "${right_parts[$i]}")
    if [ "${result}" != 0 ]; then
      printf '%s' "${result}"
      return 0
    fi
  done

  if [ -z "${left_suffix}" ] && [ -z "${right_suffix}" ]; then
    printf '%s' 0
    return 0
  elif [ -z "${left_suffix}" ]; then
    printf '%s' 1
    return 0
  elif [ -z "${right_suffix}" ]; then
    printf '%s' -1
    return 0
  fi

  local -a left_ids right_ids
  IFS='.-' read -r -a left_ids <<< "${left_suffix}"
  IFS='.-' read -r -a right_ids <<< "${right_suffix}"
  local length=${#left_ids[@]}
  if [ "${#right_ids[@]}" -lt "${length}" ]; then
    length=${#right_ids[@]}
  fi
  local left_id right_id
  for ((i = 0; i < length; i++)); do
    left_id="${left_ids[$i]}"
    right_id="${right_ids[$i]}"
    if [[ "${left_id}" =~ ^[0-9]+$ && "${right_id}" =~ ^[0-9]+$ ]]; then
      result=$(_version_compare_number "${left_id}" "${right_id}")
    else
      # Case-insensitive: lower-case both sides and compare in the C locale
      # so the result does not depend on the caller's locale.
      left_id=$(printf '%s' "${left_id}" | tr '[:upper:]' '[:lower:]')
      right_id=$(printf '%s' "${right_id}" | tr '[:upper:]' '[:lower:]')
      if [ "${left_id}" = "${right_id}" ]; then
        result=0
      elif [[ "${left_id}" < "${right_id}" ]]; then
        result=-1
      else
        result=1
      fi
    fi
    if [ "${result}" != 0 ]; then
      printf '%s' "${result}"
      return 0
    fi
  done

  if [ "${#left_ids[@]}" -lt "${#right_ids[@]}" ]; then
    printf '%s' -1
  elif [ "${#left_ids[@]}" -gt "${#right_ids[@]}" ]; then
    printf '%s' 1
  else
    printf '%s' 0
  fi
}

# Returns 0 when candidate is strictly newer than current.
function version_is_newer(){
  [ $# -eq 2 ] || return 11
  [ "$(version_compare "$1" "$2")" = 1 ]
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
