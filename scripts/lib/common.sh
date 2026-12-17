#!/usr/bin/env bash
# Shared logging, checksum verification, and configuration loaders for OpenTina Mesa packaging.

log_info() {
  printf '[mesa-pkg] INFO: %s\n' "$*"
}

log_warn() {
  printf '[mesa-pkg] WARN: %s\n' "$*" >&2
}

log_error() {
  printf '[mesa-pkg] ERROR: %s\n' "$*" >&2
}

die() {
  log_error "$*"
  exit 1
}

# Validate that a string is a 64-character hexadecimal SHA-256 digest.
validate_sha256_hex() {
  local digest="${1:-}"
  local label="${2:-SHA-256}"
  case "${#digest}:${digest}" in
    64:*[!0-9a-fA-F]*)
      die "${label} must be a 64-character hex SHA-256 digest (got invalid characters)" ;;
    64:*)
      return 0 ;;
    *)
      die "${label} must be a 64-character hex SHA-256 digest (got length ${#digest})" ;;
  esac
}

# Verify an existing file against a 64-character hex SHA-256 digest.
verify_sha256() {
  local filepath="$1"
  local expected="$2"
  validate_sha256_hex "${expected}" "Expected digest for ${filepath}"
  [[ -f "${filepath}" ]] || return 1
  printf '%s  %s\n' "${expected}" "${filepath}" | sha256sum --strict -c - >/dev/null 2>&1
}

# Download a URL to dest_path atomically and verify its SHA-256 digest.
download_verified() {
  local url="$1"
  local dest_path="$2"
  local expected_sha="$3"
  local part_path="${dest_path}.part"

  validate_sha256_hex "${expected_sha}" "SHA-256 for $(basename "${dest_path}")"
  if verify_sha256 "${dest_path}" "${expected_sha}"; then
    log_info "Verified cached $(basename "${dest_path}")"
    return 0
  fi

  rm -f "${dest_path}" "${part_path}"
  log_info "Downloading $(basename "${dest_path}") from ${url}..."
  local attempt
  for attempt in $(seq 1 8); do
    if curl -fL -C - --connect-timeout 20 --retry 3 --retry-delay 2 -o "${part_path}" "${url}"; then
      break
    fi
    log_warn "Download attempt ${attempt}/8 interrupted for $(basename "${dest_path}"); retrying..."
    sleep 2
  done

  if ! verify_sha256 "${part_path}" "${expected_sha}"; then
    rm -f "${part_path}"
    die "SHA-256 mismatch after downloading ${url}"
  fi

  mv -f "${part_path}" "${dest_path}"
  log_info "Verified SHA-256 for $(basename "${dest_path}")"
}

# Load VERSION metadata from repository root and compute base package version strings.
load_version_config() {
  local repo_root="$1"
  local version_file="${repo_root}/VERSION"
  [[ -f "${version_file}" ]] || die "Missing VERSION file at ${version_file}"
  # shellcheck disable=SC1090
  source "${version_file}"

  [[ -n "${MESA_UPSTREAM_BASE:-}" ]] || die "MESA_UPSTREAM_BASE unset in VERSION"
  [[ -n "${MESA_COMMIT:-}" ]] || die "MESA_COMMIT unset in VERSION"
  [[ -n "${DEB_REVISION:-}" ]] || die "DEB_REVISION unset in VERSION"

  MESA_SHORT_COMMIT="${MESA_COMMIT:0:7}"
  MESA_BASE_DEB_VERSION="${MESA_DEB_UPSTREAM}-${DEB_REVISION}"
  export MESA_SHORT_COMMIT MESA_BASE_DEB_VERSION
}

# Load target suite configuration (trixie or noble).
load_suite_config() {
  local repo_root="$1"
  local suite="$2"
  local suite_file="${repo_root}/config/suites/${suite}.conf"
  [[ -f "${suite_file}" ]] || die "Unsupported suite '${suite}' (missing ${suite_file})"
  # shellcheck disable=SC1090
  source "${suite_file}"

  [[ -n "${SUITE_NAME:-}" ]] || die "SUITE_NAME unset in ${suite_file}"
  [[ -n "${SUITE_VERSION_SUFFIX:-}" ]] || die "SUITE_VERSION_SUFFIX unset in ${suite_file}"
  SUITE_PKG_VERSION="${MESA_BASE_DEB_VERSION}${SUITE_VERSION_SUFFIX}"
  export SUITE_NAME SUITE_VERSION_SUFFIX SUITE_PKG_VERSION
}
