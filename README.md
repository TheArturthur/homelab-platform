# homelab

Configuration for a self-hosted platform running on a single Docker host, kept in git: 59 Docker Compose stacks, a nightly database-aware restic backup with an automated monthly restore test, incident runbooks, and a set of AI agents that triage alerts.

This is a sanitized public copy of a private repository. Domains, IPs, usernames and IDs are placeholders (`example.com`, `192.0.2.x`, `${VAR}`). SOPS-encrypted secrets, data directories and the host's reverse-proxy and monitoring configuration are not included. The monitoring stack lives in a separate repository, [homelab-observability](https://github.com/TheArturthur/homelab-observability).

## Architecture

```mermaid
flowchart LR
    user([Users]) --> cf["Cloudflare<br/>CDN + Access (OIDC via Authentik)"]
    user -. private access .-> ts["Tailscale overlay"]
    cf --> host
    ts --> host

    subgraph host["Docker host (homeserver)"]
        direction TB
        stacks["59 Compose stacks<br/>stacks/CATEGORY/APP/compose.yaml"]
        db["Database containers<br/>(MariaDB, MySQL, Postgres)"]
        diun["Diun<br/>image update scan"]
        sops["SOPS + age<br/>encrypted .env files"]
        stacks --- db
        sops -. decrypted at deploy .-> stacks
    end

    nas[("Synology NAS")] -- "Hyper Backup" --> b2[("Backblaze B2")]
    nas -. "backup-status metric" .-> prom

    db -- "nightly 03:15: dump, hash twice, verify" --> restic["restic backup"]
    restic -- "encrypted snapshots" --> b2
    b2 -- "monthly: restore --verify" --> rt["restic restore test<br/>(first Sunday)"]
    rt -- "textfile metric" --> prom

    diun -- "weekly digest" --> ntfy["ntfy"]

    subgraph obs["homelab-observability (separate repo)"]
        prom["Prometheus<br/>+ Alertmanager + Loki"]
        pi["Secondary Prometheus<br/>(Raspberry Pi)"]
        prom <-- federation --> pi
    end

    host -- "exporters, blackbox probes" --> prom
    prom -- "alerts" --> tg["Telegram"]
    prom -- "alert webhook" --> proxy["webhook-proxy<br/>(overlay-only nginx)"]
    proxy --> agents["AI ops agents<br/>(read-only triage)"]
    agents -- "diagnosis, proposed fix,<br/>runbook drafts" --> human([Operator approves])
```

## Stack categories

All stacks live at `stacks/<category>/<app>/compose.yaml`.

| Category | Stacks | Example apps |
|---|---:|---|
| `personal` | 13 | Mealie, Grocy, Homebox, LubeLogger, Reactive Resume, HortusFox |
| `media` | 11 | Jellyfin, Navidrome, Kavita, Tdarr, Calibre-Web, RomM |
| `documents` | 6 | Paperless-ngx, Paperless-GPT, Stirling-PDF, ProjectSend |
| `infrastructure` | 6 | Adminer, Sablier, Scanopy, Container Nursery, webhook proxy |
| `ai` | 4 | Ollama (+ Open WebUI), whisper.cpp, Hindsight, Open Notebook |
| `automation` | 4 | n8n, Semaphore, Huginn, changedetection.io |
| `observability` | 4 | Diun, Dozzle, Homepage, Uptime Kuma |
| `security` | 4 | Authentik, Frigate, Scrypted, Nessus |
| `finance` | 3 | Actual Budget, Investbrain, SubTrackr |
| `development` | 2 | SonarQube, Lowcoder |
| `photos` | 1 | Immich (GPU machine learning) |
| `backup` | 1 | Kopia |

Some services are parked behind a `profiles: [disabled]` compose profile: they stay defined and documented but do not start.

## Conventions

**Directory layout**

