<?php
/**
 * Verify the renamed plugin against WordPress and WooCommerce using WP-CLI.
 *
 * Run: wp eval-file wp-content/plugins/sokin-checkout/tests/verify-checkout-identity.php
 */

function platasokin_assert_checkout_identity( $condition, $message ) {
	if ( ! $condition ) {
		throw new RuntimeException( $message );
	}
	echo 'PASS: ', $message, PHP_EOL;
}

require_once ABSPATH . 'wp-admin/includes/plugin.php';
$metadata = get_plugin_data( WP_PLUGIN_DIR . '/sokin-checkout/sokin-checkout.php', false, false );
platasokin_assert_checkout_identity( 'Sokin Checkout' === $metadata['Name'], 'Plugin display name is Sokin Checkout' );
platasokin_assert_checkout_identity( 'sokin-checkout' === $metadata['TextDomain'], 'Text domain matches the WordPress.org slug' );
platasokin_assert_checkout_identity( '/languages' === $metadata['DomainPath'], 'Domain path points at the languages directory' );

$option_filter = static function () {
	return null;
};
add_filter( 'pre_option_woocommerce_sokinpay_gateway_settings', $option_filter );
$fresh = new Platasokin_WC_Gateway();
remove_filter( 'pre_option_woocommerce_sokinpay_gateway_settings', $option_filter );
platasokin_assert_checkout_identity( 'Sokin Checkout' === $fresh->title, 'Fresh checkout title uses the new brand' );
platasokin_assert_checkout_identity( 'no' === $fresh->enabled, 'Fresh gateway remains disabled' );
platasokin_assert_checkout_identity( 'https://pay.sokin.com/sokinpay/customerPay' === $fresh->platasokin_redirect_url, 'Hosted-checkout API path is preserved' );

$option_filter = static function () {
	return array(
		'enabled'                  => 'yes',
		'title'                    => 'Existing merchant title',
		'description'              => 'Existing merchant description',
		'platasokin_x_api_key'      => 'existing-test-key',
		'platasokin_api_url'        => 'https://payment-gateway.uat.sokin.com/api/services/v1',
		'platasokin_redirect_url'   => 'https://pay.uat.sokin.com/sokinpay/customerPay',
	);
};
add_filter( 'pre_option_woocommerce_sokinpay_gateway_settings', $option_filter );
try {
	$existing = new Platasokin_WC_Gateway();
	platasokin_assert_checkout_identity( 'sokinpay_gateway' === $existing->id, 'Existing order payment-method ID is preserved' );
	platasokin_assert_checkout_identity( 'Sokin Checkout' === $existing->method_title, 'Admin gateway name uses the new brand' );
	platasokin_assert_checkout_identity( 'Existing merchant title' === $existing->title, 'Merchant checkout title is preserved' );
	platasokin_assert_checkout_identity( 'existing-test-key' === $existing->platasokin_x_api_key, 'Stored API-key setting is preserved' );
	platasokin_assert_checkout_identity( 'https://payment-gateway.uat.sokin.com/api/services/v1' === $existing->platasokin_api_url, 'Stored API URL is preserved' );
	platasokin_assert_checkout_identity( 'yes' === $existing->enabled, 'Stored enabled setting is preserved' );

	$blocks = new Platasokin_Blocks_Payment_Method();
	$blocks->initialize();
	platasokin_assert_checkout_identity( 'sokinpay_gateway' === $blocks->get_name(), 'Blocks payment-method ID is preserved' );
	platasokin_assert_checkout_identity( 'Existing merchant title' === $blocks->get_payment_method_data()['title'], 'Blocks checkout uses the saved merchant title' );
	$handles = $blocks->get_payment_method_script_handles();
	platasokin_assert_checkout_identity( 'sokin-checkout' === wp_scripts()->registered[ $handles[0] ]->textdomain, 'Blocks scripts load the renamed translation domain' );
} finally {
	remove_filter( 'pre_option_woocommerce_sokinpay_gateway_settings', $option_filter );
}

/**
 * Posted gateway fields for one admin save.
 *
 * @param string $api_url      Submitted API URL.
 * @param string $redirect_url Submitted hosted-checkout URL.
 * @return array<string, string>
 */
function platasokin_gateway_settings_post( $api_url, $redirect_url ) {
	return array(
		'woocommerce_sokinpay_gateway_enabled'               => '1',
		'woocommerce_sokinpay_gateway_title'                 => 'Existing merchant title',
		'woocommerce_sokinpay_gateway_description'           => 'Existing merchant description',
		'woocommerce_sokinpay_gateway_platasokin_x_api_key'  => 'existing-test-key',
		'woocommerce_sokinpay_gateway_platasokin_api_url'    => $api_url,
		'woocommerce_sokinpay_gateway_platasokin_redirect_url' => $redirect_url,
	);
}

/**
 * Save gateway settings through the WooCommerce admin save path.
 *
 * @param string $api_url      Submitted API URL.
 * @param string $redirect_url Submitted hosted-checkout URL.
 * @return Platasokin_WC_Gateway
 */
