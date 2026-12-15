<?php
declare(strict_types=1);

// Copy to private/cf/config.php on the server; never place this file or the
// files it references under the public docroot.
return [
    'account_id' => 'CLOUDFLARE_ACCOUNT_ID',
    'zone_id' => 'CLOUDFLARE_ZONE_ID',
    'zone_name' => 'cytechremote.com',
    'api_token_file' => __DIR__ . '/cloudflare_token.txt',
    'enroll_key_hash_file' => __DIR__ . '/enroll_key_hash.txt',
    'state_file' => __DIR__ . '/state.json',
    'log_file' => __DIR__ . '/app.log',
    'service' => 'http://homeassistant:8123',
    'device_prefix' => 'cytech-',
    'first_number' => 100,
    'api_base' => 'https://api.cloudflare.com/client/v4',
];
