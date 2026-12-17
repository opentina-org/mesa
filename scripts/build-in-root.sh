#!/usr/bin/env bash
# Execute native Mesa compilation and .deb packaging inside a target suite rootfs (container or chroot).
set -euo pipefail
umask 022

SUITE="${1:-}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
[[ -n "${SUITE}" ]] || die "Usage: $0 <trixie|noble>"

load_version_config "${REPO_ROOT}"
load_suite_config "${REPO_ROOT}" "${SUITE}"

CACHE_DIR="$(realpath -m "${MESA_CACHE_DIR:-/work/cache}")"
ORIG_SRC_DIR="$(realpath -m "${MESA_SRC_DIR:-${CACHE_DIR}/mesa-${MESA_COMMIT}}")"
MESON_DIR="$(realpath -m "${MESA_BUNDLED_MESON_DIR:-${CACHE_DIR}/meson-${BUNDLED_MESON_VERSION}}")"
WORK_DIR="$(realpath -m "${MESA_SUITE_WORK_DIR:-/work/build/${SUITE_NAME}}")"
DIST_DIR="$(realpath -m "${MESA_DIST_DIR:-/work/dist}")"
SUITE_DIST_DIR="${DIST_DIR}/${SUITE_NAME}"

[[ -d "${ORIG_SRC_DIR}" ]] || die "Extracted Mesa source tree not found at ${ORIG_SRC_DIR}"
[[ "$(dpkg --print-architecture)" == "arm64" ]] || die "Expected arm64 target rootfs, got $(dpkg --print-architecture)"

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8

log_info "[1/5] Enforcing clean APT sources for suite '${SUITE_NAME}'..."
if [[ "${SUITE_NAME}" == "trixie" ]]; then
  # Ensure trixie-backports is never active so symbols stay strictly compatible with stock Debian 13.
  if [[ -f /etc/apt/sources.list ]]; then
    sed -i '/trixie-backports/d' /etc/apt/sources.list
  fi
  rm -f /etc/apt/sources.list.d/*backports* 2>/dev/null || true
elif [[ "${SUITE_NAME}" == "noble" ]]; then
  # Ensure external PPAs (such as kisak-mesa) are absent so symbols match stock Ubuntu 24.04 LTS.
  rm -f /etc/apt/sources.list.d/*kisak* /etc/apt/sources.list.d/*ppa* 2>/dev/null || true
fi

log_info "[2/5] Installing native '${SUITE_NAME}' build dependencies..."
apt-get -y update
apt-get -y full-upgrade
apt-get -y install --no-install-recommends "${SUITE_BUILD_DEPS[@]}"

LLVM_BIN="/usr/lib/llvm-${LLVM_MAJOR}/bin"
[[ -x "${LLVM_BIN}/llvm-config" ]] || die "Missing ${LLVM_BIN}/llvm-config after installing dependencies"
export PATH="${LLVM_BIN}:${PATH}"
log_info "Using LLVM toolchain: $(llvm-config --version)"

# Select system Meson if >= 1.4.0; otherwise fall back to SHA-256 verified pure-Python Meson.
MESON_CMD=()
if command -v meson >/dev/null 2>&1 && dpkg --compare-versions "$(meson --version)" ge "1.4.0"; then
  MESON_CMD=(meson)
else
  [[ -f "${MESON_DIR}/meson.py" ]] || die "System Meson is < 1.4.0 and bundled Meson not found at ${MESON_DIR}/meson.py"
  MESON_CMD=(python3 "${MESON_DIR}/meson.py")
fi
log_info "Using Meson: $("${MESON_CMD[@]}" --version)"

log_info "[3/5] Preparing isolated source and build directories under ${WORK_DIR}..."
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}"
cp -a "${ORIG_SRC_DIR}" "${WORK_DIR}/src"

# Trixie's scanner rejects the optional "frozen" attribute when building
# all upstream enum headers in strict mode. Use the project's uninstalled
# pkg-config file so Mesa can generate just the protocols it consumes.
if [[ "${SUITE_NAME}" == trixie && "${MESA_TRACK}" == stable ]]; then
  wl_src="${WORK_DIR}/wayland-protocols-${WAYLAND_PROTOCOLS_VERSION}"
  tar -xf "${CACHE_DIR}/wayland-protocols-${WAYLAND_PROTOCOLS_VERSION}.tar.xz" -C "${WORK_DIR}"
  "${MESON_CMD[@]}" setup --wrap-mode=nodownload -Dtests=false "${WORK_DIR}/wl-build" "${wl_src}"
  export PKG_CONFIG_PATH="${WORK_DIR}/wl-build/meson-uninstalled${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
  [[ "$(pkg-config --variable=pkgdatadir wayland-protocols)" == "${wl_src}" ]] || die "Wrong protocol data path"
fi

MESON_ARGS=()
while IFS= read -r line || [[ -n "${line}" ]]; do
  line="${line%%#*}"
  line="$(printf '%s' "${line}" | xargs)"
  [[ -z "${line}" ]] && continue
  MESON_ARGS+=("${line}")
done < "${REPO_ROOT}/config/meson-common.args"

BUILD_DIR="${WORK_DIR}/meson-build"
DESTDIR="${WORK_DIR}/destdir"

log_info "[4/5] Configuring and compiling Mesa ${SUITE_PKG_VERSION} offline (--wrap-mode=nodownload)..."
"${MESON_CMD[@]}" setup \
  --wrap-mode=nodownload \
  "${BUILD_DIR}" \
  "${WORK_DIR}/src" \
  "${MESON_ARGS[@]}"

NINJA_JOBS="${NINJA_JOBS:-$(nproc)}"
ninja -C "${BUILD_DIR}" -j"${NINJA_JOBS}"
"${MESON_CMD[@]}" install -C "${BUILD_DIR}" --destdir "${DESTDIR}" --skip-subprojects

# Strip debug symbols from shared objects and prune development-only headers/symlinks.
find "${DESTDIR}" -type f -name "*.so*" -exec strip --strip-unneeded {} +
MULTIARCH="$(dpkg-architecture -qDEB_HOST_MULTIARCH)"
rm -f \
  "${DESTDIR}/usr/lib/${MULTIARCH}/libEGL_mesa.so" \
  "${DESTDIR}/usr/lib/${MULTIARCH}/libGLX_mesa.so" \
  "${DESTDIR}/usr/lib/${MULTIARCH}/libgbm.so"
rm -rf \
  "${DESTDIR}/usr/include" \
  "${DESTDIR}/usr/lib/${MULTIARCH}/pkgconfig" \
  "${DESTDIR}/usr/share/pkgconfig"

log_info "[5/5] Splitting DESTDIR into Debian/Ubuntu binary subpackages..."
"${REPO_ROOT}/scripts/package-debs.sh" "${SUITE_NAME}" "${DESTDIR}" "${SUITE_DIST_DIR}"
