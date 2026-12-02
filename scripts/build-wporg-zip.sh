#!/usr/bin/env bash
# Build the WordPress.org submission archive from the current checkout.
#
# The published v1.1.6 tag still contains the sokin-pay text domain, and a zip
# of plugin files at the archive root lets the upload form's slug diverge from
# that domain. This script stages a clean tree, requires every gettext domain
# to be sokin-checkout, and writes a zip whose only top-level directory is
# sokin-checkout/.
#
# Usage:
#   scripts/build-wporg-zip.sh <output.zip>
#   scripts/build-wporg-zip.sh --check <plugin-directory>
set -euo pipefail

PLUGIN_SLUG="sokin-checkout"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
checker="${repo_root}/scripts/check-text-domain.py"

if [[ "${1:-}" == "--check" ]]; then
  if [[ $# -ne 2 ]]; then
    echo "Usage: scripts/build-wporg-zip.sh --check <plugin-directory>" >&2
    exit 1
  fi
  python3 "$checker" "$2"
  exit 0
fi

if [[ $# -ne 1 || -z "${1:-}" ]]; then
  echo "Usage: scripts/build-wporg-zip.sh <output.zip>" >&2
  exit 1
fi

output="$1"
if [[ "$output" != /* ]]; then
  output="$(pwd)/$output"
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/sokin-checkout-zip.XXXXXX")"
cleanup() {
  rm -rf "$stage"
}
trap cleanup EXIT

mkdir -p "${stage}/${PLUGIN_SLUG}"
rsync -rc --delete \
  --exclude-from="${repo_root}/.distignore" \
  "${repo_root}/" "${stage}/${PLUGIN_SLUG}/"

python3 "$checker" "${stage}/${PLUGIN_SLUG}"

if ! grep -RInE --include='*.php' --include='*.js' --include='*.jsx' --include='*.json' --include='*.pot' --include='*.po' "['\"]sokin-pay['\"]" "${stage}/${PLUGIN_SLUG}" >/dev/null; then
  echo "quoted sokin-pay text domain in staged tree: 0"
else
  echo "Staged tree still contains a quoted sokin-pay text domain:" >&2
  grep -RInE --include='*.php' --include='*.js' --include='*.jsx' --include='*.json' --include='*.pot' --include='*.po' "['\"]sokin-pay['\"]" "${stage}/${PLUGIN_SLUG}" >&2
  exit 1
fi

mkdir -p "$(dirname "$output")"
rm -f "$output"
(
  cd "$stage"
  zip -r "$output" "$PLUGIN_SLUG" -x '*.DS_Store'
)

top_levels="$(unzip -Z1 "$output" | awk -F/ 'NF { print $1 }' | sort -u)"
if [[ "$top_levels" != "$PLUGIN_SLUG" ]]; then
  echo "Submission zip top-level entries must be only ${PLUGIN_SLUG}/, found:" >&2
  printf '%s\n' "$top_levels" >&2
  exit 1
fi

if ! unzip -Z1 "$output" | grep -qx "${PLUGIN_SLUG}/${PLUGIN_SLUG}.php"; then
  echo "Submission zip is missing ${PLUGIN_SLUG}/${PLUGIN_SLUG}.php" >&2
  exit 1
fi

echo "submission zip: $output"
