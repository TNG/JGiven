#!/usr/bin/env bash
#
# Tiny test harness shared by the script suites.
#
# run_tests <test-function>...
#   Runs each function in a subshell under "set -e", prints one line per test
#   and returns non-zero when any test failed. A failed assertion aborts that
#   test immediately (the rest of the test does not run).
#
# Assertion helpers (use inside a test function):
#   run_capture <command>...         sets last_output and last_status
#   assert_exit_code <n> [text]      last_status equals n
#   assert_output_contains <text>    last_output contains text
#   assert_output_not_contains <text>
#   assert_equals <expected> <actual> [text]
#   assert_not_equals <expected> <actual> [text]
#   assert_contains <haystack> <needle> [text]
#   assert_file_exists <path> [text]
#   assert_file_not_exists <path> [text]
#   assert_file_contains <path> <text>
#
# Suites are written with "set -uo pipefail". Expected non-zero commands must
# go through run_capture (or an "if"/"||" context); everything else aborts the
# test on failure.

function _assert_fail(){
  printf 'ASSERTION FAILED: %s\n' "$*" >&2
  return 1
}

function assert_equals(){
  local expected=$1 actual=$2 message=${3:-}
  if [ "${actual}" = "${expected}" ]; then
    return 0
  fi
  _assert_fail "expected [${expected}], got [${actual}]${message:+ (${message})}"
}

function assert_not_equals(){
  local unexpected=$1 actual=$2 message=${3:-}
  if [ "${actual}" != "${unexpected}" ]; then
    return 0
  fi
  _assert_fail "did not expect [${actual}]${message:+ (${message})}"
}

function assert_contains(){
  local haystack=$1 needle=$2 message=${3:-}
  if [[ "${haystack}" == *"${needle}"* ]]; then
    return 0
  fi
  _assert_fail "expected output to contain [${needle}]${message:+ (${message})}; got [${haystack}]"
}

function assert_output_contains(){
  assert_contains "${last_output:-}" "$1" "${2:-}"
}

function assert_output_not_contains(){
  local needle=$1 message=${2:-}
  if [[ "${last_output:-}" != *"${needle}"* ]]; then
    return 0
  fi
  _assert_fail "expected output not to contain [${needle}]${message:+ (${message})}; got [${last_output}]"
}

function assert_exit_code(){
  local expected=$1 message=${2:-}
  if [ "${last_status:-}" -eq "${expected}" ]; then
    return 0
  fi
  _assert_fail "expected exit code ${expected}, got ${last_status:-<unset>}${message:+ (${message})}; output [${last_output:-}]"
}

function assert_file_exists(){
  local path=$1 message=${2:-}
  if [ -e "${path}" ]; then
    return 0
  fi
  _assert_fail "expected file to exist: ${path}${message:+ (${message})}"
}

function assert_file_not_exists(){
  local path=$1 message=${2:-}
  if [ ! -e "${path}" ]; then
    return 0
  fi
  _assert_fail "expected file not to exist: ${path}${message:+ (${message})}"
}

function assert_file_contains(){
  local path=$1 needle=$2 message=${3:-}
  if [ -f "${path}" ] && grep -q -- "${needle}" "${path}"; then
    return 0
  fi
  _assert_fail "expected ${path} to contain [${needle}]${message:+ (${message})}"
}

function run_capture(){
  # "if" keeps set -e in the calling test from aborting on the expected
  # non-zero status we want to capture.
  if last_output=$("$@" 2>&1); then
    last_status=0
  else
    last_status=$?
  fi
  return 0
}

function run_tests(){
  if [ $# -lt 1 ]; then
    printf 'No tests to run!\n' >&2
    return 1
  fi
  local total_tests=0
  local failed_tests=0
  local test test_response test_status
  for test in "$@"; do
    total_tests=$((total_tests + 1))
    # Run each test in a subshell with set -e so a failed assertion or an
    # unexpected non-zero command aborts the test instead of being ignored.
    # The command substitution is deliberately not an "if" condition: set -e
    # is ignored in a condition context.
    test_response=$( set -e; "${test}" 2>&1 )
    test_status=$?
    if [ "${test_status}" -eq 0 ]; then
      printf "Test '%s' succeeded\n" "${test}"
    else
      failed_tests=$((failed_tests + 1))
      printf "Test '%s' FAILED (exit %d)\n" "${test}" "${test_status}" >&2
      if [ -n "${test_response}" ]; then
        printf '%s\n' "${test_response}" >&2
      fi
    fi
  done
  printf 'Ran Tests: %2d successful, %2d failed, %2d total\n' \
    "$((total_tests - failed_tests))" "${failed_tests}" "${total_tests}"
  [ "${failed_tests}" -eq 0 ]
}
