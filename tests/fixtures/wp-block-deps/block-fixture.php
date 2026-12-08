<?php
/**
 * Plugin Name: Block Fixture
 * Description: Fixture for the block asset dependency self-test.
 * Version: 1.0.0
 * Requires at least: 6.5
 * Requires PHP: 7.4
 * License: GPLv2 or later
 * License URI: https://www.gnu.org/licenses/gpl-2.0.html
 * Text Domain: block-fixture
 *
 * @package block-fixture
 */

defined( 'ABSPATH' ) || exit;

/**
 * Registers the block from its built metadata. build/jsx/index.asset.php
 * lists react-jsx-runtime, as a build with a current @wordpress/scripts does,
 * and WordPress registers that handle from 6.6: on the 6.5 this header
 * declares, the editor script is dropped.
 */
function block_fixture_register() {
	register_block_type( __DIR__ . '/build/jsx' );
}
add_action( 'init', 'block_fixture_register' );
