#!/usr/bin/env bash
# Hermetic tests for scripts/release.sh (phase driver and the legacy order).
#
# A local bare origin, a stubbed gradlew/mvn/curl and a fixture repository
# without Gradle, Maven or network access.

set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
RELEASE_SCRIPT="${SCRIPT_LOCATION}/../release.sh"
# shellcheck source=../source_files/helper_functions.sh
source "${SCRIPT_LOCATION}/../source_files/helper_functions.sh"
source "${SCRIPT_LOCATION}/test_runner.sh"

# Tests must not depend on the caller's environment.
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE CI HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}"

ORIGIN="${TEST_ROOT}/origin.git"
REPO="${TEST_ROOT}/repo"
export ORIGIN
git init -q --bare "${ORIGIN}"
git init -q "${REPO}"
git -C "${REPO}" checkout -q -b master

# Every file updateAllVersionInformation rewrites, generated from the shared
# list so the fixture cannot drift from production.
while IFS= read -r file; do
  mkdir -p "${REPO}/$(dirname "${file}")"
  case "${file}" in
    *.sbt) printf 'jgivenVersion = "3.0.0"\n' > "${REPO}/${file}" ;;
    *.xml) printf '<jgiven.version>3.0.0</jgiven.version>\n' > "${REPO}/${file}" ;;
    *) printf 'version=3.0.0\n' > "${REPO}/${file}" ;;
  esac
done < <(version_bump_files)

printf "include ':jgiven-android'\n" > "${REPO}/settings.gradle"
{
  printf '# Release v3.0.0\n\n* initial\n'
  printf '\n# Release v2.0.0\n\n* Older release\n'
  for minor in $(seq 1 20); do
    printf '\n# Release v3.0.%d\n\n* Changes for 3.0.%d\n' "${minor}" "${minor}"
  done
} > "${REPO}/CHANGELOG.md"

cat > "${REPO}/gradlew" <<'GRADLEW'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GRADLE_CALLS:?}"
if [ "${1:-}" = --quiet ] && [ "${2:-}" = projects ]; then
  printf 'projects-env RELEASE=%s ANDROID_SDK_ROOT=%s\n' "${RELEASE:-}" "${ANDROID_SDK_ROOT:-}" >> "${GRADLE_CALLS}"
  if [ "${RELEASE:-}" != true ]; then
    echo 'RELEASE is not true; :jgiven-android would be dropped' >&2
    exit 1
  fi
  if [ -e "${PUBLISH_STATE:?}/no-android" ]; then
    exit 0
  fi
  if [ -n "${ANDROID_SDK_ROOT:-}" ] && grep -q -- ':jgiven-android' settings.gradle; then
    echo ':jgiven-android'
  fi
  exit 0
fi
if [ "${1:-}" = publishToMavenLocal ]; then
  publish_version=$(sed -n 's/^version=//p' gradle.properties | head -n 1)
  printf 'publishToMavenLocal-version=%s\n' "${publish_version}" >> "${GRADLE_CALLS}"
fi
if [ "${1:-}" = --no-parallel ] && [ "${2:-}" = test ] &&
  [ -e "${PUBLISH_STATE:?}/fail-verify" ]; then
  echo 'verify failed on purpose' >&2
  exit 1
