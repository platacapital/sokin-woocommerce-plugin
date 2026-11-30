#!/usr/bin/env bash
set -euo pipefail

# Deployment copies this script beside docker-compose.yml on the host.
# install also copies it to the parent .wp-cron directory. Cron calls that
# copy, so a tick can drop its schedule after the deployment directory is gone.
deploy_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
script_path="$deploy_dir/$(basename -- "${BASH_SOURCE[0]}")"
marker="# sokin-wp-cron:$(basename -- "$deploy_dir")"

quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

require_scheduler_tools() {
  local dependency
  for dependency in crontab flock; do
    command -v "$dependency" >/dev/null || { echo "Host command required: $dependency" >&2; exit 1; }
  done
}

# Replace this deployment's crontab line. Other environments and unrelated jobs stay.
rewrite_crontab() {
  local lock_path="$1"
  local drop_marker="$2"
  local add_entry="${3:-}"
  local existing_cron line
  require_scheduler_tools
  # All environments share this user's crontab. Serialize their read/update/write.
  exec 9>"$lock_path"
  flock 9
  if existing_cron="$(LC_ALL=C crontab -l 2>&1)"; then
    :
  elif [[ "$existing_cron" == "no crontab for "* ]]; then
    existing_cron=""
  else
    printf '%s\n' "$existing_cron" >&2
    exit 1
  fi
  {
    if [ -n "$existing_cron" ]; then
      while IFS= read -r line; do
        if [[ "$line" != *" $drop_marker" ]]; then
          printf '%s\n' "$line"
        fi
      done <<< "$existing_cron"
    fi
    if [ -n "$add_entry" ]; then
      printf '%s\n' "$add_entry"
    fi
  } | crontab -
}

case "${1:-}" in
  run)
    # Keep the lock in the parent shell until PHP finishes, even for long jobs.
    exec 9>"$deploy_dir/.wp-cron.lock"
    flock -n 9 || exit 0
    cd -- "$deploy_dir"
    "${2:?Missing Compose executable}" exec -T wordpress php /var/www/html/wp-cron.php
    exit
    ;;
  supervise)
    env_name="${2:?Missing deployment name}"
    compose_bin="${3:?Missing Compose executable}"
    # Cron runs the copy in <deployments>/.wp-cron, so the parent of that copy
    # is the deployments directory. dirname is also correct if supervise is
    # started from inside a deployment directory.
    deployments_root="$(dirname -- "$deploy_dir")"
    target_dir="$deployments_root/$env_name"
    target_script="$target_dir/manage-wp-cron.sh"
    target_marker="# sokin-wp-cron:$env_name"
    if [ -d "$target_dir" ] && [ -f "$target_script" ]; then
      exec /bin/bash "$target_script" run "$compose_bin" >> "$target_dir/wp-cron.log" 2>&1
    fi
    rewrite_crontab "$deployments_root/.wp-crontab.lock" "$target_marker"
    exit 0
    ;;
  install|remove) ;;
  *) echo "Usage: $0 install|remove|run|supervise [compose-executable|deployment-name]" >&2; exit 1 ;;
esac

require_scheduler_tools

if [ "$1" = install ]; then
  if command -v systemctl >/dev/null && ! systemctl is-active --quiet cron && ! systemctl is-active --quiet crond; then
    echo 'The host cron or crond service must be running before disabling WP-Cron spawning.' >&2
    exit 1
  fi
  compose_path="$(command -v docker-compose)"
  env_name="$(basename -- "$deploy_dir")"
  # Quote paths for cron's /bin/sh, including deployment paths with spaces.
  lib_dir="$(dirname -- "$deploy_dir")/.wp-cron"
  mkdir -p "$lib_dir"
  tmp_script="$lib_dir/manage-wp-cron.sh.tmp.$$"
  cp -- "$script_path" "$tmp_script"
  mv -- "$tmp_script" "$lib_dir/manage-wp-cron.sh"
  cron_entry="* * * * * /bin/bash $(quote "$lib_dir/manage-wp-cron.sh") supervise $(quote "$env_name") $(quote "$compose_path") $marker"
  # Cron interprets percent signs even inside shell quotes.
  cron_entry="${cron_entry//%/\\%}"
  rewrite_crontab "$(dirname -- "$deploy_dir")/.wp-crontab.lock" "$marker" "$cron_entry"
  exit 0
fi

rewrite_crontab "$(dirname -- "$deploy_dir")/.wp-crontab.lock" "$marker"
