<?php
if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

function wp_plugin_dist_bad_greeting() {
	return __( 'Hello from the fixture', 'wp-plugin-dist-bad' );
}

function wp_plugin_dist_bad_farewell() {
	return __( 'Goodbye from the fixture', 'wp-plugin-dist-bad' );
}
