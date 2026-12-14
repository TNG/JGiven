#!/usr/bin/env bash
# Hermetic tests for scripts/publishSite.sh and the legacy build-only wrappers.
#
# Local bare gh-pages repository, stub release-post helper and stubbed
# gradlew. No network, no Jekyll, no Gradle.

set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
PUBLISH="${SCRIPT_LOCATION}/../publishSite.sh"
source "${SCRIPT_LOCATION}/test_runner.sh"

# Tests must not depend on the caller's environment or a global git identity.
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE CI HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO
unset EMAIL GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
unset GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_COUNT
export GIT_CONFIG_NOSYSTEM=1

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

export HOME="${TEST_ROOT}/home"
export XDG_CONFIG_HOME="${TEST_ROOT}/xdg"
mkdir -p "${HOME}" "${XDG_CONFIG_HOME}"

BARE="${TEST_ROOT}/gh-pages.git"
SEED="${TEST_ROOT}/seed"
REMOTE_WORK="${TEST_ROOT}/remote-work"
git init -q --bare "${BARE}"
git init -q "${SEED}"
git -C "${SEED}" config user.name 'Test Author'
git -C "${SEED}" config user.email 'test@example.invalid'
git -C "${SEED}" checkout -q -b gh-pages
mkdir -p "${SEED}/_scripts" "${SEED}/_posts" "${SEED}/javadoc" \
  "${SEED}/userguide" "${SEED}/jgiven-report/html5" "${SEED}/snapshot/jgiven-report/html5"
cat > "${SEED}/_scripts/create_release_post.sh" <<'POST'
#!/usr/bin/env bash
set -u
version=$1
case "${version}" in
  9.9.9) echo 'post helper failed on purpose' >&2; exit 1 ;;
  8.8.8) exit 0 ;;
esac
printf -- '---\ntitle: v%s\n---\n' "${version}" \
  > "_posts/$(date +%Y-%m-%d)-v${version}-released.markdown"
POST
chmod +x "${SEED}/_scripts/create_release_post.sh"
printf 'old javadoc\n' > "${SEED}/javadoc/old.txt"
printf 'stale user guide page\n' > "${SEED}/userguide/stale.txt"
printf 'old report\n' > "${SEED}/jgiven-report/html5/old.txt"
printf 'old snapshot report\n' > "${SEED}/snapshot/jgiven-report/html5/old.txt"
printf -- '---\ntitle: welcome\n---\n' > "${SEED}/_posts/2020-01-01-welcome.markdown"
printf -- '---\ntitle: old release\n---\n' > "${SEED}/_posts/2020-01-01-v0.1.0-released.markdown"
git -C "${SEED}" add .
git -C "${SEED}" commit -q -m 'seed gh-pages'
git -C "${SEED}" remote add origin "${BARE}"
git -C "${SEED}" push -q origin gh-pages
git clone -q -b gh-pages "${BARE}" "${REMOTE_WORK}"
git -C "${REMOTE_WORK}" config user.name 'Test Author'
git -C "${REMOTE_WORK}" config user.email 'test@example.invalid'

# The caller repository mirrors the deployed monolith: it has local
# user.name/user.email and an origin pointing at the gh-pages remote, but no
# global identity and no shared config with the publisher's temp clone.
CALLER="${TEST_ROOT}/caller"
git init -q "${CALLER}"
git -C "${CALLER}" config user.name 'Monolith Actor'
git -C "${CALLER}" config user.email 'action@example.invalid'
git -C "${CALLER}" remote add origin "${BARE}"

# Content sources.
mkdir -p "${TEST_ROOT}/src/javadoc" "${TEST_ROOT}/src/userguide" \
  "${TEST_ROOT}/src/report" "${TEST_ROOT}/src/snapshot"
printf 'new javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
printf 'new user guide\n' > "${TEST_ROOT}/src/userguide/index.html"
printf 'new report\n' > "${TEST_ROOT}/src/report/index.html"
printf 'new snapshot report\n' > "${TEST_ROOT}/src/snapshot/index.html"

