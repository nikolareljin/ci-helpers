<?php
/**
 * Strings in every form make-pot extracts: plain, escaped, context, plural,
 * a translator comment and a placeholder.
 *
 * @package wp-pot
 */

defined( 'ABSPATH' ) || exit;

/**
 * Labels the fixture shows.
 *
 * @param int $count Number of items.
 * @return array
 */
function wp_pot_fixture_labels( $count ) {
	return array(
		__( 'Settings', 'wp-pot' ),
		__( 'Save changes', 'wp-pot' ),
		__( 'Reset to defaults', 'wp-pot' ),
		esc_html__( 'Nothing found.', 'wp-pot' ),
		esc_attr__( 'Search items', 'wp-pot' ),
		_x( 'Post', 'noun', 'wp-pot' ),
		_x( 'Post', 'verb', 'wp-pot' ),
		/* translators: %d: number of items. */
		sprintf( _n( '%d item', '%d items', $count, 'wp-pot' ), $count ),
		/* translators: %s: site name. */
		sprintf( __( 'Welcome to %s', 'wp-pot' ), get_bloginfo( 'name' ) ),
		__( 'Read the documentation', 'wp-pot' ),
		__( 'Another domain', 'other-domain' ),
	);
}
