#!/bin/bash
# Grants the Cytech operator SSH key access for 10 hours. Invoked by the
# "Remote Support Access" toggle turning on (packages/cytech.yaml). Takes
# effect immediately (does not wait for a reboot/maintenance pass) by
# re-running the same authorized_keys sync ensure_ssh_admin_access() does in
# first_boot.sh -- duplicated here rather than shared, consistent with how
# this repo already duplicates that read-modify-write Supervisor API pattern
# elsewhere (ensure_reset_watcher, reset.sh).
exec >> /config/cytech_update.log 2>&1
echo "=== enable_remote_support.sh $(date) ==="

# Supervisor API transport. This script runs both in the Core container (the
# toggle's shell_command) and inside the SSH add-on (first_boot.sh's
# alert-email activation). Core uses the Supervisor Unix socket because
# token-over-TCP with Core's SUPERVISOR_TOKEN is deprecated (stops in HA
# 2027.6); the add-on, which never gets SUPERVISOR_SOCKET, keeps using its own
# token. Usage: sup_curl <path> [curl args...]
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

# 10 hours, not 4: the window has to outlast the gap between a customer
# pressing the toggle and the operator seeing it, and customers sit in
# time zones up to 12 h away from Cytech's. Four hours repeatedly expired
# before an overseas owner's working day overlapped the operator's. Keep
# this in step with the duration of timer.remote_support_access in
# packages/cytech.yaml -- the HA timer is what turns the toggle back off,
# this timestamp is what first_boot.sh trusts on the next Core start.
EXPIRES=$(( $(date +%s) + 36000 ))
echo "$EXPIRES" > /config/.remote_support_expires_at

PUB_KEY=$(cat /config/.ssh/id_rsa.pub 2>/dev/null)
OPERATOR_KEY=$(cat /config/operator_pubkey.txt 2>/dev/null)
if [ -z "$OPERATOR_KEY" ]; then
  echo "ERROR: /config/operator_pubkey.txt missing or empty -- cannot grant remote support access."
  exit 1
fi
AUTH_KEYS_JSON=$(jq -cn --arg a "$PUB_KEY" --arg b "$OPERATOR_KEY" '[$a, $b]')

SSH_INFO=$(sup_curl /addons/a0d7b954_ssh/info -s)
echo "$SSH_INFO" | jq --argjson keys "$AUTH_KEYS_JSON" \
  '.data.options | .ssh.authorized_keys = $keys | {options: .}' \
  > /tmp/remote_support_opts.json
sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
     -d @/tmp/remote_support_opts.json

# The options POST above alone does NOT take effect on an already-running
# addon (confirmed live -- no config-watcher process exists in that
# container to notice the change; it only regenerates authorized_keys the
# next time the container itself restarts). Directly overwrite the live
# file instead so this takes effect within seconds, not at some future
# restart -- OpenSSH re-reads AuthorizedKeysFile per new connection, so this
# doesn't disrupt any already-open session (including this device's own
# always-on password access).
ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
  "printf '%s\n%s\n' \"$PUB_KEY\" \"$OPERATOR_KEY\" > /etc/ssh/authorized_keys"

echo "Remote support access granted until $(date -d "@${EXPIRES}")."
