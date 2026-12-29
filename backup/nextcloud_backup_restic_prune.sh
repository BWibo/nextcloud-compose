#!/usr/bin/env bash

# Prunes and checks the LOCAL restic repository.
#
# The Azure repository is pruned from a trusted workstation with
# nextcloud_backup_restic_admin_azure.sh: this host has no delete permission
# there (see README "Ransomware-resistant Azure setup").

# config ----------------------------------------------------------------------
# Settings and secrets file (see README "Env")
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
. "${SCRIPT_DIR}/nextcloud_backup_load_env.sh" || exit 1

# General settings
LOGFILE="${NEXTCLOUD_BACKUP_LOGFILE:-/home/me/nextcloud-backup-restic.log}"

# Restic setings
export RESTIC_PASSWORD="${NEXTCLOUD_RESTIC_PASSWORD:-changeMe}"
RESTIC_REPOSITORY_LOCAL="${NEXTCLOUD_RESTIC_REPO_LOCAL:-/media/myhdd/restic/nextcloud}"
RESTIC_PRUNE_ARGS="${NEXTCLOUD_RESTIC_PRUNE_ARGS:-}"

# script ----------------------------------------------------------------------
# Mirror all output to the systemd journal (the tag feeds the backup_alerts Loki
# rules in the home-monitoring-stack repo) while keeping the local logfile. Lives
# in the script, not the crontab, so manual runs are collected too. LOGFILE must
# be a real file: with /dev/stdout tee writes into the logger pipe and the
# logfile stays empty.
exec > >(tee -a "${LOGFILE}" | logger -t nextcloud-prune) 2>&1
LOGFILE=/dev/stdout

ERR=0
printf "\n\n" >> ${LOGFILE}
echo "-- Nextcloud restic prune" `date --utc +%FT%TZ` "-----------------------------" \
  >> ${LOGFILE}
printf "\n\n" >> ${LOGFILE}

printf "\nPruning repo - local...\n" >> ${LOGFILE}
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY_LOCAL}"
echo "$RESTIC_PRUNE_ARGS" | xargs \
restic prune >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "prune restic snapshots - local " $errtmp >> ${LOGFILE}
printf "\nPruning repo - local...done!\n" >> ${LOGFILE}

printf "\nChecking repo - local...\n" >> ${LOGFILE}
restic check >> ${LOGFILE} 2>&1

errtmp=$?
ERR=$(($ERR + $errtmp))
echo "check restic repo - local" $errtmp >> ${LOGFILE}
printf "\nChecking repo - local...done!\n" >> ${LOGFILE}

printf "\n\n" >> ${LOGFILE}
echo "Total ERR" $ERR >> ${LOGFILE}
echo "-- Nextcloud restic prune" `date --utc +%FT%TZ` "done!-----------------------------" \
  >> ${LOGFILE}
printf "\n\n" >> ${LOGFILE}
