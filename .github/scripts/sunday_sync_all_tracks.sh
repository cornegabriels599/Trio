#!/usr/bin/env bash
# Update all three TestFlight tracks without rewriting vanilla history.
#
# main/dev use ordinary merges and normal pushes. The custom branch rebases
# onto upstream/main and uses an exact force-with-lease only after all checks
# pass. Superproject fetches never recurse into historical submodule commits;
# each final candidate tip is validated recursively in fresh repositories.

set -euo pipefail

: "${UPSTREAM_REPO:?UPSTREAM_REPO is required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is required}"

CUSTOM_BRANCH="upgrade/trio-1.0"
VALIDATOR=".github/scripts/validate_tip_submodules.sh"
MAIN_UPDATED=false
DEV_UPDATED=false
CUSTOM_UPDATED=false
MAIN_FAILED=false
DEV_FAILED=false
CUSTOM_FAILED=false
MAIN_CONFLICT_FILES=""
DEV_CONFLICT_FILES=""
CUSTOM_CONFLICT_FILES=""
CUSTOM_BEFORE_SHA=""
UPSTREAM_MAIN_SHA=""
UPSTREAM_DEV_SHA=""
FAILURE_REPORT=""
LIBRECRKIT_URL="${LIBRECRKIT_URL:-https://github.com/SimonXuku/LibreCRKit.git}"
LIBRECRKIT_BRANCH="${LIBRECRKIT_BRANCH:-trio}"
LIBRELOOP_BRANCH="${LIBRELOOP_BRANCH:-trio}"

OVERLAY_FILES=(
  ".github/app-flavors.yml"
  ".github/scripts/apply_app_flavor.sh"
  ".github/scripts/sunday_sync_all_tracks.sh"
  ".github/scripts/validate_tip_submodules.sh"
  ".github/workflows/sunday_sync_all_tracks.yml"
  ".github/workflows/build_trio.yml"
  ".github/workflows/add_identifiers.yml"
  "DeveloperDocs/three_trio_apps_apple_checklist.md"
)

CUSTOM_MUST_KEEP=(
  ".github/app-flavors.yml"
  ".github/scripts/apply_app_flavor.sh"
  ".github/scripts/sunday_sync_all_tracks.sh"
  ".github/scripts/validate_tip_submodules.sh"
  ".github/workflows/sunday_sync_all_tracks.yml"
  "Trio/Sources/Services/Network/OpenSourceClinic/OpenSourceClinicAPI.swift"
  "Trio/Sources/Modules/OpenSourceClinicConfig/OpenSourceClinicConfigProvider.swift"
)

write_outputs() {
  {
    echo "MAIN_UPDATED=${MAIN_UPDATED}"
    echo "DEV_UPDATED=${DEV_UPDATED}"
    echo "CUSTOM_UPDATED=${CUSTOM_UPDATED}"
    echo "MAIN_FAILED=${MAIN_FAILED}"
    echo "DEV_FAILED=${DEV_FAILED}"
    echo "CUSTOM_FAILED=${CUSTOM_FAILED}"
    echo "MAIN_CONFLICT_FILES<<EOF"
    printf '%s\n' "${MAIN_CONFLICT_FILES}"
    echo "EOF"
    echo "DEV_CONFLICT_FILES<<EOF"
    printf '%s\n' "${DEV_CONFLICT_FILES}"
    echo "EOF"
    echo "CUSTOM_CONFLICT_FILES<<EOF"
    printf '%s\n' "${CUSTOM_CONFLICT_FILES}"
    echo "EOF"
    echo "CUSTOM_BEFORE_SHA=${CUSTOM_BEFORE_SHA}"
    echo "UPSTREAM_MAIN_SHA=${UPSTREAM_MAIN_SHA}"
    echo "UPSTREAM_DEV_SHA=${UPSTREAM_DEV_SHA}"
    echo "FAILURE_REPORT<<EOF"
    printf '%s\n' "${FAILURE_REPORT}"
    echo "EOF"
  } >> "${GITHUB_OUTPUT}"
}

