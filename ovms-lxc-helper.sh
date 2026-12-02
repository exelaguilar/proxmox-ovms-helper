#!/usr/bin/env bash
# Personal Proxmox VE helper: creates an Ubuntu LXC and installs native OVMS.
# Standalone implementation following the Community Scripts interaction style.
set -Eeuo pipefail
# The host locale is often not generated inside the guest; use one that always
# exists so commands run through pct exec do not print setlocale warnings.
export LC_ALL=C.UTF-8

readonly HELPER_VERSION="1.6.0"
readonly OVMS_VERSION="2026.5.0"
# From 2026.5 there is one package per OS; Python support (lib/python) is in it.
readonly OVMS_ARCHIVE="ovms_ubuntu24.tar.gz"
# Official digest for this exact Ubuntu 24.04 release asset (v2026.5.0).
readonly OVMS_SHA256="7205187d4335b633061a26ba2d96963ca35b99aa3abceec0da07c759adc4f36b"
# Model for new installs. --repair and --check use the model already set in the
# container's /etc/ovms/ovms.env instead, so a changed model survives a repair.
readonly DEFAULT_MODEL_ID="OpenVINO/Qwen3-VL-4B-Instruct-int4-ov"
readonly DEFAULT_MODEL_NAME="qwen3-vl-4b"
readonly MODEL_ID_RE='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
readonly MODEL_NAME_RE='^[A-Za-z0-9._-]+$'
OVMS_MODEL_ID="$DEFAULT_MODEL_ID"
OVMS_MODEL_NAME="$DEFAULT_MODEL_NAME"
readonly OVMS_RELEASE_URL="https://github.com/openvinotoolkit/model_server/releases/download/v${OVMS_VERSION}/${OVMS_ARCHIVE}"
readonly DEFAULT_ROOTFS_GB=48
readonly MIN_ROOTFS_GB=32
readonly MIN_ROOT_STORAGE_FREE_GB=4
readonly MIN_TEMPLATE_STORAGE_FREE_GB=2
# Characters allowed in extra OVMS arguments carried into ovms.env. Keeps the
# value safe to embed in a systemd EnvironmentFile and a shell-sourced file.
readonly EXTRA_ARGS_RE='^[A-Za-z0-9_.,:/=@+ -]*$'
# OVMS arguments the helper owns; anything else in ExecStart is a local extra.
readonly MANAGED_FLAGS=" --source_model --model_repository_path --model_name --rest_port --task --pipeline_type --target_device "
# Flags refused in OVMS_EXTRA_ARGS: the managed ones plus anything that could
# load a different model or graph (and so a non-GPU device) behind the
# helper's back. Keep in sync with ovms-validate-device in the container.
readonly FORBIDDEN_EXTRA_FLAGS="${MANAGED_FLAGS}--model_path --config_path "

ACTION="install"
TARGET_CT=""
CTID=""
CT_TOUCHED=0
SNAPSHOT_NAME=""
GPU_NODE=""
OVMS_EXTRA_ARGS=""
CHECK_PROBLEMS=0

# ---------------------------------------------------------------------------
# Output and error handling
# ---------------------------------------------------------------------------

# Colors and icons in the Community Scripts style. Icon names carry an ICON_
# prefix so they never clash with settings such as GATEWAY or BRIDGE.
readonly YW=$'\033[33m' YWB=$'\033[93m' BL=$'\033[36m' RD=$'\033[01;31m'
readonly GN=$'\033[1;92m' DGN=$'\033[32m' BGN=$'\033[4;92m' BOLD=$'\033[1m' CL=$'\033[m'
readonly BFR=$'\r\033[K' TAB="  "
readonly ICON_OK="${TAB}✔️${TAB}" ICON_ERR="${TAB}✖️${TAB}" ICON_WARN="${TAB}💡${TAB}" ICON_NOTE="${TAB}🔹${TAB}"
readonly ICON_WAIT="${TAB}⏳${TAB}" ICON_ID="${TAB}🆔${TAB}" ICON_OS="${TAB}🖥️${TAB}" ICON_TYPE="${TAB}📦${TAB}"
readonly ICON_DISK="${TAB}💾${TAB}" ICON_CPU="${TAB}🧠${TAB}" ICON_RAM="${TAB}🛠️${TAB}" ICON_HOST="${TAB}🏠${TAB}"
readonly ICON_BRIDGE="${TAB}🌉${TAB}" ICON_NET="${TAB}📡${TAB}" ICON_GW="${TAB}🌐${TAB}" ICON_VLAN="${TAB}🏷️${TAB}"
readonly ICON_STORAGE="${TAB}🗄️${TAB}" ICON_GPU="${TAB}🎮${TAB}" ICON_MODEL="${TAB}🤖${TAB}" ICON_ARGS="${TAB}🧩${TAB}"
readonly ICON_GO="${TAB}🚀${TAB}" ICON_INFO="${TAB}💡${TAB}" ICON_KEY="${TAB}🔑${TAB}" ICON_SETTINGS="${TAB}⚙️${TAB}"
readonly BACKTITLE="OVMS Proxmox Helper"

# Like the Community Scripts $STD: command output goes to a log file and a
# spinner shows progress. VERBOSE=yes prints everything instead.
VERBOSE="${VERBOSE:-no}"
LOG_FILE="/tmp/ovms-helper-$(date +%Y%m%d-%H%M%S).log"
SPINNER_PID=""

header_info() {
  [[ -t 1 ]] && clear
  printf '%s' "$BL"
  cat <<'BANNER'
   ____ _    ____  ________
  / __ \ |  / /  |/  / ___/
 / / / / | / / /|_/ /\__ \
/ /_/ /| |/ / /  / /___/ /
\____/ |___/_/  /_//____/
BANNER
  printf '%s\n%sOpenVINO Model Server LXC · Personal Proxmox VE Helper v%s · Ubuntu 24.04 · Intel GPU%s\n\n' \
    "$CL" "$DGN" "$HELPER_VERSION" "$CL"
}

spinner_stop() {
  if [[ -n "$SPINNER_PID" ]]; then
    kill "$SPINNER_PID" 2>/dev/null || true
    wait "$SPINNER_PID" 2>/dev/null || true
    SPINNER_PID=""
    printf '%s' "$BFR" >&2
  fi
}

# Starts a step. msg_ok or msg_error replaces the line when the step ends.
msg_info() {
  local text="$*"
  spinner_stop
  if [[ -t 2 && "$VERBOSE" != yes ]] && (( BASH_SUBSHELL == 0 )); then
    (
      trap - ERR
      frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
      i=0
      while :; do
        printf '%s %s %s%s%s' "$BFR" "${frames:i++%10:1}" "$YW" "$text" "$CL" >&2
        sleep 0.1
      done
    ) &
    SPINNER_PID=$!
  else
    printf '%s%s%s%s\n' "$ICON_WAIT" "$YW" "$text" "$CL" >&2
  fi
}
msg_ok() { spinner_stop; printf '%s%s%s%s%s\n' "$BFR" "$ICON_OK" "$GN" "$*" "$CL"; }
msg_note() { spinner_stop; printf '%s%s\n' "$ICON_NOTE" "$*"; }
msg_warn() { spinner_stop; printf '%s%s%s%s\n' "$ICON_WARN" "$YWB" "$*" "$CL" >&2; }
msg_error() { spinner_stop; printf '%s%s%s%s%s\n' "$BFR" "$ICON_ERR" "$RD" "$*" "$CL" >&2; }
die() { msg_error "$*"; print_ct_context; exit 1; }

# Prints one "icon  Label: value" settings line.
setting_line() { printf '%s%s%s: %s%s%s\n' "$1" "$BOLD$DGN" "$2" "$BGN" "$3" "$CL"; }

# Runs a command with its output in $LOG_FILE (unless VERBOSE=yes). On
# failure the end of the log is shown, so errors are never hidden.
run_quiet() {
  local rc=0
  if [[ "$VERBOSE" == yes ]]; then
    spinner_stop
    "$@"
    return
  fi
  "$@" >>"$LOG_FILE" 2>&1 || rc=$?
  if (( rc != 0 )); then
    msg_error "'$1 ${2:-}' failed (exit ${rc}). Last lines of ${LOG_FILE}:"
    tail -n 25 "$LOG_FILE" >&2
  fi
  return "$rc"
}

# whiptail draws over the terminal, so any running spinner stops first.
whiptail() { spinner_stop; command whiptail "$@"; }

exit_script() {
  spinner_stop
  printf '%s%sUser exited script%s\n' "$ICON_ERR" "$RD" "$CL"
  exit 0
}

usage() {
  cat >&2 <<EOF
Usage: $0                  Create a new OVMS LXC (interactive)
       $0 --repair CTID    Reinstall OVMS into an existing helper LXC, keeping local OVMS arguments
       $0 --update CTID    Snapshot the LXC, then run its in-container update and GPU health check
       $0 --check CTID     Read-only report of the LXC's OVMS/GPU state (changes nothing)

Command output goes to a log in /tmp. Run with VERBOSE=yes to see it live.
EOF
  exit 2
}

# Explains what was left behind. Only the main shell prints it, so a die()
# inside a command substitution does not repeat it.
print_ct_context() {
  if [[ "$CT_TOUCHED" == 1 ]] && (( BASH_SUBSHELL == 0 )); then
    msg_error "Container ${CTID} was left in place for troubleshooting; it was not deleted."
    if [[ "$ACTION" == install ]]; then
      msg_error "If you need its console password, reset it from the host with: pct exec ${CTID} -- passwd"
    fi
    if [[ -n "$SNAPSHOT_NAME" ]]; then
      msg_error "To return to the state before this run: pct rollback ${CTID} ${SNAPSHOT_NAME}"
    fi
  fi
  return 0
}

on_error() {
  local status="$1" line="$2"
  trap - ERR
  msg_error "Stopped at line ${line} (exit ${status})."
  [[ -s "$LOG_FILE" ]] && msg_error "Full output of this run: ${LOG_FILE}"
  print_ct_context
  exit "$status"
}
trap 'on_error "$?" "$LINENO"' ERR
trap 'spinner_stop' EXIT

# ---------------------------------------------------------------------------
# Host checks
# ---------------------------------------------------------------------------

check_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run this on the Proxmox VE host as root."
}

arch_check() {
  [[ "$(dpkg --print-architecture 2>/dev/null || true)" == amd64 ]] || die "This installer requires an amd64 Proxmox host with Intel graphics."
}

