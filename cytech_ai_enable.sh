#!/bin/bash
# v62: owner-initiated Cytech AI Assistant enable / disable.
#
# The dashboard's "Enable AI Assistant" button calls this with the address in
# "My Email for Alerts" (handed over through cytech_owner_email_save.sh --
# see the read below for why); "Disable AI Assistant" calls it with --disable.
#
# Consent is the owner's, and the record is a non-secret local marker:
# /config/.cytech_ai_enabled. The fleet update can therefore ship the whole
# capability -- install script, enrollment helper, relay address -- and every
# unit stays untouched until its owner turns the assistant on. The relay
# authorises the unit by its Tailscale identity when it enrolls, so no token
# or key has to be provisioned per unit by hand.
#
# Enabling also registers the system with Cytech using the same address, so
# the owner's one press covers both jobs:
#   1. write the consent marker FIRST -- a first-time registration can
#      regenerate the email package and restart Home Assistant, which kills
#      this script; with the marker already on disk the next first_boot pass
#      finishes the AI setup on its own;
#   2. run cytech_register_email.sh best-effort. If the SMTP credentials have
#      not been fetched yet, the address is parked in
#      /config/.cytech_register_pending and first_boot retries once they are;
#   3. run first_boot.sh --ai-only, which is exactly ensure_ai_assistant()
#      (install, enroll, configure, start). The full maintenance pass is
#      deliberately not used here: it also checks for fleet updates, and an
#      update landing mid-enable would restart Core and cut the setup off.
#
# Disabling removes the marker, stops the App, and forgets the cached token
# (add-on options and .cytech_secrets) so a later re-enable enrolls fresh.
# The proxy revokes the previous token on re-enrollment.
#
# Nothing here prints the owner's address or a token. Status for the dashboard
# card is written to /config/.cytech_ai_result as JSON {ts,status,message}.
exec >> /config/cytech_ai.log 2>&1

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

RESULT=/config/.cytech_ai_result
PENDING=/config/.cytech_register_pending
LOCK=/tmp/.cytech_ai_enable.lock

set_result() {
  python3 - "$1" "$2" <<'PY'
import json
import os
import sys
import time

path = os.environ.get("CYTECH_AI_RESULT_FILE", "/config/.cytech_ai_result")
try:
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"ts": int(time.time()), "status": sys.argv[1],
                   "message": sys.argv[2]}, handle)
    os.chmod(path, 0o600)
except OSError:
    pass
PY
}

AI_SLUG_OF() {
  sup_curl /addons -s \
    | jq -r '.data.addons[]? | select(.slug | endswith("_cytech_ai_assistant")) | .slug' \
    | head -n1
}

# Disable is deliberately handled BEFORE the enable lock is taken. It is
# idempotent and must always work: an Enable killed mid-run (Core restart,
# update, old shell_command timeout) leaves /tmp/.cytech_ai_enable.lock behind,
# and waiting out the 30-minute stale timeout would leave the owner unable to
# switch the assistant off from the dashboard. Disable also drops the lock so
# the next Enable starts clean.
if [ "${1:-}" = "--disable" ]; then
  echo "Disabling the Cytech AI Assistant."
  rm -rf "$LOCK"
  rm -f /config/.cytech_ai_enabled "$PENDING"
  AI_SLUG=$(AI_SLUG_OF)
  if [ -n "$AI_SLUG" ]; then
    sup_curl "/addons/${AI_SLUG}/stop" -s -X POST >/dev/null
    # Forget the per-unit token so a later Enable enrolls a fresh one. Keep
    # the other options (proxy, model) exactly as they are.
    PAYLOAD=$(sup_curl "/addons/${AI_SLUG}/info" -s \
      | jq -c '(.data.options // {}) | .installation_token = "" | {options: ., ingress_panel: false}')
    if ! sup_curl "/addons/${AI_SLUG}/options" -sf -X POST \
      -H "Content-Type: application/json" -d "$PAYLOAD" >/dev/null; then
      # Older Supervisors reject ingress_panel at the top level; the token
      # still has to go.
      PAYLOAD=$(printf '%s' "$PAYLOAD" | jq -c 'del(.ingress_panel)')
      sup_curl "/addons/${AI_SLUG}/options" -s -X POST \
        -H "Content-Type: application/json" -d "$PAYLOAD" >/dev/null
    fi
  fi
  python3 - <<'PY'
