#!/usr/bin/env bash

# Administrative run for the Azure restic repository:
#   tamper check -> check -> forget + prune -> check -> purge old blob versions
#
# Run it from a trusted workstation, NEVER from the backup host: the backup
# host authenticates as a service principal that cannot delete, so that a
# compromised host cannot destroy the repository. This script authenticates as
# you (`az login`, role "Storage Blob Data Owner" on the container), no delete
# credential is stored anywhere. See README "Ransomware-resistant Azure setup".
#
# Usage: nextcloud_backup_restic_admin_azure.sh [--dry-run]
#
# Requires: restic, az (logged in), jq.
#
# Settings (process environment or the settings file, see README "Env"):
#   NEXTCLOUD_AZURE_ACCOUNT_NAME     storage account
#   NEXTCLOUD_RESTIC_REPO_AZURE      azure:<container>:/<path>
#   NEXTCLOUD_RESTIC_FORGET_POLICY   e.g. "--keep-within-daily 56d ..."
#   NEXTCLOUD_RESTIC_ARGS            optional extra args for forget, as on the
#                                    backup host (e.g. "--group-by host")
#   NEXTCLOUD_AZURE_ENDPOINT_SUFFIX  optional, default core.windows.net
# The restic password is prompted for unless RESTIC_PASSWORD,
# RESTIC_PASSWORD_FILE or RESTIC_PASSWORD_COMMAND is set.

set -euo pipefail

# Blob REST API version used to delete blob versions (needs >= 2019-12-12)
readonly STORAGE_API_VERSION="2021-08-06"
# Tolerated clock difference before a snapshot counts as "from the future"
readonly FUTURE_TOLERANCE_SECONDS=300

# jq: a listing entry is the live blob if Azure marks it as the current version,
# or if it has no version id at all. The latter is a blob written before
# versioning was enabled and untouched since: Azure lists it with versionId and
# isCurrentVersion both null. Everything else is an old version.
readonly JQ_LIVE='def live: .current == true or .versionId == null;'

die() {
  echo "ERROR: $*" >&2
  exit 1
}

info() {
  printf '\n== %s\n' "$*"
}

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == [yY] ]]
}

