#!/bin/bash
# Restores Sure on Scarif from one of its own backups.
#
#   sure-restore.sh                  TEST. Restores the newest backup into a
#                                    separate copy with no network access, checks
#                                    it, deletes it. Never touches the real Sure.
#   sure-restore.sh --list           Lists the backups.
#   sure-restore.sh --live           REAL. Puts the real Sure back to the newest
#                                    backup. Asks first. Also rebuilds Sure if its
#                                    folder is gone.
#   Add a backup's folder (from --list) to either one to use an older backup.
#   --stand-in DIR with --live practices on DIR (/mnt/SSDs/apps/...) instead.
#
# Uses the "backup" service from compose.override.yml, which already has the
# right image and folders. Sure's own restore.sh does not: it looks for the
# official image, and puts uploads in a volume this setup doesn't read.
set -uo pipefail
[ "$(id -u)" = 0 ] || exec sudo bash "$0" "$@"

LIVE=/mnt/SSDs/apps/sure
TEST=/mnt/SSDs/apps/sure-restore-test
HDD=/mnt/HDDs/ssd-backup/apps/sure      # nightly copy of LIVE, read-only
STATE=/mnt/HDDs/Applications/sure-updater
NEWEST=ghcr.io/gdonaldson1676/sure:my-build
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES

say() {  # a real restore is also logged, in case the connection drops
  echo "[sure-restore] $*"
  [ "${mode:-}" != live ] || echo "$(date '+%F %T') $*" >> "$STATE/restore.log"
}
die() {
  say "FAILED: $*" >&2
  [ -z "${stopped:-}" ] || say "Sure may be stopped or half restored. ${snap:+The state from before is in $snap. }Ask Claude for help before trying anything else." >&2
  exit 1
}
intact() { (cd "$1" 2>/dev/null && sha256sum --quiet -c SHA256SUMS >/dev/null 2>&1); }
dc() { (cd "$APP" && docker compose "$@" </dev/null); }
env_get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }
local_time() {  # 2026-12-22_020000-scheduled -> local date and time
  local s=${1%%-manual*}; s=${s%%-scheduled*}; s=${s%%-pre-upgrade*}
  date -d "${s%_*} ${s:11:2}:${s:13:2} UTC" '+%a %b %d, %Y %I:%M %p' 2>/dev/null || echo "$1"
}
bundles() {  # newest first; the same backup on both drives is listed once
  local r m d
  for r in "$LIVE" "$HDD"; do
    find "$r/backups" -mindepth 3 -maxdepth 3 -name manifest.json ! -path '*/.tmp-*' 2>/dev/null
  done | while read -r m; do d=$(dirname "$m"); printf '%s\t%s\n' "$(basename "$d")" "$d"; done \
    | sort -s -r -k1,1 | awk -F'\t' '!seen[$1]++ { print $2 }'
}

mode=test; bundle=""; APP=""
while [ $# -gt 0 ]; do
  a=$1; shift
  case "$a" in
    --stand-in) APP=${1:-}; shift
      [[ "$APP" =~ ^/mnt/SSDs/apps/[a-z0-9-]+$ ]] && [ "$APP" != "$LIVE" ] || { echo "--stand-in needs a folder like /mnt/SSDs/apps/sure-practice"; exit 1; } ;;
    --live) mode=live ;;
    --list) bundles | while read -r d; do echo "$(local_time "$(basename "$d")")   $d"; done; exit 0 ;;
    -*) sed -n '2,13p' "$0"; exit 1 ;;
    *) bundle=${a%/} ;;
  esac
done
[ -n "$bundle" ] || bundle=$(bundles | head -n 1)
[ -f "$bundle/manifest.json" ] && [ -f "$bundle/config/.env" ] && [ -f "$bundle/db.dump" ] || die "no usable backup at '${bundle}'"
name=$(basename "$bundle"); version=$(basename "$(dirname "$bundle")")
image=$(env_get "$bundle/config/.env" SURE_IMAGE)
[ -n "$image" ] || die "the backup's .env has no SURE_IMAGE"
say "Backup: $(local_time "$name"), Sure $version"
if ! intact "$bundle"; then
  twin=$HDD/backups/$version/$name
  intact "$twin" || die "the backup is damaged (checksum mismatch); try an older one from --list"
  say "The copy in $bundle is damaged; using the good one on the hard drives"
  bundle=$twin
