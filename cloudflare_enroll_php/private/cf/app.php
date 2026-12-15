<?php
declare(strict_types=1);

/**
 * PHP port of cloudflare_enroll_server.py for shared hosting.
 *
 * Deployed as docroot/cf.php and called as https://ai.cytech.biz/cf.php.
 * Endpoints:
 *   GET  /cf.php                    health
 *   POST /cf.php                    enroll (Authorization: Bearer <enroll-key>)
 *        {"instance_id": "<uuid>", "requested_device_id": "<optional>"}
 *   POST /cf.php?action=heartbeat   same auth; {"instance_id": "..."}
 *
 * If a rewrite later exposes /cf/v1/{health,enroll,heartbeat}, those paths are
 * accepted too.
 *
 * The Cloudflare API token lives only in a private file. The enrollment key is
 * stored only as its SHA-256 hash. Neither is ever logged or returned.
 */

const CYTECH_CF_MAX_BODY = 65536;
const CYTECH_CF_INSTANCE_RE = '/^[A-Za-z0-9_-]{8,64}$/D';
const CYTECH_CF_DEVICE_RE = '/^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$/D';
const CYTECH_CF_RESERVED_IDS = [
    'www', 'api', 'admin', 'support', 'status', 'mail', 'smtp', 'imap',
    'cloudflare', 'cytech', 'homeassistant', 'remote', 'vpn', 'ssh',
];

final class CytechCfEnrollError extends Exception
{
    public int $status;

    public function __construct(int $status, string $message)
    {
        parent::__construct($message);
        $this->status = $status;
    }
}

final class CytechCfApiError extends Exception
{
    public int $status;

    public function __construct(int $status, string $message)
    {
        parent::__construct($message);
        $this->status = $status;
    }
}

final class CytechCfConfigError extends Exception
{
}

function cytech_cf_utc_now(): string
{
    return gmdate('Y-m-d\TH:i:s\Z');
}

function cytech_cf_log(?string $file, string $message): void
{
    $line = cytech_cf_utc_now() . ' cloudflare-enroll: ' . $message . "\n";
    if (is_string($file) && $file !== '') {
        @file_put_contents($file, $line, FILE_APPEND | LOCK_EX);
        return;
    }
    error_log(rtrim($line));
}

function cytech_cf_read_secret_file(mixed $path, string $label): string
{
    if (!is_string($path) || trim($path) === '') {
        throw new CytechCfConfigError($label . ' file is not configured');
    }
    $path = trim($path);
    if (!is_readable($path)) {
        throw new CytechCfConfigError($label . ' file is not readable');
    }
    $value = trim((string) @file_get_contents($path));
    if ($value === '') {
        throw new CytechCfConfigError($label . ' file is empty');
    }
    return $value;
}

