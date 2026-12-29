#!/usr/bin/env bash

# config ----------------------------------------------------------------------
# Settings and secrets file (see README "Env")
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
. "${SCRIPT_DIR}/nextcloud_backup_load_env.sh" || exit 1

# General settings
LOGFILE="${NEXTCLOUD_BACKUP_LOGFILE:-/home/me/nextcloud-backup-restic.log}"
BACKUPDIR_DB_TEMP="${NEXTCLOUD_BACKUPDIR_TEMP:-/tmp/nextcloud/backup}"

# Restic setings
INCLUDE_FILE_LOCAL="${NEXTCLOUD_RESTIC_INCLUDE_FILE_LOCAL:-/nextcloud/backup/include_local.txt}"
INCLUDE_FILE_AZURE="${NEXTCLOUD_RESTIC_INCLUDE_FILE_AZURE:-/nextcloud/backup/include_azure.txt}"
EXCLUDE_FILE_LOCAL="${NEXTCLOUD_RESTIC_EXCLUDE_FILE_LOCAL:-/nextcloud/backup/exclude_local.txt}"
EXCLUDE_FILE_AZURE="${NEXTCLOUD_RESTIC_EXCLUDE_FILE_AZURE:-/nextcloud/backup/exclude_azure.txt}"
export RESTIC_PASSWORD="${NEXTCLOUD_RESTIC_PASSWORD:-changeMe}"
FORGET_POLICY="${NEXTCLOUD_RESTIC_FORGET_POLICY:---keep-within-daily 7d --keep-within-weekly 6m}"
RESTIC_REPOSITORY_LOCAL="${NEXTCLOUD_RESTIC_REPO_LOCAL:-/media/myhdd/restic/nextcloud}"
RESTIC_REPOSITORY_AZURE="${NEXTCLOUD_RESTIC_REPO_AZURE:-azure:restic:/nextcloud}"
RESTIC_ARGS="${NEXTCLOUD_RESTIC_ARGS:-}"

# Azure Storage Account and the service principal restic authenticates as.
# The service principal can add data but delete nothing except restic's lock
# files, so this host cannot destroy the Azure repository (see README
# "Ransomware-resistant Azure setup"). forget/prune for Azure therefore run
# from a trusted workstation: nextcloud_backup_restic_admin_azure.sh
export AZURE_ACCOUNT_NAME="${NEXTCLOUD_AZURE_ACCOUNT_NAME:-accountname}"
export AZURE_TENANT_ID="${NEXTCLOUD_AZURE_TENANT_ID:-}"
export AZURE_CLIENT_ID="${NEXTCLOUD_AZURE_CLIENT_ID:-}"
export AZURE_CLIENT_SECRET="${NEXTCLOUD_AZURE_CLIENT_SECRET:-}"
# restic prefers an account key or SAS token over Entra ID if one is set
unset AZURE_ACCOUNT_KEY AZURE_ACCOUNT_SAS

# Nextcloud database
DB_HOST="${NEXTCLOUD_DB_HOST:-db}"
DB_NAME="${NEXTCLOUD_DB_NAME:-nextcloud}"
DB_USER="${NEXTCLOUD_DB_USER:-nextcloud}"
DB_PASSWORD="${NEXTCLOUD_DB_PASSWORD:-changeMe}"

# script ----------------------------------------------------------------------
# Mirror all output to the systemd journal (the tag feeds the backup_alerts Loki
# rules in the home-monitoring-stack repo) while keeping the local logfile. Lives
# in the script, not the crontab, so manual runs are collected too. LOGFILE must
# be a real file: with /dev/stdout tee writes into the logger pipe and the
# logfile stays empty.
exec > >(tee -a "${LOGFILE}" | logger -t nextcloud-backup) 2>&1
LOGFILE=/dev/stdout

ERR=0
printf "\n\n" >> ${LOGFILE}
echo "-- Nextcloud backup" `date --utc +%FT%TZ` "-----------------------------" >> ${LOGFILE}
printf "\n\n" >> ${LOGFILE}

