<?php
/**
 * wp_block_asset_deps.php: list every registered block type and report each
 * script or style handle of one that is not registered, or that depends,
 * directly or through other handles, on a handle that is not registered.
 *
 * Run by scripts/ci_wp_block_asset_deps.sh inside a loaded WordPress:
 *
 *   wp eval-file - <plugin-slug> < scripts/wp_block_asset_deps.php
 *
 * Output: one JSON document on stdout, one array element per line, so the
 * wrapper reads it line by line without a JSON parser:
 *
 *   {"tool":"wp_block_asset_deps","wp_version":"6.5.5","plugin":"my-plugin","active":true,"loaded":true,
 *   "blocks":[
 *   {"block":"my-plugin/chart","script_modules":0}
 *   ],
 *   "findings":[
 *   {"problem":"dependency","block":"my-plugin/chart","field":"editorScript","handle":"my-plugin-chart-editor-script","missing":"react-jsx-runtime","via":"my-plugin-chart-editor-script"}
 *   ],
 *   "block_count":1,"finding_count":1}
 *
 * active: the plugin is in the active plugins of the site or network. loaded:
 * one of its files was included in this request (false under wp-cli's
 * --skip-plugins). problem is "handle" (the block names a handle nothing registered; missing
 * repeats the handle) or "dependency" (missing is the unregistered handle,
 * via the chain of handles from the block's handle to the one that needs it).
 * field is the block.json name: editorScript, script, viewScript,
 * editorStyle, style or viewStyle.
 *
 * Every block type is listed, core's included: the wrapper keeps the ones
 * that are absent when the plugin is skipped. Script modules
 * (viewScriptModule) live in another registry: script_modules is how many a
 * block has, and they are not checked.
 *
 * Every value is printed as printable ASCII with '"' and '\' replaced by '?',
 * so no JSON string holds an escape. Nothing is written or changed in
 * WordPress. PHP 7.0 syntax, WordPress 5.0 or later.
 *
 * Only local variables and closures: wp eval-file runs this inside a method,
 * and a named function would collide with one of the same name in a plugin.
 */

if ( ! class_exists( 'WP_Block_Type_Registry' ) ) {
	fwrite( STDERR, "wp_block_asset_deps: WP_Block_Type_Registry not found (WordPress 5.0 or later is needed)\n" );
	exit( 1 );
}

$wpbad_slug = isset( $args[0] ) ? (string) $args[0] : '';

// The text as it may be printed: see the header.
$wpbad_clean = function ( $value, $max = 120 ) {
	$value = is_scalar( $value ) ? (string) $value : '';
	$value = (string) preg_replace( '/[^\x20-\x7E]|["\\\\]/', '?', $value );
	return substr( $value, 0, $max );
};

$wpbad_line = function ( $row ) {
	return json_encode( $row, JSON_UNESCAPED_SLASHES );
};

// Active on this site or network-wide. A plugin is named by its directory, or
// by its file without .php when it has none, as wp-cli names it.
$wpbad_active  = false;
$wpbad_plugins = (array) get_option( 'active_plugins', array() );
if ( is_multisite() ) {
	$wpbad_plugins = array_merge( $wpbad_plugins, array_keys( (array) get_site_option( 'active_sitewide_plugins', array() ) ) );
}
foreach ( $wpbad_plugins as $wpbad_file ) {
	$wpbad_file = (string) $wpbad_file;
	$wpbad_name = false !== strpos( $wpbad_file, '/' ) ? dirname( $wpbad_file ) : basename( $wpbad_file, '.php' );
	if ( '' !== $wpbad_slug && $wpbad_name === $wpbad_slug ) {
		$wpbad_active = true;
	}
}

// Loaded in this request: one of the plugin's files was included. wp-cli's
// --skip-plugins leaves the plugin in active_plugins and does not load it.
$wpbad_loaded = false;
if ( '' !== $wpbad_slug && defined( 'WP_PLUGIN_DIR' ) ) {
	$wpbad_roots = array( WP_PLUGIN_DIR . '/' . $wpbad_slug );
	if ( false !== realpath( $wpbad_roots[0] ) ) {
		$wpbad_roots[] = realpath( $wpbad_roots[0] );
	}
	foreach ( get_included_files() as $wpbad_file ) {
		$wpbad_file = wp_normalize_path( $wpbad_file );
		foreach ( $wpbad_roots as $wpbad_root ) {
			$wpbad_root = wp_normalize_path( $wpbad_root );
			if ( 0 === strpos( $wpbad_file, $wpbad_root . '/' ) || $wpbad_file === $wpbad_root . '.php' ) {
				$wpbad_loaded = true;
			}
		}
	}
}

// The handles of one field. WordPress 6.1 added the *_handles arrays; before
// it a block type held one handle per field.
$wpbad_handles = function ( $block_type, $new, $old ) {
	if ( isset( $block_type->$new ) && is_array( $block_type->$new ) ) {
		return $block_type->$new;
	}
	if ( ! property_exists( $block_type, $new ) && isset( $block_type->$old ) ) {
		return (array) $block_type->$old;
	}
	return array();
};