function cytech_cf_load_config(): array
{
    $configPath = __DIR__ . '/config.php';
    if (!is_readable($configPath)) {
        throw new CytechCfConfigError('private/cf/config.php is missing');
    }
    try {
        $loaded = require $configPath;
    } catch (Throwable $exc) {
        throw new CytechCfConfigError(
            'config.php could not be loaded (' . get_class($exc) . ')'
        );
    }
    if (!is_array($loaded)) {
        throw new CytechCfConfigError('config.php must return an array');
    }

    $cfg = array_merge([
        'account_id' => '',
        'zone_id' => '',
        'zone_name' => 'cytechremote.com',
        'api_token_file' => __DIR__ . '/cloudflare_token.txt',
        'enroll_key_hash_file' => __DIR__ . '/enroll_key_hash.txt',
        'state_file' => __DIR__ . '/state.json',
        'log_file' => __DIR__ . '/app.log',
        'service' => 'http://homeassistant:8123',
        'device_prefix' => 'cytech-',
        'first_number' => 100,
        'api_base' => 'https://api.cloudflare.com/client/v4',
    ], $loaded);

    foreach (['account_id', 'zone_id'] as $key) {
        $value = is_string($cfg[$key]) ? trim($cfg[$key]) : '';
        if ($value === '' || preg_match('/^[A-Za-z0-9_-]+$/D', $value) !== 1) {
            throw new CytechCfConfigError($key . ' is missing or invalid');
        }
        $cfg[$key] = $value;
    }

    $cfg['api_token'] = cytech_cf_read_secret_file(
        $cfg['api_token_file'],
        'Cloudflare API token'
    );

    $hash = is_string($cfg['enroll_key_hash'] ?? null)
        ? trim((string) $cfg['enroll_key_hash'])
        : '';
    if ($hash === '') {
        $hash = cytech_cf_read_secret_file(
            $cfg['enroll_key_hash_file'],
            'enrollment key hash'
        );
    }
    if (preg_match('/^[0-9a-fA-F]{64}$/D', $hash) !== 1) {
        throw new CytechCfConfigError(
            'enrollment key hash must be 64 hex characters'
        );
    }
    $cfg['enroll_key_hash'] = strtolower($hash);
    unset($cfg['enroll_key_hash_file']);

    $zoneName = strtolower(trim((string) $cfg['zone_name']));
    $zoneName = rtrim($zoneName, '.');
    if ($zoneName === ''
        || preg_match('/^[a-z0-9.-]+$/D', $zoneName) !== 1
        || str_contains($zoneName, '..')) {
        throw new CytechCfConfigError('zone_name is invalid');
    }
    $cfg['zone_name'] = $zoneName;

    $cfg['device_prefix'] = strtolower(trim((string) $cfg['device_prefix']));
    if ($cfg['device_prefix'] !== ''
        && preg_match('/^[a-z0-9-]+$/D', $cfg['device_prefix']) !== 1) {
        throw new CytechCfConfigError(
            'device_prefix may only contain lowercase letters, digits and hyphens'
        );
    }
    $cfg['service'] = trim((string) $cfg['service']);
    if ($cfg['service'] === '') {
        throw new CytechCfConfigError('service is missing');
    }
    $cfg['api_base'] = rtrim(trim((string) $cfg['api_base']), '/');
    if ($cfg['api_base'] === '') {
        throw new CytechCfConfigError('api_base is missing');
    }
    if (!is_numeric($cfg['first_number']) || (int) $cfg['first_number'] < 1) {
        throw new CytechCfConfigError('first_number must be a positive integer');
    }
    $cfg['first_number'] = (int) $cfg['first_number'];

    if (!is_string($cfg['state_file']) || trim($cfg['state_file']) === '') {
        throw new CytechCfConfigError('state_file is missing');
    }
    $cfg['state_file'] = trim($cfg['state_file']);
    if (!is_string($cfg['log_file'])) {
        $cfg['log_file'] = '';
    } else {
        $cfg['log_file'] = trim($cfg['log_file']);
    }

    return $cfg;
}

