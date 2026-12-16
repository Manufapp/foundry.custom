# foundry.custom — on-prem / customer server deployment

Docker Compose config for running the Manufapp ERP stack (pulled pre-built images,
never built locally) on an on-prem or customer-owned server. PostgreSQL is **not**
containerized — it's expected to already be running on the host's bare metal.

## Stack

| Service | Image | Notes |
|---|---|---|
| `nginx` | `nginx:alpine` | Single entry point on `:80`. Routes `/api/*` and `/ws/*` to django, everything else to react — see [Why nginx](#why-nginx) below. |
| `react` | `foundry.react` (Artifact Registry) | Next.js frontend, `npm start`, port `3000` (also exposed directly for debugging). |
| `django` | `foundry.django` (Artifact Registry) | ASGI via `uvicorn` (needed for Django Channels websockets — gunicorn would silently drop them), port `8000` (also exposed directly). Runs `manage.py migrate` before starting. |
| `celery` | `foundry.django` (Artifact Registry) | Worker, waits for `django` to be healthy (migrations applied) before starting. |
| `celery-beat` | `foundry.django` (Artifact Registry) | Scheduler (`django_celery_beat.schedulers:DatabaseScheduler`), same wait. |
| `redis` | `redis:7-alpine` | Celery broker/result backend. |

## Getting the code onto a server

This repo is public, so no `git`/credentials are needed on the target server — a single
command downloads and extracts it, then you're straight into setup:

```bash
curl -fsSL https://raw.githubusercontent.com/Manufapp/foundry.custom/dev/install.sh | bash
cd foundry.custom
cp .env.server.example .env.server   # fill in real values
./manufapp.sh setup
IMAGE_TAG_FE=<fe_tag> IMAGE_TAG_BE=<be_tag> ./manufapp.sh start
```

The first line runs `install.sh` (in this repo), which pulls a tarball of the `dev`
branch and extracts it into `./foundry.custom`. Override the branch/tag or target
directory with `REF`/`DEST` env vars, e.g. `REF=v1.2.0 DEST=/opt/foundry.custom curl
... | bash`.

If you'd rather use `git` (e.g. to `git pull` updates later instead of re-running
`install.sh`), that works too:

```bash
git clone https://github.com/Manufapp/foundry.custom.git
```

## Prerequisites

1. **Docker + Docker Compose** on the target host.
2. **Image registry access** — Jenkins deploys log the box in for you. For manual `start`/`restart` on the box, set `ARTIFACT_REGISTRY_KEY_FILE` to a pull-only service-account JSON key (see *Image registry* below) or have `gcloud` logged in.
3. **PostgreSQL already running on the host**, reachable from containers via
   `host.docker.internal` (wired up via `extra_hosts: host-gateway` in the compose
   file — no extra config needed on modern Docker), with the `DB_NAME`/`DB_USER`
   role+database created, `pg_trgm` enabled, and listening on the Docker bridge
   network (not just `localhost`).

On a fresh Ubuntu server missing any of the above, `./manufapp.sh setup` handles all
of it — skips anything already installed/configured, uses `sudo` automatically
unless already running as root:

```bash
./manufapp.sh setup
```

Specifically, `setup`:
- Installs Docker Engine + the Compose plugin, and AWS CLI v2, if missing.
- Runs `aws configure` (interactive) if `aws sts get-caller-identity` doesn't
  already succeed — skipped if credentials are already set up.
- Installs PostgreSQL, if missing (`psql` not already on `PATH`).
- Creates the `DB_USER` role and `DB_NAME` database (reading both from
  `.env.server` if it already exists, else defaulting to `caretaker`/`manufapp` —
  the same defaults `docker-compose.server.yml` itself falls back to), and sets
  `DB_USER`'s password to `DB_PASSWORD` (or `caretaker` if unset).
- Enables the `pg_trgm` extension on that database — needed for a GIN trigram
  index (`core.0002_auto_20260625_0555`); without it, `migrate` fails with
  `operator class "gin_trgm_ops" does not exist`.
