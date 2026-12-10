#!/usr/bin/env bash
# Runs ON an on-prem customer box. The Jenkins foundry-custom-deploy job copies it there
# for customers with mode 'compose' (see Jenkinsfile) and runs it over SSH.
#
# A pull + `compose up -d` of the given image tags that differs from `manufapp.sh start` in
# three ways:
#   - It needs no AWS credentials on the box. Jenkins has already run `docker login`
#     against ECR with its own role and passed only the short-lived token.
#   - It never touches Postgres config. manufapp.sh's ensure_local_postgres rewrites
#     listen_addresses to 'localhost,<docker0 ip>', and Postgres then fails to bind at
#     boot before docker0 is up (Ravin outage, 2026-12-03).
#   - It never runs `down`. Only containers whose image changed are recreated.
#
# Usage: deploy_compose.sh <app dir> <fe tag> <be tag>
set -euo pipefail

if [ $# -ne 3 ]; then
  echo "Usage: $0 <app dir> <fe tag> <be tag>" >&2
  exit 1
fi
APP_DIR=$1
export IMAGE_TAG_FE=$2
export IMAGE_TAG_BE=$3

cd "$APP_DIR"
ENV_FILE=.env.server
# Image tags running now, for the automatic rollback below.
PREV_BE=$(docker inspect -f '{{.Config.Image}}' manufapp-django 2>/dev/null | sed 's/.*://' || true)
PREV_FE=$(docker inspect -f '{{.Config.Image}}' manufapp-react 2>/dev/null | sed 's/.*://' || true)
echo "==> Currently running BE=${PREV_BE:-none} FE=${PREV_FE:-none}"
COMPOSE=(docker compose --env-file "$ENV_FILE" -f docker-compose.server.yml)
[ -f "$ENV_FILE" ] || { echo "Missing $APP_DIR/$ENV_FILE" >&2; exit 1; }

get_env() {
  local val
  val=$(grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- || true)
  val=${val%\"}; val=${val#\"}; val=${val%\'}; val=${val#\'}
  echo "${val:-$2}"
}

# 1. DB backup. Migrations run when django starts, so take the dump before anything changes.
DB_HOST=$(get_env DB_HOST host.docker.internal)
case "$DB_HOST" in
  host.docker.internal|localhost|127.0.0.1)
    BACKUP_DIR="$HOME/backups"
    mkdir -p "$BACKUP_DIR"
    dump="$BACKUP_DIR/pre_deploy_${IMAGE_TAG_BE}_$(date +%Y%m%d_%H%M%S).dump"
    echo "==> Backing up DB to $dump"
    PGPASSWORD=$(get_env DB_PASSWORD "") pg_dump -h 127.0.0.1 -p "$(get_env DB_PORT 5432)" \
      -U "$(get_env DB_USER caretaker)" -Fc -f "$dump" "$(get_env DB_NAME manufapp)"
    chmod 600 "$dump"
    ls -lh "$dump"
    # Keep the 10 newest pre-deploy dumps.
    ls -1t "$BACKUP_DIR"/pre_deploy_*.dump 2>/dev/null | tail -n +11 | xargs -r rm -f
    ;;
  *)
    echo "==> DB_HOST=$DB_HOST is not local - skipping the pre-deploy dump"
    ;;
esac

# 2. Pull only our images. nginx:alpine / redis:7-alpine stay at whatever the box already
#    runs, so a deploy never silently upgrades them.
echo "==> Pulling FE=$IMAGE_TAG_FE BE=$IMAGE_TAG_BE"
"${COMPOSE[@]}" pull django celery celery-beat react </dev/null

# Pre-flight in a throwaway container: settings import, DB connection, pending migrations.
# Catches a missing env var or a broken image before the live django is touched.
echo "==> Pre-flight: new BE image against this box's env and DB"
if ! "${COMPOSE[@]}" run --rm --no-deps -T django python manage.py showmigrations core </dev/null >/tmp/manufapp_preflight.log 2>&1; then
  tail -40 /tmp/manufapp_preflight.log >&2
  echo "Pre-flight failed - nothing was changed on the live stack." >&2
  exit 1
fi
echo "   pending core migrations: $(grep -c '\[ \]' /tmp/manufapp_preflight.log || true)"

# On any failure after this point, put the previous images back so the site comes up again.
rollback() {
  if [ -z "$PREV_BE" ] || [ -z "$PREV_FE" ]; then
    echo "!! No previous image tags recorded - not rolling back." >&2
    return
  fi
  echo "!! Rolling back to BE=$PREV_BE FE=$PREV_FE" >&2
  echo "!! Migrations of the new version may already have run; the pre-deploy dump is ${dump:-not taken}." >&2
  IMAGE_TAG_BE=$PREV_BE IMAGE_TAG_FE=$PREV_FE "${COMPOSE[@]}" up -d </dev/null || true
  docker restart manufapp-nginx >/dev/null || true
}

# 3. django first, then wait for it to be healthy (migrations can take many minutes),
#    then everything else. A plain `up -d` gives up on celery when django is still
#    migrating past its healthcheck window.
echo "==> Starting django"
"${COMPOSE[@]}" up -d django </dev/null
echo "==> Waiting for django to become healthy (up to 30 min)"
for i in $(seq 1 360); do
  status=$(docker inspect -f '{{.State.Health.Status}}' manufapp-django 2>/dev/null || echo missing)
  [ "$status" = healthy ] && break
  # A crash loop never turns healthy - stop waiting instead of sitting out the 30 minutes.
  restarts=$(docker inspect -f '{{.RestartCount}}' manufapp-django 2>/dev/null || echo 0)
  if [ "${restarts:-0}" -ge 3 ]; then
    status="crash-looping (restarted $restarts times)"
    break
  fi
  if [ $((i % 12)) -eq 0 ]; then
    echo "   still $status after $((i * 5))s"
  fi
  sleep 5
done
if [ "$status" != healthy ]; then
  echo "django is not healthy: $status. Last logs:" >&2
  docker logs --tail 80 manufapp-django >&2 || true
  rollback
  exit 1
fi

echo "==> Starting the rest of the stack"
"${COMPOSE[@]}" up -d </dev/null

# 4. nginx.conf has no `resolver`, so it keeps django's old container IP after a recreate
#    and /api/ starts returning 502. A restart re-resolves it.
docker restart manufapp-nginx >/dev/null

# 5. Smoke test through nginx.
port=$(get_env NGINX_PORT 80)
code=000
for i in $(seq 1 12); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${port}/api/echo" || true)
  [ "$code" = 200 ] && break
  sleep 5
done
"${COMPOSE[@]}" ps
if [ "$code" != 200 ]; then
  echo "Smoke test failed: http://127.0.0.1:${port}/api/echo returned $code" >&2
  rollback
  exit 1
fi
echo "==> Deployed FE=$IMAGE_TAG_FE BE=$IMAGE_TAG_BE (api/echo 200)"

# 6. Record versions for the infra versions page (no-op when SERVER_NAME is unset).
./manufapp.sh record-version </dev/null || true
