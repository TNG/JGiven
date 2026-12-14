#!/usr/bin/env bash
# Hermetic tests for scripts/release-preflight.sh.
#
# Uses a local bare repository for the tag and version-ordering checks and a
# stub curl on PATH for every network read. No network, no Gradle, no Maven.

set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
PREFLIGHT="${SCRIPT_LOCATION}/../release-preflight.sh"
source "${SCRIPT_LOCATION}/test_runner.sh"

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

mkdir -p "${TEST_ROOT}/bin" "${TEST_ROOT}/work"
cat > "${TEST_ROOT}/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Stub curl: records argv, stdin and whether the request carried an
# Authorization header, then answers from STUB_CURL_RESPONSES.
set -u
args_file=${STUB_CURL_ARGS:?}
printf '%s\n' "$@" >> "${args_file}"
input=""
if [ -n "${STUB_CURL_INPUT:-}" ]; then
  input=$(cat)
  printf '%s\n' "${input}" >> "${STUB_CURL_INPUT}"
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
auth=no
case "${input}" in
  *Authorization*) auth=yes ;;
esac
if [ -n "${STUB_CURL_LOG:-}" ]; then
  printf 'url=%s auth=%s\n' "${url}" "${auth}" >> "${STUB_CURL_LOG}"
fi
status=404
body=""
while IFS='|' read -r pattern code response; do
  [ -n "${pattern}" ] || continue
  if [[ "${url}" == *"${pattern}"* ]]; then
    status=${code}
    body=${response}
    break
  fi
done < "${STUB_CURL_RESPONSES:?}"
if [ -n "${output}" ]; then
  printf '%s' "${body}" > "${output}"
fi
if [ -n "${write_out}" ]; then
  printf '%s' "${status}"
fi
exit 0
STUB
chmod +x "${TEST_ROOT}/bin/curl"
export PATH="${TEST_ROOT}/bin:${PATH}"
export STUB_CURL_ARGS="${TEST_ROOT}/curl-args"
export STUB_CURL_INPUT="${TEST_ROOT}/curl-input"
export STUB_CURL_RESPONSES="${TEST_ROOT}/curl-responses"
export STUB_CURL_LOG="${TEST_ROOT}/curl-log"
: > "${STUB_CURL_ARGS}"
: > "${STUB_CURL_INPUT}"
: > "${STUB_CURL_LOG}"
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO

export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid

REPO="${TEST_ROOT}/origin.git"
git init -q --bare "${REPO}"
git -C "${TEST_ROOT}/work" init -q
git -C "${TEST_ROOT}/work" config user.name Test
git -C "${TEST_ROOT}/work" config user.email test@example.invalid
printf 'version=3.0.0\n' > "${TEST_ROOT}/work/gradle.properties"
printf '# Release v3.0.1\n\n* Changes\n' > "${TEST_ROOT}/work/CHANGELOG.md"
git -C "${TEST_ROOT}/work" add .
git -C "${TEST_ROOT}/work" commit -q -m 'initial'
git -C "${TEST_ROOT}/work" remote add origin "${REPO}"
git -C "${TEST_ROOT}/work" push -q origin HEAD:master
git -C "${TEST_ROOT}/work" tag v3.0.0
git -C "${TEST_ROOT}/work" push -q origin v3.0.0

function reset_responses(){
  : > "${STUB_CURL_RESPONSES}"
  : > "${STUB_CURL_LOG}"
}

function add_response(){
  printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "${STUB_CURL_RESPONSES}"
}

function default_absent_responses(){
  reset_responses
  add_response "repo1.maven.org" 404
  add_response "plugins.gradle.org" 404
  add_response "/releases/tags/" 404
  add_response "/contents/_posts" 404
}

function push_version_tag(){
  git -C "${TEST_ROOT}/work" tag -f "$1" >/dev/null
  git -C "${TEST_ROOT}/work" push -q -f origin "$1"
}

function preflight(){
  (
    cd "${TEST_ROOT}/work" || exit 1
    bash "${PREFLIGHT}" \
      --repo-url="${REPO}" \
      --changelog="${TEST_ROOT}/work/CHANGELOG.md" \
      "$@" </dev/null
  )
}

function test_all_absent_fresh_exits_0(){
  default_absent_responses
  run_capture preflight 3.0.1
  assert_exit_code 0
  assert_output_contains 'tag=absent'
  assert_output_contains 'central=absent'
  assert_output_contains 'plugin=absent'
  assert_output_contains 'github-release=absent'
  assert_output_contains 'post=absent'
  assert_output_contains 'changelog=present'
  assert_output_contains 'version-newer=ok'
}

function test_present_tag_in_fresh_mode_exits_1(){
  default_absent_responses
  push_version_tag v3.0.1
  run_capture preflight 3.0.1 tag
  assert_exit_code 1
  assert_output_contains 'tag=present'
}

function test_resumed_present_tag_is_an_observation(){
  default_absent_responses
  push_version_tag v3.0.1
  run_capture preflight --mode=resumed 3.0.1 tag version-newer
  assert_exit_code 0
  assert_output_contains 'tag=present'
  assert_output_contains 'version-newer=ok'
}

