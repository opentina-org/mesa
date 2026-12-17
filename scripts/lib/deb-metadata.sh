#!/usr/bin/env bash
# Modular subpackage file staging and Debian control metadata generators for OpenTina Mesa.

# Used by package-debs.sh and verify-debs.sh.
# shellcheck disable=SC2034
MESA_SUBPACKAGES=(
  mesa-libgallium
  libgbm1
  libegl-mesa0
  libglx-mesa0
  libgl1-mesa-dri
  mesa-vulkan-drivers
)

# Write a minimal debian/control and debian/shlibs.local in stage_root so dpkg-shlibdeps
# resolves both distro symbol dependencies and internal exact-version Mesa dependencies.
prepare_shlibdeps_context() {
  local stage_root="$1"
  local pkg_ver="$2"
  local gallium_soname_ver="$3"

  mkdir -p "${stage_root}/debian"
  cat > "${stage_root}/debian/control" <<EOF
Source: mesa
Section: libs
Priority: optional
Maintainer: OpenTina Maintainers <maintainers@opentina.org>

Package: mesa-libgallium
Architecture: any

Package: libgbm1
Architecture: any

Package: libegl-mesa0
Architecture: any

Package: libglx-mesa0
Architecture: any

Package: libgl1-mesa-dri
Architecture: any

Package: mesa-vulkan-drivers
Architecture: any
EOF

  cat > "${stage_root}/debian/shlibs.local" <<EOF
libgallium ${gallium_soname_ver} mesa-libgallium (= ${pkg_ver})
libgbm 1 libgbm1 (= ${pkg_ver})
libEGL_mesa 0 libegl-mesa0 (= ${pkg_ver})
libGLX_mesa 0 libglx-mesa0 (= ${pkg_ver})
EOF
}

# Stage documentation (copyright and compressed changelog) into /usr/share/doc/<pkg>/.
stage_common_docs() {
  local pkg="$1"
  local pkg_stage="$2"
  local pkg_ver="$3"
  local suite="$4"
  local commit="$5"
  local copyright_src="$6"

  local doc_dir="${pkg_stage}/usr/share/doc/${pkg}"
  mkdir -p "${doc_dir}"
  install -m 0644 "${copyright_src}" "${doc_dir}/copyright"

  cat <<EOF | gzip -9n > "${doc_dir}/changelog.Debian.gz"
mesa (${pkg_ver}) ${suite}; urgency=medium

  * Trimmed OpenTina ARM64 Mesa build pinned at upstream commit ${commit}.
  * Enables Zink (OpenGL 3.2 / OpenGL ES 3.1) and PowerVR Rogue/BXM Vulkan
    with hardware Transform Feedback queries and software fallback (llvmpipe/lvp).

 -- OpenTina Maintainers <maintainers@opentina.org>  Tue, 15 Dec 2026 08:00:00 +0000
EOF
  chmod 0644 "${doc_dir}/changelog.Debian.gz"
}

