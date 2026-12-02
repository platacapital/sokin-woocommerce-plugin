<?php
/**
 * Plugin Name: Sokin Checkout
 * Plugin URI:
 * Description: This plugin seamlessly integrates with your WooCommerce store, providing a secure and efficient way to process payments. Enable a variety of secure payment options, including credit cards and pay by bank.
 * Version: 1.1.6
 * Author: Sokin
 * Author URI:
 * Requires at least: 6.5
 * Requires Plugins: woocommerce
 * Requires PHP: 7.4
 * License: GPLv2 or later
 * License URI: http://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: sokin-checkout
 * Domain Path: /languages
 *
 * @package Platasokin
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

if ( ! function_exists( 'platasokin_legacy_plugin_basenames' ) ) {
	/**
	 * Plugin basenames of the pre-rename install.
	 *
	 * Those files declare the same globals with no function_exists() guard.
	 *
	 * @return string[]
	 */
	function platasokin_legacy_plugin_basenames() {
		return array( 'sokin-pay/sokin-pay.php' );
	}
}

if ( ! function_exists( 'platasokin_legacy_hold_marker' ) ) {
	/**
	 * Marker written into the paused legacy file.
	 *
	 * @return string
	 */
	function platasokin_legacy_hold_marker() {
		return 'sokin-checkout-legacy-hold';
	}
}

if ( ! function_exists( 'platasokin_strip_legacy_plugins' ) ) {
	/**
	 * Remove legacy basenames from an active_plugins list.
	 *
	 * @param mixed $plugins Active plugin list.
	 * @return mixed
	 */
	function platasokin_strip_legacy_plugins( $plugins ) {
		if ( ! is_array( $plugins ) ) {
			return $plugins;
		}

		return array_values( array_diff( $plugins, platasokin_legacy_plugin_basenames() ) );
	}
}

if ( ! function_exists( 'platasokin_make_shared_writable' ) ) {
	/**
	 * Let every account that runs WordPress reopen a guard file.
	 *
	 * WP-CLI often runs as root and would otherwise leave a root-owned lock.
	 *
	 * @param string $path File path.
	 */
	function platasokin_make_shared_writable( $path ) {
		if ( ! is_file( $path ) ) {
			return;
		}

		$mode = fileperms( $path );
		if ( false !== $mode && ( $mode & 0666 ) === 0666 ) {
			return;
		}

		if ( function_exists( 'posix_geteuid' ) ) {
			$owner = fileowner( $path );
			$euid  = posix_geteuid();
			if ( false === $owner || ( $euid !== $owner && 0 !== $euid ) ) {
				return;
			}
		}

		chmod( $path, 0666 );
	}
}

if ( ! function_exists( 'platasokin_legacy_process_is_running' ) ) {
	/**
	 * Whether a process id still exists.
	 *
	 * @param int $process_id Process id.
	 * @return bool
	 */
	function platasokin_legacy_process_is_running( $process_id ) {
		if ( $process_id <= 0 ) {
			return false;
		}

		if ( function_exists( 'posix_kill' ) ) {
			return posix_kill( $process_id, 0 );
		}

		return is_dir( '/proc/' . $process_id );
	}
}

