#!/usr/bin/env bash

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=./helper_functions.sh
source "${SCRIPT_LOCATION}"/../source_files/helper_functions.sh
source "${SCRIPT_LOCATION}"/test_runner.sh

# Tests must not depend on the caller's environment.
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE CI HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO

# Each test assigns this global so its EXIT trap (which fires after the
# function has returned, in the test subshell) can still see the path.
TEST_FILE=""

test_update_version_replaces_version_property_in_file() {
  TEST_FILE=$(mktemp)
  trap 'rm -f "${TEST_FILE}"' EXIT
  printf 'version=0.x\n' > "${TEST_FILE}"
  update_version '1.0' "${TEST_FILE}"
  assert_file_contains "${TEST_FILE}" 'version=1.0'
}

test_update_version_replaces_version_property_in_scala_files(){
  TEST_FILE=$(mktemp)
  trap 'rm -f "${TEST_FILE}"' EXIT
  printf 'jgivenVersion = 0.x\n' > "${TEST_FILE}"
  update_scala_version '1.0' "${TEST_FILE}"
  assert_file_contains "${TEST_FILE}" 'jgivenVersion = "1.0"'
}

test_update_version_replaces_version_in_pom(){
  TEST_FILE=$(mktemp)
  trap 'rm -f "${TEST_FILE}"' EXIT
  printf '<jgiven.version>0.x</jgiven.version>\n' > "${TEST_FILE}"
  update_maven_version '1.0' "${TEST_FILE}"
  assert_file_contains "${TEST_FILE}" '<jgiven.version>1.0</jgiven.version>'
}

test_update_version_fails_if_property_not_in_file() {
  TEST_FILE=$(mktemp)
  trap 'rm -f "${TEST_FILE}"' EXIT
  printf 'venison=0.x\n' > "${TEST_FILE}"
  run_capture update_version '1.0' "${TEST_FILE}"
  if [ "${last_status}" -lt 1 ]; then
    printf 'expected update_version to fail, got exit %s\n' "${last_status}"
    return 1
  fi
}

run_tests "test_update_version_fails_if_property_not_in_file" \
"test_update_version_replaces_version_property_in_file" \
"test_update_version_replaces_version_property_in_scala_files" \
"test_update_version_replaces_version_in_pom"
exit $?