# Enable maintenance mode
printf "Enable maintenance mode...\n" >> ${LOGFILE}
docker exec -i --user 33 nextcloud-app-1 ./occ maintenance:mode --on >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "nextcloud enable maintenance mode" $errtmp >> ${LOGFILE} 2>&1
printf "\nEnable maintenance mode...done!\n" >> ${LOGFILE}

# Dump database
printf "\nCleanup temp folders...\n" >> ${LOGFILE}
rm -r -f "$BACKUPDIR_DB_TEMP" >> ${LOGFILE} 2>&1
mkdir -p -v "$BACKUPDIR_DB_TEMP" >> ${LOGFILE} 2>&1
printf "\nCleanup temp folders...done\n" >> ${LOGFILE}

printf "\nCreate DB dump...\n" >> ${LOGFILE}
# -F d: directory format (parallel-dump friendly, one file per table)
# -Z 0: no compression, keeps output byte-stable for restic's dedup
# -j 4: 4 parallel dump workers
# -f /data/: output directory for the dump

docker run -i --rm --name pgdump \
    -v "$BACKUPDIR_DB_TEMP":/data \
    --entrypoint pg_dump \
    --network nextcloud_net \
    -e PGPASSWORD="$DB_PASSWORD" \
  postgres:18-alpine -v \
    -h "$DB_HOST" -U "$DB_USER" \
    -d "$DB_NAME" -F d -Z 0 -j 4 -f /data/ \
    >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "dump nextcloud db" $errtmp >> ${LOGFILE}
printf "\nCreate DB dump...done!\n" >> ${LOGFILE}

# Create testic snapshot - local
# Local restic repo
printf "\nCreate Restic snapshot - local...\n" >> ${LOGFILE}
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY_LOCAL}"
echo "$RESTIC_ARGS" | xargs \
restic backup --no-scan \
  --files-from "${INCLUDE_FILE_LOCAL}" \
  --iexclude-file "${EXCLUDE_FILE_LOCAL}" >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "create restic snapshot - local" $errtmp >> ${LOGFILE}
printf "\nCreate Restic snapshot - local...done!\n" >> ${LOGFILE}

# Create restic snapshot - Azure
printf "\nCreate Restic snapshot - Azure...\n" >> ${LOGFILE}
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY_AZURE}"
echo "$RESTIC_ARGS" | xargs \
restic backup --no-scan \
  --files-from "${INCLUDE_FILE_AZURE}" \
  --iexclude-file "${EXCLUDE_FILE_AZURE}" >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "create restic snapshot - Azure" $errtmp >> ${LOGFILE}
printf "\nCreate Restic snapshot - Azure...done!\n" >> ${LOGFILE}

# Disable maintenance mode
printf "\nDisable maintenance mode...\n" >> ${LOGFILE}
docker exec -i --user 33 nextcloud-app-1 ./occ maintenance:mode --off >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "nextcloud disable maintenance mode" $errtmp >> ${LOGFILE}
printf "\nDisable maintenance mode...done!\n" >> ${LOGFILE}

# Remove tmp db Backup
printf "\nCleanup temp dir...\n" >> ${LOGFILE}
rm -r -f "$BACKUPDIR_DB_TEMP"

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "cleanup backup dir" $errtmp >> ${LOGFILE}
printf "\nCleanup temp dir...done!\n" >> ${LOGFILE}

# Cleanup restic repos
# local only: this host has no delete permission on the Azure repository
printf "\nForget no longer needed Restic snapshots - local...\n" >> ${LOGFILE}
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY_LOCAL}"
echo "$FORGET_POLICY" "$RESTIC_ARGS"  | xargs \
restic forget >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "cleanup restic snapshots - local" $errtmp >> ${LOGFILE}
printf "\nForget no longer needed Restic snapshots - local...done!\n" >> ${LOGFILE}

printf "\n\n" >> ${LOGFILE}
echo "Total ERR" $ERR >> ${LOGFILE}
echo "-- Nextcloud backup" `date --utc +%FT%TZ` "done!------------------------" >> ${LOGFILE}
printf "\n\n" >> ${LOGFILE}
