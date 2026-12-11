#!/usr/bin/env bash
#
# release-preflight.sh - read-only check whether anything of a JGiven release
# already exists.
#
# Usage:
#   release-preflight.sh [options] <version> [check...]
#
# Checks (default: all of them):
#   tag             the annotated tag v<version> on the upstream repository
#   central         jgiven-core POM on Maven Central
#   plugin          Gradle plugin marker POM on the plugin portal
#   github-release  the GitHub release for v<version>
#   post            _posts/*-v<version>-released.markdown on gh-pages
#   changelog       a non-empty "# Release v<version>" section in CHANGELOG.md
#   version-newer   <version> is newer than the highest release tag reachable
#                   from HEAD (excluding v<version> itself in resumed mode)
#
# Options:
#   --mode=fresh|resumed  Internal mode passed by release.sh (default: fresh).
#                         There is no user-facing mode flag on release.sh.
#   --repo-url=URL        Upstream git URL (default: $UPSTREAM_URL or
#                         https://github.com/TNG/JGiven.git).
#   --repo=OWNER/NAME     Upstream GitHub slug for API reads
#                         (default: $UPSTREAM_REPO or TNG/JGiven).
#   --changelog=PATH      Changelog file (default: ../CHANGELOG.md next to this
#                         script).
#   --http-timeout=SEC    Per-request curl timeout (default: 30).
#   --help                Show this help.
#
# Output: one "<check>=<state>" line per requested check on stdout.
# States: present, absent, unknown(<reason>); changelog uses present/missing;
# version-newer uses ok/not-newer/unknown(<reason>).
#
# Exit codes:
#   0  every requested check is absent/ok (a "present" observation in resumed
#      mode is expected and does not change the exit code)
#   1  at least one artifact is present in fresh mode
#   2  at least one state is unknown (fail closed)
#   3  invalid invocation or a failed precondition (missing changelog,
#      version not newer)
#
# Environment:
#   GH_TOKEN  Optional read-only GitHub token. If set, the script first checks
#             that it can read the repository; otherwise every API-based check
#             reports unknown(token-cannot-see-repo). The token is passed to
#             curl through "-K -" on stdin and never appears in argv.
#
# Read-only: this script performs no writes, does not clone into the working
# tree, does not enable tracing and does not invoke Gradle, Maven or a JDK.
#
# Requirements: bash, git, curl, jq.

set +x
set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=source_files/release_functions.sh
source "${SCRIPT_LOCATION}/source_files/release_functions.sh"
# shellcheck source=source_files/changelog_functions.sh
source "${SCRIPT_LOCATION}/source_files/changelog_functions.sh"

usage(){
  sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set +x$/d' -e '/^set -uo pipefail$/d'
}

MODE=fresh
UPSTREAM_URL=${UPSTREAM_URL:-https://github.com/TNG/JGiven.git}
UPSTREAM_REPO=${UPSTREAM_REPO:-TNG/JGiven}
CHANGELOG_FILE="${SCRIPT_LOCATION}/../CHANGELOG.md"
HTTP_TIMEOUT=${HTTP_TIMEOUT:-30}
ARGS=()
for argument in "$@"; do
  case "${argument}" in
    --mode=*) MODE=${argument#--mode=} ;;
    --repo-url=*) UPSTREAM_URL=${argument#--repo-url=} ;;
    --repo=*) UPSTREAM_REPO=${argument#--repo=} ;;
    --changelog=*) CHANGELOG_FILE=${argument#--changelog=} ;;
    --http-timeout=*) HTTP_TIMEOUT=${argument#--http-timeout=} ;;
    --help|-h) usage; exit 0 ;;
    --*) printf 'Error: unknown option %s\n' "${argument}" >&2; exit 3 ;;
    *) ARGS+=("${argument}") ;;
  esac
done

case "${MODE}" in
  fresh|resumed) ;;
  *) printf 'Error: --mode must be fresh or resumed, got %s\n' "${MODE}" >&2; exit 3 ;;
esac
if [ "${#ARGS[@]}" -eq 0 ]; then
  printf 'Error: missing version\n' >&2
  exit 3
fi
VERSION="${ARGS[0]}"
if ! version_is_well_formed "${VERSION}"; then
  printf "Error: invalid version '%s' (expected x.y.z or x.y.z-suffix, without the v prefix)\n" "${VERSION}" >&2
  exit 3
fi
TAG="v${VERSION}"
if [ "${#ARGS[@]}" -gt 1 ]; then
  CHECKS=("${ARGS[@]:1}")
else
  CHECKS=(tag central plugin github-release post changelog version-newer)
fi
for check in "${CHECKS[@]}"; do
  case "${check}" in
    tag|central|plugin|github-release|post|changelog|version-newer) ;;
    *) printf "Error: unknown check '%s'\n" "${check}" >&2; exit 3 ;;
  esac
done

if [ -n "${GH_TOKEN:-}" ] && [[ "${GH_TOKEN}" == *$'\n'* || "${GH_TOKEN}" == *$'\r'* ]]; then
  printf 'Error: GH_TOKEN must not contain newlines.\n' >&2
  exit 3
fi

# GitHub API reads. The Accept header is always set; the token, when present,
# is supplied through a curl config on stdin.
function api_http_status(){
  local url="$1" code
  if [ -n "${GH_TOKEN:-}" ]; then
    if code=$(printf 'header = "Authorization: Bearer %s"\n' "${GH_TOKEN}" |
      curl --disable --silent --show-error --max-time "${HTTP_TIMEOUT}" \
        -K - -H 'Accept: application/vnd.github+json' \
        -o /dev/null -w '%{http_code}' "${url}"); then
      printf '%s' "${code:-000}"
    else
      printf '%s' 000
    fi
  else
    if code=$(curl --disable --silent --show-error --max-time "${HTTP_TIMEOUT}" \
      -H 'Accept: application/vnd.github+json' \
      -o /dev/null -w '%{http_code}' "${url}"); then
      printf '%s' "${code:-000}"
    else
      printf '%s' 000
    fi
  fi
}

