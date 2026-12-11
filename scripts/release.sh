#!/usr/bin/env bash
#
# release.sh - build, tag, publish and push a JGiven release.
#
# Usage:
#   scripts/release.sh <version>                       (default, interactive)
#   scripts/release.sh --version=<v> [options]         (phase-selectable)
#
# The default form keeps the historical order and prompt:
#   bump -> verify -> tag -> [prompt] -> publish -> push
# It is the entry point the currently deployed release workflow calls and stays
# unchanged until the workflow-driven path has moved (a tracked follow-up flips
# the default).
#
# Options (phase interface):
#   --version=<x.y.z>  Version to release, without the "v" prefix.
#   --phase=<name>     Run resolve plus exactly this phase.
#   --through=<name>   Run resolve and every phase up to and including this one.
#   --resume           Phase mode with all phases; every phase is idempotent, so
#                      an interrupted release is completed by re-running it.
#   --base-sha=<sha>   Pin the release base commit (the workflow passes the
#                      pinned master head). In resumed mode the tag's parent
#                      must equal it.
#   --dry-run          Print the pushes and publications and run verify with a
#                      temporary in-place version bump (restored afterwards);
#                      no commit, tag, push or publication. No identity needed.
#                      A resumed dry run may fetch and create a local tag ref;
#                      it never writes a remote ref. --phase=verify --dry-run
#                      runs verify only (no bump); use --through=verify or
#                      --resume for a rehearsal with the bumped version.
#   --help             Show this help.
#
# Phases (in order): resolve, precheck, bump, verify, tag, push, publish.
#   resolve   Read-only classification from git state only: prints
#             mode=fresh|resumed, source_sha, base_sha and release_sha. A tag
#             v<version> that is an admissible version-bump commit on the
#             ancestry of origin/master selects resumed mode even after the
#             branch moved on.
#   precheck  Clean tree, the source that will be published (master in fresh
#             mode, the release commit in resumed mode), ANDROID_SDK_ROOT and
#             an actual :jgiven-android inclusion (evaluated with
#             ./gradlew -q projects, not by grepping settings.gradle), the
#             mode-aware release-preflight.sh and the publish credentials when
#             the selected phases include publish.
#   bump      Update every file in helper_functions.sh's version_bump_files and
#             commit. No-op when the checkout already carries the version.
#   verify    publishToMavenLocal -x test, the full test suite and the
#             example-project builds. Skipped in resumed mode: the tagged source
#             was verified when it was created and publish rebuilds from it.
#   tag       Annotated tag v<version> at HEAD. No-op when it already points at
#             HEAD; a tag on a different commit is a hard error.
#   push      Atomic push of HEAD:master and refs/tags/<tag>. Never forces.
#             No-op when the remote already matches. Pre-push drift and a tag on
#             a different commit have distinct messages.
#   publish   Publish the Maven Central bundle, then the Gradle plugin. Probes
#             first and skips what is already accepted; after each publication
#             waits with bounded backoff until the artifact is served.
#
# Environment:
#   ANDROID_SDK_ROOT                 required (and :jgiven-android included)
#   ORG_GRADLE_PROJECT_signingKey    required when publishing
#   ORG_GRADLE_PROJECT_signingPassword
#   ORG_GRADLE_PROJECT_mavenCentralUsername
#   ORG_GRADLE_PROJECT_mavenCentralPassword
#   GRADLE_PLUGIN_RELEASE_KEY        required when publishing the plugin
#   GRADLE_PLUGIN_RELEASE_SECRET
#   GRADLE_USER_HOME                 gradle.publish.* is written here temporarily
#   GH_TOKEN                         optional token for preflight API reads
#   UPSTREAM_URL                     upstream git URL for the preflight
#   GITHUB_RUN_ID                    included in the tag annotation when set
#   RELEASE_PUBLISH_WAIT_ATTEMPTS    bounded-backoff attempts (default 12)
#   RELEASE_PUBLISH_WAIT_SECONDS     delay between attempts (default 5)
#   CI=true                          skip the interactive confirmation
#
# The driver exports RELEASE=true for every Gradle invocation, so
# settings.gradle includes :jgiven-android when ANDROID_SDK_ROOT is set.
#
# No secret is ever passed in argv. The Gradle plugin portal reads
# gradle.publish.key/secret from a mode-0600 GRADLE_USER_HOME/gradle.properties
# that is removed (or restored) by an EXIT trap.
#
# Resumability:
#   * Resumable by re-running: build/test failures, bump/push failures, a Central
#     upload rejected or interrupted before the bundle was released, plugin
#     publication not yet accepted, and a branch that advanced after the push
#     (publish from the ancestor tag; the new commits neither block nor change
#     it). docs and GitHub release work is owned by the release workflow.
#   * Recoverable but not by a plain rerun: a released bundle with missing
#     coordinates; publish only the missing coordinates. This driver probes the
#     jgiven-core marker and refuses to assume the whole bundle is complete.
#   * New patch version: content already accepted that is wrong, or a tag that
#     must point at different source after publication. Never move a pushed tag.
#
# Exit codes:
#   0   success
#   1   preflight found an artifact present in fresh mode (refusal)
#   2   preflight could not determine a state (fail closed) / invalid invocation
#   3   failed preflight precondition other than changelog/version-newer
#   10  not on master / unexpected checkout state
#   11  missing version
#   12  invalid version
#   13  operator declined
#   14  dirty working tree
#   15  version is not newer than the latest release tag
#   16  changelog section missing or empty
#   17  ANDROID_SDK_ROOT missing or :jgiven-android not included
#   18  a local tag already exists at a different commit
#   19  resolve refused: non-ancestor tag, invalid tag shape or base-sha mismatch
#   20  bump failed
#   21  Maven Central publication failed
#   23  Gradle plugin publication failed
#   25  push failed
#   27  pre-push drift: origin/master moved and does not contain the release commit
#   30  verify build/test failed
#   31  verify example-project build failed
#   32  a published artifact was not visible after the bounded wait
#   33  missing publish credentials
#   34  publish refused: the checkout is not the verified release commit

