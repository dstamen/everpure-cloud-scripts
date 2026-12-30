#!/usr/bin/env bash
# Checks or applies the iSCSI and multipath best practices for Everpure Cloud Dedicated on
# Linux, and connects the host to its iSCSI targets.
#
# Usage: sudo ./initialize-iscsi-linux.sh [mode] [options] [target_ip ...]
#
# Modes:
#   --check            Shows each setting next to the recommended value. Changes nothing. The
#                      default. With target IPs, also tests each one and counts its sessions.
#   --best-practices   Installs the packages, starts the services and fixes what differs.
#   --targets          Opens the missing iSCSI sessions to each target IP, now and at boot.
#
# Options:
#   --sessions N       iSCSI sessions per target IP. Default 2. The best number depends on the
#                      workload.
#   --dry-run          Shows what --best-practices or --targets would do.
#   --allow-rename     Lets --best-practices rename Everpure disks from mpathX to their WWID.
#
# Example for a new host:
#   sudo ./initialize-iscsi-linux.sh --best-practices
#   On the array, create a host with the IQN it prints and connect a volume to it.
#   sudo ./initialize-iscsi-linux.sh --targets 10.0.1.10 10.0.1.11
#
# All modes are safe to run again. The script never logs in to the array and never formats or
# mounts a disk. The array refuses the login until the host exists with a volume connected.
# Needs systemd and kernel 4.18 or later (Debian/Ubuntu, RHEL and Amazon Linux families).
#
# Settings:
#   https://support.everpuredata.com/r/everpure-cloud-dedicated-azure/linux-host-setup-and-management-for-iscsi
#   https://support.everpuredata.com/r/linux/linux-recommended-settings (detect_prio)
set -euo pipefail

multipath_file=/etc/multipath/conf.d/99-pure-storage.conf
udev_file=/etc/udev/rules.d/99-pure-storage.rules
iscsid_file=/etc/iscsi/iscsid.conf

# A file of its own, so an existing /etc/multipath.conf stays as it is.
multipath_conf='# Recommended settings for Everpure Cloud Dedicated.
defaults {
    polling_interval 10
    find_multipaths yes
}
devices {
    device {
        vendor "PURE"
        product "FlashArray"
        path_selector "queue-length 0"
        path_grouping_policy group_by_prio
        path_checker tur
        hardware_handler "1 alua"
        prio alua
        detect_prio no
        failback immediate
        no_path_retry queue
        user_friendly_names no
    }
}'

# shellcheck disable=SC2016
udev_rules='# Recommended settings for Everpure Cloud Dedicated.
ACTION=="add|change", KERNEL=="sd*[!0-9]", SUBSYSTEM=="block", ENV{ID_VENDOR}=="PURE", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="dm-[0-9]*", SUBSYSTEM=="block", ENV{DM_NAME}=="3624a937*", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="sd*[!0-9]", SUBSYSTEM=="block", ENV{ID_VENDOR}=="PURE", ATTR{queue/add_random}="0"
ACTION=="add|change", KERNEL=="dm-[0-9]*", SUBSYSTEM=="block", ENV{DM_NAME}=="3624a937*", ATTR{queue/add_random}="0"
ACTION=="add|change", KERNEL=="sd*[!0-9]", SUBSYSTEM=="block", ENV{ID_VENDOR}=="PURE", ATTR{queue/rq_affinity}="2"
ACTION=="add|change", KERNEL=="dm-[0-9]*", SUBSYSTEM=="block", ENV{DM_NAME}=="3624a937*", ATTR{queue/rq_affinity}="2"
ACTION=="add|change", KERNEL=="sd*[!0-9]", SUBSYSTEM=="block", ENV{ID_VENDOR}=="PURE", ATTR{device/timeout}="300"'

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p;}' "$0"; exit "$1"; }

