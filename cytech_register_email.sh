#!/bin/bash
# v40: owner alert-email registration, final owner-facing flow. The OWNER
# supplies only their own address (the "My Email" field -- renamed from
# "Cytech Alert Email": the address is the owner's, not Cytech's, and the old
# name read as if it were Cytech's address). Pressing Register:
#   empty field   -> status "Enter your email first, then press Register."
#                    NOTHING is sent -- no blank notices in support@cytech.biz
#   valid address -> ONE mail To: the owner, Cc: support@cytech.biz: the owner
#                    sees a confirmation in their own inbox and Cytech still
#                    gets the registration notice (unit + owner address) for
#                    the unit<->owner registry. A wrong address fails at send
#                    time with an explicit status, and nothing is stored.
#   no SMTP creds -> "still finishing setup" status (v52c): the credentials
#                    arrive automatically -- ensure_smtp_credential (first_boot.sh)
#                    fetches them from the private repo at every maintenance
#                    pass on any unit whose .cytech_secrets carries
#                    CYTECH_SECRETS_TOKEN -- so this is a transient state and
#                    the owner is never sent to an installer (that wording was
#                    a dead end for a freshly re-imaged unit). The owner can
#                    still never make the system send mail; only the fetched
#                    credentials can.
#   no token      -> v55: pre-2026-09-06 images have no CYTECH_SECRETS_TOKEN,
#                    so the fetch above never runs and "press Register again"
#                    was a promise the unit could not keep. The status now
#                    says a one-time Cytech activation is needed. The boot
#                    path opens a Remote Support window for it automatically
#                    (first_boot.sh request_email_activation); the owner only
#                    acts if that did not happen.
# Every outcome ALSO writes /config/.cytech_register_popup, which the v40
# automation turns into a screen popup -- Register always has a visible
# return status, not just the small inline line. CY_SMTP_RECIPIENT is stored
# in /config/.cytech_secrets (never in this repo; USER/PASS self-heal from
# the private repo at every maintenance pass). Runs in HA Core's container
# via shell_command with the email as $1.
#
# Usage: bash /config/cytech_register_email.sh '<email>'
#        bash /config/cytech_register_email.sh '<email>' --dry-run
#        bash /config/cytech_register_email.sh            # dashboard button:
#               reads the address cytech_owner_email_save.sh saved
#
# --dry-run validates and prints the plan but writes/sends nothing (used for
# pre-deployment testing). This script never prints a credential value.
#
# A successful registration is also logged (unit, owner email, firmware
# version, timestamp) to a Google Sheet via an Apps Script web app, for a
# fleet-wide running count/list of registered units -- entirely best-effort:
# needs CY_SHEETS_WEBHOOK_URL + CY_SHEETS_SECRET in .cytech_secrets (seeded
# once at provisioning; never in this repo), and any failure here
# (missing config, offline, endpoint error) never affects the owner-facing
# outcome of the Register press.
# Supervisor API transport. Calling the Supervisor with Core's
# SUPERVISOR_TOKEN over TCP is deprecated and stops working in HA 2027.6;
# from inside the Core container (where shell_command runs this script) the
# Supervisor Unix socket is the supported route. Add-on containers never get
# SUPERVISOR_SOCKET, so there the add-on's own token over TCP stays correct.
# Usage: sup_curl <path> [curl args...]
sup_curl() {
  local path="$1" sock
  shift
  sock="${SUPERVISOR_SOCKET:-}"
  if [ -z "$sock" ] || [ ! -S "$sock" ]; then
    sock=/run/supervisor/supervisor/core/supervisor.sock
  fi
  if [ -S "$sock" ]; then
    curl --unix-socket "$sock" "http://localhost${path}" "$@"
  else
    curl -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" "http://supervisor${path}" "$@"
  fi
}

