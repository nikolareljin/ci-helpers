<?php
/**
 * Reports of scripts/ci_wp_smoke.sh. The script copies this file into
 * wp-content/mu-plugins of its throwaway stack. It answers two admin requests
 * of a logged-in administrator, reads only, and does nothing on any other
 * request:
 *
 *   wp-admin/index.php?wp_smoke=pages
 *       The admin pages registered with add_menu_page() and
 *       add_submenu_page(), as paths below wp-admin/. Read in a real admin
 *       request: a plugin that loads its admin code only when is_admin() is
 *       true registers nothing under wp-cli.
 *   wp-admin/index.php?wp_smoke=leftovers&prefixes=<prefix>,<prefix>
 *       The names in the options table that start with a prefix, the
 *       transients (site transients and timeouts too) included.
 *
 * The answer is text/plain, one element per line:
 *   wp_smoke <report> begin
 *   page<TAB><path>            or   leftover<TAB><name>
 *   wp_smoke <report> end <count>
 * A path or name is printed as ASCII: any other byte becomes '?'. The caller
 * matches whole lines and compares the count, so text a plugin prints around
 * the report is not read as part of it.
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/**
 * The text as printable ASCII.
 *
 * @param string $text Any text.
 * @return string
 */
function wp_smoke_ascii( $text ) {
	return (string) preg_replace( '/[^\x20-\x7e]/', '?', (string) $text );
}

/**
 * The registered admin pages, as report lines.
 *
 * @return string[]
 */
function wp_smoke_pages() {
	global $_parent_pages;

	$lines = array();
	foreach ( (array) $_parent_pages as $slug => $parent ) {
		$slug = (string) $slug;
		$file = (string) strtok( $slug, '?' );
		if ( preg_match( '/^[A-Za-z0-9_-]+\.php$/', $file ) && file_exists( ABSPATH . 'wp-admin/' . $file ) ) {
			// A screen of core under the plugin's menu, such as a post type list.
			$path = $slug;
		} elseif ( $parent && ! isset( $_parent_pages[ $parent ] ) ) {
			// Below a core menu: options-general.php?page=<slug>, as menu_page_url() builds it.
			$path = $parent . ( false === strpos( (string) $parent, '?' ) ? '?' : '&' ) . 'page=' . rawurlencode( $slug );
		} else {
			$path = 'admin.php?page=' . rawurlencode( $slug );
		}
		$lines[] = "page\t" . wp_smoke_ascii( $path );
	}
	return $lines;
}

/**
 * The option names that start with one of the prefixes, as report lines.
 *
 * @param string[] $prefixes Option name prefixes.
 * @return string[]|null Null when the options table could not be read.
 */
function wp_smoke_leftovers( $prefixes ) {
	global $wpdb;

	$names = array();
	foreach ( $prefixes as $prefix ) {
		if ( '' === $prefix ) {
			continue;
		}
		foreach ( array( '', '_transient_', '_transient_timeout_', '_site_transient_', '_site_transient_timeout_' ) as $lead ) {
			$rows = $wpdb->get_col(
				$wpdb->prepare(
					"SELECT option_name FROM {$wpdb->options} WHERE option_name LIKE %s ORDER BY option_name",
					$wpdb->esc_like( $lead . $prefix ) . '%'
				)
			);
			if ( '' !== $wpdb->last_error ) {
				return null;
			}
			foreach ( (array) $rows as $row ) {
				$names[ (string) $row ] = true;
			}
		}
	}
	$lines = array();
	foreach ( array_keys( $names ) as $name ) {
		$lines[] = "leftover\t" . wp_smoke_ascii( $name );
	}
	return $lines;
}

/**
 * Answers ?wp_smoke=<report> for an administrator and ends the request.
 * Runs on admin_init, after admin_menu has built the menu.
 */
function wp_smoke_answer() {
	// phpcs:disable WordPress.Security.NonceVerification.Recommended -- read-only report in a throwaway stack.
	if ( ! isset( $_GET['wp_smoke'] ) || ! is_string( $_GET['wp_smoke'] ) || ! current_user_can( 'manage_options' ) ) {
		return;
	}
	// The report name printed below is one of these two literals, never the
	// request value.
	if ( 'pages' === $_GET['wp_smoke'] ) {
		$report = 'pages';
		$lines  = wp_smoke_pages();
	} elseif ( 'leftovers' === $_GET['wp_smoke'] ) {
		$report   = 'leftovers';
		$prefixes = isset( $_GET['prefixes'] ) && is_string( $_GET['prefixes'] ) ? explode( ',', wp_unslash( $_GET['prefixes'] ) ) : array();
		$lines    = wp_smoke_leftovers( $prefixes );
	} else {
		return;
	}
	// phpcs:enable
	if ( ! headers_sent() ) {
		header( 'Content-Type: text/plain; charset=us-ascii' );
	}
	if ( null === $lines ) {
		echo "wp_smoke {$report} failed\n";
		exit;
	}
	echo "\nwp_smoke {$report} begin\n";
	foreach ( $lines as $line ) {
		echo $line, "\n";
	}
	echo "wp_smoke {$report} end ", count( $lines ), "\n";
	exit;
}
add_action( 'admin_init', 'wp_smoke_answer', -PHP_INT_MAX );
