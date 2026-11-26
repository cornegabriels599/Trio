#!/usr/bin/env bash
# Validate only the submodule gitlinks reachable from one final commit.
# Every gitlink is fetched into a fresh bare repository, so an object that is
# merely cached by an earlier checkout cannot make an unreachable pin pass.

set -euo pipefail

ROOT_REPOSITORY="${1:-.}"
ROOT_COMMIT="${2:-HEAD}"
VALIDATION_LABEL="${3:-tip}"
VALIDATION_TMP_ROOT="${VALIDATION_TMP_ROOT:-$(mktemp -d)}"
VALIDATION_FAILURES=""

cleanup() {
  rm -rf "${VALIDATION_TMP_ROOT}"
}
trap cleanup EXIT

append_failure() {
  local path="$1"
  local sha="$2"

  if [[ -n "${VALIDATION_FAILURES}" ]]; then
    VALIDATION_FAILURES+=$'\n'
  fi
  VALIDATION_FAILURES+="${path} (${sha})"
}

resolve_relative_url() {
  local parent_url="$1"
  local child_url="$2"

  if [[ "${child_url}" != ../* && "${child_url}" != ./* ]]; then
    printf '%s\n' "${child_url}"
    return 0
  fi

  python3 - "${parent_url}" "${child_url}" <<'PY'
import posixpath
import sys
from urllib.parse import urlsplit, urlunsplit

parent, child = sys.argv[1:]
parts = urlsplit(parent)
base = posixpath.dirname(parts.path)
path = posixpath.normpath(posixpath.join(base, child))
print(urlunsplit((parts.scheme, parts.netloc, path, "", "")))
PY
}

git_object() {
  local repository="$1"
  shift

  if [[ -d "${repository}/objects" ]]; then
    git --git-dir="${repository}" "$@"
  else
    git -C "${repository}" "$@"
  fi
}

validate_repository_gitlinks() {
  local repository="$1"
  local commit="$2"
  local parent_url="$3"
  local display_prefix="$4"
  local modules_file key path name url resolved_url sha child_repository child_prefix

  modules_file="$(mktemp "${VALIDATION_TMP_ROOT}/gitmodules.XXXXXX")"
  if ! git_object "${repository}" show "${commit}:.gitmodules" > "${modules_file}" 2>/dev/null; then
    rm -f "${modules_file}"
    return 0
  fi

  while read -r key path; do
    [[ -n "${key}" && -n "${path}" ]] || continue
    name="${key#submodule.}"
    name="${name%.path}"
    url="$(git config -f "${modules_file}" --get "submodule.${name}.url" || true)"
    if [[ -z "${url}" ]]; then
      append_failure "${display_prefix}${path}" "missing-url"
      continue
    fi

    sha="$(git_object "${repository}" ls-tree "${commit}" -- "${path}" | awk '$1 == "160000" { print $3; exit }')"
    if [[ -z "${sha}" ]]; then
      append_failure "${display_prefix}${path}" "missing-gitlink"
      continue
    fi

    resolved_url="$(resolve_relative_url "${parent_url}" "${url}")"
    child_repository="$(mktemp -d "${VALIDATION_TMP_ROOT}/submodule.XXXXXX")"
    git init --quiet --bare "${child_repository}"
    if ! git -c protocol.file.allow=always --git-dir="${child_repository}" \
      fetch --quiet --no-tags --depth=1 --recurse-submodules=no "${resolved_url}" "${sha}" 2>/dev/null; then
      append_failure "${display_prefix}${path}" "${sha}"
      continue
    fi

    child_prefix="${display_prefix}${path}/"
    validate_repository_gitlinks "${child_repository}" FETCH_HEAD "${resolved_url}" "${child_prefix}"
  done < <(git config -f "${modules_file}" --get-regexp '^submodule\..*\.path$' || true)

  rm -f "${modules_file}"
}

root_url="$(git -C "${ROOT_REPOSITORY}" remote get-url origin 2>/dev/null || printf '%s\n' "${ROOT_REPOSITORY}")"
validate_repository_gitlinks "${ROOT_REPOSITORY}" "${ROOT_COMMIT}" "${root_url}" ""

if [[ -n "${VALIDATION_FAILURES}" ]]; then
  echo "::error::Final-tip submodule validation failed for ${VALIDATION_LABEL}."
  printf '%s\n' "${VALIDATION_FAILURES}"
  exit 1
fi

echo "Final-tip recursive submodule validation passed for ${VALIDATION_LABEL}."