load_settings() {
  local script_dir
  script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
  # shellcheck source=nextcloud_backup_load_env.sh
  . "${script_dir}/nextcloud_backup_load_env.sh" || die "cannot load the settings file"

  : "${NEXTCLOUD_AZURE_ACCOUNT_NAME:?NEXTCLOUD_AZURE_ACCOUNT_NAME not set}"
  : "${NEXTCLOUD_RESTIC_REPO_AZURE:?NEXTCLOUD_RESTIC_REPO_AZURE not set}"
  : "${NEXTCLOUD_RESTIC_FORGET_POLICY:?NEXTCLOUD_RESTIC_FORGET_POLICY not set}"

  [[ "$NEXTCLOUD_RESTIC_REPO_AZURE" =~ ^azure:([^:]+):/*(.*)$ ]] \
    || die "NEXTCLOUD_RESTIC_REPO_AZURE must look like azure:<container>:/<path>"

  CONTAINER="${BASH_REMATCH[1]}"
  local repo_path="${BASH_REMATCH[2]%/}"
  # Blob name prefix of the repository, empty if it sits at the container root
  REPO_PREFIX="${repo_path:+${repo_path}/}"
  ENDPOINT_SUFFIX="${NEXTCLOUD_AZURE_ENDPOINT_SUFFIX:-core.windows.net}"
  read -r -a FORGET_POLICY <<< "$NEXTCLOUD_RESTIC_FORGET_POLICY"
  # Same extra args as the backup host passes to forget, so that snapshots are
  # grouped (--group-by) the same way here
  read -r -a FORGET_ARGS <<< "${NEXTCLOUD_RESTIC_ARGS:-}"
}

setup_auth() {
  local tool
  for tool in restic az jq; do
    command -v "$tool" > /dev/null || die "$tool is not installed"
  done
  az account show --output none 2> /dev/null || die "not logged in to Azure, run: az login"

  # Authenticate restic and az as the logged-in user, never with stored keys
  unset AZURE_ACCOUNT_KEY AZURE_ACCOUNT_SAS AZURE_CLIENT_SECRET
  unset AZURE_STORAGE_KEY AZURE_STORAGE_SAS_TOKEN AZURE_STORAGE_CONNECTION_STRING
  export AZURE_FORCE_CLI_CREDENTIAL=true
  export AZURE_ACCOUNT_NAME="$NEXTCLOUD_AZURE_ACCOUNT_NAME"
  export AZURE_ENDPOINT_SUFFIX="$ENDPOINT_SUFFIX"
  export RESTIC_REPOSITORY="$NEXTCLOUD_RESTIC_REPO_AZURE"

  if [[ -z "${RESTIC_PASSWORD:-}${RESTIC_PASSWORD_FILE:-}${RESTIC_PASSWORD_COMMAND:-}" ]]; then
    read -r -s -p "restic repository password: " RESTIC_PASSWORD
    echo
    export RESTIC_PASSWORD
  fi
}

# Writes one JSON object per blob version of the repository to file $1
list_versions() {
  az storage blob list \
    --auth-mode login \
    --account-name "$AZURE_ACCOUNT_NAME" \
    --container-name "$CONTAINER" \
    --prefix "$REPO_PREFIX" \
    --include v \
    --num-results '*' \
    --query '[].{name: name, versionId: versionId, current: isCurrentVersion, size: properties.contentLength, md5: properties.contentSettings.contentMd5}' \
    --output json > "$1"

  # Without versioning nothing below would be able to detect an overwrite
  jq -e 'length == 0 or any(.[]; .versionId != null)' "$1" > /dev/null \
    || echo "WARNING: no blob has a version id. Either nothing was changed since" \
      "versioning was enabled, or blob versioning is off on the storage account." >&2
}

# Prints the versions of every blob that was overwritten with different
# content. restic never overwrites a file, so each hit is tampering (or a
# damaged upload) until proven otherwise. Lock files are exempt, and so are
# re-uploads of identical content (same size and MD5).
overwritten_blobs() {
  jq -r --arg locks "${REPO_PREFIX}locks/" "$JQ_LIVE"'
    group_by(.name)
    | map(select(.[0].name | startswith($locks) | not))
    | map(select(length > 1 and any(.[]; live)))
    | map(select(any(.[]; .md5 == null) or (map([.size, .md5]) | unique | length > 1)))
    | .[][]
    | [.name, (.versionId // "-"), (if live then "current" else "previous" end), .size]
    | @tsv
  ' "$1"
}

assert_not_tampered() {
  local listing="$1" hits
  list_versions "$listing"
  hits="$(overwritten_blobs "$listing")"

  if [[ -n "$hits" ]]; then
    printf '%s\n' "name	version	state	size" "$hits" >&2
    die "the blobs above were OVERWRITTEN, which restic never does." \
      "Nothing was changed. See README \"Recovering from an attack\"."
  fi
  echo "No overwritten blobs among $(jq 'map(.name) | unique | length' "$listing") blobs."
}

assert_no_future_snapshots() {
  local now time
  now="$(date +%s)"

  # A snapshot dated in the future makes the --keep-within policies drop the
  # real snapshots (restic docs, "Security considerations in append-only mode")
  while read -r time; do
    if (( $(date -d "$time" +%s) > now + FUTURE_TOLERANCE_SECONDS )); then
      die "a snapshot is dated in the future ($time). Inspect it before running forget."
    fi
  done < <(restic snapshots --json | jq -r '.[].time')
}

# Counts the old versions in listing $1
count_old_versions() {
  jq "$JQ_LIVE"'map(select(live | not)) | length' "$1"
}

delete_version() {
  local name="$1" version_id="$2"
  # Without a version id the request would delete the live blob
  [[ -n "$version_id" && "$version_id" != null ]] \
    || die "refusing to delete $name without a version id"
  az rest --method delete --only-show-errors --output none \
    --resource "https://storage.azure.com/" \
    --headers "x-ms-version=${STORAGE_API_VERSION}" \
    --url "https://${AZURE_ACCOUNT_NAME}.blob.${ENDPOINT_SUFFIX}/${CONTAINER}/${name}?versionid=${version_id}"
}

# Deletes every non-current blob version: files removed by prune and old lock
# files. Runs only after the tamper check passed on a fresh listing.
purge_old_versions() {
  local listing="$1" total count=0 name version_id
  assert_not_tampered "$listing"

  total="$(count_old_versions "$listing")"
  if (( total == 0 )); then
    echo "No old blob versions to purge."
    return
  fi

  local size
  size="$(jq "$JQ_LIVE"'map(select(live | not) | .size) | add // 0' "$listing" | numfmt --to=iec)"
  confirm "Purge $total old blob versions ($size)? They stay recoverable for the soft delete period." \
    || { echo "Skipped."; return; }

  while IFS=$'\t' read -r name version_id; do
    delete_version "$name" "$version_id"
    count=$((count + 1))
    if (( count % 25 == 0 )); then
      echo "  $count / $total"
    fi
  done < <(jq -r "$JQ_LIVE"'.[] | select(live | not) | [.name, .versionId] | @tsv' "$listing")
  echo "Purged $count blob versions."
}

main() {
  local dry_run=false
  case "${1:-}" in
    "") ;;
    --dry-run) dry_run=true ;;
    *) die "usage: $(basename "$0") [--dry-run]" ;;
  esac

  load_settings
  setup_auth

  # Global: the EXIT trap runs after main's locals are gone
  WORKDIR="$(mktemp -d)"
  trap 'rm -rf "$WORKDIR"' EXIT
  local listing="${WORKDIR}/versions.json"

  info "Tamper check (blob versions)"
  assert_not_tampered "$listing"

  info "Snapshots: check for unexpected hosts, paths and timestamps"
  restic unlock
  restic snapshots --compact
  assert_no_future_snapshots

  info "restic check"
  restic check

  if "$dry_run"; then
    info "restic forget (dry run, nothing is removed)"
    restic forget "${FORGET_POLICY[@]}" ${FORGET_ARGS[@]+"${FORGET_ARGS[@]}"} --dry-run
    echo "Dry run: skipped prune and the purge of" \
      "$(count_old_versions "$listing") old blob versions."
    return
  fi

  confirm "Snapshots look right: run forget + prune?" || die "aborted, nothing was changed"

  info "restic forget + prune"
  restic forget "${FORGET_POLICY[@]}" ${FORGET_ARGS[@]+"${FORGET_ARGS[@]}"} --prune

  info "restic check"
  restic check

  info "Purge old blob versions"
  purge_old_versions "$listing"
}

main "$@"
