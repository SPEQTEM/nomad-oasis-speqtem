# Upgrading the Oasis on 141.20.44.114

The Oasis runs from `/data-pool` on the server. This distribution adds the
inlineHolo, fit4DSTEM and EMingest plugins (dashboards and actions) to NOMAD 2.0.1.

## Changes against the template

| file | change |
|---|---|
| `pyproject.toml` | the three plugins, pinned to commits |
| `docker-compose.yaml` | `cpu_worker` service enabled (runs the actions); `configs/nomad.yaml` mounted into all NOMAD services; API port 443 and OAuth callback on https://elabftw.physik.hu-berlin.de |
| `.github/workflows/docker-publish.yml` | builds the `cpu-action` image |
| `configs/nomad.yaml` | `api_host: "elabftw.physik.hu-berlin.de"`, `api_port: 443`, `https: true` |
| `configs/nginx_base_conf` | `location /backend/dashboards/` with websocket headers (without it the dashboards stay blank) |

## 1. Back up

```bash
cd /data-pool
docker compose ps
sudo tar czf ~/oasis-config-$(date +%F).tgz docker-compose.yaml configs .env* 2>/dev/null
docker exec nomad_oasis_mongo mongodump -d nomad_oasis_v1 -o /backup
```
Do not delete anything in `.volumes/` (uploaded files are in `.volumes/fs`).

## 2. Images

The images are built by GitHub Actions on every push to `main`:
`ghcr.io/christophys/nomad-oasis-distro` (app), `/jupyter`, `/cpu-action`.
Make the packages public, or log in on the server:
`echo <PAT with read:packages> | docker login ghcr.io -u christophys --password-stdin`.

## 3. Switch over

```bash
cd /data-pool
docker compose down
git clone https://github.com/christophys/nomad-oasis-distro /tmp/distro
cp /tmp/distro/docker-compose.yaml .
cp -r /tmp/distro/configs /tmp/distro/scripts .
[ -f .env ] || bash scripts/generate-env.sh     # keep existing .env files
sudo chown -R 1000 .volumes
docker compose pull
docker compose up -d
docker compose ps
```

## 4. Rebuild the search index (when coming from NOMAD < 2.0)

NOMAD 2.0 uses Elasticsearch 9 with a new volume:
```bash
docker compose exec app python -m nomad.cli admin uploads index --parallel 4 --print-progress 10
```
After checking the entries in the GUI: `docker volume rm nomad_oasis_elastic`.

## HTTPS

The Oasis is served over HTTPS as https://elabftw.physik.hu-berlin.de. The `proxy` service in
`docker-compose.yaml` of the server mounts `configs/nginx_https.conf` and the TLS certificate (see the template
README, "Configuring Secure HTTP and HTTPS Connections"). Keep these lines when copying a new
`docker-compose.yaml` to the server.

`configs/nomad.yaml` is mounted into the app and the workers: after editing it, restart them with
`docker compose restart app worker cpu_worker` (the app needs several minutes to start).

## Where the data of this Oasis are

The installation before the upgrade ran from `/data-pool/nomad_data`. Its data stay there:

* files (uploads, Jupyter work folders): `/data-pool/nomad_data/.volumes/fs`. The server's `docker-compose.yaml`
  mounts this folder (`- /data-pool/nomad_data/.volumes/fs:/app/.volumes/fs`) and sets
  `NOMAD_FS_EXTERNAL_WORKING_DIRECTORY: "/data-pool/nomad_data"` for the app (north mounts uploads into the
  Jupyter containers with this path); files must belong to user 1000;
* database: `nomad_v1` in the volume `nomad_oasis_mongo` (`mongo.db_name` in `configs/nomad.yaml`).

Keep these lines when copying a new `docker-compose.yaml` to the server.

## 5. Check

```bash
curl https://elabftw.physik.hu-berlin.de/backend/alive
curl https://elabftw.physik.hu-berlin.de/backend/dashboards/emingest/healthz
curl https://elabftw.physik.hu-berlin.de/backend/dashboards/inlineholo/healthz
curl https://elabftw.physik.hu-berlin.de/backend/dashboards/fit4dstem/healthz
```
URLs now start with `/backend/` instead of `/nomad-oasis/` (old links are redirected).

