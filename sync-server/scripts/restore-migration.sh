#!/usr/bin/env bash
set -euo pipefail

ARCHIVE=""
CHECKSUM=""
SYNC_DIR=""
WAIT_SECONDS=180
MINIMUM_SEQ=0
EXPECTED_WORKSPACE=""
BACKUP_DIR=""
RESTORE_STARTED=false
TEMP_FILES=()

usage() {
  cat <<'EOF'
Usage: sudo bash scripts/restore-migration.sh --archive PATH [options]

Restore a ShardX sync-server migration archive on the new VPS.

Required:
  --archive PATH       Migration .tar.gz archive.

Options:
  --checksum PATH      SHA-256 file (default: ARCHIVE.sha256).
  --sync-dir PATH      Target sync-server directory (default: script parent).
  --wait SECONDS       Health-check timeout (default: 180).
  --minimum-seq N      Require the restored sequence to be at least N.
  -h, --help           Show this help.
EOF
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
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

cleanup_on_error() {
  status=$?
  if [ "${#TEMP_FILES[@]}" -gt 0 ]; then
    rm -f -- "${TEMP_FILES[@]}"
  fi
  if [ "${status}" -ne 0 ] && [ "${RESTORE_STARTED}" = true ] && [ -n "${SYNC_DIR}" ]; then
    echo "Restore failed. Stopping services on the new VPS; restored files and backup are preserved." >&2
    (cd "${SYNC_DIR}" && docker compose stop) >/dev/null 2>&1 || true
    if [ -n "${BACKUP_DIR}" ]; then
      echo "Previous target data backup: ${BACKUP_DIR}" >&2
    fi
  fi
  exit "${status}"
}
trap cleanup_on_error EXIT

while [ "$#" -gt 0 ]; do
  case "$1" in
    --archive)
      [ "$#" -ge 2 ] || fail "--archive requires a path"
      ARCHIVE="$2"
      shift
      ;;
    --checksum)
      [ "$#" -ge 2 ] || fail "--checksum requires a path"
      CHECKSUM="$2"
      shift
      ;;
    --sync-dir)
      [ "$#" -ge 2 ] || fail "--sync-dir requires a path"
      SYNC_DIR="$2"
      shift
      ;;
    --wait)
      [ "$#" -ge 2 ] || fail "--wait requires seconds"
      WAIT_SECONDS="$2"
      shift
      ;;
    --minimum-seq)
      [ "$#" -ge 2 ] || fail "--minimum-seq requires a number"
      MINIMUM_SEQ="$2"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "unknown option: $1"
      ;;
  esac
  shift
done

