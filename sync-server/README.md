# ShardX Sync Server

Self-hosted sync backend for ShardX Launcher.

## What it syncs

The launcher client can push/pull:

- profiles
- proxies
- fingerprint library entries
- cookies when enabled in Settings

This server also includes MinIO object-storage endpoints for the next phase: LocalStorage, IndexedDB, Session Storage, and extension storage bundles.

## VPS install: Ubuntu/Debian

```bash
git clone https://github.com/zhetaa666/ShardX-Wayfern.git
cd ShardX-Wayfern/sync-server
sudo bash scripts/install-ubuntu.sh
```

The script installs Docker + Compose, creates `.env`, generates a token, builds the server, and starts:

- API: `http://YOUR_VPS_IP:8080`
- MinIO S3: `http://YOUR_VPS_IP:9000`
- MinIO console: `http://YOUR_VPS_IP:9001`

The API image build uses the host network. This keeps Debian and npm package downloads working on VPS providers whose Docker bridge rejects outbound repository traffic; runtime containers remain on the Compose network.

## Move an existing server to a new VPS

The migration script runs from the **old VPS**. It stops the old Compose stack,
archives `.env`, `data/`, and `minio-data/`, transfers them over SSH, prepares
the new Ubuntu/Debian VPS, restores the data, upgrades an older sync database to
protocol 2 through the current server code, and verifies the cutover.

Before starting:

- Stop every ShardX browser profile and wait for any sync to finish.
- Make sure the new VPS allows root SSH login. SSH key, agent, and password
  authentication are supported; the script does not store the password.
- Ensure the old checkout is current enough to contain the migration scripts.
- Keep using the existing `.env`; changing `SYNC_TOKEN`, `WORKSPACE_ID`, or
  MinIO credentials would disconnect clients or make stored objects unreadable.

If the repository is normally cloned under `/root`, run the interactive menu on
the old VPS:

```bash
cd /root/ShardX-Wayfern/sync-server
sudo bash scripts/migrate-to-vps.sh
```

Menu:

```text
1. Migrate this old VPS to a new VPS
2. Create a consistent backup only
3. Restore a migration archive on this VPS
4. Show sync server status
5. Exit
```

For option 1, enter the new VPS IP or hostname. The remaining defaults are
usually sufficient: SSH user `root`, port `22`, repository directory
`/root/ShardX-Wayfern`, branch `main`, and archive directory `/root`. The script
shows the complete target and asks for confirmation before stopping the old
server.

The same migration can run noninteractively:

```bash
sudo bash scripts/migrate-to-vps.sh --target root@NEW_VPS_IP
```

Common options:

```text
--ssh-port PORT
--remote-repo-dir /root/ShardX-Wayfern
--repo-url https://github.com/zhetaa666/ShardX-Wayfern.git
--repo-ref main
--output-dir /root
--remote-upload-dir /root
```

Use `bash scripts/migrate-to-vps.sh --help` for every action and option. The
script verifies source health and disk capacity before stopping the old stack,
uses SSH host-key verification, and keeps one SSH connection alive so a
password normally needs to be entered only once. It never prints credentials,
deletes source data, or uses `docker compose down -v`.

A backup-only run briefly stops the server to make SQLite and MinIO consistent,
then restarts and health-checks it:

```bash
sudo bash scripts/migrate-to-vps.sh --backup-only
```

On a successful migration, the old server remains stopped. Point the existing
sync domain to the new VPS, or change **Settings → Self-hosted sync → Server
URL**, then click **Test connection** and **Sync now** from one device while all
profiles are closed. Verification requires protocol 2, the same workspace,
object storage enabled, an authenticated sync request, and a sequence number
that is not lower than the old server.

Do not run the old and new servers at the same time. Their SQLite revision and
lease state would diverge. Keep the old VPS and the generated archive for
several days before deleting either one. MinIO ports 9000 and 9001 do not need
to be public when only the API/reverse proxy uses them.

If cutover must be rolled back, stop the new server first, point DNS or Server
URL back, and only then start the old server:

```bash
# New VPS
cd /root/ShardX-Wayfern/sync-server
docker compose stop

# Old VPS
cd /root/ShardX-Wayfern/sync-server
docker compose up -d
```

The restore helper can also be used separately when an archive has already been
transferred to the new VPS. Existing target `.env`, `data`, and `minio-data`
are moved to a timestamped backup before extraction:

```bash
cd /root/ShardX-Wayfern/sync-server
sudo bash scripts/install-ubuntu.sh --prepare-only
sudo bash scripts/restore-migration.sh \
  --archive /root/shardx-sync-migration-YYYYMMDDTHHMMSSZ.tar.gz
```

The same operation is available from menu option 3 or with
`migrate-to-vps.sh --restore ARCHIVE`. Always keep the old server stopped while
the restored server is active.

## Manual run

```bash
cp .env.example .env
# edit SYNC_TOKEN and MINIO_SECRET_KEY
openssl rand -hex 32
docker compose up -d --build
```

## Configure ShardX Launcher

Open Settings → Self-hosted sync:

- Enable sync client
- Server URL: `http://YOUR_VPS_IP:8080` or your HTTPS domain
- Bearer token: value from `.env` `SYNC_TOKEN`
- Enable cookies/session login state if you want same logged-in accounts on another device
- Save settings
- Click Test connection
- Click Sync now

## HTTPS recommendation

For production, put Caddy/Nginx in front and use HTTPS. Bearer token protects access, but without client-side encryption the VPS can read synced cookies.

## API

All sync endpoints require:

```http
Authorization: Bearer <SYNC_TOKEN>
```

Endpoints:

- `GET /health`
- `POST /sync/push`
- `GET /sync/changes?since=seq:<n>`
- `GET /sync/item/:kind/:id`
- `POST /storage/:profileId/:revision`
- `GET /storage/:profileId/latest`

Protocol 2 uses server-owned revisions and compare-and-swap writes. Clients send their last accepted server revision as `revision`; new items use `0`. The server returns accepted item envelopes with the new revision and returns stale or lease-locked writes in `conflicts` without overwriting current data.

Item envelope:

```json
{
  "kind": "profile|proxy|fingerprint|cookies|storage_bundle",
  "id": "string",
  "updated_at": "@server_unix_seconds",
  "deleted_at": null,
  "device_id": "uuid",
  "revision": 12,
  "checksum": "sha256",
  "payload": {}
}
```

## Important workflow

The launcher acquires a per-profile lease before reconciling and launching. On browser close it waits for Chromium storage to flush, uploads changed state while the lease remains held, and releases the lease afterward. Installer and portable packages use the same dynamic lease behavior.

Profile must be stopped before cookie/storage import/export. Running Chromium may not flush SQLite/LevelDB yet.

## Data files

- SQLite DB: `sync-server/data/sync.sqlite`
- MinIO data: `sync-server/minio-data/`

Back up both folders.
