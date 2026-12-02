#!/usr/bin/env bash
# Build the submission zip and prove it does not ship the sokin-pay text domain.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output="$(mktemp "${TMPDIR:-/tmp}/sokin-checkout-verify.XXXXXX.zip")"
extract="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-verify.XXXXXX")"
bad="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-bad-domain.XXXXXX")"

cleanup() {
  rm -rf "$output" "$extract" "$bad"
}
trap cleanup EXIT

bash "${repo_root}/scripts/build-wporg-zip.sh" "$output"
unzip -q "$output" -d "$extract"

echo "zip top-level:"
find "$extract" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort

echo "quoted sokin-pay text-domain grep:"
if grep -RInE --include='*.php' --include='*.js' --include='*.jsx' --include='*.json' --include='*.pot' --include='*.po' "['\"]sokin-pay['\"]" "$extract"; then
  echo "Found sokin-pay used as a text domain in the submission zip." >&2
  exit 1
fi
echo "quoted sokin-pay text-domain matches: 0"

if grep -RIn "Text Domain: sokin-pay" "$extract"; then
  echo "Found the old Text Domain header in the submission zip." >&2
  exit 1
fi
echo "Text Domain sokin-pay header matches: 0"

mkdir -p "${bad}/languages"
cat > "${bad}/sokin-checkout.php" <<'PHP'
<?php
/**
 * Plugin Name: Bad Fixture
 * Text Domain: sokin-pay
 * Domain Path: /languages
 */
__( 'Hello', 'sokin-pay' );
PHP

if bash "${repo_root}/scripts/build-wporg-zip.sh" --check "$bad"; then
  echo "Text-domain check accepted a sokin-pay fixture." >&2
  exit 1
fi
echo "text-domain check rejects a sokin-pay fixture"

missing_domain="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-missing-domain.XXXXXX")"
mkdir -p "${missing_domain}/languages"
cat > "${missing_domain}/sokin-checkout.php" <<'PHP'
<?php
/**
 * Plugin Name: Missing domain
 * Text Domain: sokin-checkout
 * Domain Path: /languages
 */
_n_noop( 'One item', 'sokin-checkout' );
PHP
if bash "${repo_root}/scripts/build-wporg-zip.sh" --check "$missing_domain"; then
  echo "Text-domain check treated a plural string as the text domain." >&2
  exit 1
fi
echo "text-domain check rejects a noop call with no domain argument"
rm -rf "$missing_domain"

tested_header="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-tested-header.XXXXXX")"
mkdir -p "${tested_header}/languages"
cat > "${tested_header}/sokin-checkout.php" <<'PHP'
<?php
/**
 * Plugin Name: Tested header
 * Tested up to: 7.1
 * Text Domain: sokin-checkout
 * Domain Path: /languages
 */
__( 'Hello', 'sokin-checkout' );
PHP
if bash "${repo_root}/scripts/build-wporg-zip.sh" --check "$tested_header"; then
  echo "Text-domain check accepted Tested up to in the PHP header." >&2
  exit 1
fi
echo "text-domain check rejects Tested up to in the PHP header"
rm -rf "$tested_header"

method_call="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-method-call.XXXXXX")"
mkdir -p "${method_call}/languages"
cat > "${method_call}/sokin-checkout.php" <<'PHP'
<?php
/**
 * Plugin Name: Method call
 * Text Domain: sokin-checkout
 * Domain Path: /languages
 */
__( 'Hello', 'sokin-checkout' );
$object->translate( 'not gettext' );
PHP
bash "${repo_root}/scripts/build-wporg-zip.sh" --check "$method_call"
echo "text-domain check ignores a method named translate"
rm -rf "$method_call"

dotted_domain="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-dotted-domain.XXXXXX")"
mkdir -p "${dotted_domain}/languages"
cat > "${dotted_domain}/sokin-checkout.php" <<'PHP'
<?php
/**
 * Plugin Name: Dotted domain
 * Text Domain: sokin-checkout
 * Domain Path: /languages
 */
__( 'Hello', 'sokin-checkout' );
PHP
cat > "${dotted_domain}/checkout.js" <<'JS'
window.wp.i18n.__( 'Hello', 'woocommerce' );
JS
if bash "${repo_root}/scripts/build-wporg-zip.sh" --check "$dotted_domain"; then
  echo "Text-domain check ignored a wp.i18n call with the wrong domain." >&2
  exit 1
fi
echo "text-domain check rejects a dotted wp.i18n call with the wrong domain"
rm -rf "$dotted_domain"
