#!/bin/bash
# v62: hand the owner's typed address from a dashboard button press to the
# long-running script behind it.
#
# HA runs a TEMPLATED shell_command with shlex.split() and shell=False, so a
# long-running script in that mode cannot detach (`&`, `>>`, `</dev/null` are
# literal arguments) and is killed at the 60 s shell_command timeout -- a real
# Enable was, mid-install, leaving its lock behind. The long-running commands
# are therefore STATIC (shell mode), which detaches but cannot carry the
# address. The scripts cannot read input_text.cytech_alert_recipient
# themselves either: the Core-to-Supervisor /core/api proxy answers 401 on the
# fleet units (measured on cytech.local 2026-12-02).
#
# So the buttons first call this quick, synchronous helper (templated, but it
# finishes in milliseconds, far inside the timeout) with the validated
# address; it saves the address and the detached script consumes and deletes
# it. One press, one file; a later press overwrites it.
#
# Usage: bash /config/cytech_owner_email_save.sh '<email>'
REQUEST=/config/.cytech_ai_owner_email_request

EMAIL=$(printf '%s' "${1:-}" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

# Same expression as the template button guard and cytech_register_email.sh.
# The button already blocks invalid input before the shell command runs; this
# second check keeps a direct invocation from writing anything unusable.
if ! printf '%s' "$EMAIL" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
  echo "owner_email_save: refused: not a valid email address" >&2
  exit 2
fi

umask 077
printf '%s\n' "$EMAIL" > "$REQUEST.tmp" && mv "$REQUEST.tmp" "$REQUEST"