trap write_outputs EXIT

append_failure_report() {
  local track="$1"
  local phase="$2"
  local detail="$3"

  if [[ -n "${FAILURE_REPORT}" ]]; then
    FAILURE_REPORT+=$'\n'
  fi
  FAILURE_REPORT+="- **${track} / ${phase}:** ${detail}"
}

record_failure() {
  local track="$1"
  local phase="$2"
  local detail="$3"

  case "${track}" in
    main) MAIN_FAILED=true ;;
    dev) DEV_FAILED=true ;;
    custom) CUSTOM_FAILED=true ;;
    *)
      echo "::error::Unknown track ${track}"
      return 1
      ;;
  esac
  append_failure_report "${track}" "${phase}" "${detail}"
  echo "::error::${track} ${phase} failed: ${detail}"
  {
    echo "- **FAILED (${phase}):** ${detail}"
    echo
  } >> "${GITHUB_STEP_SUMMARY}"
}

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git remote add upstream "https://github.com/${UPSTREAM_REPO}.git" 2>/dev/null || true

ORIGIN_MAIN_READY=true
ORIGIN_DEV_READY=true
ORIGIN_CUSTOM_READY=true
UPSTREAM_MAIN_READY=true
UPSTREAM_DEV_READY=true

if ! git fetch --recurse-submodules=no --no-tags origin main; then
  ORIGIN_MAIN_READY=false
  record_failure main fetch "Could not fetch origin/main; no main push was attempted."
fi
if ! git fetch --recurse-submodules=no --no-tags origin dev; then
  ORIGIN_DEV_READY=false
  record_failure dev fetch "Could not fetch origin/dev; no dev push was attempted."
fi
if ! git fetch --recurse-submodules=no --no-tags origin "${CUSTOM_BRANCH}"; then
  ORIGIN_CUSTOM_READY=false
  record_failure custom fetch "Could not fetch the custom branch; no custom push was attempted."
fi
if ! git fetch --recurse-submodules=no --no-tags upstream main; then
  UPSTREAM_MAIN_READY=false
  record_failure main fetch "Could not fetch upstream/main; no main push was attempted."
  record_failure custom fetch "Could not fetch upstream/main; no custom push was attempted."
else
  UPSTREAM_MAIN_SHA="$(git rev-parse refs/remotes/upstream/main)"
fi
if ! git fetch --recurse-submodules=no --no-tags upstream dev; then
  UPSTREAM_DEV_READY=false
  record_failure dev fetch "Could not fetch upstream/dev; no dev push was attempted."
else
  UPSTREAM_DEV_SHA="$(git rev-parse refs/remotes/upstream/dev)"
fi

snapshot_files() {
  local dest="$1"
  shift
  local file
  mkdir -p "${dest}"
  for file in "$@"; do
    if git cat-file -e "HEAD:${file}" 2>/dev/null; then
      mkdir -p "${dest}/$(dirname "${file}")"
      git show "HEAD:${file}" > "${dest}/${file}"
    fi
  done
}

overlay_needs_restore() {
  local file="$1"
  local backup="$2"
  [[ -f "${backup}/${file}" ]] || return 1
  if ! git cat-file -e "HEAD:${file}" 2>/dev/null; then
    return 0
  fi
  case "${file}" in
    .github/workflows/build_trio.yml|.github/workflows/add_identifiers.yml)
      ! grep -q 'apply_app_flavor.sh' "${file}"
      ;;
    *)
      return 1
      ;;
  esac
}

restore_overlay_if_needed() {
  local backup="$1"
  local restored=false
  local file
  for file in "${OVERLAY_FILES[@]}"; do
    if overlay_needs_restore "${file}" "${backup}"; then
      echo "Restoring overlay file ${file}"
      mkdir -p "$(dirname "${file}")"
      cp "${backup}/${file}" "${file}"
      git add -- "${file}"
      restored=true
    fi
  done
  if [[ "${restored}" == true ]] && ! git diff --cached --quiet; then
    git commit -m "Keep clinic flavor overlay after Nightscout sync"
  fi
}

