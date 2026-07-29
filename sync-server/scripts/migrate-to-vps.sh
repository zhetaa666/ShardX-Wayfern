#!/usr/bin/env bash
set -euo pipefail

TARGET=""
SSH_PORT=22
REMOTE_REPO_DIR="/opt/ShardX-Wayfern"
REPO_URL="https://github.com/zhetaa666/ShardX-Wayfern.git"
REPO_REF="main"
OUTPUT_DIR="/root"
REMOTE_UPLOAD_DIR="/root"
OLD_STOPPED=false
ARCHIVE=""
CHECKSUM=""
OLD_SEQ="unknown"

usage() {
  cat <<'EOF'
Usage: sudo bash scripts/migrate-to-vps.sh --target root@NEW_VPS [options]

Run this command from the old VPS checkout. It stops the old sync server,
creates and transfers a consistent backup, prepares the new VPS, restores the
backup, and verifies sync protocol 2. The old VPS remains stopped on success.

Required:
  --target USER@HOST       SSH target for the new VPS (root is required).

Options:
  --ssh-port PORT          SSH port (default: 22).
  --remote-repo-dir PATH   Repository path on new VPS
                           (default: /opt/ShardX-Wayfern).
  --repo-url URL           Git repository URL.
  --repo-ref REF           Branch/tag to deploy (default: main).
  --output-dir PATH        Local backup directory (default: /root).
  --remote-upload-dir PATH Remote temporary backup directory (default: /root).
  -h, --help               Show this help.

Prerequisites:
  - Stop every ShardX browser profile and sync operation first.
  - Configure SSH key/agent access to the new VPS.
  - Keep the old VPS stopped after migration to avoid split-brain revisions.
EOF
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

on_exit() {
  status=$?
  if [ "${status}" -ne 0 ] && [ "${OLD_STOPPED}" = true ]; then
    cat >&2 <<EOF

Migration failed after the old server was stopped.
The old data and migration archive were preserved.
Review the error before choosing one of these mutually exclusive actions:

Rollback old VPS:
  cd '${SYNC_DIR}' && docker compose up -d

Or continue repairing the new VPS while leaving the old VPS stopped.
Never run both servers with the same dataset at the same time.
EOF
    [ -n "${ARCHIVE}" ] && echo "Local archive: ${ARCHIVE}" >&2
  fi
  exit "${status}"
}
trap on_exit EXIT

while [ "$#" -gt 0 ]; do
  case "$1" in
    --target)
      [ "$#" -ge 2 ] || fail "--target requires USER@HOST"
      TARGET="$2"
      shift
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

