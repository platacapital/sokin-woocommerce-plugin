#!/usr/bin/env bash
set -euo pipefail

# Run on Linux with Bash, flock, and coreutils. No real crontab is modified.
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_dir="$(mktemp -d)"
trap 'rm -rf "$fixture_dir"' EXIT
deployments_dir="$fixture_dir/deployments with 'quote"
mkdir -p "$fixture_dir/bin" "$deployments_dir/demo" "$deployments_dir/pr-42"
export TEST_CRONTAB="$fixture_dir/crontab"
export TEST_CRON_RUNS="$fixture_dir/runs"
export PATH="$fixture_dir/bin:$PATH"

cat > "$fixture_dir/bin/crontab" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${TEST_CRONTAB_ERROR:-0}" = 1 ]; then
  echo 'crontab: permission denied' >&2
  exit 1
fi
case "$1" in
  -l)
    if [ -f "$TEST_CRONTAB" ]; then
      cat "$TEST_CRONTAB"
    else
      echo 'no crontab for test-user' >&2
      exit 1
    fi
    ;;
  -) cat > "$TEST_CRONTAB" ;;
  *) exit 1 ;;
esac
SH
cat > "$fixture_dir/bin/docker-compose" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$PWD" "$*" >> "$TEST_CRON_RUNS"
if [ -n "${TEST_RUN_GATE:-}" ]; then
  touch "$TEST_RUN_GATE.started"
  while [ ! -f "$TEST_RUN_GATE" ]; do sleep 0.05; done
fi
SH
cat > "$fixture_dir/bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit "${TEST_CRON_SERVICE_DOWN:-0}"
SH
# Pause the first flock in a cleanup tick so a redeploy can land first.
# Unset TEST_FLOCK_GATE leaves every lock on the real flock.
cat > "$fixture_dir/bin/flock" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${TEST_FLOCK_GATE:-}" ] && [ ! -f "$TEST_FLOCK_GATE.used" ]; then
  touch "$TEST_FLOCK_GATE.used" "$TEST_FLOCK_GATE.started"
  while [ ! -f "$TEST_FLOCK_GATE" ]; do sleep 0.05; done
fi
exec /usr/bin/flock "$@"
SH
chmod +x "$fixture_dir/bin/"*
for environment in demo pr-42; do
  cp "$repo_dir/scripts/manage-wp-cron.sh" "$deployments_dir/$environment/"
done
demo_script="$deployments_dir/demo/manage-wp-cron.sh"
pr_script="$deployments_dir/pr-42/manage-wp-cron.sh"

# A fresh user's crontab can be installed and repeated installs converge.
bash "$demo_script" install
cp "$TEST_CRONTAB" "$fixture_dir/expected"
bash "$demo_script" install
cmp "$fixture_dir/expected" "$TEST_CRONTAB"
printf '0 2 * * * /usr/local/bin/unrelated-job\n' > "$TEST_CRONTAB"
bash "$demo_script" install &
demo_install=$!
bash "$pr_script" install &
pr_install=$!
wait "$demo_install" "$pr_install"
[ "$(grep -c 'sokin-wp-cron:' "$TEST_CRONTAB")" = 2 ]
grep -Fxq '0 2 * * * /usr/local/bin/unrelated-job' "$TEST_CRONTAB"
grep -q '^\* \* \* \* \* .* # sokin-wp-cron:demo$' "$TEST_CRONTAB"
grep -q '/.wp-cron/demo/manage-wp-cron.sh' "$TEST_CRONTAB"
grep -q '/.wp-cron/pr-42/manage-wp-cron.sh' "$TEST_CRONTAB"

# Execute the actual generated cron command, including path quoting and logging.
cron_command="$(sed -n 's/^\* \* \* \* \* //p' "$TEST_CRONTAB" | grep ' # sokin-wp-cron:demo$')"
/bin/sh -c "$cron_command"
printf '%s\n' "$deployments_dir/demo" 'exec -T wordpress php /var/www/html/wp-cron.php' > "$fixture_dir/expected-runs"
cmp "$fixture_dir/expected-runs" "$TEST_CRON_RUNS"

# A long running invocation must prevent another invocation from entering PHP.
export TEST_RUN_GATE="$fixture_dir/release-run"
bash "$demo_script" run "$fixture_dir/bin/docker-compose" &
cron_run=$!
timeout 10 bash -s -- "$TEST_RUN_GATE" <<'SH'
while [ ! -f "$1.started" ]; do sleep 0.05; done
SH
bash "$demo_script" run "$fixture_dir/bin/docker-compose"
[ "$(wc -l < "$TEST_CRON_RUNS")" = 4 ]
touch "$TEST_RUN_GATE"
wait "$cron_run"
unset TEST_RUN_GATE

# A failed crontab read must not replace existing jobs.
cp "$TEST_CRONTAB" "$fixture_dir/expected"
if TEST_CRONTAB_ERROR=1 bash "$demo_script" install 2>/dev/null; then
  echo 'Expected a failed crontab read to stop installation.' >&2
  exit 1
fi
cmp "$fixture_dir/expected" "$TEST_CRONTAB"

# Do not disable page-triggered cron when the host scheduler is stopped.
if TEST_CRON_SERVICE_DOWN=1 bash "$demo_script" install 2>/dev/null; then
  echo 'Expected a stopped cron service to stop installation.' >&2
  exit 1
