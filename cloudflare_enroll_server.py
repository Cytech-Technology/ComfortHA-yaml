#!/usr/bin/env python3
"""Control-side enrollment endpoint for Comfort Cloudflare Tunnel units.

This is a runnable prototype of the server that holds the account-level
Cloudflare API token. It is NOT shipped to units and is not in manifest.json.
Run it on a server you control (VPS or behind a TLS reverse proxy):

    CF_ACCOUNT_ID=... CF_ZONE_ID=... CF_ZONE_NAME=cytechremote.com \
    CF_API_TOKEN_FILE=/path/to/cloudflare-token.txt \
    CF_ENROLL_KEY_FILE=/path/to/enroll-key.txt \
    CF_STATE_FILE=/path/to/cloudflare-enroll-state.json \
    CF_BIND=127.0.0.1 CF_PORT=8790 \
    python3 cloudflare_enroll_server.py

A JSON config file may be used instead with CF_CONFIG_FILE:

    {"account_id": "...", "zone_id": "...", "zone_name": "cytechremote.com",
     "api_token_file": "...", "enroll_key_file": "...", "enroll_key": "",
     "state_file": "...", "bind": "127.0.0.1", "port": 8790,
     "service": "http://homeassistant:8123", "device_prefix": "cytech-",
     "first_number": 100, "api_base": "https://api.cloudflare.com/client/v4"}

Endpoints:
  GET  /v1/health
  POST /v1/enroll       Authorization: Bearer <enroll-key>
       {"instance_id": "<uuid>", "requested_device_id": "<optional>"}
       -> {"device_id", "hostname", "tunnel_id", "tunnel_token", ...}
  POST /v1/heartbeat    same auth; {"instance_id": "..."} updates last_seen.

The account API token and enrollment key are never included in responses or
logs. Each unit receives only its own tunnel token. State stores tunnel tokens
so repeat enrollments for the same instance return the same values; keep the
state file mode 600 and off the units.

Cloudflare API calls: create a remotely-managed tunnel (config_src=cloudflare),
configure ingress hostname -> HA service + http_status:404 fallback, then
create the proxied CNAME to <tunnel-id>.cfargotunnel.com. Enrollment is
idempotent per instance_id; a failed DNS step is retried on the next call
without creating a second tunnel. Old tunnels are never deleted here.

Callers should put this behind HTTPS; plain HTTP on 127.0.0.1 is for local
testing only, because the enrollment key and tunnel token cross this socket.
"""

import hmac
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULTS = {
    "account_id": "",
    "zone_id": "",
    "zone_name": "cytechremote.com",
    "api_token": "",
    "api_token_file": "",
    "enroll_key": "",
    "enroll_key_file": "",
    "state_file": "cloudflare-enroll-state.json",
    "bind": "127.0.0.1",
    "port": 8790,
    "service": "http://homeassistant:8123",
    "device_prefix": "cytech-",
    "first_number": 100,
    "api_base": "https://api.cloudflare.com/client/v4",
}
ENV_MAP = {
    "account_id": "CF_ACCOUNT_ID",
    "zone_id": "CF_ZONE_ID",
    "zone_name": "CF_ZONE_NAME",
    "api_token": "CF_API_TOKEN",
    "api_token_file": "CF_API_TOKEN_FILE",
    "enroll_key": "CF_ENROLL_KEY",
    "enroll_key_file": "CF_ENROLL_KEY_FILE",
    "state_file": "CF_STATE_FILE",
    "bind": "CF_BIND",
    "port": "CF_PORT",
    "service": "CF_SERVICE",
    "device_prefix": "CF_DEVICE_PREFIX",
    "first_number": "CF_FIRST_NUMBER",
    "api_base": "CF_API_BASE",
    "config_file": "CF_CONFIG_FILE",
}
INSTANCE_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
DEVICE_ID_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$")
RESERVED_IDS = {
    "www", "api", "admin", "support", "status", "mail", "smtp", "imap",
    "cloudflare", "cytech", "homeassistant", "remote", "vpn", "ssh",
}
MAX_BODY = 65536


def utc_now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def log(message):
    print("%s cloudflare-enroll: %s" % (utc_now(), message), file=sys.stderr, flush=True)


class ConfigError(Exception):
    pass


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


class EnrollError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def read_secret_text(path):
    path = (path or "").strip()
    if not path:
        return ""
    with open(path, encoding="utf-8") as handle:
        return handle.read().strip()