set +x
set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=source_files/release_functions.sh
source "${SCRIPT_LOCATION}/source_files/release_functions.sh"
# shellcheck source=source_files/helper_functions.sh
source "${SCRIPT_LOCATION}/source_files/helper_functions.sh"

ALL_PHASES=(resolve precheck bump verify tag push publish)

usage(){
  sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set +x$/d' -e '/^set -uo pipefail$/d'
}

usage_error(){
  printf 'release: error: %s\n' "$1" >&2
  printf 'Run %s --help for usage.\n' "$0" >&2
  exit 2
}

phase_failure(){
  printf 'phase=%s result=failed reason=%s\n' "$1" "$2" >&2
}

VERSION=""
VERSION_PREFIXED=""
RELEASE_BRANCH=master
PHASE=""
THROUGH=""
RESUME=false
BASE_SHA=""
DRY_RUN=false
SELECTOR=false
POSITIONAL_VERSION=""
MODE=""
SOURCE_SHA=""
RELEASE_SHA=""
REMOTE_HEAD=""
REMOTE_TAG=""
DRY_RUN_PREVIOUS_HEAD=""
DRY_RUN_PREVIOUS_BRANCH=""
DRY_RUN_BUMP_APPLIED=false

while [ $# -gt 0 ]; do
  argument="$1"
  case "${argument}" in
    --version=*)
      VERSION=${argument#--version=}
      SELECTOR=true
      ;;
    --phase=*)
      PHASE=${argument#--phase=}
      SELECTOR=true
      ;;
    --through=*)
      THROUGH=${argument#--through=}
      SELECTOR=true
      ;;
    --resume)
      RESUME=true
      SELECTOR=true
      ;;
    --base-sha=*)
      BASE_SHA=${argument#--base-sha=}
      SELECTOR=true
      ;;
    --dry-run)
      DRY_RUN=true
      SELECTOR=true
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --*)
      usage_error "unknown option ${argument}"
      ;;
    *)
      POSITIONAL_VERSION="${argument}"
      ;;
  esac
  shift
done

if [ "${SELECTOR}" = true ]; then
  [ -z "${POSITIONAL_VERSION}" ] || usage_error "pass the version with --version=<v> in phase mode"
else
  VERSION="${POSITIONAL_VERSION}"
fi

verify_version_present_and_formatted "${VERSION}" || exit $?
VERSION_PREFIXED="v${VERSION}"

# settings.gradle includes :jgiven-android only when RELEASE or ANDROID is true
# and ANDROID_SDK_ROOT is set. The historical driver exported this; without it
# a manual release silently drops the android coordinates.
export RELEASE=true

if [ -z "${PHASE}" ] && [ -z "${THROUGH}" ] && [ "${RESUME}" = false ] && [ "${SELECTOR}" = true ]; then
  # --version/--base-sha/--dry-run alone selects the complete phased release.
  THROUGH=publish
fi

phase_index(){
  local name="$1" index
  for index in "${!ALL_PHASES[@]}"; do
    if [ "${ALL_PHASES[$index]}" = "${name}" ]; then
      printf '%s' "${index}"
      return 0
    fi
  done
  return 1
}

SELECTED_PHASES=()
INFER_RESUME=false
if [ "${SELECTOR}" = true ]; then
  if [ -n "${PHASE}" ] && [ -n "${THROUGH}" ]; then
    usage_error "--phase and --through are mutually exclusive"
  fi
  if [ -n "${PHASE}" ]; then
    phase_index "${PHASE}" >/dev/null || usage_error "unknown phase '${PHASE}'"
    SELECTED_PHASES=("${PHASE}")
  elif [ -n "${THROUGH}" ]; then
    last=$(phase_index "${THROUGH}") || usage_error "unknown phase '${THROUGH}'"
    SELECTED_PHASES=("${ALL_PHASES[@]:0:last+1}")
  elif [ "${RESUME}" = true ]; then
    # --resume derives the earliest incomplete phase after resolve.
    INFER_RESUME=true
  else
    SELECTED_PHASES=("${ALL_PHASES[@]}")
  fi
  # Every phased invocation re-derives the state from git first, so a second
  # workflow step (--phase=publish) classifies exactly like the first one.
  if [ "${INFER_RESUME}" = false ] && [ "${SELECTED_PHASES[0]}" != resolve ]; then
    SELECTED_PHASES=(resolve "${SELECTED_PHASES[@]}")
  fi