fi
cmp "$fixture_dir/expected" "$TEST_CRONTAB"

# Teardown is repeatable and preserves the other environment and unrelated job.
bash "$pr_script" remove
bash "$pr_script" remove
[ "$(grep -c 'sokin-wp-cron:' "$TEST_CRONTAB")" = 1 ]
grep -q ' # sokin-wp-cron:demo$' "$TEST_CRONTAB"
bash "$demo_script" remove
grep -Fxq '0 2 * * * /usr/local/bin/unrelated-job' "$TEST_CRONTAB"
[ "$(wc -l < "$TEST_CRONTAB")" = 1 ]

# A tick after the deployment directory disappears removes only that schedule.
printf '0 2 * * * /usr/local/bin/unrelated-job\n' > "$TEST_CRONTAB"
mkdir -p "$deployments_dir/demo" "$deployments_dir/pr-42"
for environment in demo pr-42; do
  cp "$repo_dir/scripts/manage-wp-cron.sh" "$deployments_dir/$environment/"
done
demo_script="$deployments_dir/demo/manage-wp-cron.sh"
pr_script="$deployments_dir/pr-42/manage-wp-cron.sh"
bash "$demo_script" install
bash "$pr_script" install
cron_command="$(sed -n 's/^\* \* \* \* \* //p' "$TEST_CRONTAB" | grep ' # sokin-wp-cron:demo$')"
rm -rf "$deployments_dir/demo"
/bin/sh -c "$cron_command"
if grep -q ' # sokin-wp-cron:demo$' "$TEST_CRONTAB"; then
  echo 'Expected a missing deployment directory to remove its schedule.' >&2
  exit 1
fi
grep -q ' # sokin-wp-cron:pr-42$' "$TEST_CRONTAB"
grep -Fxq '0 2 * * * /usr/local/bin/unrelated-job' "$TEST_CRONTAB"
# That environment's supervisor is removed with its schedule. The other remains.
[ ! -e "$deployments_dir/.wp-cron/demo" ]
[ -f "$deployments_dir/.wp-cron/pr-42/manage-wp-cron.sh" ]

# A tick that saw a missing directory must not delete a schedule installed
# before its crontab rewrite.
printf '0 2 * * * /usr/local/bin/unrelated-job\n' > "$TEST_CRONTAB"
mkdir -p "$deployments_dir/demo"
cp "$repo_dir/scripts/manage-wp-cron.sh" "$deployments_dir/demo/manage-wp-cron.sh"
demo_script="$deployments_dir/demo/manage-wp-cron.sh"
bash "$demo_script" install
lib_script="$deployments_dir/.wp-cron/demo/manage-wp-cron.sh"
cron_gate="$fixture_dir/cleanup-gate"
rm -rf "$deployments_dir/demo"
TEST_FLOCK_GATE="$cron_gate" bash "$lib_script" supervise demo "$fixture_dir/bin/docker-compose" &
cleanup_pid=$!
timeout 10 bash -s -- "$cron_gate" <<'SH'
while [ ! -f "$1.started" ]; do sleep 0.05; done
SH
mkdir -p "$deployments_dir/demo"
cp "$repo_dir/scripts/manage-wp-cron.sh" "$deployments_dir/demo/manage-wp-cron.sh"
bash "$deployments_dir/demo/manage-wp-cron.sh" install
cp "$TEST_CRONTAB" "$fixture_dir/fresh-schedule"
touch "$cron_gate"
wait "$cleanup_pid"
if ! cmp -s "$fixture_dir/fresh-schedule" "$TEST_CRONTAB"; then
  echo 'Expected a redeployed schedule to survive a stale cleanup tick.' >&2
  exit 1
fi
grep -q ' # sokin-wp-cron:demo$' "$TEST_CRONTAB"
grep -Fxq '0 2 * * * /usr/local/bin/unrelated-job' "$TEST_CRONTAB"

# Cleanup skips itself while a deploy holds the per-PR lock, then removes the
# entry once that lock is free and the directory is still gone.
mkdir -p "$deployments_dir/pr-42"
cp "$repo_dir/scripts/manage-wp-cron.sh" "$deployments_dir/pr-42/manage-wp-cron.sh"
bash "$deployments_dir/pr-42/manage-wp-cron.sh" install
pr_lib="$deployments_dir/.wp-cron/pr-42/manage-wp-cron.sh"
exec 7>"$deployments_dir/.pr-42.deploy.lock"
flock 7
rm -rf "$deployments_dir/pr-42"
bash "$pr_lib" supervise pr-42 "$fixture_dir/bin/docker-compose"
grep -q ' # sokin-wp-cron:pr-42$' "$TEST_CRONTAB"
exec 7>&-
bash "$pr_lib" supervise pr-42 "$fixture_dir/bin/docker-compose"
if grep -q ' # sokin-wp-cron:pr-42$' "$TEST_CRONTAB"; then
  echo 'Expected cleanup to remove the PR schedule once its deploy lock was free.' >&2
  exit 1
fi
grep -q ' # sokin-wp-cron:demo$' "$TEST_CRONTAB"
grep -Fxq '0 2 * * * /usr/local/bin/unrelated-job' "$TEST_CRONTAB"

echo 'PASS: cron installation, concurrent deployment, execution, locking, and teardown'