fi
for argument in "$@"; do
  case "${argument}" in
    publishAllPublicationsToMavenCentralRepository)
      mkdir -p "${PUBLISH_STATE:?}"
      version=$(sed -n 's/^version=//p' gradle.properties | head -n 1)
      printf '%s\n' "${version}" > "${PUBLISH_STATE}/central"
      git --git-dir="${ORIGIN:?}" rev-parse -q --verify refs/heads/master \
        > "${PUBLISH_STATE}/origin-master-at-central-publish" 2>/dev/null || true
      if git rev-parse -q --verify "refs/tags/v${version}" >/dev/null; then
        printf 'yes\n' > "${PUBLISH_STATE}/tag-at-central-publish"
      else
        printf 'no\n' > "${PUBLISH_STATE}/tag-at-central-publish"
      fi
      ;;
    jgiven-gradle-plugin:publishPlugins)
      mkdir -p "${PUBLISH_STATE:?}"
      version=$(sed -n 's/^version=//p' gradle.properties | head -n 1)
      printf '%s\n' "${version}" > "${PUBLISH_STATE}/plugin"
      if [ -f "${GRADLE_USER_HOME}/gradle.properties" ]; then
        cp "${GRADLE_USER_HOME}/gradle.properties" "${PUBLISH_STATE}/plugin-properties"
        stat -c '%a' "${GRADLE_USER_HOME}/gradle.properties" > "${PUBLISH_STATE}/plugin-properties-mode"
      fi
      if [ -e "${PUBLISH_STATE}/fail-plugin" ]; then
        exit 1
      fi
      ;;
  esac
done
exit 0
GRADLEW
chmod +x "${REPO}/gradlew"

git -C "${REPO}" add .
git -C "${REPO}" commit -q -m 'initial'
git -C "${REPO}" remote add origin "${ORIGIN}"
git -C "${REPO}" push -q origin master
git -C "${REPO}" tag v3.0.0
git -C "${REPO}" push -q origin v3.0.0

mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/mvn" <<'MVN'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MVN_CALLS:?}"
exit 0
MVN
cat > "${TEST_ROOT}/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CURL_CALLS:?}"
if [ -n "${CURL_STDIN:-}" ]; then
  cat >> "${CURL_STDIN}"
fi
url=""
output=""
write_out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output|-o) output=$2; shift ;;
    --write-out|-w) write_out=$2; shift ;;
    --max-time|-H|-K) shift ;;
    http://*|https://*) url=$1 ;;
  esac
  shift
done
status=404
if [[ "${url}" == *jgiven-core* ]] && [ -f "${PUBLISH_STATE:?}/central" ]; then
  requested=$(printf '%s' "${url}" | sed -n 's#.*/jgiven-core/\([^/]*\)/.*#\1#p')
  if [ -n "${requested}" ] && [ "$(cat "${PUBLISH_STATE}/central")" = "${requested}" ]; then
    status=200
  fi
fi
if [[ "${url}" == *plugins.gradle.org* ]] && [ -f "${PUBLISH_STATE}/plugin" ]; then
  requested=$(printf '%s' "${url}" | sed -n 's#.*gradle\.plugin/\([^/]*\)/.*#\1#p')
  if [ -n "${requested}" ] && [ "$(cat "${PUBLISH_STATE}/plugin")" = "${requested}" ]; then
    status=200
  fi
fi
if [ -n "${output}" ] && [ "${output}" != /dev/null ]; then
  : > "${output}"
fi
if [ -n "${write_out}" ]; then
  printf '%s' "${status}"
fi
exit 0
CURL
chmod +x "${TEST_ROOT}/bin/mvn" "${TEST_ROOT}/bin/curl"
export PATH="${TEST_ROOT}/bin:${PATH}"

export ANDROID_SDK_ROOT="${TEST_ROOT}/android-sdk"
export ORG_GRADLE_PROJECT_signingKey=test-signing-key
export ORG_GRADLE_PROJECT_signingPassword=test-signing-password
export ORG_GRADLE_PROJECT_mavenCentralUsername=test-central-user
export ORG_GRADLE_PROJECT_mavenCentralPassword=test-central-password
export GRADLE_PLUGIN_RELEASE_KEY=test-plugin-key
export GRADLE_PLUGIN_RELEASE_SECRET=test-plugin-secret
export GRADLE_USER_HOME="${TEST_ROOT}/gradle-home"
export GRADLE_CALLS="${TEST_ROOT}/gradle-calls"
export MVN_CALLS="${TEST_ROOT}/mvn-calls"
export CURL_CALLS="${TEST_ROOT}/curl-calls"
export CURL_STDIN="${TEST_ROOT}/curl-stdin"
export PUBLISH_STATE="${TEST_ROOT}/publish-state"
export UPSTREAM_URL="${ORIGIN}"
export RELEASE_PUBLISH_WAIT_ATTEMPTS=2
export RELEASE_PUBLISH_WAIT_SECONDS=0
export CI=true
mkdir -p "${GRADLE_USER_HOME}" "${PUBLISH_STATE}"
: > "${GRADLE_CALLS}"
: > "${MVN_CALLS}"
: > "${CURL_CALLS}"
: > "${CURL_STDIN}"