[ -n "${ARCHIVE}" ] || { usage >&2; fail "--archive is required"; }
[[ "${WAIT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || fail "--wait must be a positive integer"
[[ "${MINIMUM_SEQ}" =~ ^[0-9]+$ ]] || fail "--minimum-seq must be a non-negative integer"
[ "${EUID:-$(id -u)}" -eq 0 ] || fail "run as root"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "${SYNC_DIR}" ] || SYNC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
[ -f "${ARCHIVE}" ] || fail "archive not found: ${ARCHIVE}"
ARCHIVE="$(realpath "${ARCHIVE}")"
[ -n "${CHECKSUM}" ] || CHECKSUM="${ARCHIVE}.sha256"
[ -f "${CHECKSUM}" ] || fail "checksum not found: ${CHECKSUM}"
CHECKSUM="$(realpath "${CHECKSUM}")"
[ -f "${SYNC_DIR}/docker-compose.yml" ] || fail "docker-compose.yml not found in ${SYNC_DIR}"
command -v docker >/dev/null || fail "docker is not installed"
command -v curl >/dev/null || fail "curl is not installed"
command -v python3 >/dev/null || fail "python3 is not installed"
docker compose version >/dev/null || fail "Docker Compose plugin is unavailable"

expected_hash="$(cut -d' ' -f1 "${CHECKSUM}" | tr 'A-F' 'a-f')"
[[ "${expected_hash}" =~ ^[0-9a-f]{64}$ ]] || fail "checksum file does not contain a valid SHA-256 hash"
actual_hash="$(sha256sum "${ARCHIVE}" | cut -d' ' -f1)"
[ "${expected_hash}" = "${actual_hash}" ] || fail "archive checksum mismatch"

has_env=false
has_database=false
has_minio=false
archive_env_name=""
archive_entries="$(mktemp)"
TEMP_FILES+=("${archive_entries}")
tar -tzf "${ARCHIVE}" > "${archive_entries}"
while IFS= read -r entry; do
  normalized="${entry#./}"
  case "${normalized}" in
    /*|*'/../'*|'../'*|*'/..') fail "unsafe archive entry: ${entry}" ;;
    *'\\'*) fail "unsafe archive entry: ${entry}" ;;
    .env)
      has_env=true
      archive_env_name="${entry}"
      ;;
    data/sync.sqlite) has_database=true ;;
    data|data/*) ;;
    minio-data) has_minio=true ;;
    minio-data/*) has_minio=true ;;
    "") ;;
    *) fail "unexpected archive entry: ${entry}" ;;
  esac
done < "${archive_entries}"

[ "${has_env}" = true ] || fail "archive does not contain .env"
[ "${has_database}" = true ] || fail "archive does not contain data/sync.sqlite"
[ "${has_minio}" = true ] || fail "archive does not contain minio-data/"

archive_env="$(mktemp)"
TEMP_FILES+=("${archive_env}")
tar -xOf "${ARCHIVE}" "${archive_env_name}" > "${archive_env}" || fail "archive .env cannot be read"
token="$(read_env_value "${archive_env}" SYNC_TOKEN)"
[ "${#token}" -ge 24 ] || fail "archive SYNC_TOKEN is invalid"
EXPECTED_WORKSPACE="$(read_env_value "${archive_env}" WORKSPACE_ID)"
EXPECTED_WORKSPACE="${EXPECTED_WORKSPACE:-default}"
rm -f "${archive_env}" "${archive_entries}"
TEMP_FILES=()

RESTORE_STARTED=true
cd "${SYNC_DIR}"
docker compose stop

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_DIR="${SYNC_DIR}/migration-target-backup-${stamp}"
mkdir -m 700 "${BACKUP_DIR}"
for item in .env data minio-data; do
  if [ -e "${item}" ]; then
    mv "${item}" "${BACKUP_DIR}/"
  fi
done

tar -xzf "${ARCHIVE}" -C "${SYNC_DIR}"
chmod 600 .env
[ -f data/sync.sqlite ] || fail "restored data/sync.sqlite is missing"

docker compose up -d --build

port="$(read_env_value .env PORT)"
port="${port:-8080}"
health_url="http://127.0.0.1:${port}/health"
deadline=$((SECONDS + WAIT_SECONDS))
health_file="$(mktemp)"
auth_file="$(mktemp)"
TEMP_FILES=("${health_file}" "${auth_file}")

while [ "${SECONDS}" -lt "${deadline}" ]; do
  if curl -fsS --max-time 5 "${health_url}" > "${health_file}" 2>/dev/null && \
     python3 - "${health_file}" "${MINIMUM_SEQ}" "${EXPECTED_WORKSPACE}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    health = json.load(handle)

valid = (
    health.get("ok") is True
    and health.get("sync_protocol") == 2
    and health.get("object_storage") is True
    and health.get("workspace_id") == sys.argv[3]
    and isinstance(health.get("seq"), int)
    and health["seq"] >= int(sys.argv[2])
)
raise SystemExit(0 if valid else 1)
PY
  then
    break
  fi
  sleep 3
done

[ -s "${health_file}" ] || fail "sync API did not become healthy within ${WAIT_SECONDS}s"
python3 - "${health_file}" "${MINIMUM_SEQ}" "${EXPECTED_WORKSPACE}" <<'PY' || \
  fail "health response failed protocol 2, object storage, workspace, or sequence validation"
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    health = json.load(handle)
valid = (
    health.get("ok") is True
    and health.get("sync_protocol") == 2
    and health.get("object_storage") is True
    and health.get("workspace_id") == sys.argv[3]
    and isinstance(health.get("seq"), int)
    and health["seq"] >= int(sys.argv[2])
)
raise SystemExit(0 if valid else 1)
PY

token="$(read_env_value .env SYNC_TOKEN)"
[ "${#token}" -ge 24 ] || fail "restored SYNC_TOKEN is invalid"
curl -fsS --max-time 10 \
  -H "Authorization: Bearer ${token}" \
  "http://127.0.0.1:${port}/sync/changes?since=seq:0" > "${auth_file}"
python3 - "${auth_file}" <<'PY' || fail "authenticated protocol check failed"
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    body = json.load(handle)
raise SystemExit(0 if body.get("protocol") == 2 and isinstance(body.get("items"), list) else 1)
PY

python3 - "${health_file}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    health = json.load(handle)
print(
    "Restore verified: "
    f"protocol={health['sync_protocol']} "
    f"workspace={health['workspace_id']} "
    f"seq={health['seq']} "
    f"object_storage={str(health['object_storage']).lower()}"
)
PY

echo "Previous target data backup: ${BACKUP_DIR}"
echo "The old VPS must remain stopped while this server is active."
RESTORE_STARTED=false