function api_json_status(){
  local url="$1" output="$2" code
  if [ -n "${GH_TOKEN:-}" ]; then
    if code=$(printf 'header = "Authorization: Bearer %s"\n' "${GH_TOKEN}" |
      curl --disable --silent --show-error --max-time "${HTTP_TIMEOUT}" \
        -K - -H 'Accept: application/vnd.github+json' \
        -o "${output}" -w '%{http_code}' "${url}"); then
      printf '%s' "${code:-000}"
    else
      printf '%s' 000
    fi
  else
    if code=$(curl --disable --silent --show-error --max-time "${HTTP_TIMEOUT}" \
      -H 'Accept: application/vnd.github+json' \
      -o "${output}" -w '%{http_code}' "${url}"); then
      printf '%s' "${code:-000}"
    else
      printf '%s' 000
    fi
  fi
}

# A supplied token that cannot see the repository must never turn a 404 into
# "absent". Verify visibility once up front.
TOKEN_CAN_SEE_REPO=true
if [ -n "${GH_TOKEN:-}" ]; then
  if [ "$(api_http_status "https://api.github.com/repos/${UPSTREAM_REPO}")" != 200 ]; then
    TOKEN_CAN_SEE_REPO=false
  fi
fi

function check_tag(){
  local output
  if ! output=$(git ls-remote --tags "${UPSTREAM_URL}" "refs/tags/${TAG}" 2>/dev/null); then
    printf '%s' 'unknown(ls-remote failed)'
    return
  fi
  if [ -n "${output}" ]; then
    printf '%s' present
  else
    printf '%s' absent
  fi
}

function check_central(){
  artifact_state_for_status "$(http_status "$(central_artifact_url "${VERSION}")")"
}

function check_plugin(){
  artifact_state_for_status "$(http_status "$(plugin_artifact_url "${VERSION}")")"
}

function check_github_release(){
  if [ "${TOKEN_CAN_SEE_REPO}" != true ]; then
    printf '%s' 'unknown(token-cannot-see-repo)'
    return
  fi
  artifact_state_for_status \
    "$(api_http_status "https://api.github.com/repos/${UPSTREAM_REPO}/releases/tags/${TAG}")"
}

function check_post(){
  local response status
  if [ "${TOKEN_CAN_SEE_REPO}" != true ]; then
    printf '%s' 'unknown(token-cannot-see-repo)'
    return
  fi
  response=$(mktemp) || { printf '%s' 'unknown(mktemp failed)'; return; }
  status=$(api_json_status \
    "https://api.github.com/repos/${UPSTREAM_REPO}/contents/_posts?ref=gh-pages" "${response}")
  case "${status}" in
    200)
      if ! jq -e 'type == "array"' "${response}" >/dev/null 2>&1; then
        printf '%s' 'unknown(unparsable response)'
      elif jq -r '.[].name' "${response}" 2>/dev/null |
        grep -q -- "-v${VERSION}-released\.markdown$"; then
        printf '%s' present
      else
        printf '%s' absent
      fi
      ;;
    404) printf '%s' absent ;;
    *) printf 'unknown(http %s)' "${status}" ;;
  esac
  rm -f "${response}"
}

function check_changelog(){
  if [ -r "${CHANGELOG_FILE}" ] &&
    changelog_content_for_version "${VERSION}" "${CHANGELOG_FILE}" >/dev/null 2>&1; then
    printf '%s' present
  else
    printf '%s' missing
  fi
}

function check_version_newer(){
  local tag version
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s' 'unknown(not a git repository)'
    return
  fi
  local tags
  if ! tags=$(git tag --merged HEAD --list 'v*' 2>/dev/null); then
    printf '%s' 'unknown(git tag failed)'
    return
  fi
  local -a versions=()
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    version="${tag#v}"
    version_is_well_formed "${version}" || continue
    if [ "${version}" = "${VERSION}" ]; then
      # The version being released is not a "previous release" to compare
      # against. In fresh mode this also keeps a local tag at a different
      # commit from pre-empting the tag phase's distinct exit 18.
      continue
    fi
    versions+=("${version}")
  done <<< "${tags}"
  if [ "${#versions[@]}" -eq 0 ]; then
    printf '%s' ok
    return
  fi
  local highest
  highest=$(version_highest "${versions[@]}")
  if version_is_newer "${VERSION}" "${highest}"; then
    printf '%s' ok
  else
    printf '%s' not-newer
  fi
}

result=0
for check in "${CHECKS[@]}"; do
  case "${check}" in
    tag) state=$(check_tag) ;;
    central) state=$(check_central) ;;
    plugin) state=$(check_plugin) ;;
    github-release) state=$(check_github_release) ;;
    post) state=$(check_post) ;;
    changelog) state=$(check_changelog) ;;
    version-newer) state=$(check_version_newer) ;;
  esac
  printf '%s=%s\n' "${check}" "${state}"
  case "${check}" in
    changelog|version-newer)
      case "${state}" in
        present|ok) ;;
        missing|not-newer) result=3 ;;
        *)
          if [ "${result}" -lt 2 ]; then
            result=2
          fi
          ;;
      esac
      ;;
    *)
      case "${state}" in
        absent) ;;
        present)
          if [ "${MODE}" = fresh ] && [ "${result}" -lt 1 ]; then
            result=1
          fi
          ;;
        *)
          if [ "${result}" -lt 2 ]; then
            result=2
          fi
          ;;
      esac
      ;;
  esac
done
exit "${result}"