if ( ! function_exists( 'platasokin_hold_legacy_plugin_file' ) ) {
	/**
	 * Pause one legacy main file until every request that paused it has finished.
	 *
	 * WordPress includes active plugins from a list captured before any plugin
	 * runs, and activate_plugin() includes the file before the activate hook.
	 * A request-counted pause is what stops that include from redeclaring
	 * functions. The original file is restored only when no request still
	 * holds it.
	 *
	 * @param string $basename Plugin basename.
	 */
	function platasokin_hold_legacy_plugin_file( $basename ) {
		$real      = wp_normalize_path( WP_PLUGIN_DIR . '/' . $basename );
		$held      = $real . '.sokin-checkout-held';
		$lock_path = $real . '.sokin-checkout-lock';
		$count_path = $real . '.sokin-checkout-holders';

		if ( ! is_file( $real ) && ! is_file( $held ) ) {
			return;
		}

		$directory = dirname( $real );
		if ( ! is_writable( $directory ) ) {
			return;
		}

		$lock = fopen( $lock_path, 'c' );
		if ( false === $lock || ! flock( $lock, LOCK_EX ) ) {
			if ( is_resource( $lock ) ) {
				fclose( $lock );
			}
			return;
		}
		platasokin_make_shared_writable( $lock_path );

		$contents = is_file( $real ) ? file_get_contents( $real, false, null, 0, 400 ) : '';
		$is_stub  = is_string( $contents ) && false !== strpos( $contents, platasokin_legacy_hold_marker() );
		if ( ! $is_stub && is_file( $real ) && is_writable( $real ) && ! is_file( $held ) ) {
			if ( rename( $real, $held ) ) {
				$stub  = "<?php\n// " . platasokin_legacy_hold_marker() . "\n";
				$stub .= "/**\n * Plugin Name: Sokin Pay\n * Description: Paused while Sokin Checkout is active.\n * Version: 1.1.6\n */\n";
				$stub .= "if ( ! defined( 'ABSPATH' ) ) {\n\texit;\n}\n";
				file_put_contents( $real, $stub );
			}
		}

		$holders = array();
		if ( is_file( $count_path ) ) {
			$decoded = json_decode( (string) file_get_contents( $count_path ), true );
			if ( is_array( $decoded ) ) {
				$holders = $decoded;
			}
		}

		$holders = array_values(
			array_filter(
				array_map( 'intval', $holders ),
				'platasokin_legacy_process_is_running'
			)
		);
		$holders[] = getmypid();
		file_put_contents( $count_path, wp_json_encode( array_values( array_unique( $holders ) ) ) );
		platasokin_make_shared_writable( $count_path );
		flock( $lock, LOCK_UN );
		fclose( $lock );

		register_shutdown_function( 'platasokin_restore_legacy_plugin_file', $real, $held, $lock_path, $count_path );
	}
}

if ( ! function_exists( 'platasokin_restore_legacy_plugin_file' ) ) {
	/**
	 * Restore a paused legacy file after the last holding request exits.
	 *
	 * @param string $real       Original path.
	 * @param string $held       Backup path.
	 * @param string $lock_path  Lock path.
	 * @param string $count_path Holder list path.
	 */
	function platasokin_restore_legacy_plugin_file( $real, $held, $lock_path, $count_path ) {
		$lock = fopen( $lock_path, 'c' );
		if ( false === $lock || ! flock( $lock, LOCK_EX ) ) {
			if ( is_resource( $lock ) ) {
				fclose( $lock );
			}
			return;
		}
		platasokin_make_shared_writable( $lock_path );

		$holders = array();
		if ( is_file( $count_path ) ) {
			$decoded = json_decode( (string) file_get_contents( $count_path ), true );
			if ( is_array( $decoded ) ) {
				$holders = $decoded;
			}
		}

		$holders = array_values(
			array_filter(
				array_map( 'intval', $holders ),
				static function ( $process_id ) {
					return getmypid() !== $process_id && platasokin_legacy_process_is_running( $process_id );
				}
			)
		);

		if ( array() === $holders ) {
			if ( is_file( $count_path ) ) {
				unlink( $count_path );
			}
			if ( is_file( $held ) ) {
				if ( is_file( $real ) ) {
					unlink( $real );
				}
				rename( $held, $real );
			}
		} else {
			file_put_contents( $count_path, wp_json_encode( $holders ) );
			platasokin_make_shared_writable( $count_path );
		}

		flock( $lock, LOCK_UN );
		fclose( $lock );
	}
}

if ( ! function_exists( 'platasokin_deactivate_legacy_plugins' ) ) {
	/**
	 * Drop legacy basenames from the active plugin options.
	 *
	 * @return bool Whether a legacy plugin was removed.
	 */
	function platasokin_deactivate_legacy_plugins() {
		$legacy  = platasokin_legacy_plugin_basenames();
		$active  = get_option( 'active_plugins', array() );
		$removed = false;

		if ( ! is_array( $active ) ) {
			$active = array();
		}

		$remaining = array_values( array_diff( $active, $legacy ) );
		if ( count( $remaining ) !== count( $active ) ) {
			update_option( 'active_plugins', $remaining );
			$removed = true;
		}

		if ( is_multisite() ) {
			$network = get_site_option( 'active_sitewide_plugins', array() );
			$checkout_basename = plugin_basename( __FILE__ );
			if ( is_array( $network ) && isset( $network[ $checkout_basename ] ) ) {
				$changed = false;
				foreach ( $legacy as $basename ) {
					if ( isset( $network[ $basename ] ) ) {
						unset( $network[ $basename ] );
						$changed = true;
					}
				}
				if ( $changed ) {
					update_site_option( 'active_sitewide_plugins', $network );
					$removed = true;
				}
			}
		}

		return $removed;
	}
}

