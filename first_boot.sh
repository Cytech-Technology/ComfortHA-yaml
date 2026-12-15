#!/bin/bash
#25/5/26
exec > /config/deployment_debug.log 2>&1

# Source device-specific secrets before set -x to keep credentials out of debug log
{ set +x; } 2>/dev/null
if [ -f /config/.cytech_secrets ]; then
  source /config/.cytech_secrets
else
  echo "ERROR: /config/.cytech_secrets not found. Cannot provision."
  exit 1
fi

set -x
echo "Starting Zero-Touch Deployment..."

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

# Remote-access provider selection. Tailscale remains the default for every
# existing unit; a unit opts into Cloudflare Tunnel with
# CYTECH_REMOTE_PROVIDER=cloudflare in /config/.cytech_secrets (sourced above
# before set -x). Read at call time so tests/sourcing see the same value.
remote_provider() {
  local P="${CYTECH_REMOTE_PROVIDER:-tailscale}"
  P=$(printf '%s' "$P" | tr 'A-Z' 'a-z' | tr -d '[:space:]')
  case "$P" in
    cloudflare) echo cloudflare ;;
    *) echo tailscale ;;
  esac
}

# Self-heal the update source. A unit whose CYTECH_MANIFEST_URL is not the
# canonical `main` one cannot update at all: the retired `test` branch would
# leave it on its old version reporting "up to date" (truthfully, relative to
# that frozen source) forever, while any other ref -- a release tag left
# behind by a service visit, a commit SHA, no ref at all -- makes
# cytech_update.sh build a download base that 404s, so the owner sees "Update
# failed while downloading ...". Repoint it at `main` once, keeping the
# original line in a backup so nothing is lost; silent no-op otherwise.
# Fleet port of the v13 rescue repair, which reached stranded units through
# the retired `test` branch -- this makes the repair permanent on the main
# line, for any unit that was left pointed elsewhere or gets left there
# again. Deliberately never touches a local mirror or another repo. Called
# here, above the .zero_touch_completed branch, so it also repairs a unit
# still sealed in its box (which provisions and updates in one pass) and
# before anything reads the URL. Shares its logic verbatim with
# cytech_check_only.sh, which repairs at Check for Update instead.
ensure_manifest_url_current() {
  local f=/config/.cytech_secrets
  [ -f "$f" ] || return 0
  local cur ref
  cur=$(grep '^CYTECH_MANIFEST_URL=' "$f" | head -n1 | cut -d= -f2-)
  # tolerate a hand-edited CR, trailing blanks or surrounding quotes
  cur=$(printf '%s' "$cur" | tr -d '\r' | sed 's/[[:space:]]*$//; s/^"//; s/"$//')
  # this repo on its real host only -- never a local mirror, never another repo
  case "$cur" in
    https://raw.githubusercontent.com/slychiu/ComfortHA-yaml/*) ;;
    *) return 0 ;;
  esac
  ref="${cur#https://raw.githubusercontent.com/slychiu/ComfortHA-yaml/}"
  case "$ref" in
    manifest.json) ;;                            # no ref -- default branch
    */manifest.json)
      ref="${ref%/manifest.json}"
      case "$ref" in */*) return 0 ;; esac       # unexpected shape -- leave it
      if [ "$ref" = main ]; then return 0; fi ;;
    *) return 0 ;;
  esac
  [ -f "${f}.bak_pre_manifest_repair" ] || cp "$f" "${f}.bak_pre_manifest_repair"
  sed -i 's|^CYTECH_MANIFEST_URL=.*|CYTECH_MANIFEST_URL=https://raw.githubusercontent.com/slychiu/ComfortHA-yaml/main/manifest.json|' "$f"
  # The file was sourced above, before this rewrite -- refresh the variable too,
  # so the update check later in this same run already uses the new URL.
  CYTECH_MANIFEST_URL=$(grep '^CYTECH_MANIFEST_URL=' "$f" | head -n1 | cut -d= -f2-)
  echo "MANIFEST SELF-HEAL: CYTECH_MANIFEST_URL repointed to ${CYTECH_MANIFEST_URL} (backup: ${f}.bak_pre_manifest_repair)"
}

ensure_manifest_url_current

apply_discard_fix() {
  printf 'ACTION=="add", KERNEL=="mmcblk0", SUBSYSTEM=="block", ATTR{queue/discard_max_bytes}="0"\n' \
    > /config/.discard_rule.tmp
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    "docker run --rm --entrypoint sh \
      -v /mnt/overlay:/host_overlay \
      -v /mnt/data/supervisor/homeassistant:/ha_config:ro \
      \$(docker inspect homeassistant --format '{{.Config.Image}}') \
      -c 'mkdir -p /host_overlay/etc/udev/rules.d && cp /ha_config/.discard_rule.tmp /host_overlay/etc/udev/rules.d/99-mmc-nodiscard.rules'" 2>/dev/null
  rm -f /config/.discard_rule.tmp
  echo "DISCARD fix written to host overlay (active on next reboot)."
}

# Enables USB host mode on the CM4's native USB2-OTG port. The golden image
# ships config.txt with otg_mode=1 and no dwc2 host overlay -- the port never
# powers on and no device (keyboard, UCM serial adapter, SD reader) is ever
# detected, confirmed live on two units 2026-07-09. Idempotent: skips if the
# overlay is already present.
#
# FIX 2026-07-19: originally raw-mounted /dev/mmcblk0p1 itself inside a
# privileged container on every single boot (just to run the idempotency
# check), racing the host's own already-active mount of that same device --
# root-caused via live bisection as the source of a "Can't open blockdev"
# kernel message appearing on every boot once this function shipped (v21),
# reproduced 3/3 on affected first_boot.sh versions and 0/3 without it on the
# same hardware/SD card. The host already has /dev/mmcblk0p1 mounted at
# /mnt/boot (confirmed live via /proc/mounts), so this now bind-mounts that
# existing mountpoint -- same pattern as apply_discard_fix's /mnt/overlay
# bind mount -- instead of re-mounting the raw block device. No longer needs
# --privileged or -v /dev:/dev either, since it never touches /dev directly.
# FIX 2026-08-11 (v31): runs on the Supervisor-managed core image instead of
# the alpine scratch image, so Supervisor never flags "unsupported software".
apply_usb_host_mode_fix() {
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    "docker run --rm --entrypoint sh -v /mnt/boot:/mnt/boot \
      \$(docker inspect homeassistant --format '{{.Config.Image}}') \
      -c '
      if grep -q \"^dtoverlay=dwc2,dr_mode=host\" /mnt/boot/config.txt; then
        exit 0
      fi
      cp /mnt/boot/config.txt /mnt/boot/config.txt.preusbfix.bak
      sed -i \"s/^otg_mode=1/#otg_mode=1/\" /mnt/boot/config.txt
      sed -i \"/^#otg_mode=1/a dtoverlay=dwc2,dr_mode=host\" /mnt/boot/config.txt
    '" 2>/dev/null
  echo "USB host-mode overlay ensured (active on next reboot)."
}

# Caps the CM4Pi onboard Ethernet at 100 Mbps. The CM4Pi Rev A RJ45 magjack
# only routes two pairs (TRD0/TRD1) to the CM4's gigabit BCM54213PE PHY, but
# autonegotiation still advertises 1000BASE-T, which needs four pairs. The
# link then comes up only when the switch/router happens to fall back to
# 100BASE-TX; switches without that fallback show no link at all (D-Link in
# the field, Cisco on the Pi forum). The Raspberry Pi firmware maps
# dtparam=eth_max_speed=100 to max-speed = <100> on the PHY node, and the
# kernel removes the gigabit modes from the PHY's supported and advertised
# modes while keeping autonegotiation on (unlike forcing speed/duplex, which
# risks a duplex mismatch). Verified on ems 2026-12-15: live DT max-speed=100,
# PHY supported/advertising 10/100 only, link up 100Mbps/Full.
# Idempotent: skips if the line is already present.
apply_eth_100m_fix() {
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    "docker run --rm --entrypoint sh -v /mnt/boot:/mnt/boot \
      \$(docker inspect homeassistant --format '{{.Config.Image}}') \
      -c '
      if grep -q \"^dtparam=eth_max_speed=100\" /mnt/boot/config.txt; then
        exit 0
      fi
      [ -f /mnt/boot/config.txt.pre100m.bak ] || cp /mnt/boot/config.txt /mnt/boot/config.txt.pre100m.bak
      echo \"\" >> /mnt/boot/config.txt
      echo \"# Cytech: limit CM4Pi 2-pair Ethernet to 100 Mbps\" >> /mnt/boot/config.txt
      echo \"dtparam=eth_max_speed=100\" >> /mnt/boot/config.txt
    '" 2>/dev/null
  echo "Ethernet 100 Mbps limit ensured (active on next reboot)."
}

# v31: every host-level fix above used to run in busybox/alpine scratch images
# pulled on each boot. Home Assistant Supervisor flags any docker image outside
# the ecosystem as "Unsupported software" at every full power-on (auto-clears
# ~1h later, but the warning is visible to customers). All fixes now run on the
# Supervisor-managed core image instead; this removes the old scratch images so
# neither they nor any clone of this card can ever trigger the flag again.
remove_scratch_images() {
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    "docker image rm busybox alpine >/dev/null 2>&1 || true"
}

# Fast write/readback canary -- run ONCE, on a card's first real boot, before
# provisioning does its own heavy writing. Writes a test file to /config
# (the data partition, mmcblk0p8 -- the same partition that corrupted in both
# the Tailscale-state and 2026-07-06 configuration.yaml incidents), forcing a
# real fsync so an underlying write failure surfaces as a dd error instead of
# silently succeeding into page cache. Deliberately avoids oflag/iflag=direct:
# HA Core's container may be running busybox coreutils rather than GNU
# coreutils, and busybox dd's O_DIRECT flag support is inconsistent enough
# that relying on it risked false CANARY FAILED results on perfectly good
# cards. Net effect: this reliably catches dead/failing flash and write
# errors, but is NOT a capacity-lie detector -- a small 64MB sample can still
# land inside a counterfeit card's real (smaller) physical region even if the
# card is lying about total size. That class of defect still needs the full
# F3/h2testw pass as a separate manual pre-deployment step. Also doesn't test
# the DISCARD firmware bug itself (needs an actual discard between write and
# read, which we deliberately never issue on production units).
run_flash_canary() {
  local TESTFILE="/config/.cytech_canary_test"
  local SIZE_MB=64
  local WRITE_HASH READ_HASH

  echo "Running flash write/readback canary (${SIZE_MB}MB)..."
  if ! dd if=/dev/urandom of="$TESTFILE" bs=1M count=$SIZE_MB conv=fsync 2>/tmp/canary_write.err; then
    echo "CANARY FAILED: write itself errored -- card may be dead, full, or defective:"
    cat /tmp/canary_write.err
    rm -f "$TESTFILE" /tmp/canary_write.err
    echo "$(date): write failed" >> /config/.cytech_canary_failures
    return 1
  fi
  WRITE_HASH=$(sha256sum "$TESTFILE" | awk '{print $1}')
  sync
  READ_HASH=$(sha256sum "$TESTFILE" | awk '{print $1}')
  rm -f "$TESTFILE" /tmp/canary_write.err

  if [ -z "$WRITE_HASH" ] || [ "$WRITE_HASH" != "$READ_HASH" ]; then
    echo "CANARY FAILED: write/readback mismatch (wrote=$WRITE_HASH read=$READ_HASH). This card may be defective -- DO NOT SHIP."
    echo "$(date): hash mismatch wrote=$WRITE_HASH read=$READ_HASH" >> /config/.cytech_canary_failures
    return 1
  fi

  echo "Canary OK: ${SIZE_MB}MB write/readback verified (sha256 $WRITE_HASH)."
  return 0
}

# Ongoing integrity self-check -- runs every maintenance-pass boot. Doesn't
# care about root cause (DISCARD bug, bad NAND, power loss); it just verifies
# configuration.yaml still parses as YAML and every file HA has ever written
# under .storage/ still parses as JSON (HA always writes JSON there, whatever
# the filename). This is the same failure signature both 2026 corruption
# incidents produced -- catching it here surfaces a dying card as a
# dashboard/notification alert instead of the first sign being HA's own
# recovery mode with no usable backup.
check_config_integrity() {
  local RESULT STATUS DETAILS
  RESULT=$(python3 - << 'PYEOF'
import json, os
import yaml

problems = []

# HA's configuration.yaml legitimately uses custom tags (!include,
# !include_dir_named, !secret, etc.) that plain yaml.safe_load() doesn't
# know how to construct -- confirmed live 2026-07-07: a totally healthy
# config with `packages: !include_dir_named packages` false-positived as
# "corrupt" under the naive loader. This tolerant loader treats any `!`-tagged
# node as its underlying scalar/sequence/mapping instead of erroring, since
# this check only cares about YAML structure being well-formed (garbled
# bytes), not about actually resolving HA's include directives.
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

TolerantLoader.add_multi_constructor('!', _construct_any_tag)

cfg = '/config/configuration.yaml'
if os.path.exists(cfg):
    try:
        with open(cfg, 'r', encoding='utf-8') as f:
            yaml.load(f, Loader=TolerantLoader)
    except Exception as e:
        problems.append(f"configuration.yaml: {type(e).__name__}: {e}")

storage_dir = '/config/.storage'
skipped = []
if os.path.isdir(storage_dir):
    for name in sorted(os.listdir(storage_dir)):
        # HA's own storage helper already quarantines files it finds corrupt
        # by renaming them to <name>.corrupt.<timestamp> and starting fresh --
        # confirmed live 2026-07-07: a month-old quarantined
        # http.auth.corrupt.<ts> file false-positived here as NEW corruption.
        # That's HA's self-healing already having done its job, not a live
        # problem to alert on.
        if '.corrupt.' in name:
            continue
        path = os.path.join(storage_dir, name)
        if not os.path.isfile(path):
            continue
        # v58: not every file here is HA's JSON store. The androidtv_remote
        # integration writes androidtv_remote_cert.pem / _key.pem (PEM
        # armour, not JSON); json.load() on healthy content raised
        # JSONDecodeError and mailed a false "SD card data integrity" alert
        # (cytech-8, 2026-10-25). Cert/key companions can never be JSON, so
        # name-guard them; for anything else, sniff the first bytes and only
        # parse what actually looks like a JSON document.
        if name.lower().endswith(('.pem', '.key', '.crt', '.cer', '.der',
                                  '.p12', '.pfx')):
            skipped.append(name)
            continue
        try:
            with open(path, 'rb') as f:
                head = f.read(64)
                if b'-----BEGIN' in head:
                    skipped.append(name)
                    continue
                f.seek(0)
                json.load(f)
        except Exception as e:
            problems.append(f".storage/{name}: {type(e).__name__}: {e}")

if problems:
    print("CORRUPT")
    for p in problems[:10]:
        print(p)
elif skipped:
    print("OK")
    print("SKIPPED %d non-JSON companion file(s) in .storage: %s"
          % (len(skipped), ", ".join(skipped[:10])))
else:
    print("OK")
PYEOF
)
  STATUS=$(echo "$RESULT" | head -1)
  if [ "$STATUS" = "CORRUPT" ]; then
    DETAILS=$(echo "$RESULT" | tail -n +2 | tr '\n' '; ')
    echo "INTEGRITY CHECK FAILED: $DETAILS"
    # v42: self-heal configuration.yaml -- the ONE file whose loss stops HA
    # from booting (the 2026-08-10 truncation incident took the device down
    # manually-restored). .storage/* needs no help: HA's own storage helper
    # quarantines the broken file and starts fresh (confirmed live 2026-07-07).
    # Only restore when the snapshot itself parses, so corruption in the
    # snapshot can never cause a restore loop.
    CONFIG_RESTORED=0
    # v58: only claim "could not self-repair" when configuration.yaml is
    # actually among the broken files. The old wording was a default applied
    # to ANY problem, so a harmless .storage finding told the owner the
    # config was unrecoverable even though it had parsed fine (cytech-8,
    # 2026-10-25).
    RESTORED_NOTE=""
    if echo "$DETAILS" | grep -q "configuration.yaml"; then
      if [ -f /config/.cytech_snapshot/configuration.yaml ] && \
         python3 - << 'PYEOF'
import sys, yaml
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
TolerantLoader.add_multi_constructor('!', _construct_any_tag)
with open('/config/.cytech_snapshot/configuration.yaml', 'r', encoding='utf-8') as f:
    yaml.load(f, Loader=TolerantLoader)
PYEOF
      then
        # keep the broken file for forensics, then restore the known-good copy
        cp /config/configuration.yaml "/config/configuration.yaml.corrupt.$(date +%s)"
        cp /config/.cytech_snapshot/configuration.yaml /config/configuration.yaml
        CONFIG_RESTORED=1
        RESTORED_NOTE=" configuration.yaml is the broken file and WAS restored from the last known-good snapshot (the broken copy is saved as configuration.yaml.corrupt.<timestamp>); the system restarted to load the recovered config. The card is showing the same failure signature as the last corruption incidents -- check the device soon."
        echo "configuration.yaml was corrupt -- restored from snapshot."
      else
        RESTORED_NOTE=" The system could not self-repair: no usable snapshot of configuration.yaml exists on this device."
      fi
    fi
    jq -n --arg ts "$(date +%s)" \
      --arg msg "Data integrity issue detected on this device's storage: ${DETAILS}${RESTORED_NOTE}" \
      '{ts: $ts, message: $msg}' > /config/.cytech_integrity_alert
  else
    echo "Integrity check OK: configuration.yaml and all JSON .storage files parse correctly."
    rm -f /config/.cytech_integrity_alert
    ensure_config_snapshot
  fi
}

# v42: rolling known-good snapshot of /config/configuration.yaml.
# Refreshed only right after a CLEAN integrity pass (see above), so the
# snapshot can never contain the corruption it protects against; the previous
# snapshot is kept as configuration.yaml.previous for forensics. When the
# configuration changes legitimately (an update or manual edit), the next
# clean boot snapshots the new good state. .storage/* is deliberately NOT
# snapshotted: HA self-heals those (quarantine + fresh start) and rewinding
# them would roll back the owner's dashboard edits and settings.
ensure_config_snapshot() {
  local SNAP_DIR="/config/.cytech_snapshot"
  local SNAP="$SNAP_DIR/configuration.yaml"
  [ -f /config/configuration.yaml ] || return 0
  mkdir -p "$SNAP_DIR"
  if [ ! -f "$SNAP" ] || ! cmp -s /config/configuration.yaml "$SNAP"; then
    [ -f "$SNAP" ] && cp "$SNAP" "$SNAP_DIR/configuration.yaml.previous" 2>/dev/null || true
    cp /config/configuration.yaml "$SNAP_DIR/configuration.yaml.tmp"
    mv "$SNAP_DIR/configuration.yaml.tmp" "$SNAP"
    chmod 600 "$SNAP"
    echo "Config snapshot refreshed."
  fi
}

# Generates a fresh non-ephemeral reusable auth key via OAuth.
# Suppresses credentials from deployment_debug.log.
get_auth_key() {
  local TOKEN AUTH_KEY
  TOKEN=$(curl -s -X POST https://api.tailscale.com/api/v2/oauth/token \
    -d "client_id=${TAILSCALE_CLIENT_ID}" \
    -d "client_secret=${TAILSCALE_CLIENT_SECRET}" \
    | jq -r '.access_token')
  AUTH_KEY=$(curl -s -X POST "https://api.tailscale.com/api/v2/tailnet/-/keys" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"capabilities":{"devices":{"create":{"reusable":true,"ephemeral":false,"preauthorized":true,"tags":["tag:customer"]}}},"expirySeconds":3600}' \
    | jq -r '.key')
  echo "$AUTH_KEY"
}

# Canonical provider-independent remote access URL file. Every provisioning /
# maintenance path writes https://<fqdn> here (mode 600); the HA sensor and
# welcome dashboard read it, so neither has to know Tailscale or Cloudflare.
# Rewriting a changed URL removes the QR image so ensure_remote_qr rebuilds it.
set_remote_access_url() {
  local URL="$1" OLD=""
  [ -n "$URL" ] || return 0
  OLD=$(tr -d '\r\n' < /config/.remote_access_url 2>/dev/null)
  if [ "$OLD" != "$URL" ]; then
    printf '%s\n' "$URL" > /config/.remote_access_url.tmp && \
      chmod 600 /config/.remote_access_url.tmp && \
      mv /config/.remote_access_url.tmp /config/.remote_access_url || return 1
    rm -f /config/www/remote_access_qr.png
  fi
  return 0
}

# Best known remote access URL for this unit. Order: canonical file, then a
# provider-specific fallback for units that predate the file (Cloudflare
# hostname file; Tailscale external_url from core.config, then legacy
# <device_id>.tailad4a00.ts.net).
remote_access_url() {
  local URL="" DEV_ID=""
  URL=$(tr -d '\r\n' < /config/.remote_access_url 2>/dev/null)
  case "$URL" in
    https://*) printf '%s\n' "$URL"; return 0 ;;
  esac
  if [ "$(remote_provider)" = "cloudflare" ]; then
    URL=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
    if [ -n "$URL" ]; then
      printf 'https://%s\n' "$URL"
      return 0
    fi
  else
    URL=$(python3 -c "import json; d=json.load(open('/config/.storage/core.config')); print(d.get('data',{}).get('external_url',''))" 2>/dev/null | tr -d '\r\n')
    case "$URL" in
      https://*) printf '%s\n' "$URL"; return 0 ;;
    esac
    DEV_ID=$(cat /config/device_id.txt 2>/dev/null)
    if [ -n "$DEV_ID" ] && [ "$DEV_ID" != "Initializing Secure Link..." ]; then
      printf 'https://%s.tailad4a00.ts.net\n' "$DEV_ID"
      return 0
    fi
  fi
  return 1
}

# Generates the remote-access QR image from a full https URL. Writes via a
# temp file so a failed/short download never leaves a 0-byte QR behind.
generate_remote_qr() {
  local URL="$1" TMP="/config/www/remote_access_qr.png.tmp"
  [ -n "$URL" ] || return 1
  mkdir -p /config/www
  rm -f "$TMP"
  if curl -sfG "https://api.qrserver.com/v1/create-qr-code/" \
       --data-urlencode "size=250x250" \
       --data-urlencode "data=${URL}" \
       --data-urlencode "margin=10" \
       -o "$TMP" && [ -s "$TMP" ]; then
    mv "$TMP" /config/www/remote_access_qr.png
    return 0
  fi
  rm -f "$TMP"
  return 1
}

# Idempotently adds the Cloudflared add-on subnet to HA's http trusted proxy
# config (configuration.yaml and/or .storage/http). Prints the helper's final
# CHANGED/OK line. Return codes: 0 OK, 1 CHANGED (caller restarts HA), 2 error.
ensure_cloudflare_proxy() {
  local OUT RC
  if [ ! -f /config/cytech_cloudflare.py ]; then
    echo "Cloudflare helper /config/cytech_cloudflare.py is missing -- trusted proxy not checked."
    return 2
  fi
  OUT=$(python3 /config/cytech_cloudflare.py ensure-proxy 2>&1)
  RC=$?
  echo "$OUT"
  [ "$RC" -eq 0 ] || { echo "Cloudflare trusted-proxy check failed (rc=$RC)."; return 2; }
  if printf '%s\n' "$OUT" | grep -qx 'CHANGED'; then
    return 1
  fi
  return 0
}

# Clears a false completion flag plus local Cloudflare identity/state so an
# unprovisioned or raw-captured clone falls through to fresh provisioning in
# the same pass. The instance UUID is deliberately kept so the fresh path can
# tell a known baked capture from a fresh install; no Cloudflare tunnel is
# deleted from here (an orphan may still be the master's live tunnel).
fake_repair_cf_identity() {
  echo "Clearing the false completion flag and the baked Cloudflare identity, then re-provisioning in this pass."
  rm -f /config/.zero_touch_completed /config/.dev_reset_mode
  rm -f /config/.ssh/id_rsa /config/.ssh/id_rsa.pub
  rm -f /config/www/remote_access_qr.png
  rm -f /config/.cytech_cf_hostname /config/.cytech_cf_token_hash /config/.remote_access_url
  echo "Initializing Secure Link..." > /config/device_id.txt
  touch /config/.force_fresh_identity
  REPROVISIONING=1
}

# Writes and launches maintenance_repair.sh in the SSH addon.
# $1 = full remote-access hostname (Tailscale DNSName or Cloudflare FQDN)
# Extracts hostname from it for device_id.txt; uses the full domain for the
# remote URL file and external_url.
launch_maintenance_repair() {
  local NEW_FULL_DNS="$1"
  local NEW_ID NEW_URL
  NEW_ID=$(echo "$NEW_FULL_DNS" | cut -d. -f1)
  NEW_URL="https://${NEW_FULL_DNS}"
  echo -n "$NEW_ID" > /config/device_id.txt
  set_remote_access_url "$NEW_URL"
  generate_remote_qr "$NEW_URL" || true
  cat > /config/maintenance_repair.sh << 'REPAIR_EOF'
#!/bin/bash
exec >> /config/maintenance_repair.log 2>&1
echo "=== maintenance_repair $(date) ==="
set -x
DEVICE_ID=$(cat /config/device_id.txt)
# Canonical URL file first (written by provisioning/repair for both
# providers); older Tailscale units fall back to live status as before.
FULL_DNS=$(tr -d '\r\n' < /config/.remote_access_url 2>/dev/null | sed 's#^https://##; s#/$##')
if [ -z "$FULL_DNS" ]; then
  FULL_DNS=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
fi
if [ -z "$FULL_DNS" ]; then
  FULL_DNS=$(docker exec app_a0d7b954_tailscale /opt/tailscale status --json 2>/dev/null \
    | jq -r '.Self.DNSName // empty' | sed 's/\.$//')
fi
[ -z "$FULL_DNS" ] && FULL_DNS="${DEVICE_ID}.tailad4a00.ts.net"
ha core stop
sleep 20
jq --arg ext "https://${FULL_DNS}" \
   '.data.external_url = $ext | .data.internal_url = "http://cytech.local:8123"' \
    /config/.storage/core.config > /config/.storage/core.config.tmp \
    && mv /config/.storage/core.config.tmp /config/.storage/core.config \
    && echo "URLs updated: ext=https://${FULL_DNS} int=http://cytech.local:8123"
ha core start
sleep 30
# SSH addon stays up permanently (boot: auto, v16+ always-on design) --
# do NOT stop it here. A previous version of this template stopped the addon
# at the end of a repair, which killed the reset watcher and silently broke
# Reset to Default until the next reboot. Same bug class as v11/v13.
echo "=== maintenance_repair done $(date) ==="
REPAIR_EOF
  chmod +x /config/maintenance_repair.sh
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "nohup bash /config/maintenance_repair.sh </dev/null &"
  echo "Repair script launched in SSH addon."
}

# Writes and launches finish_firstboot.sh in the SSH addon (after provisioning
# obtained a remote hostname for either provider). It reads the canonical URL
# file first and falls back to the old live Tailscale lookup, writes
# external_url/internal_url while Core is stopped, ensures the packages
# include, and starts Core again.
launch_finish_firstboot() {
  cat > /config/finish_firstboot.sh << 'FINISH_EOF'
#!/bin/bash
exec >> /config/finish_debug.log 2>&1
echo "=== finish_firstboot starting $(date) ==="
set -x
# Clear the reset-cycle flag even if killed mid-run (addon crash, SIGTERM on
# container stop). Without this, .reset_cycle_active stays set and the
# maintenance branch defers forever, disabling self-heal. Normal completion
# also clears it at the end -- idempotent no-op here.
trap 'rm -f /config/.reset_cycle_active' EXIT
sleep 5
DEVICE_ID=$(cat /config/device_id.txt)
# Canonical remote URL file first; fallback to Cloudflare hostname, then the
# live Tailscale DNSName for units/old paths that never wrote the file.
REMOTE_URL=$(tr -d '\r\n' < /config/.remote_access_url 2>/dev/null)
if [ -z "$REMOTE_URL" ]; then
  CF_HOST=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
  if [ -n "$CF_HOST" ]; then
    REMOTE_URL="https://${CF_HOST}"
  fi
fi
if [ -z "$REMOTE_URL" ]; then
  FULL_DNS=$(docker exec app_a0d7b954_tailscale /opt/tailscale status --json 2>/dev/null \
    | jq -r '.Self.DNSName // empty' | sed 's/\.$//')
  [ -z "$FULL_DNS" ] && FULL_DNS="${DEVICE_ID}.tailad4a00.ts.net"
  REMOTE_URL="https://${FULL_DNS}"
fi
FULL_DNS=$(printf '%s' "$REMOTE_URL" | sed 's#^https://##; s#/$##')
# Stop HA so its shutdown-save can't overwrite the URL edits below
ha core stop
sleep 20
# Write external + internal URLs while HA is stopped
if [ -f /config/.storage/core.config ]; then
  jq --arg ext "$REMOTE_URL" \
    '.data.external_url = $ext | .data.internal_url = "http://cytech.local:8123"' \
    /config/.storage/core.config > /config/.storage/core.config.tmp \
    && mv /config/.storage/core.config.tmp /config/.storage/core.config \
    && echo "URLs written OK: ext=${REMOTE_URL} int=http://cytech.local:8123"
fi
# Add Cytech packages include to configuration.yaml (idempotent)
if ! grep -q "^homeassistant:" /config/configuration.yaml 2>/dev/null; then
  printf '\nhomeassistant:\n  packages: !include_dir_named packages\n' >> /config/configuration.yaml
  echo "Packages line added to configuration.yaml"
fi
mkdir -p /config/packages

# Create System dashboard -- SKIPPED: system (Config Files) is now YAML-mode
# (dashboards/system.yaml + registered in configuration.yaml). The heredoc
# below is consumed by ':' so it does nothing; kept for reference.
: << 'PYEOF'
import json, os

# 1. Add System dashboard to the dashboards list
lf = '/config/.storage/lovelace_dashboards'
if os.path.exists(lf):
    ld = json.load(open(lf))
    items = ld['data']['items']
    if not any(i['id'] == 'system' for i in items):
        items.append({
            "id": "system", "show_in_sidebar": True,
            "icon": "mdi:cog", "title": "Config Files",
            "require_admin": False, "mode": "storage", "url_path": "system"
        })
        json.dump(ld, open(lf, 'w'))
        print("System dashboard added to sidebar")

# 2. Create the System dashboard config
sf = '/config/.storage/lovelace.system'
if not os.path.exists(sf):
    system_dash = {
        "version": 1, "minor_version": 1, "key": "lovelace.system",
        "data": {"config": {"views": [{"type": "sections", "title": "Config Files", "sections": [{
            "type": "grid",
            "cards": [
                {"type": "sensor", "entity": "sensor.cytech_version", "name": "System Version", "graph": "none"},
                {"type": "markdown", "content": "{# cytech_dashboard_v2 #}{% set pending = states('sensor.cytech_update_pending') %}{% if pending not in ['', 'unknown', 'unavailable'] %}{{ state_attr('sensor.cytech_pending_message', 'message') | default('') }}{% else %}{{ state_attr('sensor.cytech_last_result', 'message') | default('') }}{% endif %}"},
                {"type": "grid", "columns": 3, "square": False, "cards": [
                    {"type": "button", "name": "Check for Update", "icon": "mdi:cloud-search",
                     "tap_action": {"action": "call-service", "service": "shell_command.cytech_check_only"}},
                    {"type": "conditional",
                     "conditions": [{"condition": "state", "entity": "sensor.cytech_update_pending", "state_not": ""}],
                     "card": {"type": "button", "name": "Update Now", "icon": "mdi:update",
                              "tap_action": {"action": "call-service", "service": "shell_command.cytech_check_update"}}},
                    {"type": "conditional",
                     "conditions": [{"condition": "state", "entity": "sensor.cytech_update_pending", "state_not": ""}],
                     "card": {"type": "button", "name": "Skip this version", "icon": "mdi:update-lock",
                              "tap_action": {"action": "call-service", "service": "shell_command.cytech_reject_update"}}},
                ]},
            ]
        }]}]}}
    }
    json.dump(system_dash, open(sf, 'w'))
    print("System dashboard created")
PYEOF

# Start HA — reads the updated core.config
ha core start
sleep 30
# The SSH addon stays up permanently now (boot: auto, see
# ensure_ssh_admin_access in first_boot.sh) -- no more clearing the
# provisioning key or stopping the addon here. The persistent per-device
# password and this same key remain valid across every future reset cycle.
# The whole two-restart reset cycle is genuinely done now -- safe for
# dev_reset.sh's debounce guard to allow another run. No-op if unset
# (e.g. production reset.sh path, which never sets this flag).
rm -f /config/.reset_cycle_active
echo "=== finish_firstboot complete $(date) ==="
FINISH_EOF
  chmod +x /config/finish_firstboot.sh

  # Launch finish script from WITHIN the SSH addon (separate container — not
  # killed when HA core stops) and return immediately.
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "nohup bash /config/finish_firstboot.sh </dev/null >> /config/finish_debug.log 2>&1 &"

  echo "Finish script launched in SSH addon. Deployment complete."
  remove_scratch_images
}

# Checks for available updates and notifies HA — does NOT auto-apply.
# User must press "Update Now" or "Skip" on the dashboard.
# Version ordering with letter revisions: "42b" > "42a", "43" > "42z" (handled
# by the integer branch, unaffected by letters). SAME-BASE bare-vs-lettered
# ("45" vs "45a"): the bare (letterless) release is always the fleet
# PROMOTION of that base number's letters once confirmed (see
# feedback_no_letter_versions) -- so bare always outranks any of its own
# base's letters, in either comparison direction. v45 fix: the original rule
# had this backwards ("$rs"="" -> not newer unconditionally), which is why a
# device already on "45a" reported "45a is the latest version" and refused
# the real "45" fleet release -- reproduced live 2026-09-07. Non-numeric
# garbage sorts as 0. Returns 0 iff $1 > $2.
ver_newer() {
  local r l rs ls
  r=$(printf '%s' "$1" | tr -cd '0-9'); r=${r:-0}
  l=$(printf '%s' "$2" | tr -cd '0-9'); l=${l:-0}
  if [ "$r" -ne "$l" ] 2>/dev/null; then
    [ "$r" -gt "$l" ] 2>/dev/null && return 0
    return 1
  fi
  rs=$(printf '%s' "$1" | sed "s/^${r}//")
  ls=$(printf '%s' "$2" | sed "s/^${l}//")
  [ "$rs" = "$ls" ] && return 1
  [ "$rs" = "" ] && return 0
  [ "$ls" = "" ] && return 1
  [ "$rs" \> "$ls" ] && return 0
  return 1
}

# Show only the release-note sections newer than the version this unit is on,
# so an update message does not repeat changes the owner already has. The
# manifest keeps the full cumulative history; this filters the display and
# drops the old "This update includes everything from ..." linking sentence.
changelog_since() {
  python3 - "$1" "$2" <<'PY'
import re
import sys

text = sys.argv[1]
local = sys.argv[2].strip().lower()


def key(value):
    match = re.fullmatch(r"(\d+)([a-z]*)", value.strip().lower())
    return (int(match.group(1)), match.group(2)) if match else (0, "")


def newer(version, baseline):
    number, suffix = key(version)
    base_number, base_suffix = key(baseline)
    if number != base_number:
        return number > base_number
    if suffix == base_suffix:
        return False
    if suffix == "":
        return True
    if base_suffix == "":
        return False
    return suffix > base_suffix


sections = []
for part in re.split(r"(?=New in v\d{1,4}[a-z]?:)", text):
    match = re.match(r"New in v(\d{1,4}[a-z]?):", part)
    if not match or not newer(match.group(1), local):
        continue
    part = re.sub(
        r"\s*This update includes everything from[^:]*:\s*", " ", part
    )
    part = " ".join(part.split())
    if part:
        sections.append(part)

print("\n\n".join(sections) if sections else text)
PY
}

# Silently skips if offline or CYTECH_MANIFEST_URL is unset.
check_and_apply_updates() {
  [ -z "${CYTECH_MANIFEST_URL}" ] && return 0

  local LOCAL_VER MANIFEST REMOTE_VER CHANGELOG WARNINGS MSG
  LOCAL_VER=$(cat /config/.cytech_version 2>/dev/null || echo 0)

  MANIFEST=$(curl -sf --max-time 10 "${CYTECH_MANIFEST_URL}" 2>/dev/null)
  if [ -z "$MANIFEST" ]; then
    echo "Update check: manifest unreachable (offline?). Skipping."
    return 0
  fi

  REMOTE_VER=$(echo "$MANIFEST" | jq -r '.version // 0')
  echo "Update check: local=v${LOCAL_VER} remote=v${REMOTE_VER}"

  if ! ver_newer "$REMOTE_VER" "$LOCAL_VER"; then
    echo "Up to date (v${LOCAL_VER})."
    return 0
  fi

  CHANGELOG=$(echo "$MANIFEST" | jq -r '.changelog // "No details available"')
  CHANGELOG=$(changelog_since "$CHANGELOG" "$LOCAL_VER")

  # Every update overwrites packages/cytech.yaml unconditionally (no merge,
  # no backup) so that warning always applies. Beyond that, a manifest can
  # list release-specific risks (e.g. "resets the Comfort Entities dashboard
  # to its default layout") via an optional "warnings" array -- surfaced here
  # so the user sees them before pressing Update Now, not after.
  WARNINGS=$(echo "$MANIFEST" | jq -r '
    ["Any custom edits to packages/cytech.yaml will be overwritten."]
    + (.warnings // [])
    | map("- " + .) | join("\n")
  ')

  echo -n "$REMOTE_VER" > /config/.cytech_update_pending
  echo "Update v${REMOTE_VER} pending user action."

  # .cytech_notify_pending drives the one-time popup (an automation in
  # packages/cytech.yaml clears it right after showing that). Also write the
  # same content to .cytech_pending_message, which is NOT auto-cleared, so
  # the Config Files dashboard has something stable to render next to the
  # Update Now button for as long as the update is actually pending.
  #
  # Written as {"ts": ..., "message": ...} JSON, not raw text: sensor STATE
  # values are capped at 255 characters in HA and silently become "unknown"
  # past that, but the "message" attribute (read via json_attributes) has no
  # such limit. jq builds it so the message text -- which can contain quotes,
  # newlines, whatever a manifest author writes -- gets escaped correctly.
  MSG=$(printf '**v%s available:** %s\n\n**Before you update:**\n%s' "$REMOTE_VER" "$CHANGELOG" "$WARNINGS")
  jq -n --arg ts "$(date +%s)" --arg msg "$MSG" '{ts: $ts, message: $msg}' > /config/.cytech_notify_pending
  jq -n --arg ts "$(date +%s)" --arg msg "$MSG" '{ts: $ts, message: $msg}' > /config/.cytech_pending_message

  ensure_packages_configured
}

# Idempotently adds homeassistant packages include to configuration.yaml.
# Restarts HA if the line was just added so the new config is loaded.
# Uses the raw Supervisor API rather than the `ha` CLI: this function runs via
# shell_command, i.e. inside Core's own container, which doesn't have `ha`
# installed -- only curl and the Supervisor socket, same as everywhere else
# here (see sup_curl at the top).
ensure_packages_configured() {
  mkdir -p /config/packages
  if ! grep -q "^homeassistant:" /config/configuration.yaml 2>/dev/null; then
    printf '\nhomeassistant:\n  packages: !include_dir_named packages\n' >> /config/configuration.yaml
    echo "Packages line added to configuration.yaml — restarting HA to load."
    restart_core_planned
  fi
}

# Ensures the SSH addon has a persistent, per-device admin password and
# stays up (boot: auto) instead of being started/stopped around every Reset
# to Default cycle. This removes the entire *class* of bug that came from
# cycling the addon on and off: v9's QR race, v11's self-kill ordering,
# v12's stray-trigger-on-restart, v13's concurrency race with the
# maintenance branch, and v15's crash-on-blind-start were all, in one way
# or another, about the addon being off except for brief windows around a
# reset -- an addon that never turns off doesn't have those windows for a
# bug to live in.
#
# The password is random per device, generated once and stored in
# /config/.ssh_admin_password -- untouched by dev_reset.sh, so it survives
# every Reset to Default cycle on this same physical unit. NOT a fixed
# password shared across the fleet (a single leaked credential would then
# reach every device), and NOT derived from the per-device SSH key (which
# *does* get regenerated on every reset, so isn't something a person can
# reliably remember/retrieve access via). reset.sh (golden-image prep, not
# the customer-facing button) deletes this file so every unit cloned from
# a golden image mints its own fresh password on its first real boot.
ensure_ssh_admin_access() {
  local PW_FILE="/config/.ssh_admin_password"
  local PASSWORD PUB_KEY AUTH_KEYS_JSON SSH_INFO DESIRED SUPPORT_ACTIVE
  if [ ! -s "$PW_FILE" ]; then
    head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20 > "$PW_FILE"
    chmod 600 "$PW_FILE"
    echo "Generated persistent per-device SSH admin password."
  fi
  PASSWORD=$(cat "$PW_FILE")
  PUB_KEY=$(cat /config/.ssh/id_rsa.pub 2>/dev/null)
  # authorized_keys carries this device's own generated key (used internally
  # by first_boot.sh's nested-ssh docker/ha-cli steps) PLUS, only while a
  # customer-granted Remote Support Access window is active, a second, fixed
  # operator key (operator_pubkey.txt, shared across the whole fleet) that
  # lets the operator SSH in without needing the device's own random
  # password. /config/.remote_support_expires_at (a unix timestamp) is the
  # single source of truth for whether that window is active -- written by
  # enable_remote_support.sh, removed by disable_remote_support.sh. This
  # function runs on every HA Core start, not just full reboots, so it MUST
  # check this file rather than unconditionally granting/revoking -- otherwise
  # an unrelated Core restart mid-window would silently clobber (or resurrect)
  # the operator key regardless of the customer's toggle state.
  # Built as a JSON array via jq rather than plain --arg since
  # authorized_keys is a list, not a single value.
  SUPPORT_ACTIVE=false
  if [ -s /config/.remote_support_expires_at ] && [ "$(cat /config/.remote_support_expires_at)" -gt "$(date +%s)" ] 2>/dev/null; then
    SUPPORT_ACTIVE=true
  fi
  if [ "$SUPPORT_ACTIVE" = true ] && [ -s /config/operator_pubkey.txt ]; then
    AUTH_KEYS_JSON=$(jq -cn --arg a "$PUB_KEY" --arg b "$(cat /config/operator_pubkey.txt)" '[$a, $b]')
  else
    AUTH_KEYS_JSON=$(jq -cn --arg a "$PUB_KEY" '[$a]')
  fi
  SSH_INFO=$(sup_curl /addons/a0d7b954_ssh/info -s)
  # watchdog is a TOP-LEVEL addon property, not an option -- nesting it inside
  # .data.options (a previous version of this function did) silently no-ops and
  # left watchdog:false. Send it at the top level alongside boot.
  DESIRED=$(echo "$SSH_INFO" | jq --arg pw "$PASSWORD" --argjson keys "$AUTH_KEYS_JSON" \
    '(.data.options.ssh.password == $pw) and (.data.options.ssh.authorized_keys == $keys) and (.data.watchdog == true) and (.data.boot == "auto")')
  if [ "$DESIRED" != "true" ]; then
    echo "$SSH_INFO" | jq --arg pw "$PASSWORD" --argjson keys "$AUTH_KEYS_JSON" \
      '.data.options | .ssh.password = $pw | .ssh.authorized_keys = $keys | {options: .}' \
      > /tmp/ssh_admin_opts.json
    sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
         -d @/tmp/ssh_admin_opts.json
    sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
         -d '{"boot": "auto", "watchdog": true}'
    echo "SSH addon credentials/boot config updated (persistent password, boot: auto, watchdog: on)."
  fi
  sup_curl /addons/a0d7b954_ssh/start -s -X POST > /dev/null 2>&1
  # The options POST above only regenerates /etc/ssh/authorized_keys inside
  # the addon's OWN container the next time that container itself starts --
  # confirmed live that an options change does NOT propagate to an
  # already-running addon's on-disk file (no config-watcher process exists
  # in that container; it's a fixed s6 service tree). Since HA Core
  # restarting does not restart the separate SSH addon container, relying
  # only on the options POST would mean a stale Remote Support Access
  # window (operator key still authorized past its expiry) could persist
  # indefinitely on an addon that never itself restarts. So if the addon was
  # ALREADY running at entry, also directly overwrite the live file via the
  # same nested-ssh technique used elsewhere in this script -- OpenSSH
  # re-reads AuthorizedKeysFile per new connection attempt (no caching), so
  # this takes effect immediately with no restart and no disruption to any
  # already-open session. Skipped on a true cold start (addon not running
  # yet): the /start call above already makes the container's own init
  # generate this file correctly from the options just POSTed, and
  # attempting to SSH into a container that isn't up yet would just fail.
  if [ "$(echo "$SSH_INFO" | jq -r '.data.state')" = "started" ]; then
    ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
      "echo '$AUTH_KEYS_JSON' | jq -r '.[]' > /etc/ssh/authorized_keys"
  fi
}

# Blocks until sshd inside the SSH addon actually accepts a connection, and
# force-restarts the addon if it doesn't come up on its own.
#
# Supervisor's own addon state is NOT a usable readiness signal here. reset.sh
# deliberately ships the golden image with blank ssh.password and
# ssh.authorized_keys, so on a clone's very first boot the addon can start --
# via boot:auto, long before Core and therefore this script exist to configure
# it -- against those blank credentials. Its init-ssh service refuses to come
# up ("Configuration of this app is incomplete"), exits 1, and the watchdog
# crash-loops it for ~2 minutes before giving up. Supervisor reports state
# "started" throughout that, and answers a /start with "already running!" -- a
# no-op -- so credentials POSTed by ensure_ssh_admin_access never reach any
# container and sshd stays down for the rest of the boot. The old loop here
# polled .data.state, saw "started", and broke on its first iteration; every
# nested-ssh step afterwards then failed with "Connection refused", silently,
# since none of them check exit status. That took out the entire Tailscale
# registration block, so the device never got a node identity, a QR, or remote
# access -- root-caused 2026-08-01 on a fresh SD image.
#
# Probing the real thing costs nothing on the normal path (first attempt
# succeeds) and self-heals the crash-loop case without gratuitously bouncing a
# healthy addon on every Core restart.
wait_for_ssh_addon() {
  local i=1
  while [ "$i" -le 24 ]; do
    if ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=5 \
         -o BatchMode=yes root@a0d7b954-ssh true 2>/dev/null; then
      [ "$i" -gt 1 ] && echo "SSH addon reachable after ~$(( (i - 1) * 5 ))s."
      return 0
    fi
    # 30s in, stop waiting on a container that may be looping on stale options
    # and force Supervisor to build a new one from the options just POSTed.
    if [ "$i" -eq 6 ]; then
      echo "SSH addon still unreachable after 30s -- forcing a restart to pick up current options."
      sup_curl /addons/a0d7b954_ssh/restart -s -X POST > /dev/null 2>&1
    fi
    sleep 5
    i=$((i + 1))
  done
  echo "ERROR: SSH addon never became reachable -- host-level provisioning steps will fail."
  return 1
}

# Idempotently ensures the SSH addon's watcher loop is present. This is what
# makes the Reset to Default button work: shell_command.dev_reset just drops
# a trigger file (safe to run from Core's own container), and this loop --
# running inside the SSH addon's own container, which survives Core stopping
# and has the `ha` CLI -- picks it up and actually runs dev_reset.sh.
#
# It's addon config, not a tracked file, so it can't ship via manifest.json's
# files[] list, and it deliberately does NOT live in cytech_update.sh either:
# a device that jumps straight from, say, v3 to v5 applies that jump using
# its OLD, already-installed cytech_update.sh, which wouldn't have this step
# yet -- the new code would just sit unused on disk until some later update.
# Living here instead means it runs using whatever first_boot.sh was just
# freshly downloaded, on the very next boot after any update touches it
# (every update does), regardless of how many versions were skipped.
ensure_reset_watcher() {
  local WATCHER_CMD SSH_INFO ALREADY_CURRENT
  # Now that the addon (see ensure_ssh_admin_access) never turns off around a
  # reset, a trigger is always picked up within one 5s poll of being
  # touched -- but the staleness guard stays as cheap insurance against any
  # other unexpected restart (host reboot, a genuine crash Supervisor's
  # watchdog restarts from).
  WATCHER_CMD="nohup sh -c 'while true; do if [ -n \"\$(find /config/.reset_requested -mmin -5 2>/dev/null)\" ]; then rm -f /config/.reset_requested; bash /config/dev_reset.sh >> /config/dev_reset_watcher.log 2>&1; elif [ -f /config/.reset_requested ]; then rm -f /config/.reset_requested; fi; sleep 5; done' >/config/dev_reset_watcher_boot.log 2>&1 &"
  SSH_INFO=$(sup_curl /addons/a0d7b954_ssh/info -s)
  ALREADY_CURRENT=$(echo "$SSH_INFO" | jq --arg cmd "$WATCHER_CMD" '.data.options.init_commands // [] | index($cmd) != null')
  if [ "$ALREADY_CURRENT" != "true" ]; then
    # Strip out any prior version of the watcher (matched by the stable
    # substring "reset_requested", present in every version) before adding
    # the current one -- a plain add-if-missing check would never replace
    # an outdated watcher already baked into an existing device's SSH addon
    # config, so a fix here would only ever reach brand-new devices.
    echo "$SSH_INFO" | jq --arg cmd "$WATCHER_CMD" \
      '.data.options | .init_commands = ((.init_commands // []) | map(select(contains("reset_requested") | not)) + [$cmd]) | {options: .}' \
      > /tmp/ssh_watcher_opts.json
    sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
         -d @/tmp/ssh_watcher_opts.json
    echo "SSH addon watcher init_command added/updated."
  else
    echo "SSH addon watcher init_command already up to date."
  fi
}

# 44a: cytech_integrity_check.py (the runtime companion to check_config_integrity
# above) was only ever invoked from a homeassistant.start-triggered automation
# living in automations.yaml/configuration.yaml -- but a configuration.yaml
# broken badly enough to fail parsing is exactly what puts HA Core into Safe
# Mode, and Safe Mode does not load custom automations. So the ONE case this
# whole self-heal feature exists for (configuration.yaml too corrupt to load)
# was exactly the case where nothing ever called the checker -- confirmed live
# 2026-09-06 on cytech.local: a truncated configuration.yaml left the unit
# stuck in Safe Mode with no restore, no alert, no email. Same fix pattern as
# ensure_reset_watcher above: run the checker from an SSH-addon init_command
# instead, so it fires independently of whether HA Core can even parse
# configuration.yaml. The addon container has its own /config mount, its own
# python3+PyYAML (used by check_config_integrity itself), and docker/curl
# access, so cytech_integrity_check.py runs there exactly as it would from
# inside HA core.
ensure_config_integrity_watcher() {
  local WATCHER_CMD SSH_INFO ALREADY_CURRENT
  WATCHER_CMD="nohup sh -c 'while true; do python3 /config/cytech_integrity_check.py >> /config/cytech_integrity_watcher.log 2>&1; sleep 300; done' >/config/cytech_integrity_watcher_boot.log 2>&1 &"
  SSH_INFO=$(sup_curl /addons/a0d7b954_ssh/info -s)
  ALREADY_CURRENT=$(echo "$SSH_INFO" | jq --arg cmd "$WATCHER_CMD" '.data.options.init_commands // [] | index($cmd) != null')
  if [ "$ALREADY_CURRENT" != "true" ]; then
    # Strip out any prior version of the watcher (matched by the stable
    # substring "cytech_integrity_check.py", present in every version) before
    # adding the current one -- same reasoning as ensure_reset_watcher: a
    # plain add-if-missing check would never replace an outdated watcher
    # already baked into an existing device's SSH addon config.
    echo "$SSH_INFO" | jq --arg cmd "$WATCHER_CMD" \
      '.data.options | .init_commands = ((.init_commands // []) | map(select(contains("cytech_integrity_check.py") | not)) + [$cmd]) | {options: .}' \
      > /tmp/integrity_watcher_opts.json
    sup_curl /addons/a0d7b954_ssh/options -s -X POST -H "Content-Type: application/json" \
         -d @/tmp/integrity_watcher_opts.json
    echo "SSH addon config-integrity watcher init_command added/updated."
  else
    echo "SSH addon config-integrity watcher init_command already up to date."
  fi
}

# Idempotently ensures the Reset to Default dashboard is registered, and
# refreshes the Config Files dashboard's markdown card if it's running an
# older template. Devices create their System dashboard once during initial
# provisioning and never touch it again (create-if-missing, not
# create-or-update), so already-deployed devices would otherwise never pick
# up template improvements like the pre-update warning list. The refresh
# path backs up the previous config first, same reasoning as apply_dashboard
# in cytech_update.sh: it's a wholesale overwrite, and anything an installer
# added on top of the managed cards would otherwise just be gone.
ensure_reset_dashboard() {
  # reset_default and system (Config Files) dashboards are now YAML-mode
  # (read-only, managed as files in /config/dashboards/ + registered in
  # configuration.yaml's lovelace.dashboards dict). This function's old job
  # -- registering/creating/refreshing their STORAGE versions -- would
  # recreate them as storage dashboards on every maintenance boot and cause
  # duplicates. No-op now; the bodies below are dead but kept for reference.
  return 0
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import json, os

# 1. Register the Reset to Default dashboard if missing.
lf = '/config/.storage/lovelace_dashboards'
if os.path.exists(lf):
    ld = json.load(open(lf))
    items = ld['data']['items']
    if not any(i['id'] == 'reset_default' for i in items):
        items.append({
            "id": "reset_default", "show_in_sidebar": True,
            "icon": "mdi:restore-alert", "title": "Reset to Default",
            "require_admin": True, "mode": "storage", "url_path": "reset-default"
        })
        json.dump(ld, open(lf, 'w'))
        print("Reset to Default dashboard registered")

rf = '/config/.storage/lovelace.reset_default'
if not os.path.exists(rf):
    warning_md = (
        "# Reset to Default\n\n"
        "This resets **all users, passwords, and paired phones** (mobile app "
        "links) and restarts onboarding -- exactly like a factory-fresh setup.\n\n"
        "Your Comfort alarm configuration, automations, and remote access link "
        "are **not** affected.\n\n"
        "**This cannot be undone.** Use this to hand the system to a new user, "
        "or if account access is lost."
    )
    reset_dash = {
        "version": 1, "minor_version": 1, "key": "lovelace.reset_default",
        "data": {"config": {"views": [{"type": "sections", "sections": [{
            "type": "grid",
            "cards": [
                {"type": "markdown", "content": warning_md},
                {"type": "button", "name": "Reset to Default", "icon": "mdi:restore-alert",
                 "show_name": True, "show_icon": True,
                 "tap_action": {"action": "call-service", "service": "shell_command.dev_reset",
                                "confirmation": {"text": "This will erase all users, passwords, and paired phones, then restart onboarding. This cannot be undone. Continue?"}}}
            ]
        }]}]}}
    }
    json.dump(reset_dash, open(rf, 'w'))
    print("Reset to Default dashboard created")

# 2. Refresh the Config Files dashboard's markdown card if it's stale --
#    detect via an explicit version marker embedded as a Jinja comment
#    (invisible when rendered), not by guessing from which sensor names
#    happen to appear in the content. A previous version of this check
#    looked for the string "cytech_pending_message", but that sensor's
#    *name* appeared in both the old (broken, states()) and new (fixed,
#    state_attr()) template text, so it never actually detected staleness.
#    Bump CYTECH_DASHBOARD_TEMPLATE_VERSION whenever this template changes.
CYTECH_DASHBOARD_TEMPLATE_VERSION = "cytech_dashboard_v2"
sf = '/config/.storage/lovelace.system'
if os.path.exists(sf):
    raw = open(sf).read()
    if CYTECH_DASHBOARD_TEMPLATE_VERSION not in raw:
        backup = sf + '.pre_v5_backup'
        open(backup, 'w').write(raw)
        sd = json.loads(raw)
        try:
            cards = sd['data']['config']['views'][0]['sections'][0]['cards']
            for i, c in enumerate(cards):
                if c.get('type') == 'markdown' and ('cytech_last_result' in c.get('content', '') or 'cytech_notify_pending' in c.get('content', '') or 'cytech_pending_message' in c.get('content', '')):
                    cards[i]['content'] = (
                        "{# " + CYTECH_DASHBOARD_TEMPLATE_VERSION + " #}"
                        "{% set pending = states('sensor.cytech_update_pending') %}"
                        "{% if pending not in ['', 'unknown', 'unavailable'] %}"
                        "{{ state_attr('sensor.cytech_pending_message', 'message') | default('') }}"
                        "{% else %}"
                        "{{ state_attr('sensor.cytech_last_result', 'message') | default('') }}"
                        "{% endif %}"
                    )
                    break
            json.dump(sd, open(sf, 'w'))
            print("Config Files dashboard template refreshed (backup: " + backup + ")")
        except (KeyError, IndexError):
            print("Config Files dashboard structure unrecognized -- skipping refresh")
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "registered|created|refreshed"; then
    echo "Dashboard changes applied — restarting HA to load them."
    restart_core_planned
  fi
}

# Idempotently ensures the remote-access QR code exists. The one-shot curl
# to api.qrserver.com during initial provisioning (step 9 below) has no
# retry -- if it fails (network hiccup, DNS not ready yet, etc.) the QR
# stays missing forever with nothing to notice or regenerate it. Observed
# this happen twice in one day (2026-07-03) for two different underlying
# causes. Self-heals here instead, same pattern as ensure_reset_watcher/
# ensure_reset_dashboard. Uses -s (exists AND non-empty) rather than -f,
# since a failed curl can leave behind a 0-byte file that -f would treat
# as "already there."
ensure_remote_qr() {
  if [ ! -s /config/www/remote_access_qr.png ]; then
    local URL
    URL=$(remote_access_url)
    if [ -n "$URL" ] && generate_remote_qr "$URL"; then
      echo "Remote access QR code was missing -- regenerated for ${URL}."
    fi
  fi
}

# v32: ships the "Register Control Example" dashboard (Comfort outputs/
# flags + counters/sensors, storage mode so users can edit it) to every
# device, healing whatever prior state exists: golden-image clones carry an
# old registry entry with no storage file, updated devices can have a
# UI-created placeholder ("sections" view with a "New section" heading,
# 585-byte file observed live on ems.local 2026-08-11) under the legacy id
# dashboard_automation, and the fixed id automation-dashboard (cytech.local)
# may still carry the old title. Replaces placeholder content (never a
# legitimately customized dashboard -- only touched when it has no
# Outputs & Flags / Counters & Sensors markers at all) and renames the
# sidebar title whichever id exists; creates the canonical automation-
# dashboard id when neither exists. Same pattern as ensure_reset_dashboard.
ensure_register_control_dashboard() {
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import json, os

LF = '/config/.storage/lovelace_dashboards'
CANONICAL = 'automation-dashboard'
LEGACY = 'dashboard_automation'
TITLE = 'Register Control Example'

VIEWS = [{
    "title": "Automation",
    "layout": {"type": "grid", "columns": 2},
    "cards": [
        {
            "type": "entities",
            "title": "Outputs & Flags",
            "show_header_toggle": False,
            "entities": [
                "switch.cytech_comfort_mqtt_output001",
                "switch.cytech_comfort_mqtt_output002",
                "switch.cytech_comfort_mqtt_output003",
                "switch.cytech_comfort_mqtt_output004",
                "switch.cytech_comfort_mqtt_output005",
                "switch.cytech_comfort_mqtt_output006",
                "switch.cytech_comfort_mqtt_output007",
                "switch.cytech_comfort_mqtt_output008",
                "switch.cytech_comfort_mqtt_flag001",
                "switch.cytech_comfort_mqtt_flag002",
                "switch.cytech_comfort_mqtt_flag003",
                "switch.cytech_comfort_mqtt_flag004",
                "switch.cytech_comfort_mqtt_flag005",
                "switch.cytech_comfort_mqtt_flag006",
                "switch.cytech_comfort_mqtt_flag007",
                "switch.cytech_comfort_mqtt_flag008"
            ]
        },
        {
            "type": "entities",
            "title": "Counters & Sensors",
            "show_header_toggle": False,
            "entities": [
                "number.cytech_comfort_mqtt_counter000",
                "number.cytech_comfort_mqtt_counter001",
                "number.cytech_comfort_mqtt_counter002",
                "number.cytech_comfort_mqtt_counter003",
                "number.cytech_comfort_mqtt_counter004",
                "number.cytech_comfort_mqtt_counter005",
                "number.cytech_comfort_mqtt_counter006",
                "number.cytech_comfort_mqtt_counter007",
                "number.cytech_comfort_mqtt_sensor000",
                "number.cytech_comfort_mqtt_sensor001",
                "number.cytech_comfort_mqtt_sensor002",
                "number.cytech_comfort_mqtt_sensor003",
                "number.cytech_comfort_mqtt_sensor004",
                "number.cytech_comfort_mqtt_sensor005",
                "number.cytech_comfort_mqtt_sensor006",
                "number.cytech_comfort_mqtt_sensor007"
            ]
        }
    ]
}]

changed = []

# 1. Registry: resolve which id is in use, rename its title, or create the
#    canonical entry when neither exists. If the registry file itself is
#    missing the device is too broken to heal from here -- HA rebuilds it.
if not os.path.exists(LF):
    print("lovelace_dashboards registry missing -- skipping")
    raise SystemExit(0)
reg = json.load(open(LF))
items = reg['data']['items']
dash_id = None
for i in items:
    if i.get('id') == CANONICAL:
        dash_id = CANONICAL
        break
    if i.get('id') == LEGACY:
        dash_id = LEGACY
if dash_id:
    for i in items:
        if i.get('id') == dash_id and i.get('title') != TITLE:
            i['title'] = TITLE
            json.dump(reg, open(LF, 'w'))
            changed.append(f"renamed {dash_id} -> {TITLE}")
            break
else:
    items.append({"id": CANONICAL, "show_in_sidebar": True,
                  "icon": "mdi:robot-industrial", "title": TITLE,
                  "require_admin": False, "mode": "storage",
                  "url_path": CANONICAL})
    dash_id = CANONICAL
    json.dump(reg, open(LF, 'w'))
    changed.append(f"registered {CANONICAL}")

# 2. Content: create the storage file when missing; replace it only when it
#    is the UI-created placeholder (no real cards at all), never a
#    customized dashboard.
sf = f'/config/.storage/lovelace.{dash_id}'
if not os.path.exists(sf):
    dash = {"version": 1, "minor_version": 1, "key": f"lovelace.{dash_id}",
            "data": {"config": {"views": VIEWS}}}
    json.dump(dash, open(sf, 'w'))
    changed.append(f"created {sf}")
else:
    raw = open(sf).read()
    if '"heading": "New section"' in raw or (
            'Outputs & Flags' not in raw and 'Counters & Sensors' not in raw):
        open(sf + '.pre_v32_backup', 'w').write(raw)
        dash = json.loads(raw)
        dash['data']['config'] = {"views": VIEWS}
        json.dump(dash, open(sf, 'w'))
        changed.append(f"replaced placeholder content of {dash_id}")

print("; ".join(changed) if changed else "Register Control dashboard already up to date")
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "registered|created|replaced|renamed"; then
    echo "Register Control dashboard changes applied — restarting HA to load them."
    restart_core_planned
  fi
}

# v51: The bridge addon discovers one button.comfort_* entity per Comfort
# panel Response key. Since v33 no bundled dashboard is applied on updates
# anymore (see the v33 changelog), devices that let the addon discover the
# responses had NO user-facing way to press them until this one-time self-
# heal adds a Responses card to the Comfort Entities dashboard. v51 upgrades
# the tiles: custom:button-card with a name template that strips the
# "Comfort " prefix, state hidden (a button's state is just a last-press
# timestamp), tap presses the button via call-service button.press with the
# entity from the [[[ return entity.entity_id ]]] template -- button-card v5
# drops a plain action-level entity: this.entity_id on the call-service
# path, which is why the earlier custom-card variants errored out; hold =
# more-info. The zone bypass set/clear buttons (button.comfort_*_bypass)
# are excluded -- they live on the Zone Bypass card and were polluting
# this list.
#
# Rules, mirroring ensure_register_control_dashboard:
#  * only ever ADD (never replace a whole card, never touch user cards);
#  * if a Responses card exists, upgrade just the button include (converts
#    every legacy variant: the v34 native button card and older custom
#    cards);
#  * if a card already carries the upgraded tiles, do nothing;
#  * gate on at least one button.comfort_* entity in the entity registry
#    FILE -- never on a curl to the Supervisor API: from the context
#    first_boot runs in, that call is refused (HTTP 401), which made the
#    v34 curl gate defer silently at every real boot (the card only ever
#    appeared on units whose dashboard was built by hand). The registry
#    also fills in as soon as the addon discovers the buttons, so a fresh
#    unit still gets the card on a later boot rather than an empty list.
ensure_responses_card() {
  local RESULT
  if ! grep -q '"button\.comfort_' /config/.storage/core.entity_registry 2>/dev/null; then
    echo "No button.comfort_* entities in the registry yet -- Responses card deferred until the addon discovers them (runs again next boot)."
    return 0
  fi
  RESULT=$(python3 - << 'PYEOF'
import copy, json, os

sf = os.environ.get('CY_DASH', '/config/.storage/lovelace.dashboard_zones')

RESP_OPTS = json.loads('{"type": "custom:button-card", "entity": "this.entity_id", "name": "[[[\\n  let n = entity?.attributes?.friendly_name || entity?.entity_id || \'Response\';\\n  n = n.replace(/^(?:Comfort\\\\s*|button\\\\.comfort_)/i, \'\');\\n  return n;\\n]]]\\n", "show_state": false, "show_icon": true, "styles": {"name": [{"font-size": "11px"}]}, "tap_action": {"action": "call-service", "service": "button.press", "service_data": {"entity_id": "[[[ return entity.entity_id ]]]"}}, "hold_action": {"action": "more-info"}}')

CARD = {
    'type': 'custom:auto-entities',
    'card': {'type': 'grid', 'title': 'Responses', 'columns': 3, 'square': False},
    'card_param': 'cards',
    'sort': {'method': 'name'},
    'filter': {
        'include': [{'entity_id': 'button.comfort_*', 'options': RESP_OPTS}],
        'exclude': [{'entity_id': 'button.comfort_*_bypass'}],
    },
}


def includes(c):
    return (c.get('filter', {}) or {}).get('include') or []


def is_zones(c):
    return c.get('type') == 'custom:auto-entities' and any(
        isinstance(i, dict) and i.get('entity_id') == 'binary_sensor.comfort_*' for i in includes(c))


def is_responses(c):
    return c.get('type') == 'custom:auto-entities' and any(
        isinstance(i, dict) and i.get('entity_id') == 'button.comfort_*' for i in includes(c))


def patch(cards):
    existing = next((c for c in cards if is_responses(c)), None)
    if existing is None:
        cards.append(copy.deepcopy(CARD))
        changed.append('appended Responses card with press-button tiles')
        return
    inc = includes(existing)
    btn = next((i for i in inc if isinstance(i, dict) and i.get('entity_id') == 'button.comfort_*'), None)
    if btn is None:
        inc.append(copy.deepcopy(CARD['filter']['include'][0]))
        changed.append('added button.comfort_* include to existing Responses card')
    elif btn.get('options') != RESP_OPTS:
        btn['options'] = copy.deepcopy(RESP_OPTS)
        changed.append('upgraded Responses tiles (name strip + press + hold)')
    filt = existing.get('filter')
    if not isinstance(filt, dict):
        filt = {}
        existing['filter'] = filt
    exc = filt.get('exclude')
    if exc is None:
        filt['exclude'] = [{'entity_id': 'button.comfort_*_bypass'}]
        changed.append('excluded zone bypass buttons from Responses')
    elif isinstance(exc, list) and not any(
            isinstance(e, dict) and e.get('entity_id') == 'button.comfort_*_bypass' for e in exc):
        exc.append({'entity_id': 'button.comfort_*_bypass'})
        changed.append('excluded zone bypass buttons from Responses')


if not os.path.exists(sf):
    print('lovelace.dashboard_zones missing -- nothing to patch')
    raise SystemExit(0)

raw = open(sf, encoding='utf-8').read()
doc = json.loads(raw)
changed = []


def walk(o):
    if isinstance(o, dict):
        cards = o.get('cards')
        if isinstance(cards, list) and any(isinstance(c, dict) and is_zones(c) for c in cards):
            patch(cards)
            return
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)


walk(doc)

if not changed:
    print('Responses card already carries the press tiles -- no change')
else:
    if not os.path.exists(sf + '.pre_v34_backup'):
        open(sf + '.pre_v34_backup', 'w', encoding='utf-8').write(raw)
    if not os.path.exists(sf + '.pre_v51_backup'):
        open(sf + '.pre_v51_backup', 'w', encoding='utf-8').write(raw)
    open(sf, 'w', encoding='utf-8').write(json.dumps(doc, ensure_ascii=False))
    print('; '.join(changed) + ' -- written')
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "appended|added|converted|upgraded"; then
    echo "Responses card changes applied — restarting HA to load them."
    restart_core_planned
  fi
}

# v51: the Comfort Entities "Zones" card tiles get the same bypass display
# the alarm.yaml zones grid has carried since the v1.0.11 bundle: a bypassed
# zone shows "Bypassed" in place of Open/Closed/... plus an orange tint
# (theme-aware #ffb74d on dark, #e65100 on light) and a 2px dashed border
# instead of the red/green state colours, and hold-to-toggle -- holding the
# tile presses the matching button.comfort_<zone>_set/_clear_bypass, while a
# tap stays more-info (stray-tap safety on a security dashboard).
#
# This is a structural patch of the two auto-entities include blocks in the
# storage JSON: storage dashboards are invisible to file updates, so an
# ensure is the only way the fleet converges. Rules:
#  * never touch anything unless every anchor matches the bench-verified
#    pre-patch shape exactly -- an unrecognised dashboard is left alone,
#    not half-patched;
#  * idempotent: already-upgraded options are detected and skipped;
#  * keeps .pre_v34_backup (state before this file was ever touched) and
#    .pre_v51_backup (state before this release's changes), each written
#    once, never overwritten;
#  * restarts HA when the file changed.
ensure_zones_card_upgrade() {
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import copy, json, os

sf = os.environ.get('CY_DASH', '/config/.storage/lovelace.dashboard_zones')

S = json.loads('{"state_display": "\\n  const bfn = (entity.attributes.friendly_name || \'\').toLowerCase().replace(/[^a-z0-9]+/g, \'_\').replace(/^_+|_+$/g, \'\');\\n  const bst = hass.states[\'sensor.\' + bfn + \'_bypass_status\'];\\n  if (bst && (bst.state || \'\').toLowerCase() === \'bypassed\') return \'Bypassed\';\\n  const name = (entity.attributes.friendly_name || \'\').toLowerCase();\\n  if (name.includes(\'light\')) return entity.state === \'on\' ? \'On\' : \'Off\';\\n  if (name.includes(\'tamper\')) return entity.state === \'on\' ? \'Tampered\' : \'Secure\';\\n  if (name.includes(\'panic\')) return entity.state === \'on\' ? \'PANIC\' : \'Normal\';\\n  if (name.includes(\'fire\') || name.includes(\'smoke\')) return entity.state === \'on\' ? \'ALERT\' : \'Normal\';\\n  return entity.state === \'on\' ? \'Open\' : \'Closed\';\\n", "variable_zone_bypassed": " const n = (entity.attributes.friendly_name || \'\').toLowerCase().replace(/[^a-z0-9]+/g, \'_\').replace(/^_+|_+$/g, \'\'); const s = n && hass.states[\'sensor.\' + n + \'_bypass_status\']; return !!s && (s.state || \'\').toLowerCase() === \'bypassed\'; ", "variable_bypass_color": " return (hass.themes && hass.themes.darkMode) ? \'#ffb74d\' : \'#e65100\'; ", "hold_entity_id": " const n = (entity.attributes.friendly_name || \'\').toLowerCase().replace(/[^a-z0-9]+/g, \'_\').replace(/^_+|_+$/g, \'\'); return n ? (\'button.\' + n + (variables.zone_bypassed ? \'_clear_bypass\' : \'_set_bypass\')) : \'\'; ", "on_card_border": " return variables.zone_bypassed ? \'2px dashed \' + variables.bypass_color : \'4px solid var(--warning-color)\'; ", "on_icon_color": " return variables.zone_bypassed ? variables.bypass_color : \'red\'; ", "on_name_color": " return variables.zone_bypassed ? variables.bypass_color : \'red\'; ", "on_state_color": " return variables.zone_bypassed ? variables.bypass_color : \'red\'; ", "off_card_border": " return variables.zone_bypassed ? \'2px dashed \' + variables.bypass_color : \'1px solid var(--divider-color)\'; ", "off_icon_color": " return variables.zone_bypassed ? variables.bypass_color : \'green\'; ", "off_name_color": " return variables.zone_bypassed ? variables.bypass_color : \'inherit\'; ", "off_state_color": " return variables.zone_bypassed ? variables.bypass_color : \'inherit\'; "}')

OLD_SD = "[[[\n  const name = (entity.attributes.friendly_name || '').toLowerCase();\n  if (name.includes('light')) return entity.state === 'on' ? 'On' : 'Off';\n  if (name.includes('tamper')) return entity.state === 'on' ? 'Tampered' : 'Secure';\n  if (name.includes('panic')) return entity.state === 'on' ? 'PANIC' : 'Normal';\n  if (name.includes('fire') || name.includes('smoke')) return entity.state === 'on' ? 'ALERT' : 'Normal';\n  return entity.state === 'on' ? 'Open' : 'Closed';\n]]]\n"


def W(body):
    return '[[' + '[' + body + ']]]'


def includes(c):
    return (c.get('filter', {}) or {}).get('include') or []


def is_zones(c):
    return c.get('type') == 'custom:auto-entities' and any(
        isinstance(i, dict) and i.get('entity_id') == 'binary_sensor.comfort_*' for i in includes(c))


def try_upgrade(o):
    """Upgrade one include block's options in place; True if it changed.

    Every anchor must match the bench-verified pre-patch shape exactly --
    anything unrecognised (user edits, a future redesign) is left alone,
    never half-patched.
    """
    if not isinstance(o, dict):
        return False
    if o.get('type') != 'custom:button-card':
        return False
    if o.get('triggers_update') == 'all' and isinstance(o.get('variables'), dict) \
            and 'zone_bypassed' in o['variables']:
        return False  # already upgraded
    if o.get('entity') != 'this.entity_id':
        return False
    name = o.get('name')
    if not (isinstance(name, str) and 'Zone' in name and 'replace(/^Comfort' in name):
        return False
    icon = o.get('icon')
    if not (isinstance(icon, str) and icon.startswith('[[[') and 'mdi:shield' in icon):
        return False
    if o.get('show_state') is not True or o.get('show_icon') is not True:
        return False
    if o.get('tap_action') != {'action': 'more-info'}:
        return False
    if o.get('hold_action') != {'action': 'more-info'}:
        return False
    if 'triggers_update' in o or 'variables' in o:
        return False
    if o.get('state_display') != OLD_SD:
        return False
    state = o.get('state')
    if not isinstance(state, list):
        return False
    on = next((x for x in state if isinstance(x, dict) and x.get('value') == 'on'), None)
    off = next((x for x in state if isinstance(x, dict) and x.get('value') == 'off'), None)
    if on is None or off is None:
        return False
    so, sff = on.get('styles'), off.get('styles')
    if not isinstance(so, dict) or not isinstance(sff, dict):
        return False
    if so.get('card') != [{'border': '4px solid var(--warning-color)'}]:
        return False
    if so.get('icon') != [{'color': 'red'}]:
        return False
    if so.get('name') != [{'color': 'red'}, {'font-weight': 'bold'}, {'font-size': '11px'}]:
        return False
    if so.get('state') != [{'color': 'red'}, {'font-size': '10px'}]:
        return False
    if sff.get('card') != [{'border': '1px solid var(--divider-color)'}]:
        return False
    if sff.get('icon') != [{'color': 'green'}]:
        return False
    if sff.get('name') != [{'font-size': '11px'}]:
        return False
    if sff.get('state') != [{'font-size': '10px'}]:
        return False
    # all anchors matched -- apply (same order as the bench-verified patch)
    o['triggers_update'] = 'all'
    o['variables'] = {
        'zone_bypassed': W(S['variable_zone_bypassed']),
        'bypass_color': W(S['variable_bypass_color']),
    }
    o['state_display'] = '[[[' + S['state_display'] + ']]]\n'
    o['hold_action'] = {
        'action': 'call-service',
        'service': 'button.press',
        'service_data': {'entity_id': W(S['hold_entity_id'])},
    }
    so['card'] = [{'border': W(S['on_card_border'])}]
    so['icon'] = [{'color': W(S['on_icon_color'])}]
    so['name'] = [{'color': W(S['on_name_color'])}, {'font-weight': 'bold'}, {'font-size': '11px'}]
    so['state'] = [{'color': W(S['on_state_color'])}, {'font-size': '10px'}]
    sff['card'] = [{'border': W(S['off_card_border'])}]
    sff['icon'] = [{'color': W(S['off_icon_color'])}]
    sff['name'] = [{'color': W(S['off_name_color'])}, {'font-size': '11px'}]
    sff['state'] = [{'color': W(S['off_state_color'])}, {'font-size': '10px'}]
    return True


if not os.path.exists(sf):
    print('lovelace.dashboard_zones missing -- nothing to patch')
    raise SystemExit(0)

raw = open(sf, encoding='utf-8').read()
doc = json.loads(raw)
changed = []


def patch(cards):
    for c in cards:
        if not (isinstance(c, dict) and is_zones(c)):
            continue
        for i in includes(c):
            if not isinstance(i, dict):
                continue
            eid = i.get('entity_id')
            if not (isinstance(eid, str) and eid.startswith('binary_sensor.')):
                continue
            if try_upgrade(i.get('options')):
                changed.append('upgraded Zones tiles (Bypassed/orange/hold-toggle): ' + eid)


def walk(o):
    if isinstance(o, dict):
        cards = o.get('cards')
        if isinstance(cards, list) and any(isinstance(c, dict) and is_zones(c) for c in cards):
            patch(cards)
            return
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)


walk(doc)

if not changed:
    print('Zones card already carries the bypass styling -- no change')
else:
    if not os.path.exists(sf + '.pre_v34_backup'):
        open(sf + '.pre_v34_backup', 'w', encoding='utf-8').write(raw)
    if not os.path.exists(sf + '.pre_v51_backup'):
        open(sf + '.pre_v51_backup', 'w', encoding='utf-8').write(raw)
    open(sf, 'w', encoding='utf-8').write(json.dumps(doc, ensure_ascii=False))
    print('; '.join(changed) + ' -- written')
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "upgraded"; then
    echo "Zones card upgrade applied — restarting HA to load it."
    restart_core_planned
  fi
}

# v51: one row per bypassable zone on the Comfort Entities dashboard: the
# zone name, "Bypassed"/"Not bypassed", and Set/Clear buttons that press
# button.comfort_<zone>_(set|clear)_bypass. Rendered server-side by
# auto-entities from a Jinja template over the addon's bypass status
# sensors, so it self-populates for whatever was discovered and hides
# zones whose name is still the "ZoneNN" placeholder (matching the Comfort
# Alarm dashboard's filter).
#
# Rules: append-only (never replaces the stack, never touches user cards);
# gate on the entity registry listing bypass buttons for this unit (files,
# not a curl -- see ensure_responses_card); silent no-op once present;
# restarts HA when the card was added.
ensure_zone_bypass_card() {
  local RESULT
  if ! grep -q 'button\.comfort_.*_bypass' /config/.storage/core.entity_registry 2>/dev/null; then
    echo "No zone bypass buttons in the registry yet -- Zone Bypass card deferred until the addon discovers them (runs again next boot)."
    return 0
  fi
  RESULT=$(python3 - << 'PYEOF'
import copy, json, os

sf = os.environ.get('CY_DASH', '/config/.storage/lovelace.dashboard_zones')

CARD = json.loads('{"type": "custom:auto-entities", "card": {"type": "grid", "title": "Zone Bypass", "columns": 1, "square": false}, "card_param": "cards", "show_empty": true, "filter": {"template": "{% set ns = namespace(cards=[]) %}\\n{% for s in states.sensor | sort(attribute=\'name\') %}\\n  {% if s.entity_id is match(\'^sensor[.]comfort_.*_bypass_status$\') %}\\n    {% set base = \'button.\' ~ s.entity_id[7:-14] %}\\n    {% set title = (s.attributes.friendly_name | default(s.entity_id, true))\\n      | regex_replace(\'(?i)^comfort\\\\s+\', \'\')\\n      | regex_replace(\'(?i)\\\\s+bypass status$\', \'\') %}\\n    {% if not (title is match(\'(?i)^(comfort\\\\s*)?zone\')) %}\\n    {% set ns.cards = ns.cards + [{\\n      \'type\': \'custom:button-card\',\\n      \'entity\': s.entity_id,\\n      \'name\': title,\\n      \'show_icon\': false,\\n      \'show_state\': true,\\n      \'tap_action\': {\'action\': \'more-info\'},\\n      \'hold_action\': {\'action\': \'none\'},\\n      \'styles\': {\\n        \'grid\': [\\n          {\'grid-template-areas\': \'\\"n s set clear\\"\'},\\n          {\'grid-template-columns\': \'minmax(0, 1fr) 82px 40px 40px\'},\\n          {\'column-gap\': \'4px\'},\\n          {\'align-items\': \'center\'}\\n        ],\\n        \'card\': [\\n          {\'padding\': \'6px 8px\'},\\n          {\'min-height\': \'56px\'},\\n          {\'border-radius\': \'10px\'}\\n        ],\\n        \'name\': [\\n          {\'justify-self\': \'start\'},\\n          {\'text-align\': \'left\'},\\n          {\'white-space\': \'normal\'},\\n          {\'overflow-wrap\': \'anywhere\'},\\n          {\'text-overflow\': \'clip\'},\\n          {\'font-size\': \'14px\'},\\n          {\'font-weight\': \'500\'}\\n        ],\\n        \'state\': [\\n          {\'white-space\': \'normal\'},\\n          {\'font-size\': \'12px\'},\\n          {\'text-align\': \'center\'}\\n        ]\\n      },\\n      \'state\': [\\n        {\\n          \'value\': \'Bypassed\',\\n          \'styles\': {\\n            \'state\': [\\n              {\'color\': \'var(--warning-color)\'},\\n              {\'font-weight\': \'bold\'}\\n            ]\\n          }\\n        },\\n        {\\n          \'value\': \'unknown\',\\n          \'styles\': {\\n            \'state\': [{\'color\': \'var(--secondary-text-color)\'}]\\n          }\\n        },\\n        {\\n          \'value\': \'unavailable\',\\n          \'styles\': {\\n            \'state\': [{\'color\': \'var(--secondary-text-color)\'}]\\n          }\\n        }\\n      ],\\n      \'custom_fields\': {\\n        \'set\': {\\n          \'card\': {\\n            \'type\': \'custom:button-card\',\\n            \'entity\': base ~ \'_set_bypass\',\\n            \'name\': \'Set\',\\n            \'icon\': \'mdi:shield-off-outline\',\\n            \'show_name\': true,\\n            \'show_state\': false,\\n            \'tap_action\': {\\n              \'action\': \'call-service\',\\n              \'service\': \'button.press\',\\n              \'service_data\': {\\n                \'entity_id\': base ~ \'_set_bypass\'\\n              }\\n            },\\n            \'hold_action\': {\'action\': \'none\'},\\n            \'double_tap_action\': {\'action\': \'none\'},\\n            \'styles\': {\\n              \'card\': [\\n                {\'width\': \'40px\'},\\n                {\'height\': \'44px\'},\\n                {\'padding\': \'2px\'},\\n                {\'box-shadow\': \'none\'},\\n                {\'border\': \'none\'},\\n                {\'background\': \'transparent\'}\\n              ],\\n              \'icon\': [\\n                {\'width\': \'20px\'},\\n                {\'color\': \'var(--primary-color)\'}\\n              ],\\n              \'name\': [{\'font-size\': \'10px\'}]\\n            }\\n          }\\n        },\\n        \'clear\': {\\n          \'card\': {\\n            \'type\': \'custom:button-card\',\\n            \'entity\': base ~ \'_clear_bypass\',\\n            \'name\': \'Clear\',\\n            \'icon\': \'mdi:shield-check-outline\',\\n            \'show_name\': true,\\n            \'show_state\': false,\\n            \'tap_action\': {\\n              \'action\': \'call-service\',\\n              \'service\': \'button.press\',\\n              \'service_data\': {\\n                \'entity_id\': base ~ \'_clear_bypass\'\\n              }\\n            },\\n            \'hold_action\': {\'action\': \'none\'},\\n            \'double_tap_action\': {\'action\': \'none\'},\\n            \'styles\': {\\n              \'card\': [\\n                {\'width\': \'40px\'},\\n                {\'height\': \'44px\'},\\n                {\'padding\': \'2px\'},\\n                {\'box-shadow\': \'none\'},\\n                {\'border\': \'none\'},\\n                {\'background\': \'transparent\'}\\n              ],\\n              \'icon\': [\\n                {\'width\': \'20px\'},\\n                {\'color\': \'var(--primary-color)\'}\\n              ],\\n              \'name\': [{\'font-size\': \'10px\'}]\\n            }\\n          }\\n        }\\n      }\\n    }] %}\\n    {% endif %}\\n  {% endif %}\\n{% endfor %}\\n{{ ns.cards }}\\n"}}')


def includes(c):
    return (c.get('filter', {}) or {}).get('include') or []


def is_zones(c):
    return c.get('type') == 'custom:auto-entities' and any(
        isinstance(i, dict) and i.get('entity_id') == 'binary_sensor.comfort_*' for i in includes(c))


def is_zone_bypass(c):
    if not isinstance(c, dict) or c.get('type') != 'custom:auto-entities':
        return False
    f = c.get('filter')
    return isinstance(f, dict) and '_bypass_status' in (f.get('template') or '')


def patch(cards):
    if any(isinstance(c, dict) and is_zone_bypass(c) for c in cards):
        return
    cards.append(copy.deepcopy(CARD))
    changed.append('appended Zone Bypass card')


if not os.path.exists(sf):
    print('lovelace.dashboard_zones missing -- nothing to patch')
    raise SystemExit(0)

raw = open(sf, encoding='utf-8').read()
doc = json.loads(raw)
changed = []


def walk(o):
    if isinstance(o, dict):
        cards = o.get('cards')
        if isinstance(cards, list) and any(isinstance(c, dict) and is_zones(c) for c in cards):
            patch(cards)
            return
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)


walk(doc)

if not changed:
    print('Zone Bypass card already present -- no change')
else:
    if not os.path.exists(sf + '.pre_v34_backup'):
        open(sf + '.pre_v34_backup', 'w', encoding='utf-8').write(raw)
    if not os.path.exists(sf + '.pre_v51_backup'):
        open(sf + '.pre_v51_backup', 'w', encoding='utf-8').write(raw)
    open(sf, 'w', encoding='utf-8').write(json.dumps(doc, ensure_ascii=False))
    print('; '.join(changed) + ' -- written')
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "appended"; then
    echo "Zone Bypass card added — restarting HA to load it."
    restart_core_planned
  fi
}

# v34: HA's alarm panel accepts only the standard payloads
# (disarmed/armed_*/triggered) and rejects anything else as "unexpected
# payload". The addon publishes the raw panel status word
# (Idle/Trouble/Alert/Alarm) on cytech_comfort_mqtt/alarm, and its AM report
# handler publishes a literal "triggered" for zone-trouble codes that the
# panel then latches with nothing ever clearing it. This ensure adds the
# value_template to the panel's mqtt.alarm_control_panel entry so the status
# word maps onto what HA understands (Alarm -> triggered, Idle/Trouble/
# Alert -> disarmed, everything else passthrough -- so a panel that sits in
# TROUBLE no longer shows as a stuck "triggered"). This is the HA-side half
# of the contract fix; the addon-side AM change is tracked separately in
# the ucmpi4 addon. Only touches a panel entry whose state_topic is the
# comfort alarm topic -- never sensors or other mqtt entities, never
# anything else in configuration.yaml.
#
# Rules: idempotent; keeps .pre_v34_backup on first change; restarts HA if
# the file was modified (mirrors ensure_register_control_dashboard).
ensure_comfort_alarm_template() {
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import os
import shutil

# CY_CFG override is for offline testing only; on-device it always patches
# the real configuration.yaml.
CFG = os.environ.get('CY_CFG', '/config/configuration.yaml')
# These 4 lines go directly after the panel's state_topic line. The 3
# template lines are YAML-folded into one string by the '>-' scalar --
# exact copy of the block live-tested on cytech.local 2026-09-03.
INSERT = [
    '      value_template: >-',
    '        {% if value == "Alarm" %}triggered',
    '        {% elif value in ["Idle", "Trouble", "Alert"] %}disarmed',
    '        {% else %}{{ value }}{% endif %}',
]

if not os.path.exists(CFG):
    print("configuration.yaml missing -- skipping")
    raise SystemExit(0)

with open(CFG) as f:
    lines = f.read().split('\n')

# 1. Find the top-level mqtt: section, then the alarm_control_panel: list
# inside it. Only that subsection is ever touched.
try:
    mqtt_i = next(i for i, l in enumerate(lines) if l == 'mqtt:')
except StopIteration:
    print("no mqtt: section -- skipping")
    raise SystemExit(0)

panel_i = None
for i in range(mqtt_i + 1, len(lines)):
    l = lines[i]
    if l and not l.startswith(' '):
        break  # left the mqtt: section (next top-level key)
    if l.strip() == 'alarm_control_panel:':
        panel_i = i
        break

if panel_i is None:
    print("no mqtt alarm_control_panel -- skipping")
    raise SystemExit(0)

# 2. Inside the panel list, find the item owned by the comfort alarm:
# the first '- name:' whose block contains the alarm state_topic.
def item_end(j):
    i = j + 1  # skip the '- name:' line itself
    while i < len(lines) and lines[i].strip():
        if lines[i].startswith('    - '):          # next list item
            break
        if lines[i].startswith('  ') and not lines[i].startswith('    '):
            break                                  # next 2-space sub-key (sensor: etc.)
        i += 1
    return i

topic_txt = 'state_topic: "cytech_comfort_mqtt/alarm"'
item_i = None
j = panel_i + 1
while j < len(lines):
    if lines[j].startswith('    - '):
        if any(lines[k].strip() == topic_txt for k in range(j, item_end(j))):
            item_i = j
            break
        j = item_end(j)
    else:
        j += 1

if item_i is None:
    print("comfort alarm panel entry not found -- skipping")
    raise SystemExit(0)

# 3. Idempotent: already patched?
hi = item_end(item_i)
for k in range(item_i, hi):
    if lines[k].startswith('      value_template:'):
        print("already has value_template -- no change")
        raise SystemExit(0)

# 4. Insert the template right after the state_topic line.
topic_i = next(k for k in range(item_i, hi) if lines[k].strip() == topic_txt)
new = lines[:topic_i + 1] + INSERT + lines[topic_i + 1:]

# 5. Back up once, then write. Backup name follows the pattern used by the
# other ensure functions (.pre_vXX_backup) but is version-specific so an
# older update's backup is never silently overwritten.
bak = CFG + '.pre_v34_backup'
if not os.path.exists(bak):
    shutil.copy(CFG, bak)

with open(CFG, 'w') as f:
    f.write('\n'.join(new))

print("value_template added to comfort alarm panel -- updating")
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "added|updated"; then
    echo "Comfort Alarm value_template applied -- restarting HA to load it."
    restart_core_planned
  fi
}

