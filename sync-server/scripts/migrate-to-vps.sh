#!/usr/bin/env bash
set -euo pipefail

ACTION=""
TARGET=""
SSH_PORT=22
REMOTE_REPO_DIR="/root/ShardX-Wayfern"
REPO_URL=""
REPO_REF="main"
OUTPUT_DIR="/root"
REMOTE_UPLOAD_DIR="/root"
RESTORE_ARCHIVE=""
RESTORE_CHECKSUM=""
WAIT_SECONDS=180
OLD_STOPPED=false
OLD_SEQ="unknown"
OLD_PROTOCOL="unknown"
ARCHIVE=""
CHECKSUM=""
SSH_CONTROL_PATH=""
SSH_MASTER_OPEN=false
TEMP_FILES=()
SSH_OPTIONS=()
SCP_OPTIONS=()

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SYNC_DIR}/.." && pwd)"

usage() {
  cat <<'EOF'
Usage:
  sudo bash scripts/migrate-to-vps.sh
  sudo bash scripts/migrate-to-vps.sh --target root@NEW_VPS [options]
  sudo bash scripts/migrate-to-vps.sh --backup-only [options]
  sudo bash scripts/migrate-to-vps.sh --restore ARCHIVE [options]
  sudo bash scripts/migrate-to-vps.sh --status

Running without arguments opens an interactive menu.

Actions:
  --target USER@HOST       Migrate this server to a new VPS.
  --backup-only            Create a consistent backup, then restart this server.
  --restore ARCHIVE        Restore an archive on this VPS.
  --status                 Show local Compose and sync health status.

Options:
  --ssh-port PORT          SSH port (default: 22).
  --remote-repo-dir PATH   Checkout on the new VPS
                           (default: /root/ShardX-Wayfern).
  --repo-url URL           Git repository URL (default: current origin).
  --repo-ref REF           Branch or tag to deploy (default: main).
  --output-dir PATH        Backup directory on the old VPS (default: /root).
  --remote-upload-dir PATH Upload directory on the new VPS (default: /root).
  --checksum PATH          Checksum for --restore (default: ARCHIVE.sha256).
  --wait SECONDS           Restore health timeout (default: 180).
  -h, --help               Show this help.

Before migration, stop every ShardX browser profile and wait for sync to finish.
The old and new servers must never serve the same dataset at the same time.
EOF
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

close_ssh_master() {
  if [ "${SSH_MASTER_OPEN}" = true ] && [ -n "${TARGET}" ]; then
    ssh "${SSH_OPTIONS[@]}" -O exit "${TARGET}" >/dev/null 2>&1 || true
    SSH_MASTER_OPEN=false
  fi
  [ -z "${SSH_CONTROL_PATH}" ] || rm -f -- "${SSH_CONTROL_PATH}"
}

on_exit() {
  local status=$?
  trap - EXIT

  if [ "${#TEMP_FILES[@]}" -gt 0 ]; then
    rm -f -- "${TEMP_FILES[@]}"
  fi
  close_ssh_master

  if [ "${OLD_STOPPED}" = true ] && [ "${ACTION}" = "backup" ]; then
    echo "Restarting the local server after backup interruption or failure..." >&2
    if (cd "${SYNC_DIR}" && docker compose up -d); then
      OLD_STOPPED=false
      echo "The local server was restarted." >&2
    else
      echo "Automatic restart failed. Run: cd '${SYNC_DIR}' && docker compose up -d" >&2
    fi
  elif [ "${status}" -ne 0 ] && [ "${OLD_STOPPED}" = true ]; then
    cat >&2 <<EOF

Migration failed after the old server was stopped.
The old data and migration archive were preserved.

Choose only one recovery path:
  1. Roll back the old VPS:
       cd '${SYNC_DIR}' && docker compose up -d
  2. Keep the old VPS stopped and repair the new VPS.

Never run both servers with the same dataset at the same time.
EOF
    [ -n "${ARCHIVE}" ] && echo "Local archive: ${ARCHIVE}" >&2
  fi

  exit "${status}"
}
trap on_exit EXIT

set_action() {
  local requested="$1"
  if [ -n "${ACTION}" ] && [ "${ACTION}" != "${requested}" ]; then
    fail "choose only one action"
  fi
  ACTION="${requested}"
}

read_env_value() {
  local file="$1"
  local key="$2"
  local line=""
  local value
  while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in
      "${key}="*)
        value="${line#*=}"
        printf '%s' "${value%$'\r'}"
        return 0
        ;;
    esac
  done < "${file}"
}

