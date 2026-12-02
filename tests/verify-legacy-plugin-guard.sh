#!/usr/bin/env bash
# Legacy Sokin Pay active, then Sokin Checkout: no fatal, legacy dropped, notice shown.
# Sokin Checkout active, then legacy activation: that request fails, legacy stays
# inactive, and the next request loads. The legacy file is left untouched.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
wp_path="${WP_PATH:-/tmp/wporg-check}"
wp_cli="${WP_CLI:-php /tmp/wp-cli.phar}"
legacy_dir="${wp_path}/wp-content/plugins/sokin-pay"
legacy_file="${legacy_dir}/sokin-pay.php"
checkout_file="${wp_path}/wp-content/plugins/sokin-checkout/sokin-checkout.php"
notice_text="Sokin Pay was deactivated because Sokin Checkout replaces it."

if [[ ! -f "${wp_path}/wp-config.php" || ! -f "${repo_root}/sokin-checkout.php" ]]; then
  echo "WordPress path or Sokin Checkout main file is missing." >&2
  exit 1
fi

wp() {
  # shellcheck disable=SC2086
  ${wp_cli} --path="${wp_path}" --allow-root "$@"
}

restore_checkout() {
  cp "${repo_root}/sokin-checkout.php" "${checkout_file}"
  wp plugin activate sokin-checkout >/dev/null
  wp plugin deactivate sokin-pay >/dev/null 2>&1 || true
  rm -rf "${legacy_dir}"
  wp transient delete sokin_checkout_legacy_deactivated >/dev/null 2>&1 || true
}
trap restore_checkout EXIT

cp "${repo_root}/sokin-checkout.php" "${checkout_file}"
rm -rf "${legacy_dir}"
mkdir -p "${legacy_dir}"
cat > "${legacy_file}" <<'PHP'
<?php
/**
 * Plugin Name: Sokin Pay
 * Version: 1.1.6
 */
if ( ! defined( 'ABSPATH' ) ) {
	exit;
}
define( 'PLATASOKIN_VERSION', '1.1.6' );
function platasokin_activate() {}
function platasokin_legacy_only_marker() {
	return 'legacy';
}
PHP
legacy_checksum="$(cksum "${legacy_file}")"

assert_checkout_only() {
  if wp plugin is-active sokin-pay; then
    echo "Legacy plugin is still active." >&2
    exit 1
  fi
  if ! wp plugin is-active sokin-checkout; then
    echo "Sokin Checkout is not active." >&2
    exit 1
  fi
}

assert_notice() {
  local html
  html="$(wp eval --user=1 'do_action( "admin_notices" );')"
  if [[ "${html}" != *"${notice_text}"* || "${html}" != *"is-dismissible"* ]]; then
    echo "Replacement notice was not shown." >&2
    printf '%s\n' "${html}" >&2
    exit 1
  fi
}

assert_legacy_file_unchanged() {
  if [[ "$(cksum "${legacy_file}")" != "${legacy_checksum}" ]]; then
    echo "Legacy main file was modified." >&2
    exit 1
  fi
}

echo "Order: Sokin Pay, then Sokin Checkout"
wp plugin deactivate sokin-checkout >/dev/null 2>&1 || true
wp plugin activate sokin-pay >/dev/null
wp transient delete sokin_checkout_legacy_deactivated >/dev/null 2>&1 || true
wp plugin activate sokin-checkout >/dev/null
assert_checkout_only
assert_notice
assert_legacy_file_unchanged
echo "PASS: activating Sokin Checkout while legacy Sokin Pay is active does not fatal"

echo "Order: Sokin Checkout, then Sokin Pay"
wp plugin activate sokin-checkout >/dev/null
wp transient delete sokin_checkout_legacy_deactivated >/dev/null 2>&1 || true
set +e
activate_output="$(wp plugin activate sokin-pay 2>&1)"
activate_status=$?
set -e
if [[ "${activate_status}" -eq 0 ]]; then
  echo "Activating legacy Sokin Pay was expected to fail." >&2
  printf '%s\n' "${activate_output}" >&2
  exit 1
fi
assert_checkout_only
if ! wp eval 'echo "next-request-ok";' | grep -q "next-request-ok"; then
  echo "The next request did not load." >&2
  exit 1
fi
assert_legacy_file_unchanged
echo "PASS: activating legacy Sokin Pay while Sokin Checkout is active fails, and the next request loads"
