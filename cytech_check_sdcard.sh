#!/bin/bash
# Storage health check (v35, reworked v61/v64). Greps the HOST kernel journal
# of the CURRENT boot for storage/I-O failure signatures on the device the
# system actually booted from. Runs on every HA start via the
# cytech_start_health_checks automation, and hourly via the v52a
# cytech_periodic_sd_check automation.
#
# v64: follow root=PARTUUID from the host kernel cmdline to the real boot
# device instead of assuming mmcblk0. On a CM4 with onboard eMMC and an SD
# card inserted, Linux does not guarantee that mmcblk0 is the boot device,
# so the old hard-coded scan could watch the wrong card. The result now also
# records "device" and "storage" (SD card or eMMC) alongside status/message.
#
# Why `ha host logs` and not journalctl: this script runs in the Core
# container and reads the host journal through the SSH addon container. That
# addon is Alpine and has no journalctl (the previous implementation hid the
# "command not found" with 2>/dev/null, so it silently reported OK on every
# unit). `ha` IS present there and proxies to the Supervisor, which reads the
# host's journald -- verified live on cytech.local 2026-11-25.
#
# Why the current boot only: customer cards are duplicated from the master
# image, so /var/log/journal on every clone carries the master's boot history.
# Scanning all retained boots would FAIL a healthy new card on old master
# errors (e.g. the 2026-05-25 fstrim erase timeout). Restart-loop detection is
# NOT duplicated here: first_boot.sh's record_boot_event/check_boot_storm owns
# it and surfaces sensor.cytech_warning, which reset.sh already clears before
# capture.
#
# If the SSH client, key, addon or `ha` CLI is unavailable the check reports
# SKIP with the reason -- never a fake OK. The pre-ship harness treats SKIP as
# a failure, because a shipped unit must be able to run this check.
OUT=/config/.cytech_sdcard_result
LOG=/config/cytech_sd.log
SSH_KEY=/config/.ssh/id_rsa
SSH_HOST=a0d7b954-ssh
STORAGE_LABEL=storage
DEVICE=

status=OK
message="no storage I/O errors found in this boot's kernel log"

ssh_run() {
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
    -o BatchMode=yes root@"$SSH_HOST" "$1" 2>/dev/null
}

write_result() {
  local s="$1" m="$2"
  python3 - "$OUT" "$s" "$m" "$STORAGE_LABEL" "$DEVICE" << 'PYEOF'
import json, sys, time
with open(sys.argv[1], "w") as f:
    json.dump({"ts": int(time.time()), "status": sys.argv[2],
               "message": sys.argv[3], "storage": sys.argv[4],
               "device": sys.argv[5]}, f)
PYEOF
  echo "storage: $s ($m)" >> "$LOG"
}

if ! command -v ssh >/dev/null 2>&1; then
  status=SKIP
  message="ssh client missing in Core container -- check skipped"
  write_result "$status" "$message"
  exit 0
fi

if [ ! -f "$SSH_KEY" ]; then
  status=SKIP
  message="SSH addon key /config/.ssh/id_rsa missing -- check skipped"
  write_result "$status" "$message"
  exit 0
fi

# The SSH addon may still be starting up on HA start; retry before giving up.
for i in 1 2 3; do
  if ssh_run true >/dev/null 2>&1; then
    break
  fi
  if [ "$i" = 3 ]; then
    status=SKIP
    message="SSH addon unavailable -- check skipped (will retry next start)"
    write_result "$status" "$message"
    exit 0
  fi
  sleep 15
done

# Resolve the storage the running system booted from. The host kernel cmdline
# holds root=PARTUUID=...; /dev/disk/by-partuuid maps that to the real
# partition (mmcblk0p3 on an SD card, mmcblk1p3 on eMMC, ...). This is the
# only reliable way to pick the boot device when both eMMC and SD are present:
# Linux mmcblkN numbering is probe-order dependent, not boot-order dependent.
ROOT_SPEC=$(ssh_run "tr ' ' '\\n' < /proc/cmdline | sed -n 's/^root=//p'")
case "$ROOT_SPEC" in
  PARTUUID=*)
    ROOT_PART=$(ssh_run "readlink -f /dev/disk/by-partuuid/${ROOT_SPEC#PARTUUID=}")
    ;;
  /dev/*)
    ROOT_PART=$ROOT_SPEC
    ;;
  *)
    ROOT_PART=
    ;;
esac
ROOT_PART=${ROOT_PART##*/}
if [ -n "$ROOT_PART" ] && [ "$(ssh_run "test -d /sys/block/$ROOT_PART && echo yes")" = "yes" ]; then
  # root= pointed at a whole disk rather than a partition (not the HAOS norm).
  DEVICE=$ROOT_PART