[ -n "${TARGET}" ] || { usage >&2; fail "--target is required"; }
[[ "${SSH_PORT}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "${SSH_PORT}" -le 65535 ] || fail "invalid SSH port"
[ "${EUID:-$(id -u)}" -eq 0 ] || fail "run as root"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
for command in curl docker scp ssh sha256sum tar du df python3; do
  command -v "${command}" >/dev/null || fail "required command not found: ${command}"
done
docker compose version >/dev/null || fail "Docker Compose plugin is unavailable"
[ -f "${SYNC_DIR}/.env" ] || fail "${SYNC_DIR}/.env is missing"
[ -f "${SYNC_DIR}/data/sync.sqlite" ] || fail "${SYNC_DIR}/data/sync.sqlite is missing"
[ -d "${SYNC_DIR}/minio-data" ] || fail "${SYNC_DIR}/minio-data is missing"

mkdir -p "${OUTPUT_DIR}"
[ -d "${OUTPUT_DIR}" ] || fail "cannot create output directory: ${OUTPUT_DIR}"

health_file="$(mktemp)"
trap 'rm -f "${health_file:-}"; on_exit' EXIT
port="$(grep '^PORT=' "${SYNC_DIR}/.env" | cut -d= -f2-)"
port="${port:-8080}"
curl -fsS --max-time 10 "http://127.0.0.1:${port}/health" > "${health_file}" || fail "old sync server health check failed"
OLD_SEQ="$(python3 - "${health_file}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    health = json.load(handle)
if health.get("ok") is not True or health.get("sync_protocol") != 2 or health.get("object_storage") is not True:
    raise SystemExit("old server must be healthy with sync protocol 2 and object storage")
print(health.get("seq", 0))
PY
)"

ssh -p "${SSH_PORT}" -o BatchMode=yes "${TARGET}" \
  'test "$(id -u)" -eq 0' || fail "SSH target must be reachable as root using key/agent authentication"

source_bytes="$(du -sb "${SYNC_DIR}/.env" "${SYNC_DIR}/data" "${SYNC_DIR}/minio-data" | python3 -c 'import sys; print(sum(int(line.split()[0]) for line in sys.stdin))')"
local_free="$(df -PB1 "${OUTPUT_DIR}" | python3 -c 'import sys; lines=sys.stdin.read().splitlines(); print(lines[-1].split()[3])')"
required_local=$((source_bytes + source_bytes / 5 + 104857600))
[ "${local_free}" -ge "${required_local}" ] || fail "not enough local disk space for migration archive"

printf -v remote_preflight 'mkdir -p %q && df -PB1 %q | tail -n 1 | tr -s " " | cut -d" " -f4' "${REMOTE_UPLOAD_DIR}" "${REMOTE_UPLOAD_DIR}"
remote_free="$(ssh -p "${SSH_PORT}" -o BatchMode=yes "${TARGET}" "${remote_preflight}")"
[[ "${remote_free}" =~ ^[0-9]+$ ]] || fail "could not determine free disk space on new VPS"
required_remote=$((source_bytes * 2 + source_bytes / 2 + 524288000))
[ "${remote_free}" -ge "${required_remote}" ] || fail "not enough remote disk space for archive, extracted data, and rollback backup"

echo "Old server verified: protocol=2 seq=${OLD_SEQ}"
echo "Stopping old sync server for a consistent backup..."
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

echo "Transferring encrypted credentials and sync data over SSH..."
scp -P "${SSH_PORT}" -p "${ARCHIVE}" "${CHECKSUM}" "${TARGET}:${REMOTE_UPLOAD_DIR%/}/"

remote_archive="${REMOTE_UPLOAD_DIR%/}/${archive_name}"
remote_checksum="${REMOTE_UPLOAD_DIR%/}/${checksum_name}"
printf -v remote_command 'bash -s -- %q %q %q %q %q %q' \
  "${REMOTE_REPO_DIR}" "${REPO_URL}" "${REPO_REF}" \
  "${remote_archive}" "${remote_checksum}" "${OLD_SEQ}"

ssh -p "${SSH_PORT}" -o BatchMode=yes "${TARGET}" "${remote_command}" <<'REMOTE_SCRIPT'
set -euo pipefail

repo_dir="$1"
repo_url="$2"
repo_ref="$3"
archive="$4"
checksum="$5"
old_seq="$6"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl git python3

if [ -d "${repo_dir}/.git" ]; then
  git -C "${repo_dir}" diff --quiet || { echo "Remote repository has unstaged changes: ${repo_dir}" >&2; exit 1; }
  git -C "${repo_dir}" diff --cached --quiet || { echo "Remote repository has staged changes: ${repo_dir}" >&2; exit 1; }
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
  --sync-dir "${sync_dir}"

port="$(grep '^PORT=' "${sync_dir}/.env" | cut -d= -f2-)"
port="${port:-8080}"
health="$(curl -fsS --max-time 10 "http://127.0.0.1:${port}/health")"
new_seq="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["seq"])' <<<"${health}")"
if [ "${new_seq}" -lt "${old_seq}" ]; then
  echo "New server sequence regressed: old=${old_seq}, new=${new_seq}" >&2
  (cd "${sync_dir}" && docker compose stop)
  exit 1
fi
printf 'New server verified: protocol=2 seq=%s\n' "${new_seq}"
REMOTE_SCRIPT

cat <<EOF

Migration completed successfully.
Old VPS: stopped (leave it stopped).
New VPS: restored and verified.
Old sequence: ${OLD_SEQ}
Local backup: ${ARCHIVE}
Local checksum: ${CHECKSUM}

Next steps:
1. Point the sync domain/DNS to the new VPS, or update Server URL in ShardX.
2. Close all profiles, then use Test connection and Sync now from one device.
3. Keep the old VPS and this backup for several days.

Rollback (only after stopping the new VPS):
  New VPS: cd '${REMOTE_REPO_DIR}/sync-server' && docker compose stop
  Old VPS: cd '${SYNC_DIR}' && docker compose up -d
EOF

OLD_STOPPED=false