set_gitmodule_value() {
  local key="$1"
  local value="$2"
  local current

  current="$(git config -f .gitmodules --get "${key}" 2>/dev/null || true)"
  if [[ "${current}" != "${value}" ]]; then
    git config -f .gitmodules "${key}" "${value}"
  fi
}

preserve_libre_submodule_overlay() {
  local librecrkit_sha="$1"

  [[ -f .gitmodules ]] || touch .gitmodules
  set_gitmodule_value submodule.LibreCRKit.path LibreCRKit
  set_gitmodule_value submodule.LibreCRKit.url "${LIBRECRKIT_URL}"
  set_gitmodule_value submodule.LibreCRKit.branch "${LIBRECRKIT_BRANCH}"
  set_gitmodule_value submodule.LibreLoop.branch "${LIBRELOOP_BRANCH}"
  git add -- .gitmodules

  # Keep the fork's tested LibreCRKit pin even when upstream removes the
  # submodule. Other upstream submodule changes remain untouched.
  git update-index --add --cacheinfo "160000,${librecrkit_sha},LibreCRKit"
}

resolve_vanilla_conflicts() {
  local branch="$1"
  local backup="$2"
  local librecrkit_sha="$3"
  local file
  local unresolved

  if git diff --name-only --diff-filter=U | grep -Fxq ".gitmodules"; then
    echo "Keeping upstream submodule changes plus the Libre overlays"
    git checkout --theirs -- .gitmodules
    git add -- .gitmodules
  fi

  for file in "${OVERLAY_FILES[@]}"; do
    if [[ -f "${backup}/${file}" ]] && git diff --name-only --diff-filter=U | grep -Fxq "${file}"; then
      echo "Keeping overlay version of conflicted ${file}"
      mkdir -p "$(dirname "${file}")"
      cp "${backup}/${file}" "${file}"
      git add -- "${file}"
    fi
  done
  unresolved="$(git diff --name-only --diff-filter=U || true)"
  if [[ -n "${unresolved}" ]]; then
    echo "::error::Merge conflicts on vanilla branch (not auto-resolved):"
    echo "${unresolved}"
    case "${branch}" in
      main) MAIN_CONFLICT_FILES="${unresolved}" ;;
      dev) DEV_CONFLICT_FILES="${unresolved}" ;;
    esac
    git merge --abort || true
    return 1
  fi
  preserve_libre_submodule_overlay "${librecrkit_sha}"
  git commit --no-edit
}

mark_vanilla_updated() {
  case "$1" in
    main) MAIN_UPDATED=true ;;
    dev) DEV_UPDATED=true ;;
    *)
      echo "::error::Unknown vanilla branch $1"
      return 1
      ;;
  esac
}

validate_candidate_tip() {
  local track="$1"
  local label="$2"

  if ! bash "${VALIDATOR}" . HEAD "${label}"; then
    record_failure "${track}" submodules "Final-tip recursive submodule validation failed; see the job log for paths and commit IDs."
    return 1
  fi
}