else
  case "$ROOT_PART" in
    *p[0-9]*) DEVICE=${ROOT_PART%p[0-9]*} ;;
    *[0-9]) DEVICE=${ROOT_PART%[0-9]*} ;;
    *) DEVICE=$ROOT_PART ;;
  esac
fi
case "$DEVICE" in
  ''|*[!a-z0-9]*)
    status=SKIP
    message="could not determine the boot storage device (root '${ROOT_PART:-unknown}') -- check skipped"
    write_result "$status" "$message"
    exit 0
    ;;
esac
if [ "$(ssh_run "test -d /sys/block/$DEVICE && echo yes")" != "yes" ]; then
  status=SKIP
  message="boot storage device $DEVICE not present in /sys/block -- check skipped"
  write_result "$status" "$message"
  exit 0
fi

STORAGE_TYPE=$(ssh_run "cat /sys/block/$DEVICE/device/type 2>/dev/null")
case "$STORAGE_TYPE" in
  MMC) STORAGE_LABEL=eMMC ;;
  SD) STORAGE_LABEL="SD card" ;;
  *) STORAGE_LABEL=storage ;;
esac

# Kernel controller name for mmc block devices: mmcblk1 -> mmc1.
case "$DEVICE" in
  mmcblk*) CTRL="mmc${DEVICE#mmcblk}" ;;
  *) CTRL="" ;;
esac

# Unscoped MMC messages cannot be attributed to a device. Only use them when
# the boot device is the only MMC device present; with both eMMC and an SD
# card inserted they could come from the non-boot card.
MMC_COUNT=$(ssh_run "ls -d /sys/block/mmcblk* 2>/dev/null | wc -l")
case "$MMC_COUNT" in ''|*[!0-9]*) MMC_COUNT=0 ;; esac

# Current boot id. `ha host logs boots` lists retained boots as
#   "0":  <id>   <- the running boot
#   "-1": <id>
# so key "0" is the only one scoped to this card's current session.
BOOT_ID=$(ssh_run 'ha host logs boots' | awk '$1 == "\"0\":" { print $2; exit }')
if [ -z "$BOOT_ID" ]; then
  status=SKIP
  message="could not read the boot list via 'ha host logs boots' -- check skipped"
  write_result "$status" "$message"
  exit 0
fi

BOOT_LOG=$(ssh_run "ha host logs -b $BOOT_ID -t kernel -n 5000")
if [ $? -ne 0 ] || [ -z "$BOOT_LOG" ]; then
  status=SKIP
  message="could not read this boot's host kernel log via 'ha host logs' -- check skipped"
  write_result "$status" "$message"
  exit 0
fi

# Card/controller signatures only, scoped to the boot device. Deliberately
# NOT a bare "mmc": mmc1 is the Pi's non-removable SDIO (WiFi/BT) bus and
# logs "Failed to initialize a non-removable card" on every boot, which is
# not a card fault. "mmc_erase" and "Card stuck being busy" are what the
# 2026-05-25 fstrim timeout looked like on the bench unit.
PATTERNS=(
  -e "I/O error, dev ${DEVICE}"
  -e "blk_update_request: I/O error, dev ${DEVICE}"
  -e "Buffer I/O error on dev ${DEVICE}"
  -e "EXT4-fs.*\\(${DEVICE}[^)]*\\).*(error|corrupt|remounting filesystem read-only)"
  -e "FAT-fs \\(${DEVICE}[^)]*\\).*(error|unable|corrupt)"
  -e "F2FS.*\\(${DEVICE}[^)]*\\).*(error|corrupt)"
)
if [ -n "$CTRL" ]; then
  PATTERNS+=(-e "${CTRL}:.*(error|timeout|timed out|busy|failed|crc)")
  PATTERNS+=(-e "${DEVICE}.*(error|timeout|crc)")
  if [ "$MMC_COUNT" -le 1 ]; then
    PATTERNS+=(-e 'mmc_erase: erase error' -e 'Card stuck being busy')
  fi
fi
HITS=$(printf '%s\n' "$BOOT_LOG" | grep -iE "${PATTERNS[@]}" | tail -5)

if [ -n "$HITS" ]; then
  status=FAIL
  message="${STORAGE_LABEL} I/O errors in this boot's kernel log (${DEVICE}): $(echo "$HITS" | tr '\n' '|' | head -c 380)"
else
  message="no ${STORAGE_LABEL} I/O errors found in this boot's kernel log (${DEVICE})"
fi

write_result "$status" "$message"