EMAIL="${1:-}"
DRY="${2:-}"
REQUEST=/config/.cytech_ai_owner_email_request
if [ -f "$REQUEST" ]; then
  # One-shot handoff from the dashboard button: the long-running shell_command
  # behind this script is static so it can detach, and therefore cannot carry
  # the address (packages/cytech.yaml and cytech_owner_email_save.sh explain
  # why). Consume the file even when an explicit argument is present, so a
  # stale address cannot outlive the press that wrote it.
  REQUEST_EMAIL=$(cat "$REQUEST" 2>/dev/null | tr -d '\r\n')
  rm -f "$REQUEST"
  if [ -z "$EMAIL" ]; then
    EMAIL="$REQUEST_EMAIL"
  fi
fi

# The actual work is a single python run so the secrets file is edited
# atomically and the mail goes out with a properly-framed message. Bash then
# runs the email package generator (and core restart, if the recipient
# actually changed) AFTER the mail + state are persisted -- never after a
# restart, which would kill this script mid-flight.
OUT=$(python3 - "$EMAIL" "$DRY" << 'PYEOF' 2>&1
import http.client
import json
import os
import re
import socket
import sys
import smtplib
import time
import urllib.request
from email.message import EmailMessage

EMAIL = sys.argv[1].strip()
DRY = sys.argv[2] == '--dry-run'
CFG = '/config/.cytech_secrets'
REG = '/config/.cytech_registered'
RESULT = '/config/.cytech_register_result'
POPUP = '/config/.cytech_register_popup'

def write_files(status, message):
    # both files share the shape {ts, status, message}: the popup file backs
    # the screen popup automation, the result file backs the inline line.
    data = '{"ts": %d, "status": "%s", "message": "%s"}' % (
        int(time.time()), status, message.replace('\\', '\\\\').replace('"', '\\"'))
    for path in (RESULT, POPUP):
        with open(path, 'w') as f:
            f.write(data)
        os.chmod(path, 0o600)

def outcome(status, message):
    # shares the caller's stdout: bash decides what to do from the exit code.
    # DRY always exits 4 (no state change, nothing to generate downstream).
    if not DRY:
        write_files(status, message)
    print('%s: %s' % (status, message))
    sys.exit(4 if DRY else (0 if status == 'OK' else 2))

if not EMAIL:
    outcome('ERROR', 'Enter your email first, then press Register.')

if not re.fullmatch(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}", EMAIL):
    outcome('ERROR', 'Email address rejected -- check the spelling, e.g. name@example.com')

UNIT = ''
if os.path.exists('/config/device_id.txt'):
    with open('/config/device_id.txt') as f:
        UNIT = f.read().strip()

VALUES = {}
if os.path.exists(CFG):
    with open(CFG) as f:
        for line in f:
            line = line.strip()
            if line and '=' in line and not line.startswith('#'):
                k, v = line.split('=', 1)
                VALUES[k.strip()] = v.strip()

if not VALUES.get('CY_SMTP_PASS') or not VALUES.get('CY_SMTP_USER'):
    # v55: without CYTECH_SECRETS_TOKEN the credentials can never arrive, so
    # "press Register again in a few minutes" was untrue and cost real
    # support rounds. Say what is actually needed; the boot path arms Remote
    # Support for this automatically (first_boot.sh request_email_activation).
    if not VALUES.get('CYTECH_SECRETS_TOKEN'):
        outcome('ERROR', 'Alert emails need a one-time activation by Cytech '
                         'and cannot finish by pressing Register again. '
                         'Remote Support Access opens automatically for this; '
                         'if it is off on the Config Files page, switch it on '
                         'and contact support@cytech.biz.')
    outcome('ERROR', 'Alert emails are still finishing setup on this system '
                     '-- this finishes automatically. Please press Register '
                     'again in a few minutes.')

existing = ''
if os.path.exists(REG):
    with open(REG) as f:
        existing = f.read().strip()

if DRY:
    print('DRY-RUN: unit=%s creds=OK registered=%r would %s' % (
        UNIT, existing,
        'email a confirmation to %s (Cytech on copy) and store it' % EMAIL
        if existing != EMAIL else 'report already-registered'))
    sys.exit(4)

if existing == EMAIL:
    outcome('OK', 'Already registered -- alert emails go to %s' % EMAIL)

# v62: what the owner's confirmation shows about the software on this unit.
# Config files version is the fleet payload (.cytech_version); Comfort app
# version comes from Supervisor, which holds the authoritative installed
# version (a repository tag can be newer than what is actually running).
# A failed lookup never blocks registration -- the field just reads unknown.
FW = ''
if os.path.exists('/config/.cytech_version'):
    with open('/config/.cytech_version') as f:
        FW = f.read().strip()

class _UnixHTTPConnection(http.client.HTTPConnection):
    """HTTPConnection over the Supervisor's Unix socket."""

    def __init__(self, socket_path, timeout=10):
        super().__init__('localhost', timeout=timeout)
        self._socket_path = socket_path

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._socket_path)
        self.sock = sock


