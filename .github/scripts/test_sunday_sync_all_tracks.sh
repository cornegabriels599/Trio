#!/usr/bin/env bash
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=protocol.file.allow
export GIT_CONFIG_VALUE_0=always

cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

git_identity() {
  git config user.name test
  git config user.email test@example.invalid
}

create_submodule_remote() {
  local work="${TEST_ROOT}/submodule-work"
  local remote="${TEST_ROOT}/submodule.git"

  git init --quiet "${work}"
  git -C "${work}" config user.name test
  git -C "${work}" config user.email test@example.invalid
  echo good > "${work}/value"
  git -C "${work}" add value
  git -C "${work}" commit --quiet -m good
  GOOD_SUBMODULE_SHA="$(git -C "${work}" rev-parse HEAD)"
  git clone --quiet --bare "${work}" "${remote}"
  SUBMODULE_URL="file://${remote}"

  local orphan="${TEST_ROOT}/orphan"
  git init --quiet "${orphan}"
  git -C "${orphan}" config user.name test
  git -C "${orphan}" config user.email test@example.invalid
  echo unreachable > "${orphan}/value"
  git -C "${orphan}" add value
  git -C "${orphan}" commit --quiet -m unreachable
  BAD_SUBMODULE_SHA="$(git -C "${orphan}" rev-parse HEAD)"
}

create_base_repository() {
  BASE="${TEST_ROOT}/base"
  git init --quiet -b main "${BASE}"
  git -C "${BASE}" config user.name test
  git -C "${BASE}" config user.email test@example.invalid

  mkdir -p \
    "${BASE}/.github/scripts" \
    "${BASE}/.github/workflows" \
    "${BASE}/DeveloperDocs" \
    "${BASE}/Trio/Sources/Services/Network/OpenSourceClinic" \
    "${BASE}/Trio/Sources/Modules/OpenSourceClinicConfig"
  cp "${SOURCE_ROOT}/.github/scripts/sunday_sync_all_tracks.sh" "${BASE}/.github/scripts/"
  cp "${SOURCE_ROOT}/.github/scripts/validate_tip_submodules.sh" "${BASE}/.github/scripts/"
  touch \
    "${BASE}/.github/app-flavors.yml" \
    "${BASE}/.github/scripts/apply_app_flavor.sh" \
    "${BASE}/.github/workflows/sunday_sync_all_tracks.yml" \
    "${BASE}/.github/workflows/build_trio.yml" \
    "${BASE}/.github/workflows/add_identifiers.yml" \
    "${BASE}/DeveloperDocs/three_trio_apps_apple_checklist.md" \
    "${BASE}/Trio/Sources/Services/Network/OpenSourceClinic/OpenSourceClinicAPI.swift" \
    "${BASE}/Trio/Sources/Modules/OpenSourceClinicConfig/OpenSourceClinicConfigProvider.swift"
  cat > "${BASE}/.gitmodules" <<EOF
[submodule "LibreCRKit"]
	path = LibreCRKit
	url = ${SUBMODULE_URL}
	branch = trio
[submodule "RoundWhiteDiscKit"]
	path = RoundWhiteDiscKit
	url = ${SUBMODULE_URL}
EOF
  git -C "${BASE}" add .
  git -C "${BASE}" update-index --add --cacheinfo "160000,${GOOD_SUBMODULE_SHA},LibreCRKit"
  git -C "${BASE}" update-index --add --cacheinfo "160000,${GOOD_SUBMODULE_SHA},RoundWhiteDiscKit"
  git -C "${BASE}" commit --quiet -m base
  BASE_SHA="$(git -C "${BASE}" rev-parse HEAD)"
}

create_remotes() {
  local scenario="$1"
  ORIGIN="${TEST_ROOT}/${scenario}-origin.git"
  UPSTREAM="${TEST_ROOT}/${scenario}-upstream.git"
  git clone --quiet --bare "${BASE}" "${ORIGIN}"
  git clone --quiet --bare "${BASE}" "${UPSTREAM}"
  git -C "${BASE}" push --quiet "${ORIGIN}" "${BASE_SHA}:refs/heads/main" "${BASE_SHA}:refs/heads/dev" "${BASE_SHA}:refs/heads/upgrade/trio-1.0"
  git -C "${BASE}" push --quiet "${UPSTREAM}" "${BASE_SHA}:refs/heads/main" "${BASE_SHA}:refs/heads/dev"
}

