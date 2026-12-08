<?php
/**
 * Plugin Name: CI Helpers Release Gate Fixture
 * Description: A plugin whose version sources all say 1.2.0, so the release gate has a consistent plugin to pass.
 * Version: 1.2.0
 * Requires at least: 6.2
 * Requires PHP: 8.0
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: wp-release-gate
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

define( 'WP_RELEASE_GATE_FIXTURE_VERSION', '1.2.0' );