# A git wrapper that can move the remote once, on the first push, so the
# publisher's retry path is exercised deterministically. It also records every
# invocation so the tests can assert that no "git config" is issued.
REAL_GIT=$(command -v git)
mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/git" <<WRAPPER
#!/usr/bin/env bash
subcommand=""
args=("\$@")
index=0
while [ "\$index" -lt "\${#args[@]}" ]; do
  case "\${args[\$index]}" in
    -C|-c) index=\$((index + 2)) ;;
    -c*) index=\$((index + 1)) ;;
    --git-dir=*|--work-tree=*|--no-pager|--quiet) index=\$((index + 1)) ;;
    *) subcommand="\${args[\$index]}"; break ;;
  esac
done
printf 'subcmd=%s\nargs=%s\n' "\${subcommand}" "\$*" >> "\${GIT_CALLS:?}"
if [[ " \$* " == *" push "* ]] && [ ! -e "\${MOVE_MARKER:?}" ]; then
  touch "\${MOVE_MARKER}"
  "${REAL_GIT}" -C "\${REMOTE_WORK:?}" fetch -q origin
  "${REAL_GIT}" -C "\${REMOTE_WORK}" reset -q --hard origin/gh-pages
  "${REAL_GIT}" -C "\${REMOTE_WORK}" commit --allow-empty -q -m 'concurrent gh-pages commit'
  "${REAL_GIT}" -C "\${REMOTE_WORK}" push -q origin gh-pages
fi
exec "${REAL_GIT}" "\$@"
WRAPPER
chmod +x "${TEST_ROOT}/bin/git"
export PATH="${TEST_ROOT}/bin:${PATH}"
export GIT_CALLS="${TEST_ROOT}/git-calls"
export WRAPPER_GRADLE_CALLS="${TEST_ROOT}/wrapper-gradle-calls"
export REMOTE_WORK
export MOVE_MARKER="${TEST_ROOT}/move-marker"

function reset_git_state(){
  : > "${GIT_CALLS}"
  touch "${MOVE_MARKER}"
}

function publish(){
  (
    cd "${CALLER}" || exit 1
    bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages "$@" </dev/null
  )
}

function commit_count(){
  git --git-dir="${BARE}" rev-list --count gh-pages
}

function inspect(){
  rm -rf "${TEST_ROOT}/inspect"
  git clone -q -b gh-pages "${BARE}" "${TEST_ROOT}/inspect"
  printf '%s' "${TEST_ROOT}/inspect"
}

function test_publishes_one_commit_with_intended_paths(){
  reset_git_state
  local before after checkout
  before=$(commit_count)
  run_capture publish "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  after=$(commit_count)
  assert_equals "$((before + 1))" "${after}" "one commit"
  checkout=$(inspect)
  assert_file_exists "${checkout}/javadoc/index.html"
  assert_file_not_exists "${checkout}/javadoc/old.txt" "delete-then-copy"
  assert_file_exists "${checkout}/userguide/stale.txt" "untouched paths"
  assert_file_contains "${checkout}/javadoc/index.html" 'new javadoc'
  git -C "${checkout}" show --name-only --format= HEAD > "${TEST_ROOT}/changed"
  assert_file_contains "${TEST_ROOT}/changed" 'javadoc/index.html'
  assert_file_contains "${TEST_ROOT}/changed" 'javadoc/old.txt'
  if grep -q 'userguide' "${TEST_ROOT}/changed"; then
    printf 'unexpected path staged: userguide\n'
    return 1
  fi
}

function test_identical_rerun_makes_no_commit(){
  reset_git_state
  local before
  before=$(commit_count)
  run_capture publish "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_output_contains 'already up to date'
  assert_equals "${before}" "$(commit_count)" "no new commit"
}