fi

# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

function cleanup(){
  cleanup_gradle_publish_properties
  # The EXIT trap is the safety net for a dry run that exits outside the
  # dispatcher (for example an unexpected error after the bump was applied).
  if declare -F finish_dry_run >/dev/null 2>&1; then
    finish_dry_run
  fi
}
trap cleanup EXIT

function require_repo_root(){
  if [ ! -e gradle.properties ]; then
    printf 'release: error: script was not executed in the repository root (gradle.properties missing)\n' >&2
    return 10
  fi
}

function current_branch(){
  git symbolic-ref --quiet --short HEAD 2>/dev/null
}

function require_master(){
  local branch
  branch=$(current_branch) || branch=""
  if [ "${branch}" != "${RELEASE_BRANCH}" ]; then
    printf "release: error: releases are only supported from '%s' (current: %s)\n" \
      "${RELEASE_BRANCH}" "${branch:-detached HEAD}" >&2
    return 10
  fi
}

function require_clean_tree(){
  if [ -n "$(git status --porcelain)" ]; then
    printf 'release: error: there are local, uncommitted changes\n' >&2
    return 14
  fi
}

function require_android(){
  if [ -z "${ANDROID_SDK_ROOT:-}" ]; then
    printf "release: error: variable 'ANDROID_SDK_ROOT' is not set; the android package would be dropped\n" >&2
    return 17
  fi
  # Evaluate the real Gradle project set instead of grepping settings.gradle:
  # the include is conditional on RELEASE/ANDROID_SDK_ROOT, so the text alone
  # does not prove the module is part of this build. Fail closed if Gradle
  # cannot answer.
  local projects
  if ! projects=$(./gradlew --quiet projects 2>&1); then
    printf 'release: error: could not evaluate the Gradle project set to verify :jgiven-android\n' >&2
    printf '%s\n' "${projects}" >&2
    return 17
  fi
  if ! printf '%s\n' "${projects}" | grep -q -- ':jgiven-android'; then
    printf "release: error: ':jgiven-android' is not an included project (ANDROID_SDK_ROOT is set, RELEASE=true)\n" >&2
    return 17
  fi
  return 0
}

function version_at_commit(){
  git show "$1:gradle.properties" 2>/dev/null | sed -n 's/^version=//p' | head -n 1
}

# Returns 0 when the commit changes only files from version_bump_files.
# Sets VERSION_BUMP_OFFENDER to the first offending path.
VERSION_BUMP_OFFENDER=""
function changes_are_version_bump_only(){
  local commit="$1" file allowed found changed
  VERSION_BUMP_OFFENDER=""
  changed=$(mktemp) || return 1
  if ! git diff --no-renames --name-only "${commit}^" "${commit}" > "${changed}"; then
    rm -f "${changed}"
    return 1
  fi
  while IFS= read -r file; do
    [ -n "${file}" ] || continue
    found=false
    while IFS= read -r allowed; do
      if [ "${file}" = "${allowed}" ]; then
        found=true
        break
      fi
    done < <(version_bump_files)
    if [ "${found}" != true ]; then
      VERSION_BUMP_OFFENDER="${file}"
      rm -f "${changed}"
      return 1
    fi
  done < "${changed}"
  rm -f "${changed}"
  return 0
}

function publish_credentials_present(){
  local variable
  for variable in \
    ORG_GRADLE_PROJECT_signingKey \
    ORG_GRADLE_PROJECT_signingPassword \
    ORG_GRADLE_PROJECT_mavenCentralUsername \
    ORG_GRADLE_PROJECT_mavenCentralPassword \
    GRADLE_PLUGIN_RELEASE_KEY \
    GRADLE_PLUGIN_RELEASE_SECRET; do
    if [ -z "${!variable:-}" ]; then
      printf 'release: error: %s must be set to publish\n' "${variable}" >&2
      return 33
    fi
  done
}

# Selects the source the mutating phases operate on. In fresh mode that is
# master; in resumed mode it is the release tag, detached, regardless of how far
# the branch advanced.
function ensure_source(){
  if [ "${MODE}" = resumed ]; then
    if [ "$(git rev-parse HEAD)" != "${RELEASE_SHA}" ]; then
      if ! git checkout --quiet --detach "${RELEASE_SHA}"; then
        printf 'release: error: could not check out the release commit %s\n' "${RELEASE_SHA}" >&2
        return 10
      fi
    fi
  else
    require_master || return $?
  fi
}

function selected_includes_publish(){
  local phase
  for phase in "${SELECTED_PHASES[@]}"; do
    [ "${phase}" = publish ] && return 0
  done
  return 1
}

