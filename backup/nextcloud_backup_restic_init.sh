#!/usr/bin/env bash

# Initializes the local and the Azure restic repository. The Azure container
# must exist already (the service principal cannot create containers).

SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
. "${SCRIPT_DIR}/nextcloud_backup_load_env.sh" || exit 1

# Local
export RESTIC_PASSWORD="${NEXTCLOUD_RESTIC_PASSWORD}"
export RESTIC_REPOSITORY="${NEXTCLOUD_RESTIC_REPO_LOCAL}"
restic init

# Azure
export AZURE_ACCOUNT_NAME="${NEXTCLOUD_AZURE_ACCOUNT_NAME}"
export AZURE_TENANT_ID="${NEXTCLOUD_AZURE_TENANT_ID}"
export AZURE_CLIENT_ID="${NEXTCLOUD_AZURE_CLIENT_ID}"
export AZURE_CLIENT_SECRET="${NEXTCLOUD_AZURE_CLIENT_SECRET}"
# restic prefers an account key or SAS token over Entra ID if one is set
unset AZURE_ACCOUNT_KEY AZURE_ACCOUNT_SAS
export RESTIC_REPOSITORY="${NEXTCLOUD_RESTIC_REPO_AZURE}"
restic init
