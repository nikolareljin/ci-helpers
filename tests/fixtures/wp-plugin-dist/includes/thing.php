<?php
if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

function wp_plugin_dist_greeting() {
	return __( 'Hello from the fixture', 'wp-plugin-dist' );
}

function wp_plugin_dist_farewell() {
	return __( 'Goodbye from the fixture', 'wp-plugin-dist' );
}
