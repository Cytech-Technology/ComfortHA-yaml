#!/usr/bin/env python3
"""Cloudflare Tunnel provisioning helper for Comfort Home Assistant units.

This is the unit-side half of the provider-agnostic remote access support.
It runs from the HA Core container (first_boot.sh) and uses the Supervisor
Unix socket API; it never needs Docker access.

The account-level Cloudflare API token stays on the control server. The unit
sends only its random installation id to CYTECH_CF_ENROLL_URL, authenticated
with CYTECH_CF_ENROLL_KEY, and receives its own hostname and per-tunnel token.
The tunnel token is written straight into the cloudflared add-on's Supervisor
options and is never printed or stored in .cytech_secrets.

Commands:
  ensure [--allow-new] [--force-new-instance] [--maintenance]
      Make sure this unit has a working cloudflared add-on and tunnel.
      --allow-new lets a fresh unit create a tunnel; without it a missing
      local identity exits 3 so first_boot's fake-provisioned detector can
      act. --force-new-instance is used by that repair path and leaves any
      previous tunnel untouched (a raw-captured clone may share the master's
      tunnel, so deleting it from here would be dangerous).
  ensure-proxy
      Idempotently add 172.30.33.0/24 to http.trusted_proxies in
      configuration.yaml and/or .storage/http. Prints CHANGED or OK for the
      caller to decide whether HA needs a restart.

Paths and Supervisor URL can be overridden with CYTECH_* environment
variables for the offline harness (same convention as ensure_ai_assistant).
Nothing here prints the enrollment key or a tunnel token.
"""

import argparse
import hashlib
import http.client
import json
import os
import re
import shutil
import socket
import sys
import time
import urllib.error
import urllib.request
import uuid

try:
    import yaml
except Exception:  # pragma: no cover - HA Core and the SSH add-on both ship it
    yaml = None


SECRETS = os.environ.get("CYTECH_SECRETS_FILE", "/config/.cytech_secrets")
INSTANCE_FILE = os.environ.get("CYTECH_CF_INSTANCE_FILE", "/config/.cytech_cf_instance")
HOSTNAME_FILE = os.environ.get("CYTECH_CF_HOSTNAME_FILE", "/config/.cytech_cf_hostname")
REMOTE_URL_FILE = os.environ.get("CYTECH_REMOTE_URL_FILE", "/config/.remote_access_url")
TOKEN_HASH_FILE = os.environ.get("CYTECH_CF_TOKEN_HASH_FILE", "/config/.cytech_cf_token_hash")
DEVICE_FILE = os.environ.get("CYTECH_AI_DEVICE_FILE", "/config/device_id.txt")
QR_FILE = os.environ.get("CYTECH_CF_QR_FILE", "/config/www/remote_access_qr.png")
CFG_FILE = os.environ.get("CY_CFG", "/config/configuration.yaml")
HTTP_STORAGE = os.environ.get("CY_HTTP_STORAGE", "/config/.storage/http")
SUPERVISOR = os.environ.get("CYTECH_SUPERVISOR_URL", "http://supervisor").rstrip("/")
SUPERVISOR_SOCKET = "" if os.environ.get("CYTECH_SUPERVISOR_URL") \
    else (os.environ.get("SUPERVISOR_SOCKET")
          or "/run/supervisor/supervisor/core/supervisor.sock")

ADDON_REPO = "https://github.com/homeassistant-apps/repository"
CLOUDFLARED_SUFFIX = "_cloudflared"
TRUSTED_PROXY = "172.30.33.0/24"
DEVICE_ID_RE = re.compile(r"^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,30}[a-zA-Z0-9])?$")
HOSTNAME_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")
ENROLL_ATTEMPTS = int(os.environ.get("CYTECH_CF_ENROLL_ATTEMPTS", "5"))
ENROLL_DELAY = float(os.environ.get("CYTECH_CF_ENROLL_DELAY", "10"))
ENROLL_TIMEOUT = float(os.environ.get("CYTECH_CF_ENROLL_TIMEOUT", "30"))


def log(message):
    print("Cloudflare: " + str(message), flush=True)


def read_kv(path=SECRETS):
    values = {}
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                values[key.strip()] = value.strip().strip('"').strip("'")
    except OSError:
        return {}
    return values


