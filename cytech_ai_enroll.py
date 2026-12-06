#!/usr/bin/env python3
"""Enroll this unit through the Cytech tailnet enrollment relay.

Runs inside the Advanced SSH & Web Terminal add-on, the only container with
both the Docker socket and the Tailscale CLI. The Tailscale add-on uses
userspace networking, so the HA host has no tailscale0 interface and an
ordinary socket to the relay's tailnet address would never connect; the
request therefore travels through `docker exec ... tailscale nc`.

first_boot.sh runs this over its existing SSH bridge to that add-on, and
only when CYTECH_AI_RELAY_URL is configured and no AI token exists in the
add-on options or in .cytech_secrets. The relay verifies this unit's
Tailscale identity (tag:customer, online, ComputedName equal to
/config/device_id.txt) before forwarding the enrollment, so the fleet
provisioning key never has to be stored on the unit.

The token is written straight into /config/.cytech_secrets, root-only.
This script prints status and the token prefix only -- never the token.
"""

import json
import os
import socket
import ssl
import subprocess
import time
from urllib.parse import urlparse

SECRETS = os.environ.get("CYTECH_AI_SECRETS_FILE", "/config/.cytech_secrets")
DEVICE_FILE = os.environ.get("CYTECH_AI_DEVICE_FILE", "/config/device_id.txt")
TS_CONTAINER = os.environ.get("CYTECH_TS_CONTAINER", "app_a0d7b954_tailscale")
TS_BIN = os.environ.get("CYTECH_TS_BIN", "/opt/tailscale")
TOKEN_KEY = "CYTECH_AI_TOKEN"
ATTEMPTS = int(os.environ.get("CYTECH_AI_ENROLL_ATTEMPTS", "3"))
DELAY = float(os.environ.get("CYTECH_AI_ENROLL_DELAY", "20"))
TIMEOUT = float(os.environ.get("CYTECH_AI_ENROLL_TIMEOUT", "30"))
PREFER_ENV = os.environ.get("CYTECH_AI_RELAY_PREFER_ENV", "").strip() == "1"


def log(message):
    print("AI relay: " + message, flush=True)


