#!/usr/bin/env bash
# Verify newly built OpenTina Mesa .deb packages inside a clean, freshly unpacked target suite
# rootfs (with zero -dev packages installed). Checks APT dependency installation alongside the
# OpenTina desktop graphics stack, dpkg audit state, symbol resolution, and reverse-dep safety.
set -euo pipefail

SUITE="${1:-}"
DEBS_DIR="$(realpath -m "${2:-}")"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=lib/deb-metadata.sh
source "${REPO_ROOT}/scripts/lib/deb-metadata.sh"

[[ -n "${SUITE}" && -d "${DEBS_DIR}" ]] || die "Usage: $0 <trixie|noble> <debs-dir>"

load_version_config "${REPO_ROOT}"
load_suite_config "${REPO_ROOT}" "${SUITE}"

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8

log_info "[verify:${SUITE_NAME}] Checking clean APT sources (no backports / no external PPAs)..."
if [[ "${SUITE_NAME}" == "trixie" ]]; then
  [[ -f /etc/apt/sources.list ]] && sed -i '/trixie-backports/d' /etc/apt/sources.list
  rm -f /etc/apt/sources.list.d/*backports* 2>/dev/null || true
elif [[ "${SUITE_NAME}" == "noble" ]]; then
  rm -f /etc/apt/sources.list.d/*kisak* /etc/apt/sources.list.d/*ppa* 2>/dev/null || true
fi

apt-get -y update
apt-get -y full-upgrade

shopt -s nullglob
deb_files=("${DEBS_DIR}"/*_"${SUITE_PKG_VERSION}"_arm64.deb)
shopt -u nullglob
[[ "${#deb_files[@]}" -eq "${#MESA_SUBPACKAGES[@]}" ]] || \
  die "Expected ${#MESA_SUBPACKAGES[@]} .deb files for ${SUITE_PKG_VERSION} in ${DEBS_DIR}, found ${#deb_files[@]}"

log_info "[verify:${SUITE_NAME}] Installing OpenTina Mesa .debs + desktop graphics consumers..."
apt-get -y install --no-install-recommends \
  "${deb_files[@]}" \
  weston xwayland mesa-utils vulkan-tools glmark2-es2-wayland gstreamer1.0-gl

log_info "[verify:${SUITE_NAME}] Auditing dpkg state and installed package versions..."
audit_out="$(dpkg --audit)"
[[ -z "${audit_out}" ]] || die "dpkg --audit reported issues: ${audit_out}"

for pkg in "${MESA_SUBPACKAGES[@]}"; do
  got_ver="$(dpkg-query -W -f='${Version}' "${pkg}")"
  [[ "${got_ver}" == "${SUITE_PKG_VERSION}" ]] || \
    die "Package ${pkg} version mismatch: expected ${SUITE_PKG_VERSION}, got ${got_ver}"
done

if [[ "${SUITE_NAME}" == "trixie" ]]; then
  # Guard against accidental trixie-backports runtime dependencies.
  for pkg in "${MESA_SUBPACKAGES[@]}"; do
    deps="$(dpkg-query -W -f='${Depends}' "${pkg}")"
    if [[ "${deps}" == *"libwayland-client0 (>= 1.24"* ]]; then
      die "${pkg} erroneously depends on backported libwayland-client0 >= 1.24: ${deps}"
    fi
  done
fi

ARCH="$(dpkg --print-architecture)"
case "${ARCH}" in
  arm64) MULTIARCH="aarch64-linux-gnu" ;;
  amd64) MULTIARCH="x86_64-linux-gnu" ;;
  armhf) MULTIARCH="arm-linux-gnueabihf" ;;
  *) die "Unsupported architecture in verify-debs.sh: ${ARCH}" ;;
esac
LIBDIR="/usr/lib/${MULTIARCH}"

log_info "[verify:${SUITE_NAME}] Running ldd -r symbol resolution check in clean runtime rootfs..."
runtime_targets=(
  "${LIBDIR}"/libgallium-*.so
  "${LIBDIR}/libgbm.so.1.0.0"
  "${LIBDIR}/gbm/dri_gbm.so"
  "${LIBDIR}/libEGL_mesa.so.0.0.0"
  "${LIBDIR}/libGLX_mesa.so.0.0.0"
  "${LIBDIR}/dri/libdril_dri.so"
  "${LIBDIR}/libvulkan_powervr_mesa.so"
  "${LIBDIR}/libvulkan_lvp.so"
  "${LIBDIR}/libVkLayer_MESA_device_select.so"
)
for f in "${runtime_targets[@]}"; do
  [[ -f "${f}" ]] || die "Missing installed runtime library: ${f}"
done
ldd_out="$(ldd -r "${runtime_targets[@]}" 2>&1)"
ldd_err="$(printf '%s\n' "${ldd_out}" | grep -E 'not found|undefined symbol|No such file|not a dynamic executable' || true)"
if [[ -n "${ldd_err}" ]]; then
  log_error "Runtime symbol resolution failed in clean ${SUITE_NAME} rootfs:"
  printf '%s\n' "${ldd_err}" >&2
  exit 1
fi

log_info "[verify:${SUITE_NAME}] Checking Vulkan loader ICD enumeration (Lavapipe software smoke test)..."
# PowerVR cannot enumerate DRM devices in a headless container. Check both
# manifests, then restrict this software probe to the packaged Lavapipe ICD.
icd_dir=/usr/share/vulkan/icd.d
for icd in lvp powervr_mesa; do
  manifest="${icd_dir}/${icd}_icd.aarch64.json"
  [[ -s "${manifest}" ]] || die "Missing Vulkan driver manifest: ${manifest}"
done
if ! vk_summary="$(VK_DRIVER_FILES="${icd_dir}/lvp_icd.aarch64.json" vulkaninfo --summary 2>&1)"; then
  die "vulkaninfo --summary failed in ${SUITE_NAME}: ${vk_summary}"
fi
[[ "${vk_summary}" == *llvmpipe* ]] || \
  die "Lavapipe missing in ${SUITE_NAME}: ${vk_summary}"
[[ "${vk_summary}" == *VK_LAYER_MESA_device_select* ]] || \
  die "Mesa device-select layer missing in ${SUITE_NAME}: ${vk_summary}"

log_info "[verify:${SUITE_NAME}] Simulating reverse-dependency installation (mpv + libva2 with --no-remove)..."
mpv_sim="$(apt-get -s --no-remove install mpv libva2 2>&1)"
grep -qE '^Inst libva2 |libva2 is already the newest version' <<< "${mpv_sim}" || \
  die "Reverse-dependency check did not select libva2 cleanly: ${mpv_sim}"
if grep -q '^Remv ' <<< "${mpv_sim}"; then
  die "Reverse-dependency check attempted to remove installed packages: ${mpv_sim}"
fi

log_info "[verify:${SUITE_NAME}] PASS: All ${#MESA_SUBPACKAGES[@]} subpackages verified cleanly for ${SUITE_NAME} (${SUITE_PKG_VERSION})."