run_sync() {
  local scenario="$1"
  local runner="${TEST_ROOT}/${scenario}-runner"
  local output="${TEST_ROOT}/${scenario}-output"
  local summary="${TEST_ROOT}/${scenario}-summary"

  git clone --quiet --no-recurse-submodules "${ORIGIN}" "${runner}"
  git -C "${runner}" remote add upstream "${UPSTREAM}"
  (
    cd "${runner}"
    UPSTREAM_REPO=unused \
    LIBRECRKIT_URL="${SUBMODULE_URL}" \
    GITHUB_OUTPUT="${output}" \
    GITHUB_STEP_SUMMARY="${summary}" \
      bash .github/scripts/sunday_sync_all_tracks.sh
  )
}

scenario_historical_unreachable() {
  create_remotes historical
  local work="${TEST_ROOT}/historical-upstream-work"
  git clone --quiet "${UPSTREAM}" "${work}"
  git -C "${work}" checkout --quiet dev
  git -C "${work}" config user.name test
  git -C "${work}" config user.email test@example.invalid
  git -C "${work}" update-index --cacheinfo "160000,${BAD_SUBMODULE_SHA},RoundWhiteDiscKit"
  git -C "${work}" commit --quiet -m "historical unreachable pin"
  git -C "${work}" update-index --cacheinfo "160000,${GOOD_SUBMODULE_SHA},RoundWhiteDiscKit"
  git -C "${work}" commit --quiet -m "reachable final pin"
  local expected
  expected="$(git -C "${work}" rev-parse HEAD)"
  git -C "${work}" push --quiet origin dev

  run_sync historical
  grep -qx 'DEV_UPDATED=true' "${TEST_ROOT}/historical-output"
  git --git-dir="${ORIGIN}" merge-base --is-ancestor "${expected}" refs/heads/dev
  [[ "$(git --git-dir="${ORIGIN}" ls-tree refs/heads/dev RoundWhiteDiscKit | awk '{print $3}')" == "${GOOD_SUBMODULE_SHA}" ]]
}

scenario_independent_failures() {
  create_remotes failures
  local upstream_work="${TEST_ROOT}/failures-upstream-work"
  local origin_work="${TEST_ROOT}/failures-origin-work"

  git clone --quiet "${UPSTREAM}" "${upstream_work}"
  git -C "${upstream_work}" config user.name test
  git -C "${upstream_work}" config user.email test@example.invalid
  echo upstream > "${upstream_work}/conflict.txt"
  git -C "${upstream_work}" add conflict.txt
  git -C "${upstream_work}" commit --quiet -m "upstream main"
  local upstream_main
  upstream_main="$(git -C "${upstream_work}" rev-parse HEAD)"
  git -C "${upstream_work}" push --quiet origin main
  git -C "${upstream_work}" checkout --quiet -B dev "${BASE_SHA}"
  git -C "${upstream_work}" update-index --cacheinfo "160000,${BAD_SUBMODULE_SHA},RoundWhiteDiscKit"
  git -C "${upstream_work}" commit --quiet -m "bad final pin"
  git -C "${upstream_work}" push --quiet origin dev

  git clone --quiet "${ORIGIN}" "${origin_work}"
  git -C "${origin_work}" config user.name test
  git -C "${origin_work}" config user.email test@example.invalid
  git -C "${origin_work}" checkout --quiet -B custom origin/upgrade/trio-1.0
  echo custom > "${origin_work}/conflict.txt"
  git -C "${origin_work}" add conflict.txt
  git -C "${origin_work}" commit --quiet -m "custom conflict"
  local custom_before
  custom_before="$(git -C "${origin_work}" rev-parse HEAD)"
  git -C "${origin_work}" push --quiet origin HEAD:refs/heads/upgrade/trio-1.0

  if run_sync failures; then
    echo "Expected independent track failures" >&2
    return 1
  fi
  grep -qx 'MAIN_UPDATED=true' "${TEST_ROOT}/failures-output"
  grep -qx 'DEV_FAILED=true' "${TEST_ROOT}/failures-output"
  grep -qx 'CUSTOM_FAILED=true' "${TEST_ROOT}/failures-output"
  grep -q 'Final-tip recursive submodule validation failed' "${TEST_ROOT}/failures-summary"
  grep -q 'Rebase conflicted' "${TEST_ROOT}/failures-summary"
  [[ "$(git --git-dir="${ORIGIN}" rev-parse refs/heads/main)" == "${upstream_main}" ]]
  [[ "$(git --git-dir="${ORIGIN}" rev-parse refs/heads/dev)" == "${BASE_SHA}" ]]
  [[ "$(git --git-dir="${ORIGIN}" rev-parse refs/heads/upgrade/trio-1.0)" == "${custom_before}" ]]
}

create_submodule_remote
create_base_repository
scenario_historical_unreachable
scenario_independent_failures
echo "Sunday sync regression tests passed."