# v48a: HA 2026.9 imports the top-level http: block from configuration.yaml
# into .storage/http and then raises the http/deprecated_yaml repair; from HA
# 2027.2 leaving the block in place is a startup failure, not a warning. The
# block has to go -- but ONLY on a device where that import has actually
# happened, and configuration.yaml cannot be fixed by an update sync
# (cytech_update.sh deliberately never touches it -- see its exclusion list),
# so the edit has to happen on the device, here.
#
# The only gate is HA's own marker: data.yaml_migration_done in .storage/http.
# That is per-device truth rather than a version guess -- at the moment HA sets
# it, the block is inert and .storage/http is authoritative, so removing it
# cannot change how the device behaves. A unit whose HA has not migrated yet
# (the 2026.6 fleet image, e.g. ems.local) has no marker and is left completely
# alone; when its HA does migrate, the very next pass removes the block. There
# is nothing version-dependent here and nothing to re-ship for those units.
#
# The removal is proven, not assumed, in this order:
#   1. the file must currently parse (tolerant loader -- configuration.yaml
#      uses !include);
#   2. the slice about to be deleted must parse to exactly {'http': <the same
#      value the whole file parsed to>} -- so a boundary that swallowed a
#      neighbouring key aborts the edit instead of deleting it;
#   3. the edited text must parse, lose no other top-level key and gain none;
#   4. after the atomic replace the file is re-read and re-parsed, and the
#      success word -- the ONLY thing that triggers the restart -- is printed
#      only if the block is really gone.
# Step 4 is not belt-and-braces: a pass that restarted without removing the
# block would restart again on the next pass, forever -- and because that
# restart goes through restart_core_planned(), record_boot_event() would exempt
# every one of them and the Repeated Restarts detector would never notice.
# A one-shot configuration.yaml.pre_v48a_backup is kept for recovery.
#
# The v42 snapshot is refreshed right after a successful removal (see the
# wrapper): the snapshot is only ever written from a file that has just parsed
# clean, and without the refresh it would still hold the pre-removal file -- so
# a later corruption restore would put the http: block, the repair and the
# 2027.2 startup failure straight back.
#
# CY_CFG / CY_HTTP_STORAGE overrides are for offline fixture testing only; on
# the device they are always the real paths (same convention as
# ensure_comfort_alarm_template's CY_CFG).
ensure_http_yaml_migrated() {
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import json
import os
import shutil
import stat
import yaml

# 4th copy of the tolerant loader (see first_boot.sh's integrity checks and
# cytech_integrity_check.py) -- duplicated on purpose, like those: this has to
# keep working on the one file whose loss stops HA booting, so it must not
# depend on another file having been downloaded alongside it. Keep in sync.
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

TolerantLoader.add_multi_constructor('!', _construct_any_tag)

CFG = os.environ.get('CY_CFG', '/config/configuration.yaml')
STORE = os.environ.get('CY_HTTP_STORAGE', '/config/.storage/http')
BACKUP = CFG + '.pre_v48a_backup'

if not os.path.exists(CFG):
    print("configuration.yaml missing -- no change")
    raise SystemExit(0)

marker = False
if os.path.exists(STORE):
    try:
        store = json.load(open(STORE))
    except Exception:
        store = None
    if isinstance(store, dict):
        data = store.get('data') if isinstance(store.get('data'), dict) else {}
        marker = (data.get('yaml_migration_done') is True
                  or store.get('yaml_migration_done') is True)
if not marker:
    print("http YAML not imported by HA on this device -- no change")
    raise SystemExit(0)

with open(CFG, encoding='utf-8') as f:
    text = f.read()
lines = text.split('\n')

try:
    old_doc = yaml.load(text, Loader=TolerantLoader)
except Exception as e:
    print("configuration.yaml does not parse (%s) -- leaving it to the integrity check"
          % type(e).__name__)
    raise SystemExit(0)
if not isinstance(old_doc, dict) or 'http' not in old_doc:
    print("no top-level http: block -- no change")
    raise SystemExit(0)

# 2. The http: line, then the first column-0 content line after it. A column-0
#    comment ends the slice: comments carry no YAML content, so stopping there
#    can never orphan anything, and it avoids eating the next section's header.
start = None
for i, l in enumerate(lines):
    if l[:1] in (' ', '\t') or not l.strip() or l.lstrip().startswith('#'):
        continue
    if l.rstrip() == 'http:' or l.rstrip().startswith('http: '):
        start = i
        break
if start is None:
    print("top-level http: key is not a plain line -- skipping")
    raise SystemExit(0)

end = start + 1
while end < len(lines) and (not lines[end].strip() or lines[end][:1] in (' ', '\t')):
    end += 1

# 3. The slice must be exactly the http key, with the value the whole file
#    parsed to.
try:
    slice_doc = yaml.load('\n'.join(lines[start:end]), Loader=TolerantLoader)
except Exception as e:
    print("http: block boundary does not parse (%s) -- skipping" % type(e).__name__)
    raise SystemExit(0)
if (not isinstance(slice_doc, dict) or set(slice_doc) != {'http'}
        or slice_doc['http'] != old_doc['http']):
    print("http: block boundary looks wrong -- skipping")
    raise SystemExit(0)

new_text = '\n'.join(lines[:start] + lines[end:])

# 4. The result must parse, lose nothing but http:, and gain nothing.
try:
    new_doc = yaml.load(new_text, Loader=TolerantLoader)
except Exception as e:
    print("edited configuration.yaml does not parse (%s) -- not written" % type(e).__name__)
    raise SystemExit(0)
if (not isinstance(new_doc, dict) or set(old_doc) - {'http'} - set(new_doc)
        or set(new_doc) - set(old_doc)):
    print("edited configuration.yaml lost or changed sections -- not written")
    raise SystemExit(0)
if new_text == text:
    print("http: block already gone -- no change")
    raise SystemExit(0)
if not new_text.endswith('\n'):
    new_text += '\n'

if not os.path.exists(BACKUP):
    shutil.copy(CFG, BACKUP)

TMP = CFG + '.tmp'
with open(TMP, 'w', encoding='utf-8') as f:
    f.write(new_text)
os.chmod(TMP, stat.S_IMODE(os.stat(CFG).st_mode))
os.replace(TMP, CFG)

# 5. Read back what is actually on disk.
try:
    with open(CFG, encoding='utf-8') as f:
        back = yaml.load(f.read(), Loader=TolerantLoader)
except Exception as e:
    print("post-write read-back does not parse (%s) -- not restarting" % type(e).__name__)
    raise SystemExit(0)
if not isinstance(back, dict) or 'http' in back:
    print("post-write read-back still shows a top-level http: block -- not restarting")
    raise SystemExit(0)
print("http: block removed -- configuration.yaml updated, backup at %s"
      % os.path.basename(BACKUP))
PYEOF
)
  echo "$RESULT"
  if echo "$RESULT" | grep -q "http: block removed"; then
    ensure_config_snapshot
    echo "http: block removed from configuration.yaml -- restarting HA to clear the repair."
    restart_core_planned
  fi
}

