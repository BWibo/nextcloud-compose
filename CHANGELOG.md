# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- Backup: the Azure restic repository is now set up so that a compromised backup host cannot destroy it. The host authenticates as an Entra service principal with the new custom role `backup/azure/restic-append-only-role.json`, which can add data but delete nothing except restic's lock files; blob versioning keeps overwritten data. See "Ransomware-resistant Azure setup" in `backup/README.md` for the runbook.

### Added

- `backup/nextcloud_backup_restic_admin_azure.sh`: administrative run for the Azure repository from a trusted workstation (`az login`, no stored credential). Detects overwritten blobs (by size and MD5, or by comparing the SHA-256 of the content with the file name where Azure has no MD5), then runs check, forget (with `NEXTCLOUD_RESTIC_ARGS`, so `--group-by` matches the backup host), prune and purges old blob versions. Blobs written before versioning was enabled are live files and are never purged.
- `backup/nextcloud_export_env_azure.sh` works on a workstation as well: without a client secret in the settings file, restic authenticates through `az login`. The export files print who restic authenticates as and report missing settings.
- Backup scripts load their settings from `~/.config/restic-backup/nextcloud.env` (`NEXTCLOUD_BACKUP_ENV_FILE`) and refuse the file if group or others can read it. Variables set in the process environment take precedence over the file.
- `backup/volume_backup.sh`: cold backup of named Docker volumes to compressed tar archives, as a safety net for destructive maintenance such as Postgres major upgrades. Refuses to run while a container is using the volume.
- README section "Database migration" documenting the dump → recreate volume → restore procedure (and rollback) for Postgres major-version upgrades.
- Caddyfile: only Nextcloud's entry points (`index.php`, `remote.php`, `public.php`, `cron.php`, `status.php`, `ocs/v1|2.php`, `ocs-provider/`, `core/ajax/update.php`, `updater/`, Collabora proxy) are executed directly; every other `*.php` request is routed through the front controller, as in the upstream nginx config. Previously php-fpm executed any PHP file in the webroot (and leaked PHP fatal errors).
- Caddyfile: request bodies without `Content-Length` (chunked WebDAV uploads from macOS Finder, Cyberduck/Mountain Duck, DAVx5, ...) are buffered in RAM so php-fpm receives a length (nginx `fastcgi_request_buffering on`). Such uploads above 4 KiB previously failed with `411 Length Required`. The buffer size is the new `CADDY_CHUNKED_BODY_BUFFER` variable (`.env.example`: `512MiB`; it is memory per concurrent chunked upload, larger bodies still get 411). The new `CADDY_GOMEMLIMIT` (`.env.example`: `1GiB`) sets Go's soft memory limit for Caddy so the freed buffers are returned to the OS instead of staying resident. **Add both to your `.env`**, the stack refuses to start without them.
- Caddyfile: `/204` and `/index.php/204` (the clients' connectivity check) are answered by Caddy without php-fpm, as in `.htaccess`.
- Caddyfile: existing static assets, fonts and `robots.txt` are excluded from the optional access log (`log_skip`), as in the nginx reference.
- `docker-compose.yml`: publish `443/udp` so the HTTP/3 (QUIC) that Caddy already advertises via `Alt-Svc` is actually reachable.
- Caddyfile: Microsoft WebDAV client (`DavClnt`) requests for `/` are redirected to `/remote.php/webdav/` (rule from `.htaccess` / nginx).
- Caddyfile: `composer.json`, `composer.lock`, `package.json`, `package-lock.json`, `core/shipped.json`, all root dotfiles and the bare internal directories (`/config`, `/lib`, ...) now return 404 (admin manual nginx config, June 2026).

### Changed

- **Breaking:** the backup scripts authenticate to Azure with a service principal (`NEXTCLOUD_AZURE_TENANT_ID`, `NEXTCLOUD_AZURE_CLIENT_ID`, `NEXTCLOUD_AZURE_CLIENT_SECRET`) instead of the storage account key. `NEXTCLOUD_AZURE_ACCOUNT_KEY` is no longer read.
- **Breaking:** `nextcloud_backup_restic.sh` no longer runs `forget` on the Azure repository and `nextcloud_backup_restic_prune.sh` only prunes and checks the local one. Run `nextcloud_backup_restic_admin_azure.sh` from a workstation instead.
- Bumped Nextcloud to 35.0.4 (`NEXTCLOUD_VERSION=35.0.4-fpm` in `.env.example`).
- Upgraded Postgres to 18 (`POSTGRES_VERSION=18-alpine` in `.env.example`). Existing instances must migrate via dump/restore — see the new "Database migration" section in the README.
- Moved the `db` service volume mount from `/var/lib/postgresql/data` to `/var/lib/postgresql`: the Postgres 18+ images declare `VOLUME /var/lib/postgresql` and default `PGDATA` to `/var/lib/postgresql/<major>/docker`, so the old mount path would silently `initdb` into an anonymous volume (docker-library/postgres#1370).

- Split the restic backup exclude list into separate files for the local and Azure targets (`backup/exclude_local.txt`, `backup/exclude_azure.txt`), configured via the new `NEXTCLOUD_RESTIC_EXCLUDE_FILE_LOCAL` and `NEXTCLOUD_RESTIC_EXCLUDE_FILE_AZURE` environment variables, replacing the shared `backup/exclude.txt` and `NEXTCLOUD_RESTIC_EXCLUDE_FILE`.
- Split the restic backup include list into separate files for the local and Azure targets (`backup/include_local.txt`, `backup/include_azure.txt`), configured via the new `NEXTCLOUD_RESTIC_INCLUDE_FILE_LOCAL` and `NEXTCLOUD_RESTIC_INCLUDE_FILE_AZURE` environment variables, replacing the shared `backup/include.txt` and `NEXTCLOUD_RESTIC_INCLUDE_FILE`.
- Caddyfile: static asset caching aligned with `.htaccess`/nginx: `public, max-age=15778463` (~6 months) for the full upstream extension list instead of `max-age=360` for four extensions, `immutable` added for cache-busted `?v=` URLs, fonts (`otf`, `woff`, `woff2`) cached for 7 days.
- Caddyfile: pass `modHeadersAvailable=true` to php-fpm so Nextcloud no longer sends its own copies of the security headers that Caddy sets.
- Caddyfile: removed the legacy `X-Download-Options` and `X-XSS-Protection` headers (dropped upstream; `X-XSS-Protection` is deprecated), and compress `application/wasm`.

### Fixed

- Backup scripts: `nextcloud_backup_restic.sh` and `nextcloud_backup_restic_prune.sh` now send their output to the systemd journal (`logger -t nextcloud-backup` / `nextcloud-prune`) and to `NEXTCLOUD_BACKUP_LOGFILE` themselves, so manual runs reach the journal too. The crontab entries in `backup/README.md` are reduced to the bare script path. **Update your crontab**: with the old `NEXTCLOUD_BACKUP_LOGFILE=/dev/stdout ... | tee | logger` entries, cron runs never reach the log file and every journal line is logged twice.
- Caddy now mounts the `caddy/` directory instead of the single `caddy/Caddyfile` (`./caddy:/etc/caddy:ro`), so `caddy reload` picks up a Caddyfile changed by `git pull`. A single-file bind mount stays pinned to the old inode. Existing deployments need one container recreate: `docker compose up -d --force-recreate caddy`.
- Disabled OPcache JIT in the Nextcloud image to stop php-fpm workers from crashing with SIGSEGV during app install/upgrade on ARM64 hosts such as the Raspberry Pi 5 (upstream PHP aarch64 JIT bug; see nextcloud/docker#2576).
- Fixed the backup script ignoring the built-in default restic repository paths when `NEXTCLOUD_RESTIC_REPO_LOCAL` or `NEXTCLOUD_RESTIC_REPO_AZURE` are unset. The prune script had the same bug for the local repository.
- Caddyfile: `/.well-known/acme-challenge/*` and `/.well-known/pki-validation/*` now return 404 as intended. The `respond ... 404` lines never matched because Caddy evaluates `redir` before `respond`, so these paths were redirected to `/index.php/...`.
- Caddyfile: the font `Cache-Control` header was never applied (`path /core/fonts` matched only that exact path).
- Caddyfile: removed a mangled `encode` match entry (`application/atom+xmlapplication/javascript*`).

[Unreleased]: https://github.com/BWibo/nextcloud-compose/commits/HEAD