```
stacks/<category>/<app>/compose.yaml     one Compose project per app
infra/backup/                            restic backup + restore-test systemd units and scripts
infra/scripts/                           helper scripts (secrets, DB dumps, health probes)
infra/docs/runbooks/                     incident runbooks
infra/paperclip/export.ts                exports AI agent definitions to git (see below)
/srv/data/appdata/<app>                  persistent data (bind mounts, not in git)
/srv/data/secrets/<app>/*.env.sops       encrypted env files (not included in this copy)
```

**Compose style**
- Image versions are overridable with `${APP_VERSION:-<pinned tag>}` (46 of the 59 compose files use this form), so upgrades are a one-line change.
- A shared external network `db_management` connects database containers to Adminer (17 compose files); apps with their own databases keep a private network next to it.
- Healthchecks are defined on the stacks where the image allows it (24 compose files); databases use `pg_isready`-style checks and `depends_on: condition: service_healthy`.
- Homepage dashboard entries are generated from container labels (`homepage.group`, `homepage.name`, ...), so adding a stack adds a tile.
- Where an app can be hardened, it is: `read_only`, `cap_drop: [ALL]`, `no-new-privileges` (for example BookOrbit), loopback-only port bindings for unauthenticated APIs (Hindsight, whisper.cpp).
- GPU workloads use the NVIDIA device reservation (Ollama, whisper.cpp, Tdarr, Immich ML, Scrypted).

**Secrets: SOPS + age**
- Stack credentials live in `.env.sops` files encrypted with SOPS using an age key; plaintext `.env` files are git-ignored (`.gitignore` has path-independent patterns for them).
- `infra/scripts/secrets.sh` wraps the workflow: `decrypt` regenerates every `.env` from its `.env.sops`, `encrypt` re-encrypts after an edit, `check` lists `.env` files that are unencrypted or newer than their encrypted copy.
- Compose files reference variables (`${DB_PASSWORD}`) or `env_file:`; no secret value is committed. This public copy omits the encrypted files themselves.

**Image update notifications: Diun**
- `stacks/observability/diun` watches the running images. A small Bun script (`digest.ts`, run by `diun-digest.timer` every Saturday 09:30) drains Diun's queue and sends one ntfy message listing every image with a new release, instead of one notification per image.

**CI and secret scanning**
- `.github/workflows/build.yml` runs a SonarQube scan on every push to `main` (actions pinned to commit SHAs; token and host come from repository secrets). `stacks/development/sonarqube` is the self-hosted server it reports to.
- `.gitleaks.toml` configures gitleaks with its default ruleset. Before this copy was published it was scanned with `gitleaks detect --no-git`.

## Backups and restore testing

`infra/backup/` holds two systemd service/timer pairs and their scripts.

| Job | Schedule | What it does |
|---|---|---|
| `restic-backup` | nightly 03:15 (+ up to 15 min random delay) | Dumps every MariaDB / MySQL / Postgres container, accepting a dump only when two consecutive dumps hash the same and carry the end-of-dump marker (MySQL tables are checked first). Runs `restic backup` to an offsite Backblaze B2 repository, re-downloads the fresh dumps and a rotating sample of other files to compare sha256 with the disk, applies retention (7 daily, 4 weekly, 6 monthly, 1 yearly) only if the backup succeeded, then reads back one twentieth of the repository with `restic check --read-data-subset`. |
| `restic-restore-test` | first Sunday of each month, 11:00 | Restores the newest dump of every live database plus `/etc` into a temporary directory with `restic restore --verify`, checks each dump's end marker, and writes `restic_restore_test_*` metrics for the node_exporter textfile collector. On failure it sends a high-priority ntfy message and exits non-zero. A "Restore Test Stale" alert in the monitoring repo fires 35 days after the last success. |

Failures are collected and sent as one ntfy notification; soft problems (a database whose dump has been identical for 5 nights, a file too large to verify) are sent as a low-priority warning without marking the unit failed.