# v35: boot-loop detection. Every first_boot.sh run (i.e. every HA start)
# appends an epoch to /config/.cytech_boot_events; check_boot_storm then
# counts events in the last 24h and writes
# /config/.cytech_boot_result {"ts","status","message"} (status
# REPEATED_RESTARTS when >=5, OK otherwise) for sensor.cytech_boot_result.
# v42e: the old state/message wording ("RESTART_STORM", "restart loop") read
# as jargon on the dashboard, so the state is REPEATED_RESTARTS with
# plain-English messages.
# v45: a routine maintenance/update/register restart used to count identically
# to a real crash/reboot, so a normal day of updates+registrations (or a
# testing session) could trip "Repeated restarts -- contact Cytech Support"
# with nothing actually wrong. restart_core_planned() (below) marks the
# restart it's about to trigger; record_boot_event() consumes that marker and
# skips recording -- so only unexplained restarts (real crash loops, bad
# hardware, an operator's raw core/host restart outside these known paths)
# count toward the storm threshold. Config self-heal restores are
# deliberately NOT routed through restart_core_planned() -- repeated
# corruption is itself a real signal worth keeping in the count.
record_boot_event() {
  # v58: first_boot.sh also runs on operator-triggered maintenance passes
  # while Core has been up for hours (the fleet sweep calls
  # shell_command.init_first_boot to seed email credentials). Those are not
  # restarts, but every one used to append a boot event -- enough of them in
  # a day tripped "Repeated Restarts" on a healthy unit (cytech-11, 2026-10).
  #
  # Every Core run is identified by the host's boot_id plus the start time of
  # the Home Assistant process itself, read from /proc. The Home Assistant
  # process is found by walking up the parent chain from this shell: a
  # shell_command always runs as a descendant of it. The first pass of a
  # session records that identity in .cytech_boot_accounted; any later pass
  # in the same session sees the same identity and does nothing. This
  # deliberately does NOT use a timestamp written by an HA automation: the
  # startup automation that calls first_boot and any packages automation both
  # fire on the same homeassistant.start event, so their execution order is
  # not guaranteed -- if first_boot ran first it would read a stale stamp and
  # fail to count a genuine restart. Process start time is monotonic (immune
  # to clock jumps), and a Core restart gives a new Home Assistant process
  # whether Supervisor restarts the whole container or only the process
  # inside it.
  #
  # Running this script by hand inside the SSH addon is always a maintenance
  # pass (the addon's own processes are not Core), so it is ignored outright.
  if [ ! -d /usr/src/homeassistant ]; then
    echo "Maintenance pass (SSH addon context) -- not counted toward Repeated Restarts."
    return 0
  fi
  local SESSION TICKS BOOTID ACCOUNTED CORE_PID CMD
  CORE_PID=$$
  while [ -n "$CORE_PID" ] && [ "$CORE_PID" -gt 1 ] 2>/dev/null; do
    CMD=$(tr '\0' ' ' < "/proc/$CORE_PID/cmdline" 2>/dev/null)
    case "$CMD" in
      *"-m homeassistant"*) break ;;
    esac
    CORE_PID=$(awk '{print $4}' "/proc/$CORE_PID/stat" 2>/dev/null)
    case "$CORE_PID" in ''|*[!0-9]*) CORE_PID="" ;; esac
  done
  case "$CORE_PID" in ''|0|*[!0-9]*) CORE_PID=1 ;; esac
  TICKS=$(cut -d' ' -f22 "/proc/$CORE_PID/stat" 2>/dev/null)
  BOOTID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  case "$TICKS" in ''|*[!0-9]*) TICKS="" ;; esac
  [ -n "$TICKS" ] && SESSION="${BOOTID:-unknown}:${TICKS}"
  ACCOUNTED=$(head -n1 /config/.cytech_boot_accounted 2>/dev/null)
  if [ -n "$SESSION" ] && [ "$ACCOUNTED" = "$SESSION" ]; then
    echo "Core start already accounted for (${SESSION}) -- maintenance pass not counted toward Repeated Restarts."
    return 0
  fi
  if [ -f /config/.cytech_planned_restart ]; then
    rm -f /config/.cytech_planned_restart
    echo "Planned restart (update/register/maintenance) -- not counted toward Repeated Restarts."
  else
    if [ -f /config/.cytech_boot_events ]; then
      if [ "$(wc -l < /config/.cytech_boot_events)" -gt 500 ]; then
        tail -n 500 /config/.cytech_boot_events > /config/.cytech_boot_events.tmp 2>/dev/null \
          && mv /config/.cytech_boot_events.tmp /config/.cytech_boot_events
      fi
    fi
    date +%s >> /config/.cytech_boot_events 2>/dev/null || true
  fi
  [ -n "$SESSION" ] && echo "$SESSION" > /config/.cytech_boot_accounted 2>/dev/null || true
}

