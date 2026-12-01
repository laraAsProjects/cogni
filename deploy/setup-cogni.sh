#!/bin/sh
# Adds cogni to an existing ~/server setup (Caddy + other apps), or updates it.
#   cd ~/server && sh setup-cogni.sh
# Safe to run again. It never deletes data and never touches the other apps:
# it builds and checks cogni first, only adds what is missing, makes a backup
# before changing a file, and stops with a clear message if anything is off.
# Secrets live only in ./cogni.env on the server and are never printed.
set -eu
umask 077
STAMP=$(date +%Y%m%d-%H%M%S)
OVERRIDE=docker-compose.override.yml
NEW_OVERRIDE=.cogni-override.new.yml
NEW_CADDY=.cogni-Caddyfile.new

stop() { echo "STOP: $1"; exit 1; }
trap 'rm -f "$NEW_OVERRIDE" "$NEW_CADDY"' EXIT

# HTTP status of https://<name>.<domain>/ ("000" = not reachable)
status() { curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$1.$DOMAIN/" || true; }
ip() { getent ahostsv4 "$1" | awk 'NR==1 {print $1}'; }
# Last value of a setting in cogni.env
setting() { sed -n "s/^$1=//p" cogni.env | tail -n 1 | tr -d "\"' \r"; }

# 1. Is this the right place, and is everything healthy right now?
[ -f docker-compose.yml ] && [ -f Caddyfile ] && [ -f .env ] ||
  stop "docker-compose.yml, Caddyfile or .env is missing here. First run: cd ~/server"
DOMAIN=$(sed -n 's/^DOMAIN=//p' .env | tail -n 1 | tr -d "\"' \r")
[ -n "$DOMAIN" ] || stop "DOMAIN is missing in .env. Nothing changed."
docker compose config --quiet || stop "the current setup has an error (see above). Nothing changed."
docker compose ps --status running --services | grep -qx caddy || stop "Caddy is not running. Nothing changed."
echo "ok   existing setup is valid, Caddy is running"

# 2. Settings
if [ ! -f cogni.env ]; then
  KEY=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  cat > cogni.env <<EOF
ANTHROPIC_API_KEY=
DEEPL_API_KEY=
# Lookups need this key: open https://cogni.$DOMAIN/?key=<key> once per browser.
UI_ACCESS_KEY=$KEY
# At most this many lookups per day, for the whole server.
DAILY_REQUEST_LIMIT=30
EOF
  echo "new  cogni.env created (with a random access key and 30 lookups per day)"
  stop "fill in the API keys with: nano cogni.env   Then run this script again."
fi
chmod 600 cogni.env
case "$(setting ANTHROPIC_API_KEY)" in
  ""|"sk-ant-...") stop "ANTHROPIC_API_KEY is empty in cogni.env. Fill it in with: nano cogni.env" ;;
esac
ACCESS_KEY=$(setting UI_ACCESS_KEY)
[ "${#ACCESS_KEY}" -ge 20 ] || stop "UI_ACCESS_KEY in cogni.env must have at least 20 characters."
LIMIT=$(setting DAILY_REQUEST_LIMIT)
case "$LIMIT" in ""|*[!0-9]*) stop "DAILY_REQUEST_LIMIT in cogni.env must be a number above 0." ;; esac
[ "$LIMIT" -gt 0 ] || stop "DAILY_REQUEST_LIMIT in cogni.env must be above 0."
echo "ok   cogni.env is complete (daily limit: $LIMIT)"

# 3. DNS: checked early, so Caddy never asks for a certificate in vain
COGNI_IP=$(ip "cogni.$DOMAIN")
APP_IP=$(ip "biathlon.$DOMAIN")
[ -n "$COGNI_IP" ] && [ "$COGNI_IP" = "$APP_IP" ] ||
  stop "the DNS record for cogni.$DOMAIN is missing or differs from biathlon.$DOMAIN. Add it (type A), wait a few minutes, run this again."
echo "ok   DNS record is there"

# 4. Enough space and memory to build?
DISK=$(df -Pk / | awk 'NR==2 {print int($4/1024)}')
MEM=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
echo "     free disk: $DISK MB, available memory: $MEM MB"
[ "$DISK" -ge 2500 ] || stop "less than 2500 MB of free disk space. Nothing changed."
[ "$MEM" -ge 500 ] || stop "less than 500 MB of available memory. Nothing changed."

# 5. Prepare the new compose file next to the live one and compare
HAVE_COGNI=no
if docker compose config --services | grep -qx cogni; then HAVE_COGNI=yes; fi
if [ "$HAVE_COGNI" = yes ]; then
  echo "ok   cogni is already in the setup"
  dc() { docker compose "$@"; }
else
  if [ -f "$OVERRIDE" ]; then
    cat "$OVERRIDE" > "$NEW_OVERRIDE"
    echo >> "$NEW_OVERRIDE"
  else
    echo "services:" > "$NEW_OVERRIDE"
  fi
  cat >> "$NEW_OVERRIDE" <<'EOF'
  # cogni: keys and limits in ./cogni.env, saved lookups in ./cogni-data
  cogni:
    build: https://github.com/laraAsProjects/cogni.git#main
    restart: unless-stopped
    env_file: cogni.env
    mem_limit: 512m
    volumes:
      - ./cogni-data:/data
