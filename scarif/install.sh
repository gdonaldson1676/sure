#!/bin/bash
# One-time setup of Sure on Scarif. Run as truenas_admin from the folder holding
# compose.yml, compose.override.yml, sure-update.sh, and sure-restore.sh. Secrets
# are generated here and written only to .env (mode 600); they are never printed.
set -euo pipefail

APP=/mnt/SSDs/apps/sure
STATE=/mnt/HDDs/Applications/sure-updater
IMAGE=ghcr.io/gdonaldson1676/sure:my-build
SRC=$(cd "$(dirname "$0")" && pwd)

[ -f "$APP/.env" ] && { echo "$APP/.env already exists; not touching it."; exit 1; }

# data/ and postgres_data/ are old, unused child datasets from an Aug 1 attempt; left alone.
sudo mkdir -p "$APP"/{storage,postgres,redis,backups} "$STATE"
sudo chown 1000:1000 "$APP/storage"           # the Sure image runs as 1000:1000
sudo chown 999:999 "$APP/postgres"            # Postgres runs as 999 (see compose.override.yml)
sudo chown truenas_admin:root "$STATE"
sudo install -m 644 "$SRC/compose.yml" "$SRC/compose.override.yml" "$APP/"
sudo install -m 750 -o truenas_admin -g root "$SRC/sure-update.sh" "$SRC/sure-restore.sh" "$STATE/"
# Reuse the app watchdog's Home Assistant webhook for alerts; copied on the box, never printed.
if [ ! -f "$STATE/ha-webhook" ]; then
  (umask 077; sudo sed -n 's/^HA_WEBHOOK="\(.*\)"$/\1/p' /mnt/HDDs/Applications/app-watchdog/app-watchdog.sh > "$STATE/ha-webhook")
  chmod 600 "$STATE/ha-webhook"
fi

sudo docker pull -q "$IMAGE" >/dev/null
digest=$(sudo docker image inspect --format '{{index .RepoDigests 0}}' "$IMAGE")
rnd() { openssl rand -hex "$1"; }
umask 077
{
  echo "SURE_IMAGE=$digest"
  echo "PORT=8095"
  echo "POSTGRES_PASSWORD=$(rnd 24)"
  echo "SECRET_KEY_BASE=$(rnd 64)"
  echo "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=$(rnd 16)"
  echo "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=$(rnd 16)"
  echo "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=$(rnd 16)"
  echo "COMPOSE_PROFILES=backup"
  echo "BACKUP_KEEP_DAYS=30"
  echo "INSTANCE_ID=scarif"
} | sudo tee "$APP/.env" >/dev/null
sudo chmod 600 "$APP/.env"

cd "$APP"
sudo docker compose config -q
sudo docker compose up -d
for _ in $(seq 60); do sleep 10; curl -fsS -m 5 http://127.0.0.1:8095/up >/dev/null 2>&1 && break; done
curl -fsS -m 5 http://127.0.0.1:8095/up >/dev/null && echo "Sure is up on :8095"
sudo docker run --rm --entrypoint sh "$digest" -c 'cd db/migrate && sha256sum *.rb' | awk '{print $2, $1}' | LC_ALL=C sort > "$STATE/applied-migrations.sha256"
echo "Recorded $(wc -l < "$STATE/applied-migrations.sha256") applied migrations."