def read_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def atomic_write(path, text, mode=0o600):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        handle.write(text)
    try:
        os.chmod(temporary, mode)
    except OSError:
        pass
    os.replace(temporary, path)


def read_instance():
    value = read_text(INSTANCE_FILE)
    return value if DEVICE_ID_RE.match(value) or re.match(r"^[0-9a-fA-F-]{8,64}$", value) else ""


def read_hostname():
    value = read_text(HOSTNAME_FILE).lower()
    return value if HOSTNAME_RE.match(value) and "." in value and ".." not in value else ""


def token_hash(token):
    return hashlib.sha256(("cytech-cf:" + str(token)).encode("utf-8")).hexdigest()


def write_remote_state(instance_id, hostname, token=None):
    hostname = hostname.lower().strip().rstrip(".")
    if not (HOSTNAME_RE.match(hostname) and "." in hostname and ".." not in hostname):
        raise ValueError("invalid hostname from enrollment server")
    short = hostname.split(".", 1)[0]
    if not DEVICE_ID_RE.match(short):
        raise ValueError("invalid device id from enrollment server")
    url = "https://" + hostname
    old_url = read_text(REMOTE_URL_FILE)
    old_hostname = read_hostname()
    if instance_id:
        atomic_write(INSTANCE_FILE, instance_id + "\n", 0o600)
    atomic_write(HOSTNAME_FILE, hostname + "\n", 0o644)
    atomic_write(DEVICE_FILE, short + "\n", 0o644)
    atomic_write(REMOTE_URL_FILE, url + "\n", 0o600)
    if token is not None:
        atomic_write(TOKEN_HASH_FILE, token_hash(token) + "\n", 0o600)
    if old_url != url or old_hostname != hostname:
        # The QR encodes the old URL. Removing it lets first_boot's
        # ensure_remote_qr / generate_remote_qr rebuild it for the new one.
        try:
            os.remove(QR_FILE)
        except OSError:
            pass


# ---------------------------------------------------------------------------
# Supervisor API (same transport split as ensure_ai_assistant)
# ---------------------------------------------------------------------------

class _UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, socket_path, timeout=60):
        super().__init__("localhost", timeout=timeout)
        self._socket_path = socket_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._socket_path)
        self.sock = sock


def supervisor(method, path, payload=None, timeout=60):
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if SUPERVISOR_SOCKET and os.path.exists(SUPERVISOR_SOCKET):
        connection = _UnixHTTPConnection(SUPERVISOR_SOCKET, timeout=timeout)
        try:
            connection.request(method, path, body=data, headers=headers)
            response = connection.getresponse()
            body = response.read()
            status = response.status
            reason = response.reason
            response_headers = response.getheaders()
        finally:
            connection.close()
        if status >= 400:
            raise urllib.error.HTTPError(
                "http://localhost" + path, status, reason, response_headers, None
            )
    else:
        headers["Authorization"] = "Bearer " + os.environ.get("SUPERVISOR_TOKEN", "")
        request = urllib.request.Request(
            SUPERVISOR + path, data=data, headers=headers, method=method
        )
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read()
    return json.loads(body.decode("utf-8", "replace")) if body else {}


def supervisor_ok(method, path, payload=None, timeout=60):
    try:
        return supervisor(method, path, payload, timeout)
    except urllib.error.HTTPError as exc:
        log("%s %s failed (HTTP %d)" % (method, path, exc.code))
    except Exception as exc:
        log("%s %s failed (%s)" % (method, path, type(exc).__name__))
    return None


def find_installed_slug():
    listing = supervisor_ok("GET", "/addons", timeout=30)
    if not listing:
        return ""
    addons = listing.get("addons")
    if addons is None:
        addons = (listing.get("data") or {}).get("addons") or []
    for addon in addons:
        slug = str(addon.get("slug", ""))
        if slug.endswith(CLOUDFLARED_SUFFIX) or slug == "cloudflared":
            return slug
    return ""


