#!/usr/bin/env bash

# Sourced by the backup scripts. Loads the settings file that holds the backup
# settings and secrets, if it exists, and exports everything in it.
#
# NEXTCLOUD_BACKUP_ENV_FILE  path of the settings file
#                            (default: ~/.config/restic-backup/nextcloud.env)
#
# The file holds secrets, so it is refused if group or others can read it.
# Without a file the scripts fall back to the process environment. Variables
# that are already set in the process environment win over the file, so that
# `VAR=value script` (the crontab's ...LOGFILE=/dev/stdout) keeps working.

_backup_env_file="${NEXTCLOUD_BACKUP_ENV_FILE:-$HOME/.config/restic-backup/nextcloud.env}"

if [ -f "$_backup_env_file" ]; then
  _backup_env_mode="$(stat -c '%a' "$_backup_env_file")" || return 1

  # 8# keeps the octal arithmetic valid in zsh as well (sourced interactively)
  if [ $(( 8#$_backup_env_mode & 8#077 )) -ne 0 ]; then
    echo "ERROR: $_backup_env_file has mode $_backup_env_mode but holds secrets." \
      "Run: chmod 600 $_backup_env_file" >&2
    return 1
  fi

  # Remember what the environment sets, as `export NAME=value` lines (bash
  # prints `declare -x`, which would be function-local when eval'ed)
  _backup_env_preset="$(export -p \
    | sed -n -E 's/^(declare -x|typeset -x|export) (NEXTCLOUD_[A-Za-z0-9_]*=)/export \2/p')"

  set -a
  # shellcheck source=/dev/null
  . "$_backup_env_file" || return 1
  set +a

  eval "$_backup_env_preset"
fi

unset _backup_env_file _backup_env_mode _backup_env_preset
