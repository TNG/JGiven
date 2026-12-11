#!/usr/bin/env bash
#
# Target-path and build-output knowledge for gh-pages publication.
#
# This file is the single place that knows where a content kind lives on the
# gh-pages branch and where the corresponding build produces it. publishSite.sh
# uses the target paths; the legacy publish*.sh wrappers use the build outputs.

# Returns 0 for a release content kind (javadoc, userguide, report) that is
# accompanied by a release post, non-zero for snapshot-report.
function site_content_has_post(){
  case "$1" in
    javadoc|userguide|report) return 0 ;;
    *) return 1 ;;
  esac
}

# The top-level path on gh-pages owned by a content kind. The whole directory
# is replaced (delete-then-copy) on every publication.
function site_content_owner(){
  case "$1" in
    javadoc) printf '%s' javadoc ;;
    userguide) printf '%s' userguide ;;
    report) printf '%s' jgiven-report ;;
    snapshot-report) printf '%s' snapshot/jgiven-report ;;
    *) return 1 ;;
  esac
}

# The directory the content is copied into (inside the owner).
function site_content_target(){
  case "$1" in
    javadoc) printf '%s' javadoc ;;
    userguide) printf '%s' userguide ;;
    report) printf '%s' jgiven-report/html5 ;;
    snapshot-report) printf '%s' snapshot/jgiven-report/html5 ;;
    *) return 1 ;;
  esac
}

# The Gradle task(s) that build a content kind, in the repository root.
function site_build_task(){
  case "$1" in
    javadoc) printf '%s' javadoc ;;
    userguide) printf '%s' asciidoctor ;;
    report|snapshot-report) printf '%s' 'clean build' ;;
    *) return 1 ;;
  esac
}

# The directory (relative to the repository root) the build writes.
function site_build_output(){
  case "$1" in
    javadoc) printf '%s' jgiven-core/build/docs/javadoc ;;
    userguide) printf '%s' build/docs/asciidoc ;;
    report|snapshot-report) printf '%s' jgiven-tests/build/reports/jgiven/html5 ;;
    *) return 1 ;;
  esac
}

# Finds the caller's remote name for the repository that was just published.
# The requested value wins when it is a configured remote; otherwise a remote
# whose URL equals the published URL is used (preferring origin). Returns
# non-zero when no remote matches, so callers warn/skip instead of guessing.
function site_resolve_remote_name(){
  local repo_url=$1 requested=$2 name url
  if [ -n "${requested}" ] && git remote get-url "${requested}" >/dev/null 2>&1; then
    printf '%s' "${requested}"
    return 0
  fi
  if url=$(git remote get-url origin 2>/dev/null) && [ "${url}" = "${repo_url}" ]; then
    printf '%s' origin
    return 0
  fi
  while IFS= read -r name; do
    [ "${name}" = origin ] && continue
    url=$(git remote get-url "${name}" 2>/dev/null) || continue
    if [ "${url}" = "${repo_url}" ]; then
      printf '%s' "${name}"
      return 0
    fi
  done < <(git remote 2>/dev/null)
  return 1
}

# Updates the caller repository's local branch to the commit just published and
# points it at the remote branch as upstream. The deployed monolith relies on
# both: its last step checks out gh-pages without fetching and ends with a bare
# "git push", which needs an upstream under push.default=simple.
#
# The fetch only updates the remote-tracking ref. The local branch is moved
# only when it is absent, already at the published commit, or a strict ancestor
# of it; a divergent branch with unpublished commits is left alone with a
# warning. Skipped when the branch is checked out or the caller is not a git
# repository. No credential is written; only branch.<name>.* config is set.
function site_update_local_branch(){
  local remote=$1 branch=$2 sha=$3 current local_sha
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    return 0
  fi
  if [ -z "${remote}" ]; then
    printf 'publishSite: warning: could not determine the caller remote; not updating %s\n' \
      "${branch}" >&2
    return 0
  fi
  current=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [ "${current}" = "${branch}" ]; then
    printf 'publishSite: warning: %s is the current branch; not updating the local ref or its upstream\n' \
      "${branch}" >&2
    return 0
  fi
  if ! GIT_TERMINAL_PROMPT=0 git fetch --quiet "${remote}" \
    "+refs/heads/${branch}:refs/remotes/${remote}/${branch}" 2>/dev/null; then
    printf 'publishSite: warning: could not fetch %s/%s; not updating the local ref\n' \
      "${remote}" "${branch}" >&2
    return 0
  fi
  local_sha=$(git rev-parse -q --verify "refs/heads/${branch}" 2>/dev/null || true)
  if [ -n "${local_sha}" ] && [ "${local_sha}" != "${sha}" ]; then
    if ! git merge-base --is-ancestor "${local_sha}" "${sha}" 2>/dev/null; then
      printf 'publishSite: warning: local %s has commits that are not on %s/%s; not moving it\n' \
        "${branch}" "${remote}" "${branch}" >&2
      return 0
    fi
  fi
  if ! git update-ref "refs/heads/${branch}" "${sha}" 2>/dev/null; then
    printf 'publishSite: warning: could not update the local %s ref\n' "${branch}" >&2
    return 0
  fi
  if ! git branch --set-upstream-to="${remote}/${branch}" "${branch}" >/dev/null 2>&1; then
    printf 'publishSite: warning: could not set the upstream for %s\n' "${branch}" >&2
    return 0
  fi
  return 0
}
