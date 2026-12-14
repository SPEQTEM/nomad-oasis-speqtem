#!/usr/bin/env bash
# Make NOMAD (GUI, dashboards, NORTH tools) work under both host names again:
#   elabftw.physik.hu-berlin.de and nomad.physik.hu-berlin.de
# Run in /data-pool:   bash fix_two_hosts.sh            (or: bash fix_two_hosts.sh --check  to only look,
#                                                         bash fix_two_hosts.sh --files-only  to patch without restart)
# Every changed file is first copied to <file>.bak-<date-time>.  Running it twice changes nothing.
set -euo pipefail
cd "${OASIS_DIR:-/data-pool}"
CHECK_ONLY=0; [[ "${1:-}" == "--check" ]] && CHECK_ONLY=1
FILES_ONLY=0; [[ "${1:-}" == "--files-only" ]] && FILES_ONLY=1
COMPOSE=docker-compose.yml; [[ -f $COMPOSE ]] || COMPOSE=docker-compose.yaml
export CHECK_ONLY COMPOSE

python3 - <<'PY'
import os, re, shutil, sys, time

CHECK = os.environ["CHECK_ONLY"] == "1"
STAMP = time.strftime("%Y%m%d-%H%M%S")
OLD = "elabftw.physik.hu-berlin.de"          # services.api_host in nomad.yaml
changed = []

def load(p):
    with open(p, encoding="utf-8") as f:
        return f.read()

def save(p, old, new):
    if new == old:
        print(f"  ok        {p}")
        return
    if CHECK:
        print(f"  NEEDS FIX {p}")
        return
    shutil.copy2(p, f"{p}.bak-{STAMP}")
    with open(p, "w", encoding="utf-8") as f:
        f.write(new)
    changed.append(p)
    print(f"  fixed     {p}   (backup: {p}.bak-{STAMP})")

def block(text, header):
    """(start, end) of the block 'header { ... }' (braces counted), or None."""
    i = text.find(header)
    if i < 0:
        return None
    j = text.index("{", i)
    depth = 0
    for k in range(j, len(text)):
        depth += {"{": 1, "}": -1}.get(text[k], 0)
        if depth == 0:
            return i, k + 1
    return None

# ---------------------------------------------------------------- 1. map of the public host name
p = "configs/nginx_maps_conf"
t = load(p)
MAP = r'''
# The Oasis is reachable as elabftw.physik.hu-berlin.de and as nomad.physik.hu-berlin.de: the GUI, the dashboards
# and the NORTH hub get the host name the browser used (X-Forwarded-Host of the gateway first, then Host).
map "$http_x_forwarded_host|$host" $nomad_public_host {
    default                                                                  elabftw.physik.hu-berlin.de;
    "~*^(?<fwd_host>(?:elabftw|nomad)\.physik\.hu-berlin\.de)(?::\d+)?(?:,[^|]*)?\|"   $fwd_host;
    "~*^[^|]*\|(?<req_host>(?:elabftw|nomad)\.physik\.hu-berlin\.de)$"                  $req_host;
}
'''
new = t if "$nomad_public_host" in t else t.rstrip("\n") + "\n" + MAP
save(p, t, new)

# ---------------------------------------------------------------- 2. nginx locations
p = "configs/nginx_base_conf"
t = load(p)
new = t
SUB = f"    sub_filter '\"https://{OLD}:443/' '\"https://$nomad_public_host:443/';\n"

def ensure_subfilter(text, header, extra_lines, full_block):
    b = block(text, header)
    if b is None:                                   # location missing: add it
        return text.rstrip("\n") + "\n\n" + full_block
    body = text[b[0]:b[1]]
    nb = body
    lines = ["    proxy_set_header Accept-Encoding \"\";\n"] + extra_lines + [
        SUB, "    sub_filter_types application/javascript text/javascript application/x-javascript;\n",
        "    sub_filter_once off;\n"]
    for ln in lines:
        if ln.strip() in nb:
            continue
        if ln.strip().startswith("sub_filter_types") and "sub_filter_types" in nb:
            continue
        if ln.strip().startswith("sub_filter_once") and "sub_filter_once" in nb:
            continue
        # insert before proxy_pass
        m = re.search(r"\n(\s*)proxy_pass ", nb)
        pos = m.start() + 1 if m else nb.rindex("}")
        nb = nb[:pos] + ln + nb[pos:]
    return text[:b[0]] + nb + text[b[1]:]