function test_release_post_created_once(){
  reset_git_state
  local before checkout
  before=$(commit_count)
  run_capture publish --version=3.0.1 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_equals "$((before + 1))" "$(commit_count)" "post commit"
  checkout=$(inspect)
  if ! compgen -G "${checkout}/_posts/*-v3.0.1-released.markdown" >/dev/null; then
    printf 'expected a release post for 3.0.1\n'
    return 1
  fi
  before=$(commit_count)
  run_capture publish --version=3.0.1 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_output_contains 'already exists, skipping'
  assert_equals "${before}" "$(commit_count)" "no second post commit"
}

function test_existing_post_is_skipped_without_helper(){
  reset_git_state
  run_capture publish --version=0.1.0 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_output_contains 'already exists, skipping'
}

function test_failing_post_helper_is_hard_failure(){
  reset_git_state
  run_capture publish --version=9.9.9 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 5
}

function test_missing_post_after_helper_is_hard_failure(){
  reset_git_state
  run_capture publish --version=8.8.8 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 5
  assert_output_contains 'was not created'
}

function test_userguide_removes_stale_files(){
  reset_git_state
  local checkout
  run_capture publish "userguide=${TEST_ROOT}/src/userguide"
  assert_exit_code 0
  checkout=$(inspect)
  assert_file_exists "${checkout}/userguide/index.html"
  assert_file_not_exists "${checkout}/userguide/stale.txt" "stale user guide page removed"
}

function test_snapshot_report_keeps_its_target(){
  reset_git_state
  local checkout
  run_capture publish "snapshot-report=${TEST_ROOT}/src/snapshot"
  assert_exit_code 0
  checkout=$(inspect)
  assert_file_exists "${checkout}/snapshot/jgiven-report/html5/index.html"
  assert_file_not_exists "${checkout}/snapshot/jgiven-report/html5/old.txt"
  assert_file_exists "${checkout}/jgiven-report/html5" "release report untouched"
}

function test_report_keeps_its_target(){
  reset_git_state
  local checkout
  run_capture publish "report=${TEST_ROOT}/src/report"
  assert_exit_code 0
  checkout=$(inspect)
  assert_file_exists "${checkout}/jgiven-report/html5/index.html"
  assert_file_not_exists "${checkout}/jgiven-report/html5/old.txt"
  assert_file_exists "${checkout}/snapshot/jgiven-report/html5" "snapshot report untouched"
}

function test_dry_run_does_not_push(){
  reset_git_state
  local before
  printf 'dry run javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  before=$(commit_count)
  run_capture publish --dry-run --version=3.0.2 "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_output_contains 'dry run'
  assert_equals "${before}" "$(commit_count)" "dry run wrote nothing"
}

function test_rejected_push_retries_on_a_fresh_clone(){
  reset_git_state
  rm -f "${MOVE_MARKER}"
  local before checkout
  printf 'retry javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  before=$(commit_count)
  run_capture publish "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 0
  assert_output_contains 'retrying on a fresh clone'
  assert_equals "$((before + 2))" "$(commit_count)" "concurrent commit plus publication"
  assert_equals "$(git --git-dir="${BARE}" rev-parse refs/heads/gh-pages)" \
    "$(git -C "${CALLER}" rev-parse refs/heads/gh-pages)" "caller ref uses the final pushed sha"
  checkout=$(inspect)
  assert_file_exists "${checkout}/javadoc/index.html"
}

function test_no_git_config_and_no_credential_file(){
  reset_git_state
  printf 'changed javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0=core.quotePath
  export GIT_CONFIG_VALUE_0=false
  run_capture publish "javadoc=${TEST_ROOT}/src/javadoc"
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
  assert_exit_code 0
  # The publisher may set branch.<name>.remote/merge via
  # "git branch --set-upstream-to" (needed by the monolith's bare push), but it
  # must never invoke the "git config" subcommand or write credentials.
  if grep -Eq '^subcmd=config( |$)' "${GIT_CALLS}"; then
    printf 'publisher must not run git config:\n%s\n' "$(cat "${GIT_CALLS}")"
    return 1
  fi
  assert_file_not_exists "${HOME}/.git-credentials"
  assert_file_not_exists "${HOME}/.config/git/credentials"
  if find "${HOME}" -name '*credential*' -print -quit | grep -q .; then
    printf 'publisher left a credential file in HOME\n'
    return 1
  fi
}

