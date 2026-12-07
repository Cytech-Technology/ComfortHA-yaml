#!/bin/bash
# Revokes the Cytech operator SSH key. Invoked either by the customer
# manually flipping the "Remote Support Access" toggle off, or by the
# 10-hour timer forcing that toggle off (packages/cytech.yaml) -- one
# authoritative disable path for both cases. Takes effect immediately,
# same pattern as enable_remote_support.sh.
exec >> /config/cytech_update.log 2>&1
echo "=== disable_remote_support.sh $(date) ==="

# Supervisor API transport. This script runs both in the Core container (the
# toggle/timer shell_command) and inside the SSH add-on (first_boot.sh's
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

rm -f /config/.remote_support_expires_at

PUB_KEY=$(cat /config/.ssh/id_rsa.pub 2>/dev/null)
AUTH_KEYS_JSON=$(jq -cn --arg a "$PUB_KEY" '[$a]')

SSH_INFO=$(sup_curl /addons/a0d7b954_ssh/info -s)
echo "$SSH_INFO" | jq --argjson keys "$AUTH_KEYS_JSON" \
  '.data.options | .ssh.authorized_keys = $keys | {options: .}' \
  > /tmp/remote_support_opts.json
sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
     -d @/tmp/remote_support_opts.json

# See enable_remote_support.sh -- the options POST alone doesn't take effect
# on an already-running addon, so directly overwrite the live file too.
ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
  "printf '%s\n' \"$PUB_KEY\" > /etc/ssh/authorized_keys"

echo "Remote support access revoked."