Other scripts under `infra/scripts/`: per-service tarball backups with retention (`backup/`), a daily Paperless database dump with `gzip -t` and trailer check, and `healthchecks/ollama-gpu-probe`, a five-minute systemd timer that detects Ollama falling back to CPU, restarts the container at most twice per six hours, and exports the state as Prometheus metrics. The Immich stack ships `migrate-db-volume.sh` and `rollback-db-volume.sh`, which move a Postgres data directory from a bind mount to a named volume with a byte-for-byte checksum comparison and a rollback script.

## AI ops agents

Alerts from Prometheus / Alertmanager go to Telegram and, through an overlay-network-only nginx proxy (`stacks/infrastructure/paperclip-webhook-proxy`: single exact-match POST route, rate limited, everything else 404), to a set of AI agents running on Paperclip, an agent control plane. The agents are read-only by design: they diagnose and propose, and a human approves and applies changes. The tickets they work on are the source material for the runbooks below.

The agent definitions and instructions are kept in a private repository, exported by `infra/paperclip/export.ts` (read-only against Paperclip, stable key order, volatile runtime state stripped, refuses to write anything that looks like a raw credential; secrets are stored as references). The roster:

| Agent | Role |
|---|---|
| Watchtower | On-call incident triage: container state, logs, disk and memory pressure, failed units; proposes a fix for approval |
| Deadcheck | Root cause of chronic exporter and host-reachability alerts, from Prometheus, Alertmanager, Loki and journald |
| Cistern | Disk, filesystem, backup inventory and database health across hosts |
| Redline | Writes Prometheus rule and Alertmanager routing changes as reviewable diffs ("change the alert, not the system") |
| Handrail | Designs the allowlist of named, parameterised, reversible runbook actions and their approval semantics |
| Lantern | Looks for exposure and leaks: cleartext credentials in config, over-broad listeners, sensitive data in comments and prompts |
| Sad-Eyes | Security review: verdict on any change touching credentials, exposure, network reach or privilege |
| Watchdog | Re-verifies claims on tasks that were closed or blocked, instead of trusting the report |
| Tallyman | Measures acceptance criteria, audits the activity log for attempted writes, tracks model usage against budget |
| Help Desk | Intake: files reported problems as tickets and hands them to the CEO agent |
| Dalinar Kholin / Navani Kholin | Agents titled CEO and CTO in the org chart the others report to |
| Canary | Disposable test harness for probing adapter configuration |
| pc-exporter | Non-LLM process that exports the agent configuration to git |

## Runbooks

`infra/docs/runbooks/` has five runbooks. Four were drafted by an AI assistant from real incident tickets (each is marked "review before committing"); each has the same structure (when to use it, causes seen, diagnosis, resolution, whether the alert should change, when to escalate).

| Runbook | Alert / situation |
|---|---|
| [`web-down.md`](infra/docs/runbooks/web-down.md) | `Web Down`: HTTPS probe failing for 15 minutes (start-up race, origin 502, disk I/O storm after reboot) |
| [`exporter-down.md`](infra/docs/runbooks/exporter-down.md) | `Exporter Down`: secondary Prometheus getting 401 from the primary after Basic Auth was enabled |
| [`host-unreachable.md`](infra/docs/runbooks/host-unreachable.md) | `Host Unreachable`: ICMP failing between hosts, and why a "LAN ping" over an overlay network is not independent evidence |
| [`hyper-backup-stale.md`](infra/docs/runbooks/hyper-backup-stale.md) | `Hyper Backup Stale`: NAS backup task older than 30 hours, or a rule copied to a host that does not have the metric |
| [`agent-incident.md`](infra/docs/runbooks/agent-incident.md) | An AI agent acted on instructions from an email: contain, cut access, investigate, fix |

## Using this copy

This repository is for reading, not for deploying as-is: environment files, secrets, reverse proxy and monitoring configuration are not included, and several values are placeholders (`example.com`, `192.0.2.x`, `REPLACE_WITH_TRIGGER_ID`). To try a single stack, copy its folder, create the `.env` it references and run `docker compose up -d`.
