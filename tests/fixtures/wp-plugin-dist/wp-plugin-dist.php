<?php
/**
 * Plugin Name: CI Helpers Dist Fixture
 * Description: A plugin whose release zip holds only what ships, so the payload check has a clean package to pass.
 * Version: 1.2.0
 * Requires at least: 6.2
 * Requires PHP: 8.0
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: wp-plugin-dist
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

require_once __DIR__ . '/includes/thing.php';