function reset_calls(){
  : > "${GRADLE_CALLS}"
  : > "${MVN_CALLS}"
  : > "${CURL_CALLS}"
  : > "${CURL_STDIN}"
}

function run_release(){
  ( cd "${REPO}" && bash "${RELEASE_SCRIPT}" "$@" </dev/null )
}

function run_release_in(){
  local directory=$1
  shift
  ( cd "${directory}" && bash "${RELEASE_SCRIPT}" "$@" </dev/null )
}

function origin_master(){
  git --git-dir="${ORIGIN}" rev-parse refs/heads/master
}

function origin_tag(){
  git --git-dir="${ORIGIN}" rev-parse -q --verify "refs/tags/$1^{commit}"
}

function restore_master(){
  git -C "${REPO}" checkout -q master
  git -C "${REPO}" reset -q --hard origin/master
  git -C "${REPO}" clean -qfd
}

function sync_master(){
  git -C "${REPO}" fetch -q origin
  restore_master
}

function test_resolve_fresh(){
  reset_calls
  run_capture run_release --version=3.0.1 --phase=resolve
  assert_exit_code 0
  assert_output_contains 'mode=fresh'
  assert_output_contains "base_sha=$(origin_master)"
  assert_output_contains 'release_sha=none'
}

function test_full_phased_run(){
  reset_calls
  run_capture run_release --version=3.0.1 --through=publish
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'phase=bump result=updated'
  assert_output_contains 'phase=verify result=ok'
  assert_output_contains 'phase=tag result=created'
  assert_output_contains 'phase=push result=pushed'
  assert_output_contains 'phase=publish central=published'
  assert_equals "$(origin_tag v3.0.1)" "$(origin_master)" "atomic push of commit and tag"
  assert_equals 3.0.1 "$(git -C "${REPO}" show refs/tags/v3.0.1:gradle.properties | sed -n 's/^version=//p')"
  assert_file_exists "${PUBLISH_STATE}/central"
  assert_file_exists "${PUBLISH_STATE}/plugin"
  assert_file_not_exists "${GRADLE_USER_HOME}/gradle.properties" "temporary property file removed"
  if grep -q 'test-plugin-key\|test-plugin-secret' "${GRADLE_CALLS}"; then
    printf 'plugin secret appeared in gradlew argv\n'
    return 1
  fi
  local central_line test_line
  central_line=$(grep -n 'publishAllPublicationsToMavenCentralRepository' "${GRADLE_CALLS}" | head -n 1 | cut -d: -f1)
  test_line=$(grep -n -- '--no-parallel test' "${GRADLE_CALLS}" | head -n 1 | cut -d: -f1)
  if [ -z "${central_line}" ] || [ -z "${test_line}" ] || [ "${test_line}" -ge "${central_line}" ]; then
    printf 'expected the test suite to run before the Central publication\n'
    return 1
  fi
}

function test_rerun_every_phase_noops(){
  reset_calls
  local before
  before=$(origin_master)
  run_capture run_release --version=3.0.1 --resume
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'mode=resumed'
  assert_output_contains 'resume: mode=resumed inferred=precheck,push,publish'
  assert_output_contains 'phase=bump result=skipped reason=resumed-tag'
  assert_output_contains 'phase=verify result=skipped reason=resumed'
  assert_output_contains 'phase=tag result=skipped reason=resumed-tag'
  assert_output_contains 'phase=push result=noop'
  assert_output_contains 'central=present result=skipped'
  assert_output_contains 'plugin=present result=skipped'
  assert_equals "${before}" "$(origin_master)" "no branch movement"
}

