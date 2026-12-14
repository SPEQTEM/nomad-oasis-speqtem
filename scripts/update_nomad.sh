#!/usr/bin/env bash
# Update the NOMAD Oasis to the latest images of github.com/christophys/nomad-oasis-distro (NOMAD, plugins,
# dashboards EMingest / inlineHolo / fit4DSTEM, NORTH tools), re-apply the two-host fixes and restart.
#
# Run from anywhere (e.g. your home directory):    bash update_nomad.sh
# It continues in the background, so you can log out right away.  Progress:
#     tail -f ~/nomad-update.log          result:  cat ~/nomad-update.status
# Options:  --foreground  (do not detach)   --no-prune  (keep the old images)
# Environment: OASIS_DIR (default /data-pool), APP_WAIT_MIN (default 40: how long to wait for the app)
set -uo pipefail

OASIS_DIR="${OASIS_DIR:-/data-pool}"
APP_WAIT_MIN="${APP_WAIT_MIN:-40}"
LOG="$HOME/nomad-update.log"
STATUS="$HOME/nomad-update.status"
LOCK="$HOME/.nomad-update.lock"
RAW="https://raw.githubusercontent.com/christophys/nomad-oasis-distro/main/scripts"
HOSTS="elabftw.physik.hu-berlin.de nomad.physik.hu-berlin.de"
PRUNE=1; FOREGROUND=0
for a in "$@"; do
  case "$a" in --no-prune) PRUNE=0 ;; --foreground) FOREGROUND=1 ;; esac
done

# ------------------------------------------------------------------ detach (survives logout)
if [[ $FOREGROUND == 0 && -z "${NOMAD_UPDATE_DETACHED:-}" ]]; then
  [[ -f "$LOG" ]] && mv -f "$LOG" "$LOG.previous"
  NOMAD_UPDATE_DETACHED=1 setsid nohup bash "$(readlink -f "$0")" "$@" > "$LOG" 2>&1 < /dev/null &
  echo "Update started in the background (PID $!). You can log out now."
  echo "  progress:  tail -f $LOG"
  echo "  result:    cat $STATUS"
  exit 0
fi

exec 9> "$LOCK"
if ! flock -n 9; then echo "Another update is running (lock $LOCK)."; exit 1; fi

T0=$(date +%s)
log()  { echo "[$(date '+%F %T')] $*"; }
fail() { log "FAILED: $*"; echo "FAILED $(date '+%F %T'): $*  (see $LOG)" > "$STATUS"; exit 1; }
echo "RUNNING since $(date '+%F %T') (see $LOG)" > "$STATUS"

cd "$OASIS_DIR" || fail "no folder $OASIS_DIR"
COMPOSE=docker-compose.yml; [[ -f $COMPOSE ]] || COMPOSE=docker-compose.yaml
[[ -f $COMPOSE ]] || fail "no docker-compose.yml in $OASIS_DIR"
dc() { docker compose -f "$COMPOSE" "$@"; }
docker info > /dev/null 2>&1 || fail "docker is not usable by $(whoami)"

# ------------------------------------------------------------------ 1. disk space
log "== 1. disk space"
df -h / /var/lib/docker "$OASIS_DIR" 2>/dev/null | sort -u
free_gb=$(df -BG --output=avail /var/lib/docker 2>/dev/null | tail -1 | tr -dc '0-9')
if [[ -n "$free_gb" && "$free_gb" -lt 25 ]]; then
  log "only ${free_gb} GB free for docker: removing unused images first"
  docker image prune -f
fi

# ------------------------------------------------------------------ 2. host fixes (files only)
log "== 2. two-host fixes (configs/nginx_*_conf, $COMPOSE)"
mkdir -p scripts
if curl -fsSL "$RAW/fix_two_hosts.sh" -o scripts/fix_two_hosts.sh.new; then
  mv -f scripts/fix_two_hosts.sh.new scripts/fix_two_hosts.sh
else
  rm -f scripts/fix_two_hosts.sh.new
  log "could not download fix_two_hosts.sh, using the copy in $OASIS_DIR/scripts"
fi
[[ -f scripts/fix_two_hosts.sh ]] || fail "scripts/fix_two_hosts.sh missing"
OASIS_DIR="$OASIS_DIR" bash scripts/fix_two_hosts.sh --files-only || fail "fix_two_hosts.sh"

