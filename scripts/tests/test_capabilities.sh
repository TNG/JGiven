#!/usr/bin/env bash
# Tests for the capability contract (scripts/release-capabilities) and its
# read path (scripts/show-release-capabilities.sh).

set -uo pipefail

SCRIPT_LOCATION=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
SCRIPTS="${SCRIPT_LOCATION}/.."
READER="${SCRIPTS}/show-release-capabilities.sh"
DATA="${SCRIPTS}/release-capabilities"
source "${SCRIPT_LOCATION}/test_runner.sh"

# Tests must not depend on the caller's environment.
unset GH_TOKEN RELEASE_TOKEN GITHUB_TOKEN RELEASE CI HTTP_TIMEOUT UPSTREAM_URL UPSTREAM_REPO

# The capability contract this repository ships. Every declared token must map
# to a real, executable script on disk and every contract script must be
# declared; the inventory check also fails for an unclassified new script.
declare -A ENTRY_POINTS=(
  [preflight]="release-preflight.sh"
  [release-phases]="release.sh"
  [site-publish]="publishSite.sh"
  [docs-report]="publishJGivenReports.sh"
  [build-javadoc]="publishJavadoc.sh"
  [build-userguide]="publishAsciidoc.sh"
  [build-report]="publishJGivenReports.sh"
  [github-release]="publishReleaseOnGithub.sh"
)
CONTRACT_SCRIPTS=(
  release-preflight.sh
  release.sh
  publishSite.sh
  publishJGivenReports.sh
  publishJavadoc.sh
  publishAsciidoc.sh
  publishReleaseOnGithub.sh
)
# User-facing or helper scripts that are deliberately not part of the
# cross-repo contract.
INTERNAL_SCRIPTS=(
  local_android_release_with_version.sh
  local_release_with_version.sh
  publishJGivenSnapshotReports.sh
  show-release-capabilities.sh
  validate_poms.sh
)

function declared_tokens(){
  sed -e 's/#.*//' -e 's/[[:space:]]//g' "${DATA}" | grep -v '^$'
}

function test_every_declared_capability_has_an_entry_point(){
  local token entry
  while IFS= read -r token; do
    [ -n "${token}" ] || continue
    entry="${ENTRY_POINTS[$token]:-}"
    if [ -z "${entry}" ]; then
      printf 'declared capability %s has no known entry point\n' "${token}"
      return 1
    fi
    assert_file_exists "${SCRIPTS}/${entry}" "entry point for ${token}"
    if [ ! -x "${SCRIPTS}/${entry}" ]; then
      printf 'entry point %s for %s is not executable\n' "${entry}" "${token}"
      return 1
    fi
  done < <(declared_tokens)
}

function test_every_entry_point_is_declared(){
  local token entry declared
  declared=$(declared_tokens)
  for token in "${!ENTRY_POINTS[@]}"; do
    if ! printf '%s\n' "${declared}" | grep -qxF "${token}"; then
      printf 'entry point for %s is not declared in release-capabilities\n' "${token}"
      return 1
    fi
  done
}

function test_contract_scripts_are_declared(){
  local script token found
  for script in "${CONTRACT_SCRIPTS[@]}"; do
    found=false
    for token in "${!ENTRY_POINTS[@]}"; do
      if [ "${ENTRY_POINTS[$token]}" = "${script}" ]; then
        found=true
        break
      fi
    done
    if [ "${found}" != true ]; then
      printf 'contract script %s has no capability token\n' "${script}"
      return 1
    fi
  done
}

function test_script_inventory_is_classified(){
  local file base
  for file in "${SCRIPTS}"/*.sh; do
    base=$(basename "${file}")
    if ! printf '%s\n' "${CONTRACT_SCRIPTS[@]}" "${INTERNAL_SCRIPTS[@]}" | grep -qxF "${base}"; then
      printf 'unclassified script in scripts/: %s\n' "${base}"
      return 1
    fi
  done
  for base in "${CONTRACT_SCRIPTS[@]}" "${INTERNAL_SCRIPTS[@]}"; do
    if [ ! -f "${SCRIPTS}/${base}" ]; then
      printf 'listed script does not exist: %s\n' "${base}"
      return 1
    fi
  done
}

function test_data_file_has_no_duplicates(){
  local duplicates
  duplicates=$(declared_tokens | sort | uniq -d)
  if [ -n "${duplicates}" ]; then
    printf 'duplicate capabilities: %s\n' "${duplicates}"
    return 1
  fi
}

function make_repo(){
  local repo
  repo=$(mktemp -d "${TEST_ROOT}/repo.XXXXXX")
  git -C "${repo}" init -q
  git -C "${repo}" -c user.name=Test -c user.email=test@example.invalid \
    commit --allow-empty -q -m old
  printf '%s' "${repo}"
}

function test_reader_reports_no_capabilities_on_an_old_commit(){
  local repo
  repo=$(make_repo)
  run_capture bash -c "cd '${repo}' && bash '${READER}' --commit=HEAD"
  assert_exit_code 1 "old commit"
  assert_output_contains 'no capabilities'
  assert_equals "" "$(git -C "${repo}" status --porcelain)" "reader has no side effects"
}

function test_reader_rejects_an_unknown_revision(){
  local repo
  repo=$(make_repo)
  run_capture bash -c "cd '${repo}' && bash '${READER}' --commit=does-not-exist"
  assert_exit_code 2 "unknown revision"
  assert_output_contains 'unknown revision'
}

function test_reader_prints_capabilities_from_a_commit(){
  local repo
  repo=$(make_repo)
  mkdir -p "${repo}/scripts"
  cp "${DATA}" "${repo}/scripts/release-capabilities"
  git -C "${repo}" add scripts/release-capabilities
  git -C "${repo}" -c user.name=Test -c user.email=test@example.invalid \
    commit -q -m capabilities
  run_capture bash -c "cd '${repo}' && bash '${READER}' --commit=HEAD"
  assert_exit_code 0
  assert_equals "$(declared_tokens | sort)" "$(printf '%s' "${last_output}" | sort)" \
    "reader output is exactly the declared tokens"
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

run_tests \
  test_every_declared_capability_has_an_entry_point \
  test_every_entry_point_is_declared \
  test_contract_scripts_are_declared \
  test_script_inventory_is_classified \
  test_data_file_has_no_duplicates \
  test_reader_reports_no_capabilities_on_an_old_commit \
  test_reader_rejects_an_unknown_revision \
  test_reader_prints_capabilities_from_a_commit
exit $?