# Reads the remote master head and the remote tag commit for $VERSION_PREFIXED.
# Sets REMOTE_HEAD and REMOTE_TAG (empty when the tag does not exist).
function read_remote_state(){
  local fetch_output tag_output
  if ! fetch_output=$(git fetch --quiet --no-tags origin \
    "+refs/heads/${RELEASE_BRANCH}:refs/remotes/origin/${RELEASE_BRANCH}" 2>&1); then
    printf 'release: error: could not fetch origin/%s\n' "${RELEASE_BRANCH}" >&2
    printf '%s\n' "${fetch_output}" | redact_urls >&2
    return 19
  fi
  REMOTE_HEAD=$(git rev-parse "refs/remotes/origin/${RELEASE_BRANCH}") || return 19
  if ! tag_output=$(git ls-remote --tags origin \
    "refs/tags/${VERSION_PREFIXED}" "refs/tags/${VERSION_PREFIXED}^{}" 2>&1); then
    printf 'release: error: could not list tags on origin\n' >&2
    printf '%s\n' "${tag_output}" | redact_urls >&2
    return 19
  fi
  REMOTE_TAG=$(printf '%s\n' "${tag_output}" | awk -v exact="refs/tags/${VERSION_PREFIXED}^{}" \
    -v plain="refs/tags/${VERSION_PREFIXED}" \
    '$2 == exact { print $1; found = 1; exit } $2 == plain && !found { plain_sha = $1 } END { if (!found && plain_sha != "") print plain_sha }')
  return 0
}

# ---------------------------------------------------------------------------
# Phases
# ---------------------------------------------------------------------------

function phase_resolve(){
  require_repo_root || return 10
  local supplied_base="${BASE_SHA}"
  read_remote_state || return $?
  local local_head tag_commit tag_version parent_version parent_sha changed file bump_entry
  local_head=$(git rev-parse HEAD) || return 19

  if [ -z "${REMOTE_TAG}" ]; then
    MODE=fresh
    if [ -n "${BASE_SHA}" ]; then
      if [ "${REMOTE_HEAD}" != "${BASE_SHA}" ]; then
        printf 'release: error: origin/%s is at %s, not at the pinned base %s; start a new run\n' \
          "${RELEASE_BRANCH}" "${REMOTE_HEAD}" "${BASE_SHA}" >&2
        return 19
      fi
    else
      BASE_SHA="${REMOTE_HEAD}"
    fi
    if [ "${local_head}" != "${BASE_SHA}" ]; then
      # Local continuation of a fresh attempt (e.g. --through=tag followed by
      # --through=push): accept a version-bump commit on top of the remote base.
      # A supplied --base-sha is always exact, because the workflow re-clones.
      local head_version head_parent
      head_version=$(version_at_commit "${local_head}")
      head_parent=$(git rev-parse "${local_head}^" 2>/dev/null) || head_parent=""
      if [ -n "${supplied_base}" ] || [ "${head_version}" != "${VERSION}" ] ||
        [ "${head_parent}" != "${BASE_SHA}" ] || ! changes_are_version_bump_only "${local_head}"; then
        printf 'release: error: local HEAD is %s, not the release base %s; check out the pinned commit\n' \
          "${local_head}" "${BASE_SHA}" >&2
        return 19
      fi
    fi
    SOURCE_SHA="${local_head}"
    RELEASE_SHA=""
    printf 'mode=fresh\nsource_sha=%s\nbase_sha=%s\nrelease_sha=none\n' "${SOURCE_SHA}" "${BASE_SHA}"
    return 0
  fi

  MODE=resumed
  if ! git rev-parse -q --verify "refs/tags/${VERSION_PREFIXED}^{commit}" >/dev/null; then
    local fetch_output
    if ! fetch_output=$(git fetch --quiet --no-tags origin \
      "refs/tags/${VERSION_PREFIXED}:refs/tags/${VERSION_PREFIXED}" 2>&1); then
      printf 'release: error: could not fetch tag %s\n' "${VERSION_PREFIXED}" >&2
      printf '%s\n' "${fetch_output}" | redact_urls >&2
      return 19
    fi
  fi
  tag_commit=$(git rev-parse "refs/tags/${VERSION_PREFIXED}^{commit}") || return 19
  tag_version=$(version_at_commit "${tag_commit}")
  parent_sha=$(git rev-parse "${tag_commit}^" 2>/dev/null) || parent_sha=""
  parent_version=""
  if [ -n "${parent_sha}" ]; then
    parent_version=$(version_at_commit "${parent_sha}")
  fi

  observed_state(){
    printf 'resolve: observed tag=%s tag_target=%s head=%s version_at_tag=%s version_at_head=%s\n' \
      "${VERSION_PREFIXED}" "${tag_commit}" "${REMOTE_HEAD}" "${tag_version:-<none>}" \
      "$(version_at_commit "${REMOTE_HEAD}")" >&2
  }

  if [ "${tag_commit}" != "${REMOTE_TAG}" ]; then
    observed_state
    printf 'release: error: local tag %s is at %s but the remote tag is at %s; refusing a stale local tag\n' \
      "${VERSION_PREFIXED}" "${tag_commit}" "${REMOTE_TAG}" >&2
    return 19
  fi

  if ! git merge-base --is-ancestor "${tag_commit}" "${REMOTE_HEAD}"; then
    observed_state
    printf 'release: error: tag %s is not an ancestor of origin/%s (history was rewritten?)\n' \
      "${VERSION_PREFIXED}" "${RELEASE_BRANCH}" >&2
    return 19
  fi
  if [ "${tag_version}" != "${VERSION}" ]; then
    observed_state
    printf 'release: error: tag %s does not carry version=%s in gradle.properties\n' \
      "${VERSION_PREFIXED}" "${VERSION}" >&2
    return 19
  fi
  if [ -z "${parent_sha}" ] || [ -z "${parent_version}" ] || [ "${parent_version}" = "${VERSION}" ]; then
    observed_state
    printf 'release: error: tag %s is not a version-bump commit\n' "${VERSION_PREFIXED}" >&2
    return 19
  fi
  if [ -n "${BASE_SHA}" ] && [ "${BASE_SHA}" != "${parent_sha}" ]; then
    observed_state
    printf 'release: error: tag parent is %s, not the supplied base %s\n' "${parent_sha}" "${BASE_SHA}" >&2
    return 19
  fi

  changed=$(mktemp) || return 19
  if ! git diff --no-renames --name-only "${tag_commit}^" "${tag_commit}" > "${changed}"; then
    rm -f "${changed}"
    observed_state
    printf 'release: error: could not inspect tag %s\n' "${VERSION_PREFIXED}" >&2
    return 19
  fi
  while IFS= read -r file; do
    [ -n "${file}" ] || continue
    bump_entry=false
    while IFS= read -r allowed; do
      if [ "${file}" = "${allowed}" ]; then
        bump_entry=true
        break
      fi
    done < <(version_bump_files)
    if [ "${bump_entry}" != true ]; then
      rm -f "${changed}"
      observed_state
      printf 'release: error: tag %s changes %s, which is not part of the version bump\n' \
        "${VERSION_PREFIXED}" "${file}" >&2
      return 19
    fi
  done < "${changed}"
  rm -f "${changed}"
  BASE_SHA="${parent_sha}"
  RELEASE_SHA="${tag_commit}"
  SOURCE_SHA="${REMOTE_HEAD}"
  printf 'mode=resumed\nsource_sha=%s\nbase_sha=%s\nrelease_sha=%s\n' \
    "${SOURCE_SHA}" "${BASE_SHA}" "${RELEASE_SHA}"
  return 0
}