restart_core_planned() {
  touch /config/.cytech_planned_restart 2>/dev/null || true
  sup_curl /core/restart -s -X POST >/dev/null || true
}

check_boot_storm() {
  local RESULT
  RESULT=$(python3 - << 'PYEOF'
import json
import os
import time

F = '/config/.cytech_boot_events'
O = '/config/.cytech_boot_result'
now = int(time.time())
events = []
if os.path.exists(F):
    with open(F) as f:
        for line in f:
            line = line.strip()
            if line.isdigit():
                events.append(int(line))
recent = sorted(e for e in events if now - e < 86400)
status = 'OK'
message = 'OK: %d HA restarts in the last 24h' % len(recent)
if len(recent) >= 5:
    status = 'REPEATED_RESTARTS'
    # v58: list the restart times, not just the first one -- the previous
    # wording made every alert an investigation ("which five, and were any
    # of them ours?"). Cap at 12 entries so a genuine crash loop cannot
    # produce an unbounded message.
    stamps = [time.strftime('%d %b %H:%M:%S', time.localtime(e))
              for e in recent]
    if len(stamps) > 12:
        shown = ', '.join(stamps[:12]) + ', and %d more' % (len(stamps) - 12)
    else:
        shown = ', '.join(stamps)
    message = ('The unit restarted %d times in the last 24h (local times: %s). '
               'Repeated restarts usually mean a problem -- please contact '
               'Cytech Support.') % (len(recent), shown)
with open(O, 'w') as f:
    json.dump({'ts': now, 'status': status, 'message': message}, f)
print(message)
PYEOF
)
  echo "$RESULT"
}