def load_config():
    config = dict(DEFAULTS)
    config_file = os.environ.get(ENV_MAP["config_file"], "").strip()
    if config_file:
        with open(config_file, encoding="utf-8") as handle:
            loaded = json.load(handle)
        if not isinstance(loaded, dict):
            raise ConfigError("CF_CONFIG_FILE must contain a JSON object")
        config.update(loaded)
    for key, env_name in ENV_MAP.items():
        if key == "config_file":
            continue
        value = os.environ.get(env_name)
        if value is not None and value != "":
            config[key] = value
    try:
        config["port"] = int(config["port"])
        config["first_number"] = int(config["first_number"])
    except (TypeError, ValueError):
        raise ConfigError("port and first_number must be integers")
    if not config["account_id"] or not config["zone_id"]:
        raise ConfigError("account_id (CF_ACCOUNT_ID) and zone_id (CF_ZONE_ID) are required")
    if not config["api_token"]:
        config["api_token"] = read_secret_text(config.get("api_token_file"))
    if not config["enroll_key"]:
        config["enroll_key"] = read_secret_text(config.get("enroll_key_file"))
    if not config["api_token"]:
        raise ConfigError("Cloudflare API token is missing (CF_API_TOKEN_FILE)")
    if not config["enroll_key"]:
        raise ConfigError("enrollment key is missing (CF_ENROLL_KEY_FILE)")
    config["zone_name"] = str(config["zone_name"]).strip().lower().strip(".")
    if not config["zone_name"] or not re.match(r"^[a-z0-9.-]+$", config["zone_name"]) \
            or ".." in config["zone_name"]:
        raise ConfigError("zone_name (CF_ZONE_NAME) is invalid")
    config["device_prefix"] = str(config["device_prefix"]).strip().lower()
    config["service"] = str(config["service"]).strip()
    config["api_base"] = str(config["api_base"]).strip().rstrip("/")
    if config["device_prefix"] and not re.match(r"^[a-z0-9-]+$", config["device_prefix"]):
        raise ConfigError("device_prefix may only contain lowercase letters, digits and hyphens")
    return config