function restore_checkout(){
  local previous_head=$1 previous_branch=$2
  if [ -n "${previous_branch}" ]; then
    if git checkout --quiet "${previous_branch}" 2>/dev/null; then
      return 0
    fi
    printf 'release: warning: could not restore branch %s\n' "${previous_branch}" >&2
  else
    if git checkout --quiet --detach "${previous_head}" 2>/dev/null; then
      return 0
    fi
    printf 'release: warning: could not restore detached HEAD %s\n' "${previous_head}" >&2
  fi
  return 1
}

function phase_precheck(){
  require_repo_root || return 10
  require_clean_tree || return 14
  # Evaluate the source that will be published (master in fresh mode, the
  # release commit in resumed mode), then return the operator to where they
  # were: a health check must not leave the caller detached at the tag.
  local previous_head previous_branch status
  previous_head=$(git rev-parse HEAD) || return 10
  previous_branch=$(current_branch) || previous_branch=""
  ensure_source || return $?
  run_precheck_checks
  status=$?
  restore_checkout "${previous_head}" "${previous_branch}" || true
  return "${status}"
}

function run_precheck_checks(){
  require_android || return $?

  local output status
  output=$("${SCRIPT_LOCATION}/release-preflight.sh" \
    --mode="${MODE}" \
    --repo-url="${UPSTREAM_URL:-https://github.com/TNG/JGiven.git}" \
    --changelog="${PWD}/CHANGELOG.md" \
    "${VERSION}" tag central plugin github-release changelog version-newer 2>&1)
  status=$?
  printf '%s\n' "${output}"
  case "${status}" in
    0) ;;
    1)
      printf 'release: refusing to start: artifacts of %s already exist in fresh mode\n' "${VERSION}" >&2
      return 1
      ;;
    2)
      printf 'release: refusing to start: release state could not be determined (fail closed)\n' >&2
      return 2
      ;;
    3)
      if printf '%s\n' "${output}" | grep -q '^changelog=missing$'; then
        printf 'release: error: CHANGELOG.md has no non-empty "# Release v%s" section\n' "${VERSION}" >&2
        return 16
      elif printf '%s\n' "${output}" | grep -q '^version-newer=not-newer$'; then
        printf 'release: error: %s is not newer than the latest release tag\n' "${VERSION}" >&2
        return 15
      fi
      printf 'release: refusing to start: preflight precondition failed\n' >&2
      return 3
      ;;
    *)
      printf 'release: refusing to start: unexpected preflight result\n' >&2
      return 2
      ;;
  esac

  if [ "${DRY_RUN}" = false ] && selected_includes_publish; then
    publish_credentials_present || return $?
  fi
  printf 'phase=precheck result=ok mode=%s\n' "${MODE}"
  return 0
}