# v36: email alert credentials. There must be NO SMTP password in the repo
# or the golden image -- the device keeps it in its existing
# /config/.cytech_secrets (KEY=VALUE lines, same file as the Tailscale
# client keys). v35 fed HA's secrets.yaml via !secret refs in
# packages/cytech.yaml -- fatal design: on a device without creds the config
# failed to parse (recovery mode), the maintenance pass that would have
# written them never ran, and the device was stuck until creds were pushed
# by hand (hit on cytechoffice-1). v36 instead GENERATES packages/
# cytech_email.yaml with the two smtp notify platforms as literal values:
# no creds -> no file -> cytech.yaml always parses. File is byte-compared so
# unchanged content does not restart HA again; file is chmod 600.
# 44d: fetches CY_SMTP_USER/CY_SMTP_PASS from a small PRIVATE repo
# (ComfortHA-secrets, separate from this public one) instead of requiring a
# one-time manual SSH push per device. Background: the fleet-shared SMTP
# account moved from mail.server282.com to a Gmail account in 44b, but that
# credential is device-local (.cytech_secrets, never touched by updates) --
# with 20-30+ units already in the field and Remote Support Access being
# owner-toggled and time-limited (not a reliable bulk channel), there is no
# safe way to mass-distribute the new credential to already-fielded units.
# This function solves all FUTURE rotations (edit one file in the private
# repo, every device with the token self-heals on its next maintenance
# pass) but deliberately does NOT solve bootstrapping the token onto
# already-fielded devices -- that remains a one-time distribution problem
# no different in kind from distributing the SMTP password itself, and
# nothing on an existing device can safely authenticate to a brand new
# private resource it doesn't already know about. Decision: leave
# already-fielded devices on the old server282 credential (it keeps
# working, no urgency to retire it) and migrate them opportunistically --
# whenever Remote Support Access happens to be enabled for some other real
# support reason, add CYTECH_SECRETS_TOKEN to that device's
# .cytech_secrets by hand; this function then takes over automatically.
# New devices get the token baked in at provisioning instead.
#
# Fetched from a PRIVATE repo, not this public one, because a public repo
# is scraped by credential-harvesting bots within minutes of a commit --
# the SMTP password must never be publicly readable. The read-only,
# single-repo, contents-only fine-grained PAT is the only new secret baked
# into .cytech_secrets; if that token itself leaks, the blast radius is
# "can read one small JSON file," not "can act as this GitHub account" or
# "can read the SMTP password" (the token and the password are different
# secrets, so leaking the token alone still requires a fetch to get
# anything useful, unlike embedding the password directly).
#
# Idempotent and safe to run every maintenance pass: skips entirely (no
# network call) if CYTECH_SECRETS_TOKEN is absent -- true for the entire
# fleet as of 2026-09-06; no-ops if the fetched values already match
# .cytech_secrets (so a normal pass never restarts HA); any fetch failure
# (offline, token revoked/expired, repo renamed) is logged and skipped,
# leaving whatever is currently in .cytech_secrets untouched and working.
ensure_smtp_credential() {
  local TOKEN RESULT
  TOKEN=$(grep '^CYTECH_SECRETS_TOKEN=' /config/.cytech_secrets 2>/dev/null | cut -d= -f2-)
  if [ -z "$TOKEN" ]; then
    request_email_activation
    return 0
  fi

  RESULT=$(curl -sf --max-time 10 \
    -H "Authorization: token $TOKEN" \
    -H "Accept: application/vnd.github.raw" \
    "https://api.github.com/repos/slychiu/ComfortHA-secrets/contents/smtp.json" 2>/dev/null)
  if [ -z "$RESULT" ]; then
    echo "SMTP credential fetch failed (offline, token issue, or repo unreachable) -- keeping current .cytech_secrets"
    return 0
  fi

  SMTP_JSON="$RESULT" python3 - << 'PYEOF'
import json, os

try:
    data = json.loads(os.environ['SMTP_JSON'])
    user = data.get('CY_SMTP_USER', '')
    passwd = data.get('CY_SMTP_PASS', '')
except Exception as e:
    print(f"SMTP credential fetch: malformed response ({e}) -- keeping current .cytech_secrets")
    raise SystemExit(0)

if not user or not passwd:
    print("SMTP credential fetch: response missing CY_SMTP_USER/CY_SMTP_PASS -- keeping current .cytech_secrets")
    raise SystemExit(0)

p = '/config/.cytech_secrets'
with open(p) as f:
    lines = f.readlines()

def get_kv(lines, key):
    for line in lines:
        if line.strip().startswith(key + '='):
            return line.strip().split('=', 1)[1]
    return None

changed = get_kv(lines, 'CY_SMTP_USER') != user or get_kv(lines, 'CY_SMTP_PASS') != passwd

def set_kv(lines, key, value):
    found = False
    out = []
    for line in lines:
        if line.strip().startswith(key + '='):
            out.append(f'{key}={value}\n')
            found = True
        else:
            out.append(line)
    if not found:
        out.append(f'{key}={value}\n')
    return out

if changed:
    lines = set_kv(lines, 'CY_SMTP_USER', user)
    lines = set_kv(lines, 'CY_SMTP_PASS', passwd)
    with open(p, 'w') as f:
        f.writelines(lines)
    os.chmod(p, 0o600)
    print("SMTP credential updated from private repo")
else:
    print("SMTP credential already up to date")
PYEOF
}

