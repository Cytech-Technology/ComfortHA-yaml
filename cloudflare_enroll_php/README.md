# Cloudflare enrollment endpoint (PHP)

Control-side enrollment service for Comfort Cloudflare Tunnel units, hosted as
`https://ai.cytech.biz/cf.php` on the same ICDSoft docroot as the AI proxy.

- `public/cf.php` -> `/home/cytech/www/ai/cf.php`
- `private/cf/app.php` -> `/home/cytech/www/ai/private/cf/app.php`
- `private/cf/config.php` -> account/zone ids and private file paths (not in repo)
- `private/cf/cloudflare_token.txt` -> scoped Cloudflare API token, mode 600
- `private/cf/enroll_key_hash.txt` -> SHA-256 of the fleet enrollment key, mode 600
- `private/cf/state.json` -> created by the endpoint, mode 600 (holds tunnel tokens)
- `private/cf/app.log` -> endpoint log (never contains tokens or the key)

The enrollment key plaintext stays off-server in
`C:\Users\chiu\.cytech\cloudflare_enroll_key.txt`; only its hash is uploaded.

The existing docroot `.htaccess` already forwards `Authorization` and serves
existing files directly, so `cf.php` needs no rewrite rule. `private/` is mode
700 and deny-all; keep all config, token, state and log files there.

## Routes

- `GET /cf.php` -> health `{"ok":true,"service":"cytech-enroll"}`
- `POST /cf.php` -> enroll, `Authorization: Bearer <enrollment-key>`
- `POST /cf.php?action=heartbeat` -> heartbeat (same auth)

The contract matches `cloudflare_enroll_server.py`. The scoped Cloudflare API
token never leaves the server; each unit receives only its own tunnel token.