import os

path = "/config/.cytech_secrets"
try:
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
except OSError:
    raise SystemExit(0)
kept = [line for line in lines if not line.strip().startswith("CYTECH_AI_TOKEN=")]
if len(kept) != len(lines):
    temporary = path + ".ai_tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        handle.writelines(kept)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
PY
  # An update-available alert no longer applies once the assistant is off;
  # clear it so it cannot sit on top of the offer card.
  sup_curl /core/api/services/persistent_notification/dismiss -s -X POST \
    -H "Content-Type: application/json" \
    -d '{"notification_id":"cytech_ai_assistant_update"}' >/dev/null
  set_result "disabled" "The Cytech AI Assistant is turned off."
  echo "Cytech AI Assistant disabled."
  exit 0
fi

# One press at a time. A double tap must not start two install/enroll passes.
# The lock is dropped when this script exits; a lock left by a killed pass
# goes stale after 30 minutes.
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -mmin +30 2>/dev/null)" ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rm -rf "$LOCK"' EXIT

EMAIL=$(printf '%s' "${1:-}" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
# The dashboard button calls this with no argument (see packages/cytech.yaml:
# a templated shell_command would run under shlex.split with shell=False, so
# it neither detaches nor times out sanely). The static command it runs
# instead cannot carry the address, and the Core-to-Supervisor /core/api
# proxy answers 401, so the button saves the address a moment earlier with
# cytech_owner_email_save.sh; consume that one-shot file here. An explicit
# argument (manual invocation) still wins, but the file is still consumed so
# a stale address cannot outlive its press.
REQUEST=/config/.cytech_ai_owner_email_request
if [ -f "$REQUEST" ]; then
  REQUEST_EMAIL=$(cat "$REQUEST" 2>/dev/null | tr -d '\r\n')
  rm -f "$REQUEST"
  if [ -z "$EMAIL" ]; then
    EMAIL="$REQUEST_EMAIL"
  fi
fi
if [ -z "$EMAIL" ]; then
  # cat, not a `< file` redirect: the redirect's "No such file" error is
  # emitted by bash itself and escapes a 2>/dev/null on the command, writing
  # a scary line into the owner log on a fresh, never-registered unit.
  EMAIL=$(cat /config/.cytech_registered 2>/dev/null | tr -d '\r\n')
fi
if ! printf '%s' "$EMAIL" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
  set_result "error" "Enter your email address in My Email for Alerts, then press Enable AI Assistant again."
  echo "Enable refused: no valid email address."
  exit 2
fi
if [ ! -f /config/cytech_ai_enroll.py ] || [ ! -f /config/first_boot.sh ]; then
  set_result "error" "The fleet files for the AI Assistant are missing on this system. Try again after the next software update."
  echo "Enable refused: payload files missing."
  exit 3
fi

# Consent on disk before anything that can restart Core (see header).
: > /config/.cytech_ai_enabled
set_result "starting" "Turning on the Cytech AI Assistant. This can take a few minutes; the panel appears in the sidebar when it is ready."
echo "Cytech AI Assistant enabled by the owner -- starting setup."

# Registration rides along with the opt-in. Repeated calls for the address
# already on file are a quiet no-op inside the script.
REGISTERED=$(cat /config/.cytech_registered 2>/dev/null | tr -d '\r\n')
if [ "$REGISTERED" != "$EMAIL" ]; then
  if bash /config/cytech_register_email.sh "$EMAIL"; then
    rm -f "$PENDING"
  elif ! grep -q '^CY_SMTP_USER=.' /config/.cytech_secrets 2>/dev/null \
    || ! grep -q '^CY_SMTP_PASS=.' /config/.cytech_secrets 2>/dev/null; then
    # Credentials not fetched yet (first boot of a fresh unit). first_boot
    # retries the registration once ensure_smtp_credential has run.
    printf '%s\n' "$EMAIL" > "$PENDING"
    chmod 600 "$PENDING"
    echo "SMTP credentials not ready -- registration parked for the next pass."
  else
    echo "Registration did not complete -- the owner can press Enable again."
  fi
fi

# Detach-free: this script is already detached by its shell_command caller,
# and running first_boot inline keeps the lock held for the whole pass.
bash /config/first_boot.sh --ai-only
echo "AI-only setup pass finished."
