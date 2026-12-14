#!/usr/bin/env bash
# Guards the one canonical version grammar and ordering, and the artifact-state
# mapping shared by release.sh and release-preflight.sh.

set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=../source_files/release_functions.sh
source "${SCRIPT_LOCATION}/../source_files/release_functions.sh"
source "${SCRIPT_LOCATION}/test_runner.sh"

# Tests must not depend on the caller's environment.
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE CI HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO

function test_accepts_well_formed_versions(){
  local version
  for version in "3.0.1" "3.0.1-RC1" "3.0.1-beta.2" "1.00.1" "0.14.0" \
    "1.2.3-SNAPSHOT" "1.2.3-alpha-1" "1.2.3-RC.1"; do
    verify_version_present_and_formatted "${version}" ||
      { printf 'expected valid version %s\n' "${version}"; return 1; }
  done
}

function test_rejects_malformed_versions(){
  local version status
  for version in "v3.0.1" "3.0" "3.0.1-" "1..2" ".." "3.0.1-rc_1" "" ".1.2" \
    "1.2." "1.2.3-RC." "1.2.3-RC..1" "1.2.3/RC" "1.2.3 RC"; do
    if verify_version_present_and_formatted "${version}" 2>/dev/null; then
      status=0
    else
      status=$?
    fi
    if [ "${status}" -ne 12 ]; then
      printf "expected '%s' to be rejected with 12, got %s\n" "${version}" "${status}"
      return 1
    fi
  done
}

function test_missing_version_returns_11(){
  local status
  if verify_version_present_and_formatted 2>/dev/null; then
    status=0
  else
    status=$?
  fi
  assert_equals 11 "${status}" "missing version"
}

function test_version_compare_numeric_triple(){
  assert_equals -1 "$(version_compare 2.9.9 3.0.0)" "lower triple"
  assert_equals 1 "$(version_compare 3.0.10 3.0.9)" "numeric, not lexical"
  assert_equals 0 "$(version_compare 1.00.1 1.0.1)" "leading zeros"
  assert_equals 0 "$(version_compare 3.0.1 3.0.1)" "equal"
}

function test_version_compare_release_beats_prerelease(){
  assert_equals 1 "$(version_compare 3.0.1 3.0.1-RC1)" "release is newer"
  assert_equals -1 "$(version_compare 3.0.1-RC1 3.0.1)" "prerelease is older"
}

function test_version_compare_prerelease_ordering(){
  assert_equals 1 "$(version_compare 3.0.1-RC1 3.0.1-beta.2)" "RC1 > beta.2"
  assert_equals 1 "$(version_compare 3.0.1-RC2 3.0.1-RC10)" "RC2 > RC10"
  assert_equals 0 "$(version_compare 3.0.1-RC1 3.0.1-rc1)" "case-insensitive"
  assert_equals 0 "$(version_compare 3.0.1-rc.1 3.0.1-rc-1)" "dot and hyphen equivalent"
  assert_equals -1 "$(version_compare 3.0.1-RC1 3.0.1-RC1.1)" "shorter prefix sorts lower"
  assert_equals 1 "$(version_compare 3.0.1-RC1.1 3.0.1-RC1)" "longer list sorts higher"
  assert_equals -1 "$(version_compare 3.0.1-2 3.0.1-10)" "numeric identifiers"
}

function test_version_is_newer(){
  version_is_newer 3.0.1 3.0.0 || { printf '3.0.1 should be newer than 3.0.0\n'; return 1; }
  if version_is_newer 3.0.0 3.0.1; then
    printf '3.0.0 should not be newer than 3.0.1\n'
    return 1
  fi
  if version_is_newer 3.0.1 3.0.1; then
    printf 'equal versions are not newer\n'
    return 1
  fi
}

function test_version_from_gradle_properties(){
  local file
  file=$(mktemp)
  printf 'version=3.0.1\nother=value\n' > "${file}"
  assert_equals 3.0.1 "$(version_from_gradle_properties "${file}")"
  rm -f "${file}"
}

function test_artifact_state_mapping(){
  assert_equals present "$(artifact_state_for_status 200)"
  assert_equals absent "$(artifact_state_for_status 404)"
  assert_equals 'unknown(http 403)' "$(artifact_state_for_status 403)"
  assert_equals 'unknown(http 500)' "$(artifact_state_for_status 500)"
  assert_equals 'unknown(http 000)' "$(artifact_state_for_status 000)"
}

function runner_failure_fixture(){
  return 1
}

function test_runner_returns_nonzero_on_failure(){
  if ( run_tests runner_failure_fixture ) >/dev/null 2>&1; then
    printf 'run_tests must return non-zero when a test fails\n'
    return 1
  fi
  return 0
}

function test_failed_assertion_aborts_the_test(){
  local marker
  marker=$(mktemp)
  rm -f "${marker}"
  # Run in a child process so run_tests is a simple command there (inside an
  # if/|| context bash would disable the set -e that makes assertions abort).
  run_capture bash -c '
    source "$1"
    fixture(){
      assert_equals 1 2 "deliberate assertion failure"
      printf "continued\n" > "$2"
      return 0
    }
    run_tests fixture >/dev/null 2>&1
  ' _ "${SCRIPT_LOCATION}/test_runner.sh" "${marker}"
  assert_exit_code 1 "the runner must fail on a failed assertion"
  if [ -e "${marker}" ]; then
    rm -f "${marker}"
    printf 'execution continued after a failed assertion\n'
    return 1
  fi
  rm -f "${marker}"
  return 0
}

run_tests \
  test_accepts_well_formed_versions \
  test_rejects_malformed_versions \
  test_missing_version_returns_11 \
  test_version_compare_numeric_triple \
  test_version_compare_release_beats_prerelease \
  test_version_compare_prerelease_ordering \
  test_version_is_newer \
  test_version_from_gradle_properties \
  test_artifact_state_mapping \
  test_runner_returns_nonzero_on_failure \
  test_failed_assertion_aborts_the_test
exit $?
