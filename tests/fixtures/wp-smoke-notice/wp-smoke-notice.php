<?php
/**
 * Plugin Name: CI Helpers Smoke Notice Fixture
 * Description: A plugin that wp-smoke must fail: it raises a PHP notice on every request, keeps an option after uninstall and registers no REST namespace.
 * Version: 1.0.0
 * Requires at least: 6.5
 * Requires PHP: 7.4
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: wp-smoke-notice
 *
 * @package wp-smoke-notice
 */

defined( 'ABSPATH' ) || exit;

/**
 * Stores an option that nothing removes: the plugin has no uninstall.php.
 */
function smoke_notice_activate() {
	add_option( 'smoke_notice_left_behind', '1' );
}
register_activation_hook( __FILE__, 'smoke_notice_activate' );

/**
 * The notice smoke.php-notices must report, with this file and line.
 */
function smoke_notice_raise() {
	// phpcs:ignore WordPress.PHP.DevelopmentFunctions.error_log_trigger_error -- the notice is the fixture.
	trigger_error( 'smoke-notice fixture: raised on init', E_USER_NOTICE );
}
add_action( 'init', 'smoke_notice_raise' );