if ( ! function_exists( 'platasokin_notice_on_legacy_activation' ) ) {
	/**
	 * Record an attempt to activate the legacy plugin.
	 *
	 * @param string $plugin Plugin basename.
	 */
	function platasokin_notice_on_legacy_activation( $plugin ) {
		if ( in_array( $plugin, platasokin_legacy_plugin_basenames(), true ) ) {
			set_transient( 'sokin_checkout_legacy_deactivated', '1', DAY_IN_SECONDS );
		}
	}
}

if ( ! function_exists( 'platasokin_legacy_replaced_notice' ) ) {
	/**
	 * Explain that the older plugin was deactivated.
	 */
	function platasokin_legacy_replaced_notice() {
		if ( ! get_transient( 'sokin_checkout_legacy_deactivated' ) || ! current_user_can( 'activate_plugins' ) ) {
			return;
		}

		echo '<div class="notice notice-warning is-dismissible"><p>';
		echo esc_html__( 'Sokin Pay was deactivated because Sokin Checkout replaces it. Saved payment settings are unchanged.', 'sokin-checkout' );
		echo '</p></div>';
	}
}

if ( ! function_exists( 'platasokin_guard_legacy_plugin' ) ) {
	/**
	 * Keep the legacy plugin from loading beside Sokin Checkout.
	 */
	function platasokin_guard_legacy_plugin() {
		static $done = false;
		if ( $done ) {
			return;
		}
		$done = true;

		foreach ( platasokin_legacy_plugin_basenames() as $basename ) {
			platasokin_hold_legacy_plugin_file( $basename );
		}

		if ( platasokin_deactivate_legacy_plugins() ) {
			set_transient( 'sokin_checkout_legacy_deactivated', '1', DAY_IN_SECONDS );
		}

		add_filter( 'option_active_plugins', 'platasokin_strip_legacy_plugins' );
		add_filter( 'pre_update_option_active_plugins', 'platasokin_strip_legacy_plugins' );
		add_action( 'activate_plugin', 'platasokin_notice_on_legacy_activation' );
		add_action( 'admin_notices', 'platasokin_legacy_replaced_notice' );
	}
}

platasokin_guard_legacy_plugin();

if ( defined( 'PLATASOKIN_VERSION' ) ) {
	return;
}

define( 'PLATASOKIN_VERSION', '1.1.6' );

if ( ! function_exists( 'platasokin_activate' ) ) {
	/**
	 * Plugin activation callback.
	 */
	function platasokin_activate() {
		require_once plugin_dir_path( __FILE__ ) . 'includes/class-platasokin-activator.php';
		Platasokin_Activator::activate();
	}
}

if ( ! function_exists( 'platasokin_register_gateway_styles' ) ) {
	/**
	 * Register front-end stylesheet.
	 */
	function platasokin_register_gateway_styles() {
	if ( ! function_exists( 'is_checkout' ) || ! is_checkout() ) {
		return;
	}

	wp_register_style(
		'platasokin_gateway_style',
		plugin_dir_url( __FILE__ ) . 'assets/css/style.css',
		array(),
		PLATASOKIN_VERSION,
		'all'
	);
		wp_enqueue_style( 'platasokin_gateway_style' );
	}
}

add_action( 'wp_enqueue_scripts', 'platasokin_register_gateway_styles' );