mode=check sessions=2 dry_run=false allow_rename=false targets=()
while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode=check ;;
    --best-practices) mode=best-practices ;;
    --targets) mode=targets ;;
    --sessions) sessions="${2:-}"; shift ;;
    --dry-run) dry_run=true ;;
    --allow-rename) allow_rename=true ;;
    -h|--help) usage 0 ;;
    *) [[ "$1" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echo "Unknown option or address: $1" >&2; usage 1 >&2; }
       targets+=("$1") ;;
  esac
  shift || die '--sessions needs a number.'
done
[[ "$sessions" =~ ^([1-9]|[1-2][0-9]|3[0-2])$ ]] || die '--sessions must be a number from 1 to 32.'
if [ "$mode" = targets ] && [ ${#targets[@]} -eq 0 ]; then die '--targets needs at least one target IP.'; fi
[ "$(id -u)" -eq 0 ] || die 'Run this script as root.'
[ -d /run/systemd/system ] || die 'This script needs systemd.'
[ "$(printf '%s\n' 4.18 "$(uname -r)" | sort -V | head -n1)" = 4.18 ] || die 'This script needs kernel 4.18 or later.'

if command -v apt-get >/dev/null; then packages=(open-iscsi multipath-tools) login_service=open-iscsi
elif command -v dnf >/dev/null || command -v yum >/dev/null; then packages=(iscsi-initiator-utils device-mapper-multipath) login_service=iscsi
else die 'Unsupported distribution: apt-get, dnf or yum is needed.'; fi

installed() { command -v iscsiadm >/dev/null && command -v multipathd >/dev/null; }
service_state() { echo "$(systemctl is-active "$1" 2>/dev/null || true), $(systemctl is-enabled "$1" 2>/dev/null || true)"; }
# RHEL reports iscsi as "indirect": iscsi-starter is the unit that starts it at boot.
boot_state() {
  local state; state=$(systemctl is-enabled "$1" 2>/dev/null || true)
  if [ "$state" = indirect ]; then state=$(systemctl is-enabled "$1-starter" 2>/dev/null || true); fi
  echo "$state"
}
answers() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/3260" 2>/dev/null; }
session_count() { { iscsiadm -m session 2>/dev/null || true; } | awk -v p="$1:3260," 'index($3, p) == 1 { n++ } END { print n + 0 }'; }
host_iqn() { sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi 2>/dev/null; }

# Value of a setting in the configuration multipathd is using: defaults, or the PURE FlashArray device
multipath_value() {
  awk -v section="$1" -v key="$2" '
    /^[a-z_]+ *\{/ { top = $1 }
    /^[ \t]+device \{/ { vendor = product = found = "" }
    { name = $1; value = $0; sub(/^[ \t]*[^ \t]+[ \t]+/, "", value); gsub(/"/, "", value); sub(/[ \t]+$/, "", value) }
    top == "defaults" && section == "defaults" && name == key { result = value }
    top == "devices" && name == "vendor" { vendor = value }
    top == "devices" && name == "product" { product = value }
    top == "devices" && name == key { found = value }
    top == "devices" && /^[ \t]+\}/ && section == "device" && vendor == "PURE" && product == "FlashArray" && found != "" { result = found }
    END { print result }' <<<"$multipath_running"
}

# Everpure paths whose live queue settings differ from the udev rules
wrong_disks() {
  local d n=0
  for d in /sys/block/sd*; do
    grep -qs '^PURE' "$d/device/vendor" || continue
    [[ "$(cat "$d/queue/scheduler")" == *'[none]'* || "$(cat "$d/queue/scheduler")" == none ]] &&
      [ "$(cat "$d/queue/rq_affinity")" = 2 ] && [ "$(cat "$d/device/timeout")" = 300 ] &&
      [ "$(cat "$d/queue/add_random" 2>/dev/null || echo 0)" = 0 ] || n=$((n + 1))
  done
  echo "$n"
}

# Everpure multipath disks that use a friendly name such as mpatha
friendly_names() {
  local d
  for d in /sys/block/dm-*; do
    grep -qs '^mpath-3624a937' "$d/dm/uuid" || continue
    grep -q '^3624a937' "$d/dm/name" || cat "$d/dm/name"
  done
}

bad=0 total=0 failed=()
row() { # name, current value, recommended value, [ok|bad]
  local ok=${4:-bad}
  if [ $# -lt 4 ] && [ "$2" = "$3" ]; then ok=ok; fi
  total=$((total + 1))
  if [ "$ok" = ok ]; then ok=OK; else ok=DIFFERS; bad=$((bad + 1)); failed+=("$1"); fi
  printf '%-8s %-32s %-24s %s\n' "$ok" "$1" "${2:--}" "$3"
}

show_settings() {
  bad=0 total=0 failed=()
  printf '%-8s %-32s %-24s %s\n' RESULT SETTING CURRENT RECOMMENDED
  if ! installed; then row Packages 'not installed' "${packages[*]}"; return; fi
  row Packages installed installed
  row 'iscsid service' "$(service_state iscsid)" 'active, enabled'
  row "$login_service service at boot" "$(boot_state "$login_service")" enabled
  row 'multipathd service' "$(service_state multipathd)" 'active, enabled'
  row 'iSCSI login at boot' "$(sed -n 's/^node\.startup *= *//p' "$iscsid_file" | tail -n1)" automatic
  multipath_running=$(multipathd show config 2>/dev/null || true)
  row 'multipath polling_interval' "$(multipath_value defaults polling_interval)" 10
  local fm; fm=$(multipath_value defaults find_multipaths)
  if [ "$fm" = on ]; then fm=yes; fi
  row 'multipath find_multipaths' "$fm" yes
  local key value
  while read -r key value; do
    row "PURE $key" "$(multipath_value device "$key")" "$value"
  done <<'EOF'
path_selector queue-length 0
path_grouping_policy group_by_prio
path_checker tur
hardware_handler 1 alua
prio alua
detect_prio no
failback immediate
no_path_retry queue
user_friendly_names no
EOF
  local rules=missing
  if [ -f "$udev_file" ]; then
    if [ "$(cat "$udev_file")" = "$udev_rules" ]; then rules='up to date'; else rules=different; fi
  fi
  row 'udev rules' "$rules" 'up to date'
  row 'PURE paths with wrong settings' "$(wrong_disks)" 0
}

if [ "$mode" = check ]; then
  show_settings
  for ip in ${targets[@]+"${targets[@]}"}; do
    if answers "$ip"; then row "$ip answers on port 3260" yes yes; else row "$ip answers on port 3260" no yes; fi
    if installed; then
      count=$(session_count "$ip")
      if [ "$count" -ge "$sessions" ]; then row "Sessions to $ip" "$count" "$sessions" ok; else row "Sessions to $ip" "$count" "$sessions"; fi
    fi
  done
  echo
  if [ "$bad" -eq 0 ]; then echo "All $total checks match the recommendation."
  else echo "$bad of $total checks do not match the recommendation."; fi
  exit 0
fi

if [ "$mode" = best-practices ]; then
  show_settings
  echo
  if [ "$bad" -eq 0 ]; then echo 'Nothing to change.'; echo "Host IQN: $(host_iqn). On the array, create a host with this IQN and connect a volume, then run --targets."; exit 0; fi
  names=$(friendly_names | xargs)
  if [ -n "$names" ] && ! $allow_rename; then
    die "Everpure disks use friendly names ($names). The recommended settings rename them to their WWID, which breaks /etc/fstab entries that use /dev/mapper/mpathX. Update those first, then add --allow-rename. Nothing was changed."
  fi
  if $dry_run; then echo "Dry run: would fix ${failed[*]/%/,}" | sed 's/,$/./'; exit 0; fi

  if ! installed; then
    echo "Installing ${packages[*]}..."
    if command -v apt-get >/dev/null; then
      apt-get update -q
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${packages[@]}"
    elif command -v dnf >/dev/null; then dnf install -y -q "${packages[@]}"
    else yum install -y -q "${packages[@]}"; fi
  fi

  if grep -q '^node\.startup' "$iscsid_file"; then sed -i 's/^node\.startup.*/node.startup = automatic/' "$iscsid_file"
  else echo 'node.startup = automatic' >>"$iscsid_file"; fi

  # RHEL only starts multipathd when /etc/multipath.conf exists.
  if [ ! -e /etc/multipath.conf ]; then echo "# Everpure settings are in $multipath_file" >/etc/multipath.conf; fi
  mkdir -p "$(dirname "$multipath_file")"
  echo "$multipath_conf" >"$multipath_file"
  echo "$udev_rules" >"$udev_file"

  systemctl enable -q "$login_service"
  systemctl enable -q --now iscsid multipathd
  systemctl reload multipathd
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=block --action=change
  udevadm settle
  sleep 2

  show_settings
  echo
  if [ "$bad" -ne 0 ]; then
    die "$bad settings still differ. Look for a PURE device section or an older setting in /etc/multipath.conf that overrides $multipath_file."
  fi
  echo 'All settings match the recommendation. No restart is needed.'
  echo "Host IQN: $(host_iqn). On the array, create a host with this IQN and connect a volume, then run --targets."
  exit 0
fi

# Targets
installed && systemctl is-active -q multipathd && systemctl is-active -q iscsid ||
  die 'iSCSI or multipath is not ready. Run --best-practices first.'
show_settings >/dev/null
if [ "$bad" -ne 0 ]; then echo "WARNING: $bad settings do not match the recommendation. Run --check to see them." >&2; fi
for ip in "${targets[@]}"; do
  answers "$ip" || die "No answer on port 3260 from $ip. No sessions were opened."
done

for ip in "${targets[@]}"; do
  count=$(session_count "$ip")
  if [ "$count" -ge "$sessions" ]; then echo "OK      $ip already has $count sessions."; continue; fi
  if $dry_run; then echo "Dry run: would open $((sessions - count)) sessions to $ip."; continue; fi

  # Discovery reports every portal of the array. Keep only the addresses that were asked for.
  iqn=$(iscsiadm -m discovery -t sendtargets -p "$ip:3260" -o nonpersistent |
    awk -v p="$ip:3260," 'index($1, p) == 1 && $2 ~ /^iqn\.2010-06\.com\.purestorage:flasharray/ { print $2 }' | sort -u)
  if [ -z "$iqn" ] || [ "$(wc -l <<<"$iqn")" -ne 1 ]; then die "Expected one Everpure target at $ip, found: ${iqn:-none}."; fi

  node=(iscsiadm -m node -T "$iqn" -p "$ip:3260")
  new=false
  if ! "${node[@]}" >/dev/null 2>&1; then "${node[@]}" -o new >/dev/null; new=true; fi
  # The session count is saved with the target, so all sessions also open at boot.
  "${node[@]}" -o update -n node.session.nr_sessions -v "$sessions"
  "${node[@]}" -o update -n node.startup -v automatic
  echo "Opening $((sessions - count)) sessions to $ip..."
  rc=0; "${node[@]}" --login >/dev/null || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 15 ]; then # 15 = some sessions already exist
    if $new && [ "$(session_count "$ip")" -eq 0 ]; then "${node[@]}" -o delete; fi # Do not retry it at every boot
    if [ "$rc" -eq 24 ]; then die "The array refused the login. On the array, create a host with the IQN $(host_iqn) and connect a volume, then run --targets again."; fi
    die "Login to $ip failed (iscsiadm exit code $rc)."
  fi
  count=$(session_count "$ip")
  [ "$count" -ge "$sessions" ] || die "Only $count of $sessions sessions to $ip are open."
done

if ! $dry_run; then
  iscsiadm -m session --rescan >/dev/null
  udevadm settle
  multipath -ll
fi