fi

# Where to restore
[ -z "$APP" ] || [ $mode = live ] || die "--stand-in only works with --live"
isolated=yes
if [ $mode = test ]; then
  APP=$TEST
  [ ! -e "$APP" ] || die "$APP already exists, left from an earlier run. Nothing was changed."
else
  APP=${APP:-$LIVE}
  [ "$APP" = "$LIVE" ] && isolated=no
  exec 9>"$STATE/.lock"; flock -w 900 9 || die "the Sure updater is still busy; try again later"
fi
project=$(basename "$APP"); ds=${APP#/mnt/}
if [ $mode = live ] && zfs list "$ds" >/dev/null 2>&1 && ! findmnt "$APP" >/dev/null; then
  die "$ds exists but isn't mounted, so Sure's data may just be hidden. Try: sudo zfs mount $ds"
fi
in_place=no; [ -f "$APP/.env" ] && [ -f "$APP/compose.yml" ] && in_place=yes
if [ $in_place = no ]; then
  [ -z "$(ls -A "$APP" 2>/dev/null)" ] || die "$APP has files but no .env and compose.yml. Move them away first."
  [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ] || die "Docker still has containers named $project-*. Remove them first."
else
  for k in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_{PRIMARY_KEY,DETERMINISTIC_KEY,KEY_DERIVATION_SALT}; do
    [ "$(env_get "$APP/.env" $k)" = "$(env_get "$bundle/config/.env" $k)" ] \
      || die "this backup was made with a different $k than the current Sure, so its encrypted data would be unreadable"
  done
fi
docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null || die "could not download the backup's Sure version ($image)"

if [ $mode = live ]; then
  say "This puts $APP back to the backup above. Anything added to Sure after it is lost."
  read -r -p 'Type "restore" to continue: ' answer
  [ "$answer" = restore ] || die "stopped; nothing was changed"
fi
cleanup() {
  [ $? = 0 ] || { echo "--- last log lines"; dc logs --no-color --tail 15; } 2>&1
  say "Deleting the test copy..."
  dc down -v --remove-orphans >/dev/null 2>&1
  rm -rf --one-file-system "$TEST"
  [ ! -e "$TEST" ] || say "WARNING: could not delete $TEST; it holds a copy of your financial data"
}
if [ $mode = test ]; then
  trap cleanup EXIT; trap 'exit 1' INT TERM HUP
else
  trap 'die "interrupted"' INT TERM; trap '' HUP   # keep going if the connection drops
fi

# 1. The folder: keep it if it's there (after a snapshot), else rebuild it.
if [ $in_place = yes ]; then
  findmnt "$APP" >/dev/null || die "$APP is not its own dataset, so it can't be snapshotted first. Nothing was changed."
  snap="$ds@pre-restore-$(date +%Y%m%d-%H%M%S)"
  zfs snapshot "$snap" || die "the safety snapshot failed. Nothing was changed."
  say "Snapshot of the current state: $snap"
else
  [ $mode = test ] || findmnt "$APP" >/dev/null || zfs create "$ds" || die "could not create the dataset $ds"
  mkdir -p "$APP" && chmod 770 "$APP" && cp -R "$bundle/config/." "$APP/" || die "could not create $APP"
  chmod 600 "$APP/.env"
  install -d -m 770 -o 1000 -g 1000 "$APP/storage" || die "could not create the uploads folder"
  install -d -m 770 -o 999 -g 999 "$APP/postgres" "$APP/redis" || die "could not create the database folders"
fi
if [ $isolated = yes ]; then
  cat > "$APP/compose.isolated.yml" <<'EOF'
# Test copy: no published port, no network access, no background worker.
services:
  web:
    ports: !reset []
    restart: "no"
  worker:
    profiles: [never]
networks:
  sure_net:
    internal: true
EOF
  export COMPOSE_FILE=compose.yml:compose.override.yml:compose.isolated.yml
fi
export COMPOSE_PROJECT_NAME=$project
sed -i "s|^SURE_IMAGE=.*|SURE_IMAGE=$image|" "$APP/.env"
if ! intact "$APP/backups/$version/$name"; then
  rm -rf "${APP:?}/backups/$version/$name"
  mkdir -p "$APP/backups/$version" && cp -R "$bundle" "$APP/backups/$version/" || die "could not copy the backup"
fi
# A test copy must never reach the real Sure's files.
if [ "$APP" != "$LIVE" ] && dc --profile backup config | grep -E '^ +source: /' | grep -vqE "source: $APP(/|\$)"; then
  die "the test copy would use files outside $APP"
fi

# 2. The data
say "Restoring..."
if [ $isolated = no ]; then
  # Otherwise the hourly updater would offer the newest build straight back.
  docker pull -q "$NEWEST" >/dev/null 2>&1
  newest=$(docker image inspect --format '{{index .RepoDigests 0}}' "$NEWEST" 2>/dev/null)
  [ -z "$newest" ] || [ "$newest" = "$image" ] || { echo "$newest" > "$STATE/blocked" && chown truenas_admin: "$STATE/blocked" && held=yes; }
fi
[ $mode = test ] || stopped=yes
dc stop web worker backup >/dev/null 2>&1
start_db() { dc up -d --wait --wait-timeout 120 db redis >/dev/null 2>&1; }
if ! start_db; then
  [ $mode = live ] || die "the database did not start"
  broken=postgres.broken-$(date +%Y%m%d-%H%M%S)
  say "The current database does not start. Setting it aside as $APP/$broken"
  dc rm -sf db db-version-check >/dev/null 2>&1
  mv "$APP/postgres" "$APP/$broken" && install -d -m 770 -o 999 -g 999 "$APP/postgres" || die "could not set the old database aside"
  start_db || die "the database did not start. Look at: docker logs $project-db-1"
fi
out=$(dc run --rm -T backup restore "$version/$name" --yes 2>&1) || { echo "$out" | tail -n 15; die "the restore did not finish"; }

# 3. Compare the database with the backup file, before the app changes anything
db=$(dc ps -q db)
digest() { grep -avE '^(--|\\(un)?restrict|SET |SELECT pg_catalog\.set_config|$)' | LC_ALL=C sort | md5sum; }
want=$(docker exec -i "$db" pg_restore -a -f - < "$bundle/db.dump" | digest) || die "could not read the backup file"
have=$(docker exec "$db" sh -c 'pg_dump -a -U "$POSTGRES_USER" "$POSTGRES_DB" 2>/dev/null' | digest) || die "could not read the restored database"
[ "$want" = "$have" ] || die "the restored data does not match the backup file"
count() { docker exec "$db" sh -c "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -XAtc 'select count(*) from $1'"; }
say "Data matches the backup file: $(count accounts) accounts, $(count transactions) transactions"

# 4. Start Sure
if [ $isolated = yes ]; then dc up -d web >/dev/null 2>&1; else dc up -d >/dev/null 2>&1; fi || die "Sure did not start. Look at: docker logs $project-web-1"
ok=no
for _ in $(seq 60); do        # up to 10 minutes for migrations and boot
  sleep 10
  dc exec -T web ruby -rnet/http -e 'exit(%w[/up /sessions/new].all? { |p| Net::HTTP.get_response("127.0.0.1", p, 3000).code == "200" })' >/dev/null 2>&1 && { ok=yes; break; }
done
[ $ok = yes ] || die "the data is restored, but Sure does not answer. Look at: docker logs $project-web-1"
stopped=""
say "Sure starts, and its sign-in page loads"

if [ $mode = test ]; then
  say "PASSED: this backup can be restored."
else
  say "DONE: Sure is back to $(local_time "$name")."
  [ $in_place = no ] || say "If this was a mistake, the state from before is in $snap"
  [ -z "${held:-}" ] || say "This is an older version of Sure. The updater will skip the current newest build and offer you the next one."
fi
