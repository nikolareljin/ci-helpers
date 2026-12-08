<?php
/**
 * Removes what the plugin stored.
 *
 * @package meta-fixture
 */

defined( 'WP_UNINSTALL_PLUGIN' ) || exit;

delete_option( 'meta_fixture_status' );