function bump_version_commit(){
  updateAllVersionInformation "${VERSION}" || return 20
  if [ -n "$(git status --porcelain)" ]; then
    echo 'Committing version change'
    git commit -a -m "Update version to ${VERSION}" || return 20
  fi
}

function phase_bump(){
  ensure_source || return $?
  if [ "${DRY_RUN}" = true ]; then
    # Apply the bump in the disposable checkout so verify exercises the real
    # release version (publishToMavenLocal and the example projects read it),
    # then let finish_dry_run/cleanup restore the tree. No commit is made.
    require_clean_tree || return 14
    DRY_RUN_BUMP_APPLIED=true
    if ! updateAllVersionInformation "${VERSION}"; then
      printf 'release: error: dry-run version bump failed\n' >&2
      return 20
    fi
    printf 'phase=bump result=dry-run version=%s applied=checkout restore=end-of-run\n' \
      "${VERSION}"
    return 0
  fi
  local current head_subject
  current=$(version_at_commit HEAD)
  head_subject=$(git log -1 --format=%s)
  if [ "${current}" = "${VERSION}" ]; then
    if [ "${MODE}" = resumed ] || [ "${head_subject}" = "Update version to ${VERSION}" ]; then
      printf 'phase=bump result=noop version=%s\n' "${VERSION}"
      return 0
    fi
  fi
  bump_version_commit || return $?
  printf 'phase=bump result=updated version=%s\n' "${VERSION}"
  return 0
}

function run_verification(){
  ./gradlew publishToMavenLocal -x test || return 30
  ./gradlew --no-parallel test || return 30
  if ! command -v mvn >/dev/null 2>&1; then
    printf 'release: error: mvn is required for the example-project verification\n' >&2
    return 31
  fi
  mvn -f example-projects/maven/pom.xml clean test "-Djgiven.version=${VERSION}" || return 31
  ./gradlew -p example-projects/junit5 clean test "-Pversion=${VERSION}" || return 31
  return 0
}

function phase_verify(){
  ensure_source || return $?
  if [ "${MODE}" = resumed ]; then
    printf 'phase=verify result=skipped reason=resumed release_sha=%s\n' "${RELEASE_SHA}"
    return 0
  fi
  run_verification || return $?
  printf 'phase=verify result=ok version=%s\n' "${VERSION}"
  return 0
}

function tag_message(){
  printf '%s' "${VERSION_PREFIXED}"
  if [ -n "${GITHUB_RUN_ID:-}" ]; then
    printf ' (run https://github.com/TNG/JGiven/actions/runs/%s)' "${GITHUB_RUN_ID}"
  fi
}

function create_release_tag(){
  local existing_commit
  if existing_commit=$(git rev-parse -q --verify "refs/tags/${VERSION_PREFIXED}^{commit}"); then
    if [ "${existing_commit}" = "$(git rev-parse HEAD)" ]; then
      return 1
    fi
    printf 'release: error: tag %s already exists at %s, not at HEAD %s\n' \
      "${VERSION_PREFIXED}" "${existing_commit}" "$(git rev-parse HEAD)" >&2
    return 18
  fi
  git tag -a -m "$(tag_message)" "${VERSION_PREFIXED}" || return 20
  return 0
}

function phase_tag(){
  ensure_source || return $?
  if [ "${DRY_RUN}" = true ]; then
    printf 'phase=tag result=dry-run tag=%s commit=%s\n' "${VERSION_PREFIXED}" "$(git rev-parse HEAD)"
    return 0
  fi
  local result
  if create_release_tag; then
    result=created
  else
    local status=$?
    if [ "${status}" -eq 1 ]; then
      result=noop
    else
      return "${status}"
    fi
  fi
  printf 'phase=tag result=%s tag=%s commit=%s\n' "${result}" "${VERSION_PREFIXED}" "$(git rev-parse HEAD)"
  return 0
}

