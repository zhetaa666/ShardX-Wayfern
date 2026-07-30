#!/usr/bin/env bash
set -euo pipefail

PREPARE_ONLY=false

usage() {
  cat <<'EOF'
Usage: sudo bash scripts/install-ubuntu.sh [--prepare-only]

Options:
  --prepare-only  Install and start Docker only. Do not create .env or start
                  the ShardX sync services. Used by VPS migration.
  -h, --help      Show this help.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --prepare-only)
      PREPARE_ONLY=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "Run as root: sudo bash scripts/install-ubuntu.sh" >&2
  exit 1
fi

if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  systemctl enable --now docker
else
  apt-get update
  apt-get install -y ca-certificates curl gnupg openssl
  install -m 0755 -d /etc/apt/keyrings
  if [ ! -f /etc/apt/keyrings/docker.gpg ]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg || \
    curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
  fi

  . /etc/os-release
  case "${ID}" in
    ubuntu|debian) DOCKER_ID="${ID}" ;;
    *) echo "Unsupported distro: ${ID}. Use Ubuntu/Debian." >&2; exit 1 ;;
  esac

  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${DOCKER_ID} ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
fi

if ! command -v openssl >/dev/null; then
  apt-get update
  apt-get install -y openssl
fi

if [ "${PREPARE_ONLY}" = true ]; then
  echo "Docker and Docker Compose are ready. Sync services were not started."
  exit 0
fi

cd "$(dirname "$0")/.."
if [ ! -f .env ]; then
  cp .env.example .env
  TOKEN="$(openssl rand -hex 32)"
  MINIO_PASS="$(openssl rand -hex 32)"
  sed -i "s/^SYNC_TOKEN=.*/SYNC_TOKEN=${TOKEN}/" .env
  sed -i "s/^MINIO_SECRET_KEY=.*/MINIO_SECRET_KEY=${MINIO_PASS}/" .env
  chmod 600 .env
  echo "Created .env with generated credentials. Read SYNC_TOKEN from .env."
fi

docker compose up -d --build

PORT="$(grep '^PORT=' .env | cut -d= -f2-)"
MINIO_CONSOLE_PORT="$(grep '^MINIO_CONSOLE_PORT=' .env | cut -d= -f2-)"
echo "ShardX sync server running."
echo "API: http://<your-vps-ip>:${PORT:-8080}"
echo "MinIO console: http://<your-vps-ip>:${MINIO_CONSOLE_PORT:-9001}"