// Every unregistered handle reachable from $handle, as array( missing, via ).
// Each handle is visited once, so a dependency cycle ends.
$wpbad_walk = function ( $registry, $handle ) {
	$found = array();
	$seen  = array( $handle => true );
	$stack = array( array( $handle, $handle ) );
	while ( $stack ) {
		list( $current, $path ) = array_pop( $stack );
		$deps = isset( $registry->registered[ $current ]->deps ) ? (array) $registry->registered[ $current ]->deps : array();
		foreach ( $deps as $dep ) {
			if ( ! is_scalar( $dep ) ) {
				continue;
			}
			$dep = (string) $dep;
			if ( isset( $seen[ $dep ] ) ) {
				continue;
			}
			$seen[ $dep ] = true;
			if ( ! isset( $registry->registered[ $dep ] ) ) {
				$found[] = array( $dep, $path );
				continue;
			}
			$stack[] = array( $dep, $path . ' > ' . $dep );
		}
	}
	return $found;
};

$wpbad_scripts = wp_scripts();
$wpbad_styles  = wp_styles();
$wpbad_fields  = array(
	array( 'editorScript', 'editor_script_handles', 'editor_script', $wpbad_scripts ),
	array( 'script', 'script_handles', 'script', $wpbad_scripts ),
	array( 'viewScript', 'view_script_handles', 'view_script', $wpbad_scripts ),
	array( 'editorStyle', 'editor_style_handles', 'editor_style', $wpbad_styles ),
	array( 'style', 'style_handles', 'style', $wpbad_styles ),
	array( 'viewStyle', 'view_style_handles', 'view_style', $wpbad_styles ),
);

$wpbad_types = WP_Block_Type_Registry::get_instance()->get_all_registered();
ksort( $wpbad_types, SORT_STRING );

$wpbad_blocks   = array();
$wpbad_findings = array();
foreach ( $wpbad_types as $wpbad_block => $wpbad_type ) {
	$wpbad_modules = 0;
	if ( isset( $wpbad_type->view_script_module_ids ) && is_array( $wpbad_type->view_script_module_ids ) ) {
		$wpbad_modules = count( $wpbad_type->view_script_module_ids );
	}
	$wpbad_blocks[] = $wpbad_line(
		array(
			'block'          => $wpbad_clean( $wpbad_block ),
			'script_modules' => $wpbad_modules,
		)
	);
	foreach ( $wpbad_fields as $wpbad_field ) {
		list( $wpbad_label, $wpbad_new, $wpbad_old, $wpbad_registry ) = $wpbad_field;
		foreach ( $wpbad_handles( $wpbad_type, $wpbad_new, $wpbad_old ) as $wpbad_handle ) {
			if ( ! is_scalar( $wpbad_handle ) || '' === (string) $wpbad_handle ) {
				continue;
			}
			$wpbad_handle = (string) $wpbad_handle;
			if ( ! isset( $wpbad_registry->registered[ $wpbad_handle ] ) ) {
				$wpbad_findings[] = $wpbad_line(
					array(
						'problem' => 'handle',
						'block'   => $wpbad_clean( $wpbad_block ),
						'field'   => $wpbad_label,
						'handle'  => $wpbad_clean( $wpbad_handle ),
						'missing' => $wpbad_clean( $wpbad_handle ),
						'via'     => '',
					)
				);
				continue;
			}
			foreach ( $wpbad_walk( $wpbad_registry, $wpbad_handle ) as $wpbad_miss ) {
				$wpbad_findings[] = $wpbad_line(
					array(
						'problem' => 'dependency',
						'block'   => $wpbad_clean( $wpbad_block ),
						'field'   => $wpbad_label,
						'handle'  => $wpbad_clean( $wpbad_handle ),
						'missing' => $wpbad_clean( $wpbad_miss[0] ),
						'via'     => $wpbad_clean( $wpbad_miss[1], 240 ),
					)
				);
			}
		}
	}
}

// A leading newline: a notice printed before this must not share the line.
echo "\n" . '{"tool":"wp_block_asset_deps","wp_version":"' . $wpbad_clean( isset( $GLOBALS['wp_version'] ) ? $GLOBALS['wp_version'] : '' )
	. '","plugin":"' . $wpbad_clean( $wpbad_slug ) . '","active":' . ( $wpbad_active ? 'true' : 'false' ) . ',"loaded":' . ( $wpbad_loaded ? 'true' : 'false' ) . ",\n";
echo '"blocks":[' . "\n" . implode( ",\n", $wpbad_blocks ) . ( $wpbad_blocks ? "\n" : '' ) . "],\n";
echo '"findings":[' . "\n" . implode( ",\n", $wpbad_findings ) . ( $wpbad_findings ? "\n" : '' ) . "],\n";
echo '"block_count":' . count( $wpbad_blocks ) . ',"finding_count":' . count( $wpbad_findings )
	. "}\n";