sync_vanilla() {
  local branch="$1"
  local upstream_ref="$2"
  local local_sha upstream_sha backup librecrkit_sha

  local_sha="$(git rev-parse "refs/remotes/origin/${branch}")"
  upstream_sha="$(git rev-parse "${upstream_ref}")"
  librecrkit_sha="$(git rev-parse "refs/remotes/origin/${branch}:LibreCRKit")"

  {
    echo "## ${branch}"
    echo
    echo "- Local: \`${local_sha}\`"
    echo "- Upstream: \`${upstream_sha}\`"
  } >> "${GITHUB_STEP_SUMMARY}"

  if git merge-base --is-ancestor "${upstream_sha}" "${local_sha}"; then
    git switch -C "sync/${branch}" "refs/remotes/origin/${branch}"
    if ! validate_candidate_tip "${branch}" "${branch}"; then
      return 1
    fi
    echo "- Already contains upstream; no update." >> "${GITHUB_STEP_SUMMARY}"
    echo >> "${GITHUB_STEP_SUMMARY}"
    echo "${branch} already contains ${upstream_ref}"
    return 0
  fi

  git switch -C "sync/${branch}" "refs/remotes/origin/${branch}"

  backup="$(mktemp -d)"
  snapshot_files "${backup}" "${OVERLAY_FILES[@]}"

  if git merge --ff-only "${upstream_ref}"; then
    echo "Fast-forwarded ${branch} to ${upstream_sha}"
    echo "- Fast-forwarded to \`${upstream_sha}\`." >> "${GITHUB_STEP_SUMMARY}"
  else
    echo "Fast-forward blocked on ${branch} (overlay commit); merging ${upstream_ref}"
    if ! git merge --no-ff --no-edit "${upstream_ref}"; then
      if ! resolve_vanilla_conflicts "${branch}" "${backup}" "${librecrkit_sha}"; then
        local conflict_detail
        case "${branch}" in
          main) conflict_detail="${MAIN_CONFLICT_FILES}" ;;
          dev) conflict_detail="${DEV_CONFLICT_FILES}" ;;
        esac
        record_failure "${branch}" merge "Unresolved files: ${conflict_detail//$'\n'/, }"
        return 1
      fi
    fi
    echo "- Merged \`${upstream_sha}\` to keep flavor overlay." >> "${GITHUB_STEP_SUMMARY}"
  fi

  restore_overlay_if_needed "${backup}"
  preserve_libre_submodule_overlay "${librecrkit_sha}"
  if ! git diff --cached --quiet; then
    git commit -m "Keep Libre submodule overlay after Nightscout sync"
  fi
  if ! validate_candidate_tip "${branch}" "${branch}"; then
    return 1
  fi
  if ! git push origin "HEAD:refs/heads/${branch}"; then
    record_failure "${branch}" push "Normal push failed; no force push was attempted."
    return 1
  fi
  if ! git fetch --recurse-submodules=no --no-tags origin "${branch}"; then
    record_failure "${branch}" verify "Push completed but the remote ref could not be fetched for verification."
    return 1
  fi
  mark_vanilla_updated "${branch}"
  echo "- Pushed \`${branch}\` (no force)." >> "${GITHUB_STEP_SUMMARY}"
  echo >> "${GITHUB_STEP_SUMMARY}"
  return 0
}

custom_files_present() {
  local file
  for file in "${CUSTOM_MUST_KEEP[@]}"; do
    if ! git cat-file -e "HEAD:${file}" 2>/dev/null; then
      echo "::error::Custom rebase dropped required file: ${file}"
      return 1
    fi
  done
  return 0
}

