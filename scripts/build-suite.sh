#!/usr/bin/env bash
# Top-level orchestrator to build and verify OpenTina Mesa arm64 .deb packages for a target suite.
# Supports two isolated backends:
#   1. --backend docker                       (Docker container, default; ideal for CI & workstations)
#   2. --backend chroot --base-tar <tar.gz>   (Rootfs tarball chroot; ideal for native arm64 builders without Docker)
set -euo pipefail
umask 022

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

usage() {
  cat <<EOF
Usage:
  $0 <trixie|noble> [--backend docker|chroot] [--base-tar <rootfs.tar.gz>] [--apt-mirror <url>] [--verify-only]
EOF
}

SUITE="${1:-}"
[[ -n "${SUITE}" ]] || { usage; exit 1; }
shift

BACKEND="docker"
BASE_TAR=""
APT_MIRROR=""
VERIFY_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)
      BACKEND="${2:-}"; shift 2 ;;
    --base-tar)
      BASE_TAR="$(realpath -m "${2:-}")"; shift 2 ;;
    --apt-mirror)
      APT_MIRROR="${2:-}"; shift 2 ;;
    --verify-only)
      VERIFY_ONLY=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      die "Unknown argument: $1" ;;
  esac
done

load_version_config "${REPO_ROOT}"
load_suite_config "${REPO_ROOT}" "${SUITE}"

CACHE_DIR="$(realpath -m "${MESA_CACHE_DIR:-${REPO_ROOT}/build/cache}")"
SRC_DIR="$(realpath -m "${MESA_SRC_DIR:-${CACHE_DIR}/mesa-${MESA_COMMIT}}")"
DIST_DIR="$(realpath -m "${MESA_DIST_DIR:-${REPO_ROOT}/dist/${MESA_TRACK}}")"
BUILD_ROOT="$(realpath -m "${MESA_BUILD_ROOT:-${REPO_ROOT}/build}")"
mkdir -p "${CACHE_DIR}" "${DIST_DIR}" "${BUILD_ROOT}"

"${REPO_ROOT}/scripts/fetch-source.sh"
[[ -d "${SRC_DIR}" ]] || die "Prepared Mesa source directory not found: ${SRC_DIR}"

# Return 0 if root_dir or any path beneath it is currently an active mountpoint.
chroot_has_mounts() {
  local root_dir="$1"
  [[ -n "${root_dir}" ]] || return 1
  python3 - "${root_dir}" <<'PY'
import os
import re
import sys

target = os.path.realpath(sys.argv[1]).rstrip("/")
if not target:
    sys.exit(1)

def decode_mountinfo_path(raw: str) -> str:
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), raw)

active = []
with open("/proc/self/mountinfo", "r", encoding="utf-8") as fp:
    for line in fp:
        fields = line.split(" ")
        if len(fields) < 5:
            continue
        mp = os.path.realpath(decode_mountinfo_path(fields[4])).rstrip("/")
        if mp == target or mp.startswith(target + "/"):
            active.append(mp)

sys.exit(0 if active else 1)
PY
}

# Unmount all chroot bind mounts without lazy detaching and verify zero mounts remain.
unmount_chroot() {
  local root_dir="$1"
  [[ -n "${root_dir}" && -e "${root_dir}" ]] || return 0

  local mp attempt
  for ((attempt=1; attempt<=2; attempt++)); do
    for mp in work/dist work/src work/cache work/repo dev/pts dev sys proc; do
      if [[ -e "${root_dir}/${mp}" ]]; then
        sudo -n umount "${root_dir}/${mp}" 2>/dev/null || true
      fi
    done
    if ! chroot_has_mounts "${root_dir}"; then
      return 0
    fi
    sleep 1
  done

  if chroot_has_mounts "${root_dir}"; then
    log_error "Active mounts still remain under ${root_dir}; refusing destructive cleanup."
    return 1
  fi
  return 0
}

# Safely unmount and delete a temporary chroot directory only after verifying zero active submounts.
safe_remove_chroot() {
  local root_dir="$1"
  [[ -n "${root_dir}" && -e "${root_dir}" ]] || return 0

  if ! unmount_chroot "${root_dir}"; then
    log_error "Preserving ${root_dir} because one or more bind mounts could not be unmounted."
    return 1
  fi
  if chroot_has_mounts "${root_dir}"; then
    log_error "Preserving ${root_dir} because submounts are still active."
    return 1
  fi

  sudo -n rm -rf --one-file-system "${root_dir}"
}

