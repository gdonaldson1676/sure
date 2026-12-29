#!/bin/bash
# Updates Sure on Scarif to a new "my-build" image, safely, once Graham says yes.
# Runs hourly from a TrueNAS cron job as truenas_admin (passwordless sudo). The
# hourly run does steps 1 and 2, records the image in $STATE/pending, alerts once,
# and installs nothing. `sure-update.sh --approve` installs exactly that image.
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

APP=/mnt/SSDs/apps/sure
DS=SSDs/apps/sure
STATE=/mnt/HDDs/Applications/sure-updater
IMAGE=ghcr.io/gdonaldson1676/sure:my-build
HEALTH=http://127.0.0.1:8095/up
LOG=$STATE/update.log
# Home Assistant webhook URL, kept only on Scarif (mode 600), never in git.
HA_WEBHOOK=$(cat "$STATE/ha-webhook" 2>/dev/null)
APPLIED=$STATE/applied-migrations.sha256

PENDING=$STATE/pending
UNSENT=$STATE/unsent-alert
APPROVE=; [ "${1:-}" = "--approve" ] && APPROVE=1

log() {
  echo "$(date '+%F %T') $*" >> "$LOG"
  [ -z "$APPROVE" ] || echo "$*"
}
stop() {  # nothing to do: quiet in the hourly run, but an approval says why
  [ -n "$APPROVE" ] || exit 0
  echo "Nothing was installed: $1"; exit 1
}
send() { curl -fsS -m 10 -X POST -H 'Content-Type: application/json' -d "$1" "$HA_WEBHOOK" >/dev/null 2>>"$LOG"; }
notify() {  # $1=title $2=message; the next run resends it if it fails
  local payload
  [ -n "$HA_WEBHOOK" ] || { log "no HA webhook set: $1"; return 0; }
  payload=$(jq -n --arg t "$1" --arg m "$2" '{title:$t, message:$m}') || return 0
  send "$payload" || { echo "$payload" > "$UNSENT"; log "WARN: HA notify failed"; }
}
dc() { sudo docker compose "$@"; }   # run from $APP: picks up compose.yml + compose.override.yml
running_image() { sudo grep -m1 '^SURE_IMAGE=' "$APP/.env" | cut -d= -f2-; }
migrations_of() {  # $1=image -> "file sha256" lines, sorted by file name
  sudo docker run --rm --entrypoint sh "$1" -c 'cd db/migrate && sha256sum *.rb' \
    | awk '{print $2, $1}' | LC_ALL=C sort
}

cd "$APP" || exit 1
exec 9>"$STATE/.lock"; flock -n 9 || stop "another run is in progress. Try again in a minute."
# Keep the log short.
[ -f "$LOG" ] && tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

if [ "${1:-}" = "--accept" ]; then
  migrations_of "$(running_image)" > "$APPLIED" && rm -f "$STATE/blocked"
  log "accepted migrations of $(running_image)"; echo "Recorded. The next run will try again."
  exit 0
fi

if [ -n "$APPROVE" ]; then
  trap '' HUP PIPE                   # a dropped connection must not stop an install halfway
  new=$(cat "$PENDING" 2>/dev/null)
  [ -n "$new" ] || stop "no build is waiting."
  sudo docker pull -q "$new" >/dev/null 2>>"$LOG" || stop "it could not be downloaded. It is still waiting."
else
  if [ -s "$UNSENT" ] && send "$(cat "$UNSENT")"; then rm -f "$UNSENT"; fi
  if ! sudo docker pull -q "$IMAGE" >/dev/null 2>>"$LOG"; then
    log "pull failed"; exit 0        # network blip: try again next hour
  fi
  new=$(sudo docker image inspect --format '{{index .RepoDigests 0}}' "$IMAGE")
fi
cur=$(running_image)
[ "$new" = "$cur" ] && { rm -f "$PENDING"; stop "that build is already running."; }
if [ "$(cat "$STATE/blocked" 2>/dev/null)" = "$new" ]; then
  [ -z "$APPROVE" ] || rm -f "$PENDING"   # hourly, an older good build may be waiting
  stop "that build is blocked. It failed before, or a restore set it aside."
fi
[ -z "$APPROVE" ] && [ "$(cat "$PENDING" 2>/dev/null)" = "$new" ] && exit 0   # already waiting
log "new image $new (running $cur)"

# 2. Migration check
migrations_of "$new" > "$STATE/new-migrations.sha256" || { log "could not read migrations"; stop "its migrations could not be read. It is still waiting."; }
changed=$(LC_ALL=C comm -23 "$APPLIED" "$STATE/new-migrations.sha256" | awk '{print $1}' | xargs)
if [ -n "$changed" ]; then
  echo "$new" > "$STATE/blocked"
  [ -z "$APPROVE" ] || rm -f "$PENDING"
  log "BLOCKED: applied migrations edited or removed: $changed"
  notify "Sure update blocked" "A migration your database already ran was changed or removed: $changed. Nothing was updated. Ask Claude to write a fix."
  stop "it is blocked by the migration check."
fi

# Hourly run: hold it here until Graham approves.
if [ -z "$APPROVE" ]; then
  echo "$new" > "$PENDING"
  version=$(sudo docker run --rm --network none --entrypoint cat "$new" .sure-version 2>/dev/null)
  log "waiting for approval: ${version:-unknown version} $new"
  notify "Sure update ready" "Version ${version:-unknown} passed its first check and is waiting for your OK. Nothing has changed. Tell Claude \"install the new Sure build\" when you want it."
  exit 0
fi

# 3. Backup, then snapshot
rm -f "$UNSENT"                       # an old alert would only confuse now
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
  cp "$STATE/new-migrations.sha256" "$APPLIED"; rm -f "$PENDING"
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
echo "$new" > "$STATE/blocked"; rm -f "$PENDING"
if sudo zfs rollback "$snap" >> "$LOG" 2>&1; then
  dc up -d >> "$LOG" 2>&1
  notify "Sure update failed, rolled back" "The new version didn't start. Database and files are back to $snap, running the old version. Log: $LOG"
else
  notify "Sure update failed, ROLLBACK NEEDS YOU" "The new version didn't start and the automatic rollback failed. Sure is stopped. Log: $LOG"
fi
exit 1