function test_invalid_input(){
  reset_git_state
  run_capture publish "not-a-kind=${TEST_ROOT}/src/javadoc"
  assert_exit_code 2
  run_capture publish "javadoc=${TEST_ROOT}/does-not-exist"
  assert_exit_code 3
  run_capture publish
  assert_exit_code 2
}

function test_default_repo_resolves_origin(){
  reset_git_state
  local checkout
  printf 'default repo javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  default_publish(){
    ( cd "${CALLER}" && bash "${PUBLISH}" --branch=gh-pages \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture default_publish
  assert_exit_code 0 "output: ${last_output}"
  checkout=$(inspect)
  assert_file_contains "${checkout}/javadoc/index.html" 'default repo javadoc'
}

function test_repo_url_is_redacted_on_clone_failure(){
  reset_git_state
  local secret_url="https://user:sensitive-token@127.0.0.1:9/jgiven.git"
  run_capture publish --repo="${secret_url}" "javadoc=${TEST_ROOT}/src/javadoc"
  assert_exit_code 4
  assert_output_not_contains 'sensitive-token'
}

function test_explicit_author_identity(){
  reset_git_state
  local caller="${TEST_ROOT}/explicit-identity" checkout
  git init -q "${caller}"
  git -C "${caller}" remote add origin "${BARE}"
  printf 'explicit identity javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  explicit_publish(){
    ( cd "${caller}" && bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages \
      --author-name='Explicit Author' --author-email='explicit@example.invalid' \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture explicit_publish
  assert_exit_code 0 "output: ${last_output}"
  checkout=$(inspect)
  assert_equals 'Explicit Author <explicit@example.invalid>' \
    "$(git -C "${checkout}" log -1 --format='%an <%ae>')" "explicit commit identity"
}

function test_missing_identity_fails_actionably(){
  reset_git_state
  local caller="${TEST_ROOT}/no-identity"
  git init -q "${caller}"
  git -C "${caller}" remote add origin "${BARE}"
  printf 'no identity javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  no_identity_publish(){
    ( cd "${caller}" && bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture no_identity_publish
  assert_exit_code 2
  assert_output_contains 'no git author identity'
  assert_output_contains '--author-name'
}

function test_dry_run_does_not_require_identity(){
  reset_git_state
  local caller="${TEST_ROOT}/dry-run-no-identity"
  git init -q "${caller}"
  git -C "${caller}" remote add origin "${BARE}"
  printf 'dry run no identity\n' > "${TEST_ROOT}/src/javadoc/index.html"
  dry_run_publish(){
    ( cd "${caller}" && bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages --dry-run \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture dry_run_publish
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'dry run'
}

function test_wrapper_publish_then_monolith_post(){
  reset_git_state
  local caller="${TEST_ROOT}/monolith" checkout
  git init -q "${caller}"
  git -C "${caller}" config user.name 'Monolith Actor'
  git -C "${caller}" config user.email 'action@example.invalid'
  git -C "${caller}" remote add origin "${BARE}"
  # The local gh-pages branch already exists (from the initial clone) and has no
  # upstream, exactly like the deployed monolith's checkout before a release.
  git -C "${caller}" fetch -q origin gh-pages:gh-pages
  if git -C "${caller}" config --get branch.gh-pages.remote >/dev/null 2>&1; then
    printf 'precondition: local gh-pages must start without an upstream\n'
    return 1
  fi
  git -C "${caller}" config push.default simple
  cat > "${caller}/gradlew" <<'GRADLEW'
#!/usr/bin/env bash
if [ "${1:-}" = javadoc ]; then
  mkdir -p jgiven-core/build/docs/javadoc
  echo 'monolith javadoc' > jgiven-core/build/docs/javadoc/index.html
  exit 0
fi
exit 1
GRADLEW
  chmod +x "${caller}/gradlew"
  printf 'monolith javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  wrapper_publish(){
    ( cd "${caller}" && bash "${SCRIPT_LOCATION}/../publishJavadoc.sh" </dev/null )
  }
  run_capture wrapper_publish
  assert_exit_code 0 "output: ${last_output}"

  # The wrapper path must leave the caller's gh-pages ref at the pushed commit
  # and with an upstream, so the monolith's bare "git push" works.
  assert_equals "$(git --git-dir="${BARE}" rev-parse refs/heads/gh-pages)" \
    "$(git -C "${caller}" rev-parse refs/heads/gh-pages)" "caller gh-pages ref refreshed"
  assert_equals origin "$(git -C "${caller}" config --get branch.gh-pages.remote)" \
    "caller gh-pages upstream remote"
  assert_equals refs/heads/gh-pages "$(git -C "${caller}" config --get branch.gh-pages.merge)" \
    "caller gh-pages upstream merge ref"

  # Simulate the deployed monolith's final step exactly: no fetch, checkout,
  # commit, then a bare "git push" (no explicit refspec).
  git -C "${caller}" checkout -q -f gh-pages
  printf -- '---\ntitle: post\n---\n' \
    > "${caller}/_posts/2026-01-01-v9.9.9-released.markdown"
  git -C "${caller}" add _posts
  git -C "${caller}" commit -q -m 'Created post for release 9.9.9'
  run_capture git -C "${caller}" push
  assert_exit_code 0 "post push: ${last_output}"
  checkout=$(inspect)
  assert_file_exists "${checkout}/_posts/2026-01-01-v9.9.9-released.markdown"
  assert_file_exists "${checkout}/javadoc/index.html"
}

function test_divergent_local_gh_pages_is_not_moved(){
  reset_git_state
  local caller="${TEST_ROOT}/divergent" local_before
  git init -q "${caller}"
  git -C "${caller}" config user.name 'Local Developer'
  git -C "${caller}" config user.email 'local@example.invalid'
  git -C "${caller}" remote add origin "${BARE}"
  git -C "${caller}" fetch -q origin gh-pages:gh-pages
  git -C "${caller}" checkout -q gh-pages
  printf 'unpublished local work\n' > "${caller}/local-only.txt"
  git -C "${caller}" add local-only.txt
  git -C "${caller}" commit -q -m 'unpublished local work'
  local_before=$(git -C "${caller}" rev-parse HEAD)
  git -C "${caller}" checkout -q -B master gh-pages~1

  printf 'divergent javadoc\n' > "${TEST_ROOT}/src/javadoc/index.html"
  divergent_publish(){
    ( cd "${caller}" && bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture divergent_publish
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'has commits that are not on'
  assert_equals "${local_before}" "$(git -C "${caller}" rev-parse gh-pages)" \
    "the divergent local branch is not moved"
}

function test_current_gh_pages_branch_is_not_moved(){
  reset_git_state
  local caller="${TEST_ROOT}/on-gh-pages" local_before
  git init -q "${caller}"
  git -C "${caller}" config user.name 'Test Author'
  git -C "${caller}" config user.email 'test@example.invalid'
  git -C "${caller}" remote add origin "${BARE}"
  git -C "${caller}" fetch -q origin gh-pages:gh-pages
  git -C "${caller}" checkout -q gh-pages
  local_before=$(git -C "${caller}" rev-parse HEAD)
  printf 'on gh-pages\n' > "${TEST_ROOT}/src/javadoc/index.html"
  on_gh_pages_publish(){
    ( cd "${caller}" && bash "${PUBLISH}" --repo="${BARE}" --branch=gh-pages \
      "javadoc=${TEST_ROOT}/src/javadoc" </dev/null )
  }
  run_capture on_gh_pages_publish
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'is the current branch'
  assert_equals "${local_before}" "$(git -C "${caller}" rev-parse HEAD)" \
    "the checked-out branch is not moved"
}

function test_legacy_wrappers_build_only(){
  local cwd="${TEST_ROOT}/wrapper-cwd" out
  mkdir -p "${cwd}"
  cat > "${cwd}/gradlew" <<'GRADLEW'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${WRAPPER_GRADLE_CALLS:?}"
case "$1" in
  javadoc) mkdir -p jgiven-core/build/docs/javadoc; echo javadoc > jgiven-core/build/docs/javadoc/index.html ;;
  asciidoctor) mkdir -p build/docs/asciidoc; echo guide > build/docs/asciidoc/index.html ;;
  clean) mkdir -p jgiven-tests/build/reports/jgiven/html5; echo report > jgiven-tests/build/reports/jgiven/html5/index.html ;;
  *) echo "unexpected gradle invocation: $*" >&2; exit 1 ;;
esac
GRADLEW
  chmod +x "${cwd}/gradlew"
  reset_git_state

  # --build-only without --output must fail before the build starts.
  : > "${WRAPPER_GRADLE_CALLS}"
  run_capture bash -c "cd '${cwd}' && bash '${SCRIPT_LOCATION}/../publishJavadoc.sh' --build-only"
  assert_exit_code 2
  if [ -s "${GIT_CALLS}" ]; then
    printf 'build-only validation must not touch git\n'
    return 1
  fi
  if [ -s "${WRAPPER_GRADLE_CALLS}" ]; then
    printf 'build-only validation must not start a Gradle build\n'
    return 1
  fi

  out="${TEST_ROOT}/out-javadoc"
  run_capture bash -c "cd '${cwd}' && bash '${SCRIPT_LOCATION}/../publishJavadoc.sh' --build-only --output '${out}'"
  assert_exit_code 0
  assert_file_contains "${out}/index.html" javadoc

  out="${TEST_ROOT}/out-guide"
  run_capture bash -c "cd '${cwd}' && bash '${SCRIPT_LOCATION}/../publishAsciidoc.sh' --build-only --output '${out}'"
  assert_exit_code 0
  assert_file_contains "${out}/index.html" guide

  out="${TEST_ROOT}/out-report"
  run_capture bash -c "cd '${cwd}' && bash '${SCRIPT_LOCATION}/../publishJGivenReports.sh' --build-only --output '${out}'"
  assert_exit_code 0
  assert_file_contains "${out}/index.html" report

  out="${TEST_ROOT}/out-snapshot"
  run_capture bash -c "cd '${cwd}' && bash '${SCRIPT_LOCATION}/../publishJGivenSnapshotReports.sh' --build-only --output '${out}'"
  assert_exit_code 0
  assert_file_contains "${out}/index.html" report

  if [ -s "${GIT_CALLS}" ]; then
    printf 'build-only mode must not touch git:\n%s\n' "$(cat "${GIT_CALLS}")"
    return 1
  fi
}

run_tests \
  test_publishes_one_commit_with_intended_paths \
  test_identical_rerun_makes_no_commit \
  test_release_post_created_once \
  test_existing_post_is_skipped_without_helper \
  test_failing_post_helper_is_hard_failure \
  test_missing_post_after_helper_is_hard_failure \
  test_userguide_removes_stale_files \
  test_snapshot_report_keeps_its_target \
  test_report_keeps_its_target \
  test_dry_run_does_not_push \
  test_rejected_push_retries_on_a_fresh_clone \
  test_no_git_config_and_no_credential_file \
  test_invalid_input \
  test_default_repo_resolves_origin \
  test_explicit_author_identity \
  test_missing_identity_fails_actionably \
  test_dry_run_does_not_require_identity \
  test_wrapper_publish_then_monolith_post \
  test_divergent_local_gh_pages_is_not_moved \
  test_current_gh_pages_branch_is_not_moved \
  test_repo_url_is_redacted_on_clone_failure \
  test_legacy_wrappers_build_only
exit $?