function cytech_cf_api_request(
    array $cfg,
    string $method,
    string $path,
    ?array $payload = null
): mixed {
    $headers = [
        'Authorization: Bearer ' . $cfg['api_token'],
        'Accept: application/json',
    ];
    $body = null;
    if ($payload !== null) {
        $encoded = json_encode($payload, JSON_UNESCAPED_SLASHES);
        if ($encoded === false) {
            throw new CytechCfApiError(
                500,
                'could not encode Cloudflare API request'
            );
        }
        $body = $encoded;
        $headers[] = 'Content-Type: application/json';
    }

    $url = rtrim($cfg['api_base'], '/') . $path;
    $ch = curl_init($url);
    if ($ch === false) {
        throw new CytechCfApiError(502, 'Cloudflare API request failed (curl init)');
    }
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_CUSTOMREQUEST => $method,
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_CONNECTTIMEOUT => 10,
        CURLOPT_TIMEOUT => 25,
        CURLOPT_FOLLOWLOCATION => false,
    ]);
    if ($body !== null) {
        curl_setopt($ch, CURLOPT_POSTFIELDS, $body);
    }
    $raw = curl_exec($ch);
    $errno = curl_errno($ch);
    $status = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);

    if ($raw === false || $errno !== 0) {
        throw new CytechCfApiError(
            502,
            'Cloudflare API request failed (curl error ' . $errno . ')'
        );
    }

    $decoded = json_decode((string) $raw, true);
    if ($status < 200 || $status >= 300) {
        $message = 'HTTP ' . $status;
        if (is_array($decoded) && isset($decoded['errors']) && is_array($decoded['errors'])) {
            $parts = [];
            foreach (array_slice($decoded['errors'], 0, 3) as $item) {
                if (is_array($item)) {
                    $parts[] = (string) ($item['code'] ?? '') . ': '
                        . (string) ($item['message'] ?? '');
                }
            }
            if ($parts !== []) {
                $message .= ' (' . implode('; ', $parts) . ')';
            }
        }
        throw new CytechCfApiError(502, $message);
    }
    if (!is_array($decoded) || ($decoded['success'] ?? null) !== true) {
        throw new CytechCfApiError(502, 'Cloudflare API returned an error');
    }
    return $decoded['result'] ?? null;
}

final class CytechCfStore
{
    private array $cfg;
    private string $path;
    private array $state;
    /** @var resource|null */
    private $lock = null;

    public function __construct(array $cfg)
    {
        $this->cfg = $cfg;
        $this->path = (string) $cfg['state_file'];

        $dir = dirname($this->path);
        if (!is_dir($dir) && !@mkdir($dir, 0700, true) && !is_dir($dir)) {
            throw new RuntimeException('state directory is unavailable');
        }
        $lockPath = $this->path . '.lock';
        $lock = @fopen($lockPath, 'c');
        if ($lock === false) {
            throw new RuntimeException('could not open state lock');
        }
        @chmod($lockPath, 0600);
        if (!@flock($lock, LOCK_EX)) {
            fclose($lock);
            throw new RuntimeException('could not lock state');
        }
        $this->lock = $lock;

        try {
            $this->state = $this->loadState();
        } catch (Throwable $exc) {
            $this->close();
            throw $exc;
        }
    }

    public function close(): void
    {
        if (is_resource($this->lock)) {
            @flock($this->lock, LOCK_UN);
            fclose($this->lock);
        }
        $this->lock = null;
    }

    private function log(string $message): void
    {
        cytech_cf_log($this->cfg['log_file'] ?? '', $message);
    }

    private function loadState(): array
    {
        $state = [
            'version' => 1,
            'next_number' => (int) $this->cfg['first_number'],
            'instances' => [],
            'hostnames' => [],
        ];
        if ($this->path !== '' && is_file($this->path)) {
            $raw = @file_get_contents($this->path);
            if ($raw === false) {
                throw new CytechCfConfigError('could not read state file');
            }
            $loaded = json_decode($raw, true);
            if (!is_array($loaded)) {
                throw new CytechCfConfigError('state file is not valid JSON');
            }
            if (isset($loaded['next_number']) && is_numeric($loaded['next_number'])) {
                $state['next_number'] = (int) $loaded['next_number'];
            }
            if (isset($loaded['instances']) && is_array($loaded['instances'])) {
                $state['instances'] = $loaded['instances'];
            }
            if (isset($loaded['hostnames']) && is_array($loaded['hostnames'])) {
                $state['hostnames'] = $loaded['hostnames'];
            }
        }
        if ($state['next_number'] < 1) {
            $state['next_number'] = (int) $this->cfg['first_number'];
        }
        return $state;
    }

