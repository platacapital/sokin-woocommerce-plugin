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