# Stage payload files from Meson DESTDIR into a specific subpackage directory,
# strictly matching upstream Debian/Ubuntu file ownership boundaries.
stage_subpackage_payload() {
  local pkg="$1"
  local destdir="$2"
  local pkg_stage="$3"
  local multiarch="$4"

  local src_libdir="${destdir}/usr/lib/${multiarch}"
  local dst_libdir="${pkg_stage}/usr/lib/${multiarch}"

  case "${pkg}" in
    mesa-libgallium)
      mkdir -p "${dst_libdir}" "${pkg_stage}/usr/share/drirc.d"
      cp -a "${src_libdir}"/libgallium-*.so "${dst_libdir}/"
      local conf base_conf
      for conf in "${destdir}"/usr/share/drirc.d/*.conf; do
        [[ -f "${conf}" ]] || continue
        base_conf="$(basename "${conf}")"
        case "${base_conf}" in
          00-mesa-defaults.conf|00-pvr-defaults.conf|00-lavapipe-defaults.conf)
            continue ;;
          *)
            install -m 0644 "${conf}" "${pkg_stage}/usr/share/drirc.d/${base_conf}" ;;
        esac
      done
      ;;

    libgbm1)
      mkdir -p "${dst_libdir}/gbm"
      cp -a "${src_libdir}"/libgbm.so.1* "${dst_libdir}/"
      cp -a "${src_libdir}/gbm/dri_gbm.so" "${dst_libdir}/gbm/"
      ;;

    libegl-mesa0)
      mkdir -p "${dst_libdir}" "${pkg_stage}/usr/share/glvnd/egl_vendor.d"
      cp -a "${src_libdir}"/libEGL_mesa.so.0* "${dst_libdir}/"
      install -m 0644 "${destdir}/usr/share/glvnd/egl_vendor.d/50_mesa.json" \
        "${pkg_stage}/usr/share/glvnd/egl_vendor.d/50_mesa.json"
      ;;

    libglx-mesa0)
      mkdir -p "${dst_libdir}"
      cp -a "${src_libdir}"/libGLX_mesa.so.0* "${dst_libdir}/"
      ln -sf libGLX_mesa.so.0 "${dst_libdir}/libGLX_indirect.so.0"
      ;;

    libgl1-mesa-dri)
      mkdir -p "${dst_libdir}/dri" "${pkg_stage}/usr/share/drirc.d"
      cp -a "${src_libdir}/dri/libdril_dri.so" "${dst_libdir}/dri/"
      cp -a "${src_libdir}/dri"/*_dri.so "${dst_libdir}/dri/"
      if [[ -f "${destdir}/usr/share/drirc.d/00-mesa-defaults.conf" ]]; then
        install -m 0644 "${destdir}/usr/share/drirc.d/00-mesa-defaults.conf" \
          "${pkg_stage}/usr/share/drirc.d/00-mesa-defaults.conf"
      fi
      ;;

    mesa-vulkan-drivers)
      mkdir -p "${dst_libdir}" "${pkg_stage}/usr/share/vulkan/icd.d" "${pkg_stage}/usr/share/drirc.d"
      cp -a "${src_libdir}"/libvulkan_*.so "${dst_libdir}/"
      cp -a "${destdir}/usr/share/vulkan/icd.d"/*.json "${pkg_stage}/usr/share/vulkan/icd.d/"
      if [[ -f "${src_libdir}/libVkLayer_MESA_device_select.so" ]]; then
        cp -a "${src_libdir}/libVkLayer_MESA_device_select.so" "${dst_libdir}/"
      fi
      if [[ -d "${destdir}/usr/share/vulkan/implicit_layer.d" ]]; then
        mkdir -p "${pkg_stage}/usr/share/vulkan/implicit_layer.d"
        cp -a "${destdir}/usr/share/vulkan/implicit_layer.d"/*.json \
          "${pkg_stage}/usr/share/vulkan/implicit_layer.d/"
      fi
      local vk_conf
      for vk_conf in 00-pvr-defaults.conf 00-lavapipe-defaults.conf; do
        if [[ -f "${destdir}/usr/share/drirc.d/${vk_conf}" ]]; then
          install -m 0644 "${destdir}/usr/share/drirc.d/${vk_conf}" \
            "${pkg_stage}/usr/share/drirc.d/${vk_conf}"
        fi
      done
      ;;

    *)
      die "Unknown Mesa subpackage: ${pkg}"
      ;;
  esac
}

# Normalize file and directory permissions inside a staged subpackage tree.
normalize_subpackage_permissions() {
  local pkg_stage="$1"
  find "${pkg_stage}" -type d -exec chmod 0755 {} +
  find "${pkg_stage}/usr" -type f -exec chmod 0644 {} +
}

# Merge comma-separated Debian dependency lists without duplicate entries.
merge_depends() {
  python3 - "$@" <<'PY'
import sys

seen = []
for group in sys.argv[1:]:
    for item in group.split(","):
        dep = item.strip()
        if dep and dep not in seen:
            seen.append(dep)
print(", ".join(seen))
PY
}

# Write DEBIAN/control, DEBIAN/shlibs, DEBIAN/triggers, and DEBIAN/md5sums for a subpackage.
write_subpackage_metadata() {
  local pkg="$1"
  local pkg_stage="$2"
  local pkg_ver="$3"
  local arch="$4"
  local shlib_deps="$5"
  local gallium_soname_ver="$6"

  local debian_dir="${pkg_stage}/DEBIAN"
  mkdir -p "${debian_dir}"

  local installed_kb
  installed_kb="$(du -sk "${pkg_stage}/usr" | awk '{print $1}')"

  local extra_deps=""
  local extra_fields=""
  local short_desc=""
  local long_desc=""
  local shlibs_line=""
  local need_ldconfig=0

  case "${pkg}" in
    mesa-libgallium)
      extra_deps=""
      extra_fields=$'Provides: libglapi-mesa\nBreaks: libglapi-mesa (<< 25.0.0~)\nReplaces: libglapi-mesa (<< 25.0.0~)'
      short_desc="shared infrastructure for OpenTina trimmed Mesa drivers"
      long_desc=" Private Gallium runtime shared across Zink and LLVM software fallback drivers."
      shlibs_line="libgallium ${gallium_soname_ver} mesa-libgallium (>= ${pkg_ver})"
      need_ldconfig=1
      ;;

    libgbm1)
      extra_deps="mesa-libgallium (= ${pkg_ver})"
      short_desc="generic buffer management API -- OpenTina Mesa runtime"
      long_desc=" GBM buffer allocation runtime paired with OpenTina trimmed Mesa."
      shlibs_line="libgbm 1 libgbm1 (>= ${pkg_ver})"
      need_ldconfig=1
      ;;

    libegl-mesa0)
      extra_deps="libgbm1 (= ${pkg_ver}), mesa-libgallium (= ${pkg_ver})"
      extra_fields="Provides: libegl-vendor"
      short_desc="free implementation of the EGL API -- OpenTina Mesa vendor library"
      long_desc=" Mesa GLVND EGL vendor implementation supporting Wayland, X11, and GBM."
      shlibs_line="libEGL_mesa 0 libegl-mesa0 (>= ${pkg_ver})"
      need_ldconfig=1
      ;;

    libglx-mesa0)
      extra_deps="libgl1-mesa-dri (= ${pkg_ver}), mesa-libgallium (= ${pkg_ver})"
      extra_fields=$'Provides: libglx-vendor\nBreaks: glx-diversions (<< 0.8.4~), libopengl-perl (<< 0.6704+dfsg-2)'
      short_desc="free implementation of the OpenGL API -- OpenTina GLX vendor library"
      long_desc=" Mesa GLVND GLX vendor implementation supporting direct and indirect X11 rendering."
      shlibs_line="libGLX_mesa 0 libglx-mesa0 (>= ${pkg_ver})"
      need_ldconfig=1
      ;;

    libgl1-mesa-dri)
      extra_deps="libgbm1 (= ${pkg_ver}), mesa-libgallium (= ${pkg_ver}), libvulkan1"
      extra_fields=$'Breaks: libgl1-amber-dri (<< 21.3.9)\nReplaces: libgl1-amber-dri (<< 21.3.9)'
      short_desc="free implementation of the OpenGL API -- OpenTina DRI modules"
      long_desc=" Trimmed DRI modules providing Zink hardware GL/GLES over Vulkan and llvmpipe fallback."
      ;;

    mesa-vulkan-drivers)
      extra_deps="libvulkan1"
      extra_fields="Provides: vulkan-icd"
      short_desc="OpenTina trimmed Mesa Vulkan graphics drivers (PowerVR + Lavapipe)"
      long_desc=" Includes the Imagination PowerVR Rogue/BXM Vulkan driver (GLES 3.1 / WebGL2 via Zink), Lavapipe software Vulkan fallback, and the Mesa device-select layer."
      need_ldconfig=1
      ;;
  esac

  local final_deps
  final_deps="$(merge_depends "${extra_deps}" "${shlib_deps}")"

  {
    printf 'Package: %s\n' "${pkg}"
    printf 'Source: mesa\n'
    printf 'Version: %s\n' "${pkg_ver}"
    printf 'Section: libs\n'
    printf 'Priority: optional\n'
    printf 'Architecture: %s\n' "${arch}"
    printf 'Multi-Arch: same\n'
    printf 'Installed-Size: %s\n' "${installed_kb}"
    printf 'Maintainer: OpenTina Maintainers <maintainers@opentina.org>\n'
    printf 'Homepage: https://mesa3d.org/\n'
    [[ -n "${final_deps}" ]] && printf 'Depends: %s\n' "${final_deps}"
    [[ -n "${extra_fields}" ]] && printf '%s\n' "${extra_fields}"
    printf 'Description: %s\n' "${short_desc}"
    printf '%s\n' "${long_desc}"
  } > "${debian_dir}/control"
  chmod 0644 "${debian_dir}/control"

  if [[ -n "${shlibs_line}" ]]; then
    printf '%s\n' "${shlibs_line}" > "${debian_dir}/shlibs"
    chmod 0644 "${debian_dir}/shlibs"
  fi

  if [[ "${need_ldconfig}" -eq 1 ]]; then
    printf 'activate-noawait ldconfig\n' > "${debian_dir}/triggers"
    chmod 0644 "${debian_dir}/triggers"
  fi

  (
    cd "${pkg_stage}" || exit 1
    find usr -type f -print0 | LC_ALL=C sort -z | xargs -0 md5sum > "${debian_dir}/md5sums"
  )
  chmod 0644 "${debian_dir}/md5sums"
}