function phase_push(){
  ensure_source || return $?
  read_remote_state || return $?
  if [ -n "${REMOTE_TAG}" ]; then
    if [ "${REMOTE_TAG}" = "$(git rev-parse HEAD)" ]; then
      printf 'phase=push result=noop tag=%s commit=%s\n' "${VERSION_PREFIXED}" "${REMOTE_TAG}"
      return 0
    fi
    printf 'release: error: remote tag %s is at %s, not at the release commit %s\n' \
      "${VERSION_PREFIXED}" "${REMOTE_TAG}" "$(git rev-parse HEAD)" >&2
    return 19
  fi

  local head
  head=$(git rev-parse HEAD)
  local mode=atomic
  if [ "${REMOTE_HEAD}" = "${head}" ] || git merge-base --is-ancestor "${REMOTE_HEAD}" "${head}"; then
    # Fast-forward: the release commit sits on top of the remote branch.
    mode=atomic
  elif git merge-base --is-ancestor "${head}" "${REMOTE_HEAD}"; then
    # The branch advanced after the version commit was merged; only the tag is
    # missing. Pushing HEAD:master would not be a fast-forward, so push the tag.
    mode=tag-only
  else
    printf 'release: error: origin/%s moved to %s and does not contain the release commit %s; start a new run\n' \
      "${RELEASE_BRANCH}" "${REMOTE_HEAD}" "${head}" >&2
    return 27
  fi

  if [ "${DRY_RUN}" = true ]; then
    if [ "${mode}" = atomic ]; then
      printf 'phase=push result=dry-run command="git push --atomic origin HEAD:refs/heads/%s refs/tags/%s"\n' \
        "${RELEASE_BRANCH}" "${VERSION_PREFIXED}"
    else
      printf 'phase=push result=dry-run command="git push origin refs/tags/%s" reason=tag-only\n' \
        "${VERSION_PREFIXED}"
    fi
    return 0
  fi

  local push_output
  if [ "${mode}" = atomic ]; then
    if ! push_output=$(git push --atomic origin "HEAD:refs/heads/${RELEASE_BRANCH}" \
      "refs/tags/${VERSION_PREFIXED}" 2>&1); then
      printf 'release: error: atomic push of the release commit and tag failed\n' >&2
      printf '%s\n' "${push_output}" | redact_urls >&2
      return 25
    fi
  else
    if ! push_output=$(git push origin "refs/tags/${VERSION_PREFIXED}" 2>&1); then
      printf 'release: error: pushing tag %s failed\n' "${VERSION_PREFIXED}" >&2
      printf '%s\n' "${push_output}" | redact_urls >&2
      return 25
    fi
  fi
  printf 'phase=push result=pushed tag=%s commit=%s mode=%s\n' "${VERSION_PREFIXED}" "${head}" "${mode}"
  return 0
}

function wait_for_artifact(){
  local state_function="$1" label="$2"
  local attempts="${RELEASE_PUBLISH_WAIT_ATTEMPTS:-12}"
  local seconds="${RELEASE_PUBLISH_WAIT_SECONDS:-5}"
  local attempt state
  case "${attempts}" in
    ''|*[!0-9]*) attempts=12 ;;
  esac
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    state=$("${state_function}" "${VERSION}")
    if [ "${state}" = present ]; then
      return 0
    elif [ "${state}" != absent ]; then
      printf 'release: error: %s state is %s; refusing to assume it is absent\n' "${label}" "${state}" >&2
      return 32
    fi
    if [ "${attempt}" -lt "${attempts}" ]; then
      sleep "${seconds}"
    fi
  done
  printf 'release: error: %s is not visible after %d attempts\n' "${label}" "${attempts}" >&2
  return 32
}

function phase_publish(){
  ensure_source || return $?
  # Fail closed unless we are publishing the verified release commit. A fresh
  # --phase=publish without the tag would otherwise publish whatever version
  # the checkout happens to carry. A dry run writes nothing, so it only plans.
  local head_version tag_commit
  if [ "${DRY_RUN}" = false ]; then
    head_version=$(version_at_commit HEAD)
    if [ "${head_version}" != "${VERSION}" ]; then
      printf 'release: error: checkout carries version %s, not %s; refusing to publish\n' \
        "${head_version:-<none>}" "${VERSION}" >&2
      return 34
    fi
    if [ "${MODE}" != resumed ]; then
      if ! tag_commit=$(git rev-parse -q --verify "refs/tags/${VERSION_PREFIXED}^{commit}"); then
        printf 'release: error: tag %s is missing; run --phase=tag before publishing\n' \
          "${VERSION_PREFIXED}" >&2
        return 34
      fi
      if [ "${tag_commit}" != "$(git rev-parse HEAD)" ]; then
        printf 'release: error: tag %s points at %s, not at HEAD %s; refusing to publish\n' \
          "${VERSION_PREFIXED}" "${tag_commit}" "$(git rev-parse HEAD)" >&2
        return 34
      fi
    fi
  fi

  local central_state plugin_state
  central_state=$(central_artifact_state "${VERSION}")
  plugin_state=$(plugin_artifact_state "${VERSION}")

  if [ "${DRY_RUN}" = true ]; then
    printf 'phase=publish result=dry-run central=%s plugin=%s\n' "${central_state}" "${plugin_state}"
    if [ "${central_state}" = absent ]; then
      printf 'phase=publish would-run="git checkout %s && ./gradlew publishAllPublicationsToMavenCentralRepository"\n' \
        "${RELEASE_SHA:-HEAD}"
    fi
    if [ "${plugin_state}" = absent ]; then
      printf 'phase=publish would-run="git checkout %s && ./gradlew jgiven-gradle-plugin:publishPlugins"\n' \
        "${RELEASE_SHA:-HEAD}"
    fi
    return 0
  fi

  case "${central_state}" in
    present) printf 'phase=publish central=present result=skipped\n' ;;
    absent)
      publish_credentials_present || return $?
      publish_central || return 21
      wait_for_artifact central_artifact_state 'Maven Central artifact' || return $?
      printf 'phase=publish central=published result=ok\n'
      ;;
    *)
      printf 'release: error: Maven Central state is %s; refusing to publish\n' "${central_state}" >&2
      return 32
      ;;
  esac

  case "${plugin_state}" in
    present) printf 'phase=publish plugin=present result=skipped\n' ;;
    absent)
      publish_credentials_present || return $?
      publish_plugin || return 23
      wait_for_artifact plugin_artifact_state 'Gradle plugin marker' || return $?
      printf 'phase=publish plugin=published result=ok\n'
      ;;
    *)
      printf 'release: error: Gradle plugin state is %s; refusing to publish\n' "${plugin_state}" >&2
      return 32
      ;;
  esac
  return 0
}