## Package overrides

`[tool.uv] override-dependencies` in `pyproject.toml` (and `uv-overrides.txt` for the plugin tests of the CI):

* `zarr>=3.1`: abTEM (fit4DSTEM's Bloch-wave analysis, extra `bloch`) needs zarr 3, while pyxem (through
  pynxtools-em) declares zarr<3. The plugins' tests pass with zarr 3; rosettasciio's `.zspy` format is the one
  reader that still needs zarr 2.
* `pynxtools` stays at 0.16.0 (`constraint-dependencies`; 0.17 regenerated its NOMAD schemas for newer NOMAD
  versions). The fix of FAIRmat-NFDI/pynxtools#911 (validation without copying the data arrays) is applied when the
  images are built (`patches/pynxtools_validation_no_deepcopy.py`; the build fails if the code changed). Remove the
  patch steps in the `Dockerfile` once a pynxtools release in use contains it.

## Nion Swift (NORTH tool)

`nomad-north-nionswift` (FAIRmat) with an image of this distribution (`north/nionswift`, built by the CI as
`ghcr.io/christophys/nomad-oasis-distro/nionswift:main`), configured in `configs/nomad.yaml`:

* started from a file in NOMAD's file view, Nion Swift opens that file: `path_prefix: open` sends the request to a
  Jupyter Server extension (`north/common/nomad_open_handler`) that queues the file and forwards to the desktop;
  the Nion Swift plug-in `nomad_open` imports it (Nion exports `.npy` + `.json`, zipped exports, `.ndata1`, TIFF,
  DM3/DM4, HDF5 ...) or opens it as project (`.nsproj`);
* Nion Swift starts with the project `~/work/Nion Swift/NOMAD.nsproj` (created if missing) in the user's persistent
  NORTH folder, instead of asking for a project at every start.

Tests of the plug-in (headless Nion Swift): `pytest north/nionswift/tests` (needs nionswift, nionswift-io, pyside6).

## Further NORTH tools

As on the central NOMAD: Fiji (`nomad-north-fiji`), Voila (`nomad-north-voila`), EM tools (`nomad-north-emtools`),
VESTA (`nomad-north-vesta`) and pyiron (`nomad-north-pyiron`), with the images of their releases. The server
downloads an image at the first start of a tool.

Fiji and VESTA have images of this distribution (`north/fiji`, `north/vesta`; CI: `.../fiji:main`, `.../vesta:main`)
that open the file the tool is started from, like Nion Swift: the same Jupyter Server extension
(`north/common/nomad_open_handler`) queues the file, and `north/common/nomad_open_desktop.py`, started by the
desktop session in place of the program's autostart, starts the program with the queued files and passes later
files to it (`ImageJ-linux64 <file>`, `VESTA <file>`). Notebooks (`.ipynb`) still open in JupyterLab.
Tests: `pytest north/common/tests`.

## Desktop tools: seccomp and WebSockets

* The desktop tools (Nion Swift, Fiji, VESTA) run with `seccomp_unconfined: true` (`configs/nomad.yaml`): with
  the libseccomp 2.5.1 of Ubuntu 20.04, Docker's default profile answers `close_range` with EPERM, and the desktop
  session cannot start any program ("Failed to close file descriptor for child process (Operation not
  permitted)"). Remove the setting after an upgrade of the server to Ubuntu 22.04 or later.
* `elabftw.physik.hu-berlin.de` points to the institute's gateway `port4.physik.hu-berlin.de` (141.20.40.66), which
  forwards to the server. It must pass WebSocket upgrades (dashboards, remote desktops); enabled on 2026-12-03.
  Test: `curl --http1.1 -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13"
  -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" https://elabftw.physik.hu-berlin.de/backend/dashboards/emingest/jupyter/api/kernels/x/channels?session_id=t`
  gives `101`.

## Browser caching of config.js