class CloudflareClient:
    def __init__(self, base, token):
        self.base = base
        self.token = token

    def request(self, method, path, payload=None):
        data = None
        headers = {"Authorization": "Bearer " + self.token}
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(
            self.base + path, data=data, headers=headers, method=method
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                body = json.loads(response.read().decode("utf-8", "replace"))
        except urllib.error.HTTPError as exc:
            message = "HTTP %d" % exc.code
            try:
                parsed = json.loads(exc.read().decode("utf-8", "replace"))
                errors = parsed.get("errors") or []
                if errors and isinstance(errors, list):
                    parts = []
                    for item in errors[:3]:
                        if isinstance(item, dict):
                            parts.append("%s: %s" % (item.get("code", ""), item.get("message", "")))
                    if parts:
                        message += " (" + "; ".join(parts) + ")"
            except Exception:
                pass
            raise ApiError(exc.code, message)
        except Exception as exc:
            raise ApiError(502, "Cloudflare API request failed (%s)" % type(exc).__name__)
        if not isinstance(body, dict) or body.get("success") is not True:
            errors = body.get("errors") if isinstance(body, dict) else None
            raise ApiError(502, "Cloudflare API returned an error: %s" % (errors,))
        return body.get("result")


class EnrollmentStore:
    def __init__(self, config):
        self.config = config
        self.path = config["state_file"]
        self.lock = threading.Lock()
        self.state = self._load()
        self.cf = CloudflareClient(config["api_base"], config["api_token"])

    def _load(self):
        state = {"version": 1, "next_number": int(self.config["first_number"]),
                 "instances": {}, "hostnames": {}}
        if self.path and os.path.exists(self.path):
            try:
                with open(self.path, encoding="utf-8") as handle:
                    loaded = json.load(handle)
                if isinstance(loaded, dict):
                    state.update(loaded)
            except Exception as exc:
                raise ConfigError("could not read state file: %s" % type(exc).__name__)
        if not isinstance(state.get("instances"), dict):
            state["instances"] = {}
        if not isinstance(state.get("hostnames"), dict):
            state["hostnames"] = {}
        try:
            state["next_number"] = int(state.get("next_number") or self.config["first_number"])
        except (TypeError, ValueError):
            state["next_number"] = int(self.config["first_number"])
        return state

    def _save(self):
        if not self.path:
            return
        parent = os.path.dirname(self.path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        temporary = self.path + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(self.state, handle, indent=2, sort_keys=True)
            handle.write("\n")
        try:
            os.chmod(temporary, 0o600)
        except OSError:
            pass
        os.replace(temporary, self.path)

    def _fqdn(self, device_id):
        return "%s.%s" % (device_id, self.config["zone_name"])

    def _allocate_device_id(self, requested, instance_id):
        requested = (requested or "").strip().lower()
        if requested:
            if not DEVICE_ID_RE.match(requested):
                raise EnrollError(400, "requested_device_id is not a valid hostname label")
            if requested in RESERVED_IDS:
                raise EnrollError(409, "requested_device_id is reserved")
            fqdn = self._fqdn(requested)
            owner = self.state["hostnames"].get(fqdn)
            if owner and owner != instance_id:
                raise EnrollError(409, "requested_device_id is already assigned")
            for iid, record in self.state["instances"].items():
                if iid != instance_id and record.get("device_id") == requested:
                    raise EnrollError(409, "requested_device_id is already assigned")
            return requested
        number = int(self.state["next_number"])
        for _ in range(1000000):
            candidate = "%s%d" % (self.config["device_prefix"], number)
            number += 1
            if not DEVICE_ID_RE.match(candidate):
                continue
            fqdn = self._fqdn(candidate)
            if fqdn in self.state["hostnames"]:
                continue
            if any(r.get("device_id") == candidate for r in self.state["instances"].values()):
                continue
            self.state["next_number"] = number
            return candidate
        raise EnrollError(500, "no free device ids")

    def _configure_tunnel(self, tunnel_id, hostname):
        ingress = [
            {"hostname": hostname, "service": self.config["service"]},
            {"service": "http_status:404"},
        ]
        self.cf.request(
            "PUT",
            "/accounts/%s/cfd_tunnel/%s/configurations"
            % (self.config["account_id"], tunnel_id),
            {"config": {"ingress": ingress}},
        )

    def _ensure_dns(self, hostname, tunnel_id):
        target = "%s.cfargotunnel.com" % tunnel_id
        query = urllib.parse.urlencode({"type": "CNAME", "name": hostname})
        existing = self.cf.request(
            "GET", "/zones/%s/dns_records?%s" % (self.config["zone_id"], query)
        )
        if isinstance(existing, list):
            for record in existing:
                if str(record.get("name", "")).lower() == hostname \
                        and str(record.get("type", "")).upper() == "CNAME":
                    if str(record.get("content", "")).lower().rstrip(".") != target:
                        raise EnrollError(409, "DNS name already points somewhere else")
                    return str(record.get("id", ""))
        try:
            created = self.cf.request(
                "POST", "/zones/%s/dns_records" % self.config["zone_id"],
                {"type": "CNAME", "name": hostname, "content": target,
                 "proxied": True, "ttl": 1},
            )
        except ApiError as exc:
            # A concurrent request may have created the same record; re-check.
            existing = self.cf.request(
                "GET", "/zones/%s/dns_records?%s" % (self.config["zone_id"], query)
            )
            for record in existing if isinstance(existing, list) else []:
                if str(record.get("name", "")).lower() == hostname \
                        and str(record.get("content", "")).lower().rstrip(".") == target:
                    return str(record.get("id", ""))
            raise exc
        return str((created or {}).get("id", ""))

    def _public_record(self, record):
        return {
            "ok": True,
            "provider": "cloudflare",
            "instance_id": record["instance_id"],
            "device_id": record["device_id"],
            "hostname": record["hostname"],
            "fqdn": record["hostname"],
            "tunnel_id": record["tunnel_id"],
            "tunnel_token": record["tunnel_token"],
            "service": self.config["service"],
            "created_at": record.get("created_at", ""),
        }

    def enroll(self, instance_id, requested_device_id=""):
        with self.lock:
            now = utc_now()
            record = self.state["instances"].get(instance_id)
            if record is None:
                device_id = self._allocate_device_id(requested_device_id, instance_id)
                hostname = self._fqdn(device_id)
                tunnel_name = device_id
                result = self.cf.request(
                    "POST", "/accounts/%s/cfd_tunnel" % self.config["account_id"],
                    {"name": tunnel_name, "config_src": "cloudflare"},
                )
                tunnel_id = str((result or {}).get("id") or "")
                tunnel_token = str((result or {}).get("token") or "")
                if not tunnel_id or not tunnel_token:
                    raise EnrollError(502, "Cloudflare tunnel creation returned no id/token")
                record = {
                    "instance_id": instance_id,
                    "device_id": device_id,
                    "hostname": hostname,
                    "tunnel_id": tunnel_id,
                    "tunnel_token": tunnel_token,
                    "dns_record_id": "",
                    "status": "pending",
                    "created_at": now,
                    "updated_at": now,
                    "last_seen": now,
                }
                self.state["instances"][instance_id] = record
                self.state["hostnames"][hostname] = instance_id
                # Persist the tunnel token before any other API call so a
                # retry can never create an orphan tunnel.
                self._save()
                log("allocated %s for %s (tunnel %s)" % (hostname, instance_id, tunnel_id))
            elif requested_device_id:
                wanted = requested_device_id.strip().lower()
                if wanted and wanted != record.get("device_id"):
                    log("ignoring requested_device_id for existing instance %s" % instance_id)

            if not record.get("dns_record_id"):
                self._configure_tunnel(record["tunnel_id"], record["hostname"])
                record["dns_record_id"] = self._ensure_dns(record["hostname"], record["tunnel_id"])
            if record.get("status") != "active":
                record["status"] = "active"
            record["updated_at"] = now
            record["last_seen"] = now
            self._save()
            return self._public_record(record)

    def heartbeat(self, instance_id):
        with self.lock:
            record = self.state["instances"].get(instance_id)
            if record is None:
                raise EnrollError(404, "unknown instance")
            record["last_seen"] = utc_now()
            self._save()
            return {
                "ok": True,
                "instance_id": instance_id,
                "device_id": record.get("device_id"),
                "hostname": record.get("hostname"),
            }


def make_handler(store, enroll_key):
    class Handler(BaseHTTPRequestHandler):
        server_version = "CytechEnroll/0.1"

        def log_message(self, fmt, *args):
            log("%s %s" % (self.address_string(), fmt % args))

        def _send_json(self, status, payload):
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _authorized(self):
            supplied = ""
            header = self.headers.get("Authorization", "")
            if header.lower().startswith("bearer "):
                supplied = header[7:].strip()
            elif self.headers.get("X-Cytech-Enroll-Key"):
                supplied = self.headers.get("X-Cytech-Enroll-Key", "").strip()
            return bool(supplied) and hmac.compare_digest(supplied, enroll_key)

        def _read_json(self):
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                raise EnrollError(400, "invalid Content-Length")
            if length < 0 or length > MAX_BODY:
                raise EnrollError(413, "request body too large")
            raw = self.rfile.read(length)
            try:
                payload = json.loads(raw.decode("utf-8"))
            except Exception:
                raise EnrollError(400, "request body must be JSON")
            if not isinstance(payload, dict):
                raise EnrollError(400, "request body must be a JSON object")
            return payload

        def _checked_instance(self, payload):
            instance_id = str(payload.get("instance_id") or "").strip()
            if not INSTANCE_RE.match(instance_id):
                raise EnrollError(400, "instance_id is missing or invalid")
            return instance_id

        def do_GET(self):
            if self.path == "/v1/health":
                self._send_json(200, {"ok": True, "service": "cytech-enroll"})
                return
            self._send_json(404, {"ok": False, "error": "not found"})

        def do_POST(self):
            path = urllib.parse.urlparse(self.path).path
            if path not in ("/v1/enroll", "/v1/heartbeat"):
                self._send_json(404, {"ok": False, "error": "not found"})
                return
            if not self._authorized():
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return
            try:
                payload = self._read_json()
                instance_id = self._checked_instance(payload)
                if path == "/v1/enroll":
                    requested = str(payload.get("requested_device_id") or "")
                    result = store.enroll(instance_id, requested)
                else:
                    result = store.heartbeat(instance_id)
                self._send_json(200, result)
            except EnrollError as exc:
                self._send_json(exc.status, {"ok": False, "error": exc.message})
            except ApiError as exc:
                log("Cloudflare API error: %s" % exc.message)
                self._send_json(502, {"ok": False, "error": "Cloudflare API error: %s" % exc.message})
            except Exception as exc:
                log("internal error: %s" % type(exc).__name__)
                self._send_json(500, {"ok": False, "error": "internal server error"})

    return Handler


def main(argv=None):
    try:
        config = load_config()
        store = EnrollmentStore(config)
    except (ConfigError, OSError, ValueError, json.JSONDecodeError) as exc:
        print("cloudflare-enroll: configuration error: %s" % exc, file=sys.stderr)
        return 2
    handler = make_handler(store, config["enroll_key"])
    try:
        server = ThreadingHTTPServer((config["bind"], config["port"]), handler)
    except OSError as exc:
        print("cloudflare-enroll: cannot bind %s:%s (%s)" % (config["bind"], config["port"], exc),
              file=sys.stderr)
        return 1
    log("listening on %s:%d, zone %s, state %s" % (
        config["bind"], config["port"], config["zone_name"], config["state_file"]))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
