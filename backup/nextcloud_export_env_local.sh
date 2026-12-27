#!/usr/bin/env bash

# Export ENV for restic usage - local. Source this file on the backup host:
#   . ./nextcloud_export_env_local.sh

# ${BASH_SOURCE[0]:-$0}: bash sets BASH_SOURCE, zsh puts the sourced file in $0
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}")")/nextcloud_backup_load_env.sh" || return 1

export RESTIC_REPOSITORY=$NEXTCLOUD_RESTIC_REPO_LOCAL
export RESTIC_PASSWORD=$NEXTCLOUD_RESTIC_PASSWORD