def supervisor_addons():
    # Core's SUPERVISOR_TOKEN over TCP is deprecated (stops in HA 2027.6).
    # Inside Core the Supervisor Unix socket is the supported transport; the
    # token path stays for add-on context and older HA versions.
    socket_path = (os.environ.get('SUPERVISOR_SOCKET')
                   or '/run/supervisor/supervisor/core/supervisor.sock')
    if socket_path and os.path.exists(socket_path):
        connection = _UnixHTTPConnection(socket_path)
        try:
            connection.request('GET', '/addons')
            body = connection.getresponse().read()
        finally:
            connection.close()
        return json.loads(body.decode('utf-8', 'replace')).get('data', {}).get('addons', [])
    token = os.environ.get('SUPERVISOR_TOKEN', '')
    if not token:
        return []
    req = urllib.request.Request(
        'http://supervisor/addons',
        headers={'Authorization': 'Bearer ' + token})
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.load(resp).get('data', {}).get('addons', [])


COMFORT_APP = ''
try:
    ADDONS = supervisor_addons()
    COMFORT_APP = ', '.join(
        str(a.get('version') or '') for a in ADDONS
        if str(a.get('slug') or '').endswith('_cytech_comfort_mqtt')
        and a.get('version'))
except Exception:
    COMFORT_APP = ''

# 1. update CY_SMTP_RECIPIENT in the secrets file, atomically, only if changed
new_lines = []
found = False
want = 'CY_SMTP_RECIPIENT=%s' % EMAIL
if os.path.exists(CFG):
    with open(CFG) as f:
        for line in f.read().splitlines():
            if line.strip().startswith('CY_SMTP_RECIPIENT='):
                new_lines.append(want)
                found = True
            else:
                new_lines.append(line)
    if not found:
        new_lines.append(want)
    text = '\n'.join(new_lines) + '\n'
    with open(CFG) as f:
        old = f.read()
    if old != text:
        fd = '%s.tmp' % CFG
        with open(fd, 'w') as f:
            f.write(text)
        os.chmod(fd, 0o600)
        os.replace(fd, CFG)
        SECRETS_CHANGED = True
    else:
        SECRETS_CHANGED = False
else:
    with open(CFG, 'w') as f:
        f.write(want + '\n')
    os.chmod(CFG, 0o600)
    SECRETS_CHANGED = True

# 2. ONE mail: To the owner, Cc support@cytech.biz -- the owner gets their
# confirmation (the button visibly does something for them; a wrong address
# fails HERE, so no silent typos) and Cytech still gets the registration
# notice (unit + owner address) for the unit<->owner registry.
msg = EmailMessage()
msg['From'] = VALUES['CY_SMTP_USER']
msg['To'] = EMAIL
msg['Cc'] = 'support@cytech.biz'
msg['Subject'] = 'Cytech alert email confirmation: %s' % (UNIT or 'unknown-unit')
msg.set_content(
    'This is an automated confirmation from a Cytech system.\n'
    'System: %s\n'
    'Config files version: %s\n'
    'Comfort app version: %s\n\n'
    'Alert emails from this system (e.g. storage trouble, restart loops) '
    'will be sent to:\n'
    '%s\n\n'
    'If you are not the owner of this system, no action is needed -- you can '
    'ignore this message.' % (
        UNIT or 'unknown-unit', FW or 'unknown', COMFORT_APP or 'unknown',
        EMAIL))

