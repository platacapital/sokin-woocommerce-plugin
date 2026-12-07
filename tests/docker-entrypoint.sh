#!/bin/bash
set -e # Exit immediately if a command exits with a non-zero status.

# Enable logging to file and stdout
LOG_FILE="/var/www/html/wp-content/entrypoint.log"
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# --- 1. Set working directory ---
cd /var/www/html

# The official wordpress image's entrypoint is replaced, so we must handle the initial file copy.
if [ ! -f /var/www/html/index.php ]; then
    echo "WordPress core not found. Copying files from /usr/src/wordpress..."
    # Copy everything from the source, including hidden files.
    cp -a /usr/src/wordpress/. /var/www/html/
    echo "WordPress files copied."
fi

# --- 2. Wait for Database ---
echo "Waiting for database connection..."
# Extract hostname from WORDPRESS_DB_HOST (e.g., db:3306 -> db)
DB_HOSTNAME=$(echo "$WORDPRESS_DB_HOST" | cut -d: -f1)
attempts=0
# Loop for a maximum of 30 attempts (60 seconds)
while ! mysqladmin --skip-ssl ping -h"$DB_HOSTNAME" --silent; do
    attempts=$((attempts+1))
    if [ $attempts -gt 30 ]; then
        echo "FATAL: Database connection timed out after 60 seconds."
        exit 1
    fi
    sleep 2
done
echo "Database connection is ready."

# --- 3. Create wp-config.php ---
if [ ! -f /var/www/html/wp-config.php ]; then
    echo "Creating wp-config.php..."
    wp config create --dbname="$WORDPRESS_DB_NAME" \
                     --dbuser="$WORDPRESS_DB_USER" \
                     --dbpass="$WORDPRESS_DB_PASSWORD" \
                     --dbhost="$WORDPRESS_DB_HOST" \
                     --skip-check \
                     --extra-php="\$_SERVER['HTTPS'] = 'on'; define('FORCE_SSL_ADMIN', true); define('WP_DEBUG', true); define('WP_DEBUG_LOG', true); define('WP_DEBUG_DISPLAY', true); @ini_set('display_errors', 1);"
fi

# Only deployments with a host scheduler disable page-triggered cron.
if [ "${SOKIN_DISABLE_WP_CRON:-0}" = "1" ]; then
    wp config set DISABLE_WP_CRON true --raw --type=constant
else
    wp config set DISABLE_WP_CRON false --raw --type=constant
fi

# --- 4. Install WordPress ---
# A reliable way to check for a true installation is to see if the users table exists.
if ! wp db tables 'wp_users' --skip-plugins --skip-themes --quiet; then
    wp core install --url="$VIRTUAL_HOST" \
                    --title="WordPress Environment" \
                    --admin_user="${ADMIN_USER:-admin}" \
                    --admin_password="${ADMIN_PASS:-password}" \
                    --admin_email="admin@example.com" \
                    --skip-email
fi