def read_kv():
    values = {}
    try:
        with open(SECRETS, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                values[key] = value
    except OSError:
        return None
    return values


def write_kv(key, value):
    """Atomically set one KEY=VALUE line; never prints the value."""
    try:
        with open(SECRETS, encoding="utf-8") as handle:
            lines = handle.readlines()
        found = False
        output = []
        for line in lines:
            if line.strip().startswith(key + "="):
                output.append("%s=%s\n" % (key, value))
                found = True
            else:
                output.append(line)
        if not found:
            output.append("%s=%s\n" % (key, value))
        temporary = SECRETS + ".relay_tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            handle.writelines(output)
        os.chmod(temporary, 0o600)
        os.replace(temporary, SECRETS)
        return True
    except OSError:
        return False


def read_device_id():
    try:
        with open(DEVICE_FILE, encoding="utf-8") as handle:
            value = handle.read().strip()
    except OSError:
        return ""
    if not value or value == "Initializing Secure Link...":
        return ""
    return value


def tailscale_status():
    try:
        proc = subprocess.run(
            ["docker", "exec", TS_CONTAINER, TS_BIN, "status", "--json"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=20,
            text=True,
        )
        if proc.returncode != 0:
            return None
        return json.loads(proc.stdout or "{}")
    except Exception:
        return None


def resolve_ip(host, configured):
    """Tailnet address for the relay: explicit config wins, else status --json."""
    if configured:
        return configured
    status = tailscale_status()
    if not status:
        return ""
    short = host.split(".")[0].lower()
    candidates = [status.get("Self") or {}]
    candidates.extend(status.get("Peer") or [])
    for node in candidates:
        dns = str(node.get("DNSName") or "").rstrip(".").lower()
        name = str(node.get("HostName") or "").lower()
        computed = str(node.get("ComputedName") or "").lower()
        if short and short in (dns.split(".")[0], name, computed):
            addresses = node.get("TailscaleIPs") or []
            if addresses:
                return str(addresses[0])
            if node.get("TailscaleIP"):
                return str(node["TailscaleIP"])
    return ""


def post_enroll(ip, port, host, device_id):
    """POST /api/enroll over a TLS socket carried by tailscale nc."""
    left, right = socket.socketpair()
    proc = subprocess.Popen(
        ["docker", "exec", "-i", TS_CONTAINER, TS_BIN, "nc", ip, str(port)],
        stdin=left.fileno(),
        stdout=left.fileno(),
        stderr=subprocess.PIPE,
        close_fds=True,
    )
    left.close()
    connection = None
    try:
        connection = ssl.create_default_context().wrap_socket(
            right, server_hostname=host
        )
        connection.settimeout(TIMEOUT)
        body = json.dumps({"device_id": device_id}).encode("utf-8")
        request = (
            "POST /api/enroll HTTP/1.1\r\n"
            "Host: %s:%s\r\n"
            "Content-Type: application/json\r\n"
            "Content-Length: %d\r\n"
            "Connection: close\r\n"
            "\r\n" % (host, port, len(body))
        ).encode("ascii") + body
        connection.sendall(request)
        response = b""
        while True:
            chunk = connection.recv(4096)
            if not chunk:
                break
            response += chunk
            if len(response) > 65536:
                break
    finally:
        if connection is not None:
            try:
                connection.close()
            except OSError:
                pass
        else:
            try:
                right.close()
            except OSError:
                pass
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
    head, _, payload = response.partition(b"\r\n\r\n")
    status_line = head.split(b"\r\n", 1)[0].decode("ascii", "replace")
    try:
        status = int(status_line.split()[1])
    except (IndexError, ValueError):
        status = 0
    return status, payload


def main():
    values = read_kv()
    if values is None:
        log("cannot read %s" % SECRETS)
        return 1
    if values.get(TOKEN_KEY, "").strip():
        log("already has a token")
        return 0
    # first_boot passes the chosen relay candidate in the environment and sets
    # CYTECH_AI_RELAY_PREFER_ENV=1 (it has already applied any per-unit
    # .cytech_secrets override). Without that flag, .cytech_secrets overrides
    # the fleet default as before.
    env_url = os.environ.get("CYTECH_AI_RELAY_URL", "").strip()
    env_ip = os.environ.get("CYTECH_AI_RELAY_IP", "").strip()
    if PREFER_ENV and env_url:
        url = env_url
        configured_ip = env_ip
    else:
        url = values.get("CYTECH_AI_RELAY_URL", "").strip() or env_url
        configured_ip = (
            values.get("CYTECH_AI_RELAY_IP", "").strip() or env_ip
        )
    if not url:
        log("CYTECH_AI_RELAY_URL is not set")
        return 1
    device_id = read_device_id()
    if not device_id:
        log("device_id is not ready")
        return 1
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname:
        log("CYTECH_AI_RELAY_URL must be an https URL")
        return 1
    host = parsed.hostname
    port = parsed.port or 443
    ip = resolve_ip(host, configured_ip)
    if not ip:
        log("cannot find the relay in the tailnet -- is this unit online?")
        return 1

    last = ""
    for attempt in range(1, ATTEMPTS + 1):
        if attempt > 1:
            time.sleep(DELAY)
        try:
            status, payload = post_enroll(ip, port, host, device_id)
        except Exception as exc:
            last = type(exc).__name__
            log("attempt %d/%d: connection failed (%s)" % (attempt, ATTEMPTS, last))
            continue
        if status == 200:
            try:
                result = json.loads(payload.decode("utf-8", "replace"))
            except Exception:
                result = {}
            token = str(result.get("token") or "").strip()
            prefix = str(result.get("prefix") or (token[:12] if token else ""))
            if token and write_kv(TOKEN_KEY, token):
                log("enrolled (prefix %s)" % prefix)
                return 0
            log("response did not contain a usable token")
            return 1
        last = "HTTP %s" % status
        log("attempt %d/%d: relay answered HTTP %s" % (attempt, ATTEMPTS, status))
        if status in (400, 401, 403, 404):
            break
    log("enrollment failed (%s) -- first_boot will try the next relay or retry next boot" % last)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
