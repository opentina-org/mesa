#!/usr/bin/env bash
# Fetch and SHA-256 verify pinned Mesa upstream archive, wayland-protocols subproject,
# and pure-Python Meson >= 1.4.0 fallback for distros shipping older Meson (such as Ubuntu 24.04).
set -euo pipefail
umask 022

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
load_version_config "${REPO_ROOT}"

CACHE_DIR="$(realpath -m "${MESA_CACHE_DIR:-${REPO_ROOT}/build/cache}")"
SRC_DIR="$(realpath -m "${MESA_SRC_DIR:-${CACHE_DIR}/mesa-${MESA_COMMIT}}")"
MESON_DIR="${CACHE_DIR}/meson-${BUNDLED_MESON_VERSION}"
EXTRACT_STAMP="${SRC_DIR}/.opentina-extracted"

MESA_TARBALL_PATH="${CACHE_DIR}/${MESA_TARBALL_NAME}"

WL_PROTO_NAME="wayland-protocols-${WAYLAND_PROTOCOLS_VERSION}.tar.xz"
WL_PROTO_PATH="${CACHE_DIR}/${WL_PROTO_NAME}"
WL_PROTO_URL="https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/${WAYLAND_PROTOCOLS_VERSION}/downloads/${WL_PROTO_NAME}"

MESON_TARBALL_NAME="meson-${BUNDLED_MESON_VERSION}.tar.gz"
MESON_TARBALL_PATH="${CACHE_DIR}/${MESON_TARBALL_NAME}"
MESON_TARBALL_URL="https://github.com/mesonbuild/meson/releases/download/${BUNDLED_MESON_VERSION}/${MESON_TARBALL_NAME}"

mkdir -p "${CACHE_DIR}"
exec 9>"${CACHE_DIR}/.opentina-mesa-fetch.lock"
flock 9

download_verified "${MESA_TARBALL_URL}" "${MESA_TARBALL_PATH}" "${MESA_TARBALL_SHA256}"
download_verified "${WL_PROTO_URL}" "${WL_PROTO_PATH}" "${WAYLAND_PROTOCOLS_SHA256}"
download_verified "${MESON_TARBALL_URL}" "${MESON_TARBALL_PATH}" "${BUNDLED_MESON_SHA256}"

# Compute a combined digest over the pinned upstream archives and active patch queue so any
# patch addition, edit, or removal invalidates and cleanly rebuilds the cached source tree.
SOURCE_STATE_HASH="$(
  python3 - "${REPO_ROOT}" "${MESA_TARBALL_SHA256}" "${WAYLAND_PROTOCOLS_SHA256}" "${MESA_SERIES}" <<'PY'
import hashlib
import os
import sys

repo_root, mesa_sha, wl_sha, series = sys.argv[1:]
h = hashlib.sha256()
h.update(f"mesa:{mesa_sha}\nwayland-protocols:{wl_sha}\n".encode("utf-8"))

series_path = os.path.join(repo_root, "patches", series)
if os.path.isfile(series_path):
    with open(series_path, "r", encoding="utf-8") as fp:
        for raw in fp:
            name = raw.split("#", 1)[0].strip()
            if not name:
                continue
            patch_path = os.path.join(repo_root, "patches", name)
            if not os.path.isfile(patch_path):
                sys.stderr.write(f"[mesa-pkg] ERROR: Patch listed in series not found: {patch_path}\n")
                sys.exit(1)
            with open(patch_path, "rb") as pfp:
                patch_sha = hashlib.sha256(pfp.read()).hexdigest()
            h.update(f"patch:{name}:{patch_sha}\n".encode("utf-8"))

print(h.hexdigest())
PY
)"

if [[ -f "${EXTRACT_STAMP}" ]] && [[ "$(cat "${EXTRACT_STAMP}")" == "${SOURCE_STATE_HASH}" ]]; then
  log_info "Source tree and patch queue already verified at ${SRC_DIR}"
else
  if [[ -e "${SRC_DIR}" ]]; then
    if [[ -f "${EXTRACT_STAMP}" ]]; then
      log_info "Cached source stamp changed; refreshing ${SRC_DIR} from clean upstream archive..."
      rm -rf "${SRC_DIR}"
    else
      die "Existing ${SRC_DIR} lacks a managed extraction stamp; remove it before re-running."
    fi
  fi
  mkdir -p "$(dirname "${SRC_DIR}")"
  tmp_extract="$(mktemp -d "${CACHE_DIR}/.mesa-extract.XXXXXX")"
  trap 'rm -rf "${tmp_extract}"' EXIT
  log_info "Extracting ${MESA_TARBALL_NAME}..."
  tar -xf "${MESA_TARBALL_PATH}" -C "${tmp_extract}"
  extracted_subdir="${tmp_extract}/${MESA_ARCHIVE_DIR}"
  [[ -d "${extracted_subdir}" ]] || die "Archive did not unpack expected ${MESA_ARCHIVE_DIR} directory"

  mkdir -p "${extracted_subdir}/subprojects/packagecache"
  cp -f "${WL_PROTO_PATH}" "${extracted_subdir}/subprojects/packagecache/${WL_PROTO_NAME}"
  "${REPO_ROOT}/scripts/apply-patches.sh" "${extracted_subdir}"
  printf '%s\n' "${SOURCE_STATE_HASH}" > "${extracted_subdir}/.opentina-extracted"
  mv -T "${extracted_subdir}" "${SRC_DIR}"
  rmdir "${tmp_extract}"
  trap - EXIT
fi

# Ensure subprojects/packagecache always holds the verified wayland-protocols archive for offline builds.
mkdir -p "${SRC_DIR}/subprojects/packagecache"
cp -f "${WL_PROTO_PATH}" "${SRC_DIR}/subprojects/packagecache/${WL_PROTO_NAME}"

if [[ ! -f "${MESON_DIR}/meson.py" ]]; then
  rm -rf "${MESON_DIR}"
  tmp_meson="$(mktemp -d "${CACHE_DIR}/.meson-extract.XXXXXX")"
  trap 'rm -rf "${tmp_meson}"' EXIT
  tar -xzf "${MESON_TARBALL_PATH}" -C "${tmp_meson}"
  [[ -f "${tmp_meson}/meson-${BUNDLED_MESON_VERSION}/meson.py" ]] || die "Meson tarball missing meson.py"
  mv -T "${tmp_meson}/meson-${BUNDLED_MESON_VERSION}" "${MESON_DIR}"
  rmdir "${tmp_meson}"
  trap - EXIT
fi

log_info "Source tree and offline build cache ready at ${SRC_DIR}"