function platasokin_save_gateway_settings( $api_url, $redirect_url ) {
	$gateway = new Platasokin_WC_Gateway();
	$gateway->set_post_data( platasokin_gateway_settings_post( $api_url, $redirect_url ) );
	$gateway->process_admin_options();
	return $gateway;
}

$settings_option         = 'woocommerce_sokinpay_gateway_settings';
$settings_before_url_save = get_option( $settings_option, array() );
$stored_service_urls      = array(
	'enabled'                 => 'yes',
	'title'                   => 'Existing merchant title',
	'description'             => 'Existing merchant description',
	'platasokin_x_api_key'    => 'existing-test-key',
	'platasokin_api_url'      => 'https://payment-gateway.uat.sokin.com/api/services/v1',
	'platasokin_redirect_url' => 'https://pay.uat.sokin.com/sokinpay/customerPay',
);
$rejected_service_urls    = array(
	'http://pay.sokin.com/sokinpay/customerPay',
	'https://user:secret@pay.sokin.com/sokinpay/customerPay',
	'https://pay.sokin.com/sokinpay/customerPay?session=1',
	'https://pay.sokin.com/sokinpay/customerPay#receipt',
);

try {
	update_option( $settings_option, $stored_service_urls );
	$saved = platasokin_save_gateway_settings(
		'https://payment-gateway.sokin.com/api/services/v1/',
		'https://pay.sokin.com/sokinpay/customerPay/'
	);
	$saved_settings = get_option( $settings_option );
	platasokin_assert_checkout_identity( array() === $saved->get_errors(), 'A valid HTTPS service URL saves without an admin error' );
	platasokin_assert_checkout_identity( 'https://payment-gateway.sokin.com/api/services/v1' === $saved_settings['platasokin_api_url'], 'Saved API URL keeps HTTPS and drops a trailing slash' );
	platasokin_assert_checkout_identity( 'https://pay.sokin.com/sokinpay/customerPay' === $saved_settings['platasokin_redirect_url'], 'Saved checkout URL keeps HTTPS and drops a trailing slash' );

	foreach ( $rejected_service_urls as $rejected_service_url ) {
		update_option( $settings_option, $stored_service_urls );

		$rejected_redirect = platasokin_save_gateway_settings( $stored_service_urls['platasokin_api_url'], $rejected_service_url );
		$settings_after_rejected_redirect = get_option( $settings_option );
		platasokin_assert_checkout_identity( array() !== $rejected_redirect->get_errors(), 'A rejected checkout URL reports an admin error' );
		platasokin_assert_checkout_identity( $stored_service_urls === $settings_after_rejected_redirect, 'A rejected checkout URL leaves saved settings unchanged' );

		$rejected_api = platasokin_save_gateway_settings( $rejected_service_url, $stored_service_urls['platasokin_redirect_url'] );
		$settings_after_rejected_api = get_option( $settings_option );
		platasokin_assert_checkout_identity( array() !== $rejected_api->get_errors(), 'A rejected API URL reports an admin error' );
		platasokin_assert_checkout_identity( $stored_service_urls === $settings_after_rejected_api, 'A rejected API URL leaves saved settings unchanged' );
	}

	update_option( $settings_option, $stored_service_urls );
	$blank_api = platasokin_save_gateway_settings( '', $stored_service_urls['platasokin_redirect_url'] );
	platasokin_assert_checkout_identity( array() !== $blank_api->get_errors(), 'A blank API URL reports an admin error' );
	platasokin_assert_checkout_identity( $stored_service_urls === get_option( $settings_option ), 'A blank API URL leaves saved settings unchanged' );

	$blank_redirect = platasokin_save_gateway_settings( $stored_service_urls['platasokin_api_url'], '   ' );
	platasokin_assert_checkout_identity( array() !== $blank_redirect->get_errors(), 'A blank checkout URL reports an admin error' );
	platasokin_assert_checkout_identity( $stored_service_urls === get_option( $settings_option ), 'A blank checkout URL leaves saved settings unchanged' );

	$partial_save = new Platasokin_WC_Gateway();
	$partial_post = platasokin_gateway_settings_post(
		'https://payment-gateway.sokin.com/api/services/v1',
		'http://pay.sokin.com/sokinpay/customerPay'
	);
	$partial_post['woocommerce_sokinpay_gateway_platasokin_x_api_key'] = 'production-key-that-must-not-save';
	$partial_save->set_post_data( $partial_post );
	platasokin_assert_checkout_identity( false === $partial_save->process_admin_options(), 'One rejected URL rejects the whole settings save' );
	platasokin_assert_checkout_identity( array() !== $partial_save->get_errors(), 'One rejected URL reports an admin error before anything is saved' );
	platasokin_assert_checkout_identity( $stored_service_urls === get_option( $settings_option ), 'A rejected URL does not save the other submitted production settings' );

	include WP_PLUGIN_DIR . '/sokin-checkout/sokin-checkout.php';
	platasokin_assert_checkout_identity( function_exists( 'platasokin_duplicate_plugin_notice' ), 'A second load of Sokin Checkout does not redeclare its functions' );
} finally {
	update_option( $settings_option, $settings_before_url_save );
}