- Sets `listen_addresses = '*'` in `postgresql.conf` and adds a `pg_hba.conf`
  entry for `172.16.0.0/12` (Docker's default bridge allocation range) if not
  already present, then restarts Postgres (`listen_addresses` needs a full
  restart, not just a `reload`, to take effect).

Run `./manufapp.sh setup` again any time — every step is idempotent (checked and
skipped if already done).

## Setup

```bash
cp .env.server.example .env.server   # then fill in real values — never commit this file
```

Key variables in `.env.server`:

| Variable | Purpose |
|---|---|
| `IMAGE_REGISTRY` | Registry images are pulled from. Default `asia-south1-docker.pkg.dev/manufapp-dd89d/foundry` (GCP Artifact Registry). |
| `AWS_ACCOUNT_ID`, `AWS_REGION` | No longer used for images; still read by the app/S3 settings. |
| `ENV_NAME` | `local` \| `dev` \| `production` — controls Django settings branching (`foundry/settings.py`). **This matters a lot here — see the warning below.** |
| `DJANGO_SECRET_KEY` | Must match what the image was built expecting. |
| `DB_HOST`/`DB_NAME`/`DB_USER`/`DB_PASSWORD`/`DB_PORT` | Bare-metal Postgres connection info. |
| `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_DEFAULT_REGION`/`AWS_PROFILE` | Only needed if this environment uses S3 (documents, audit logs, etc.). The compose file mounts the host's `~/.aws` read-only into `django`/`celery`/`celery-beat` and points `AWS_SHARED_CREDENTIALS_FILE`/`AWS_CONFIG_FILE` at it, so **the profile from `./manufapp.sh setup`'s `aws configure` step (or one you ran yourself) is used automatically** — leave the keys blank and, if needed, set only `AWS_PROFILE` (defaults to `default`) to pick a non-default named profile. Set `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` explicitly only if this container needs a *different* identity than the host's own profile — they take priority over the mounted one when set. |

> **`ENV_NAME=production` warning:** `foundry/settings.py` ties `SECURE_SSL_REDIRECT`
> (and `SESSION_COOKIE_SECURE`/`CSRF_COOKIE_SECURE`) directly to `DEBUG=False`, which
> is what `production` (or any value other than `local`/`dev`/`test`) sets. This
> stack's `nginx` does **not** terminate TLS — it's plain HTTP path-routing only. If
> you use `ENV_NAME=production` without a real TLS terminator in front (either
> extending `nginx/nginx.conf` with a cert, or an upstream load balancer that sets
> `X-Forwarded-Proto: https`), every request will 301-redirect to `https://` and
> nothing will serve it — the app becomes completely unreachable, and the `django`
> health check will never pass. Use `ENV_NAME=local` for testing on a box without TLS
> in front; only use `production` once real TLS termination exists somewhere upstream.

`IMAGE_TAG_FE`/`IMAGE_TAG_BE` are **not** set in `.env.server` — they're required
env vars passed on the command line to `./manufapp.sh start`/`restart`, e.g.:
```bash
IMAGE_TAG_FE=1.39.0 IMAGE_TAG_BE=v1.39.0 ./manufapp.sh start
```
so the image versions actually running are always an explicit, visible part of the
command rather than buried in a file. Note `IMAGE_TAG_BE` needs **any `v` prefix it
was actually pushed with** (e.g. `v1.39.0`) — the compose file uses the value as-is,
it does not add a prefix.

## Why nginx

`foundry.react` calls its API using a **same-origin relative path**
(`NEXT_PUBLIC_DRF=/api`, see `foundry.react/.env.production` and
`components/axios.js`) — it expects one origin to serve both the app and the API,
split by path. Next.js's own `rewrites()` only proxies `/feapi/*` back to its own
`/api/*` routes (small custom endpoints under `pages/api/`); it does **not** proxy
the real `/api/v2/...` REST calls to Django. Without a router in front, hitting the
app on react's own port (`:3000`) sends those API calls to Next.js itself, which
404s them.

`nginx/nginx.conf` is that router: it listens on `:80` and forwards `/api/*` and
`/ws/*` (Django Channels websocket routes — see `core/routing.py`) to `django:8000`,
and everything else to `react:3000`. **Access the app at `http://localhost` (or the
server's hostname), not `:3000` directly.** `./manufapp.sh start` prints the local
network IP (and, best-effort, this host's public IP) to hit at the end, so you don't
have to go look it up separately — the public one is only actually reachable if this
host's firewall/router forwards port `80` to it.

## Running it

Use `manufapp.sh`, or the raw `docker compose` commands it wraps.

### manufapp.sh

```bash
./manufapp.sh setup      # Ubuntu only - install/configure Docker, AWS CLI v2, Postgres

# start/restart need IMAGE_TAG_FE/IMAGE_TAG_BE as env vars - not read from .env.server
IMAGE_TAG_FE=1.39.0 IMAGE_TAG_BE=v1.39.0 ./manufapp.sh start     # aws ecr login, pull those image tags, up -d, then show status + access URL(s)
IMAGE_TAG_FE=1.39.0 IMAGE_TAG_BE=v1.39.0 ./manufapp.sh restart   # stop, then start with those tags

./manufapp.sh stop       # docker compose down
./manufapp.sh status     # docker compose ps
./manufapp.sh logs [service...]   # follow logs — all services, or just the ones named
                                   # e.g. ./manufapp.sh logs django celery
./manufapp.sh record-version   # record the running BE/FE versions (start does this itself)
./manufapp.sh restore <drive-link|file>   # replace the DB with a company dump - see below
./manufapp.sh remove     # undo setup - see "Removing it" below
```

`start` records the running BE/FE image versions and deploy time in Firestore
`platform_versions/<SERVER_NAME>`. That feeds the in-app App Versions drawer and the infra
"Deployed versions" page (`infra/server-control` in the foundry superproject), which lists every
server in one place. Set `SERVER_NAME` (e.g. `ambrane`) in `.env.server` once per box. If you
deploy with raw `docker compose ... up -d` instead of `start`, run `./manufapp.sh record-version`
afterwards.

### Restoring a company dump

`restore_dump.sh` is one self-contained script that loads a company dump (made by
foundry.django's `company_dump.sh`) from Google Drive into the database of the server
you're logged in to. The app must already be deployed and running: it doesn't deploy,
build or migrate anything. It replaces the data in the existing database, using the
schema the running backend created, and reads the DB credentials from the running
`manufapp-django` container, so it works from any folder.

1. Upload the dump to Google Drive (`.sql`, or `.sql.gz` / `.zip` to make it smaller).
   Share → General access → **Anyone with the link** (Viewer), copy the link.
2. On the server, either paste the link into `DRIVE_LINK` at the top of the script and run
   it with no arguments, or pass the link:
   ```bash
   ./restore_dump.sh                      # uses DRIVE_LINK from the top of the script
   ./restore_dump.sh 'https://drive.google.com/file/d/<id>/view?usp=sharing'
   ./manufapp.sh restore '<link>'         # same thing through the wrapper
   ```
   It shows the companies in the dump and what the DB holds now, and only continues
   after you type `yes`. Keep `DRIVE_LINK` as the placeholder in this repo — it's public.
3. Turn link sharing off again; the dump holds customer data.

What it does: downloads and checks the dump is complete, backs up the current DB to
`~/manufapp-restore/backups/`, reads model field defaults from the running backend,
stops `celery-beat`/`celery`/`django` for the load (about a minute), empties the data
tables and loads the dump fitted to the deployed schema (drops columns this backend
doesn't have, fills columns newer than the dump with model defaults, applies the dump's
tag/user fix-up footer, resets sequences), checks every table's row count against the
dump, then starts the containers again and restarts nginx.

| Option | |
|---|---|
| `/path/to/dump.sql[.gz\|.zip]` | use a file already on the server instead of a Drive link |
| `--yes` | don't prompt |
| `--no-backup` | skip the pre-restore backup |
| `--keep-files` | keep the downloaded/prepared dump in `~/manufapp-restore/work/` |
| `--rollback ~/manufapp-restore/backups/pre_restore_....dump` | put the backed-up database back |

`./restore_dump.sh --help` shows the whole sequence with examples, including the
`company_dump.sh` step (foundry.django, `gc-uat` branch). On a server installed before
this script existed, fetch just this file instead of re-running `install.sh`:
```bash
curl -fsSL https://raw.githubusercontent.com/Manufapp/foundry.custom/dev/restore_dump.sh -o restore_dump.sh && chmod +x restore_dump.sh
```

Logs from the last run are in `~/manufapp-restore/work/` (`prepare.log`,
`import_errors.log`). A table listed as a row-count mismatch at the end failed to load
as a whole; its error is in `import_errors.log`.

Known gap in `company_dump.sh`: system roles/departments (`company_id IS NULL`) aren't
dumped, so users pointing at a source DB's system role can make the employees API
return "N is not a valid Role" until they're remapped.

### Removing it

`./manufapp.sh remove` undoes what `setup`/`start` provisioned, most destructive last:

1. Always: stops and removes this stack's containers, network, and volumes
   (`docker compose down -v --remove-orphans`) — safe, `redis`'s volume is just
   Celery broker/result state, nothing this app can't regenerate.
2. Asks for confirmation, then (if confirmed) drops the `DB_NAME` database and
   `DB_USER` role, and reverts the `listen_addresses`/`pg_hba.conf` changes made
   for Docker connectivity — **this destroys real application data**, skipped by
   default (including when run non-interactively, e.g. piped from `curl`, where
   it can't prompt at all).
3. Asks for confirmation, then (if confirmed) uninstalls Docker Engine, the
   PostgreSQL server package, and AWS CLI v2, and clears this user's `~/.aws` —
   skipped by default since these are host-wide and may be used by other things
   on the same box.

Each of steps 2 and 3 requires literally typing `yes` at its prompt — anything else
(including no input at all) is treated as "no."

### Equivalent raw docker compose commands

```bash
cat sa-key.json | docker login -u _json_key --password-stdin asia-south1-docker.pkg.dev   # pull-only service-account key

export IMAGE_TAG_FE=1.39.0 IMAGE_TAG_BE=v1.39.0   # required - not read from .env.server
docker compose --env-file .env.server -f docker-compose.server.yml pull
docker compose --env-file .env.server -f docker-compose.server.yml up -d
docker compose --env-file .env.server -f docker-compose.server.yml ps
docker compose --env-file .env.server -f docker-compose.server.yml logs -f [service...]
docker compose --env-file .env.server -f docker-compose.server.yml down
```

### Deploying from Jenkins

Jenkins job `foundry-custom-deploy` (on sales-api-server, `Jenkinsfile` here, branch `dev`)
takes `CUSTOMER`, `FE_VERSION` and `BE_VERSION`. Its SSH key for each customer is a Jenkins
credential (`onprem-<customer>-ssh`), and the customer's firewall has to allow SSH from the
Jenkins IP **34.180.44.239**. A customer runs in one of two modes, set in `CUSTOMERS` in the
`Jenkinsfile`:

- **manufapp**: `./manufapp.sh stop` then `start` on the box. The box has to log in to the
  registry itself (`ARTIFACT_REGISTRY_KEY_FILE`), and `stop` leaves the site down if that fails, so
  it is no longer used for any customer.
- **compose** (all customers): Jenkins mints a short-lived, pull-only Artifact Registry token, runs
  `docker login` on the box over stdin, then runs [`deploy_compose.sh`](deploy_compose.sh) there. That
  script dumps the DB to `~/backups/pre_deploy_<be>_<ts>.dump` (keeps the 10 newest), pins the images in a
  compose override (so a box whose own compose file still names ECR needs no edit), pulls only the
  app images, starts django and waits until it is healthy, then starts the rest, restarts nginx and checks
  `/api/echo`. Pass `-` instead of a tag to keep the running image of that side. It rolls back to the
  full previous image references on failure, never runs `down`, needs no cloud credentials on the box
  and never touches the Postgres config.

### Image registry

Images live in GCP Artifact Registry, `asia-south1-docker.pkg.dev/manufapp-dd89d/foundry/foundry.django` and
`.../foundry.react`, tagged `v<version>` (plus `git-<sha>`). Boxes only ever need pull access: use a
dedicated service account with `roles/artifactregistry.reader` on that repository, never a deploy/editor
identity, because whatever token or key reaches a customer box is readable by the customer.

To add a customer: create the key pair, put the public key in the box user's
`~/.ssh/authorized_keys`, add the private key to Jenkins as an "SSH Username with private key"
credential, then add an entry to `CUSTOMERS` and to the `CUSTOMER` choices.

## Notes / gotchas

- **First boot is slow.** `django`'s startup (`migrate` + `uvicorn` import) can take
  several minutes the first time a container starts — the app instantiates several
  boto3 clients (S3, SQS) at import time. The health check (`retries: 60`,
  `interval: 5s` ≈ 5 minute budget) may time out on an unusually slow first boot,
  which stops `celery`/`celery-beat` from starting since they wait on
  `django: condition: service_healthy`. If that happens, just re-run
  `IMAGE_TAG_FE=... IMAGE_TAG_BE=... ./manufapp.sh start` (or `docker compose ... up -d`)
  once `django` shows healthy in `docker ps` — Compose will bring up the remaining
  services without re-pulling.
- **`celery-beat` catches up on missed schedules.** Any periodic task that was due
  while the stack was down fires immediately on the next `celery-beat` start. If any
  of those are `sendmail`/report tasks pointed at real recipients, expect a burst of
  emails after a restart that was down a while.
- Direct ports `:8000` (django) and `:3000` (react) are still exposed for debugging,
  but the app itself should be accessed through nginx on `:80`.