    private function save(): void
    {
        if ($this->path === '') {
            return;
        }
        $out = $this->state;
        $out['instances'] = (object) $this->state['instances'];
        $out['hostnames'] = (object) $this->state['hostnames'];
        $json = json_encode($out, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
        if ($json === false) {
            throw new RuntimeException('could not encode state');
        }
        $tmp = $this->path . '.tmp.' . getmypid() . '.' . bin2hex(random_bytes(4));
        if (@file_put_contents($tmp, $json . "\n", LOCK_EX) === false) {
            throw new RuntimeException('could not write state');
        }
        @chmod($tmp, 0600);
        if (!@rename($tmp, $this->path)) {
            @unlink($tmp);
            throw new RuntimeException('could not replace state');
        }
    }

    private function fqdn(string $deviceId): string
    {
        return $deviceId . '.' . $this->cfg['zone_name'];
    }

    private function allocateDeviceId(string $requested, string $instanceId): string
    {
        $requested = strtolower(trim($requested));
        if ($requested !== '') {
            if (preg_match(CYTECH_CF_DEVICE_RE, $requested) !== 1) {
                throw new CytechCfEnrollError(
                    400,
                    'requested_device_id is not a valid hostname label'
                );
            }
            if (in_array($requested, CYTECH_CF_RESERVED_IDS, true)) {
                throw new CytechCfEnrollError(409, 'requested_device_id is reserved');
            }
            $fqdn = $this->fqdn($requested);
            $owner = $this->state['hostnames'][$fqdn] ?? '';
            if ($owner !== '' && (string) $owner !== $instanceId) {
                throw new CytechCfEnrollError(
                    409,
                    'requested_device_id is already assigned'
                );
            }
            foreach ($this->state['instances'] as $iid => $record) {
                if ((string) $iid !== $instanceId
                    && is_array($record)
                    && (string) ($record['device_id'] ?? '') === $requested) {
                    throw new CytechCfEnrollError(
                        409,
                        'requested_device_id is already assigned'
                    );
                }
            }
            return $requested;
        }

        $number = (int) $this->state['next_number'];
        for ($i = 0; $i < 1000000; $i++) {
            $candidate = $this->cfg['device_prefix'] . $number;
            $number++;
            if (preg_match(CYTECH_CF_DEVICE_RE, $candidate) !== 1) {
                continue;
            }
            $fqdn = $this->fqdn($candidate);
            if (isset($this->state['hostnames'][$fqdn])) {
                continue;
            }
            $taken = false;
            foreach ($this->state['instances'] as $record) {
                if (is_array($record)
                    && (string) ($record['device_id'] ?? '') === $candidate) {
                    $taken = true;
                    break;
                }
            }
            if ($taken) {
                continue;
            }
            $this->state['next_number'] = $number;
            return $candidate;
        }
        throw new CytechCfEnrollError(500, 'no free device ids');
    }

    private function configureTunnel(string $tunnelId, string $hostname): void
    {
        $ingress = [
            ['hostname' => $hostname, 'service' => $this->cfg['service']],
            ['service' => 'http_status:404'],
        ];
        cytech_cf_api_request(
            $this->cfg,
            'PUT',
            '/accounts/' . rawurlencode($this->cfg['account_id'])
                . '/cfd_tunnel/' . rawurlencode($tunnelId) . '/configurations',
            ['config' => ['ingress' => $ingress]]
        );
    }

    private function ensureDns(string $hostname, string $tunnelId): string
    {
        $target = strtolower($tunnelId . '.cfargotunnel.com');
        $query = http_build_query(
            ['type' => 'CNAME', 'name' => $hostname],
            '',
            '&',
            PHP_QUERY_RFC3986
        );
        $listPath = '/zones/' . rawurlencode($this->cfg['zone_id'])
            . '/dns_records?' . $query;

        $existing = cytech_cf_api_request($this->cfg, 'GET', $listPath);
        if (is_array($existing)) {
            foreach ($existing as $record) {
                if (!is_array($record)) {
                    continue;
                }
                if (strtolower((string) ($record['name'] ?? '')) === $hostname
                    && strtoupper((string) ($record['type'] ?? '')) === 'CNAME') {
                    $content = strtolower(
                        rtrim((string) ($record['content'] ?? ''), '.')
                    );
                    if ($content !== $target) {
                        throw new CytechCfEnrollError(
                            409,
                            'DNS name already points somewhere else'
                        );
                    }
                    return (string) ($record['id'] ?? '');
                }
            }
        }

        try {
            $created = cytech_cf_api_request(
                $this->cfg,
                'POST',
                '/zones/' . rawurlencode($this->cfg['zone_id']) . '/dns_records',
                [
                    'type' => 'CNAME',
                    'name' => $hostname,
                    'content' => $target,
                    'proxied' => true,
                    'ttl' => 1,
                ]
            );
        } catch (CytechCfApiError $exc) {
            $existing = cytech_cf_api_request($this->cfg, 'GET', $listPath);
            if (is_array($existing)) {
                foreach ($existing as $record) {
                    if (!is_array($record)) {
                        continue;
                    }
                    if (strtolower((string) ($record['name'] ?? '')) === $hostname
                        && strtolower(
                            rtrim((string) ($record['content'] ?? ''), '.')
                        ) === $target) {
                        return (string) ($record['id'] ?? '');
                    }
                }
            }
            throw $exc;
        }
        if (!is_array($created)) {
            return '';
        }
        return (string) ($created['id'] ?? '');
    }

    private function publicRecord(array $record): array
    {
        return [
            'ok' => true,
            'provider' => 'cloudflare',
            'instance_id' => (string) $record['instance_id'],
            'device_id' => (string) $record['device_id'],
            'hostname' => (string) $record['hostname'],
            'fqdn' => (string) $record['hostname'],
            'tunnel_id' => (string) $record['tunnel_id'],
            'tunnel_token' => (string) $record['tunnel_token'],
            'service' => $this->cfg['service'],
            'created_at' => (string) ($record['created_at'] ?? ''),
        ];
    }

    public function enroll(string $instanceId, string $requestedDeviceId): array
    {
        $now = cytech_cf_utc_now();
        $existing = $this->state['instances'][$instanceId] ?? null;

        if (!is_array($existing)) {
            $deviceId = $this->allocateDeviceId($requestedDeviceId, $instanceId);
            $hostname = $this->fqdn($deviceId);
            $result = cytech_cf_api_request(
                $this->cfg,
                'POST',
                '/accounts/' . rawurlencode($this->cfg['account_id'])
                    . '/cfd_tunnel',
                ['name' => $deviceId, 'config_src' => 'cloudflare']
            );
            if (!is_array($result)) {
                $result = [];
            }
            $tunnelId = is_scalar($result['id'] ?? null)
                ? (string) $result['id']
                : '';
            $tunnelToken = is_scalar($result['token'] ?? null)
                ? (string) $result['token']
                : '';
            if ($tunnelId === '' || $tunnelToken === '') {
                throw new CytechCfEnrollError(
                    502,
                    'Cloudflare tunnel creation returned no id/token'
                );
            }
            $record = [
                'instance_id' => $instanceId,
                'device_id' => $deviceId,
                'hostname' => $hostname,
                'tunnel_id' => $tunnelId,
                'tunnel_token' => $tunnelToken,
                'dns_record_id' => '',
                'status' => 'pending',
                'created_at' => $now,
                'updated_at' => $now,
                'last_seen' => $now,
            ];
            $this->state['instances'][$instanceId] = $record;
            $this->state['hostnames'][$hostname] = $instanceId;
            // Persist the tunnel token before any other API call so a retry
            // can never create an orphan tunnel.
            $this->save();
            $this->log(
                'allocated ' . $hostname . ' for ' . $instanceId
                . ' (tunnel ' . $tunnelId . ')'
            );
        } else {
            $record = $existing;
            $wanted = strtolower(trim($requestedDeviceId));
            if ($requestedDeviceId !== ''
                && $wanted !== ''
                && $wanted !== (string) ($record['device_id'] ?? '')) {
                $this->log(
                    'ignoring requested_device_id for existing instance '
                    . $instanceId
                );
            }
        }

        if ((string) ($record['dns_record_id'] ?? '') === '') {
            $this->configureTunnel(
                (string) $record['tunnel_id'],
                (string) $record['hostname']
            );
            $record['dns_record_id'] = $this->ensureDns(
                (string) $record['hostname'],
                (string) $record['tunnel_id']
            );
        }
        $record['status'] = 'active';
        $record['updated_at'] = $now;
        $record['last_seen'] = $now;
        $this->state['instances'][$instanceId] = $record;
        $this->save();
        return $this->publicRecord($record);
    }

    public function heartbeat(string $instanceId): array
    {
        $record = $this->state['instances'][$instanceId] ?? null;
        if (!is_array($record)) {
            throw new CytechCfEnrollError(404, 'unknown instance');
        }
        $record['last_seen'] = cytech_cf_utc_now();
        $this->state['instances'][$instanceId] = $record;
        $this->save();
        return [
            'ok' => true,
            'instance_id' => $instanceId,
            'device_id' => (string) ($record['device_id'] ?? ''),
            'hostname' => (string) ($record['hostname'] ?? ''),
        ];
    }
}

function cytech_cf_is_authorized(array $cfg): bool
{
    $supplied = '';
    $header = (string) ($_SERVER['HTTP_AUTHORIZATION']
        ?? $_SERVER['REDIRECT_HTTP_AUTHORIZATION']
        ?? '');
    if (stripos($header, 'bearer ') === 0) {
        $supplied = trim(substr($header, 7));
    } else {
        $keyHeader = $_SERVER['HTTP_X_CYTECH_ENROLL_KEY'] ?? '';
        if (is_string($keyHeader)) {
            $supplied = trim($keyHeader);
        }
    }
    if ($supplied === '') {
        return false;
    }
    return hash_equals($cfg['enroll_key_hash'], hash('sha256', $supplied));
}

function cytech_cf_read_json_body(): array
{
    $lengthHeader = $_SERVER['CONTENT_LENGTH']
        ?? $_SERVER['HTTP_CONTENT_LENGTH']
        ?? '';
    if ($lengthHeader !== '') {
        if (preg_match('/^\d+$/D', (string) $lengthHeader) !== 1) {
            throw new CytechCfEnrollError(400, 'invalid Content-Length');
        }
        if ((int) $lengthHeader > CYTECH_CF_MAX_BODY) {
            throw new CytechCfEnrollError(413, 'request body too large');
        }
    }
    $raw = file_get_contents('php://input');
    if (!is_string($raw)) {
        $raw = '';
    }
    if (strlen($raw) > CYTECH_CF_MAX_BODY) {
        throw new CytechCfEnrollError(413, 'request body too large');
    }
    $trimmed = ltrim($raw);
    if ($trimmed === '' || $trimmed[0] !== '{') {
        throw new CytechCfEnrollError(400, 'request body must be a JSON object');
    }
    $payload = json_decode($raw, true);
    if (!is_array($payload) || json_last_error() !== JSON_ERROR_NONE) {
        throw new CytechCfEnrollError(400, 'request body must be JSON');
    }
    return $payload;
}

function cytech_cf_payload_string(array $payload, string $key): string
{
    $value = $payload[$key] ?? '';
    if (is_string($value)) {
        return trim($value);
    }
    if (is_int($value) || is_float($value)) {
        return trim((string) $value);
    }
    return '';
}

function cytech_cf_handle(array $cfg, string $method, string $route): array
{
    if ($route === 'health') {
        if ($method !== 'GET') {
            return [405, ['ok' => false, 'error' => 'method not allowed']];
        }
        return [200, ['ok' => true, 'service' => 'cytech-enroll']];
    }

    if ($route === 'enroll' || $route === 'heartbeat') {
        if ($method !== 'POST') {
            return [405, ['ok' => false, 'error' => 'method not allowed']];
        }
        if (!cytech_cf_is_authorized($cfg)) {
            cytech_cf_log($cfg['log_file'] ?? '', $route . ': unauthorized');
            return [401, ['ok' => false, 'error' => 'unauthorized']];
        }
        $payload = cytech_cf_read_json_body();
        $instanceId = cytech_cf_payload_string($payload, 'instance_id');
        if (preg_match(CYTECH_CF_INSTANCE_RE, $instanceId) !== 1) {
            throw new CytechCfEnrollError(
                400,
                'instance_id is missing or invalid'
            );
        }

        $store = new CytechCfStore($cfg);
        try {
            if ($route === 'enroll') {
                $requested = cytech_cf_payload_string(
                    $payload,
                    'requested_device_id'
                );
                return [200, $store->enroll($instanceId, $requested)];
            }
            return [200, $store->heartbeat($instanceId)];
        } finally {
            $store->close();
        }
    }

    return [404, ['ok' => false, 'error' => 'not found']];
}

function cytech_cf_respond(int $status, array $payload): void
{
    http_response_code($status);
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    $body = json_encode($payload, JSON_UNESCAPED_SLASHES);
    if ($body === false) {
        http_response_code(500);
        $body = '{"ok":false,"error":"internal server error"}';
    }
    echo $body;
}

function cytech_cf_run(): void
{
    ini_set('display_errors', '0');
    ini_set('log_errors', '1');
    error_reporting(E_ALL);

    $method = strtoupper((string) ($_SERVER['REQUEST_METHOD'] ?? 'GET'));
    $path = parse_url((string) ($_SERVER['REQUEST_URI'] ?? '/'), PHP_URL_PATH);
    if (!is_string($path) || $path === '') {
        $path = '/';
    }
    $route = null;
    if (preg_match('#/v1/(health|enroll|heartbeat)$#', $path, $matches) === 1) {
        $route = $matches[1];
    } elseif (preg_match('#/(cf\.php|cf/index\.php|cf/)$#', $path) === 1) {
        if ($method === 'GET') {
            $route = 'health';
        } elseif ($method === 'POST') {
            $action = (string) ($_GET['action'] ?? '');
            $route = $action === 'heartbeat' ? 'heartbeat' : 'enroll';
        } else {
            $route = 'enroll';
        }
    }

    $cfg = null;
    try {
        $cfg = cytech_cf_load_config();
        if ($cfg['log_file'] !== '') {
            ini_set('error_log', $cfg['log_file']);
        }
        if ($route === null) {
            [$status, $response] = [404, ['ok' => false, 'error' => 'not found']];
        } else {
            [$status, $response] = cytech_cf_handle($cfg, $method, $route);
        }
    } catch (CytechCfEnrollError $exc) {
        $status = $exc->status;
        $response = ['ok' => false, 'error' => $exc->getMessage()];
    } catch (CytechCfApiError $exc) {
        cytech_cf_log(
            $cfg['log_file'] ?? '',
            'Cloudflare API error: ' . $exc->getMessage()
        );
        $status = 502;
        $response = [
            'ok' => false,
            'error' => 'Cloudflare API error: ' . $exc->getMessage(),
        ];
    } catch (CytechCfConfigError $exc) {
        cytech_cf_log(
            $cfg['log_file'] ?? '',
            'configuration error: ' . $exc->getMessage()
        );
        $status = 503;
        $response = [
            'ok' => false,
            'error' => 'Enrollment is not configured.',
        ];
    } catch (Throwable $exc) {
        cytech_cf_log(
            $cfg['log_file'] ?? '',
            'internal error: ' . get_class($exc)
        );
        $status = 500;
        $response = ['ok' => false, 'error' => 'internal server error'];
    }

    if ($cfg !== null) {
        cytech_cf_log(
            $cfg['log_file'] ?? '',
            $method . ' ' . ($route ?? 'not_found') . ' -> ' . $status
        );
    }
    cytech_cf_respond($status, $response);
}