# v62: Cytech AI Assistant setup (install, enroll, configure, start).
#
# Consent is the owner's: the dashboard's Enable AI Assistant button runs
# cytech_ai_enable.sh, which writes the non-secret marker
# /config/.cytech_ai_enabled before doing anything else. Without that marker
# (or a legacy test opt-in -- CYTECH_AI_PROVISION_KEY or a cached
# CYTECH_AI_TOKEN in .cytech_secrets) this function is a silent no-op, so
# shipping the capability in a fleet update does not install anything on a
# system whose owner did not ask. CYTECH_AI_RELAY_URL is an override, not a
# consent signal: the relay address is a payload default.
#
# The relay address is a fleet-wide payload default below, not a per-image
# secret: updates can move every unit to a new relay. The relay authorises
# this unit by its Tailscale identity (tag:customer, online, hostname equal
# to /config/device_id.txt), so no provisioning key is stored on the unit.
#
# Flow: find the add-on in the store (adding the ComfortHA-yaml repository
# if needed), install it, obtain a token -- the token already in the add-on
# options or the cached CYTECH_AI_TOKEN, and only then enroll. Enrollment
# runs cytech_ai_enroll.py inside the Advanced SSH add-on (Core itself has
# no Docker access and the Tailscale add-on runs userspace networking); the
# relay verifies the unit's identity, so the fleet provisioning key never
# touches the device. A CYTECH_AI_PROVISION_KEY test override falls back to
# direct POST /api/enroll. Then write the add-on options and start it.
# Installing and starting are idempotent; a failure at any step leaves the
# unit usable and the next boot retries.
#
# Owner-facing progress is written to /config/.cytech_ai_result as
# {ts,status,message} for the dashboard card; the messages never contain a
# token or a key.
#
# The whole flow is Python so no secret ever appears in a shell command line:
# first_boot runs under `set -x`, and a shell variable holding the token or
# the provisioning key would land in /config/deployment_debug.log. The
# heredoc body is not traced, Python prints only status and token prefixes,
# and .cytech_secrets is rewritten atomically with mode 600.
#
# CYTECH_AI_PROXY_URL / CYTECH_AI_MODEL are optional overrides in the same
# file; the defaults match the add-on's store configuration.
ensure_ai_assistant() {
  if [ ! -f /config/.cytech_ai_enabled ] && \
     ! grep -Eq '^CYTECH_AI_(PROVISION_KEY|TOKEN)=.' /config/.cytech_secrets 2>/dev/null; then
    return 0
  fi
  # The AI enrollment relay currently authorises a unit by its Tailscale
  # identity (tag:customer, hostname = device_id). A Cloudflare-only unit has
  # no Tailscale identity yet, so do not attempt the relay (and report a clear
  # status rather than looping). This is a prototype follow-up.
  if [ "$(remote_provider)" = "cloudflare" ]; then
    echo "AI Assistant: skipped on Cloudflare provider -- relay enrollment still needs a Tailscale identity."
    python3 - << 'PYEOF_AI_CF'
import json, os, time
path = os.environ.get("CYTECH_AI_RESULT_FILE", "/config/.cytech_ai_result")
try:
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"ts": int(time.time()), "status": "error",
                   "message": "The AI Assistant is not available on this remote-access type yet. Setup will retry automatically after an update."}, handle)
    os.chmod(path, 0o600)
except OSError:
    pass
PYEOF_AI_CF
    return 0
  fi
  python3 - << 'PYEOF_AI'
import http.client
import json
import os
import shlex
import socket
import subprocess
import time
import urllib.error
import urllib.request

SUPERVISOR = os.environ.get("CYTECH_SUPERVISOR_URL", "http://supervisor").rstrip("/")
# Core's SUPERVISOR_TOKEN over TCP is deprecated and stops working in HA
# 2027.6. Inside the Core container the Supervisor Unix socket is the
# supported transport; add-on context and the offline harness (which sets
# CYTECH_SUPERVISOR_URL) keep using the token path.
SUPERVISOR_SOCKET = "" if os.environ.get("CYTECH_SUPERVISOR_URL") \
    else (os.environ.get("SUPERVISOR_SOCKET")
          or "/run/supervisor/supervisor/core/supervisor.sock")
PROXY = (os.environ.get("CYTECH_AI_PROXY_URL") or "https://ai.cytech.biz").rstrip("/")
MODEL = os.environ.get("CYTECH_AI_MODEL") or "claude-sonnet-5-5"
SECRETS = os.environ.get("CYTECH_AI_SECRETS_FILE", "/config/.cytech_secrets")
DEVICE_FILE = os.environ.get("CYTECH_AI_DEVICE_FILE", "/config/device_id.txt")
SSH_KEY = os.environ.get("CYTECH_SSH_KEY", "/config/.ssh/id_rsa")
SSH_HOST = os.environ.get("CYTECH_SSH_HOST", "a0d7b954-ssh")
ENROLL_HELPER = os.environ.get("CYTECH_AI_ENROLL_HELPER", "/config/cytech_ai_enroll.py")
RESULT_FILE = os.environ.get("CYTECH_AI_RESULT_FILE", "/config/.cytech_ai_result")
# Fleet relay defaults. These are not secrets and are the same on every unit;
# a later fleet update can point them at the production relay VPS. The
# _DEFAULT env names exist so the offline harness can disable the defaults
# and exercise the no-opt-in path; nothing sets them on a real unit.
RELAY_DEFAULT_URL = os.environ.get(
    "CYTECH_AI_RELAY_URL_DEFAULT", "https://ems.tailad4a00.ts.net:8443"
)
RELAY_DEFAULT_IP = os.environ.get("CYTECH_AI_RELAY_IP_DEFAULT", "100.71.102.22")
# Warm spare: tried automatically when the primary relay cannot enroll.
RELAY_DEFAULT_URL_2 = os.environ.get(
    "CYTECH_AI_RELAY_URL_2_DEFAULT",
    "https://cytechoffice-2.tailad4a00.ts.net:8443",
)
RELAY_DEFAULT_IP_2 = os.environ.get(
    "CYTECH_AI_RELAY_IP_2_DEFAULT", "100.99.68.120"
)
REPO = "https://github.com/Cytech-Technology/ComfortHA-yaml"
SUFFIX = "_cytech_ai_assistant"
KNOWN_MODELS = ("claude-sonnet-5-5", "claude-haiku-4-5")


def log(message):
    print("AI Assistant: " + message, flush=True)


def result(status, message):
    """Dashboard status for the owner; never contains a secret."""
    try:
        with open(RESULT_FILE, "w", encoding="utf-8") as handle:
            json.dump({"ts": int(time.time()), "status": status,
                       "message": message}, handle)
        os.chmod(RESULT_FILE, 0o600)
    except OSError:
        pass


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
    except OSError as exc:
        log("cannot read %s (%s) -- skipping" % (SECRETS, type(exc).__name__))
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
        temporary = SECRETS + ".ai_tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            handle.writelines(output)
        os.chmod(temporary, 0o600)
        os.replace(temporary, SECRETS)
        return True
    except OSError as exc:
        log("cannot cache the token in %s (%s)" % (SECRETS, type(exc).__name__))
        return False


class _UnixHTTPConnection(http.client.HTTPConnection):
    """HTTPConnection over the Supervisor's Unix socket."""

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


def find_slug():
    listing = supervisor_ok("GET", "/store/addons", timeout=30)
    if not listing:
        return None
    # Supervisor wraps REST payloads in "data"; accept the flat shape too so
    # the offline harness and any older Supervisor keep working.
    addons = listing.get("addons")
    if addons is None:
        addons = (listing.get("data") or {}).get("addons") or []
    for addon in addons:
        slug = str(addon.get("slug", ""))
        if slug.endswith(SUFFIX):
            return slug
    return None


def read_device_id():
    try:
        with open(DEVICE_FILE, encoding="utf-8") as handle:
            value = handle.read().strip()
    except OSError:
        return ""
    if not value or value == "Initializing Secure Link...":
        return ""
    return value


def enroll(key, device_id):
    request = urllib.request.Request(
        PROXY + "/api/enroll",
        data=json.dumps({"device_id": device_id}).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "x-cytech-provisioning-key": key,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            result = json.loads(response.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as exc:
        log("enrollment failed (HTTP %d) -- will retry next boot" % exc.code)
        return None
    except Exception as exc:
        log("enrollment failed (%s) -- will retry next boot" % type(exc).__name__)
        return None
    return result if isinstance(result, dict) else None


def relay_candidates(values):
    """Ordered relay candidates: per-unit override first, then fleet defaults."""
    primary_url = values.get("CYTECH_AI_RELAY_URL", "").strip()
    primary_ip = values.get("CYTECH_AI_RELAY_IP", "").strip()
    secondary_url = values.get("CYTECH_AI_RELAY_URL_2", "").strip()
    secondary_ip = values.get("CYTECH_AI_RELAY_IP_2", "").strip()
    if not primary_url:
        primary_url = RELAY_DEFAULT_URL
        primary_ip = primary_ip or RELAY_DEFAULT_IP
    if not secondary_url:
        secondary_url = RELAY_DEFAULT_URL_2
        secondary_ip = secondary_ip or RELAY_DEFAULT_IP_2
    candidates = []
    for url, ip in ((primary_url, primary_ip), (secondary_url, secondary_ip)):
        if not url or any(url == existing[0] for existing in candidates):
            continue
        candidates.append((url, ip))
    return candidates


def enroll_via_relay(relay_url, relay_ip):
    """Run the relay helper inside the SSH add-on; its output carries no secret.

    The relay address is a fleet-wide default, not a secret, so it travels in
    the remote command line. first_boot has already applied any per-unit
    .cytech_secrets override to the candidate, so tell the helper to prefer
    these environment values instead of re-reading the override.
    """
    remote = (
        "CYTECH_AI_RELAY_URL=%s%s CYTECH_AI_RELAY_PREFER_ENV=1 python3 %s" % (
            shlex.quote(relay_url),
            (" CYTECH_AI_RELAY_IP=" + shlex.quote(relay_ip)) if relay_ip else "",
            ENROLL_HELPER,
        )
    )
    command = [
        "ssh", "-i", SSH_KEY, "-o", "StrictHostKeyChecking=no",
        "-o", "ConnectTimeout=10", "root@" + SSH_HOST, remote,
    ]
    try:
        result = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=300,
            text=True,
        )
    except Exception as exc:
        log("relay helper could not run (%s)" % type(exc).__name__)
        return False
    for line in (result.stdout or "").splitlines():
        log("relay: " + line[:200])
    if result.returncode != 0:
        log("relay helper exited %s" % result.returncode)
        return False
    return True


def main():
    values = read_kv()
    if values is None:
        result("error", "The AI Assistant could not read this system's settings. Setup will retry automatically.")
        return
    key = values.get("CYTECH_AI_PROVISION_KEY", "").strip()
    cached = values.get("CYTECH_AI_TOKEN", "").strip()
    candidates = relay_candidates(values)
    if not key and not cached and not candidates:
        return
    device_id = read_device_id()
    if not device_id:
        log("device_id is not ready -- skipping this pass")
        result("waiting", "Waiting for this system to finish connecting to Cytech. Setup will retry automatically.")
        return

    result("working", "Setting up the Cytech AI Assistant. This can take a few minutes.")

    slug = find_slug()
    if slug is None:
        supervisor_ok(
            "POST", "/store/repositories", {"repository": REPO}, timeout=60
        )
        for _ in range(30):
            time.sleep(5)
            slug = find_slug()
            if slug:
                break
    if not slug:
        log("add-on is not in the store yet -- will retry next boot")
        result("error", "The AI Assistant is not available in the add-on store yet. Setup will retry automatically.")
        return

    info = supervisor_ok("GET", "/addons/%s/info" % slug, timeout=30)
    # /addons/<slug>/info answers 200 for store add-ons too: an uninstalled
    # one has state "unknown" and version null, an installed one carries its
    # version and a real state. There is no "installed" key in the payload
    # (checked live on Supervisor 2026.11), so version is the reliable test.
    installed = bool(((info or {}).get("data") or {}).get("version"))
    if not installed:
        log("installing %s" % slug)
        if supervisor_ok(
            "POST", "/store/addons/%s/install" % slug, timeout=1200
        ) is None:
            log("install did not complete -- will retry next boot")
            result("error", "The AI Assistant could not be installed yet. Setup will retry automatically.")
            return
        # Supervisor can return from the install call before the add-on
        # reports installed (the Docker build runs as a Supervisor job), so
        # keep polling for up to 10 minutes -- a first build on a unit with a
        # slow mirror routinely passed the old 2-minute window and the whole
        # pass then deferred enrollment to the next boot for no reason.
        for attempt in range(120):
            info = supervisor_ok("GET", "/addons/%s/info" % slug, timeout=30)
            if ((info or {}).get("data") or {}).get("version"):
                break
            if attempt and attempt % 12 == 0:
                log("still installing %s -- waiting" % slug)
            time.sleep(5)
        else:
            log("install did not finish -- will retry next boot")
            result("error", "The AI Assistant is still installing. Setup will retry automatically.")
            return

    options = info.get("data", {}).get("options") or {} if info else {}
    token = str(options.get("installation_token") or "").strip() or cached
    if not token:
        if candidates:
            for index, (candidate_url, candidate_ip) in enumerate(candidates, 1):
                log(
                    "enrolling %s via the Cytech relay (candidate %d/%d)"
                    % (device_id, index, len(candidates))
                )
                if enroll_via_relay(candidate_url, candidate_ip):
                    values = read_kv() or values
                    cached = values.get("CYTECH_AI_TOKEN", "").strip()
                    token = cached
                    if token:
                        break
                log("relay candidate %d did not produce a token" % index)
        if not token and candidates:
            log("relay enrollment did not produce a token")
        if not token and key:
            if candidates:
                log("falling back to direct enrollment")
            log("enrolling %s" % device_id)
            enrollment = enroll(key, device_id)
            if enrollment is None:
                result("error", "The Cytech AI Assistant could not reach the Cytech service yet. Setup will retry automatically.")
                return
            token = str(enrollment.get("token") or "").strip()
            prefix = str(enrollment.get("prefix") or "")
            if not token:
                log("enrollment response did not contain a token -- will retry next boot")
                result("error", "The Cytech AI Assistant could not finish signing in. Setup will retry automatically.")
                return
            if write_kv("CYTECH_AI_TOKEN", token):
                log("enrolled (prefix %s)" % prefix)
            else:
                log("enrolled (prefix %s), but the token could not be cached" % prefix)
        if not token:
            log("no enrollment path succeeded -- will retry next boot")
            result("error", "The Cytech AI Assistant could not reach the Cytech service yet. Setup will retry automatically.")
            return
    else:
        if token != cached:
            write_kv("CYTECH_AI_TOKEN", token)
        log("already has a token")

    model = MODEL if MODEL in KNOWN_MODELS else "claude-sonnet-5-5"
    payload = {
        "options": {
            "proxy_url": PROXY,
            "installation_token": token,
            "model": model,
        },
        "ingress_panel": True,
    }
    if supervisor_ok("POST", "/addons/%s/options" % slug, payload) is None:
        # Older Supervisors may not accept ingress_panel at the top level;
        # the add-on still works, it just does not appear in the sidebar.
        payload.pop("ingress_panel", None)
        if supervisor_ok("POST", "/addons/%s/options" % slug, payload) is None:
            log("could not save the add-on options -- will retry next boot")
            result("error", "The AI Assistant could not be configured yet. Setup will retry automatically.")
            return
    if supervisor_ok("POST", "/addons/%s/start" % slug, timeout=120) is None:
        log("could not start the add-on -- will retry next boot")
        result("error", "The AI Assistant could not be started yet. Setup will retry automatically.")
        return
    log("ready (%s)" % slug)
    result("ready", "The Cytech AI Assistant is ready. Open it from the sidebar.")


try:
    main()
except Exception as exc:
    log("unexpected error (%s) -- will retry next boot" % type(exc).__name__)
    result("error", "The AI Assistant setup ran into a problem. Setup will retry automatically.")
PYEOF_AI
}