configure_chroot_apt() {
  local root_dir="$1"
  sudo -n cp -L /etc/resolv.conf "${root_dir}/etc/resolv.conf"
  sudo -n rm -f "${root_dir}"/etc/apt/sources.list.d/* 2>/dev/null || true
  if [[ "${SUITE_NAME}" == "trixie" ]]; then
    local mirror="${APT_MIRROR:-http://deb.debian.org/debian}"
    local sec_mirror="http://security.debian.org/debian-security"
    if [[ "${mirror}" == *"mirrors.ustc.edu.cn"* ]]; then
      sec_mirror="http://mirrors.ustc.edu.cn/debian-security"
    fi
    cat <<EOF | sudo -n tee "${root_dir}/etc/apt/sources.list" >/dev/null
deb ${mirror}/ trixie main contrib non-free non-free-firmware
deb ${mirror}/ trixie-updates main contrib non-free non-free-firmware
deb ${sec_mirror}/ trixie-security main contrib non-free non-free-firmware
EOF
  elif [[ "${SUITE_NAME}" == "noble" ]]; then
    local mirror="${APT_MIRROR:-http://ports.ubuntu.com/ubuntu-ports}"
    cat <<EOF | sudo -n tee "${root_dir}/etc/apt/sources.list" >/dev/null
deb ${mirror}/ noble main restricted universe multiverse
deb ${mirror}/ noble-updates main restricted universe multiverse
deb ${mirror}/ noble-security main restricted universe multiverse
EOF
  fi
}

unpack_base_tar_into() {
  local tar_path="$1"
  local dest_dir="$2"
  if chroot_has_mounts "${dest_dir}"; then
    die "Refusing to unpack into ${dest_dir}: active mounts detected"
  fi
  sudo -n mkdir -p "${dest_dir}"
  # Support flat rootfs tarballs (ubuntu-base) as well as 'rootfs/' and './rootfs/' archives.
  local first_entry strip_args=()
  first_entry="$(set +o pipefail; tar -tzf "${tar_path}" | grep -v -E '^\./?$' | head -n 1)"
  if [[ "${first_entry}" == ./rootfs || "${first_entry}" == ./rootfs/* ]]; then
    strip_args=(--strip-components=2)
  elif [[ "${first_entry}" == rootfs || "${first_entry}" == rootfs/* ]]; then
    strip_args=(--strip-components=1)
  fi
  sudo -n tar -xzpf "${tar_path}" "${strip_args[@]}" -C "${dest_dir}"
  [[ -d "${dest_dir}/usr" && -d "${dest_dir}/etc" ]] || \
    die "Archive ${tar_path} did not unpack a valid rootfs (/usr and /etc missing in ${dest_dir})"
}

run_in_chroot() {
  local root_dir="$1"
  shift
  sudo -n mkdir -p \
    "${root_dir}/proc" "${root_dir}/sys" "${root_dir}/dev/pts" \
    "${root_dir}/work/repo" "${root_dir}/work/cache" "${root_dir}/work/src" \
    "${root_dir}/work/dist" "${root_dir}/work/build"

  sudo -n mount --bind /proc "${root_dir}/proc"
  sudo -n mount --bind /sys "${root_dir}/sys"
  sudo -n mount --bind /dev "${root_dir}/dev"
  # Detach the /dev bind from the host peer group so chroot mounts and
  # unmounts below it never propagate to the host /dev/pts.
  sudo -n mount --make-private "${root_dir}/dev"
  sudo -n mount -t devpts -o newinstance,ptmxmode=0666,mode=620,gid=5 \
    devpts "${root_dir}/dev/pts"
  sudo -n mount --bind -o ro "${REPO_ROOT}" "${root_dir}/work/repo"
  sudo -n mount --bind -o ro "${CACHE_DIR}" "${root_dir}/work/cache"
  sudo -n mount --bind -o ro "${SRC_DIR}" "${root_dir}/work/src"
  sudo -n mount --bind "${DIST_DIR}" "${root_dir}/work/dist"

  local rc=0 umount_rc=0
  sudo -n chroot "${root_dir}" /usr/bin/env \
    MESA_TRACK="${MESA_TRACK}" \
    MESA_CACHE_DIR=/work/cache \
    MESA_SRC_DIR=/work/src \
    MESA_DIST_DIR=/work/dist \
    MESA_SUITE_WORK_DIR="/work/build/${SUITE_NAME}" \
    NINJA_JOBS="${NINJA_JOBS:-$(nproc)}" \
    "$@" || rc=$?

  unmount_chroot "${root_dir}" || umount_rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    return "${rc}"
  fi
  return "${umount_rc}"
}

case "${BACKEND}" in
  docker)
    if [[ "${VERIFY_ONLY}" -eq 0 ]]; then
      log_info "Building ${SUITE_NAME} in clean Docker container (${DOCKER_IMAGE}, linux/arm64)..."
      docker run --rm --platform linux/arm64 -e MESA_TRACK \
        -v "${REPO_ROOT}:/work/repo:ro" \
        -v "${CACHE_DIR}:/work/cache:ro" \
        -v "${SRC_DIR}:/work/src:ro" \
        -v "${DIST_DIR}:/work/dist" \
        -e MESA_CACHE_DIR=/work/cache \
        -e MESA_SRC_DIR=/work/src \
        -e MESA_DIST_DIR=/work/dist \
        -e NINJA_JOBS="${NINJA_JOBS:-$(nproc)}" \
        "${DOCKER_IMAGE}" \
        bash /work/repo/scripts/build-in-root.sh "${SUITE_NAME}"
    fi

    log_info "Verifying ${SUITE_NAME} .debs in a second brand-new Docker container (${DOCKER_IMAGE})..."
    docker run --rm --platform linux/arm64 -e MESA_TRACK \
      -v "${REPO_ROOT}:/work/repo:ro" \
      -v "${DIST_DIR}:/work/dist:ro" \
      "${DOCKER_IMAGE}" \
      bash /work/repo/scripts/verify-debs.sh "${SUITE_NAME}" "/work/dist/${SUITE_NAME}"

    sudo -n chown -R "$(id -u):$(id -g)" "${DIST_DIR}/${SUITE_NAME}" 2>/dev/null || true
    ;;

  chroot)
    [[ -n "${BASE_TAR}" && -f "${BASE_TAR}" ]] || die "--backend chroot requires --base-tar <existing-rootfs.tar.gz>"
    [[ "$(uname -m)" == "aarch64" ]] || die "--backend chroot requires a native aarch64 host"

    BUILD_CHROOT=""
    VERIFY_CHROOT=""
    cleanup_chroots() {
      local exit_status=$?
      set +e
      local cleanup_rc=0
      for root_dir in "${BUILD_CHROOT}" "${VERIFY_CHROOT}"; do
        if [[ -n "${root_dir}" && -e "${root_dir}" ]]; then
          safe_remove_chroot "${root_dir}" || cleanup_rc=1
        fi
      done
      if [[ "${exit_status}" -eq 0 && "${cleanup_rc}" -ne 0 ]]; then
        exit "${cleanup_rc}"
      fi
      exit "${exit_status}"
    }
    trap cleanup_chroots EXIT

    if [[ "${VERIFY_ONLY}" -eq 0 ]]; then
      BUILD_CHROOT="$(mktemp -d "${BUILD_ROOT}/chroot-build-${SUITE_NAME}.XXXXXX")"
      log_info "Unpacking isolated build chroot (${BUILD_CHROOT}) for ${SUITE_NAME} from $(basename "${BASE_TAR}")..."
      unpack_base_tar_into "${BASE_TAR}" "${BUILD_CHROOT}"
      configure_chroot_apt "${BUILD_CHROOT}"
      run_in_chroot "${BUILD_CHROOT}" /bin/bash /work/repo/scripts/build-in-root.sh "${SUITE_NAME}"
      safe_remove_chroot "${BUILD_CHROOT}"
      BUILD_CHROOT=""
    fi

    VERIFY_CHROOT="$(mktemp -d "${BUILD_ROOT}/chroot-verify-${SUITE_NAME}.XXXXXX")"
    log_info "Unpacking isolated clean verification chroot (${VERIFY_CHROOT}) for ${SUITE_NAME}..."
    unpack_base_tar_into "${BASE_TAR}" "${VERIFY_CHROOT}"
    configure_chroot_apt "${VERIFY_CHROOT}"
    run_in_chroot "${VERIFY_CHROOT}" /bin/bash /work/repo/scripts/verify-debs.sh "${SUITE_NAME}" "/work/dist/${SUITE_NAME}"
    safe_remove_chroot "${VERIFY_CHROOT}"
    VERIFY_CHROOT=""
    trap - EXIT

    sudo -n chown -R "$(id -u):$(id -g)" "${DIST_DIR}/${SUITE_NAME}"
    ;;

  *)
    die "Unsupported --backend '${BACKEND}' (expected docker or chroot)"
    ;;
esac

log_info "Completed build + clean verification for ${SUITE_NAME}: ${DIST_DIR}/${SUITE_NAME}"
