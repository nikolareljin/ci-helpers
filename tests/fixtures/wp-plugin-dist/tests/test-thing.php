<?php
// Development only: .distignore keeps this directory out of the zip.
class Test_Thing extends WP_UnitTestCase {
	public function test_greeting() {
		$this->assertSame( 'Hello from the fixture', wp_plugin_dist_greeting() );
	}
}