if ( ! function_exists( 'platasokin_register_gateway_scripts' ) ) {
	/**
	 * Register admin script for WooCommerce order screens.
	 *
	 * @param string $hook Current admin hook suffix.
	 */
	function platasokin_register_gateway_scripts( $hook ) {
	if ( 'post.php' !== $hook && 'post-new.php' !== $hook ) {
		return;
	}

	if ( function_exists( 'get_current_screen' ) ) {
		$screen = get_current_screen();
		if ( ! $screen || 'shop_order' !== $screen->post_type ) {
			return;
		}
	}

	wp_register_script(
		'platasokin_gateway_admin',
		plugin_dir_url( __FILE__ ) . 'includes/js/platasokin-admin-order.js',
		array( 'jquery' ),
		PLATASOKIN_VERSION,
		true
	);
	wp_enqueue_script( 'platasokin_gateway_admin' );

	// Register an inline-only style handle so per-order rules (e.g. hiding the
	// refund button on failed orders) can be attached via wp_add_inline_style
	// instead of echoing <style> tags from filters.
	wp_register_style( 'platasokin_gateway_admin_style', false, array(), PLATASOKIN_VERSION );
	wp_enqueue_style( 'platasokin_gateway_admin_style' );

	// phpcs:ignore WordPress.Security.NonceVerification.Recommended -- read-only screen parameter, no state change.
	$order_id = isset( $_GET['post'] ) ? absint( wp_unslash( $_GET['post'] ) ) : 0;
	if ( $order_id && function_exists( 'wc_get_order' ) ) {
		$order = wc_get_order( $order_id );
		if ( $order && 'failed' === $order->get_status() ) {
			wp_add_inline_style( 'platasokin_gateway_admin_style', '.button.refund-items{display:none;}' );
			}
		}
	}
}

add_action( 'admin_enqueue_scripts', 'platasokin_register_gateway_scripts' );

if ( ! function_exists( 'platasokin_deactivate' ) ) {
	/**
	 * Plugin deactivation callback.
	 */
	function platasokin_deactivate() {
		require_once plugin_dir_path( __FILE__ ) . 'includes/class-platasokin-deactivator.php';
		Platasokin_Deactivator::deactivate();
	}
}

register_activation_hook( __FILE__, 'platasokin_activate' );
register_deactivation_hook( __FILE__, 'platasokin_deactivate' );

require plugin_dir_path( __FILE__ ) . 'includes/class-platasokin-plugin.php';

if ( ! function_exists( 'platasokin_run' ) ) {
	/**
	 * Bootstrap plugin runtime (WooCommerce gateway is loaded from here).
	 */
	function platasokin_run() {
		require_once plugin_dir_path( __FILE__ ) . 'includes/class-platasokin-wc-gateway.php';
		$plugin = new Platasokin_Plugin();
		$plugin->run();
	}
}

platasokin_run();

if ( ! function_exists( 'platasokin_declare_cart_checkout_blocks_compatibility' ) ) {
	/**
	 * Declare compatibility with cart/checkout blocks.
	 */
	function platasokin_declare_cart_checkout_blocks_compatibility() {
		if ( class_exists( '\Automattic\WooCommerce\Utilities\FeaturesUtil' ) ) {
			\Automattic\WooCommerce\Utilities\FeaturesUtil::declare_compatibility( 'cart_checkout_blocks', __FILE__, true );
		}
	}
}

add_action( 'before_woocommerce_init', 'platasokin_declare_cart_checkout_blocks_compatibility' );

if ( ! function_exists( 'platasokin_register_blocks_payment_method_type' ) ) {
	/**
	 * Register Blocks checkout payment method type.
	 */
	function platasokin_register_blocks_payment_method_type() {
		if ( ! class_exists( 'Automattic\WooCommerce\Blocks\Payments\Integrations\AbstractPaymentMethodType' ) ) {
			return;
		}

		require_once plugin_dir_path( __FILE__ ) . 'includes/class-platasokin-blocks.php';

		add_action(
			'woocommerce_blocks_payment_method_type_registration',
			function ( Automattic\WooCommerce\Blocks\Payments\PaymentMethodRegistry $payment_method_registry ) {
				$payment_method_registry->register( new Platasokin_Blocks_Payment_Method() );
			}
		);
	}
}

add_action( 'woocommerce_blocks_loaded', 'platasokin_register_blocks_payment_method_type' );