function test_resume_fresh_dry_run_infers_all_phases(){
  sync_master
  reset_calls
  local before
  before=$(origin_master)
  run_capture run_release --version=3.0.8 --resume --dry-run
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'resume: mode=fresh inferred=precheck,bump,verify,tag,push,publish'
  assert_output_contains 'phase=bump result=dry-run'
  assert_output_contains 'phase=tag result=dry-run'
  assert_output_contains 'result=dry-run'
  assert_file_contains "${GRADLE_CALLS}" 'publishToMavenLocal-version=3.0.8'
  assert_equals "${before}" "$(origin_master)" "dry run did not push"
  assert_equals "" "$(git -C "${REPO}" status --porcelain)" "dry run left no local changes"
}

function test_fresh_dry_run_applies_version_for_verify(){
  sync_master
  reset_calls
  local before
  before=$(origin_master)
  run_capture run_release --version=3.0.8 --through=verify --dry-run
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'phase=bump result=dry-run version=3.0.8'
  assert_file_contains "${GRADLE_CALLS}" 'publishToMavenLocal-version=3.0.8'
  assert_file_contains "${GRADLE_CALLS}" '-Pversion=3.0.8'
  assert_file_contains "${MVN_CALLS}" '-Djgiven.version=3.0.8'
  assert_equals "" "$(git -C "${REPO}" status --porcelain)" "dry run restored the tree"
  assert_equals "" "$(git -C "${REPO}" rev-parse -q --verify refs/tags/v3.0.8)" "dry run created no tag"
  assert_equals "${before}" "$(origin_master)" "dry run did not push"
}

function test_failed_dry_run_restores_the_bumped_tree(){
  sync_master
  reset_calls
  touch "${PUBLISH_STATE}/fail-verify"
  run_capture run_release --version=3.0.8 --through=verify --dry-run
  rm -f "${PUBLISH_STATE}/fail-verify"
  assert_exit_code 30 "output: ${last_output}"
  assert_equals "" "$(git -C "${REPO}" status --porcelain)" \
    "failed dry run restored the bumped tree"
  assert_equals "" "$(git -C "${REPO}" rev-parse -q --verify refs/tags/v3.0.8)" \
    "failed dry run created no tag"
}

function test_resume_after_branch_moved(){
  reset_calls
  printf 'post-release change\n' > "${REPO}/README.md"
  git -C "${REPO}" add README.md
  git -C "${REPO}" commit -q -m 'advance master after the release'
  git -C "${REPO}" push -q origin master
  local release_sha
  release_sha=$(origin_tag v3.0.1)

  run_capture run_release --version=3.0.1 --phase=publish
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'mode=resumed'
  assert_output_contains "release_sha=${release_sha}"
  assert_output_contains 'central=present result=skipped'
  assert_equals "${release_sha}" "$(git -C "${REPO}" rev-parse HEAD)" "publishes from the tag"
  restore_master
}

function test_resumed_precheck_selects_the_release_commit(){
  reset_calls
  local temp_origin="${TEST_ROOT}/precheck-origin.git"
  local clone="${TEST_ROOT}/precheck-source" advanced
  rm -rf "${temp_origin}" "${clone}"
  git clone -q --bare "${ORIGIN}" "${temp_origin}"
  git clone -q "${temp_origin}" "${clone}"
  git -C "${clone}" checkout -q master
  # The advanced master drops :jgiven-android; only the release commit T has
  # it, so a precheck of master would fail with 17 while a precheck of T passes.
  sed -i "/jgiven-android/d" "${clone}/settings.gradle"
  git -C "${clone}" add settings.gradle
  git -C "${clone}" -c user.name=Test -c user.email=test@example.invalid \
    commit -q -m 'drop android after the release'
  git -C "${clone}" push -q origin master
  advanced=$(git -C "${clone}" rev-parse HEAD)

  run_capture bash -c "cd '${clone}' && UPSTREAM_URL='${temp_origin}' \
    bash '${RELEASE_SCRIPT}' --version=3.0.1 --phase=precheck"
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'phase=precheck result=ok mode=resumed'
  assert_equals "${advanced}" "$(git -C "${clone}" rev-parse HEAD)" \
    "precheck restored the caller HEAD"
  assert_equals master "$(git -C "${clone}" symbolic-ref --short HEAD)" \
    "precheck restored the caller branch"
}

