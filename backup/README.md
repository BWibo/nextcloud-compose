# Backup Nextcloud with Restic

* Backup to a local HDD
* Backup to Azure Blob storage, set up so that a compromised backup host cannot destroy it

## Threat model

Whatever the backup job can do, an attacker on the backup host can do too. Hiding the
credential better does not help; limiting what it can do does:

| Layer | Measure | Effect |
|---|---|---|
| Azure data protection | Blob versioning (required), blob and container soft delete | Overwriting a blob keeps the old content as a previous version |
| Backup host identity | Service principal with the custom role [`Restic Append-Only Writer`](azure/restic-append-only-role.json), assigned with a condition | Can read and write blobs, can delete nothing but restic's lock files |
| Admin identity | You, `az login`, `Storage Blob Data Owner` | `forget`/`prune` run from a trusted workstation; no delete credential is stored anywhere |
| Storage account | Shared key access disabled | Account keys and SAS tokens no longer work |

Write access always includes overwriting (Azure has no create-only permission), so
versioning is what protects the data. The service principal cannot delete versions.

What this does **not** protect:

* The local HDD repository: an attacker on the host can delete it. Azure is the protected copy.
* Confidentiality: the restic password has to be on the host, so an attacker can read the
  Azure repository.
* Nuisance: an attacker can add junk snapshots (storage cost) or move blobs to another access
  tier. Neither destroys data. A budget alert on the subscription is a good idea.

## Cold volume backup (volume_backup.sh)

`volume_backup.sh` tars named Docker volumes to compressed archives. It is a
one-shot safety net for destructive maintenance — e.g. before recreating
`nextcloud_db_data` for a Postgres major upgrade (see "Database migration" in
the top-level README) — not a replacement for the restic backups.

The script refuses to back up a volume that is used by a running container
(a hot tar of a live Postgres data dir is inconsistent), so stop the stack
first with `docker compose down`.

```bash
# Default: backs up nextcloud_db_data to $NEXTCLOUD_VOLUME_BACKUP_DIR
NEXTCLOUD_VOLUME_BACKUP_DIR=/media/myhdd/volume-backups ./volume_backup.sh

# Or name the volumes explicitly
./volume_backup.sh nextcloud_db_data nextcloud_caddy_data
```

Restore into a fresh volume:

```bash
docker volume create <volume>
docker run --rm -v <volume>:/target -v /media/myhdd/volume-backups:/backup \
  alpine tar -xzf /backup/<archive>.tar.gz -C /target
```

## Backup every night at 05:00

Add this to `crontab -e` of a user that may use Docker. The job logs to the systemd journal
via `logger` (collected by the observability stack, which alerts on failed/missing runs) and
keeps the local log file via `tee`; `LOGFILE=/dev/stdout` redirects the script's internal `>>`
appends into the pipe:

```text
0 5 * * * NEXTCLOUD_BACKUP_LOGFILE=/dev/stdout /home/<user>/nextcloud/backup/nextcloud_backup_restic.sh 2>&1 | tee -a /home/<user>/nextcloud-backup-restic.log | logger -t nextcloud-backup
0 3 1 * * NEXTCLOUD_BACKUP_LOGFILE=/dev/stdout /home/<user>/nextcloud/backup/nextcloud_backup_restic_prune.sh 2>&1 | tee -a /home/<user>/nextcloud-backup-restic.log | logger -t nextcloud-prune
```

The `logger -t` tags (`nextcloud-backup`, `nextcloud-prune`) are matched by the
`backup_alerts` Loki rules in the home-monitoring-stack repo — keep them in sync.

