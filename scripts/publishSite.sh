#!/usr/bin/env bash
#
# publishSite.sh - publish site content to the gh-pages branch.
#
# Usage:
#   publishSite.sh [options] <kind>=<source-directory> [<kind>=<source-directory> ...]
#
# Content kinds and their gh-pages targets (owned here, not by callers):
#   javadoc=/path         -> javadoc/
#   userguide=/path       -> userguide/
#   report=/path          -> jgiven-report/html5/
#   snapshot-report=/path -> snapshot/jgiven-report/html5/
#
# Options:
#   --version=<x.y.z>   Release version; enables release-post creation. Optional
#                       for content-only publications (e.g. a javadoc rebuild).
#   --tag=<tag>         Tag shown in the default commit message (default v<version>).
#   --message=<text>    Commit message (default names the content kinds and tag).
#   --repo=<url>        Git remote to clone and push to (default: origin).
#   --branch=<name>     Branch to publish to (default: gh-pages).
#   --author-name=<n>   Commit author/committer name (default: caller git config).
#   --author-email=<e>  Commit author/committer email (default: caller git config).
#   --retries=<n>       Attempts after a rejected push (default: 3).
#   --retry-delay=<s>   Base delay in seconds between attempts (default: 5).
#   --dry-run           Assemble and print the diff summary, but do not push;
#                       no commit identity is required.
#   --help              Show this help.
#
# Behaviour:
#   * clones the branch into a fresh temporary directory on every attempt,
#     so the caller's working tree is never touched;
#   * replaces the whole directory owned by each content kind
#     (delete-then-copy, so stale files disappear);
#   * creates _posts/*-v<version>-released.markdown with the gh-pages
#     _scripts/create_release_post.sh only when no such post exists; a
#     missing post (no helper, or no post after the helper ran) is a hard
#     failure;
#   * stages only the touched paths and creates one commit per attempt;
#   * exits 0 without a commit when the result is already up to date;
#   * never force-pushes; on a rejected push it discards the clone and retries
#     against a fresh clone.
#
# Credentials: this script takes no token. It relies on the caller's
# process-scoped git configuration (GIT_CONFIG_* or GIT_ASKPASS) so the
# temporary clone inherits it. It never runs "git config" and writes no
# credential file.
#
# The temporary clone does not inherit the caller's local git config, so the
# commit identity is read from the caller (user.name/user.email, or
# --author-name/--author-email) and passed to the commit per command.
#
# After a successful publish the caller's local branch is fast-forwarded to the
# pushed commit and its upstream is set to <remote>/<branch>, so the deployed
# monolith's "git checkout gh-pages" + bare "git push" works. A divergent local
# branch with unpublished commits is left alone with a warning.
#
# Preconditions: "jekyll" must be installed for the real
# _scripts/create_release_post.sh (CI installs it). The caller must not rely
# on its own working tree.
#
# Exit codes:
#   0  published, or already up to date
#   2  invalid invocation
#   3  missing or empty source directory
#   4  clone failed
#   5  release post could not be created
#   6  commit failed
#   7  push rejected after all retries
#
# Environment:
#   GIT_CONFIG_COUNT/KEY_n/VALUE_n or GIT_ASKPASS  process-scoped git credentials
#   RELEASE=true is set for the post helper so it builds instead of serving.

set +x
set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=source_files/release_functions.sh
source "${SCRIPT_LOCATION}/source_files/release_functions.sh"
# shellcheck source=source_files/site_publish_functions.sh
source "${SCRIPT_LOCATION}/source_files/site_publish_functions.sh"

usage(){
  sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set +x$/d' -e '/^set -uo pipefail$/d'
}

fail(){
  printf 'publishSite: error: %s\n' "$1" >&2
  exit "${2:-2}"
}

VERSION=""
TAG=""
MESSAGE=""
REPO=origin
REQUESTED_REPO=origin
BRANCH=gh-pages
AUTHOR_NAME=""
AUTHOR_EMAIL=""
RETRIES=3
RETRY_DELAY=5
DRY_RUN=false
CONTENT_KINDS=()
CONTENT_SOURCES=()