# v62: finish a registration that the AI Assistant enable flow requested but
# could not complete. cytech_ai_enable.sh parks the address in
# /config/.cytech_register_pending (mode 600) when it runs before the SMTP
# credentials have been fetched; this runs on every maintenance pass and
# completes the job once they exist. The .cytech_registered marker makes it
# idempotent: if a successful registration restarted Core before the pending
# file was cleared, the next pass sees the address already on file and just
# removes the file -- no second mail, no second popup.
retry_pending_registration() {
  local PENDING=/config/.cytech_register_pending
  local EMAIL REGISTERED
  [ -s "$PENDING" ] || return 0
  EMAIL=$(tr -d '\r\n' < "$PENDING" 2>/dev/null)
  case "$EMAIL" in
    *@*.*) ;;
    *) rm -f "$PENDING"; return 0 ;;
  esac
  REGISTERED=$(cat /config/.cytech_registered 2>/dev/null | tr -d '\r\n')
  if [ "$REGISTERED" = "$EMAIL" ]; then
    rm -f "$PENDING"
    return 0
  fi
  grep -q '^CY_SMTP_USER=.' /config/.cytech_secrets 2>/dev/null || return 0
  grep -q '^CY_SMTP_PASS=.' /config/.cytech_secrets 2>/dev/null || return 0
  echo "Registration is pending from the AI Assistant enable -- retrying now."
  if bash /config/cytech_register_email.sh "$EMAIL"; then
    rm -f "$PENDING"
    echo "Pending registration completed."
  else
    echo "Pending registration did not complete -- will retry on the next pass."
  fi
}

# v55: pre-token units cannot fetch their SMTP credentials on their own --
# CYTECH_SECRETS_TOKEN was only added to images from 2026-09-06 onward, and
# without it every Register press ends in "not configured" forever. The fix is
# a one-time operator seed over the Remote Support channel, but making the
# owner find and flip that toggle is another support round-trip. So arm the
# same 10-hour support window the owner would (the automation runs
# enable_remote_support.sh and starts the timer), show a notification saying
# what it is for, and let the operator finish setup. Conditions:
#   - no secrets token AND no working SMTP credential already present;
#   - provisioning has completed (flag + a real device_id) and Tailscale is
#     Running -- before that there is no route in and the window just expires;
#   - at most one arm per 6 hours, so a failed support call cannot open a new
#     window on every boot.
# Nothing here touches the owner's only way to switch it off: the toggle and
# the 10-hour timer are the same as when they press it themselves.
request_email_activation() {
  local MARKER=/config/.cytech_email_activation_armed
  local LAST DEVICE_ID TS_STATE
  if [ -s /config/.cytech_secrets ]; then
    grep -q '^CYTECH_SECRETS_TOKEN=.' /config/.cytech_secrets 2>/dev/null && return 0
    if grep -q '^CY_SMTP_USER=.' /config/.cytech_secrets 2>/dev/null && \
       grep -q '^CY_SMTP_PASS=.' /config/.cytech_secrets 2>/dev/null; then
      return 0
    fi
  fi
  [ -f /config/.zero_touch_completed ] || return 0
  DEVICE_ID=$(cat /config/device_id.txt 2>/dev/null)
  case "$DEVICE_ID" in ''|*Initializing*) return 0 ;; esac
  TS_STATE=$(tailscale_backend_state)
  [ "$TS_STATE" = "Running" ] || return 0
  LAST=$(cat "$MARKER" 2>/dev/null)
  case "$LAST" in ''|*[!0-9]*) LAST=0 ;; esac
  [ $(( $(date +%s) - LAST )) -lt 21600 ] && return 0

  echo "Alert email has no credentials and no secrets token -- arming a one-time Remote Support window for activation."

  # v55 (2026-10-23, real 260801 image): apply the window's effects HERE
  # instead of relying on the toggle's automation. An image captured from a
  # provisioned master restores input_boolean.remote_support_access as ON
  # (the master had a support window open when it was captured), so turn_on
  # is a silent no-op -- no state change, no trigger, no operator key and no
  # timer. Reproduced live on the real image: the old code wrote the marker
  # while .remote_support_expires_at still held the image's Aug 1 value and
  # authorized_keys held only the addon key.
  #
  # v56 (2026-10-23, published-55 E2E on the real image): first_boot.sh runs
  # from the CORE container (configuration.yaml shell_command), NOT the addon
  # -- the v55 note that said otherwise was based on invoking this function
  # from an addon shell, which is not the boot path. From core, /etc/ssh/
  # authorized_keys does not exist (so AUTH_COUNT read 0 and the arm bailed
  # before any API call), and the core token gets 401 from the Supervisor's
  # /core/api proxy (the same core-context failure the restart and Tailscale
  # helpers already route around). Run the whole effect block ON THE SSH
  # ADDON over ssh: its authorized_keys is the real one, its SUPERVISOR_TOKEN
  # is accepted by /core/api, and enable_remote_support.sh plus the toggle/
  # timer/notice calls are exactly what the verified owner flow uses. A later
  # owner-initiated off->on still runs the automation; a double run is
  # harmless (same keys, fresh expiry).
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
    root@a0d7b954-ssh 'bash -s' <<'CY_ARM_EMAIL_EOF'
MARKER=/config/.cytech_email_activation_armed
# </dev/null is REQUIRED: this script arrives on bash -s's stdin, and
# enable_remote_support.sh runs its own ssh, which would otherwise inherit
# and swallow the rest of the script (verified live: the arm died right
# after the key was installed, silently, because bash -s then hit EOF).
bash /config/enable_remote_support.sh </dev/null
EXPIRES=$(cat /config/.remote_support_expires_at 2>/dev/null)
case "$EXPIRES" in ''|*[!0-9]*) EXPIRES=0 ;; esac
AUTH_COUNT=$(grep -c . /etc/ssh/authorized_keys 2>/dev/null)
case "$AUTH_COUNT" in ''|*[!0-9]*) AUTH_COUNT=0 ;; esac
if [ "$EXPIRES" -le $(( $(date +%s) + 3600 )) ] || [ "$AUTH_COUNT" -lt 2 ]; then
  # No marker: retry on the next Core start rather than waiting 6 hours.
  echo "Could not arm Remote Support for alert-email activation (expiry ${EXPIRES:-none}, ${AUTH_COUNT} authorized key(s)) -- will retry after the next Core start."
  exit 0
fi

# Set the owner-visible toggle. No-op when already on; the effects above
# do not depend on this call or on the state trigger it would fire.
curl -s -o /dev/null --max-time 15 -X POST \
  -H "Authorization: Bearer $SUPERVISOR_TOKEN" -H "Content-Type: application/json" \
  -d '{"entity_id":"input_boolean.remote_support_access"}' \
  http://supervisor/core/api/services/input_boolean/turn_on

# The 10-hour auto-off is the same timer the automation starts (its
# timer.finished turns the toggle off, which removes the operator key).
# Retry: this runs right after a Core start, when services can briefly be
# unavailable.
TIMER_STATE=""
for TRY in 1 2 3; do
  curl -s -o /dev/null --max-time 15 -X POST \
    -H "Authorization: Bearer $SUPERVISOR_TOKEN" -H "Content-Type: application/json" \
    -d '{"entity_id":"timer.remote_support_access"}' \
    http://supervisor/core/api/services/timer/start
  sleep 2
  TIMER_STATE=$(curl -s --max-time 10 -H "Authorization: Bearer $SUPERVISOR_TOKEN" \
    http://supervisor/core/api/states/timer.remote_support_access 2>/dev/null \
    | jq -r '.state // empty' 2>/dev/null)
  [ "$TIMER_STATE" = "active" ] && break
  sleep 5
done

NOTIFIED=0
for TRY in 1 2 3; do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST \
    -H "Authorization: Bearer $SUPERVISOR_TOKEN" -H "Content-Type: application/json" \
    -d '{"title":"Alert email setup","message":"Cytech is completing the one-time activation of alert emails on this system. Remote Support Access is on for up to 10 hours and can be switched off on the Config Files page.","notification_id":"cytech_email_activation"}' \
    http://supervisor/core/api/services/persistent_notification/create)
  case "$CODE" in 200|201) NOTIFIED=1; break ;; esac
  sleep 2
done

if [ "$TIMER_STATE" = "active" ]; then
  date +%s > "$MARKER"
  echo "Remote Support armed for alert-email activation (window closes in 10 hours)."
else
  # Key and expiry are already live; without the timer the toggle would
  # never switch itself off. No marker, so the next Core start retries.
  echo "Remote support is open but the 10-hour timer could not be started -- will retry after the next Core start."
fi
[ "$NOTIFIED" = 1 ] || echo "Warning: the alert-email activation notice could not be created."
exit 0
CY_ARM_EMAIL_EOF
}

ensure_email_secrets() {
  # v37: the generator body moved out of this heredoc into the standalone
  # /config/cytech_email_gen.py -- the same file cytech_register_email.sh
  # calls, so there is exactly ONE source of truth for the generated
  # packages/cytech_email.yaml.
  # v48a: the generator no longer generates anything -- alert mail is sent by
  # /config/cytech_alert_mail.py now (see packages/cytech.yaml). Its one
  # remaining job is deleting the legacy package, which is what retires the
  # two smtp notify services and clears HA's
  # homeassistant/deprecated_yaml_smtp repair. The contract is unchanged:
  # prints one status line, "written"/"removed" mean HA must restart, and the
  # line that reports the deletion contains "removed".
  if [ ! -f /config/cytech_email_gen.py ]; then
    echo "cytech_email_gen.py missing -- email package not checked this pass"
    return 0
  fi
  local RESULT
  RESULT=$(python3 /config/cytech_email_gen.py 2>&1)
  echo "$RESULT"
  if echo "$RESULT" | grep -qE "written|removed"; then
    echo "Email package changed -- restarting HA to load it."
    restart_core_planned
  fi
}

# Home Assistant Supervisor's own DNS plugin defaults to Cloudflare over
# DNS-over-TLS (port 853) whenever no explicit "servers" are configured --
# fine on networks that allow it, but some corporate/guest/hotel-style
# networks block outbound port 853 specifically (to stop devices bypassing
# local DNS filtering). When that happens, every outbound HTTPS call from
# HA Core and its integrations fails outright -- push notifications, update
# checks, weather, HACS, analytics -- even though the network's own plain
# DNS works completely fine for every other device on it, phones included.
# Found 2026-07-04 at a customer site via repeated
# "dial tcp 1.1.1.1:853: i/o timeout" / "1.0.0.1:853" errors in the
# hassio_dns plugin's own log, right as Reset to Default separately failed
# there (see ensure_reset_watcher and the maintenance branch below).
#
# Configure explicit plain DNS (port 53, not DoT) instead: the site's own
# DHCP-provided gateway first (works virtually everywhere, including sites
# that rely on their own DNS-based filtering), then Cloudflare/Google plain
# DNS as a fallback if that's ever unreachable. The gateway address is
# rediscovered fresh every run (not hardcoded) since it differs per site;
# idempotent, only touches Supervisor's config if it's actually drifted
# from what the current network says it should be.
#
# Also disables Supervisor's own separate "fallback" option. That's a
# SECOND, independent DNS path (its own internal listener) that's
# hardcoded to Cloudflare over DoT regardless of what "servers" above is
# set to -- setting "servers" alone is not enough. Verified live
# 2026-07-04 by blocking outbound port 853 on a test device: with
# "servers" set but "fallback" still true, real hostnames resolved fine,
# but any query that came back empty/negative from the configured servers
# still silently hung for 15+ seconds on this second hardcoded path before
# failing. Disabling it entirely closed the gap -- both real and
# nonexistent hostnames then resolved in well under a second with port 853
# fully blocked.
ensure_resilient_dns() {
  local GATEWAY_DNS DESIRED CURRENT
  GATEWAY_DNS=$(sup_curl /network/info -s \
    | jq -r '.data.interfaces[]? | select(.primary == true) | .ipv4.nameservers[0] // empty' 2>/dev/null)
  [ -z "$GATEWAY_DNS" ] && return 0
  DESIRED=$(jq -cn --arg gw "dns://${GATEWAY_DNS}" '[$gw, "dns://1.1.1.1", "dns://8.8.8.8"] | unique')
  CURRENT=$(sup_curl /dns/info -s)
  if [ "$DESIRED" != "$(echo "$CURRENT" | jq -c '.data.servers // [] | unique')" ] \
      || [ "$(echo "$CURRENT" | jq -r '.data.fallback')" != "false" ]; then
    sup_curl /dns/options -s -X POST -H "Content-Type: application/json" \
      -d "{\"servers\": ${DESIRED}, \"fallback\": false}"
    echo "DNS servers set to plain (port 53) resolution, hardcoded DoT fallback disabled: ${DESIRED}"
  fi
}

# Idempotently registers the Cytech managed dashboards as YAML-mode (read-only)
# entries in configuration.yaml's lovelace.dashboards dict, and removes their
# now-superseded storage registry entries (so a v17->v18 device doesn't end up
# with both storage and YAML versions = duplicate dashboards). Dashboard content
# files live in /config/dashboards/ (shipped via manifest files[] or baked into
# the golden image). Returns 1 if configuration.yaml changed (caller restarts
# HA to load the new block), 0 otherwise.
ensure_yaml_dashboards() {
  local CFG=/config/configuration.yaml CHANGED=0
  mkdir -p /config/dashboards
  if ! grep -q '^lovelace:' "$CFG" 2>/dev/null; then
    cat >> "$CFG" << 'YAMLEOF'

lovelace:
  # Managed dashboards in YAML mode (read-only in the UI). Landing = standard
  # HA Overview (editable storage). Edit /config/dashboards/*.yaml to change.
  dashboards:
    comfort-alarm:
      mode: yaml
      title: Comfort Alarm
      icon: mdi:alarm-panel
      show_in_sidebar: true
      require_admin: false
      filename: dashboards/alarm.yaml
    config-files:
      mode: yaml
      title: Config Files
      icon: mdi:cog
      show_in_sidebar: true
      require_admin: true
      filename: dashboards/system.yaml
    dashboard-welcome:
      mode: yaml
      title: Remote Access
      icon: mdi:home-assistant
      show_in_sidebar: true
      require_admin: false
      filename: dashboards/welcome.yaml
    reset-default:
      mode: yaml
      title: Reset to Default
      icon: mdi:restore-alert
      show_in_sidebar: true
      require_admin: true
      filename: dashboards/reset_default.yaml
    battery-levels:
      mode: yaml
      title: System Info
      icon: mdi:account-settings
      show_in_sidebar: true
      require_admin: false
      filename: dashboards/battery_levels.yaml
YAMLEOF
    CHANGED=1
    echo "YAML dashboards registered in configuration.yaml"
  fi
  # Remove storage registry entries for dashboards now managed as YAML.
  if [ -f /config/.storage/lovelace_dashboards ]; then
    python3 - <<'PYEOF'
import json
p = '/config/.storage/lovelace_dashboards'
d = json.load(open(p))
remove = {'comfort_alarm', 'system', 'reset_default', 'dashboard_welcome', 'battery_levels'}
before = len(d['data']['items'])
d['data']['items'] = [i for i in d['data']['items'] if i.get('id') not in remove]
after = len(d['data']['items'])
if after != before:
    json.dump(d, open(p, 'w'))
    print(f"lovelace_dashboards registry: {before} -> {after} (removed storage duplicates)")
PYEOF
  fi
  return $CHANGED
}

# v59: true when an installed Comfort add-on is at least the given dotted
# version (e.g. "1.1.0"). Reads the version from Supervisor, which is the
# authoritative installed one -- a manifest/repository tag can be newer than
# what is actually running.
#
# The installed slug is <repository-hash>_cytech_comfort_mqtt; match on the
# suffix so the repository hash is not hardcoded, and succeed when any
# installed Comfort add-on meets the version (a unit may carry more than one).
#
# Deliberately NOT ver_newer() (above): that strips separators and
# concatenates the digits, so 1.0.11 -> 1011 would wrongly outrank 1.2.0 ->
# 120. Compare dot-separated numeric components instead; any non-numeric
# suffix is stripped first.
addon_version_at_least() {
  local want="$1" have
  local versions
  versions=$(sup_curl /addons -s 2>/dev/null \
    | jq -r '.data.addons[]? | select(.slug | endswith("_cytech_comfort_mqtt")) | .version // empty' 2>/dev/null)
  [ -n "$versions" ] || return 1
  while IFS= read -r have; do
    [ -n "$have" ] || continue
    if awk -v have="$have" -v want="$want" 'BEGIN {
      sub(/[^0-9.].*$/, "", have)
      sub(/[^0-9.].*$/, "", want)
      n = split(have, h, "."); m = split(want, w, ".")
      max = n > m ? n : m
      for (i = 1; i <= max; i++) {
        a = (i <= n && h[i] != "") ? h[i] + 0 : 0
        b = (i <= m && w[i] != "") ? w[i] + 0 : 0
        if (a > b) exit 0
        if (a < b) exit 1
      }
      exit 0
    }'; then
      return 0
    fi
  done <<EOF
$versions
EOF
  return 1
}

# v59: the Control dashboard depends on MQTT discovery published by Comfort
# add-on 1.1.0+, so its dashboard entry and card resource are managed here
# rather than in the ensure_yaml_dashboards() heredoc -- that block is only
# written when `lovelace:` is absent, and every fleet unit already has it.
#
# Both edits are idempotent and this runs on every maintenance pass:
# updating an add-on restarts only the add-on container, not HA Core, and
# does not bump .cytech_version. A one-shot v59 migration would therefore
# skip forever on a unit that took v59 while its add-on was still older; the
# every-boot gate converges at the next Core restart once it is new enough.
# Returns 1 if either file changed (caller restarts HA so they load).
ensure_control_dashboard() {
  local CFG=/config/configuration.yaml CHANGED=0 RESULT
  addon_version_at_least 1.1.0 || return 0
  if ! grep -q 'filename: dashboards/home_control.yaml' "$CFG" 2>/dev/null; then
    if grep -q '^  dashboards:' "$CFG" 2>/dev/null; then
      awk '
        { print }
        !done && /^  dashboards:[[:space:]]*$/ {
          print "    comfort-home-control:"
          print "      mode: yaml"
          print "      title: Control"
          print "      icon: mdi:home-automation"
          print "      show_in_sidebar: true"
          print "      require_admin: false"
          print "      filename: dashboards/home_control.yaml"
          done = 1
        }
      ' "$CFG" > "${CFG}.tmp" && mv "${CFG}.tmp" "$CFG"
      CHANGED=1
      echo "Control dashboard registered in configuration.yaml"
    else
      echo "Control dashboard skipped: no lovelace dashboards block found"
    fi
  fi
  # The card is a frontend module, so it must be listed in the Lovelace
  # resource registry. Storage mode keeps that list in .storage; HA caches it
  # in memory, so the caller's Core restart is what actually makes it load.
  # Any existing entry for this file is reused (and cache-busted) instead of
  # appended, so a unit that already carries it never gets a duplicate.
  RESULT=$(python3 - <<'PYEOF'
import json, os, uuid
p = '/config/.storage/lovelace_resources'
url = '/local/comfort-home-control-card.js?v=59'
changed = False
if os.path.exists(p):
    with open(p) as f:
        d = json.load(f)
    items = d.setdefault('data', {}).setdefault('items', [])
    entry = next((i for i in items
                  if i.get('url', '').startswith('/local/comfort-home-control-card.js')), None)
    if entry is None:
        items.append({'id': uuid.uuid4().hex, 'url': url, 'type': 'module'})
        changed = True
    elif entry.get('url') != url:
        entry['url'] = url
        changed = True
    if changed:
        with open(p, 'w') as f:
            json.dump(d, f, indent=4)
else:
    d = {'version': 1, 'minor_version': 1, 'key': 'lovelace_resources',
         'data': {'items': [{'id': uuid.uuid4().hex, 'url': url, 'type': 'module'}]}}
    with open(p, 'w') as f:
        json.dump(d, f, indent=4)
    changed = True
print('CHANGED' if changed else 'OK')
PYEOF
)
  if [ "$RESULT" = "CHANGED" ]; then
    CHANGED=1
    echo "Control card resource registered in lovelace_resources"
  fi
  return $CHANGED
}

# v54: Tailscale probes for the fake-provisioned detector below. Both run the
# request inside the Advanced SSH addon: the Core container's Supervisor token
# returns 401 on some units (office, 2026-10-02), while the addon's works, and
# every other nested-ssh step in this script already goes through it.
# tailscale_backend_state returns empty when the addon or tailscaled cannot be
# reached at all; the detector treats that as not Running.
tailscale_backend_state() {
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    "docker exec app_a0d7b954_tailscale /opt/tailscale status --json 2>/dev/null" \
    2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null
}

# The remote shell expands $SUPERVISOR_TOKEN (the addon's own token). Do NOT
# let the local shell expand it -- that would send the Core-context token,
# which is the one that can 401.
start_tailscale_addon() {
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
    'curl -s -X POST -H "Authorization: Bearer $SUPERVISOR_TOKEN" http://supervisor/addons/a0d7b954_tailscale/start' \
    >/dev/null 2>&1 || true
}

# v57: tailnet node IDs baked into raw-capture SD images (captured from a
# provisioned master without reset.sh). Any running unit whose Tailscale
# reports one of these is a clone sharing the master's node, never a unit
# that provisioned itself. Append future captures here; keep the list
# space-separated (checked one ID per line with grep -Fqx).
KNOWN_BAKED_TAILSCALE_IDS="ncW1AjYbye11CNTRL"