pve_check() {
  local version major_minor major minor
  command -v pveversion >/dev/null 2>&1 || die "This does not look like a Proxmox VE host (pveversion not found)."
  version="$(pveversion | awk -F/ 'NR == 1 { print $2 }' | cut -d- -f1)"
  major_minor="$(cut -d. -f1-2 <<<"$version")"
  [[ "$major_minor" =~ ^([0-9]+)\.([0-9]+)$ ]] || die "Could not parse Proxmox VE version '${version:-unknown}'."
  major=$((10#${BASH_REMATCH[1]}))
  minor=$((10#${BASH_REMATCH[2]}))
  (( (major == 8 && minor >= 4) || major == 9 )) || die "Unsupported Proxmox VE version '${version:-unknown}'. This helper requires PVE 8.4 or newer in the 8.x/9.x series."
}

host_gpu_check() {
  local pci_dir vendor device class driver kernel
  local found=0
  kernel="$(uname -r | cut -d- -f1)"
  for pci_dir in /sys/bus/pci/devices/*; do
    [[ -r "$pci_dir/vendor" && -r "$pci_dir/device" && -r "$pci_dir/class" ]] || continue
    vendor="$(<"$pci_dir/vendor")"
    class="$(<"$pci_dir/class")"
    [[ "$vendor" == 0x8086 && "$class" == 0x03* ]] || continue
    device="$(<"$pci_dir/device")"
    driver=""
    if [[ -L "$pci_dir/driver" ]]; then driver="$(basename "$(readlink -f "$pci_dir/driver")")"; fi
    found=1
    msg_ok "Intel GPU ${vendor#0x}:${device#0x} (host driver: ${driver:-unbound}, kernel ${kernel})"
    if [[ "$device" == 0x7d51 ]] && dpkg --compare-versions "$kernel" lt 6.9; then
      msg_warn "Intel PCI ID 8086:7d51 may need newer host i915 support. The LXC uses the Proxmox host kernel; GPU inference will be tested before success is reported."
    fi
  done
  (( found == 1 )) || die "No Intel PCI display device was found. This helper requires an Intel GPU on the Proxmox host."
}

# Prints 0 when the given /dev/dri/renderD* node belongs to an Intel GPU.
is_intel_render_node() {
  local node="$1" vendor_file
  [[ "$node" =~ ^/dev/dri/renderD[0-9]+$ && -c "$node" ]] || return 1
  vendor_file="/sys/class/drm/$(basename "$node")/device/vendor"
  [[ -r "$vendor_file" && "$(<"$vendor_file")" == 0x8086 ]]
}

find_intel_render_node() {
  local sys_node node
  for sys_node in /sys/class/drm/renderD*; do
    [[ -e "$sys_node" ]] || continue
    node="/dev/dri/$(basename "$sys_node")"
    if is_intel_render_node "$node"; then
      printf '%s' "$node"
      return 0
    fi
  done
  return 1
}

ssh_check() {
  if [[ -n "${SSH_CLIENT:-}" ]]; then
    if ! whiptail --backtitle "$BACKTITLE" --defaultno --title "SSH SESSION DETECTED" \
      --yesno "It is safer to run this from the Proxmox web shell. Continue over SSH?" 10 68; then
      die "Cancelled from SSH session."
    fi
  fi
}

# ---------------------------------------------------------------------------
# Container helpers
# ---------------------------------------------------------------------------

available_id() {
  local candidate
  candidate="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]')"
  [[ "$candidate" =~ ^[0-9]+$ ]] || die "Could not get the next free guest ID from Proxmox."
  while [[ -e "/etc/pve/lxc/${candidate}.conf" || -e "/etc/pve/qemu-server/${candidate}.conf" ]]; do
    candidate=$((candidate + 1))
  done
  printf '%s' "$candidate"
}

validate_ctid_format() {
  [[ "$1" =~ ^[1-9][0-9]{2,8}$ ]] || die "CTID must be a number of at least 100, with no leading zero."
}

validate_new_id() {
  local candidate="$1"
  validate_ctid_format "$candidate"
  [[ ! -e "/etc/pve/lxc/${candidate}.conf" && ! -e "/etc/pve/qemu-server/${candidate}.conf" ]] || die "Guest ID ${candidate} is already in use. Nothing was changed."
}

ct_running() {
  pct status "$1" 2>/dev/null | grep -q 'status: running'
}

wait_for_ct() {
  local ct="$1"
  for _ in $(seq 1 30); do
    if pct exec "$ct" -- true >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

ct_config_value() {
  pct config "$1" | awk -F': ' -v key="$2" '$1 == key { print $2; exit }'
}

# Prints the /dev/dri/renderD* path from the CT's existing devN mapping.
ct_mapped_render_node() {
  pct config "$1" | awk -F': ' '
    $1 ~ /^dev[0-9]+$/ {
      n = split($2, parts, ",")
      for (i = 1; i <= n; i++) {
        item = parts[i]
        sub(/^path=/, "", item)
        if (item ~ /^\/dev\/dri\/renderD[0-9]+$/) { print item; exit }
      }
    }'
}

# Prints the devN key already used for a render node, or the first free devN.
render_dev_slot() {
  local config key index
  config="$(pct config "$1")"
  key="$(awk -F': ' '$1 ~ /^dev[0-9]+$/ && $2 ~ /\/dev\/dri\/renderD[0-9]+/ { print $1; exit }' <<<"$config")"
  if [[ -z "$key" ]]; then
    for index in $(seq 0 255); do
      if ! grep -q "^dev${index}: " <<<"$config"; then key="dev${index}"; break; fi
    done
  fi
  [[ -n "$key" ]] || die "No free devN slot on CT $1."
  printf '%s' "$key"
}

features_need_change() {
  local existing
  existing="$(ct_config_value "$1" features)"
  [[ ",${existing}," == *",nesting=1,"* && ",${existing}," == *",keyctl=1,"* ]] && return 1
  return 0
}

ensure_lxc_features() {
  local target_ct="$1" existing feature
  local -a features=()
  existing="$(ct_config_value "$target_ct" features)"
  if [[ -n "$existing" ]]; then
    local -a current_features=()
    IFS=',' read -r -a current_features <<<"$existing"
    for feature in "${current_features[@]}"; do
      case "$feature" in nesting=*|keyctl=*) continue ;; esac
      features+=("$feature")
    done
  fi
  features+=(nesting=1 keyctl=1)
  local IFS=,
  pct set "$target_ct" --features "${features[*]}"
}

# Collects OVMS arguments that the helper does not manage, so repair keeps
# local fixes such as --allowed_media_domains. Prefers ovms.env (v1.4.0+);
# falls back to parsing ExecStart from older hand-edited units.
detect_extra_args() {
  local ct="$1" text from_env exec_line token skip_next=0
  local -a tokens=() extras=()
  text="$(ct_env_text "$ct")" || return 1
  from_env="$(env_get OVMS_EXTRA_ARGS <<<"$text")" || return 1
  if [[ "$from_env" == set:* ]]; then
    printf '%s' "${from_env#set:}"
    return 0
  fi
  exec_line="$(pct exec "$ct" -- awk '/^ExecStart=/ { sub(/^ExecStart=/, ""); print; exit }' /etc/systemd/system/ovms.service 2>/dev/null || true)"
  [[ -n "$exec_line" ]] || return 0
  read -r -a tokens <<<"$exec_line"
  for token in "${tokens[@]:1}"; do
    if (( skip_next )); then skip_next=0; continue; fi
    if [[ "$MANAGED_FLAGS" == *" ${token} "* ]]; then skip_next=1; continue; fi
    if [[ "$token" == --*=* && "$MANAGED_FLAGS" == *" ${token%%=*} "* ]]; then continue; fi
    [[ "$token" == \$* ]] && continue
    extras+=("$token")
  done
  printf '%s' "${extras[*]}"
}

# Reads the CT's /etc/ovms/ovms.env as plain text; it is never sourced or run
# on the host side. A missing file reads as empty. Any other failure (CT not
# running, pct error) returns non-zero so callers don't mistake it for "unset".
ct_env_text() {
  pct exec "$1" -- sh -c '[ ! -e /etc/ovms/ovms.env ] || cat /etc/ovms/ovms.env' 2>/dev/null
}

# Prints "set:<value>" for KEY from env text on stdin, or nothing when KEY is
# absent. The file is read by systemd (EnvironmentFile) and sourced by Bash in
# the container's pull and health-check scripts, so only assignments both read
# the same way are accepted: optional indentation, KEY=value with no spaces
# around "=", and a value that is plain, "double-quoted" (no " $ ` \ inside),
# or 'single-quoted'. Comments (#) are skipped and the last assignment wins.
# Returns 2 when any other non-comment line mentions KEY (for example
# "export KEY=...", "KEY = value", or a Windows line ending), so a value the
# two readers would see differently is never mistaken for "unset". Also
# returns 2 when any line in the file leaves a quote open or ends in a "\"
# continuation: a value spanning lines could contain text that looks like an
# assignment, so the file is only read when every line stands on its own.
env_get() {
  awk -v k="$1" '
    # 1 if the line ends inside a quote or with an unquoted trailing backslash.
    function open_ended(s,   i, c, q, n) {
      q = ""; n = length(s)
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q == "\047") { if (c == "\047") q = ""; continue }
        if (c == "\\") { if (i == n) return 1; i++; continue }
        if (q == "\"") { if (c == "\"") q = ""; continue }
        if (c == "\"" || c == "\047") q = c
        else if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t]/)) break
      }
      return q != ""
    }
    { line = $0; sub(/^[ \t]+/, "", line); sub(/[ \t]+$/, "", line) }
    line == "" || line ~ /^#/ { next }
    open_ended(line) { bad = 1; next }
    index(line, k "=") == 1 {
      v = substr(line, length(k) + 2)
      if (v ~ /^[A-Za-z0-9_.,:\/=@+-]*$/) { f = 1; next }
      if (v ~ /^"[^"$`\\]*"$/ || v ~ /^\047[^\047]*\047$/) { v = substr(v, 2, length(v) - 2); f = 1; next }
    }
    index(line, k) > 0 { bad = 1 }
    END { if (bad) exit 2; if (f) print "set:" v }'
}

# Reads OVMS_MODEL_ID/OVMS_MODEL_NAME from the container's ovms.env so repair
# and check keep a model chosen after install. Falls back to the defaults only
# when the file is readable and both are missing or empty; returns 1 when the
# file can't be read, only one is set, or a value is not a plain repo/name.
detect_model() {
  local ct="$1" text id name
  text="$(ct_env_text "$ct")" || return 1
  id="$(env_get OVMS_MODEL_ID <<<"$text")" || return 1
  id="${id#set:}"
  name="$(env_get OVMS_MODEL_NAME <<<"$text")" || return 1
  name="${name#set:}"
  if [[ -z "$id" && -z "$name" ]]; then
    OVMS_MODEL_ID="$DEFAULT_MODEL_ID"
    OVMS_MODEL_NAME="$DEFAULT_MODEL_NAME"
    return 0
  fi
  [[ "$id" =~ $MODEL_ID_RE && "$name" =~ $MODEL_NAME_RE ]] || return 1
  OVMS_MODEL_ID="$id"
  OVMS_MODEL_NAME="$name"
}

take_snapshot() {
  local ct="$1" reason="$2" name
  name="ovms-${reason}-$(date +%Y%m%d-%H%M%S)"
  msg_info "Creating snapshot ${name} of CT ${ct}"
  if run_quiet pct snapshot "$ct" "$name" --description "Before OVMS helper ${reason} (helper v${HELPER_VERSION})"; then
    SNAPSHOT_NAME="$name"
    msg_ok "Created snapshot ${name}"
    return 0
  fi
  if whiptail --backtitle "$BACKTITLE" --defaultno --title "SNAPSHOT FAILED" \
    --yesno "Could not snapshot CT ${ct} (its storage may not support snapshots).\n\nContinue WITHOUT a rollback point? Choose No and back it up with vzdump first if unsure." 12 74; then
    msg_warn "Continuing without a snapshot."
    return 0
  fi
  die "Cancelled because no snapshot could be created. Nothing was changed."
}

# Validates an existing helper container for --repair and --update.
validate_existing_ct() {
  local candidate="$1" purpose="$2" os_info marker service
  validate_ctid_format "$candidate"
  [[ -f "/etc/pve/lxc/${candidate}.conf" ]] || die "LXC ${candidate} does not exist on this node."
  EXISTING_HOSTNAME="$(ct_config_value "$candidate" hostname)"
  [[ -n "$EXISTING_HOSTNAME" ]] || die "Could not read the hostname for LXC ${candidate}."
  GPU_NODE="$(ct_mapped_render_node "$candidate")"
  [[ -n "$GPU_NODE" ]] || die "LXC ${candidate} has no /dev/dri/renderD* mapping; refusing to modify it."
  is_intel_render_node "$GPU_NODE" || die "LXC ${candidate} maps ${GPU_NODE}, which is not an Intel render node on this host."
  ct_running "$candidate" || die "LXC ${candidate} must be running before ${purpose}."
  os_info="$(pct exec "$candidate" -- bash -c '. /etc/os-release; printf "%s:%s" "$ID" "$VERSION_ID"' 2>/dev/null || true)"
  [[ "$os_info" == ubuntu:24.04 ]] || die "Only Ubuntu 24.04 containers are supported; CT ${candidate} reports '${os_info:-unknown}'."
  if pct exec "$candidate" -- test -f /etc/ovms/proxmox-helper-managed 2>/dev/null; then marker=0; else marker=1; fi
  if pct exec "$candidate" -- test -f /etc/systemd/system/ovms.service 2>/dev/null; then service=0; else service=1; fi
  REPAIR_ADOPT=0
  if (( marker != 0 )); then
    [[ "$purpose" == repair ]] || die "CT ${candidate} has no OVMS helper ownership marker. Run --repair first."
    [[ "$EXISTING_HOSTNAME" == ovms && "$service" == 0 ]] || die "CT ${candidate} has no OVMS helper ownership marker. Refusing to modify an unrelated container."
    REPAIR_ADOPT=1
  fi
}

ct_has_cpu_fallback_scripts() {
  pct exec "$1" -- grep -qs -e 'allow-cpu-fallback' -e 'set_device CPU' /usr/local/bin/ovms-helper /usr/local/sbin/ovms-healthcheck
}

ct_marker_version() {
  pct exec "$1" -- sed -n 's/^HELPER_VERSION=//p' /etc/ovms/proxmox-helper-managed 2>/dev/null | head -n1 || true
}

# ---------------------------------------------------------------------------
# Interactive setup
# ---------------------------------------------------------------------------

active_storages() {
  local content="$1"
  pvesm status --content "$content" 2>/dev/null | awk 'NR > 1 && $3 == "active" { print $1 }'
}

storage_free_kib() {
  local storage="$1" content="$2"
  pvesm status --content "$content" 2>/dev/null | awk -v wanted="$storage" 'NR > 1 && $1 == wanted && $3 == "active" { print $6; found=1; exit } END { if (!found) exit 1 }'
}

ask_default() {
  local prompt="$1" default="$2" answer
  answer="$(whiptail --backtitle "$BACKTITLE" --title "ADVANCED SETTINGS" \
    --inputbox "$prompt" 10 72 "$default" 3>&1 1>&2 2>&3)" || die "Advanced setup cancelled."
  printf '%s' "$answer"
}

start_script() {
  local choice
  choice="$(whiptail --backtitle "$BACKTITLE" --title "OVMS LXC OPTIONS" \
    --ok-button "Select" --cancel-button "Exit Script" \
    --menu "\nChoose how to create the OpenVINO Model Server container:" 14 78 2 \
    "1" "Default Install   (8 cores, 16 GiB RAM, 48 GiB disk, DHCP on vmbr0)" \
    "2" "Advanced Install  (resources, storage, static IP/VLAN, image domains)" \
    3>&1 1>&2 2>&3)" || exit_script
  case "$choice" in
    1) MODE="default" ;;
    2) MODE="advanced" ;;
    *) exit_script ;;
  esac
  printf '%s%sUsing %s Settings%s\n' "$ICON_SETTINGS" "$BOLD$BL" "${MODE^}" "$CL"
}

# Lists the chosen settings the way Community Scripts does before creation.
echo_settings() {
  setting_line "$ICON_ID" "Container ID" "$NEW_CTID"
  setting_line "$ICON_OS" "Operating System" "Ubuntu 24.04"
  setting_line "$ICON_TYPE" "Container Type" "Unprivileged"
  setting_line "$ICON_DISK" "Disk Size" "${ROOTFS_GB} GiB on ${ROOT_STORAGE}"
  setting_line "$ICON_CPU" "CPU Cores" "$CORES"
  setting_line "$ICON_RAM" "RAM Size" "${MEMORY} MiB (+${SWAP} MiB swap)"
  setting_line "$ICON_HOST" "Hostname" "$CT_HOSTNAME"
  setting_line "$ICON_BRIDGE" "Bridge" "$BRIDGE"
  setting_line "$ICON_NET" "IPv4" "$NET_IP"
  [[ -z "$GATEWAY" ]] || setting_line "$ICON_GW" "Gateway" "$GATEWAY"
  [[ -z "$VLAN" ]] || setting_line "$ICON_VLAN" "VLAN Tag" "$VLAN"
  setting_line "$ICON_GPU" "GPU" "$GPU_NODE"
  setting_line "$ICON_MODEL" "Model" "${OVMS_MODEL_ID} (served as ${OVMS_MODEL_NAME})"
  [[ -z "$OVMS_EXTRA_ARGS" ]] || setting_line "$ICON_ARGS" "Extra OVMS Arguments" "$OVMS_EXTRA_ARGS"
}

choose_storage() {
  local label="$1" content="$2" preferred="$3" minimum_free_gib="$4"
  local choices selected item free_kib free_gib minimum_free_kib
  local -a menu=()
  local -a usable=()
  choices="$(active_storages "$content")"
  [[ -n "$choices" ]] || die "No active Proxmox storage supports content type '$content'."
  minimum_free_kib=$((minimum_free_gib * 1024 * 1024))
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    free_kib="$(storage_free_kib "$item" "$content" || true)"
    [[ "$free_kib" =~ ^[0-9]+$ ]] || continue
    (( free_kib >= minimum_free_kib )) || continue
    free_gib=$((free_kib / 1024 / 1024))
    usable+=("$item")
    menu+=("$item" "Free: ${free_gib} GiB")
  done <<<"$choices"
  (( ${#usable[@]} > 0 )) || die "No active '$content' storage has at least ${minimum_free_gib} GiB free. Check pvesm status before retrying."
  if printf '%s\n' "${usable[@]}" | grep -Fxq "$preferred"; then
    selected="$preferred"
  else
    selected="${usable[0]}"
  fi
  if [[ "$MODE" == advanced ]]; then
    selected="$(whiptail --backtitle "$BACKTITLE" --title "STORAGE" \
      --menu "$label storage" 16 72 8 "${menu[@]}" 3>&1 1>&2 2>&3)" || die "Storage selection cancelled."
  fi
  printf '%s\n' "${usable[@]}" | grep -Fxq "$selected" || die "Storage '$selected' does not meet the active/free-space requirements for '$content'."
  free_kib="$(storage_free_kib "$selected" "$content")" || die "Could not read free space for storage '$selected'."
  free_gib=$((free_kib / 1024 / 1024))
  msg_ok "$label storage: $selected (${free_gib} GiB free)" >&2
  printf '%s' "$selected"
}

valid_ipv4() {
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

# ---------------------------------------------------------------------------
# OVMS installation (fresh install and repair)
# ---------------------------------------------------------------------------

install_ovms() {
  local target_ct="$1"
  local render_gid root_free_kib slot desired current needs_restart=0
  root_free_kib="$(pct exec "$target_ct" -- df -Pk / | awk 'NR == 2 { print $4 }')"
  [[ "$root_free_kib" =~ ^[0-9]+$ ]] || die "Could not determine free root-disk space inside CT ${target_ct}."
  (( root_free_kib >= 8 * 1024 * 1024 )) || die "CT ${target_ct} needs at least 8 GiB free before installing OVMS and downloading the model; it currently has $((root_free_kib / 1024 / 1024)) GiB. Increase its root disk or free space, then retry."
  msg_info "Installing Intel GPU runtime and OVMS ${OVMS_VERSION}"
  run_quiet pct exec "$target_ct" -- env \
    HELPER_VERSION="$HELPER_VERSION" \
    CTID="$target_ct" \
    OVMS_VERSION="$OVMS_VERSION" \
    OVMS_ARCHIVE="$OVMS_ARCHIVE" \
    OVMS_SHA256="$OVMS_SHA256" \
    OVMS_RELEASE_URL="$OVMS_RELEASE_URL" \
    OVMS_MODEL_ID="$OVMS_MODEL_ID" \
    OVMS_MODEL_NAME="$OVMS_MODEL_NAME" \
    OVMS_EXTRA_ARGS="$OVMS_EXTRA_ARGS" \
    bash -s <<'IN_CONTAINER'
set -Eeuo pipefail
trap 'echo "In-container setup failed at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'rm -f -- "/tmp/$OVMS_ARCHIVE"; rm -rf -- /opt/ovms.new' EXIT
export DEBIAN_FRONTEND=noninteractive
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/var/backups/ovms-helper/$STAMP"

if [[ -e /usr/bin/update || -L /usr/bin/update ]] && ! grep -Fq 'exec /usr/local/bin/ovms-helper update' /usr/bin/update; then
  echo "/usr/bin/update already exists and is not managed by this helper; refusing to overwrite it." >&2
  exit 1
fi

# Wait for DHCP/DNS; a freshly started container may not have them yet.
for _ in $(seq 1 60); do
  getent hosts archive.ubuntu.com >/dev/null 2>&1 && break
  sleep 2
done
getent hosts archive.ubuntu.com >/dev/null 2>&1 || { echo "No working DNS/network inside the container after 120 seconds." >&2; exit 1; }

# Keep a copy of every file this run replaces, so local edits are recoverable.
for managed in /etc/systemd/system/ovms.service /etc/ovms/ovms.env /etc/ovms/proxmox-helper-managed \
  /etc/ovms/render.gid /etc/ovms/runtime-versions.txt \
  /usr/local/bin/ovms-helper /usr/local/sbin/ovms-healthcheck /usr/local/sbin/ovms-validate-device /usr/local/sbin/ovms-pull-model /usr/local/sbin/ovms-warmup \
  /usr/bin/update /etc/profile.d/00-ovms-details.sh /etc/systemd/system/container-getty@1.service.d/override.conf; do
  if [[ -e "$managed" ]]; then
    mkdir -p "$BACKUP_DIR"
    cp -a --parents -- "$managed" "$BACKUP_DIR/"
  fi
done
[[ -d "$BACKUP_DIR" ]] && echo "Backed up existing helper files to $BACKUP_DIR"

systemctl stop ovms.service 2>/dev/null || true

apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl libxml2 libpython3.12-dev software-properties-common \
  python3-pip python3-venv

# Intel's Ubuntu compute packages provide the userspace Level Zero/OpenCL
# runtime; the i915/xe kernel driver remains on the Proxmox host.
add-apt-repository -y ppa:kobuk-team/intel-graphics
apt-get update
apt-get install -y --no-install-recommends \
  libze-intel-gpu1 libze1 intel-metrics-discovery intel-opencl-icd clinfo intel-gsc

mkdir -p /var/lib/ovms/models /var/lib/ovms/.cache/huggingface /etc/ovms
cd /tmp
curl -fL --retry 3 "$OVMS_RELEASE_URL" -o "$OVMS_ARCHIVE"
echo "$OVMS_SHA256  $OVMS_ARCHIVE" | sha256sum --check --status || {
  echo "OVMS archive SHA256 verification failed" >&2
  exit 1
}
# Extract to a staging directory, then swap, so a repair never mixes files
# from two OVMS versions. The previous tree is kept as /opt/ovms.prev.
rm -rf -- /opt/ovms.new
mkdir -p /opt/ovms.new
tar -xzf "$OVMS_ARCHIVE" -C /opt/ovms.new
[[ -x /opt/ovms.new/ovms/bin/ovms ]] || { echo "Expected ovms/bin/ovms in the release archive" >&2; exit 1; }
if [[ -d /opt/ovms ]]; then
  rm -rf -- /opt/ovms.prev
  mv /opt/ovms /opt/ovms.prev
fi
mv /opt/ovms.new/ovms /opt/ovms

# OVMS's Python-enabled native bundle needs these chat-template dependencies.
python3 -m pip install --break-system-packages \
  'Jinja2==3.1.6' 'MarkupSafe==3.0.2' 'numpy==2.5.3'

# Give the unprivileged server only render-node access, not container root.
getent group render >/dev/null || groupadd --system render
id -u ovms >/dev/null 2>&1 || useradd --system --home-dir /var/lib/ovms --shell /usr/sbin/nologin ovms
usermod --append --groups render ovms
chown -R ovms:ovms /var/lib/ovms
chmod 0750 /var/lib/ovms
printf '%s\n' "$(getent group render | cut -d: -f3)" >/etc/ovms/render.gid
printf 'HELPER_VERSION=%s\nCTID=%s\nMODEL_ID=%s\nOVMS_VERSION=%s\nINSTALLED_AT=%s\n' \
  "$HELPER_VERSION" "$CTID" "$OVMS_MODEL_ID" "$OVMS_VERSION" "$STAMP" >/etc/ovms/proxmox-helper-managed
chmod 0644 /etc/ovms/proxmox-helper-managed
dpkg-query -W -f='${binary:Package}\t${Version}\n' 2>/dev/null \
  | grep -Ei '(intel|level-zero|libze|libigc|igdgmm)' | sort >/etc/ovms/runtime-versions.txt || true

# GPU is the only supported device. OVMS_EXTRA_ARGS holds local OVMS flags
# (for example --allowed_media_domains) that repair carries forward.
cat >/etc/ovms/ovms.env <<EOF
OVMS_TARGET_DEVICE=GPU
OVMS_MODEL_ID=${OVMS_MODEL_ID}
OVMS_MODEL_NAME=${OVMS_MODEL_NAME}
OVMS_EXTRA_ARGS="${OVMS_EXTRA_ARGS}"
EOF
chmod 0644 /etc/ovms/ovms.env

cat >/usr/local/sbin/ovms-pull-model <<'EOF'
#!/usr/bin/env bash
# Downloads (or resumes) the model with "ovms --pull" while the service is
# stopped, so the ~3 GB download is visible, retried, and resumable instead of
# happening inside a service start that systemd may restart mid-download.
set -Eeuo pipefail
# shellcheck disable=SC1091
. /etc/ovms/ovms.env
systemctl stop ovms.service 2>/dev/null || true
cd /var/lib/ovms
for attempt in 1 2 3; do
  if runuser -u ovms -- env HOME=/var/lib/ovms HF_HOME=/var/lib/ovms/.cache/huggingface \
    LD_LIBRARY_PATH=/opt/ovms/lib PYTHONPATH=/opt/ovms/lib/python \
    /opt/ovms/bin/ovms --pull --source_model "$OVMS_MODEL_ID" \
    --model_repository_path /var/lib/ovms/models --model_name "$OVMS_MODEL_NAME" \
    --task text_generation --pipeline_type VLM --target_device GPU; then
    echo "Model ${OVMS_MODEL_ID} is present in /var/lib/ovms/models."
    exit 0
  fi
  echo "Model download attempt ${attempt} failed; retrying (downloads resume where they stopped)." >&2
  sleep 10
done
echo "Model download failed after 3 attempts. Check DNS/Internet access, then run: ovms-helper pull" >&2
exit 1
EOF
chmod 0755 /usr/local/sbin/ovms-pull-model

cat >/usr/local/sbin/ovms-validate-device <<'EOF'
#!/usr/bin/env bash
# Refuses to start OVMS on anything but an Intel GPU device; no CPU/AUTO.
set -Eeuo pipefail
device="${OVMS_TARGET_DEVICE-}"
if [[ -z "$device" && -r /etc/ovms/ovms.env ]]; then
  # shellcheck disable=SC1091
  . /etc/ovms/ovms.env
  device="${OVMS_TARGET_DEVICE-}"
fi
if [[ ! "$device" =~ ^GPU(\.[0-9]+)?$ ]]; then
  echo "OVMS_TARGET_DEVICE='${device}' is not allowed; this install is GPU-only (GPU or GPU.<n>). Fix /etc/ovms/ovms.env." >&2
  exit 1
fi
if [[ ! "${OVMS_MODEL_ID-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || ! "${OVMS_MODEL_NAME-}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "OVMS_MODEL_ID='${OVMS_MODEL_ID-}' / OVMS_MODEL_NAME='${OVMS_MODEL_NAME-}' must be an org/repo and a plain name. Fix /etc/ovms/ovms.env." >&2
  exit 1
fi
# systemd splits $OVMS_EXTRA_ARGS itself (and removes quoting), so only allow
# characters whose split is unambiguous: no quotes, backslashes, tabs or line
# breaks. Then the tokens checked below are exactly the ones OVMS receives.
if [[ ! "${OVMS_EXTRA_ARGS-}" =~ ^[A-Za-z0-9_.,:/=@+\ -]*$ ]]; then
  echo "OVMS_EXTRA_ARGS may only contain letters, digits, spaces and _.,:/=@+- (no quotes, backslashes or line breaks). Fix /etc/ovms/ovms.env." >&2
  exit 1
fi
# Model/config paths could load another graph (and device) behind --target_device.
read -r -a extra <<<"${OVMS_EXTRA_ARGS-}"
for arg in "${extra[@]}"; do
  case "${arg%%=*}" in
    --source_model|--model_repository_path|--model_name|--rest_port|--task|--pipeline_type|--target_device|--model_path|--config_path)
      echo "OVMS_EXTRA_ARGS may not contain ${arg%%=*}; the helper manages the model, device and port. Fix /etc/ovms/ovms.env." >&2
      exit 1 ;;
  esac
done
EOF
chmod 0755 /usr/local/sbin/ovms-validate-device

cat >/usr/local/sbin/ovms-warmup <<'EOF'
#!/usr/bin/env python3
# Runs from ovms.service (ExecStartPost). On OVMS 2026.5.0 with an Intel GPU,
# the first request after start comes back wrong, and prefix caching then
# reuses that result for later requests that start with the same text. One
# throwaway text request and one image request absorb it. OVMS's port is open
# while this runs, so a client that sends a request after the model loads but
# before the warm-up's first request can still get the bad result; polling
# fast keeps that window short. One 30-minute budget covers waiting for the
# model and all retries, so this never holds up startup longer than that.
# Never fails the service: errors are retried, then the warm-up just ends.
import base64, json, os, signal, struct, sys, time, urllib.request, zlib

BUDGET = 1800


def out_of_time(signum, frame):
    # Hard stop: socket timeouts bound each blocking call, not a slow response
    # that keeps sending bytes, so the wall clock is enforced here instead.
    print("ovms-warmup: 30-minute limit reached; stopping.", file=sys.stderr, flush=True)
    os._exit(0)


signal.signal(signal.SIGALRM, out_of_time)
signal.alarm(BUDGET)

API = "http://127.0.0.1:8000/v3"
MODEL = os.environ.get("OVMS_MODEL_NAME", "qwen3-vl-4b")


def call(path, body=None, timeout=5):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def red_png():
    w = h = 32
    raw = b"".join(b"\x00" + b"\xff\x00\x00\xff" * w for _ in range(h))
    chunk = lambda k, d: struct.pack("!I", len(d)) + k + d + struct.pack("!I", zlib.crc32(k + d) & 0xFFFFFFFF)
    return base64.b64encode(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack("!2I5B", w, h, 8, 6, 0, 0, 0))
                            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")).decode()


deadline = time.monotonic() + BUDGET


def remaining():
    return deadline - time.monotonic()


while remaining() > 0:
    try:
        if any(m.get("id") == MODEL for m in call("/models", timeout=2).get("data", [])):
            break
    except Exception:
        pass
    time.sleep(0.5)
else:
    print("ovms-warmup: model not listed after 30 minutes; skipped.", file=sys.stderr)
    sys.exit(0)

requests = {
    "text": [{"role": "user", "content": "Warm-up request. Reply with OK."}],
    "image": [{"role": "user", "content": [{"type": "text", "text": "Warm-up request. Name the color."},
                                           {"type": "image_url", "image_url": {"url": "data:image/png;base64," + red_png()}}]}],
}
done = []
for kind, messages in requests.items():
    # Text and image are tried separately, so a failed text request still
    # leaves the image path warmed (and the other way round).
    for attempt in range(1, 4):
        if remaining() < 5:
            break
        try:
            call("/chat/completions", {"model": MODEL, "messages": messages, "max_tokens": 4, "temperature": 0},
                 timeout=min(120, remaining()))
            done.append(kind)
            break
        except Exception as exc:
            print(f"ovms-warmup: {kind} request attempt {attempt} failed: {exc}", file=sys.stderr)
            time.sleep(min(2, max(0, remaining())))
print("ovms-warmup: warmed " + (", ".join(done) or "nothing") + ".")
EOF
chmod 0755 /usr/local/sbin/ovms-warmup

# Match the Community Scripts console convenience. This is only LXC tty1
# autologin; SSH comes from the Ubuntu template and is not changed here.
GETTY_OVERRIDE="/etc/systemd/system/container-getty@1.service.d/override.conf"
mkdir -p "$(dirname "$GETTY_OVERRIDE")"
cat >"$GETTY_OVERRIDE" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
EOF

cat >/etc/profile.d/00-ovms-details.sh <<'EOF'
case "$-" in *i*) ;; *) return 0 ;; esac
. /etc/os-release
RESET=$'\033[0m'
CYAN=$'\033[1;36m'
GREEN=$'\033[1;32m'
printf '\n%sOVMS LXC Container%s\n' "$CYAN" "$RESET"
printf ' 🌐  Provided by: Personal Proxmox Helper | GitHub: exelaguilar\n'
printf ' 🖥️   OS: %s (%s)\n' "${PRETTY_NAME:-Ubuntu}" "${VERSION_CODENAME:-unknown}"
printf ' 🏠  Hostname: %s\n' "$(hostname)"
printf ' 💡  IP Address: %s\n' "$(hostname -I | awk '{print $1}')"
printf ' 🔌  API Endpoint: http://%s:8000/v1\n' "$(hostname -I | awk '{print $1}')"
printf ' ⚙️   Service: systemctl status ovms\n'
printf ' 🔄  Update this container: %supdate%s\n\n' "$GREEN" "$RESET"
EOF

cat >/usr/local/bin/ovms-helper <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
  status) systemctl status ovms --no-pager ;;
  restart) systemctl restart ovms ;;
  logs) journalctl -u ovms -f ;;
  healthcheck) /usr/local/sbin/ovms-healthcheck ;;
  pull)
    /usr/local/sbin/ovms-pull-model
    systemctl reset-failed ovms 2>/dev/null || true
    systemctl start ovms
    ;;
  update)
    export DEBIAN_FRONTEND=noninteractive
    free_kib="$(df -Pk / | awk 'NR == 2 { print $4 }')"
    if [[ ! "$free_kib" =~ ^[0-9]+$ ]] || (( free_kib < 2 * 1024 * 1024 )); then
      echo "Less than 2 GiB free on /; free some space before updating." >&2
      exit 1
    fi
    printf 'Tip: running "ovms-lxc-helper.sh --update <CTID>" on the Proxmox host takes a snapshot first.\n'
    printf 'This updates Ubuntu and the Intel GPU runtime; OVMS itself stays at the version the helper installed.\n\n'
    runtime_before="$(mktemp)"
    runtime_after="$(mktemp)"
    runtime_diff="$(mktemp)"
    ovms_was_active=0
    update_cleanup() {
      rm -f -- "$runtime_before" "$runtime_after" "$runtime_diff"
      if [[ "$ovms_was_active" == 1 ]] && ! systemctl is-active --quiet ovms; then systemctl start ovms || true; fi
    }
    trap update_cleanup EXIT
    dpkg-query -W -f='${binary:Package}\t${Version}\n' 2>/dev/null | grep -Ei '(intel|level-zero|libze|libigc|openvino|igdgmm)' | sort >"$runtime_before" || true
    apt-get update
    if systemctl is-active --quiet ovms; then ovms_was_active=1; fi
    systemctl stop ovms
    apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade -y
    dpkg-query -W -f='${binary:Package}\t${Version}\n' 2>/dev/null | grep -Ei '(intel|level-zero|libze|libigc|openvino|igdgmm)' | sort >"$runtime_after" || true
    if ! diff -u "$runtime_before" "$runtime_after" >"$runtime_diff"; then
      printf '\nIntel/OpenVINO runtime package versions changed during update; validating inference against the updated stack.\n'
      cat "$runtime_diff"
      { date --iso-8601=seconds; cat "$runtime_diff"; printf '\n'; } >>/var/log/ovms-runtime-updates.log
      cp "$runtime_after" /etc/ovms/runtime-versions.txt
    fi
    systemctl reset-failed ovms 2>/dev/null || true
    systemctl restart ovms
    /usr/local/sbin/ovms-healthcheck
    apt-get clean
    rm -rf /var/lib/apt/lists/*
    ;;
  *) printf 'Usage: ovms-helper {status|restart|logs|healthcheck|update|pull}\n' >&2; exit 2 ;;
esac
EOF
chmod 0755 /usr/local/bin/ovms-helper

cat >/usr/bin/update <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
exec /usr/local/bin/ovms-helper update "$@"
EOF
chmod 0755 /usr/bin/update

cat >/usr/local/sbin/ovms-healthcheck <<'HEALTHCHECK'
#!/usr/bin/env bash
# GPU-only OVMS health check: real text + image inference, then proof that the
# running server was started with --target_device GPU and holds the GPU node.
set -Eeuo pipefail
readonly API_URL="http://127.0.0.1:8000"
readonly WAIT_SECONDS=1800

if (( $# > 0 )); then
  echo "Usage: ovms-healthcheck (GPU only; there is no CPU fallback)." >&2
  exit 2
fi

# shellcheck disable=SC1091
. /etc/ovms/ovms.env
readonly MODEL_NAME="${OVMS_MODEL_NAME:-qwen3-vl-4b}"
export MODEL_NAME

check_gpu_access() {
  if ! runuser -u ovms -- clinfo -l 2>&1 | grep -qi Intel; then
    echo "clinfo cannot see an Intel GPU as the unprivileged ovms service user." >&2
    return 1
  fi
}

model_listed() {
  python3 -c 'import json, os, sys; d = json.load(sys.stdin); sys.exit(0 if any(m.get("id") == os.environ["MODEL_NAME"] for m in d.get("data", [])) else 1)' 2>/dev/null
}

wait_for_model() {
  local deadline=$((SECONDS + WAIT_SECONDS)) response initial_restarts restarts
  initial_restarts="$(systemctl show --property=NRestarts --value ovms 2>/dev/null || printf 0)"
  while (( SECONDS < deadline )); do
    if systemctl is-failed --quiet ovms; then
      echo "OVMS is in the failed state (start limit reached or start check refused)." >&2
      return 1
    fi
    if systemctl is-active --quiet ovms; then
      response="$(curl -fsS --max-time 5 "$API_URL/v1/models" 2>/dev/null || true)"
      if [[ -n "$response" ]] && model_listed <<<"$response"; then
        return 0
      fi
    fi
    restarts="$(systemctl show --property=NRestarts --value ovms 2>/dev/null || printf 0)"
    if [[ "$initial_restarts" =~ ^[0-9]+$ && "$restarts" =~ ^[0-9]+$ ]] && (( restarts >= initial_restarts + 4 )); then
      echo "OVMS has restarted repeatedly while loading the model; not waiting the full download timeout." >&2
      return 1
    fi
    sleep 5
  done
  echo "OVMS model did not become available within $WAIT_SECONDS seconds." >&2
  return 1
}

make_red_image() {
  python3 - <<'PY'
import base64, struct, zlib
w = h = 64
raw = b''.join(b'\x00' + b'\xff\x00\x00\xff' * w for _ in range(h))
def chunk(kind, data):
    return struct.pack('!I', len(data)) + kind + data + struct.pack('!I', zlib.crc32(kind + data) & 0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('!2I5B', w, h, 8, 6, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')
print(base64.b64encode(png).decode())
PY
}

text_probe() {
  local response payload
  payload="$(python3 -c 'import json, os; print(json.dumps({"model": os.environ["MODEL_NAME"], "messages": [{"role": "user", "content": "Reply with the exact token OVMS_HEALTH_OK and nothing else."}], "max_tokens": 24, "temperature": 0, "stream": False}))')" || return 1
  response="$(curl -fsS --max-time 240 "$API_URL/v1/chat/completions" \
    -H 'Content-Type: application/json' --data-binary "$payload" 2>/dev/null)" || return 1
  python3 -c 'import json,sys; d=json.load(sys.stdin); c=d["choices"][0]["message"]["content"]; sys.exit(0 if "OVMS_HEALTH_OK" in c else 1)' <<<"$response"
}

image_probe() {
  local image_b64 payload response
  image_b64="$(make_red_image)" || return 1
  payload="$(python3 - "$image_b64" <<'PY'
import json, os, sys
image = sys.argv[1]
print(json.dumps({"model": os.environ["MODEL_NAME"], "messages": [{"role": "user", "content": [{"type": "text", "text": "What color is the solid square? Reply with the single word RED."}, {"type": "image_url", "image_url": {"url": "data:image/png;base64," + image}}]}], "max_tokens": 24, "temperature": 0, "stream": False}))
PY
)" || return 1
  response="$(curl -fsS --max-time 240 "$API_URL/v1/chat/completions" \
    -H 'Content-Type: application/json' --data-binary "$payload" 2>/dev/null)" || return 1
  python3 -c 'import json,re,sys; d=json.load(sys.stdin); c=d["choices"][0]["message"]["content"]; sys.exit(0 if re.search(r"\bred\b", c, re.I) else 1)' <<<"$response"
}

# The command line proves the device OVMS was started with; the open render
# node shows the GPU plugin is attached. Together they rule out a CPU run.
verify_gpu_runtime() {
  local pid="$1" device fd target
  device="$(tr '\0' '\n' <"/proc/$pid/cmdline" | grep -A1 -x -- '--target_device' | tail -n1 || true)"
  if [[ ! "$device" =~ ^GPU(\.[0-9]+)?$ ]]; then
    echo "The running OVMS process was started with --target_device '${device:-<none>}', not GPU." >&2
    return 1
  fi
  for fd in "/proc/$pid/fd/"*; do
    target="$(readlink "$fd" 2>/dev/null || true)"
    if [[ "$target" == /dev/dri/renderD* ]]; then
      echo "Running OVMS process (PID $pid) uses --target_device $device and holds $target."
      return 0
    fi
  done
  echo "The running OVMS process has no /dev/dri/renderD* node open." >&2
  return 1
}

run_probes() {
  local before_pid before_restarts after_pid after_restarts
  wait_for_model || return 1
  before_pid="$(systemctl show --property=MainPID --value ovms)"
  before_restarts="$(systemctl show --property=NRestarts --value ovms)"
  [[ "$before_pid" =~ ^[1-9][0-9]*$ ]] || return 1
  text_probe || { echo "Text completion probe failed." >&2; return 1; }
  image_probe || { echo "Image completion probe failed." >&2; return 1; }
  sleep 1
  after_pid="$(systemctl show --property=MainPID --value ovms)"
  after_restarts="$(systemctl show --property=NRestarts --value ovms)"
  [[ "$before_pid" == "$after_pid" && "$before_restarts" == "$after_restarts" ]] || {
    echo "OVMS restarted during inference (PID ${before_pid}->${after_pid}; restarts ${before_restarts}->${after_restarts})." >&2
    return 1
  }
  verify_gpu_runtime "$after_pid" || return 1
  systemctl is-active --quiet ovms
}

fail() {
  journalctl -u ovms -n 40 --no-pager >&2 || true
  echo "[ERROR] $*" >&2
  exit 1
}

/usr/local/sbin/ovms-validate-device || fail "Configured device is not GPU; nothing was changed."
check_gpu_access || fail "The ovms user cannot reach the Intel GPU; check the LXC render-node mapping and render group."
echo "Testing OVMS text and image inference on GPU (model: $MODEL_NAME)"
run_probes || fail "OVMS did not pass its GPU inference health checks. The device setting was not changed; there is no CPU fallback."
echo "[OK] Text and image inference passed; OVMS stayed running on the Intel GPU."
HEALTHCHECK
chmod 0755 /usr/local/sbin/ovms-healthcheck

cat >/etc/systemd/system/ovms.service <<EOF
[Unit]
Description=OpenVINO Model Server (Intel GPU only)
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=900
StartLimitBurst=10

[Service]
Type=simple
User=ovms
Group=ovms
SupplementaryGroups=render
WorkingDirectory=/var/lib/ovms
Environment=HOME=/var/lib/ovms
Environment=HF_HOME=/var/lib/ovms/.cache/huggingface
Environment=LD_LIBRARY_PATH=/opt/ovms/lib
Environment=PATH=/opt/ovms/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=PYTHONPATH=/opt/ovms/lib/python
EnvironmentFile=/etc/ovms/ovms.env
ExecStartPre=/usr/local/sbin/ovms-validate-device
# The model comes from ovms.env at every start, so "ovms-helper pull", "update"
# and a plain restart always serve the model that the file (and the health
# check) names. ovms-validate-device checks the values first.
ExecStart=/opt/ovms/bin/ovms --source_model \${OVMS_MODEL_ID} --model_repository_path /var/lib/ovms/models --model_name \${OVMS_MODEL_NAME} --rest_port 8000 --task text_generation --pipeline_type VLM --target_device \${OVMS_TARGET_DEVICE} \$OVMS_EXTRA_ARGS
# Absorbs the bad first request of OVMS 2026.5.0 on GPU; "-" keeps a failed warm-up from failing the unit.
ExecStartPost=-/usr/local/sbin/ovms-warmup
Restart=on-failure
RestartSec=30
TimeoutStartSec=0
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
ReadWritePaths=/var/lib/ovms

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl restart container-getty@1.service
apt-get clean
rm -rf /var/lib/apt/lists/*
IN_CONTAINER
  msg_ok "Installed Intel GPU runtime and OVMS ${OVMS_VERSION}"

  render_gid="$(pct exec "$target_ct" -- cat /etc/ovms/render.gid | tr -d '[:space:]')"
  [[ "$render_gid" =~ ^[0-9]+$ ]] || die "Could not determine the LXC render-group GID for CT ${target_ct}."

  # Only stop the container when the GPU mapping or features actually change.
  slot="$(render_dev_slot "$target_ct")"
  desired="path=${GPU_NODE},uid=0,gid=${render_gid},mode=0660"
  current="$(ct_config_value "$target_ct" "$slot")"
  [[ "$current" == "$desired" ]] || needs_restart=1
  features_need_change "$target_ct" && needs_restart=1
  if (( needs_restart )); then
    msg_info "Mapping ${GPU_NODE} to the container's render group (GID ${render_gid})"
    if ct_running "$target_ct"; then
      pct shutdown "$target_ct" --timeout 60 >/dev/null 2>&1 || true
      if ct_running "$target_ct"; then run_quiet pct stop "$target_ct"; fi
    fi
    ensure_lxc_features "$target_ct"
    run_quiet pct set "$target_ct" "--${slot}" "$desired"
    run_quiet pct start "$target_ct"
    wait_for_ct "$target_ct" || die "CT ${target_ct} did not restart after applying its render-group mapping."
    msg_ok "Mapped ${GPU_NODE} as ${slot} (render group GID ${render_gid})"
  else
    msg_ok "GPU mapping (${slot}) and LXC features already correct; no restart needed"
  fi

  msg_info "Checking that the ovms user can see the Intel GPU"
  pct exec "$target_ct" -- runuser -u ovms -- bash -c 'clinfo -l 2>&1 | grep -qi Intel' \
    || die "The ovms user in CT ${target_ct} cannot see the Intel GPU through clinfo. Check ${GPU_NODE} and the render group; no CPU fallback will be configured."
  msg_ok "Intel GPU visible to the ovms user"
  msg_info "Downloading model ${OVMS_MODEL_NAME} (several GB on first install; resumable)"
  run_quiet pct exec "$target_ct" -- /usr/local/sbin/ovms-pull-model
  msg_ok "Model ${OVMS_MODEL_ID} is ready"
  msg_info "Starting OVMS and warming up the model"
  pct exec "$target_ct" -- systemctl enable ovms.service >/dev/null 2>&1
  pct exec "$target_ct" -- systemctl reset-failed ovms.service >/dev/null 2>&1 || true
  run_quiet pct exec "$target_ct" -- systemctl restart ovms.service
  msg_ok "Started OVMS"
  msg_info "Testing text and image inference on the GPU"
  run_quiet pct exec "$target_ct" -- /usr/local/sbin/ovms-healthcheck
  msg_ok "Text and image inference passed on the Intel GPU"
}

update_notes_version() {
  local ct="$1" description
  description="$(ct_config_value "$ct" description)"
  # Only touch notes the helper wrote itself; never overwrite user notes.
  if [[ "$description" =~ ^OpenVINO\ Model\ Server\;\ personal\ helper\ v[0-9.]+\;\ model\ [A-Za-z0-9._-]+$ ]]; then
    pct set "$ct" --description "OpenVINO Model Server; personal helper v${HELPER_VERSION}; model ${OVMS_MODEL_NAME}"
  fi
}

print_install_summary() {
  local target_ct="$1" ct_hostname="$2" root_password="${3:-}" ct_ip
  local done_text="setup has been successfully initialized!"
  [[ "$ACTION" == repair ]] && done_text="repair completed successfully!"
  ct_ip="$(pct exec "$target_ct" -- hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
  msg_ok "Completed successfully!"
  printf '\n%s%sOVMS %s%s\n' "$ICON_GO" "$GN" "$done_text" "$CL"
  printf '%s%sAccess the OpenAI-compatible API at:%s\n' "$ICON_INFO" "$YW" "$CL"
  printf '%s%shttp://%s:8000/v1%s\n' "$ICON_GW" "$BGN" "${ct_ip:-<CT-IP>}" "$CL"
  setting_line "$ICON_MODEL" "Model name for clients" "$OVMS_MODEL_NAME"
  setting_line "$ICON_ID" "Container" "${target_ct} (${ct_hostname}), GPU ${GPU_NODE}"
  [[ -z "$OVMS_EXTRA_ARGS" ]] || setting_line "$ICON_ARGS" "Extra OVMS arguments" "$OVMS_EXTRA_ARGS"
  [[ -z "$root_password" ]] || setting_line "$ICON_KEY" "Root console password" "$root_password"
  printf '\n%sUseful commands (on this host):%s\n' "$BOLD" "$CL"
  printf '  bash %s --check %s      read-only health report\n' "$0" "$target_ct"
  printf '  bash %s --update %s     snapshot, then update Ubuntu + GPU runtime\n' "$0" "$target_ct"
  printf '  pct exec %s -- ovms-helper {status|restart|logs|healthcheck|update|pull}\n' "$target_ct"
  [[ -z "$SNAPSHOT_NAME" ]] || printf '  pct rollback %s %s   (undo; delete it when satisfied: pct delsnapshot %s %s)\n' "$target_ct" "$SNAPSHOT_NAME" "$target_ct" "$SNAPSHOT_NAME"
  printf '\n%sThe API has no authentication. Keep it on a trusted LAN or firewall it to Home Assistant.%s\n' "$YW" "$CL"
  printf '%sConsole autologin is on (LXC tty1). SSH is as the Ubuntu template ships it (root key-only).%s\n' "$DGN" "$CL"
}

# ---------------------------------------------------------------------------
# --check: read-only diagnostics
# ---------------------------------------------------------------------------

check_report() {
  local level="$1"; shift
  case "$level" in
    ok) msg_ok "$*" ;;
    info) msg_note "$*" ;;
    *) msg_warn "$*"; CHECK_PROBLEMS=$((CHECK_PROBLEMS + 1)) ;;
  esac
}

run_check() {
  local ct="$1" value pid render_gid mapped_gid node slot snapshots
  validate_ctid_format "$ct"
  [[ -f "/etc/pve/lxc/${ct}.conf" ]] || die "LXC ${ct} does not exist on this node."
  ct_running "$ct" || die "LXC ${ct} is not running; nothing to inspect."
  msg_note "Read-only check of CT ${ct} ($(ct_config_value "$ct" hostname)); nothing will be changed."
  if detect_model "$ct"; then check_report ok "Configured model: ${OVMS_MODEL_ID} (served as ${OVMS_MODEL_NAME})."
  else check_report warn "/etc/ovms/ovms.env could not be read or has an unexpected OVMS_MODEL_ID/OVMS_MODEL_NAME."
  fi

  value="$(ct_marker_version "$ct")"
  if [[ -z "$value" ]]; then check_report warn "No helper marker (/etc/ovms/proxmox-helper-managed)."
  elif [[ "$value" == "$HELPER_VERSION" ]]; then check_report ok "In-container scripts are from helper v${value}."
  else check_report warn "In-container scripts are from helper v${value}; this script is v${HELPER_VERSION}. Run --repair ${ct} to update them."
  fi

  if ct_has_cpu_fallback_scripts "$ct"; then
    check_report warn "Old CPU-fallback logic is still installed in ovms-helper/ovms-healthcheck; 'update' could switch OVMS to CPU. Run --repair ${ct}."
  else
    check_report ok "No CPU-fallback logic in the in-container scripts."
  fi

  value="$( { ct_env_text "$ct" || true; } | env_get OVMS_TARGET_DEVICE || true)"
  value="${value#set:}"
  if [[ "$value" =~ ^GPU(\.[0-9]+)?$ ]]; then check_report ok "Configured device: ${value}."
  else check_report warn "Configured device is '${value:-<empty>}', not GPU."
  fi

  value="$(pct exec "$ct" -- systemctl show ovms -p ActiveState --value 2>/dev/null || true)"
  if [[ "$value" == active ]]; then check_report ok "ovms.service is active."
  else check_report warn "ovms.service is '${value:-unknown}'."
  fi
  value="$(pct exec "$ct" -- systemctl show ovms -p NRestarts --value 2>/dev/null || true)"
  if [[ "$value" == 0 ]]; then check_report ok "Service restarts since last start: 0."
  else check_report warn "Service restarts since last start: ${value:-unknown}."
  fi

  pid="$(pct exec "$ct" -- systemctl show ovms -p MainPID --value 2>/dev/null || true)"
  if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
    value="$(pct exec "$ct" -- bash -c "tr '\\0' '\\n' </proc/${pid}/cmdline | grep -A1 -x -- --target_device | tail -n1" 2>/dev/null || true)"
    if [[ "$value" =~ ^GPU(\.[0-9]+)?$ ]]; then check_report ok "Running process was started with --target_device ${value}."
    else check_report warn "Running process target device is '${value:-unknown}', not GPU."
    fi
    if pct exec "$ct" -- bash -c "ls -l /proc/${pid}/fd 2>/dev/null | grep -q '/dev/dri/renderD'"; then
      check_report ok "Running process holds a /dev/dri/renderD* node."
    else
      check_report warn "Running process has no /dev/dri/renderD* node open."
    fi
  else
    check_report warn "No running OVMS process to inspect."
  fi

  node="$(ct_mapped_render_node "$ct")"
  slot="$(render_dev_slot "$ct")"
  mapped_gid="$(ct_config_value "$ct" "$slot" | tr ',' '\n' | sed -n 's/^gid=//p')"
  render_gid="$(pct exec "$ct" -- getent group render 2>/dev/null | cut -d: -f3 || true)"
  if [[ -n "$node" ]] && is_intel_render_node "$node"; then check_report ok "${slot} maps Intel render node ${node}."
  else check_report warn "No Intel render node mapping found (found '${node:-none}')."
  fi
  if [[ -n "$mapped_gid" && "$mapped_gid" == "$render_gid" ]]; then check_report ok "Mapping GID ${mapped_gid} matches the container render group."
  else check_report warn "Mapping GID '${mapped_gid:-unset}' does not match container render group '${render_gid:-unknown}'."
  fi
  if pct exec "$ct" -- runuser -u ovms -- bash -c 'clinfo -l 2>&1 | grep -qi Intel' 2>/dev/null; then
    check_report ok "The ovms user sees the Intel GPU through OpenCL."
  else
    check_report warn "The ovms user cannot see the Intel GPU through clinfo."
  fi

  value="$(pct exec "$ct" -- curl -fsS --max-time 5 http://127.0.0.1:8000/v1/models 2>/dev/null || true)"
  if [[ "$value" == *"\"${OVMS_MODEL_NAME}\""* ]]; then check_report ok "/v1/models lists ${OVMS_MODEL_NAME}."
  else check_report warn "/v1/models does not list ${OVMS_MODEL_NAME}."
  fi

  value="$(detect_extra_args "$ct")"
  check_report info "Extra OVMS arguments (repair will ask to keep, edit, or clear): ${value:-none}."

  value="$(pct exec "$ct" -- df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 4 * 1024 * 1024 )); then check_report ok "Root disk free: $((value / 1024 / 1024)) GiB."
  else check_report warn "Root disk free is low or unknown (${value:-?} KiB)."
  fi

  snapshots="$(pct listsnapshot "$ct" 2>/dev/null | grep -vc 'current' || true)"
  check_report info "Snapshots: ${snapshots:-0}."
  if pct exec "$ct" -- bash -c 'ss -tln 2>/dev/null | grep -q ":22 "'; then
    check_report info "sshd is listening on port 22 (from the Ubuntu template)."
  fi

  printf '\n'
  if (( CHECK_PROBLEMS == 0 )); then
    msg_ok "No problems found."
  else
    msg_warn "${CHECK_PROBLEMS} item(s) need attention."
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

check_root
case "$#" in
  0) ;;
  1) [[ "$1" == -h || "$1" == --help ]] && usage; usage ;;
  2)
    case "$1" in
      --repair) ACTION=repair ;;
      --update) ACTION=update ;;
      --check) ACTION=check ;;
      *) usage ;;
    esac
    TARGET_CT="$2"
    ;;
  *) usage ;;
esac
pve_check
arch_check
for required in pct pvesh pvesm pveam whiptail openssl curl sha256sum; do
  command -v "$required" >/dev/null 2>&1 || die "Required command not found: ${required}."
done

if [[ "$ACTION" == check ]]; then
  # Exit 1 when any item needs attention, so --check can be scripted.
  if run_check "$TARGET_CT" && (( CHECK_PROBLEMS == 0 )); then exit 0; fi
  exit 1
fi

[[ -t 0 && -t 1 ]] || die "Run this helper from an interactive Proxmox shell."
ssh_check
header_info
host_gpu_check

# Capture the help text first: with pipefail, "grep -q" closing the pipe early
# could make pct exit with SIGPIPE and misreport a supported version.
PCT_SET_HELP="$(pct help set 2>&1 || true)"
if [[ "$ACTION" != update ]] && ! grep -Eq -- '--dev|dev\[n\]' <<<"$PCT_SET_HELP"; then
  die "This Proxmox version does not advertise pct --dev[n] device mapping. Upgrade Proxmox VE before using this installer."
fi

if [[ "$ACTION" == update ]]; then
  CTID="$TARGET_CT"
  validate_existing_ct "$CTID" update
  if ct_has_cpu_fallback_scripts "$CTID"; then
    die "CT ${CTID} still has the old CPU-fallback scripts (helper v$(ct_marker_version "$CTID")). Their update could switch OVMS to CPU. Run --repair ${CTID} first; nothing was changed."
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "UPDATE CONTAINER" \
    --yes-button "Update" --no-button "Cancel" \
    --yesno "Snapshot CT ${CTID} (${EXISTING_HOSTNAME}), then run its in-container update?

The update upgrades Ubuntu and the Intel GPU runtime, restarts OVMS, and runs the GPU-only health check. OVMS itself stays at the installed version. If the health check fails, the snapshot is your rollback point." 14 78; then
    exit_script
  fi
  take_snapshot "$CTID" update
  CT_TOUCHED=1
  msg_info "Updating Ubuntu and the Intel GPU runtime, then testing inference"
  run_quiet pct exec "$CTID" -- /usr/local/bin/ovms-helper update
  msg_ok "Updated CT ${CTID}; text and image inference passed on the Intel GPU"
  [[ -z "$SNAPSHOT_NAME" ]] || msg_note "When satisfied, remove the snapshot: pct delsnapshot ${CTID} ${SNAPSHOT_NAME}"
  exit 0
fi

if [[ "$ACTION" == repair ]]; then
  CTID="$TARGET_CT"
  validate_existing_ct "$CTID" repair
  detect_model "$CTID" || die "Could not read a valid OVMS_MODEL_ID/OVMS_MODEL_NAME from /etc/ovms/ovms.env in CT ${CTID} (set both or neither; expected org/repo and a plain name). Fix it by hand, then retry; nothing was changed."
  OVMS_EXTRA_ARGS="$(detect_extra_args "$CTID")" || die "Could not read OVMS_EXTRA_ARGS from /etc/ovms/ovms.env in CT ${CTID} (it must be a plain KEY=value line). Fix it by hand, then retry; nothing was changed."
  [[ "$OVMS_EXTRA_ARGS" =~ $EXTRA_ARGS_RE ]] || die "CT ${CTID} has extra OVMS arguments with unexpected characters ('${OVMS_EXTRA_ARGS}'). Move them to OVMS_EXTRA_ARGS in /etc/ovms/ovms.env by hand, then retry."
  # Detected flags may be stale (for example an old --allowed_media_domains
  # host), so let the operator keep, edit, or clear them explicitly.
  # The leading space stops whiptail from parsing "--flag" as its own option.
  if [[ -n "$OVMS_EXTRA_ARGS" ]]; then
    EDITED_ARGS="$(whiptail --backtitle "$BACKTITLE" --title "EXTRA OVMS ARGUMENTS" \
      --inputbox "These OVMS arguments were found in CT ${CTID} and are not managed by the helper. Keep, edit, or clear them (blank = none). Check that any allowed_media_domains host is still the right one." \
      12 80 " ${OVMS_EXTRA_ARGS}" 3>&1 1>&2 2>&3)" || die "Repair cancelled; no changes were made."
    [[ "$EDITED_ARGS" =~ $EXTRA_ARGS_RE ]] || die "Extra OVMS arguments contain unexpected characters; nothing was changed."
    read -r -a EDITED_PARTS <<<"$EDITED_ARGS"
    OVMS_EXTRA_ARGS="${EDITED_PARTS[*]}"
  fi
  read -r -a EXTRA_PARTS <<<"$OVMS_EXTRA_ARGS"
  for part in "${EXTRA_PARTS[@]}"; do
    [[ "$part" == --* && "$FORBIDDEN_EXTRA_FLAGS" == *" ${part%%=*} "* ]] \
      && die "Extra OVMS argument '${part%%=*}' is not allowed: the helper manages the model, device and port, and model/config paths could load a non-GPU graph. Remove it from OVMS_EXTRA_ARGS; nothing was changed."
  done
  REPAIR_NOTE=""
  if [[ "$REPAIR_ADOPT" == 1 ]]; then
    REPAIR_NOTE=$'\n\nThis CT has no helper ownership marker. You are explicitly adopting it as the OVMS helper container.'
  fi
  if ! whiptail --backtitle "$BACKTITLE" --title "REPAIR EXISTING CONTAINER" \
    --yes-button "Repair" --no-button "Cancel" --scrolltext \
    --yesno "Reinstall OVMS ${OVMS_VERSION} and the helper scripts inside CT ${CTID} (${EXISTING_HOSTNAME})?

- A snapshot is taken first (you can roll back).
- Replaced files are backed up to /var/backups/ovms-helper/ in the CT.
- Model: ${OVMS_MODEL_ID} (served as ${OVMS_MODEL_NAME}; from /etc/ovms/ovms.env)
- Extra OVMS arguments: ${OVMS_EXTRA_ARGS:-none}
- GPU node: ${GPU_NODE}. The CT restarts only if its mapping or features need changes.
- The Intel GPU runtime is upgraded to the newest PPA version.
- OVMS is unavailable while it reinstalls and reloads the model.

No new container will be created.${REPAIR_NOTE}" 22 80; then
    exit_script
  fi
  take_snapshot "$CTID" repair
  CT_TOUCHED=1
  install_ovms "$CTID"
  update_notes_version "$CTID"
  print_install_summary "$CTID" "$(ct_config_value "$CTID" hostname)"
  exit 0
fi

# Fresh install
GPU_NODE="$(find_intel_render_node)" || die "No Intel /dev/dri/renderD* node was found on the host. No changes made."
msg_ok "Intel render node: ${GPU_NODE}"
start_script

AUTO_ID="$(available_id)"
NET_IP="dhcp"
GATEWAY=""
VLAN=""
MEDIA_DOMAINS=""
if [[ "$MODE" == advanced ]]; then
  NEW_CTID="$(ask_default 'Container ID (CTID)' "$AUTO_ID")"
  validate_new_id "$NEW_CTID"
  CT_HOSTNAME="$(ask_default 'Container hostname' 'ovms')"
  CORES="$(ask_default 'CPU cores' '8')"
  MEMORY="$(ask_default 'RAM (MiB)' '16384')"
  SWAP="$(ask_default 'Swap (MiB)' '4096')"
  ROOTFS_GB="$(ask_default 'Root disk (GiB)' "$DEFAULT_ROOTFS_GB")"
  BRIDGE="$(ask_default 'Network bridge' 'vmbr0')"
  NET_IP="$(ask_default 'IPv4 address with prefix (e.g. 10.0.0.50/24), or dhcp' 'dhcp')"
  if [[ "$NET_IP" != dhcp ]]; then
    GATEWAY="$(ask_default 'IPv4 gateway' '')"
  fi
  VLAN="$(ask_default 'VLAN tag (blank for none)' '')"
  MEDIA_DOMAINS="$(ask_default 'Domains/IPs OVMS may fetch image URLs from, comma-separated (blank = data: images only)' '')"
else
  NEW_CTID="$AUTO_ID"
  CT_HOSTNAME='ovms'
  CORES=8
  MEMORY=16384
  SWAP=4096
  ROOTFS_GB=$DEFAULT_ROOTFS_GB
  BRIDGE='vmbr0'
fi

for value_name in CORES MEMORY SWAP ROOTFS_GB; do
  value="${!value_name}"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$value_name must be a whole number."
done
CORES=$((10#$CORES))
MEMORY=$((10#$MEMORY))
SWAP=$((10#$SWAP))
ROOTFS_GB=$((10#$ROOTFS_GB))
(( CORES >= 2 && CORES <= 128 )) || die "CPU cores must be between 2 and 128."
(( MEMORY >= 8192 && MEMORY <= 98304 )) || die "RAM must be between 8192 and 98304 MiB for this vision model."
(( SWAP <= 32768 )) || die "Swap must be no more than 32768 MiB."
(( ROOTFS_GB >= MIN_ROOTFS_GB && ROOTFS_GB <= 512 )) || die "Root disk must be between ${MIN_ROOTFS_GB} and 512 GiB."
[[ "$CT_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die "Invalid hostname (letters, digits, and inner hyphens; max 63 characters)."
[[ "$BRIDGE" =~ ^[a-zA-Z0-9_.:-]{1,15}$ ]] || die "Invalid bridge interface name."
if [[ -d "/sys/class/net/${BRIDGE}/bridge" ]]; then
  :
elif command -v ovs-vsctl >/dev/null 2>&1 && ovs-vsctl br-exists "$BRIDGE" >/dev/null 2>&1; then
  :
else
  die "'$BRIDGE' is not an existing Linux or Open vSwitch bridge on this host."
fi
NET0="name=eth0,bridge=${BRIDGE}"
if [[ "$NET_IP" == dhcp ]]; then
  NET0+=",ip=dhcp"
else
  NET_ADDR="${NET_IP%/*}"
  NET_PREFIX="${NET_IP##*/}"
  [[ "$NET_IP" == */* && "$NET_PREFIX" =~ ^[0-9]{1,2}$ ]] && valid_ipv4 "$NET_ADDR" && (( 10#$NET_PREFIX >= 8 && 10#$NET_PREFIX <= 32 )) \
    || die "Invalid IPv4 address/prefix '${NET_IP}'. Use a form like 10.0.0.50/24, or dhcp."
  valid_ipv4 "$GATEWAY" || die "Invalid IPv4 gateway '${GATEWAY}'."
  NET0+=",ip=${NET_IP},gw=${GATEWAY}"
fi
if [[ -n "$VLAN" ]]; then
  [[ "$VLAN" =~ ^[0-9]{1,4}$ ]] && (( 10#$VLAN >= 1 && 10#$VLAN <= 4094 )) || die "VLAN tag must be between 1 and 4094."
  NET0+=",tag=$((10#$VLAN))"
fi
if [[ -n "$MEDIA_DOMAINS" ]]; then
  [[ "$MEDIA_DOMAINS" =~ ^[A-Za-z0-9.:-]+(,[A-Za-z0-9.:-]+)*$ ]] || die "Allowed image domains must be a comma-separated list of hostnames or IPs."
  OVMS_EXTRA_ARGS="--allowed_media_domains ${MEDIA_DOMAINS}"
fi

ROOT_STORAGE="$(choose_storage 'Container root disk' rootdir local-lvm "$((ROOTFS_GB + MIN_ROOT_STORAGE_FREE_GB))")"
TEMPLATE_STORAGE="$(choose_storage 'Ubuntu template' vztmpl local "$MIN_TEMPLATE_STORAGE_FREE_GB")"

msg_info "Refreshing the Proxmox template catalog"
run_quiet pveam update
TEMPLATE="$(pveam available --section system | awk 'NF >= 2 && $2 ~ /^ubuntu-24\.04-standard_.*_amd64\.tar\.(zst|gz|xz)$/ { print $2 }' | sort -V | tail -n1)"
[[ -n "$TEMPLATE" ]] || die "Could not find an Ubuntu 24.04 amd64 LXC template."
TEMPLATE_VOL="${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}"
TEMPLATE_PATH="$(pvesm path "$TEMPLATE_VOL" 2>/dev/null || true)"
TEMPLATE_PRESENT=0
if [[ -n "$TEMPLATE_PATH" && -f "$TEMPLATE_PATH" ]]; then TEMPLATE_PRESENT=1; fi
msg_ok "Found template ${TEMPLATE}"

echo_settings

PLAN="Create a NEW container with these settings?

CTID ${NEW_CTID} (${CT_HOSTNAME}) · ${CORES} cores · ${MEMORY} MiB RAM · ${SWAP} MiB swap
Root disk: ${ROOTFS_GB} GiB on ${ROOT_STORAGE}
Network: ${NET0}
GPU render node: ${GPU_NODE}
Extra OVMS arguments: ${OVMS_EXTRA_ARGS:-none}

Template: ${TEMPLATE} ($([[ "$TEMPLATE_PRESENT" == 1 ]] && printf 'already cached' || printf 'will download to %s' "$TEMPLATE_STORAGE"))
Model: ${OVMS_MODEL_NAME} (several GB, downloaded during install)
Validation: GPU-only text and image inference; setup stops on failure and never switches to CPU.

Nothing is created or downloaded until you confirm. Existing guests are not modified."
if ! whiptail --backtitle "$BACKTITLE" --title "CONFIRM SETTINGS" \
  --yes-button "Create LXC" --no-button "Cancel" --scrolltext --yesno "$PLAN" 22 80; then
  exit_script
fi
printf '%s%sCreating an OVMS LXC using the above %s settings%s\n' "$ICON_GO" "$BOLD$BL" "$MODE" "$CL"

if (( TEMPLATE_PRESENT == 0 )); then
  msg_info "Downloading Ubuntu template ${TEMPLATE}"
  run_quiet pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
  TEMPLATE_PATH="$(pvesm path "$TEMPLATE_VOL" 2>/dev/null || true)"
  [[ -n "$TEMPLATE_PATH" && -f "$TEMPLATE_PATH" ]] || die "Template download completed but the archive is missing from ${TEMPLATE_STORAGE}."
  msg_ok "Downloaded Ubuntu template to ${TEMPLATE_STORAGE}"
fi

ROOT_PASSWORD="$(openssl rand -hex 20)"

msg_info "Creating LXC container ${NEW_CTID}"
run_quiet pct create "$NEW_CTID" "$TEMPLATE_VOL" \
  --description "OpenVINO Model Server; personal helper v${HELPER_VERSION}; model ${OVMS_MODEL_NAME}" \
  --features nesting=1,keyctl=1 \
  --ostype ubuntu \
  --hostname "$CT_HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${ROOT_STORAGE}:${ROOTFS_GB}" \
  --net0 "$NET0" \
  --unprivileged 1 \
  --onboot 1
CTID="$NEW_CTID"
CT_TOUCHED=1

msg_ok "Created LXC container ${CTID}"

msg_info "Starting LXC container"
run_quiet pct start "$CTID"
wait_for_ct "$CTID" || die "CT ${CTID} did not become ready."
# Set the password over stdin so it never appears in the host process list.
printf 'root:%s\n' "$ROOT_PASSWORD" | pct exec "$CTID" -- chpasswd
msg_ok "Started LXC container"

install_ovms "$CTID"

print_install_summary "$CTID" "$CT_HOSTNAME" "$ROOT_PASSWORD"