prompt_default() {
  local prompt="$1"
  local default_value="$2"
  local answer
  read -r -p "${prompt} [${default_value}]: " answer
  printf '%s' "${answer:-${default_value}}"
}

confirm() {
  local prompt="$1"
  local answer
  read -r -p "${prompt} [y/N]: " answer
  case "${answer}" in
    y|Y|yes|YES|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

require_root() {
  [ "${EUID:-$(id -u)}" -eq 0 ] || fail "run this script as root"
}

require_command() {
  command -v "$1" >/dev/null || fail "required command not found: $1"
}

require_source_server() {
  local command
  require_root
  for command in curl docker sha256sum tar du df python3; do
    require_command "${command}"
  done
  docker compose version >/dev/null || fail "Docker Compose plugin is unavailable"
  [ -f "${SYNC_DIR}/.env" ] || fail "${SYNC_DIR}/.env is missing"
  [ -f "${SYNC_DIR}/data/sync.sqlite" ] || fail "${SYNC_DIR}/data/sync.sqlite is missing"
  [ -d "${SYNC_DIR}/minio-data" ] || fail "${SYNC_DIR}/minio-data is missing"
}

parse_health() {
  local health_file="$1"
  local minimum_protocol="$2"
  mapfile -t HEALTH_VALUES < <(python3 - "${health_file}" "${minimum_protocol}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    health = json.load(handle)

protocol = health.get("sync_protocol", 1)
seq = health.get("seq")
workspace = health.get("workspace_id")
valid = (
    health.get("ok") is True
    and isinstance(protocol, int)
    and protocol >= int(sys.argv[2])
    and isinstance(seq, int)
    and seq >= 0
    and isinstance(workspace, str)
    and bool(workspace)
    and health.get("object_storage") is True
)
if not valid:
    raise SystemExit(1)
print(protocol)
print(seq)
print(workspace)
PY
  )
  [ "${#HEALTH_VALUES[@]}" -eq 3 ] || return 1
  HEALTH_PROTOCOL="${HEALTH_VALUES[0]}"
  HEALTH_SEQ="${HEALTH_VALUES[1]}"
  HEALTH_WORKSPACE="${HEALTH_VALUES[2]}"
}

read_local_health() {
  local minimum_protocol="$1"
  local health_file port
  health_file="$(mktemp)"
  TEMP_FILES+=("${health_file}")
  port="$(read_env_value "${SYNC_DIR}/.env" PORT)"
  port="${port:-8080}"
  curl -fsS --max-time 10 "http://127.0.0.1:${port}/health" > "${health_file}" || return 1
  parse_health "${health_file}" "${minimum_protocol}"
}

wait_for_local_health() {
  local minimum_protocol="$1"
  local deadline=$((SECONDS + WAIT_SECONDS))
  while [ "${SECONDS}" -lt "${deadline}" ]; do
    if read_local_health "${minimum_protocol}"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

check_source_health() {
  read_local_health 1 || fail "the old sync server is not healthy with object storage enabled"
  OLD_PROTOCOL="${HEALTH_PROTOCOL}"
  OLD_SEQ="${HEALTH_SEQ}"
  echo "Old server verified: protocol=${OLD_PROTOCOL} seq=${OLD_SEQ} workspace=${HEALTH_WORKSPACE}"
}

source_size_bytes() {
  du -sb "${SYNC_DIR}/.env" "${SYNC_DIR}/data" "${SYNC_DIR}/minio-data" |
    python3 -c 'import sys; print(sum(int(line.split()[0]) for line in sys.stdin))'
}

check_local_space() {
  local source_bytes="$1"
  local local_free required_local
  mkdir -p "${OUTPUT_DIR}"
  [ -d "${OUTPUT_DIR}" ] || fail "cannot create output directory: ${OUTPUT_DIR}"
  local_free="$(df -PB1 "${OUTPUT_DIR}" | python3 -c 'import sys; lines=sys.stdin.read().splitlines(); print(lines[-1].split()[3])')"
  required_local=$((source_bytes + source_bytes / 5 + 104857600))
  [ "${local_free}" -ge "${required_local}" ] || fail "not enough local disk space for the migration archive"
}

init_ssh() {
  [ -n "${TARGET}" ] || fail "the new VPS target is required"
  [[ "${SSH_PORT}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "${SSH_PORT}" -le 65535 ] || fail "invalid SSH port"
  [[ "${TARGET}" != -* ]] || fail "invalid SSH target"
  require_command ssh
  require_command scp

  SSH_CONTROL_PATH="/tmp/shardx-sync-ssh-$$"
  SSH_OPTIONS=(
    -p "${SSH_PORT}"
    -o ControlMaster=auto
    -o ControlPersist=600
    -o "ControlPath=${SSH_CONTROL_PATH}"
  )
  SCP_OPTIONS=(
    -P "${SSH_PORT}"
    -o ControlMaster=auto
    -o ControlPersist=600
    -o "ControlPath=${SSH_CONTROL_PATH}"
  )
}

check_remote() {
  local source_bytes="$1"
  local remote_preflight remote_free required_remote

  case "${REMOTE_REPO_DIR}" in
    /root/*) ;;
    *) fail "--remote-repo-dir must be below /root" ;;
  esac
  case "${REMOTE_UPLOAD_DIR}" in
    /root|/root/*) ;;
    *) fail "--remote-upload-dir must be /root or below it" ;;
  esac

  echo "Connecting to ${TARGET}. SSH may ask for the host key and password once."
  if ! ssh "${SSH_OPTIONS[@]}" "${TARGET}" 'test "$(id -u)" -eq 0'; then
    SSH_MASTER_OPEN=true
    fail "the SSH target must be reachable as root"
  fi
  SSH_MASTER_OPEN=true

  printf -v remote_preflight 'mkdir -p %q && df -PB1 %q | tail -n 1 | tr -s " " | cut -d" " -f4' \
    "${REMOTE_UPLOAD_DIR}" "${REMOTE_UPLOAD_DIR}"
  remote_free="$(ssh "${SSH_OPTIONS[@]}" "${TARGET}" "${remote_preflight}")"
  [[ "${remote_free}" =~ ^[0-9]+$ ]] || fail "could not determine free disk space on the new VPS"
  required_remote=$((source_bytes * 2 + source_bytes / 2 + 524288000))
  [ "${remote_free}" -ge "${required_remote}" ] || fail "not enough disk space on the new VPS"
}

create_backup() {
  local restart_after="$1"
  local stamp archive_name checksum_name

  echo "Stopping the old sync server for a consistent backup..."
  (cd "${SYNC_DIR}" && docker compose stop)
  OLD_STOPPED=true

  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  ARCHIVE="${OUTPUT_DIR%/}/shardx-sync-migration-${stamp}.tar.gz"
  CHECKSUM="${ARCHIVE}.sha256"

  tar --numeric-owner -czf "${ARCHIVE}" -C "${SYNC_DIR}" .env data minio-data
  archive_name="$(basename "${ARCHIVE}")"
  checksum_name="$(basename "${CHECKSUM}")"
  (
    cd "${OUTPUT_DIR}"
    sha256sum "${archive_name}" > "${checksum_name}"
  )
  chmod 600 "${ARCHIVE}" "${CHECKSUM}"

  if [ "${restart_after}" = true ]; then
    echo "Backup created. Restarting the local sync server..."
    (cd "${SYNC_DIR}" && docker compose up -d)
    wait_for_local_health 1 || fail "the local server did not become healthy after backup"
    OLD_STOPPED=false
  fi
}

run_backup() {
  local source_bytes
  require_source_server
  check_source_health
  source_bytes="$(source_size_bytes)"
  check_local_space "${source_bytes}"
  create_backup true

  cat <<EOF

Backup completed successfully.
Archive: ${ARCHIVE}
Checksum: ${CHECKSUM}
Local server: running
EOF
}

run_remote_restore() {
  local archive_name checksum_name remote_archive remote_checksum remote_command
  archive_name="$(basename "${ARCHIVE}")"
  checksum_name="$(basename "${CHECKSUM}")"
  remote_archive="${REMOTE_UPLOAD_DIR%/}/${archive_name}"
  remote_checksum="${REMOTE_UPLOAD_DIR%/}/${checksum_name}"

  echo "Transferring the encrypted credentials and sync data over SSH..."
  scp "${SCP_OPTIONS[@]}" -p "${ARCHIVE}" "${CHECKSUM}" \
    "${TARGET}:${REMOTE_UPLOAD_DIR%/}/"

  printf -v remote_command 'bash -s -- %q %q %q %q %q %q' \
    "${REMOTE_REPO_DIR}" "${REPO_URL}" "${REPO_REF}" \
    "${remote_archive}" "${remote_checksum}" "${OLD_SEQ}"

  ssh "${SSH_OPTIONS[@]}" "${TARGET}" "${remote_command}" <<'REMOTE_SCRIPT'
set -euo pipefail

repo_dir="$1"
repo_url="$2"
repo_ref="$3"
archive="$4"
checksum="$5"
old_seq="$6"

case "${repo_dir}" in
  /root/*) ;;
  *) echo "Repository directory must be below /root: ${repo_dir}" >&2; exit 1 ;;
esac
case "${archive}" in
  /root/*) ;;
  *) echo "Archive path must be below /root: ${archive}" >&2; exit 1 ;;
esac
case "${checksum}" in
  /root/*) ;;
  *) echo "Checksum path must be below /root: ${checksum}" >&2; exit 1 ;;
esac
[[ "${old_seq}" =~ ^[0-9]+$ ]] || { echo "Invalid source sequence" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl git python3

if [ -d "${repo_dir}/.git" ]; then
  dirty="$(git -C "${repo_dir}" status --porcelain --untracked-files=all -- . \
    ':(exclude)sync-server/.env' \
    ':(exclude)sync-server/data' \
    ':(exclude)sync-server/data/**' \
    ':(exclude)sync-server/minio-data' \
    ':(exclude)sync-server/minio-data/**')"
  [ -z "${dirty}" ] || {
    echo "Remote repository has local changes outside sync runtime data: ${repo_dir}" >&2
    printf '%s\n' "${dirty}" >&2
    exit 1
  }
  git -C "${repo_dir}" fetch --tags origin "${repo_ref}"
  git -C "${repo_dir}" checkout --detach FETCH_HEAD
elif [ -e "${repo_dir}" ]; then
  echo "Remote repository path exists but is not a Git checkout: ${repo_dir}" >&2
  exit 1
else
  mkdir -p "$(dirname "${repo_dir}")"
  git clone --branch "${repo_ref}" --single-branch "${repo_url}" "${repo_dir}"
fi

sync_dir="${repo_dir}/sync-server"
bash "${sync_dir}/scripts/install-ubuntu.sh" --prepare-only
bash "${sync_dir}/scripts/restore-migration.sh" \
  --archive "${archive}" \
  --checksum "${checksum}" \
  --sync-dir "${sync_dir}" \
  --minimum-seq "${old_seq}"
REMOTE_SCRIPT
}

run_migration() {
  local source_bytes
  require_source_server
  check_source_health
  source_bytes="$(source_size_bytes)"
  check_local_space "${source_bytes}"
  init_ssh
  check_remote "${source_bytes}"
  create_backup false
  run_remote_restore

  cat <<EOF

Migration completed successfully.
Old VPS: stopped (leave it stopped).
New VPS: restored and verified with sync protocol 2.
Old protocol: ${OLD_PROTOCOL}
Old sequence: ${OLD_SEQ}
Local backup: ${ARCHIVE}
Local checksum: ${CHECKSUM}

Next steps:
  1. Point the sync domain/DNS to the new VPS, or update Server URL in ShardX.
  2. Keep every browser profile closed, then click Test connection and Sync now
     from one device.
  3. Keep the old VPS and this archive for several days.

Rollback, in this order:
  1. New VPS: cd '${REMOTE_REPO_DIR}/sync-server' && docker compose stop
  2. Point DNS or Server URL back to the old VPS.
  3. Old VPS: cd '${SYNC_DIR}' && docker compose up -d
EOF

  OLD_STOPPED=false
}

ensure_docker_ready() {
  require_root
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    return 0
  fi
  echo "Docker Compose is not ready. Installing it first..."
  bash "${SCRIPT_DIR}/install-ubuntu.sh" --prepare-only
}

run_restore() {
  local args
  require_root
  [ -n "${RESTORE_ARCHIVE}" ] || fail "an archive path is required"
  ensure_docker_ready
  args=(
    --archive "${RESTORE_ARCHIVE}"
    --sync-dir "${SYNC_DIR}"
    --wait "${WAIT_SECONDS}"
  )
  if [ -n "${RESTORE_CHECKSUM}" ]; then
    args+=(--checksum "${RESTORE_CHECKSUM}")
  fi
  bash "${SCRIPT_DIR}/restore-migration.sh" "${args[@]}"
}

show_status() {
  local port health_file
  require_root
  echo "ShardX Sync Server status"
  echo "Directory: ${SYNC_DIR}"

  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    (cd "${SYNC_DIR}" && docker compose ps) || true
  else
    echo "Docker Compose: not installed"
  fi

  if [ ! -f "${SYNC_DIR}/.env" ]; then
    echo "Health: unavailable (.env is missing)"
    return 0
  fi

  port="$(read_env_value "${SYNC_DIR}/.env" PORT)"
  port="${port:-8080}"
  health_file="$(mktemp)"
  TEMP_FILES+=("${health_file}")
  if curl -fsS --max-time 5 "http://127.0.0.1:${port}/health" > "${health_file}" 2>/dev/null &&
     parse_health "${health_file}" 1; then
    echo "Health: ready"
    echo "Protocol: ${HEALTH_PROTOCOL}"
    echo "Workspace: ${HEALTH_WORKSPACE}"
    echo "Sequence: ${HEALTH_SEQ}"
    echo "Object storage: enabled"
  else
    echo "Health: not reachable on 127.0.0.1:${port}"
  fi
}

latest_archive() {
  local archives=(/root/shardx-sync-migration-*.tar.gz)
  if [ -e "${archives[0]}" ]; then
    printf '%s' "${archives[${#archives[@]}-1]}"
  fi
}

interactive_menu() {
  local choice host user port latest archive checksum
  while true; do
    cat <<'EOF'

ShardX Sync Server Migration
============================
1. Migrate this old VPS to a new VPS
2. Create a consistent backup only
3. Restore a migration archive on this VPS
4. Show sync server status
5. Exit
EOF
    read -r -p "Choose an option [1-5]: " choice
    case "${choice}" in
      1)
        set_action migrate
        read -r -p "New VPS IP address or hostname: " host
        [ -n "${host}" ] || fail "the new VPS host is required"
        user="$(prompt_default "SSH user" "root")"
        port="$(prompt_default "SSH port" "22")"
        TARGET="${user}@${host}"
        SSH_PORT="${port}"
        REMOTE_REPO_DIR="$(prompt_default "Repository directory on the new VPS" "/root/ShardX-Wayfern")"
        REPO_REF="$(prompt_default "Git branch or tag" "main")"
        echo
        echo "Old server: ${SYNC_DIR}"
        echo "New server: ${TARGET}:${REMOTE_REPO_DIR}/sync-server"
        echo "Backup directory: ${OUTPUT_DIR}"
        echo "The old server will remain stopped after a successful migration."
        confirm "Start migration now?" || { echo "Migration cancelled."; exit 0; }
        run_migration
        return
        ;;
      2)
        set_action backup
        echo "The sync server will stop briefly while the backup is created."
        confirm "Create a backup in ${OUTPUT_DIR}?" || { echo "Backup cancelled."; exit 0; }
        run_backup
        return
        ;;
      3)
        set_action restore
        latest="$(latest_archive)"
        if [ -n "${latest}" ]; then
          archive="$(prompt_default "Migration archive" "${latest}")"
        else
          read -r -p "Migration archive path: " archive
        fi
        [ -n "${archive}" ] || fail "an archive path is required"
        checksum="$(prompt_default "Checksum file" "${archive}.sha256")"
        RESTORE_ARCHIVE="${archive}"
        RESTORE_CHECKSUM="${checksum}"
        echo "Existing .env, data, and minio-data will be moved to a timestamped backup."
        confirm "Restore this archive on the current VPS?" || { echo "Restore cancelled."; exit 0; }
        run_restore
        return
        ;;
      4)
        set_action status
        show_status
        return
        ;;
      5)
        echo "No changes were made."
        return
        ;;
      *) echo "Invalid option." ;;
    esac
  done
}

if command -v git >/dev/null && git -C "${REPO_ROOT}" remote get-url origin >/dev/null 2>&1; then
  REPO_URL="$(git -C "${REPO_ROOT}" remote get-url origin)"
fi
REPO_URL="${REPO_URL:-https://github.com/zhetaa666/ShardX-Wayfern.git}"

if [ "$#" -eq 0 ]; then
  interactive_menu
  exit 0
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    --target)
      [ "$#" -ge 2 ] || fail "--target requires USER@HOST"
      set_action migrate
      TARGET="$2"
      shift
      ;;
    --backup-only)
      set_action backup
      ;;
    --restore)
      [ "$#" -ge 2 ] || fail "--restore requires an archive path"
      set_action restore
      RESTORE_ARCHIVE="$2"
      shift
      ;;
    --status)
      set_action status
      ;;
    --ssh-port)
      [ "$#" -ge 2 ] || fail "--ssh-port requires a port"
      SSH_PORT="$2"
      shift
      ;;
    --remote-repo-dir)
      [ "$#" -ge 2 ] || fail "--remote-repo-dir requires a path"
      REMOTE_REPO_DIR="$2"
      shift
      ;;
    --repo-url)
      [ "$#" -ge 2 ] || fail "--repo-url requires a URL"
      REPO_URL="$2"
      shift
      ;;
    --repo-ref)
      [ "$#" -ge 2 ] || fail "--repo-ref requires a branch or tag"
      REPO_REF="$2"
      shift
      ;;
    --output-dir)
      [ "$#" -ge 2 ] || fail "--output-dir requires a path"
      OUTPUT_DIR="$2"
      shift
      ;;
    --remote-upload-dir)
      [ "$#" -ge 2 ] || fail "--remote-upload-dir requires a path"
      REMOTE_UPLOAD_DIR="$2"
      shift
      ;;
    --checksum)
      [ "$#" -ge 2 ] || fail "--checksum requires a path"
      RESTORE_CHECKSUM="$2"
      shift
      ;;
    --wait)
      [ "$#" -ge 2 ] || fail "--wait requires seconds"
      WAIT_SECONDS="$2"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) fail "unknown option: $1" ;;
  esac
  shift
done

[[ "${WAIT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || fail "--wait must be a positive integer"
case "${ACTION}" in
  migrate) run_migration ;;
  backup) run_backup ;;
  restore) run_restore ;;
  status) show_status ;;
  *) usage >&2; fail "choose an action" ;;
esac