while [ $# -gt 0 ]; do
  argument="$1"
  case "${argument}" in
    --version=*) VERSION=${argument#--version=} ;;
    --tag=*) TAG=${argument#--tag=} ;;
    --message=*) MESSAGE=${argument#--message=} ;;
    --repo=*)
      REPO=${argument#--repo=}
      REQUESTED_REPO=${REPO}
      ;;
    --branch=*) BRANCH=${argument#--branch=} ;;
    --author-name=*) AUTHOR_NAME=${argument#--author-name=} ;;
    --author-email=*) AUTHOR_EMAIL=${argument#--author-email=} ;;
    --retries=*) RETRIES=${argument#--retries=} ;;
    --retry-delay=*) RETRY_DELAY=${argument#--retry-delay=} ;;
    --dry-run) DRY_RUN=true ;;
    --help|-h) usage; exit 0 ;;
    --*) printf 'publishSite: error: unknown option %s\n' "${argument}" >&2; exit 2 ;;
    *)
      if [[ "${argument}" != *=* ]]; then
        printf "publishSite: error: expected <kind>=<directory>, got '%s'\n" "${argument}" >&2
        exit 2
      fi
      kind=${argument%%=*}
      source=${argument#*=}
      if ! site_content_target "${kind}" >/dev/null; then
        printf "publishSite: error: unknown content kind '%s'\n" "${kind}" >&2
        exit 2
      fi
      if [ -z "${source}" ] || [ ! -d "${source}" ]; then
        printf "publishSite: error: source directory '%s' for '%s' is missing\n" "${source}" "${kind}" >&2
        exit 3
      fi
      if [ -z "$(ls -A "${source}")" ]; then
        printf "publishSite: error: source directory '%s' for '%s' is empty\n" "${source}" "${kind}" >&2
        exit 3
      fi
      CONTENT_KINDS+=("${kind}")
      CONTENT_SOURCES+=("${source}")
      ;;
  esac
  shift
done

[ "${#CONTENT_KINDS[@]}" -gt 0 ] || fail "no content arguments given (e.g. javadoc=/path)" 2
case "${RETRIES}" in
  ''|*[!0-9]*) fail "--retries must be a positive integer" 2 ;;
esac
[ "${RETRIES}" -gt 0 ] || fail "--retries must be a positive integer" 2
case "${RETRY_DELAY}" in
  ''|*[!0-9]*) fail "--retry-delay must be a non-negative integer" 2 ;;
esac
if [ -n "${VERSION}" ] && ! version_is_well_formed "${VERSION}"; then
  fail "invalid version '${VERSION}'" 2
fi
if [ -z "${TAG}" ] && [ -n "${VERSION}" ]; then
  TAG="v${VERSION}"
fi

POST_NEEDED=false
if [ -n "${VERSION}" ]; then
  for kind in "${CONTENT_KINDS[@]}"; do
    if site_content_has_post "${kind}"; then
      POST_NEEDED=true
      break
    fi
  done
fi

if [ -z "${MESSAGE}" ]; then
  kinds_description=$(IFS=', '; printf '%s' "${CONTENT_KINDS[*]}")
  if [ -n "${TAG}" ]; then
    MESSAGE="Publish ${kinds_description} for ${TAG}"
  else
    MESSAGE="Publish ${kinds_description}"
  fi
fi

# The repository URL may contain credentials (the legacy monolith puts the PAT
# in its origin URL). It is never printed: errors show the branch only, and
# git output is filtered through redact_urls (from release_functions.sh).

# git clone does not resolve remote names: turn the default "origin" (or any
# configured remote) into its URL. An explicit URL or path is used unchanged.
if resolved_repo=$(git remote get-url "${REPO}" 2>/dev/null); then
  REPO="${resolved_repo}"
elif [ "${REPO}" = origin ]; then
  fail "could not resolve git remote 'origin'; run from a repository or pass --repo=<url>" 2
fi

# The caller's remote name is needed to set the local branch's upstream after a
# publish. Empty means the caller has no matching remote; the refresh then
# warns and skips instead of guessing.
REMOTE_NAME=""
if remote_name=$(site_resolve_remote_name "${REPO}" "${REQUESTED_REPO}"); then
  REMOTE_NAME="${remote_name}"
fi

