<?php
/**
 * Plugin Name: CI Helpers Meta Fixture
 * Description: A plugin that meets every rule of the default meta-check, so the check has a clean plugin to pass.
 * Version: 1.2.0
 * Requires at least: 6.3
 * Requires PHP: 7.4
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: meta-fixture
 * Domain Path: /languages
 *
 * @package meta-fixture
 */

defined( 'ABSPATH' ) || exit;

/**
 * Label for the status line. A translatable string, so meta.pot has
 * something to require a template for.
 *
 * @return string
 */
function meta_fixture_status_label() {
	return __( 'Status service reachable', 'meta-fixture' );
}

/**
 * Whether the status service answers. A remote call, so
 * meta.external-services has something to require a readme section for.
 *
 * @return bool
 */
function meta_fixture_status_ok() {
	$response = wp_remote_get( 'https://example.com/status.json' );
	return ! is_wp_error( $response );
}