def find_store_slug():
    listing = supervisor_ok("GET", "/store/addons", timeout=30)
    if not listing:
        return ""
    addons = listing.get("addons")
    if addons is None:
        addons = (listing.get("data") or {}).get("addons") or []
    fallback = ""
    for addon in addons:
        slug = str(addon.get("slug", ""))
        if not (slug.endswith(CLOUDFLARED_SUFFIX) or slug == "cloudflared"):
            continue
        blob = json.dumps(addon).lower()
        if "homeassistant-apps/repository" in blob or "cloudflared" in blob:
            return slug
        fallback = fallback or slug
    return fallback


def repo_registered():
    listing = supervisor_ok("GET", "/store/repositories", timeout=30)
    if not listing:
        return False
    blobs = json.dumps(listing).lower()
    return "homeassistant-apps/repository" in blobs


def find_or_add_slug():
    slug = find_installed_slug()
    if slug:
        return slug
    slug = find_store_slug()
    if not slug:
        if not repo_registered():
            log("adding Cloudflared repository")
            supervisor_ok("POST", "/store/repositories",
                          {"repository": ADDON_REPO}, timeout=60)
        for _ in range(30):
            time.sleep(2)
            slug = find_store_slug()
            if slug:
                break
    return slug


def addon_info(slug):
    info = supervisor_ok("GET", "/addons/%s/info" % slug, timeout=30)
    return (info or {}).get("data") or {}


def ensure_addon(token, force_restart=False):
    """Install/configure/start the cloudflared add-on with this tunnel token."""
    slug = find_or_add_slug()
    if not slug:
        log("Cloudflared add-on is not in the store yet")
        return False
    info = addon_info(slug)
    installed = bool(info.get("version"))
    if not installed:
        log("installing %s" % slug)
        if supervisor_ok("POST", "/store/addons/%s/install" % slug,
                         timeout=1200) is None:
            log("install request did not complete")
            return False
        for attempt in range(120):
            info = addon_info(slug)
            if info.get("version"):
                break
            if attempt and attempt % 12 == 0:
                log("still installing %s -- waiting" % slug)
            time.sleep(5)
        else:
            log("install did not finish")
            return False

    options = dict(info.get("options") or {})
    old_token = str(options.get("tunnel_token") or "")
    token_changed = old_token != token or force_restart
    if token_changed:
        options["tunnel_token"] = token
        if supervisor_ok("POST", "/addons/%s/options" % slug,
                         {"options": options}, timeout=60) is None:
            log("could not save tunnel options")
            return False
    if info.get("boot") != "auto" or info.get("watchdog") is not True:
        supervisor_ok("POST", "/addons/%s/options" % slug,
                      {"boot": "auto", "watchdog": True}, timeout=60)

    state = str(info.get("state") or "")
    if state == "started" and not token_changed:
        return True
    if state == "started" and token_changed:
        log("restarting %s for the tunnel token" % slug)
        supervisor_ok("POST", "/addons/%s/restart" % slug, timeout=120)
    else:
        log("starting %s" % slug)
        supervisor_ok("POST", "/addons/%s/start" % slug, timeout=120)

    for _ in range(30):
        time.sleep(2)
        state = str(addon_info(slug).get("state") or "")
        if state == "started":
            return True
    log("cloudflared add-on did not reach started state")
    return False


# ---------------------------------------------------------------------------
# Enrollment client
# ---------------------------------------------------------------------------