# Derives the earliest incomplete phase after resolve for --resume.
function infer_resume_phases(){
  SELECTED_PHASES=()
  if [ "${MODE}" = fresh ]; then
    SELECTED_PHASES=(precheck bump verify tag push publish)
    printf 'resume: mode=fresh inferred=precheck,bump,verify,tag,push,publish\n'
    return 0
  fi
  # The tag defines the release commit, so bump/verify/tag are complete. The
  # health check observes external state, push finishes a missing remote tag,
  # and publish skips artifacts that are already accepted.
  printf 'phase=bump result=skipped reason=resumed-tag\n'
  printf 'phase=verify result=skipped reason=resumed\n'
  printf 'phase=tag result=skipped reason=resumed-tag\n'
  SELECTED_PHASES=(precheck push publish)
  printf 'resume: mode=resumed inferred=precheck,push,publish completed=bump,verify,tag\n'
}

# ---------------------------------------------------------------------------
# Default (historical) release path
# ---------------------------------------------------------------------------

function check_do_release(){
  if [ "${CI:-}" = true ]; then
    return 0
  fi
  REPLY=""
  read -p 'Do you want to release and push now? [y/N]' -n 1 -r
  printf '\n'
  [[ "${REPLY}" =~ ^[Yy]$ ]]
}

function legacy_release(){
  require_repo_root || return 10
  require_clean_tree || return 14
  require_master || return 10
  require_android || return 17

  local tag_status
  echo "Releasing version ${VERSION}"
  bump_version_commit || return 20

  echo 'Building, Testing...'
  run_verification || return $?

  echo 'Creating Tag'
  create_release_tag
  tag_status=$?
  if [ "${tag_status}" -ne 0 ] && [ "${tag_status}" -ne 1 ]; then
    return "${tag_status}"
  fi

  echo "CI=${CI:-}"
  if ! check_do_release; then
    printf 'Release aborted by the operator; nothing was published or pushed.\n' >&2
    return 13
  fi
  releaseRepository || return $?
  pushVersion || return $?
  echo 'Release finished successfully'
  return 0
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

function finish_dry_run(){
  if [ "${DRY_RUN}" = true ] && [ "${DRY_RUN_BUMP_APPLIED:-false}" = true ]; then
    # Undo only a bump this run actually wrote. Errors are reported, not
    # swallowed; a failed restore is retried by the EXIT trap.
    if git checkout -- .; then
      DRY_RUN_BUMP_APPLIED=false
    else
      printf 'release: warning: could not restore the working tree after the dry-run bump\n' >&2
    fi
  fi
  if [ "${DRY_RUN}" = true ] && [ -n "${DRY_RUN_PREVIOUS_HEAD}" ]; then
    restore_checkout "${DRY_RUN_PREVIOUS_HEAD}" "${DRY_RUN_PREVIOUS_BRANCH}" || true
    DRY_RUN_PREVIOUS_HEAD=""
    DRY_RUN_PREVIOUS_BRANCH=""
  fi
}

if [ "${SELECTOR}" = false ]; then
  legacy_release
  exit $?
fi

if [ "${INFER_RESUME}" = true ]; then
  phase_resolve
  status=$?
  if [ "${status}" -ne 0 ]; then
    phase_failure resolve "exit ${status}"
    exit "${status}"
  fi
  infer_resume_phases
fi

# A dry run must leave the caller where it started even if a phase checked out
# the release commit.
if [ "${DRY_RUN}" = true ]; then
  DRY_RUN_PREVIOUS_HEAD=$(git rev-parse HEAD 2>/dev/null || true)
  DRY_RUN_PREVIOUS_BRANCH=$(current_branch 2>/dev/null || true)
fi

for selected_phase in "${SELECTED_PHASES[@]}"; do
  "phase_${selected_phase}"
  status=$?
  if [ "${status}" -ne 0 ]; then
    phase_failure "${selected_phase}" "exit ${status}"
    finish_dry_run
    exit "${status}"
  fi
done
finish_dry_run
exit 0
