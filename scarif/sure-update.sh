#!/bin/bash
# Auto-updates Sure on Scarif to the newest "my-build" image, safely.
# Runs hourly from a TrueNAS cron job as truenas_admin (passwordless sudo).
#   1. Pull ghcr.io/gdonaldson1676/sure:my-build. Same image as running: stop.
#   2. Migration check: every migration the database already ran must still be
#      in the new image, unchanged. If one was edited or removed (a PR changed
#      before merging), block this image and alert. Fix by hand, then run
#      `sure-update.sh --accept` to record the new migrations as applied.
#   3. Sure backup, then a ZFS snapshot of the whole app dataset.
#   4. Switch .env to the new image, start, wait for /up.
#   5. Healthy: record its migrations, alert. Not healthy: stop, roll the dataset
#      back to the snapshot (database, uploads, .env), start the old image, alert.
# State and log live OUTSIDE the dataset so a rollback doesn't erase them.
set -uo pipefail

APP=/mnt/HDDs/Applications/sure
DS=HDDs/Applications/sure
STATE=/mnt/HDDs/Applications/sure-updater
IMAGE=ghcr.io/gdonaldson1676/sure:my-build
HEALTH=http://127.0.0.1:8095/up
LOG=$STATE/update.log
# Home Assistant webhook URL, kept only on Scarif (mode 600), never in git.
HA_WEBHOOK=$(cat "$STATE/ha-webhook" 2>/dev/null)
APPLIED=$STATE/applied-migrations.sha256

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
notify() {  # $1=title $2=message
  local payload
  [ -n "$HA_WEBHOOK" ] || { log "no HA webhook set: $1"; return 0; }
  payload=$(jq -n --arg t "$1" --arg m "$2" '{title:$t, message:$m}') || return 0
  curl -sS -m 10 -X POST -H 'Content-Type: application/json' -d "$payload" "$HA_WEBHOOK" \
    >/dev/null 2>>"$LOG" || log "WARN: HA notify failed"
}
dc() { sudo docker compose "$@"; }   # run from $APP: picks up compose.yml + compose.override.yml
running_image() { sudo grep -m1 '^SURE_IMAGE=' "$APP/.env" | cut -d= -f2-; }
migrations_of() {  # $1=image -> "file sha256" lines, sorted by file name
  sudo docker run --rm --entrypoint sh "$1" -c 'cd db/migrate && sha256sum *.rb' \
    | awk '{print $2, $1}' | LC_ALL=C sort
}

cd "$APP" || exit 1
exec 9>"$STATE/.lock"; flock -n 9 || exit 0
# Keep the log short.
[ -f "$LOG" ] && tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

if [ "${1:-}" = "--accept" ]; then
  migrations_of "$(running_image)" > "$APPLIED" && rm -f "$STATE/blocked"
  log "accepted migrations of $(running_image)"; echo "Recorded. The next run will try again."
  exit 0
fi

if ! sudo docker pull -q "$IMAGE" >/dev/null 2>>"$LOG"; then
  log "pull failed"; exit 0          # network blip: try again next hour
fi
new=$(sudo docker image inspect --format '{{index .RepoDigests 0}}' "$IMAGE")
cur=$(running_image)
[ "$new" = "$cur" ] && exit 0
[ "$(cat "$STATE/blocked" 2>/dev/null)" = "$new" ] && exit 0
log "new image $new (running $cur)"

# 2. Migration check
migrations_of "$new" > "$STATE/new-migrations.sha256" || { log "could not read migrations"; exit 0; }
changed=$(LC_ALL=C comm -23 "$APPLIED" "$STATE/new-migrations.sha256" | awk '{print $1}' | xargs)
if [ -n "$changed" ]; then
  echo "$new" > "$STATE/blocked"
  log "BLOCKED: applied migrations edited or removed: $changed"
  notify "Sure update blocked" "A migration your database already ran was changed or removed: $changed. Nothing was updated. Ask Claude to write a fix."
  exit 0
fi

# 3. Backup, then snapshot
stamp=$(date +%Y%m%d-%H%M%S)
if ! dc run --rm backup create >> "$LOG" 2>&1; then
  log "backup failed; not updating"; notify "Sure update stopped" "The backup before the update failed. Still on the old version."
  exit 1
fi
snap="$DS@pre-update-$stamp"
if ! sudo zfs snapshot "$snap"; then
  log "snapshot failed; not updating"; notify "Sure update stopped" "The ZFS snapshot failed. Still on the old version."
  exit 1
fi

# 4. Switch and start
sudo sed -i "s|^SURE_IMAGE=.*|SURE_IMAGE=$new|" "$APP/.env"
dc up -d >> "$LOG" 2>&1
ok=0
for _ in $(seq 60); do        # up to 10 minutes for migrations and boot
  sleep 10
  if curl -fsS -m 5 "$HEALTH" >/dev/null 2>&1; then ok=1; break; fi
done

# 5. Keep or roll back
if [ $ok = 1 ]; then
  cp "$STATE/new-migrations.sha256" "$APPLIED"
  log "updated to $new"
  notify "Sure updated" "Now running $(sudo docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$new" | cut -c1-8). Snapshot $snap."
  # Old snapshots and images: keep 14 days.
  cutoff=$(date -d '14 days ago' +%Y%m%d)
  sudo zfs list -H -t snapshot -o name "$DS" | grep '@pre-update-' | while read -r s; do
    d=${s##*@pre-update-}; [ "${d%%-*}" -lt "$cutoff" ] && sudo zfs destroy "$s"
  done
  sudo docker image prune -af --filter "until=336h" \
    --filter "label=org.opencontainers.image.source=https://github.com/gdonaldson1676/sure" >/dev/null 2>&1
  exit 0
fi

log "health check failed; rolling back to $snap"
dc logs --tail 200 web >> "$LOG" 2>&1
dc down >> "$LOG" 2>&1
echo "$new" > "$STATE/blocked"
if sudo zfs rollback "$snap" >> "$LOG" 2>&1; then
  dc up -d >> "$LOG" 2>&1
  notify "Sure update failed, rolled back" "The new version didn't start. Database and files are back to $snap, running the old version. Log: $LOG"
else
  notify "Sure update failed, ROLLBACK NEEDS YOU" "The new version didn't start and the automatic rollback failed. Sure is stopped. Log: $LOG"
fi
exit 1
