<?php
/**
 * Removes what the plugin stored.
 *
 * @package wp-smoke-clean
 */

defined( 'WP_UNINSTALL_PLUGIN' ) || exit;

delete_option( 'smoke_fixture_installed' );
delete_transient( 'smoke_fixture_cache' );