function test_resume_dry_run_restores_head(){
  sync_master
  reset_calls
  local before_head before_branch
  before_head=$(git -C "${REPO}" rev-parse HEAD)
  before_branch=$(git -C "${REPO}" symbolic-ref --short HEAD)
  run_capture run_release --version=3.0.1 --resume --dry-run
  assert_exit_code 0 "output: ${last_output}"
  assert_equals "${before_head}" "$(git -C "${REPO}" rev-parse HEAD)" \
    "dry run restored HEAD"
  assert_equals "${before_branch}" "$(git -C "${REPO}" symbolic-ref --short HEAD)" \
    "dry run restored the branch"
}

function test_resume_rejects_a_stale_local_tag(){
  sync_master
  reset_calls
  local real
  real=$(origin_tag v3.0.1)
  git -C "${REPO}" tag -f v3.0.1 "$(git -C "${REPO}" rev-list --max-parents=0 HEAD)" >/dev/null
  run_capture run_release --version=3.0.1 --phase=publish
  git -C "${REPO}" tag -f v3.0.1 "${real}" >/dev/null
  assert_exit_code 19 "output: ${last_output}"
  assert_output_contains 'stale local tag'
}

function test_rerun_after_failure_between_tag_and_push(){
  reset_calls
  run_capture run_release --version=3.0.2 --through=tag
  assert_exit_code 0
  assert_output_contains 'phase=tag result=created'
  if [ -n "$(origin_tag v3.0.2)" ]; then
    printf 'the tag must not be pushed before the push phase\n'
    return 1
  fi
  reset_calls
  run_capture run_release --version=3.0.2 --through=push
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'phase=bump result=noop'
  assert_output_contains 'phase=tag result=noop'
  assert_output_contains 'phase=push result=pushed'
  assert_equals "$(origin_tag v3.0.2)" "$(origin_master)"
}

function test_dry_run_does_not_push(){
  reset_calls
  local before
  before=$(origin_master)
  run_capture run_release --version=3.0.8 --through=push --dry-run
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'result=dry-run'
  assert_file_contains "${GRADLE_CALLS}" 'publishToMavenLocal-version=3.0.8'
  assert_equals "${before}" "$(origin_master)" "dry run did not push"
  assert_equals "" "$(git -C "${REPO}" status --porcelain)" "dry run left no local changes"
  assert_equals "" "$(git -C "${REPO}" rev-parse -q --verify refs/tags/v3.0.8)" "dry run created no local tag"
  if [ -n "$(origin_tag v3.0.8)" ]; then
    printf 'dry run pushed a tag\n'
    return 1
  fi
  restore_master
  git -C "${REPO}" tag -d v3.0.8 >/dev/null 2>&1 || true
}

function test_publish_in_fresh_mode_refuses_wrong_checkout(){
  sync_master
  reset_calls
  run_capture run_release --version=9.9.9 --phase=publish
  assert_exit_code 34 "output: ${last_output}"
  assert_output_contains 'refusing to publish'
  assert_output_contains 'carries version'
  if grep -q 'publishAllPublicationsToMavenCentralRepository' "${GRADLE_CALLS}"; then
    printf 'publish must not start before the checkout version check\n'
    return 1
  fi
  if [ -f "${PUBLISH_STATE}/central" ] && [ "$(cat "${PUBLISH_STATE}/central")" = 9.9.9 ]; then
    printf 'a wrong publication was attempted\n'
    return 1
  fi
}