CONFIG_JS = f'''location = /config.js {{
    rewrite ^ /backend/gui/v2/config.js break;
    proxy_set_header Accept-Encoding "";
    sub_filter '/backend/gui/v2' '';
    sub_filter '"api_host": "{OLD}"' '"api_host": "$nomad_public_host"';
{SUB}    sub_filter_types text/javascript application/javascript application/x-javascript;
    sub_filter_once off;
    proxy_hide_header Cache-Control;
    add_header Cache-Control "no-cache, must-revalidate" always;
    proxy_pass http://nomad-app-backend;
}}
'''
ENV_JS = f'''location = /gui/env.js {{
    rewrite ^/gui/env\\.js$ /backend/gui/env.js break;
    proxy_set_header Accept-Encoding "";
{SUB}    sub_filter_types application/javascript text/javascript;
    sub_filter_once off;
    proxy_pass http://nomad-app-backend;
}}
'''
new = ensure_subfilter(new, "location = /config.js {",
                       [f"    sub_filter '\"api_host\": \"{OLD}\"' '\"api_host\": \"$nomad_public_host\"';\n"],
                       CONFIG_JS)
new = ensure_subfilter(new, "location = /gui/env.js {", [], ENV_JS)

# NORTH: the hub must see the public host name and https (it builds its login callback from them)
b = block(new, "location /backend/north/ {")
if b is None:
    print("  !! no 'location /backend/north/ {' in configs/nginx_base_conf -- please send me that file")
else:
    body = new[b[0]:b[1]]
    nb = re.sub(r"[ \t]*proxy_set_header\s+Host\s+[^;]*;[^\n]*\n", "", body)
    nb = re.sub(r"[ \t]*proxy_set_header\s+X-Scheme\s+[^;]*;[^\n]*\n", "", nb)
    m = re.search(r"\n([ \t]*)proxy_pass [^\n]*\n", nb)
    ins = ("    proxy_set_header Host $nomad_public_host;\n"
           "    proxy_set_header X-Scheme https;\n")
    nb = nb[:m.end()] + ins + nb[m.end():] if m else nb[:-1] + ins + "}"
    if "proxy_set_header Host $nomad_public_host;" in body and "proxy_set_header X-Scheme https;" in body:
        nb = body                                   # already right: leave the file as it is
    new = new[:b[0]] + nb + new[b[1]:]
save(p, t, new)

# ---------------------------------------------------------------- 3. docker compose: callback from the request
p = os.environ["COMPOSE"]
t = load(p)
m = re.search(r"\n  north:\s*\n(?:(?:    .*|\s*)\n)+", t)
if not m:
    print(f"  !! no 'north:' service in {p}")
else:
    sec = m.group(0)
    if re.search(r"OAUTH_CALLBACK_URL\s*:", sec):
        nsec = re.sub(r"(OAUTH_CALLBACK_URL\s*:\s*)[^\n]*", r'\1""', sec)
    elif re.search(r"\n(\s+)BASE_URL\s*:", sec):
        nsec = re.sub(r"(\n(\s+)BASE_URL\s*:[^\n]*)", r'\1\n\2OAUTH_CALLBACK_URL: ""', sec, count=1)
    elif re.search(r"\n(\s+)environment:\s*\n", sec):
        nsec = re.sub(r"(\n(\s+)environment:\s*\n)", r'\1\2  OAUTH_CALLBACK_URL: ""\n', sec, count=1)
    else:
        nsec = sec
        print(f"  !! north has no environment: section in {p} -- please send me that part")
    t2 = t.replace(sec, nsec)
    save(p, t, t2)

# .env.north must not set a fixed callback either (environment: wins, but keep it clean)
p = ".env.north"
if os.path.exists(p):
    t = load(p)
    if re.search(r"^\s*OAUTH_CALLBACK_URL\s*=\s*\S", t, re.M):
        print(f"  note      {p} sets OAUTH_CALLBACK_URL; the value in {os.environ['COMPOSE']} (empty) wins")

print("\nchanged:", ", ".join(changed) if changed else "nothing")
PY

if [[ $CHECK_ONLY == 1 || $FILES_ONLY == 1 ]]; then exit 0; fi

echo; echo "== test the nginx configuration and restart proxy and north"
docker compose -f "$COMPOSE" exec -T proxy nginx -t
docker compose -f "$COMPOSE" up -d north          # recreates north if its environment changed
docker compose -f "$COMPOSE" restart proxy
sleep 15

echo; echo "== checks (each host must show itself)"
for h in elabftw.physik.hu-berlin.de nomad.physik.hu-berlin.de; do
  echo "-- $h"
  echo -n "   config.js api_host: "
  curl -s "https://$h/config.js" | grep -o '"api_host": "[^"]*"' | head -1 || echo "?"
  echo -n "   NORTH login callback: "
  curl -s -o /dev/null -D - "https://$h/backend/north/hub/oauth_login?next=" \
    | grep -i '^location:' | grep -o 'redirect_uri=[^&]*' | python3 -c 'import sys,urllib.parse as u; print(u.unquote(sys.stdin.read().strip()))' || echo "?"
done
echo -n "north OAUTH_CALLBACK_URL inside the container: '"
docker exec nomad_oasis_north printenv OAUTH_CALLBACK_URL || true; echo "'"
echo
echo "Expected: for nomad.physik… both lines show nomad.physik.hu-berlin.de. Then, in the browser, close the old"
echo "NORTH tab, reload the NOMAD page on nomad.physik… and start the tool again."
