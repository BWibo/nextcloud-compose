#!/usr/bin/env bash

# Export ENV for restic usage - Azure. Source this file, then use restic:
#   . ./nextcloud_export_env_azure.sh
#   restic snapshots
#
# The settings file (see README "Env") decides who restic authenticates as:
#
# - Backup host: the file holds the client secret of the append-only service
#   principal. restic can list, restore and back up, but not forget or prune.
# - Trusted workstation: the file holds no secret. restic authenticates as you
#   (`az login`) and can do everything. For forget and prune, prefer
#   nextcloud_backup_restic_admin_azure.sh: it checks for tampering first and
#   purges the blob versions that prune leaves behind.

# ${BASH_SOURCE[0]:-$0}: bash sets BASH_SOURCE, zsh puts the sourced file in $0
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]:-$0}")")/nextcloud_backup_load_env.sh" || return 1

if [ -z "${NEXTCLOUD_RESTIC_REPO_AZURE:-}" ] || [ -z "${NEXTCLOUD_AZURE_ACCOUNT_NAME:-}" ]; then
  echo "ERROR: NEXTCLOUD_RESTIC_REPO_AZURE and NEXTCLOUD_AZURE_ACCOUNT_NAME must be set" >&2
  return 1
fi

export RESTIC_REPOSITORY=$NEXTCLOUD_RESTIC_REPO_AZURE
export AZURE_ACCOUNT_NAME=$NEXTCLOUD_AZURE_ACCOUNT_NAME
# restic prefers an account key or SAS token over Entra ID if one is set
unset AZURE_ACCOUNT_KEY AZURE_ACCOUNT_SAS

if [ -n "${NEXTCLOUD_AZURE_CLIENT_SECRET:-}" ]; then
  export AZURE_TENANT_ID=$NEXTCLOUD_AZURE_TENANT_ID
  export AZURE_CLIENT_ID=$NEXTCLOUD_AZURE_CLIENT_ID
  export AZURE_CLIENT_SECRET=$NEXTCLOUD_AZURE_CLIENT_SECRET
  unset AZURE_FORCE_CLI_CREDENTIAL
  echo "restic: $RESTIC_REPOSITORY as service principal (append-only)" >&2
else
  _backup_az_user="$(az account show --query user.name --output tsv 2> /dev/null)"
  if [ -z "$_backup_az_user" ]; then
    echo "ERROR: no client secret in the settings file and not logged in to Azure." \
      "Run: az login" >&2
    unset _backup_az_user
    return 1
  fi
  unset AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET
  export AZURE_FORCE_CLI_CREDENTIAL=true
  echo "restic: $RESTIC_REPOSITORY as $_backup_az_user (az login)" >&2
  unset _backup_az_user
fi

# Without a password in the settings file restic asks for it, unless
# RESTIC_PASSWORD_FILE or RESTIC_PASSWORD_COMMAND is set
if [ -n "${NEXTCLOUD_RESTIC_PASSWORD:-}" ]; then
  export RESTIC_PASSWORD=$NEXTCLOUD_RESTIC_PASSWORD
fi