function test_non_newer_version_refused(){
  reset_calls
  run_capture run_release --version=2.0.0 --phase=precheck
  assert_exit_code 15 "output: ${last_output}"
  assert_output_contains 'not newer'
}

function test_dirty_tree_refused(){
  reset_calls
  printf 'dirty\n' >> "${REPO}/README.md"
  run_capture run_release --version=3.0.9 --phase=precheck
  assert_exit_code 14
  restore_master
}

function test_dry_run_with_dirty_tree_keeps_the_edit(){
  sync_master
  reset_calls
  printf 'precious local edit\n' >> "${REPO}/README.md"
  local before
  before=$(cat "${REPO}/README.md")
  run_capture run_release --version=3.0.8 --through=publish --dry-run
  assert_exit_code 14 "output: ${last_output}"
  assert_equals "${before}" "$(cat "${REPO}/README.md")" \
    "a dirty-tree dry-run refusal must not discard the edit"
  git -C "${REPO}" checkout -- README.md
}

function test_dry_run_with_wrong_base_sha_keeps_the_tree(){
  sync_master
  reset_calls
  printf 'local edit for a wrong base\n' >> "${REPO}/README.md"
  local before root
  before=$(cat "${REPO}/README.md")
  root=$(git -C "${REPO}" rev-list --max-parents=0 HEAD)
  run_capture run_release --version=3.0.8 --through=publish --dry-run --base-sha="${root}"
  assert_exit_code 19 "output: ${last_output}"
  assert_equals "${before}" "$(cat "${REPO}/README.md")" \
    "a wrong base-sha dry-run refusal must not discard the edit"
  git -C "${REPO}" checkout -- README.md
}

function test_missing_android_refused(){
  reset_calls
  local saved=${ANDROID_SDK_ROOT}
  unset ANDROID_SDK_ROOT
  run_capture run_release --version=3.0.9 --phase=precheck
  export ANDROID_SDK_ROOT=${saved}
  assert_exit_code 17 "output: ${last_output}"
}

function test_tag_elsewhere_refused(){
  reset_calls
  git -C "${REPO}" tag v3.0.9 "$(git -C "${REPO}" rev-list --max-parents=0 HEAD)"
  run_capture run_release --version=3.0.9 --through=tag
  assert_exit_code 18 "output: ${last_output}"
  assert_output_contains 'already exists'
  git -C "${REPO}" tag -d v3.0.9 >/dev/null 2>&1 || true
  restore_master
}

function test_non_ancestor_tag_refused(){
  reset_calls
  git -C "${REPO}" checkout -q -b unrelated master~2
  git -C "${REPO}" commit -q --allow-empty -m 'unrelated history'
  git -C "${REPO}" tag v3.0.10
  git -C "${REPO}" push -q origin v3.0.10
  git -C "${REPO}" checkout -q master
  run_capture run_release --version=3.0.10 --phase=resolve
  assert_exit_code 19 "output: ${last_output}"
  assert_output_contains 'not an ancestor'
  git -C "${REPO}" tag -d v3.0.10 >/dev/null 2>&1 || true
  git --git-dir="${ORIGIN}" tag -d v3.0.10 >/dev/null 2>&1 || true
  git -C "${REPO}" branch -D unrelated >/dev/null 2>&1 || true
}

function test_invalid_tag_shape_refused(){
  reset_calls
  git -C "${REPO}" tag v3.0.11 "$(git -C "${REPO}" rev-list --max-parents=0 HEAD)"
  git -C "${REPO}" push -q origin v3.0.11
  run_capture run_release --version=3.0.11 --phase=resolve
  assert_exit_code 19 "output: ${last_output}"
  assert_output_contains 'does not carry version=3.0.11'
  git -C "${REPO}" tag -d v3.0.11 >/dev/null 2>&1 || true
  git --git-dir="${ORIGIN}" tag -d v3.0.11 >/dev/null 2>&1 || true
}