# Cloudflare counterpart: install UUIDs baked into raw-capture SD images.
# Empty until a Cloudflare-provisioned capture exists; add its
# /config/.cytech_cf_instance value here (space-separated, same conventions).
KNOWN_BAKED_CF_INSTANCE_IDS=""

# 0. AI-only pass — the dashboard's Enable AI Assistant button runs first_boot
# with this argument through cytech_ai_enable.sh. A full maintenance pass
# would also check for fleet updates, and an update landing mid-enable would
# restart Core and cut the enrollment off; this mode does exactly the AI step
# and nothing else. The consent gate lives inside ensure_ai_assistant.
if [ "${1:-}" = "--ai-only" ]; then
  echo "AI-only pass requested by the dashboard."
  ensure_ai_assistant
  exit 0
fi

# 1. Maintenance mode — already provisioned, just run health checks
if [ -f /config/.zero_touch_completed ]; then
  # .reset_cycle_active still guards against this branch's dashboard/DNS
  # work running concurrently with an in-progress reset cycle rewriting the
  # same config files. It's no longer guarding against an addon-stop race
  # (see ensure_ssh_admin_access -- the addon doesn't stop around resets
  # anymore, so that race no longer exists), just against two passes
  # touching the same files at once. Treated as stale after 15 minutes so a
  # crashed finish_firstboot (which clears this flag on its last line) can't
  # permanently disable maintenance self-heal.
  if [ -n "$(find /config/.reset_cycle_active -mmin -15 2>/dev/null)" ]; then
    echo "Reset cycle still in progress -- skipping maintenance checks this pass."
    exit 0
  fi
  echo "Already initialized. Running maintenance checks..."
  record_boot_event
  check_boot_storm
  check_config_integrity
  if [ "$CONFIG_RESTORED" = "1" ]; then
    echo "Configuration restored from snapshot -- restarting HA to load it."
    sup_curl /core/restart -s -X POST >/dev/null
    exit 0
  fi
  ensure_resilient_dns
  ensure_yaml_dashboards
  if [ $? -eq 1 ]; then
    echo "YAML dashboard config changed — restarting HA to load it."
    restart_core_planned
    exit 0
  fi
  ensure_control_dashboard
  if [ $? -eq 1 ]; then
    echo "Control dashboard config changed — restarting HA to load it."
    restart_core_planned
    exit 0
  fi
  # v48a: deliberately outside the SSH-addon gate below -- clearing the
  # http/deprecated_yaml repair is a plain file edit that must not depend on
  # the Advanced SSH addon being reachable.
  ensure_http_yaml_migrated
  if [ "$(remote_provider)" = "cloudflare" ]; then
    ensure_cloudflare_proxy
    CF_PROXY_RC=$?
    if [ "$CF_PROXY_RC" = "1" ]; then
      echo "Cloudflare trusted-proxy config changed — restarting HA to load it."
      restart_core_planned
      exit 0
    fi
  fi
  if [ -f /config/.ssh/id_rsa ]; then
    ensure_ssh_admin_access
    # Normally already up well before this point (boot: auto), so this returns
    # on its first probe -- it's only a real wait the first time
    # ensure_ssh_admin_access has to change anything (e.g. an existing device's
    # first boot after adopting this).
    wait_for_ssh_addon
    apply_discard_fix
    apply_usb_host_mode_fix
    apply_eth_100m_fix
    check_and_apply_updates
    ensure_reset_watcher
    ensure_config_integrity_watcher
    ensure_reset_dashboard
    ensure_remote_qr
    ensure_register_control_dashboard
    ensure_responses_card
    ensure_zones_card_upgrade
    ensure_zone_bypass_card
    ensure_comfort_alarm_template
    ensure_smtp_credential
    ensure_email_secrets
    retry_pending_registration

    if [ "$(remote_provider)" = "cloudflare" ]; then
      CF_INSTANCE=$(tr -d '\r\n' < /config/.cytech_cf_instance 2>/dev/null)
      CF_HOSTNAME=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
      if [ -n "$CF_INSTANCE" ] && \
         printf '%s\n' $KNOWN_BAKED_CF_INSTANCE_IDS | grep -Fqx "$CF_INSTANCE"; then
        echo "FAKE-PROVISIONED (baked Cloudflare identity): instance ${CF_INSTANCE} is the captured image's identity, not this unit's own."
        fake_repair_cf_identity
      else
        python3 /config/cytech_cloudflare.py ensure --maintenance
        CF_RC=$?
        CF_HOSTNAME=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
        if [ "$CF_RC" = "0" ] && [ -n "$CF_HOSTNAME" ]; then
          set_remote_access_url "https://${CF_HOSTNAME}"
          ensure_remote_qr
          STORED_EXTERNAL=$(python3 -c \
            "import json; d=json.load(open('/config/.storage/core.config')); \
             print(d.get('data',{}).get('external_url','').replace('https://','').rstrip('/'))" 2>/dev/null)
          echo "Cloudflare hostname: ${CF_HOSTNAME}, stored external_url: ${STORED_EXTERNAL}"
          if [ "$CF_HOSTNAME" != "$STORED_EXTERNAL" ]; then
            echo "URL mismatch: stored=${STORED_EXTERNAL} actual=${CF_HOSTNAME}. Accepting and repairing..."
            launch_maintenance_repair "$CF_HOSTNAME"
            exit 0
          else
            echo "URL OK: ${CF_HOSTNAME}"
          fi
        elif [ "$CF_RC" = "3" ]; then
          echo "FAKE-PROVISIONED: .zero_touch_completed is present but this unit has no Cloudflare identity."
          fake_repair_cf_identity
        elif [ "$CF_RC" = "4" ]; then
          echo "Cloudflare enrollment URL/key missing from .cytech_secrets -- skipping remote-access check this pass."
        else
          echo "Cloudflare provisioning not ready yet (rc=${CF_RC}) -- will retry next pass."
        fi
      fi
    else
    TS_STATE=$(tailscale_backend_state)

    # v54: fake-provisioned raw-capture repair. An SD image captured from a
    # provisioned master WITHOUT reset.sh bakes in .zero_touch_completed plus
    # the master's tailscaled.state, device_id, SSH key and QR. Every clone
    # then takes this maintenance branch forever and never joins the tailnet;
    # the old heal here acted only on exactly NeedsLogin/Running and silently
    # no-opped on any other state, and no owner action (restart, reboot,
    # update) can escape a maintenance pass. So when Tailscale cannot reach
    # Running even after we start the addon and give it up to 2 minutes (this
    # also rides out an HA OS update recreating the addon container), the
    # completion flag is provably false: clear it and the baked identity
    # artifacts, then fall through into the fresh-provisioning path below IN
    # THIS PASS. That path sees no Running identity, wipes tailscaled.state
    # and registers a new node; finish_firstboot then rewrites device_id.txt,
    # external_url and the QR. Zero owner steps beyond the update itself --
    # the update's own Core restart is what re-runs this script.
    if [ "$TS_STATE" != "Running" ]; then
      echo "Tailscale not Running (state: ${TS_STATE:-unreachable}) — starting the addon and re-probing..."
      for PROBE in 1 2 3 4 5 6 7 8; do
        start_tailscale_addon
        sleep 15
        TS_STATE=$(tailscale_backend_state)
        [ "$TS_STATE" = "Running" ] && break
      done
    fi

    if [ "$TS_STATE" = "Running" ]; then
      STORED_ID=$(cat /config/device_id.txt 2>/dev/null)

      # One status read feeds both checks below: v57 needs .Self.ID and the
      # URL check needs .Self.DNSName -- same ssh round-trip either way.
      TS_STATUS_JSON=$(ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@a0d7b954-ssh \
        "docker exec app_a0d7b954_tailscale /opt/tailscale status --json 2>/dev/null" \
        2>/dev/null)
      SELF_NODE_ID=$(printf '%s' "$TS_STATUS_JSON" | jq -r '.Self.ID // empty' 2>/dev/null)

      # v57: raw-capture repair for a baked identity that still WORKS. The
      # v54 branch below only fires when Tailscale cannot reach Running. An
      # image captured from a provisioned master WITHOUT reset.sh carries the
      # master's tailscaled.state; if that machine key still authenticates,
      # the clone reaches Running and silently shares the master's tailnet
      # node, so v54 never sees it. Live proof 2026-10-23: 260801 bakes node
      # ncW1AjYbye11CNTRL (created 2026-08-01T03:01:33Z); the bench and
      # customer Jay's unit both reported device_id cytech-9 / Self.ID
      # ncW1AjYbye11CNTRL, and the Funnel endpoint flipped between them.
      # A node ID in KNOWN_BAKED_TAILSCALE_IDS belongs to the captured image,
      # never to a unit that provisioned itself, so seeing it proves the
      # completion flag is false. Repair exactly like v54, then fall through
      # into fresh provisioning IN THIS PASS. Any other node ID (including an
      # unreadable status -> empty) keeps the existing URL check unchanged.
      if [ -n "$SELF_NODE_ID" ] && \
         printf '%s\n' $KNOWN_BAKED_TAILSCALE_IDS | grep -Fqx "$SELF_NODE_ID"; then
        echo "FAKE-PROVISIONED (live baked identity): Tailscale node ${SELF_NODE_ID} is the captured image's identity, not this unit's own."
        echo "Clearing the false completion flag and the baked identity, then re-provisioning in this pass."
        rm -f /config/.zero_touch_completed /config/.dev_reset_mode
        rm -f /config/.ssh/id_rsa /config/.ssh/id_rsa.pub
        rm -f /config/www/remote_access_qr.png
        echo "Initializing Secure Link..." > /config/device_id.txt
        touch /config/.force_fresh_identity
        REPROVISIONING=1
      else
        # Compare full Tailscale DNSName against stored external_url.
        # Catches hostname changes AND tailnet domain changes (e.g. user switches to personal Tailscale).
        CURRENT_FULL_DNS=$(printf '%s' "$TS_STATUS_JSON" | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\.$//')
        STORED_EXTERNAL=$(python3 -c \
          "import json; d=json.load(open('/config/.storage/core.config')); \
           print(d['data'].get('external_url','').replace('https://',''))" 2>/dev/null)
        echo "Tailscale DNSName: ${CURRENT_FULL_DNS}, stored external_url: ${STORED_EXTERNAL}"

        if [ -n "$CURRENT_FULL_DNS" ] && [ "$CURRENT_FULL_DNS" != "$STORED_EXTERNAL" ]; then
          echo "URL mismatch: stored=${STORED_EXTERNAL} actual=${CURRENT_FULL_DNS}. Accepting and repairing..."
          launch_maintenance_repair "$CURRENT_FULL_DNS"
          exit 0
        else
          echo "URL OK: ${CURRENT_FULL_DNS}"
          if [ -n "$CURRENT_FULL_DNS" ]; then
            set_remote_access_url "https://${CURRENT_FULL_DNS}"
            ensure_remote_qr
          fi
        fi
      fi

    else
      echo "FAKE-PROVISIONED: .zero_touch_completed is present but Tailscale never reached Running (state: ${TS_STATE:-unreachable})."
      echo "Clearing the false completion flag and the baked identity, then re-provisioning in this pass."
      rm -f /config/.zero_touch_completed /config/.dev_reset_mode
      rm -f /config/.ssh/id_rsa /config/.ssh/id_rsa.pub
      rm -f /config/www/remote_access_qr.png
      echo "Initializing Secure Link..." > /config/device_id.txt
      touch /config/.force_fresh_identity
      REPROVISIONING=1
    fi
    fi
  fi
  if [ "${REPROVISIONING:-0}" = "1" ]; then
    echo "Falling through to fresh provisioning."
  else
    # Retry point for an enrollment/install that did not finish on the
    # provisioning boot (offline, store hiccup). No-op unless this unit opted
    # in: the owner's Enable marker, or a test-only key/token.
    ensure_ai_assistant
    remove_scratch_images
    exit 0
  fi
fi

# Fresh device -- run the flash canary before anything else touches disk.
# A card that fails this shouldn't be provisioned or shipped at all.
if ! run_flash_canary; then
  echo "ABORTING PROVISIONING: flash canary failed. This card should not be used for a customer device."
  exit 1
fi

ensure_resilient_dns
ensure_yaml_dashboards
ensure_control_dashboard

# 2. Smartly grab the MAC address from the physical port
if [ -f /sys/class/net/end0/address ]; then
  MAC_RAW=$(cat /sys/class/net/end0/address)
elif [ -f /sys/class/net/eth0/address ]; then
  MAC_RAW=$(cat /sys/class/net/eth0/address)
else
  MAC_RAW=$(ip link show | grep ether | awk '{print $2}' | head -n 1)
fi

# 6. Generate a brand new, unique SSH key
mkdir -p /config/.ssh
ssh-keygen -t rsa -b 4096 -f /config/.ssh/id_rsa -N "" -q
chmod 600 /config/.ssh/id_rsa

# 7. Set up the addon: persistent per-device password + this fresh key,
# boot: auto, watchdog on -- see ensure_ssh_admin_access.
ensure_ssh_admin_access

# Wait for the addon to actually be up before relying on SSH into it. Every
# host-level step below tunnels through it, so a false-positive readiness
# signal here silently no-ops the whole rest of provisioning -- Tailscale
# included. See wait_for_ssh_addon.
wait_for_ssh_addon

# Apply DISCARD fix now that SSH addon is running
apply_discard_fix
apply_usb_host_mode_fix
apply_eth_100m_fix

# 8. Tailscale — dev mode / an already-registered identity reuses state; only
# a genuinely fresh device (no existing registration) wipes and re-registers.
#
# The second condition (an existing Running identity found with no
# .dev_reset_mode flag) covers a provisioning run that gets interrupted by an
# HA Core restart AFTER Tailscale successfully registered but BEFORE
# .zero_touch_completed was written -- e.g. an "Update Now" config update
# landing mid-provisioning fires `core/restart` in cytech_update.sh, which
# kills this script and re-triggers it from scratch on the next start. Without
# this check the retried run has no memory of the identity the interrupted
# run already obtained, and blindly wipes+re-registers, burning a Tailscale
# node + Let's Encrypt cert and orphaning the QR/link already shown to the
# user. Root-caused 2026-07-16 on a unit that churned cytech-34 -> cytech-36
# this way. A genuinely fresh clone from the golden image has no Running
# Tailscale state at this point (reset.sh wipes it at capture time), so this
# doesn't affect normal first-ever-boot provisioning.
# v57: the fake-provisioned repairs above clear .zero_touch_completed and
# fall through to here while the baked Tailscale identity may STILL be
# Running. The reuse branch below reads any Running identity as an
# interrupted prior run and keeps it -- which would undo the repair and loop
# (repair -> reuse -> complete -> repair; live bench proof 2026-10-23). The
# flag forces the production wipe regardless of what Tailscale reports. It
# survives an interrupted pass so a retry still wipes, and is removed only
# once a hostname has actually been obtained.
FORCE_FRESH_IDENTITY=0
if [ -f /config/.force_fresh_identity ]; then
  FORCE_FRESH_IDENTITY=1
  echo "Forcing a fresh remote-access identity (fake-provisioned repair flag present)."
fi

if [ "$(remote_provider)" = "cloudflare" ]; then
  if [ -f /config/.dev_reset_mode ]; then
    rm -f /config/.dev_reset_mode
    echo "Dev reset mode: reusing existing Cloudflare Tunnel identity."
  fi
  CF_FORCE_NEW=0
  CF_CURRENT_INSTANCE=$(tr -d '\r\n' < /config/.cytech_cf_instance 2>/dev/null)
  if [ "$FORCE_FRESH_IDENTITY" = "1" ] && [ -n "$CF_CURRENT_INSTANCE" ] && \
     printf '%s\n' $KNOWN_BAKED_CF_INSTANCE_IDS | grep -Fqx "$CF_CURRENT_INSTANCE"; then
    CF_FORCE_NEW=1
  fi
  echo "Provisioning Cloudflare Tunnel identity..."
  if [ "$CF_FORCE_NEW" = "1" ]; then
    python3 /config/cytech_cloudflare.py ensure --allow-new --force-new-instance
    CF_RC=$?
  else
    python3 /config/cytech_cloudflare.py ensure --allow-new
    CF_RC=$?
  fi
  if [ "$CF_RC" = "0" ]; then
    ACTUAL_FULL_DNS=$(tr -d '\r\n' < /config/.cytech_cf_hostname 2>/dev/null)
    ACTUAL_HOSTNAME=$(printf '%s' "$ACTUAL_FULL_DNS" | cut -d. -f1)
  else
    echo "Cloudflare provisioning did not complete (rc=${CF_RC})."
    ACTUAL_FULL_DNS=""
    ACTUAL_HOSTNAME=""
  fi
else
EXISTING_FULL_DNS=$(ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
  "docker exec app_a0d7b954_tailscale /opt/tailscale status --json 2>/dev/null" \
  | jq -r 'select(.BackendState=="Running") | .Self.DNSName // empty' | sed 's/\.$//')

if [ "$FORCE_FRESH_IDENTITY" = "1" ]; then
  EXISTING_FULL_DNS=""
fi

if [ -f /config/.dev_reset_mode ] || [ -n "$EXISTING_FULL_DNS" ]; then
  if [ -f /config/.dev_reset_mode ]; then
    rm -f /config/.dev_reset_mode
    echo "Dev reset mode: reusing existing Tailscale identity (TLS cert preserved)."
  else
    echo "Found an already-registered Tailscale identity (${EXISTING_FULL_DNS}) and no dev-reset flag — reusing it instead of wiping (likely an interrupted prior provisioning run)."
  fi
  # Ensure addon is running (dev_reset.sh does not stop it; an interrupted
  # run may have left it in any state)
  sup_curl /addons/a0d7b954_tailscale/start -s -X POST 2>/dev/null || true
  sleep 15
  ACTUAL_FULL_DNS=$(ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "docker exec app_a0d7b954_tailscale /opt/tailscale status --json" \
    | jq -r '.Self.DNSName // empty' | sed 's/\.$//')
  ACTUAL_HOSTNAME=$(echo "$ACTUAL_FULL_DNS" | cut -d. -f1)
else
  # Production path: no existing identity to reuse — wipe state so each
  # cloned SD card gets a unique node identity.
  echo "Clearing Tailscale state for fresh node identity..."
  sup_curl /addons/a0d7b954_tailscale/stop -s -X POST
  sleep 8
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "docker run --rm --entrypoint sh \
      -v /mnt/data/supervisor/apps/data/a0d7b954_tailscale:/tsdata \
      \$(docker inspect homeassistant --format '{{.Config.Image}}') \
      -c 'rm -f /tsdata/tailscaled.state && rm -rf /tsdata/state && echo cleared'"
  sup_curl /addons/a0d7b954_tailscale/start -s -X POST
  sleep 20

  echo "Authenticating Tailscale with fresh identity..."
  { set +x; } 2>/dev/null
  AUTH_KEY=$(get_auth_key)
  ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "docker exec app_a0d7b954_tailscale /opt/tailscale up --authkey='${AUTH_KEY}' --accept-routes=true --hostname=cytech"
  set -x

  # Wait for share-homeassistant s6 service to re-establish Funnel (~90s)
  sleep 90
  ACTUAL_FULL_DNS=$(ssh -i /config/.ssh/id_rsa -o StrictHostKeyChecking=no root@a0d7b954-ssh \
    "docker exec app_a0d7b954_tailscale /opt/tailscale status --json" \
    | jq -r '.Self.DNSName // empty' | sed 's/\.$//')
  ACTUAL_HOSTNAME=$(echo "$ACTUAL_FULL_DNS" | cut -d. -f1)
fi

fi

# 9. THE SAFETY CHECK: Did the selected provider assign a hostname?
if [ -n "$ACTUAL_HOSTNAME" ]; then
    rm -f /config/.force_fresh_identity
    echo "SUCCESS: Remote access connected as ${ACTUAL_FULL_DNS}."
    echo "$ACTUAL_HOSTNAME" > /config/device_id.txt
    DEVICE_ID="$ACTUAL_HOSTNAME"
    set_remote_access_url "https://${ACTUAL_FULL_DNS}"

    # Mark complete NOW so the homeassistant_start automation doesn't re-trigger
    # this script when HA restarts in the finish step below.
    touch /config/.zero_touch_completed

    # Cloudflare Tunnel connects from the add-on subnet, so HA must trust that
    # proxy before finish_firstboot restarts Core. Tailscale Funnel connects
    # over loopback and needs no change here.
    if [ "$(remote_provider)" = "cloudflare" ]; then
      ensure_cloudflare_proxy
    fi

    # Generate QR code from the full remote-access URL.
    mkdir -p /config/www
    generate_remote_qr "https://${ACTUAL_FULL_DNS}" || true

    # Zero-touch AI Assistant install/enrollment, before finish_firstboot
    # stops Core. No-op unless this unit opted in: the owner's Enable marker,
    # or a test-only key/token.
    ensure_ai_assistant

    launch_finish_firstboot
else
    if [ "$(remote_provider)" = "cloudflare" ]; then
      echo "ERROR: Cloudflare provisioning failed! Leaving SSH open for debugging."
    else
      echo "ERROR: Tailscale failed to connect! Leaving SSH open for debugging."
    fi
fi