# ------------------------------------------------------------------ 3. pull the new images
log "== 3. pulling images (NOMAD with plugins and dashboards, NORTH tools)"
for i in 1 2 3; do
  dc pull --quiet && break
  log "pull failed (attempt $i), retrying in 60 s"; sleep 60
  [[ $i == 3 ]] && fail "docker compose pull"
done
# images of the NORTH tools (started by the hub on demand) -- from configs/nomad.yaml
for img in $(grep -oE 'image:[[:space:]]*[^[:space:]#]+' configs/nomad.yaml 2>/dev/null | awk '{print $2}' | sort -u); do
  log "   tool image $img"
  docker pull --quiet "$img" > /dev/null || log "   (could not pull $img -- keeping the old one)"
done

# ------------------------------------------------------------------ 4. restart
log "== 4. restarting (containers with new images or configuration are recreated)"
dc up -d --remove-orphans || fail "docker compose up"
dc restart proxy || true

# ------------------------------------------------------------------ 5. wait for the app
log "== 5. waiting for the app (up to $APP_WAIT_MIN min; usually 5-15)"
deadline=$(( $(date +%s) + APP_WAIT_MIN * 60 ))
state=""
while :; do
  cid=$(dc ps -q app 2>/dev/null)
  state=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null)
  [[ "$state" == "healthy" ]] && break
  if [[ $(date +%s) -gt $deadline ]]; then
    dc ps
    dc logs --tail 60 app
    fail "app not healthy after $APP_WAIT_MIN min (state: ${state:-none})"
  fi
  log "   app: ${state:-starting} ..."
  sleep 60
done
log "app is healthy after $(( ($(date +%s) - T0) / 60 )) min"

# NORTH and the proxy once more, now that the app answers (hub login, fresh config.js)
dc up -d north > /dev/null 2>&1 || true
dc restart north proxy
sleep 20

# ------------------------------------------------------------------ 6. checks
log "== 6. checks"
problems=0
dc exec -T proxy nginx -t || problems=$((problems + 1))
for h in $HOSTS; do
  alive=$(curl -s -o /dev/null -w '%{http_code}' "https://$h/backend/alive")
  api=$(curl -s "https://$h/config.js" | grep -o '"api_host": "[^"]*"' | head -1)
  cb=$(curl -s -o /dev/null -D - "https://$h/backend/north/hub/oauth_login?next=" | tr -d '\r' \
       | grep -i '^location:' | grep -o 'redirect_uri=[^&]*' \
       | python3 -c 'import sys, urllib.parse as u; print(u.unquote(sys.stdin.read().strip()))' 2>/dev/null)
  log "   $h: alive $alive | $api | NORTH $cb"
  [[ "$alive" == "200" ]] || problems=$((problems + 1))
  [[ "$api" == *"$h"* ]] || problems=$((problems + 1))
  [[ -z "$cb" || "$cb" == *"$h"* ]] || problems=$((problems + 1))
done
vers=$(dc exec -T app python -c '
import importlib.metadata as m
out = []
for p in ("nomad-lab", "emingest", "inlineholo", "fit4dstem", "pynxtools", "pynxtools-em"):
    try:
        out.append(f"{p} {m.version(p)}")
    except m.PackageNotFoundError:
        pass
print(", ".join(out))
' 2>/dev/null)
log "   versions: ${vers:-?}"
dc ps --format 'table {{.Service}}\t{{.Status}}'

# ------------------------------------------------------------------ 7. clean up
if [[ $PRUNE == 1 ]]; then
  log "== 7. removing replaced images"
  docker image prune -f
fi
df -h /var/lib/docker 2>/dev/null | tail -1

mins=$(( ($(date +%s) - T0) / 60 ))
if [[ $problems -gt 0 ]]; then
  echo "DONE WITH $problems PROBLEM(S) $(date '+%F %T') after $mins min -- see $LOG" > "$STATUS"
  log "finished with $problems problem(s) after $mins min"
else
  echo "OK $(date '+%F %T') after $mins min. ${vers:-}" > "$STATUS"
  log "finished OK after $mins min"
fi
