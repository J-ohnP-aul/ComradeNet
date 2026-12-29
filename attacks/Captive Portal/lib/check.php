<?php
	require_once("authenticator.php");

	switch ($candidate_key_result) {
		# case "1": header("Location: /error.html"); break;
		case "2": header("Location: /final.html", true, 302); break;
		default: header("Location: /error.html", true, 302); break;
	}
	exit;
