#!/usr/bin/env bash
# Apply optional -p1 patches listed in patches/series idempotently.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
load_version_config "${REPO_ROOT}"

CACHE_DIR="$(realpath -m "${MESA_CACHE_DIR:-${REPO_ROOT}/build/cache}")"
SRC_DIR="$(realpath -m "${1:-${MESA_SRC_DIR:-${CACHE_DIR}/mesa-${MESA_COMMIT}}}")"
SERIES_FILE="${REPO_ROOT}/patches/${MESA_SERIES}"

[[ -d "${SRC_DIR}" ]] || die "Source directory not found: ${SRC_DIR}"
[[ -f "${SERIES_FILE}" ]] || die "Missing patch queue: ${SERIES_FILE}"

applied=0
while IFS= read -r patch_name || [[ -n "${patch_name}" ]]; do
  patch_name="${patch_name%%#*}"
  patch_name="$(printf '%s' "${patch_name}" | xargs)"
  [[ -z "${patch_name}" ]] && continue

  patch_path="${REPO_ROOT}/patches/${patch_name}"
  [[ -f "${patch_path}" ]] || die "Patch listed in series not found: ${patch_path}"

  if patch -d "${SRC_DIR}" -p1 --forward --dry-run < "${patch_path}" >/dev/null 2>&1; then
    log_info "Applying patch ${patch_name}..."
    patch -d "${SRC_DIR}" -p1 --forward < "${patch_path}"
    applied=$((applied + 1))
  elif patch -d "${SRC_DIR}" -p1 --reverse --dry-run < "${patch_path}" >/dev/null 2>&1; then
    log_info "Patch ${patch_name} already applied; skipping."
  else
    die "Patch ${patch_name} failed to apply cleanly to ${SRC_DIR}"
  fi
done < "${SERIES_FILE}"

log_info "Patch queue checked (${applied} newly applied)."