send_err = None
for attempt in (1, 2):
    try:
        with smtplib.SMTP_SSL('smtp.gmail.com', 465, timeout=20) as smtp:
            smtp.login(VALUES['CY_SMTP_USER'], VALUES['CY_SMTP_PASS'])
            smtp.send_message(msg)
        send_err = None
        break
    except Exception as e:
        send_err = e
        time.sleep(3)

if send_err is not None:
    outcome('ERROR', 'Could not send the confirmation to %s (%s) -- check the '
                     'spelling and press Register again'
                     % (EMAIL, type(send_err).__name__))

# 3. persist the registered state ONLY after the mail is out
with open(REG, 'w') as f:
    f.write(EMAIL)
os.chmod(REG, 0o600)

print('MAIL-SENT recipient=%s secrets_changed=%s config=%s comfort_app=%s'
      % (EMAIL, SECRETS_CHANGED, FW or '?', COMFORT_APP or '?'))

# 4. best-effort fleet registration log (a running count of registered units
# in a Google Sheet, via an Apps Script web app). Never blocks or fails the
# registration -- no URL/secret configured, no network, or any error here is
# silently swallowed; the owner's confirmation mail above is the only outcome
# that matters to them. Read fresh from .cytech_secrets (VALUES was loaded
# before the SMTP check above and still has whatever was there then).
SHEETS_URL = VALUES.get('CY_SHEETS_WEBHOOK_URL')
SHEETS_SECRET = VALUES.get('CY_SHEETS_SECRET')
if SHEETS_URL and SHEETS_SECRET:
    try:
        payload = json.dumps({
            'secret': SHEETS_SECRET, 'unit': UNIT, 'email': EMAIL,
            'version': FW, 'comfort_app': COMFORT_APP,
        }).encode('utf-8')
        req = urllib.request.Request(
            SHEETS_URL, data=payload, method='POST',
            headers={'Content-Type': 'application/json'})
        urllib.request.urlopen(req, timeout=10).read()
        print('SHEETS-LOG-OK')
    except Exception as e:
        print('SHEETS-LOG-FAILED: %s' % e)

outcome('OK', 'Registered with Cytech -- alert emails go to %s' % EMAIL)
PYEOF
)
RC=$?
echo "$OUT" >> /config/cytech_update.log

[ "$RC" = "4" ] && exit 0               # dry run: nothing to do
if [ "$RC" != "0" ]; then
  echo "register_email: failed (rc=$RC)" >> /config/cytech_update.log
  exit "$RC"
fi

# ALWAYS run the email package generator now -- it byte-compares, so an
# unchanged package prints "no change" and never restarts. Gating it on
# "recipient changed" was wrong: with the credentials arriving automatically
# (and a recipient possibly already recorded), a first-time owner press may
# change NOTHING in the secrets file while the package still has never been
# generated on this device -- email would silently not work until the next
# boot. The restart
# (if any) happens LAST, after the mail and the registered state are on disk.
RESULT=$(python3 /config/cytech_email_gen.py 2>&1)
echo "$RESULT" >> /config/cytech_update.log
if echo "$RESULT" | grep -qE "written|removed"; then
  echo "Email package changed -- restarting HA to load it." >> /config/cytech_update.log
  # v45: mark this as a planned restart so record_boot_event() (first_boot.sh)
  # doesn't count it toward Repeated Restarts -- an owner pressing Register is
  # not an instability signal.
  touch /config/.cytech_planned_restart 2>/dev/null || true
  sup_curl /core/restart -s -X POST >/dev/null || true
fi
