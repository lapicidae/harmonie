#!/bin/bash
#
# Entrypoint script for the Harmonie Docker container.

set -euo pipefail

# Read version information from file, defaulting to an empty string if missing.
harmonie_version=$(cat /opt/harmonie/version 2>/dev/null || printf '')

export HARMONIE_DATA_DIR="${HARMONIE_DATA_DIR:-/data}"
export HARMONIE_LIBRARIES="${HARMONIE_LIBRARIES:-/music}"
export HARMONIE_HOST="${HARMONIE_HOST:-0.0.0.0}"
export HARMONIE_PORT="${HARMONIE_PORT:-8842}"
export HARMONIE_VERSION="${harmonie_version:-unknown}"

# Read user and group IDs from environment, defaulting to root (0)
readonly user_id="${PUID:-0}"
readonly group_id="${PGID:-0}"

# Validate that PUID and PGID are strictly numeric
if [[ ! "${user_id}" =~ ^[0-9]+$ ]] || [[ ! "${group_id}" =~ ^[0-9]+$ ]]; then
  printf '\e[0;31m[ERROR] PUID (%s) and PGID (%s) must be numeric integers.\e[0m\n' \
    "${user_id}" "${group_id}" >&2
  exit 1
fi

# Ensure data directory exists if missing (skip if already mounted, e.g. under --user)
if [[ ! -d "${HARMONIE_DATA_DIR}" ]]; then
  mkdir -p "${HARMONIE_DATA_DIR}"
fi

# Normalize command so `docker run IMAGE`, `docker run IMAGE --help`, and
# `docker run IMAGE scan` all behave consistently.
if [[ $# -eq 0 ]] || [[ "${1:0:1}" == '-' ]]; then
  set -- harmonie serve "$@"
elif [[ "$1" != "harmonie" ]] && ! command -v "$1" >/dev/null 2>&1; then
  set -- harmonie "$@"
fi

# Display welcome banner when running the service
if [[ "$1" == "harmonie" && "${2:-}" == "serve" ]]; then
  /usr/local/bin/harmonie-banner
fi

# Drop privileges via gosu only when started as root with non-zero PUID/PGID
exec_cmd=()
if [[ "$(id -u)" -eq 0 ]] && [[ "${user_id}" -ne 0 || "${group_id}" -ne 0 ]] && command -v gosu >/dev/null 2>&1; then
  chown -R "${user_id}:${group_id}" "${HARMONIE_DATA_DIR}"
  exec_cmd=(gosu "${user_id}:${group_id}")
fi

exec "${exec_cmd[@]}" "$@"