def enroll(url, key, instance_id, requested_id=""):
    body = {"instance_id": instance_id, "provider": "cloudflare", "version": 1}
    if requested_id:
        body["requested_device_id"] = requested_id
    data = json.dumps(body).encode("utf-8")
    request = urllib.request.Request(
        url, data=data, method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + key,
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=ENROLL_TIMEOUT) as response:
            payload = json.loads(response.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as exc:
        log("enrollment failed (HTTP %d)" % exc.code)
        return None
    except Exception as exc:
        log("enrollment failed (%s)" % type(exc).__name__)
        return None
    if not isinstance(payload, dict):
        log("enrollment returned an unexpected response")
        return None
    hostname = str(payload.get("hostname") or payload.get("fqdn") or "").strip().lower().rstrip(".")
    token = str(payload.get("tunnel_token") or "").strip()
    if not hostname or not token:
        log("enrollment response is missing hostname or tunnel_token")
        return None
    if not (HOSTNAME_RE.match(hostname) and "." in hostname and ".." not in hostname):
        log("enrollment response contained an invalid hostname")
        return None
    return hostname, token


def current_device_id():
    value = read_text(DEVICE_FILE)
    if not value or "Initializing" in value or " " in value:
        return ""
    return value if DEVICE_ID_RE.match(value) else ""


def ensure(args):
    values = read_kv()
    url = values.get("CYTECH_CF_ENROLL_URL", "").strip()
    key = values.get("CYTECH_CF_ENROLL_KEY", "").strip()
    if not url or not key:
        log("CYTECH_CF_ENROLL_URL / CYTECH_CF_ENROLL_KEY missing from secrets")
        return 4

    instance_id = read_instance()
    hostname = read_hostname()
    created = False
    if args.force_new_instance or not instance_id:
        if not args.allow_new:
            log("no local Cloudflare identity -- unit is not provisioned")
            return 3
        instance_id = str(uuid.uuid4())
        atomic_write(INSTANCE_FILE, instance_id + "\n", 0o600)
        hostname = ""
        created = True
        if args.force_new_instance:
            # Drop stale readiness files before enrolling. If enrollment fails
            # the fresh path will retry this same new installation id instead
            # of mistaking the old captured hostname/token for a live unit.
            for stale in (HOSTNAME_FILE, REMOTE_URL_FILE, QR_FILE, TOKEN_HASH_FILE):
                try:
                    os.remove(stale)
                except OSError:
                    pass
        log("created new Cloudflare installation id")
    elif not args.allow_new and not hostname:
        log("local Cloudflare hostname is missing -- unit is not provisioned")
        return 3

    slug = find_installed_slug()
    info = addon_info(slug) if slug else {}
    local_token = str((info.get("options") or {}).get("tunnel_token") or "")
    if args.force_new_instance and slug:
        # Never let a stale add-on token look like this new installation's
        # token while enrollment/install is still in progress or retrying.
        local_token = ""
        if (info.get("options") or {}).get("tunnel_token"):
            options = dict(info.get("options") or {})
            options["tunnel_token"] = ""
            supervisor_ok("POST", "/addons/%s/options" % slug,
                          {"options": options}, timeout=60)
            if isinstance(info.get("options"), dict):
                info["options"] = options

    stored_hash = read_text(TOKEN_HASH_FILE)
    token_matches = bool(local_token) and stored_hash == token_hash(local_token)
    if slug and hostname and token_matches and not args.force_new_instance:
        # Fast path for a healthy unit: avoid touching the enrollment server
        # or restarting cloudflared on every maintenance pass.
        if ensure_addon(local_token):
            write_remote_state(instance_id, hostname, local_token)
            log("ready as https://%s" % hostname)
            return 0

    requested_id = ""
    if created or not hostname:
        requested_id = values.get("CYTECH_CF_REQUESTED_ID", "").strip() or current_device_id()

    result = None
    for attempt in range(max(1, ENROLL_ATTEMPTS)):
        result = enroll(url, key, instance_id, requested_id)
        if result:
            break
        if attempt + 1 < ENROLL_ATTEMPTS:
            time.sleep(ENROLL_DELAY)
    if not result:
        # A maintenance pass with a cached hostname/token should not tear
        # anything down just because the control server is unreachable.
        if slug and hostname and token_matches:
            if ensure_addon(local_token):
                write_remote_state(instance_id, hostname, local_token)
                log("enrollment server unreachable; using cached tunnel identity https://%s" % hostname)
                return 0
        log("could not obtain a tunnel token -- will retry next pass")
        return 1

    hostname, token = result
    # Persist the assigned identity before touching the add-on: the enrollment
    # server already owns this tunnel, so a later add-on failure must retry
    # against the same instance instead of allocating a second tunnel.
    write_remote_state(instance_id, hostname, token)
    if not ensure_addon(token):
        return 1
    log("ready as https://%s" % hostname)
    return 0


# ---------------------------------------------------------------------------
# HTTP config: trusted proxy for the Cloudflared add-on
# ---------------------------------------------------------------------------

if yaml is not None:
    class TolerantLoader(yaml.SafeLoader):
        pass

    def _construct_any_tag(loader, tag_suffix, node):
        if isinstance(node, yaml.ScalarNode):
            return loader.construct_scalar(node)
        if isinstance(node, yaml.SequenceNode):
            return loader.construct_sequence(node)
        if isinstance(node, yaml.MappingNode):
            return loader.construct_mapping(node)
        return None

    TolerantLoader.add_multi_constructor("!", _construct_any_tag)
else:  # pragma: no cover
    TolerantLoader = None


def _load_yaml(text):
    return yaml.load(text, Loader=TolerantLoader)


def _yaml_has_proxy(text):
    if yaml is None:
        return TRUSTED_PROXY in text
    try:
        doc = _load_yaml(text)
    except Exception:
        return False
    if not isinstance(doc, dict) or not isinstance(doc.get("http"), dict):
        return False
    http = doc["http"]
    if http.get("use_x_forwarded_for") is not True:
        return False
    proxies = http.get("trusted_proxies")
    return isinstance(proxies, list) and TRUSTED_PROXY in [str(p) for p in proxies]


def update_http_yaml(text):
    """Return (new_text, changed). Text edit preserves surrounding formatting."""
    if yaml is None or _yaml_has_proxy(text):
        return text, False
    lines = text.split("\n")
    start = None
    for i, line in enumerate(lines):
        if line[:1] in (" ", "\t") or not line.strip() or line.lstrip().startswith("#"):
            continue
        if line.rstrip() == "http:" or line.rstrip().startswith("http: "):
            start = i
            break
    if start is None:
        block = [
            "http:",
            "  use_x_forwarded_for: true",
            "  trusted_proxies:",
            "    - 127.0.0.1",
            '    - "::1"',
            "    - 100.64.0.0/10",
            "    - %s  # Cloudflare Tunnel add-on" % TRUSTED_PROXY,
        ]
        new_text = text.rstrip("\n") + "\n\n" + "\n".join(block) + "\n"
    else:
        end = start + 1
        while end < len(lines) and (not lines[end].strip() or lines[end][:1] in (" ", "\t")):
            end += 1
        block = lines[start:end]
        child = "  "
        for line in block[1:]:
            if line.strip() and not line.lstrip().startswith("#"):
                child = line[:len(line) - len(line.lstrip())] or "  "
                break
        tp_idx = None
        tp_match = None
        for idx in range(1, len(block)):
            m = re.match(r"^(\s+)trusted_proxies\s*:\s*(.*)$", block[idx])
            if m:
                tp_idx = idx
                tp_match = m
                break
        if tp_idx is None:
            # Insert use_x_forwarded_for / trusted_proxies right after http:.
            insert = []
            has_xff = any(re.match(r"^\s+use_x_forwarded_for\s*:", l) for l in block[1:])
            if not has_xff:
                insert.append(child + "use_x_forwarded_for: true")
            else:
                for i in range(1, len(block)):
                    if re.match(r"^\s+use_x_forwarded_for\s*:\s*false\s*(#.*)?$", block[i]):
                        block[i] = re.sub(r"false", "true", block[i], count=1)
            insert += [
                child + "trusted_proxies:",
                child + "  - 127.0.0.1",
                child + '  - "::1"',
                child + "  - 100.64.0.0/10",
                child + "  - %s  # Cloudflare Tunnel add-on" % TRUSTED_PROXY,
            ]
            block[1:1] = insert
        else:
            indent, value = tp_match.group(1), tp_match.group(2).strip()
            # Existing use_x_forwarded_for false would make the proxy list useless.
            for i in range(1, len(block)):
                if re.match(r"^\s+use_x_forwarded_for\s*:\s*false\s*(#.*)?$", block[i]):
                    block[i] = re.sub(r"false", "true", block[i], count=1)
            if value.startswith("["):
                try:
                    parsed = yaml.safe_load(value) or []
                except Exception:
                    parsed = []
                parsed = [str(p) for p in parsed]
                if TRUSTED_PROXY not in parsed:
                    parsed.append(TRUSTED_PROXY)
                    rendered = yaml.safe_dump(parsed, default_flow_style=True).strip()
                    block[tp_idx] = "%strusted_proxies: %s" % (indent, rendered)
            else:
                # Block list: find its item indentation and last item line.
                item_indent = None
                last_item = tp_idx
                for i in range(tp_idx + 1, len(block)):
                    stripped = block[i].strip()
                    if not stripped or stripped.startswith("#"):
                        continue
                    cur_indent = len(block[i]) - len(block[i].lstrip())
                    if cur_indent <= len(indent) or not stripped.startswith("-"):
                        break
                    if item_indent is None:
                        item_indent = block[i][:cur_indent]
                    last_item = i
                item_indent = item_indent or (indent + "  ")
                if TRUSTED_PROXY not in "\n".join(block[tp_idx + 1:last_item + 1]):
                    block.insert(last_item + 1,
                                 "%s- %s  # Cloudflare Tunnel add-on"
                                 % (item_indent, TRUSTED_PROXY))
        new_text = "\n".join(lines[:start] + block + lines[end:])
        if not new_text.endswith("\n"):
            new_text += "\n"
    try:
        doc = _load_yaml(new_text)
    except Exception as exc:
        log("configuration.yaml edit would not parse (%s) -- skipped" % type(exc).__name__)
        return text, False
    http = doc.get("http") if isinstance(doc, dict) else None
    if not isinstance(http, dict) or http.get("use_x_forwarded_for") is not True \
            or TRUSTED_PROXY not in [str(p) for p in (http.get("trusted_proxies") or [])]:
        log("configuration.yaml edit did not produce the expected http block -- skipped")
        return text, False
    return new_text, True


def update_http_storage(path):
    """Return True if .storage/http was changed. Never raises on bad JSON."""
    try:
        with open(path, encoding="utf-8") as handle:
            raw = handle.read()
        store = json.loads(raw)
    except Exception:
        return False
    if not isinstance(store, dict):
        return False
    data = store.get("data")
    if not isinstance(data, dict):
        data = {}
        store["data"] = data
    changed = False
    proxies = data.get("trusted_proxies")
    if not isinstance(proxies, list):
        proxies = []
        data["trusted_proxies"] = proxies
    if TRUSTED_PROXY not in [str(p) for p in proxies]:
        proxies.append(TRUSTED_PROXY)
        changed = True
    if data.get("use_x_forwarded_for") is not True:
        data["use_x_forwarded_for"] = True
        changed = True
    if not changed:
        return False
    backup = path + ".pre_cloudflare_backup"
    if not os.path.exists(backup):
        try:
            shutil.copy(path, backup)
        except OSError:
            pass
    atomic_write(path, json.dumps(store, indent=2) + "\n", 0o600)
    return True


def ensure_proxy():
    changed = False
    has_storage_http = os.path.exists(HTTP_STORAGE)
    if os.path.exists(CFG_FILE):
        try:
            with open(CFG_FILE, encoding="utf-8") as handle:
                text = handle.read()
        except OSError:
            text = ""
        new_text, yaml_changed = update_http_yaml(text)
        if yaml_changed:
            backup = CFG_FILE + ".pre_cloudflare_backup"
            if not os.path.exists(backup):
                try:
                    shutil.copy(CFG_FILE, backup)
                except OSError:
                    pass
            atomic_write(CFG_FILE, new_text, 0o600)
            changed = True
    elif not has_storage_http:
        # No configuration.yaml is unlikely on a HA unit; do not create one
        # blindly. first_boot logs OK and remote access just lacks the header.
        log("configuration.yaml not found -- trusted proxy not changed")
    if has_storage_http and update_http_storage(HTTP_STORAGE):
        changed = True
    print("CHANGED" if changed else "OK")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Cloudflare remote access helper")
    sub = parser.add_subparsers(dest="command", required=True)
    p_ensure = sub.add_parser("ensure")
    p_ensure.add_argument("--allow-new", action="store_true")
    p_ensure.add_argument("--force-new-instance", action="store_true")
    p_ensure.add_argument("--maintenance", action="store_true")
    sub.add_parser("ensure-proxy")
    args = parser.parse_args(argv)
    if args.command == "ensure":
        return ensure(args)
    if args.command == "ensure-proxy":
        return ensure_proxy()
    return 2


if __name__ == "__main__":
    sys.exit(main())