The nightly job backs up to both repositories and runs `forget` on the local one. The
monthly job prunes and checks the **local** repository only. The Azure repository is
maintained with the [monthly admin run](#monthly-admin-run-azure).

## Env

The scripts load their settings from `~/.config/restic-backup/nextcloud.env` (override the
path with `NEXTCLOUD_BACKUP_ENV_FILE`). The file holds secrets, so the scripts refuse it
unless only the owner can read it. Do not put these values into `/etc/environment`, which
every user and process on the host can read.

A variable that is already set in the process environment wins over the file. That is what
lets the crontab lines above redirect the log with `NEXTCLOUD_BACKUP_LOGFILE=/dev/stdout`.

```bash
mkdir -p ~/.config/restic-backup
touch ~/.config/restic-backup/nextcloud.env
chmod 600 ~/.config/restic-backup/nextcloud.env
```

```shell
###############################################################################
# Nextcloud restic backup settings
###############################################################################

# General settings
NEXTCLOUD_BACKUP_LOGFILE="/home/me/nextcloud-backup-restic.log"
NEXTCLOUD_BACKUPDIR_TEMP="/tmp/nextcloud_backup/db"

# Restic settings
NEXTCLOUD_RESTIC_INCLUDE_FILE_LOCAL="/nextcloud/backup/include_local.txt"
NEXTCLOUD_RESTIC_INCLUDE_FILE_AZURE="/nextcloud/backup/include_azure.txt"
NEXTCLOUD_RESTIC_EXCLUDE_FILE_LOCAL="/nextcloud/backup/exclude_local.txt"
NEXTCLOUD_RESTIC_EXCLUDE_FILE_AZURE="/nextcloud/backup/exclude_azure.txt"
NEXTCLOUD_RESTIC_PASSWORD="changeMe"
NEXTCLOUD_RESTIC_FORGET_POLICY="--keep-within-daily 56d --keep-within-weekly 6m --keep-within-monthly 1y --keep-within-yearly 5y"
NEXTCLOUD_RESTIC_REPO_LOCAL="/media/intenso/restic/nextcloud"
NEXTCLOUD_RESTIC_REPO_AZURE="azure:restic:/nextcloud"
# Additional args for backup and forget command
# NEXTCLOUD_RESTIC_ARGS="-vv --dry-run"

# Additional args for restic prune command
# NEXTCLOUD_RESTIC_PRUNE_ARGS="-v"

# Azure storage account and the append-only service principal
NEXTCLOUD_AZURE_ACCOUNT_NAME="accountname"
NEXTCLOUD_AZURE_TENANT_ID="00000000-0000-0000-0000-000000000000"
NEXTCLOUD_AZURE_CLIENT_ID="00000000-0000-0000-0000-000000000000"
NEXTCLOUD_AZURE_CLIENT_SECRET="changeMe"

# Nextcloud database credentials
NEXTCLOUD_DB_HOST=db
NEXTCLOUD_DB_NAME=nextcloud
NEXTCLOUD_DB_USER=nextcloud
NEXTCLOUD_DB_PASSWORD=changeMe
```

Keep the `--keep-within-*` form for the forget policy. restic recommends it for append-only
repositories: count-based policies (`--keep-last`, `--keep-daily`) can be tricked into
dropping the real snapshots by an attacker who adds fake ones.

The workstation that does the admin run needs the same file with only
`NEXTCLOUD_AZURE_ACCOUNT_NAME`, `NEXTCLOUD_RESTIC_REPO_AZURE`,
`NEXTCLOUD_RESTIC_FORGET_POLICY` and, if the backup host sets it,
`NEXTCLOUD_RESTIC_ARGS`. No secret belongs there. The admin run passes
`NEXTCLOUD_RESTIC_ARGS` to `forget` as the backup host does, so an option such as
`--group-by host` (one retention series across path changes) must be the same on both.

### Using restic by hand

Source one of the export files, then call `restic` as usual:

```bash
. ./nextcloud_export_env_azure.sh   # or nextcloud_export_env_local.sh on the backup host
restic snapshots
```

`nextcloud_export_env_azure.sh` reads the settings file and prints who restic authenticates as:

- with `NEXTCLOUD_AZURE_CLIENT_SECRET` in the file (backup host): the append-only service
  principal. Listing, restoring and backing up work, `forget` and `prune` do not;
- without it (workstation): you, through `az login`, with full rights. restic asks for the
  repository password, unless `RESTIC_PASSWORD_FILE` or `RESTIC_PASSWORD_COMMAND` is set.
  For `forget` and `prune` prefer the [monthly admin run](#monthly-admin-run-azure): it checks for
  tampering first and purges the blob versions that `prune` leaves behind.

## Ransomware-resistant Azure setup

One-time setup, run from a trusted workstation with the Azure CLI, logged in as an owner of
the storage account. Entra ID Free is enough: Azure custom roles and role assignment
conditions need no premium license.

```bash
SUB="$(az account show --query id -o tsv)"
RG="<resource-group>"
SA="<storage-account>"
CONTAINER="<container>"        # azure:<container>:/<repo-path>
REPO_PATH="<repo-path>"        # without leading or trailing slash
SCOPE="/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Storage/storageAccounts/$SA/blobServices/default/containers/$CONTAINER"
```

### 1. Data protection

Harmless for a running setup, so do it first.

```bash
az storage account blob-service-properties update --account-name "$SA" -g "$RG" \
  --enable-versioning true \
  --enable-delete-retention true --delete-retention-days 30 \
  --enable-container-delete-retention true --container-delete-retention-days 30

# allowPermanentDelete must be false
az storage account blob-service-properties show --account-name "$SA" -g "$RG" \
  --query "{versioning:isVersioningEnabled, softDelete:deleteRetentionPolicy}"
```

Do **not** add a lifecycle rule that deletes old versions. Its age counts from the creation
of the version, not from the overwrite, so an overwritten old pack file would be deleted
right away. The admin run purges versions instead.

Versioning and soft delete have no base fee. You pay for the extra data: what `prune`
removes stays billed for the soft delete period.

### 2. Custom role

```bash
sed -e "s|<subscription-id>|$SUB|" -e "s|<resource-group>|$RG|" \
  azure/restic-append-only-role.json > /tmp/restic-role.json
az role definition create --role-definition @/tmp/restic-role.json
```

### 3. Service principal for the backup host

```bash
# Prints appId (client id), password (client secret) and tenant: they go into the env file
az ad sp create-for-rbac --name "restic-backup-<host>" --years 1
APP_ID="<appId from the output>"
```

The secret expires after a year and the Azure backups fail from then on. Set a reminder
and renew it with `az ad app credential reset --id "$APP_ID" --years 1`.

### 4. Role assignment with condition

The condition is what makes the role append-only: `delete` is granted only below
`<repo-path>/locks/`. Never assign the role without it.

```bash
az role assignment create \
  --assignee-object-id "$(az ad sp show --id "$APP_ID" --query id -o tsv)" \
  --assignee-principal-type ServicePrincipal \
  --role "Restic Append-Only Writer" \
  --scope "$SCOPE" \
  --condition-version "2.0" \
  --condition "((!(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete'})) OR (@Resource[Microsoft.Storage/storageAccounts/blobServices/containers/blobs:path] StringLike '$REPO_PATH/locks/*'))"
```

For several repositories in one container, add one more
`OR (@Resource[...blobs:path] StringLike '<other-repo-path>/locks/*')` per repository
inside the outer parentheses.

### 5. Admin access for yourself

```bash
az role assignment create \
  --assignee-object-id "$(az ad signed-in-user show --query id -o tsv)" \
  --assignee-principal-type User \
  --role "Storage Blob Data Owner" --scope "$SCOPE"
```

Role assignments take a minute or two to become effective.

### 6. Verify, then lock out the account keys

Put the service principal into the env file on the backup host, run the backup once and
check that the new snapshot shows up in the admin run. On the backup host,
`restic forget --prune` must now fail with `AuthorizationPermissionMismatch`.

Only then:

```bash
# The old keys were on the backup host: rotate both, then turn shared key access off
az storage account keys renew -g "$RG" -n "$SA" --key key1
az storage account keys renew -g "$RG" -n "$SA" --key key2
az storage account update -g "$RG" -n "$SA" --allow-shared-key-access false

# Protect the account itself against deletion
az lock create --name restic-no-delete --lock-type CanNotDelete \
  -g "$RG" --resource-name "$SA" --resource-type Microsoft.Storage/storageAccounts
```

## Monthly admin run (Azure)

On the workstation (needs `restic`, `az`, `jq`):

```bash
az login
./nextcloud_backup_restic_admin_azure.sh --dry-run   # shows what forget would remove
./nextcloud_backup_restic_admin_azure.sh
```

The script authenticates as you (`AZURE_FORCE_CLI_CREDENTIAL`) and asks for the restic
password. It then

1. checks for **overwritten blobs**: a blob with a current version and a previous version of
   different content. restic never overwrites a file, so this is tampering. The script lists
   the blobs and stops without changing anything. Versions are compared by size and MD5.
   Where Azure has no MD5 for a blob, the script downloads the current version and compares
   its SHA-256 with the file name, which restic derives from the content (`config`, the
   one file without such a name, is compared with its oldest version). That is the case
   after blobs were restored from old versions;
2. shows the snapshots (look for unexpected hosts, paths and times), refuses snapshots dated
   in the future and runs `restic check`;
3. runs `restic forget <policy> --prune` and `restic check`, after you confirmed;
4. purges the old blob versions (files removed by `prune`, old lock files), after you
   confirmed. They stay recoverable for the soft delete period. Blobs written before
   versioning was enabled have no version id in Azure's listing; they are live files and
   are never touched.

Skipping a month is safe: the repository only grows until the next run.

## Recovering from an attack

Signs: the admin run reports overwritten blobs, or `restic check --read-data` fails.
Nothing is lost as long as the previous versions exist. Do not run `forget`, `prune` or a
version purge until the repository is repaired.

1. Lock the attacker out: delete the service principal's secret
   (`az ad app credential delete`) or its role assignment.
2. For each overwritten blob, make the last good version current again. In the portal:
   blob → *Versions* → *Make current version*. With the CLI:

   ```bash
   az storage blob copy start --auth-mode login --account-name "$SA" \
     --destination-container "$CONTAINER" --destination-blob "<blob-name>" \
     --source-uri "https://$SA.blob.core.windows.net/$CONTAINER/<blob-name>?versionId=<good-version-id>"
   ```

3. Delete the attacker's versions of those blobs (portal, or the `az rest` call in
   `delete_version` of the admin script). The admin run stops reporting a blob once only
   versions of identical content are left.
4. Run `restic check --read-data`, then restore.

For an attack that overwrote thousands of blobs, enable
[point-in-time restore](https://learn.microsoft.com/azure/storage/blobs/point-in-time-restore-overview)
on the storage account beforehand; it rolls a whole container back in one operation, within
its retention window. It is not part of this setup.
