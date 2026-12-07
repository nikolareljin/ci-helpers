<?php
// Development only: .distignore no longer lists this directory, so it ships.
class Test_Thing extends WP_UnitTestCase {
	public function test_greeting() {
		$this->assertSame( 'Hello from the fixture', wp_plugin_dist_bad_greeting() );
	}
}
