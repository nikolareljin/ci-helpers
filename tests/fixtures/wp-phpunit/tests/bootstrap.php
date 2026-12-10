<?php
define( 'WP_TESTS_LIB_DIR', getenv( 'WP_TESTS_DIR' ) ?: '/tmp/wordpress-tests-lib' );
require_once WP_TESTS_LIB_DIR . '/includes/functions.php';
tests_add_filter( 'muplugins_loaded', function () {
	require dirname( __DIR__ ) . '/my-plugin.php';
} );
require WP_TESTS_LIB_DIR . '/includes/bootstrap.php';