function test_unknown_state_fails_closed(){
  reset_responses
  add_response "repo1.maven.org" 500
  run_capture preflight 3.0.1 central
  assert_exit_code 2
  assert_output_contains 'central=unknown(http 500)'
}

function test_invalid_input_exits_3(){
  default_absent_responses
  run_capture preflight 'v3.0.1'
  assert_exit_code 3

  run_capture preflight 3.0.1 not-a-check
  assert_exit_code 3

  run_capture preflight --mode=weird 3.0.1
  assert_exit_code 3
}

function test_changelog_missing_exits_3(){
  default_absent_responses
  printf '# Release v9.9.9\n\n* Other\n' > "${TEST_ROOT}/missing-changelog.md"
  run_capture bash -c "cd '${TEST_ROOT}/work' && bash '${PREFLIGHT}' --repo-url='${REPO}' --changelog='${TEST_ROOT}/missing-changelog.md' 3.0.1 changelog </dev/null"
  assert_exit_code 3
  assert_output_contains 'changelog=missing'
}

function test_version_newer_refusal_exits_3(){
  default_absent_responses
  run_capture preflight 2.0.0 version-newer
  assert_exit_code 3
  assert_output_contains 'version-newer=not-newer'
}

function test_token_that_cannot_see_repository_is_unknown(){
  reset_responses
  add_response "api.github.com/repos/TNG/JGiven/releases" 200 '{}'
  add_response "/releases/tags/" 404
  add_response "/contents/_posts" 404
  add_response "api.github.com/repos/TNG/JGiven" 403 '{}'
  export GH_TOKEN=example-secret-token
  run_capture preflight 3.0.1 github-release post
  unset GH_TOKEN
  assert_exit_code 2
  assert_output_contains 'github-release=unknown(token-cannot-see-repo)'
  assert_output_contains 'post=unknown(token-cannot-see-repo)'
  assert_output_not_contains 'example-secret-token'
  if grep -q 'example-secret-token' "${STUB_CURL_ARGS}"; then
    printf 'token appeared in curl argv\n'
    return 1
  fi
  if grep -q 'example-secret-token' "${STUB_CURL_INPUT}"; then
    return 0
  fi
  printf 'token was not delivered through stdin\n'
  return 1
}

function test_visible_token_uses_api_states(){
  reset_responses
  add_response "/releases/tags/" 200 '{}'
  add_response "api.github.com/repos/TNG/JGiven" 200 '{}'
  export GH_TOKEN=example-secret-token
  run_capture preflight --mode=resumed 3.0.1 github-release
  unset GH_TOKEN
  assert_exit_code 0
  assert_output_contains 'github-release=present'
}

function test_post_present_and_absent(){
  reset_responses
  add_response "/contents/_posts" 200 '[{"name":"2020-01-01-v3.0.1-released.markdown"},{"name":"2019-01-01-v2.0.0-released.markdown"}]'
  run_capture preflight --mode=resumed 3.0.1 post
  assert_exit_code 0
  assert_output_contains 'post=present'

  reset_responses
  add_response "/contents/_posts" 200 '[{"name":"2019-01-01-v2.0.0-released.markdown"}]'
  run_capture preflight --mode=resumed 3.0.1 post
  assert_exit_code 0
  assert_output_contains 'post=absent'
}

function test_central_and_plugin_requests_are_unauthenticated(){
  reset_responses
  add_response "repo1.maven.org" 404
  add_response "plugins.gradle.org" 404
  add_response "api.github.com/repos/TNG/JGiven" 200 '{}'
  export GH_TOKEN=example-secret-token
  run_capture preflight 3.0.1 central plugin
  unset GH_TOKEN
  assert_exit_code 0 "output: ${last_output}"
  local central_line plugin_line visibility_line
  central_line=$(grep 'repo1.maven.org' "${STUB_CURL_LOG}" | tail -n 1)
  plugin_line=$(grep 'plugins.gradle.org' "${STUB_CURL_LOG}" | tail -n 1)
  visibility_line=$(grep 'api.github.com/repos/TNG/JGiven' "${STUB_CURL_LOG}" | head -n 1)
  assert_contains "${central_line}" 'auth=no' "Maven Central request"
  assert_contains "${plugin_line}" 'auth=no' "plugin portal request"
  assert_contains "${visibility_line}" 'auth=yes' "GitHub visibility request"
}

run_tests \
  test_all_absent_fresh_exits_0 \
  test_present_tag_in_fresh_mode_exits_1 \
  test_resumed_present_tag_is_an_observation \
  test_unknown_state_fails_closed \
  test_invalid_input_exits_3 \
  test_changelog_missing_exits_3 \
  test_version_newer_refusal_exits_3 \
  test_token_that_cannot_see_repository_is_unknown \
  test_central_and_plugin_requests_are_unauthenticated \
  test_visible_token_uses_api_states \
  test_post_present_and_absent
exit $?
