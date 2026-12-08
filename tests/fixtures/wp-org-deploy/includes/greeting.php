<?php
if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

function ci_helpers_deploy_fixture_greeting() {
	return __( 'Hello from the deploy fixture', 'ci-helpers-deploy-fixture' );
}