The GUI's `config.js` (API host, port, https) is sent with a week of caching. After the switch to https, browsers
that had loaded it before kept the old http address ("Network Error", e.g. no projects in Firefox).
`configs/nginx_base_conf` now has `location = /config.js` with `Cache-Control: no-cache`. A browser that still has
the old copy needs it removed once: reload with Ctrl+Shift+R, or delete the site data.

## Two host names (elabftw… and nomad…)

The Oasis answers as `elabftw.physik.hu-berlin.de` and as `nomad.physik.hu-berlin.de`. The GUI keeps the login
(cookie `Authorization`) for the host it was opened with, but builds the addresses of the API and of the dashboards
(EMingest, inlineHolo, fit4DSTEM) from `services.api_host`. Opened from `nomad…`, the dashboards therefore ran on
`elabftw…`, where the login cookie of `nomad…` is not sent ("not logged in"). The proxy now hands the GUI the host
name of the request instead: `$nomad_public_host` in `configs/nginx_maps_conf` (only the two known names, from
`X-Forwarded-Host` of the gateway or `Host`; anything else gets `elabftw…`), used by `sub_filter` in the locations
`= /config.js` (GUI v2) and `= /gui/env.js` (GUI v1) of `configs/nginx_base_conf`. A further host name has to be
added to the map. The same holds for the NORTH tools: `northBase`/`north_base` get the request's host name, and
the hub derives its login callback from it (`OAUTH_CALLBACK_URL: ""` in `docker-compose.yaml`; the
`/backend/north/` location passes `Host: $nomad_public_host` and `X-Scheme: https`). Check: `curl -s https://nomad.physik.hu-berlin.de/config.js | grep -o '"api_host": "[^"]*"'`
must show `nomad.physik.hu-berlin.de`.

If an update brings back files without these changes (symptoms: dashboards "not logged in", or NORTH tools with
"400: Bad Request | OAuth state missing from cookies" on `nomad…`), run `bash scripts/fix_two_hosts.sh` in
`/data-pool` (`--check` only reports). It patches `configs/nginx_maps_conf`, `configs/nginx_base_conf` and
`docker-compose.yml` (backups `*.bak-<time>`), tests nginx, restarts `north` and `proxy` and shows the host names
both hosts hand out.

## Updating everything with one command

`scripts/update_nomad.sh` (run from anywhere, e.g. your home directory) pulls the new images (NOMAD with plugins
and dashboards, NORTH tools), re-applies the two-host fixes, restarts, waits for the app (up to 40 min) and checks
both host names. It continues in the background, so you can log out:

```
curl -fsSLO https://raw.githubusercontent.com/christophys/nomad-oasis-distro/main/scripts/update_nomad.sh
bash update_nomad.sh
tail -f ~/nomad-update.log        # progress (Ctrl+C stops watching, not the update)
cat ~/nomad-update.status         # RUNNING / OK / FAILED / DONE WITH n PROBLEM(S)
```

## Updating a plugin later

Change its commit hash in `pyproject.toml`, push, wait for the images, then on the
server

```
docker compose pull
docker compose up -d --no-deps app worker cpu_worker
docker image prune -f        # remove the replaced images (several GB each)
```

and, once `docker compose ps app` shows it healthy, `docker compose restart north proxy`.

Every pull leaves the previous images behind on the system disk (`/var/lib/docker`).
Without `docker image prune` that disk fills up after a number of updates; the app then
restarts endlessly with `OSError: [Errno 28] No space left on device: '/app/run'`.
`docker system df` shows how much space images, containers and caches take.

The dashboards (EMingest, inlineHolo, fit4DSTEM) keep the files of a session in
`.volumes/fs/tmp/dashboards` (data disk; `DASHBOARD_WORK_DIR` to change it) and
remove folders of sessions unused for 24 h (`DASHBOARD_SESSION_MAX_AGE_H`).

## Optional: EMingest reading data on the server

Add to the `app` service: `EMINGEST_LOCAL_ROOTS: /data` under `environment:` and the
folder as a volume (e.g. `- /data-pool/microscope-data:/data:ro`).
