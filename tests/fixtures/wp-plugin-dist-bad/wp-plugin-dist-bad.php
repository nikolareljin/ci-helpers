<?php
/**
 * Plugin Name: CI Helpers Bad Dist Fixture
 * Description: A plugin whose .distignore lets the tests into the zip, so the payload check has a package to refuse.
 * Version: 1.2.0
 * Requires at least: 6.2
 * Requires PHP: 8.0
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: wp-plugin-dist-bad
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

require_once __DIR__ . '/includes/thing.php';