sync_custom() {
  local local_sha upstream_sha librecrkit_sha

  local_sha="$(git rev-parse "refs/remotes/origin/${CUSTOM_BRANCH}")"
  upstream_sha="$(git rev-parse refs/remotes/upstream/main)"
  librecrkit_sha="$(git rev-parse "refs/remotes/origin/${CUSTOM_BRANCH}:LibreCRKit")"
  CUSTOM_BEFORE_SHA="${local_sha}"

  {
    echo "## ${CUSTOM_BRANCH}"
    echo
    echo "- Local: \`${local_sha}\`"
    echo "- Upstream main: \`${upstream_sha}\`"
  } >> "${GITHUB_STEP_SUMMARY}"

  if git merge-base --is-ancestor "${upstream_sha}" "${local_sha}"; then
    git switch -C sync/custom "refs/remotes/origin/${CUSTOM_BRANCH}"
    if ! custom_files_present; then
      record_failure custom content "Required clinic or overlay files are missing from the current custom tip."
      return 1
    fi
    if ! validate_candidate_tip custom "${CUSTOM_BRANCH}"; then
      return 1
    fi
    echo "- Already contains nightscout/Trio main; no rebase." >> "${GITHUB_STEP_SUMMARY}"
    echo >> "${GITHUB_STEP_SUMMARY}"
    echo "${CUSTOM_BRANCH} already contains upstream/main"
    return 0
  fi

  git switch -C sync/custom "refs/remotes/origin/${CUSTOM_BRANCH}"
  preserve_libre_submodule_overlay "${librecrkit_sha}"
  if ! git diff --cached --quiet; then
    git commit -m "Keep Libre submodule overlay before Nightscout sync"
  fi
  git submodule sync --recursive
  # Submodule pointer commits (LibreTransmitter, etc.) conflict as
  # "not checked out" unless the submodule is present before rebase.
  if ! git -c fetch.recurseSubmodules=false submodule update --init --recursive; then
    record_failure custom submodules "The current custom tip could not initialize its recursive submodules; no rebase or push was attempted."
    return 1
  fi

  if git rebase refs/remotes/upstream/main; then
    preserve_libre_submodule_overlay "${librecrkit_sha}"
    if ! git diff --cached --quiet; then
      git commit -m "Keep Libre submodule overlay after Nightscout sync"
    fi
    if ! custom_files_present; then
      echo "::error::Rebase succeeded but clinic/overlay files are missing. Not pushing."
      record_failure custom content "Rebase dropped required clinic or overlay files; the branch was not force-pushed."
      return 1
    fi
    if ! validate_candidate_tip custom "${CUSTOM_BRANCH}"; then
      return 1
    fi
    if ! git push --force-with-lease="refs/heads/${CUSTOM_BRANCH}:${local_sha}" \
      origin "HEAD:refs/heads/${CUSTOM_BRANCH}"; then
      record_failure custom push "Exact force-with-lease failed; the remote branch was not overwritten."
      return 1
    fi
    if ! git fetch --recurse-submodules=no --no-tags origin "${CUSTOM_BRANCH}"; then
      record_failure custom verify "Push completed but the remote custom ref could not be fetched for verification."
      return 1
    fi
    CUSTOM_UPDATED=true
    echo "- Rebased custom commits onto \`${upstream_sha}\` and force-with-lease pushed." >> "${GITHUB_STEP_SUMMARY}"
    echo >> "${GITHUB_STEP_SUMMARY}"
    return 0
  fi

  CUSTOM_CONFLICT_FILES="$(git diff --name-only --diff-filter=U || true)"
  git rebase --abort || true
  echo "::error::Rebase of ${CUSTOM_BRANCH} onto nightscout/Trio main conflicted. Not force-pushing."
  record_failure custom rebase "Rebase conflicted; no force push occurred."
  if [[ -n "${CUSTOM_CONFLICT_FILES}" ]]; then
    {
      echo "- Conflicted files:"
      echo
      echo '```'
      printf '%s\n' "${CUSTOM_CONFLICT_FILES}"
      echo '```'
    } >> "${GITHUB_STEP_SUMMARY}"
  fi
  echo >> "${GITHUB_STEP_SUMMARY}"
  return 1
}

{
  echo "# Sunday Sync All Tracks"
  echo
  echo "Policy: vanilla \`main\`/\`dev\` fast-forward or merge (no force)."
  echo "Custom \`${CUSTOM_BRANCH}\` rebases onto nightscout/Trio main; force-with-lease only after a clean rebase."
  echo
} >> "${GITHUB_STEP_SUMMARY}"

if [[ "${ORIGIN_MAIN_READY}" == true && "${UPSTREAM_MAIN_READY}" == true ]]; then
  sync_vanilla main refs/remotes/upstream/main || true
fi
if [[ "${ORIGIN_DEV_READY}" == true && "${UPSTREAM_DEV_READY}" == true ]]; then
  sync_vanilla dev refs/remotes/upstream/dev || true
fi

if [[ "${ORIGIN_CUSTOM_READY}" == true && "${UPSTREAM_MAIN_READY}" == true ]]; then
  sync_custom || true
fi

if [[ "${MAIN_FAILED}" == true || "${DEV_FAILED}" == true || "${CUSTOM_FAILED}" == true ]]; then
  {
    echo "## Failures"
    echo
    printf '%s\n' "${FAILURE_REPORT}"
    echo
  } >> "${GITHUB_STEP_SUMMARY}"
  echo "::error::Sunday sync finished with failures (see job summary)."
  exit 1
fi
