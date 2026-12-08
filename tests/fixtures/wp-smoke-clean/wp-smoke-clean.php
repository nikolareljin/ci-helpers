<?php
/**
 * Plugin Name: CI Helpers Smoke Fixture
 * Description: A plugin that passes every rule of wp-smoke: it activates, registers two admin pages and a REST namespace, logs nothing and removes what it stored on uninstall.
 * Version: 1.0.0
 * Requires at least: 6.5
 * Requires PHP: 7.4
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: wp-smoke-clean
 *
 * @package wp-smoke-clean
 */

defined( 'ABSPATH' ) || exit;

/**
 * Stores an option and a transient, so smoke.uninstall has something that
 * uninstall.php must remove.
 */
function smoke_fixture_activate() {
	add_option( 'smoke_fixture_installed', '1' );
	set_transient( 'smoke_fixture_cache', 'warm', HOUR_IN_SECONDS );
}
register_activation_hook( __FILE__, 'smoke_fixture_activate' );

/**
 * Prints the body of both admin pages.
 */
function smoke_fixture_page() {
	echo '<div class="wrap"><h1>' . esc_html__( 'Smoke Fixture', 'wp-smoke-clean' ) . '</h1></div>';
}

/**
 * Registers a top-level page and one below Settings, so smoke.pages has a
 * page of each kind to load.
 */
function smoke_fixture_menu() {
	add_menu_page( 'Smoke Fixture', 'Smoke Fixture', 'manage_options', 'smoke-fixture', 'smoke_fixture_page' );
	add_submenu_page( 'options-general.php', 'Smoke Fixture Settings', 'Smoke Fixture', 'manage_options', 'smoke-fixture-settings', 'smoke_fixture_page' );
}
add_action( 'admin_menu', 'smoke_fixture_menu' );

/**
 * Registers smoke-fixture/v1/status, so smoke.rest has a namespace to ask.
 */
function smoke_fixture_routes() {
	register_rest_route(
		'smoke-fixture/v1',
		'/status',
		array(
			'methods'             => 'GET',
			'callback'            => static function () {
				return array( 'ok' => true );
			},
			'permission_callback' => '__return_true',
		)
	);
}
add_action( 'rest_api_init', 'smoke_fixture_routes' );