EOF
  dc() { docker compose -f docker-compose.yml -f "$NEW_OVERRIDE" "$@"; }
  dc config --quiet || stop "the new compose file would be invalid (see above). Nothing changed."
  dc config --services | grep -qx cogni || stop "cogni can't simply be added to $OVERRIDE. Nothing changed."
  BEFORE=$(docker compose config --hash '*' | sort)
  AFTER=$(dc config --hash '*' | grep -v '^cogni ' | sort)
  [ -n "$BEFORE" ] && [ "$BEFORE" = "$AFTER" ] ||
    stop "the settings of another app would change. Nothing changed."
  echo "ok   the other apps' settings stay the same"
fi

# 6. Build and check (the running apps are not touched)
[ -d cogni-data ] || { mkdir cogni-data; echo "new  cogni-data/ created"; }
echo "     building cogni, this can take a few minutes ..."
dc build cogni || stop "the build failed (see above). The live setup was not changed."
dc run --rm --no-deps -T cogni python -c 'import os,sys; sys.exit(not os.access("/data", os.W_OK))' < /dev/null ||
  stop "cogni can't start or can't write to cogni-data/. The live setup was not changed."
echo "ok   cogni is built and can save its lookups"

# 7. Add cogni to the live compose file and start only cogni
if [ "$HAVE_COGNI" = no ]; then
  if [ -f "$OVERRIDE" ]; then
    cp -p "$OVERRIDE" "$OVERRIDE.backup-$STAMP"
    echo "     backup: $OVERRIDE.backup-$STAMP"
  fi
  cat "$NEW_OVERRIDE" > "$OVERRIDE"
  echo "new  cogni added to $OVERRIDE"
fi
docker compose up -d --no-deps cogni || stop "cogni did not start (see above). The other apps were not touched."

# 8. The page must load, and a lookup without the key must be refused (401)
CHECK='
import sys, time, urllib.error, urllib.request as u
base = "http://127.0.0.1:8000"
for _ in range(30):
    try:
        u.urlopen(base + "/", timeout=5)
        break
    except OSError:
        time.sleep(1)
else:
    sys.exit("page does not load")
req = u.Request(base + "/api/translate", data=b"{\"text\": \"test\", \"target_lang\": \"en\"}",
                headers={"Content-Type": "application/json"})
try:
    u.urlopen(req, timeout=10)
except urllib.error.HTTPError as e:
    sys.exit(0 if e.code == 401 else "unexpected status %d" % e.code)
sys.exit("lookup without a key was not refused")
'
if docker compose exec -T cogni python -c "$CHECK" < /dev/null; then
  echo "ok   cogni is running, and lookups without the key are refused"
else
  docker compose stop cogni
  stop "the check failed, so cogni was stopped again. The other apps were not touched."
fi

# 9. Caddy: validate the new file first, then back up, add and reload
docker compose exec -T caddy cat /etc/caddy/Caddyfile < /dev/null | cmp -s - Caddyfile ||
  stop "Caddy sees a different Caddyfile than the one here. The Caddyfile was not changed."
OTHERS=$(sed -n 's/^\([a-z0-9-]*\)\.{\$DOMAIN}.*/\1/p' Caddyfile | grep -vx cogni || true)
OLD=""
for app in $OTHERS; do OLD="$OLD $app=$(status "$app")"; done

cat Caddyfile > "$NEW_CADDY"
HAVE_BLOCK=no
if grep -qF 'cogni.{$DOMAIN}' Caddyfile; then HAVE_BLOCK=yes; fi
if [ "$HAVE_BLOCK" = no ]; then
  cat >> "$NEW_CADDY" <<'EOF'

# cogni (translation app); answers are streamed, so pass each piece on immediately
cogni.{$DOMAIN} {
	reverse_proxy cogni:8000 {
		flush_interval -1
	}
}
EOF
fi
docker compose exec -T caddy sh -c \
  'cat > /tmp/Caddyfile.check && caddy validate --adapter caddyfile --config /tmp/Caddyfile.check' < "$NEW_CADDY" ||
  stop "the new Caddyfile would be invalid (see above). The Caddyfile was not changed."

reload() { docker compose exec -T caddy caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile < /dev/null; }
if [ "$HAVE_BLOCK" = yes ]; then
  echo "ok   the Caddyfile already has the cogni block"
  reload || stop "Caddy could not reload (see above). It keeps running with its previous settings."
else
  cp -p Caddyfile "Caddyfile.backup-$STAMP"
  echo "     backup: Caddyfile.backup-$STAMP"
  cat "$NEW_CADDY" > Caddyfile   # same file, so Caddy keeps seeing it
  if ! reload; then
    cat "Caddyfile.backup-$STAMP" > Caddyfile
    stop "Caddy could not reload, so the Caddyfile was restored. Caddy keeps running with its previous settings."
  fi
  echo "new  cogni added to the Caddyfile, Caddy reloaded"
fi

# 10. Same result for the other apps as before? Is cogni online?
for pair in $OLD; do
  app=${pair%%=*}; now=$(status "$app")
  [ "$now" = "${pair#*=}" ] ||
    stop "$app.$DOMAIN answered ${pair#*=} before and $now now. Please send this whole output to Claude."
  echo "ok   $app.$DOMAIN answers as before ($now)"
done
tries=0
until [ "$(status cogni)" = 200 ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 12 ] || stop "cogni runs, but https://cogni.$DOMAIN is not reachable yet. Wait 5 minutes, then run this again."
  sleep 5
done
echo "DONE: https://cogni.$DOMAIN is online. Your access key is in cogni.env."