function test_supplied_base_sha_mismatch_refused(){
  reset_calls
  run_capture run_release --version=3.0.12 --through=push
  assert_exit_code 0 "output: ${last_output}"
  local root
  root=$(git -C "${REPO}" rev-list --max-parents=0 HEAD)
  run_capture run_release --version=3.0.12 --phase=resolve --base-sha="${root}"
  assert_exit_code 19 "output: ${last_output}"
  assert_output_contains 'not the supplied base'
}

function test_legacy_decline_exits_nonzero_without_success(){
  reset_calls
  local clone="${TEST_ROOT}/legacy-decline"
  git clone -q "${ORIGIN}" "${clone}"
  git -C "${clone}" checkout -q master
  local before
  before=$(origin_master)
  if last_output=$(cd "${clone}" && printf 'n' | CI=false bash "${RELEASE_SCRIPT}" 3.0.13 2>&1); then
    last_status=0
  else
    last_status=$?
  fi
  assert_exit_code 13
  assert_output_not_contains 'Release finished successfully'
  assert_output_contains 'aborted'
  assert_equals "${before}" "$(origin_master)" "decline did not push"
  if [ -n "$(origin_tag v3.0.13)" ]; then
    printf 'decline pushed a tag\n'
    return 1
  fi
}

function test_legacy_default_order(){
  reset_calls
  local clone="${TEST_ROOT}/legacy-accept" before
  git clone -q "${ORIGIN}" "${clone}"
  git -C "${clone}" checkout -q master
  before=$(origin_master)
  last_output=$(cd "${clone}" && CI=true bash "${RELEASE_SCRIPT}" 3.0.13 2>&1)
  last_status=$?
  assert_exit_code 0 "output: ${last_output}"
  assert_output_contains 'Release finished successfully'
  assert_equals "$(origin_tag v3.0.13)" "$(origin_master)" "legacy atomic push"
  assert_equals "${before}" "$(cat "${PUBLISH_STATE}/origin-master-at-central-publish" 2>/dev/null)" \
    "Central was published before the branch push"
  assert_not_equals "${before}" "$(origin_master)" "the branch push happened after publication"
  assert_equals yes "$(cat "${PUBLISH_STATE}/tag-at-central-publish" 2>/dev/null)" \
    "the tag exists before the Central publication"
  assert_file_not_exists "${GRADLE_USER_HOME}/gradle.properties"
  if grep -q -- '-Pgradle.publish' "${GRADLE_CALLS}"; then
    printf 'plugin credentials must not be passed with -P\n'
    return 1
  fi
}

function test_precheck_verifies_release_env_and_android_module(){
  sync_master
  reset_calls
  run_capture run_release --version=3.0.14 --phase=precheck
  assert_exit_code 0 "output: ${last_output}"
  assert_file_contains "${GRADLE_CALLS}" 'projects-env RELEASE=true'

  touch "${PUBLISH_STATE}/no-android"
  run_capture run_release --version=3.0.14 --phase=precheck
  rm -f "${PUBLISH_STATE}/no-android"
  assert_exit_code 17 "output: ${last_output}"
  assert_output_contains 'not an included project'
}

function test_dropped_android_module_refused(){
  reset_calls
  local temp_origin="${TEST_ROOT}/android-origin.git"
  local clone="${TEST_ROOT}/android-clone"
  git clone -q --bare "${ORIGIN}" "${temp_origin}"
  git clone -q "${temp_origin}" "${clone}"
  git -C "${clone}" checkout -q master
  sed -i "/jgiven-android/d" "${clone}/settings.gradle"
  git -C "${clone}" add settings.gradle
  git -C "${clone}" commit -q -m 'drop the android module'
  git -C "${clone}" push -q origin master
  if last_output=$(cd "${clone}" && UPSTREAM_URL="${temp_origin}" \
    bash "${RELEASE_SCRIPT}" --version=3.0.14 --phase=precheck 2>&1); then
    last_status=0
  else
    last_status=$?
  fi
  assert_exit_code 17 "output: ${last_output}"
  assert_output_contains 'not an included project'
}