# A preview keeps the URL it was installed with. When VIRTUAL_HOST changes, move the stored URLs to it.
CURRENT_HOST=$(wp option get home --skip-plugins --skip-themes)
CURRENT_HOST=${CURRENT_HOST#*://}
CURRENT_HOST=${CURRENT_HOST%%/*}
TARGET_HOST=${VIRTUAL_HOST#*://}
TARGET_HOST=${TARGET_HOST%%/*}
if [ -n "$CURRENT_HOST" ] && [ -n "$TARGET_HOST" ] && [ "$CURRENT_HOST" != "$TARGET_HOST" ]; then
    wp search-replace "$CURRENT_HOST" "$TARGET_HOST" --all-tables --skip-columns=guid --skip-plugins --skip-themes
fi

# --- 5. Install & Activate Plugins ---
if ! wp plugin is-installed woocommerce; then
    wp plugin install woocommerce --version="${WOOCOMMERCE_VERSION:-11.2.1}" --activate
fi

# The previous manual-install slug uses the same gateway code and settings.
# Deactivate it before loading the renamed plugin to avoid duplicate functions.
if wp plugin is-active sokin-pay; then
    wp plugin deactivate sokin-pay
fi

if ! wp plugin is-active sokin-checkout; then
    wp plugin activate sokin-checkout
fi

# --- 6. Normalize plugin tree to match release ZIP ---
PLUGIN_DIR="/var/www/html/wp-content/plugins/sokin-checkout"

# This step is destructive: it deletes development-only files from the plugin
# directory so the running site mirrors what ships in the release archive.
# When the host repository is bind-mounted into the container (as in the
# default local docker-compose.yml), running this on the mount would delete
# files from the developer's checkout (including .git, docker-compose.yml,
# etc.). The default is therefore to SKIP this step; opt in
# explicitly via SOKIN_NORMALIZE_PLUGIN_TREE=1 in environments that ship a
# self-contained image (e.g. the deploy/release pipeline) and where the
# plugin directory is NOT a host bind mount.
if [ "${SOKIN_NORMALIZE_PLUGIN_TREE:-0}" = "1" ]; then
    echo "Normalizing plugin tree to match release ZIP at $PLUGIN_DIR..."

    # Remove development-only directories and files that are excluded from the release archive
    rm -rf \
      "$PLUGIN_DIR/local-dev" \
      "$PLUGIN_DIR/tests" \
      "$PLUGIN_DIR/wp-content" \
      "$PLUGIN_DIR/scripts" \
      "$PLUGIN_DIR/.github"

    rm -f \
      "$PLUGIN_DIR"/docker-compose* \
      "$PLUGIN_DIR"/*.log \
      "$PLUGIN_DIR"/.distignore

    # Clean common hidden cruft (matches README packaging excludes for .git* and .DS_Store)
    find "$PLUGIN_DIR" \( -name '.git*' -o -name '.DS_Store' \) -prune -exec rm -rf {} + 2>/dev/null || true
else
    echo "Skipping release-tree normalization (SOKIN_NORMALIZE_PLUGIN_TREE!=1); preserving plugin directory as-is."
fi

# Remove legacy files from pre-sokin-checkout builds so Plugin Check scans only the
# current plugin tree in reused dev/test environments.
LEGACY_PLUGIN_FILES=(
    "$PLUGIN_DIR/sokin-pay.php"
    "$PLUGIN_DIR/languages/sokin-pay.pot"
    "$PLUGIN_DIR/languages/sokin-pay.po"
    "$PLUGIN_DIR/languages/woo-cpay.pot"
    "$PLUGIN_DIR/includes/class_woo_cpay_loader.php"
    "$PLUGIN_DIR/includes/class_woo_cpay_woo_functions.php"
)

for legacy_plugin_file in "${LEGACY_PLUGIN_FILES[@]}"; do
    if [ -f "$legacy_plugin_file" ]; then
        echo "Removing legacy plugin file: $legacy_plugin_file"
        rm -f -- "$legacy_plugin_file"
    fi
done

# Install & activate Plugin Check (PCP) for local/plugin CI analysis
PLUGIN_CHECK_SLUG="plugin-check"
if ! wp plugin is-installed "$PLUGIN_CHECK_SLUG"; then
    wp plugin install "$PLUGIN_CHECK_SLUG"
fi

if ! wp plugin is-active "$PLUGIN_CHECK_SLUG"; then
    wp plugin activate "$PLUGIN_CHECK_SLUG"
fi

# --- 7. Configure Options ---
# With plugins active, we can now fetch metadata and set final options.
PLUGIN_VERSION=$(wp eval 'echo get_plugin_data(WP_PLUGIN_DIR . "/sokin-checkout/sokin-checkout.php")["Version"];' 2>/dev/null || echo "Unknown")

# Dynamically set final site title based on VIRTUAL_HOST.
if [[ "$VIRTUAL_HOST" == *pr-* ]]; then
    PR_SUBDOMAIN=$(echo "$VIRTUAL_HOST" | cut -d'.' -f1)
    PR_NUMBER=${PR_SUBDOMAIN#pr-}
    SITE_TITLE="PR-${PR_NUMBER} Development Environment"
    wp option update blogname "$SITE_TITLE"
elif [[ "$VIRTUAL_HOST" == *demo.* ]]; then
    SITE_TITLE="Sokin Woocommerce Plugin Demo v${PLUGIN_VERSION}"
    wp option update blogname "$SITE_TITLE"
fi

SETTINGS_JSON="{\"enabled\": \"yes\", \"title\": \"Pay by card\", \"description\": \"Powered by Sokin\", \"platasokin_redirect_url\": \"${SOKIN_REDIRECT_URL:-https://portal.sandbox.sokin.com/sokinpay/customerPay}\", \"platasokin_x_api_key\": \"${SOKIN_X_API_KEY:-dummy_api_key}\", \"platasokin_api_url\": \"${SOKIN_API_URL:-https://api.sandbox.sokin.net/api/services/v1}\"}"
wp option update woocommerce_sokinpay_gateway_settings "$SETTINGS_JSON" --format=json

# Enable Cash on Delivery to test multiple gateway scenarios (radio buttons in checkout)
wp option update woocommerce_cod_settings '{"enabled":"yes"}' --format=json

WP_VERSION=$(wp core version 2>/dev/null || echo "Unknown")
WC_VERSION=$(wp plugin get woocommerce --field=version 2>/dev/null || echo "Unknown")
PHP_VERSION=$(php -v | head -n 1 | cut -d ' ' -f 2)
NOTICE_TEXT="This is a demo store for testing purposes | 🚀 Plugin v${PLUGIN_VERSION} | WC v${WC_VERSION} | WP v${WP_VERSION} | PHP v${PHP_VERSION} - "

wp option update woocommerce_coming_soon "no"
wp option update woocommerce_demo_store "yes"
wp option update woocommerce_demo_store_notice "$NOTICE_TEXT"

# --- 8. Import Data ---
SAMPLE_XML="/var/www/html/wp-content/plugins/woocommerce/sample-data/sample_products.xml"
if [ -f "$SAMPLE_XML" ]; then
    if ! wp plugin is-active wordpress-importer; then
        wp plugin install wordpress-importer --activate
    fi
    wp import "$SAMPLE_XML" --authors=create --quiet
fi

echo "Entrypoint script finished successfully."
echo "Starting Apache..."
exec apache2-foreground
