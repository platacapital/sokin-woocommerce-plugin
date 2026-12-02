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

# Caller holds the shared crontab lock. Other environments and unrelated jobs stay.
apply_crontab_edit() {
  local drop_marker="$1"
  local add_entry="${2:-}"
  local existing_cron line cron_status cron_err err_file
  # Keep diagnostics off the crontab itself. A successful listing can still
  # write to stderr, and that text must not be installed as cron lines.
  err_file="$(mktemp)"
  set +e
  existing_cron="$(LC_ALL=C crontab -l 2>"$err_file")"
  cron_status=$?
  set -e
  cron_err="$(cat -- "$err_file")"
  rm -f -- "$err_file"
  if [ "$cron_status" -eq 0 ]; then
    :
  elif [[ "$cron_err" == "no crontab for "* ]]; then
    existing_cron=""
  else
    printf '%s\n' "$cron_err" >&2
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

# Replace this deployment's crontab line.
rewrite_crontab() {
  local lock_path="$1"
  local drop_marker="$2"
  local add_entry="${3:-}"
  require_scheduler_tools
  # All environments share this user's crontab. Serialize their read/update/write.
  exec {crontab_lock_fd}>"$lock_path"
  flock "$crontab_lock_fd"
  apply_crontab_edit "$drop_marker" "$add_entry"
}

# <root>/.wp-cron/<env>/ holds that environment's supervisor. A copy inside
# <root>/<env>/ is the deployment itself, so its parent is the root.
deployments_root_for_script() {
  local script_dir="$1"
  local parent
  parent="$(dirname -- "$script_dir")"
  if [ "$(basename -- "$parent")" = ".wp-cron" ]; then
    dirname -- "$parent"
  else
    printf '%s\n' "$parent"
  fi
}

# Same files the deploy and teardown SSH scripts lock for the whole remote script.
deployment_lock_path() {
  local deployments_root="$1"
  local env_name="$2"
  case "$env_name" in
    pr-*) printf '%s\n' "$deployments_root/.$env_name.deploy.lock" ;;
    demo) printf '%s\n' "$deployments_root/.demo-deploy.lock" ;;
    *) printf '%s\n' "" ;;
  esac
}

# Remove the schedule only when the deployment is still gone.
# The directory check shares the crontab lock with install, so a redeploy
# cannot publish a new entry between the decision and the rewrite.
forget_if_deployment_missing() {
  local deployments_root="$1"
  local env_name="$2"
  local target_dir="$3"
  local target_script="$4"
  local drop_marker="$5"
  local deploy_lock
  require_scheduler_tools
  deploy_lock="$(deployment_lock_path "$deployments_root" "$env_name")"
  if [ -n "$deploy_lock" ]; then
    # Deploy holds this across file writes and the schedule update. Skipping
    # leaves that in-progress schedule alone; a later tick can clean up.
    exec {deploy_lock_fd}>"$deploy_lock"
    flock -n "$deploy_lock_fd" || exit 0
  fi
  exec {crontab_lock_fd}>"$deployments_root/.wp-crontab.lock"
  flock "$crontab_lock_fd"
  if [ -d "$target_dir" ] && [ -f "$target_script" ]; then
    exit 0
  fi
  apply_crontab_edit "$drop_marker"
  # The supervisor is no longer referenced. Remove only this environment's copy.
  case "$env_name" in
    *[!A-Za-z0-9._-]*|"") exit 1 ;;
  esac
  rm -rf -- "$deployments_root/.wp-cron/$env_name"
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
    # The supervisor lives in <root>/.wp-cron/<env>/. A script beside
    # docker-compose.yml lives in <root>/<env>/ instead.
    deployments_root="$(deployments_root_for_script "$deploy_dir")"
    target_dir="$deployments_root/$env_name"
    target_script="$target_dir/manage-wp-cron.sh"
    target_marker="# sokin-wp-cron:$env_name"
    if [ -d "$target_dir" ] && [ -f "$target_script" ]; then
      exec /bin/bash "$target_script" run "$compose_bin" >> "$target_dir/wp-cron.log" 2>&1
    fi
    forget_if_deployment_missing "$deployments_root" "$env_name" "$target_dir" "$target_script" "$target_marker"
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
  # One supervisor per environment, outside the deployment directory, so a PR
  # checkout cannot replace the demo supervisor or another PR's supervisor.
  lib_dir="$(dirname -- "$deploy_dir")/.wp-cron/$env_name"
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