# The temporary clone does not inherit the caller's local git config, so the
# commit identity is resolved lazily (only when a commit is actually written)
# and passed to the commit per command.
function resolve_author_identity(){
  if [ -z "${AUTHOR_NAME}" ] || [ -z "${AUTHOR_EMAIL}" ]; then
    # useConfigOnly disables git's OS-derived fallback identity, which would
    # silently attribute a release commit to the build machine.
    if ident=$(git -c user.useConfigOnly=true var GIT_AUTHOR_IDENT 2>/dev/null); then
      ident_name=${ident%% <*}
      ident_email=${ident#*<}
      ident_email=${ident_email%%>*}
      [ -n "${AUTHOR_NAME}" ] || AUTHOR_NAME=${ident_name}
      [ -n "${AUTHOR_EMAIL}" ] || AUTHOR_EMAIL=${ident_email}
    fi
  fi
  if [ -z "${AUTHOR_NAME}" ] || [ -z "${AUTHOR_EMAIL}" ]; then
    fail "no git author identity; set user.name/user.email in the caller repository or pass --author-name/--author-email" 2
  fi
}

WORK_DIRECTORIES=()
function cleanup(){
  local directory
  for directory in "${WORK_DIRECTORIES[@]:-}"; do
    [ -n "${directory}" ] && rm -rf "${directory}"
  done
}
trap cleanup EXIT

# Applies every content kind to the checkout in $1.
function apply_content(){
  local checkout="$1"
  local index kind source owner target
  for index in "${!CONTENT_KINDS[@]}"; do
    kind="${CONTENT_KINDS[$index]}"
    source="${CONTENT_SOURCES[$index]}"
    owner=$(site_content_owner "${kind}") || fail "unknown content kind '${kind}'" 2
    target=$(site_content_target "${kind}") || fail "unknown content kind '${kind}'" 2
    rm -rf "${checkout:?}/${owner}"
    mkdir -p "${checkout}/${target}" || fail "could not create ${target}" 3
    cp -a "${source}/." "${checkout}/${target}/" || fail "could not copy ${source} to ${target}" 3
  done
}

# Creates the release post when needed and confirms it exists afterwards.
function ensure_post(){
  local checkout="$1"
  [ "${POST_NEEDED}" = true ] || return 0
  if compgen -G "${checkout}/_posts/*-v${VERSION}-released.markdown" >/dev/null; then
    printf 'publishSite: release post for %s already exists, skipping\n' "${VERSION}"
    return 0
  fi
  if [ ! -f "${checkout}/_scripts/create_release_post.sh" ]; then
    printf 'publishSite: error: %s/_scripts/create_release_post.sh is missing\n' "${checkout}" >&2
    exit 5
  fi
  if ! ( cd "${checkout}" && RELEASE=true bash ./_scripts/create_release_post.sh "${VERSION}" ); then
    printf 'publishSite: error: release post helper failed for %s\n' "${VERSION}" >&2
    exit 5
  fi
  if ! compgen -G "${checkout}/_posts/*-v${VERSION}-released.markdown" >/dev/null; then
    printf 'publishSite: error: release post for %s was not created\n' "${VERSION}" >&2
    exit 5
  fi
  return 0
}

attempt=1
while [ "${attempt}" -le "${RETRIES}" ]; do
  work=$(mktemp -d "${TMPDIR:-/tmp}/jgiven-gh-pages.XXXXXX") || fail "could not create a temporary directory" 4
  WORK_DIRECTORIES+=("${work}")

  clone_output=""
  if ! clone_output=$(GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 --branch "${BRANCH}" "${REPO}" "${work}" 2>&1); then
    printf "publishSite: error: could not clone the gh-pages branch '%s'\n" "${BRANCH}" >&2
    printf '%s\n' "${clone_output}" | redact_urls >&2
    exit 4
  fi

  apply_content "${work}"
  ensure_post "${work}"

  owners=()
  for kind in "${CONTENT_KINDS[@]}"; do
    owners+=("$(site_content_owner "${kind}")")
  done
  if [ "${POST_NEEDED}" = true ]; then
    owners+=("_posts")
  fi
  git -C "${work}" add -A -- "${owners[@]}" || fail "could not stage the publication" 6

  if git -C "${work}" diff --cached --quiet; then
    printf 'publishSite: gh-pages is already up to date for %s\n' "${TAG:-the requested content}"
    published_sha=$(git -C "${work}" rev-parse HEAD)
    printf 'published_sha=%s reason=up-to-date\n' "${published_sha}"
    site_update_local_branch "${REMOTE_NAME}" "${BRANCH}" "${published_sha}"
    exit 0
  fi

  printf 'publishSite: planned changes for %s:\n' "${TAG:-the requested content}"
  git -C "${work}" diff --cached --stat

  if [ "${DRY_RUN}" = true ]; then
    printf 'publishSite: dry run, would commit with message: %s\n' "${MESSAGE}"
    printf "publishSite: dry run, would push to the gh-pages branch '%s'\n" "${BRANCH}"
    exit 0
  fi

  resolve_author_identity

  if ! git -C "${work}" -c user.name="${AUTHOR_NAME}" -c user.email="${AUTHOR_EMAIL}" \
    commit --quiet -m "${MESSAGE}"; then
    printf 'publishSite: error: could not create the gh-pages commit\n' >&2
    exit 6
  fi

  push_output=""
  if push_output=$(GIT_TERMINAL_PROMPT=0 git -C "${work}" push --quiet origin "HEAD:${BRANCH}" 2>&1); then
    published_sha=$(git -C "${work}" rev-parse HEAD)
    printf 'publishSite: published %s to %s\n' "${TAG:-the requested content}" "${BRANCH}"
    printf 'published_sha=%s\n' "${published_sha}"
    site_update_local_branch "${REMOTE_NAME}" "${BRANCH}" "${published_sha}"
    exit 0
  fi

  printf 'publishSite: push to %s rejected (attempt %d/%d), retrying on a fresh clone\n' \
    "${BRANCH}" "${attempt}" "${RETRIES}" >&2
  if [ -n "${push_output}" ]; then
    printf '%s\n' "${push_output}" | redact_urls >&2
  fi
  rm -rf "${work}"
  if [ "${attempt}" -lt "${RETRIES}" ]; then
    sleep $((attempt * RETRY_DELAY))
  fi
  attempt=$((attempt + 1))
done

printf 'publishSite: error: could not push to %s after %d attempts\n' "${BRANCH}" "${RETRIES}" >&2
exit 7
