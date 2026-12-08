<?php
/**
 * Plugin Name: CI Helpers Deploy Fixture
 * Description: A plugin with no WordPress.org repository, so the deploy workflow has a package to build, check and not upload.
 * Version: 1.2.0
 * Requires at least: 6.2
 * Requires PHP: 8.0
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: ci-helpers-deploy-fixture
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

require_once __DIR__ . '/includes/greeting.php';