function test_bump_failure_returns_20(){
  sync_master
  reset_calls
  rm -f "${REPO}/example-projects/junit5/gradle.properties"
  run_capture run_release --version=3.0.16 --phase=bump
  assert_exit_code 20 "output: ${last_output}"
  assert_output_contains 'phase=bump result=failed reason=exit 20'
  sync_master
}

function test_git_errors_do_not_leak_token_urls(){
  local repo="${TEST_ROOT}/leaky"
  git init -q "${repo}"
  printf 'version=3.0.0\n' > "${repo}/gradle.properties"
  git -C "${repo}" -c user.name=Test -c user.email=test@example.invalid add gradle.properties
  git -C "${repo}" -c user.name=Test -c user.email=test@example.invalid commit -q -m initial
  git -C "${repo}" remote add origin \
    'https://user:sensitive-token@127.0.0.1:9/jgiven.git'
  run_capture bash -c "cd '${repo}' && bash '${RELEASE_SCRIPT}' --version=3.0.1 --phase=resolve"
  assert_exit_code 19 "output: ${last_output}"
  assert_output_not_contains 'sensitive-token'
}

function test_rejected_push_returns_25(){
  sync_master
  reset_calls
  local hook="${ORIGIN}/hooks/pre-receive"
  printf '#!/bin/sh\nexit 1\n' > "${hook}"
  chmod +x "${hook}"
  run_capture run_release --version=3.0.14 --through=push
  rm -f "${hook}"
  assert_exit_code 25 "output: ${last_output}"
  assert_equals "" "$(origin_tag v3.0.14)" "rejected push did not create a remote tag"
  git -C "${REPO}" tag -d v3.0.14 >/dev/null 2>&1 || true
  sync_master
}

function test_publish_failure_cleans_property_file(){
  sync_master
  reset_calls
  touch "${PUBLISH_STATE}/fail-plugin"
  run_capture run_release --version=3.0.15 --through=publish
  rm -f "${PUBLISH_STATE}/fail-plugin"
  assert_exit_code 23 "output: ${last_output}"
  assert_file_exists "${PUBLISH_STATE}/plugin-properties" "the plugin property file existed"
  assert_equals 600 "$(cat "${PUBLISH_STATE}/plugin-properties-mode")" "mode-0600"
  assert_file_not_exists "${GRADLE_USER_HOME}/gradle.properties" "property file removed on failure"
}

run_tests \
  test_resolve_fresh \
  test_full_phased_run \
  test_rerun_every_phase_noops \
  test_resume_fresh_dry_run_infers_all_phases \
  test_fresh_dry_run_applies_version_for_verify \
  test_failed_dry_run_restores_the_bumped_tree \
  test_resume_after_branch_moved \
  test_resumed_precheck_selects_the_release_commit \
  test_resume_dry_run_restores_head \
  test_resume_rejects_a_stale_local_tag \
  test_rerun_after_failure_between_tag_and_push \
  test_dry_run_does_not_push \
  test_publish_in_fresh_mode_refuses_wrong_checkout \
  test_non_newer_version_refused \
  test_dirty_tree_refused \
  test_dry_run_with_dirty_tree_keeps_the_edit \
  test_dry_run_with_wrong_base_sha_keeps_the_tree \
  test_missing_android_refused \
  test_tag_elsewhere_refused \
  test_non_ancestor_tag_refused \
  test_invalid_tag_shape_refused \
  test_supplied_base_sha_mismatch_refused \
  test_legacy_decline_exits_nonzero_without_success \
  test_legacy_default_order \
  test_precheck_verifies_release_env_and_android_module \
  test_dropped_android_module_refused \
  test_bump_failure_returns_20 \
  test_git_errors_do_not_leak_token_urls \
  test_rejected_push_returns_25 \
  test_publish_failure_cleans_property_file
exit $?
