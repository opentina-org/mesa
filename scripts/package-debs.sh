#!/usr/bin/env bash
# Split a compiled Mesa DESTDIR into 6 standard Debian/Ubuntu binary subpackages,
# compute accurate runtime shared-library dependencies via dpkg-shlibdeps, and create
# an atomic per-suite release bundle.
set -euo pipefail
umask 022

SUITE="${1:-}"
DESTDIR="$(realpath -m "${2:-}")"
OUT_DIR="$(realpath -m "${3:-}")"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=lib/deb-metadata.sh
source "${REPO_ROOT}/scripts/lib/deb-metadata.sh"

[[ -n "${SUITE}" && -d "${DESTDIR}" && -n "${OUT_DIR}" ]] || die "Usage: $0 <suite> <destdir> <out-dir>"

load_version_config "${REPO_ROOT}"
load_suite_config "${REPO_ROOT}" "${SUITE}"

ARCH="$(dpkg --print-architecture)"
MULTIARCH="$(dpkg-architecture -qDEB_HOST_MULTIARCH)"
LIBDIR="${DESTDIR}/usr/lib/${MULTIARCH}"
[[ -d "${LIBDIR}" ]] || die "Missing multiarch library directory: ${LIBDIR}"

shopt -s nullglob
gallium_candidates=("${LIBDIR}"/libgallium-*.so)
shopt -u nullglob
[[ "${#gallium_candidates[@]}" -eq 1 ]] || die "Expected exactly one libgallium-*.so in ${LIBDIR}, found ${#gallium_candidates[@]}"
gallium_filename="$(basename "${gallium_candidates[0]}")"
GALLIUM_SONAME_VER="${gallium_filename#libgallium-}"
GALLIUM_SONAME_VER="${GALLIUM_SONAME_VER%.so}"

log_info "Verifying zero unresolved symbols across built shared objects..."
ldd_targets=(
  "${gallium_candidates[0]}"
  "${LIBDIR}/libgbm.so.1.0.0"
  "${LIBDIR}/gbm/dri_gbm.so"
  "${LIBDIR}/libEGL_mesa.so.0.0.0"
  "${LIBDIR}/libGLX_mesa.so.0.0.0"
  "${LIBDIR}/dri/libdril_dri.so"
  "${LIBDIR}/libvulkan_powervr_mesa.so"
  "${LIBDIR}/libvulkan_lvp.so"
)
for target in "${ldd_targets[@]}"; do
  [[ -f "${target}" ]] || die "Expected build artifact missing: ${target}"
done
ldd_report="$(LD_LIBRARY_PATH="${LIBDIR}:${LIBDIR}/gbm:${LIBDIR}/dri" ldd -r "${ldd_targets[@]}" 2>&1)"
bad_ldd="$(printf '%s\n' "${ldd_report}" | grep -E 'not found|undefined symbol|No such file|not a dynamic executable' || true)"
if [[ -n "${bad_ldd}" ]]; then
  log_error "Unresolved symbols detected in DESTDIR:"
  printf '%s\n' "${bad_ldd}" >&2
  exit 1
fi

STAGE_ROOT="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGE_ROOT}"
}
trap cleanup EXIT

prepare_shlibdeps_context "${STAGE_ROOT}" "${SUITE_PKG_VERSION}" "${GALLIUM_SONAME_VER}"
mkdir -p "${OUT_DIR}"

built_debs=()
for pkg in "${MESA_SUBPACKAGES[@]}"; do
  pkg_stage="${STAGE_ROOT}/${pkg}"
  mkdir -p "${pkg_stage}"

  stage_subpackage_payload "${pkg}" "${DESTDIR}" "${pkg_stage}" "${MULTIARCH}"
  stage_common_docs "${pkg}" "${pkg_stage}" "${SUITE_PKG_VERSION}" "${SUITE_NAME}" "${MESA_SHORT_COMMIT}" "${REPO_ROOT}/packaging/copyright"
  normalize_subpackage_permissions "${pkg_stage}"

  # Collect real ELF shared objects inside this subpackage for dpkg-shlibdeps.
  mapfile -t elf_files < <(find "${pkg_stage}/usr/lib" -type f -name "*.so*" | LC_ALL=C sort)
  [[ "${#elf_files[@]}" -gt 0 ]] || die "No ELF shared objects staged in ${pkg}"

  shlib_line="$(
    cd "${STAGE_ROOT}"
    dpkg-shlibdeps -O \
      -L"${STAGE_ROOT}/debian/shlibs.local" \
      -l"${LIBDIR}" \
      "${elf_files[@]}"
  )"
  shlib_deps="${shlib_line#shlibs:Depends=}"

  write_subpackage_metadata "${pkg}" "${pkg_stage}" "${SUITE_PKG_VERSION}" "${ARCH}" "${shlib_deps}" "${GALLIUM_SONAME_VER}"

  deb_filename="${pkg}_${SUITE_PKG_VERSION}_${ARCH}.deb"
  tmp_deb="${OUT_DIR}/.${deb_filename}.tmp"
  rm -f "${tmp_deb}"
  log_info "Building ${deb_filename}..."
  DPKG_DEB_THREADS_MAX="${DPKG_DEB_THREADS_MAX:-4}" \
    dpkg-deb --root-owner-group -Zxz -z6 --build "${pkg_stage}" "${tmp_deb}" >/dev/null
  mv -f "${tmp_deb}" "${OUT_DIR}/${deb_filename}"
  built_debs+=("${deb_filename}")
done

BUNDLE_NAME="mesa-opentina_${SUITE_PKG_VERSION}_${SUITE_NAME}_${ARCH}-debs.tar.gz"
TMP_BUNDLE="${OUT_DIR}/.${BUNDLE_NAME}.tmp"
rm -f "${TMP_BUNDLE}"
(
  cd "${OUT_DIR}"
  tar --owner=0 --group=0 --numeric-owner -czf "${TMP_BUNDLE}" "${built_debs[@]}"
  mv -f "${TMP_BUNDLE}" "${BUNDLE_NAME}"
  sha256sum "${BUNDLE_NAME}" > "${BUNDLE_NAME}.sha256"
  sha256sum "${built_debs[@]}" "${BUNDLE_NAME}" > SHA256SUMS
)

log_info "Packaged ${#built_debs[@]} .deb files and bundle ${BUNDLE_NAME} into ${OUT_DIR}:"
ls -lh "${OUT_DIR}"/*.deb "${OUT_DIR}/${BUNDLE_NAME}"
cat "${OUT_DIR}/SHA256SUMS"
