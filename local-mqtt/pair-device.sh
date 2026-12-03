#!/bin/zsh
# Moves one Meross or Refoss device from the vendor cloud to a private MQTT
# broker, from a Mac, without soldering or reflashing.
#
# Run it with no arguments and answer the questions. See README.md for what it
# needs and what it changes.

set -u

SCRIPT_DIR="${0:A:h}"
source "$SCRIPT_DIR/lib/ui.sh"
source "$SCRIPT_DIR/lib/wifi.sh"
source "$SCRIPT_DIR/lib/broker.sh"
source "$SCRIPT_DIR/lib/device.sh"
source "$SCRIPT_DIR/lib/homeassistant.sh"
source "$SCRIPT_DIR/lib/settings.sh"
source "$SCRIPT_DIR/lib/hook.sh"
source "$SCRIPT_DIR/lib/batch.sh"

CLI="$SCRIPT_DIR/../packages/cli/dist/meross.js"
SCANNER="$SCRIPT_DIR/scan-networks.swift"
STATE_DIR="${MEROSS_STATE_DIR:-$HOME/.meross-local}"
KEY_FILE="$STATE_DIR/shared-key"
CERT_DIR="$STATE_DIR/certificates"
REPORT="$STATE_DIR/last-pairing.txt"
CONFIG_FILE="$STATE_DIR/config"
AUTO=0

DEVICE_AP_PATTERN='^(meross|refoss)'
DEVICE_AP_ADDRESS='10.10.10.1'
USER_ID=0

check_requirements() {
  local missing=0
  for tool in node openssl swift nc python3; do
    command -v "$tool" >/dev/null 2>&1 || { ui_error "$tool is required"; missing=1; }
  done
  if [[ ! -f "$CLI" ]]; then
    ui_error "CLI not built. Run 'npm install && npm run build' at the repository root."
    missing=1
  fi
  (( missing )) && exit 1
}

# One shared key per household, so every device ends up with the same one and
# the integration only has to be told about it once.
load_or_create_key() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  if [[ -f "$KEY_FILE" ]]; then
    ui_info "Reusing the shared key from $KEY_FILE"
  else
    openssl rand -hex 16 > "$KEY_FILE"
    chmod 600 "$KEY_FILE"
    ui_ok "Generated a new shared key in $KEY_FILE"
  fi
  SHARED_KEY=$(cat "$KEY_FILE")
}

# macOS Local Network privacy blocks node while system tools still connect,
# and the error, EHOSTUNREACH, looks like a dead link. Test it before the
# Mac leaves the network. $1 host, $2 port
node_reaches_local_network() {
  local code
  code=$(node -e "const s=require('net').connect(+process.argv[2],process.argv[1]);
    s.setTimeout(4000,()=>{console.log('TIMEOUT');process.exit()});
    s.on('connect',()=>{console.log('OK');process.exit()});
    s.on('error',e=>{console.log(e.code);process.exit()})" "$1" "$2" 2>&1)
  [[ "$code" == OK ]] && return 0
  ui_error "node cannot reach $1:$2 ($code), while the system can."
  ui_info "macOS is blocking local network access. In System Settings, Privacy and Security,"
  ui_info "Local Network, turn on the app running this script (Terminal), then run it again."
  return 1
}

prepare_broker() {
  ui_section "Broker"
  if [[ -z "${BROKER_HOST:-}" ]]; then
    printf "Broker address the device should report to (IP): "
    read BROKER_HOST
    printf "TLS port [8883]: "
    read BROKER_PORT
  fi
  BROKER_PORT="${BROKER_PORT:-8883}"

  if broker_tls_is_open "$BROKER_HOST" "$BROKER_PORT"; then
    ui_ok "TLS listener reachable on $BROKER_HOST:$BROKER_PORT"
    node_reaches_local_network "$BROKER_HOST" "$BROKER_PORT" || exit 1
    return 0
  fi

  ui_warn "No TLS listener on $BROKER_HOST:$BROKER_PORT. The firmware only speaks mqtts."
  if ! ui_confirm "Set it up now?" y; then
    ui_info "Nothing changed. Enable TLS yourself and run this again."
    exit 0
  fi

  broker_create_certificates "$CERT_DIR" "$BROKER_HOST" \
    && ui_ok "Certificates created in $CERT_DIR" \
    || { ui_error "Certificate creation failed"; exit 1; }

  if ui_confirm "Is the broker the Mosquitto add-on of Home Assistant?" y; then
    printf "SSH target for Home Assistant [root@%s]: " "$BROKER_HOST"
    read HA_SSH
    HA_SSH="${HA_SSH:-root@$BROKER_HOST}"
    ui_info "Installing certificates and restarting the add-on..."
    if broker_enable_tls_homeassistant "$HA_SSH" "$CERT_DIR"; then
      ui_wait_for 60 "waiting for the TLS listener" broker_tls_is_open "$BROKER_HOST" "$BROKER_PORT" \
        && ui_ok "TLS is now active" \
        || { ui_error "The listener did not come up. Check the add-on log."; exit 1; }
    else
      ui_error "Could not configure the add-on over SSH"
      exit 1
    fi
  else
    broker_print_manual_instructions "$CERT_DIR" "<device MAC with colons>"
    exit 0
  fi
}

# The firmware authenticates with its MAC address as the username, and colons
# cannot be stored in a mosquitto password file. On Home Assistant the account
# goes in as a Home Assistant user instead, which the add-on also accepts.
register_credentials() {
  local mac="$1" name="$2"
  local password
  password=$(broker_expected_password "$mac" "$SHARED_KEY" "$USER_ID")

  ui_section "Credentials"
  ui_info "The device will authenticate as $mac"

  if [[ -n "${HA_GATEWAY:-}" ]]; then
    :
  elif [[ -z "${HA_SSH:-}" ]]; then
    printf "Home Assistant WebSocket gateway URL (blank to skip): "
    read HA_GATEWAY
  else
    HA_GATEWAY="${HA_GATEWAY:-http://$BROKER_HOST:9600/ha/ws}"
  fi

  if [[ -z "${HA_GATEWAY:-}" ]]; then
    ui_warn "Skipped. Create an account named $mac on your broker before it connects."
    return 0
  fi

  if broker_register_homeassistant_user "${HA_SSH:-}" "$HA_GATEWAY" "$mac" "$password" "$name"; then
    ui_ok "Account created for $mac"
  else
    ui_warn "Could not create the account automatically. Create it manually for $mac."
    return 1
  fi
}

# Reads the device identity, retrying while logging the state of the link
# before each try, so a failure says where it breaks.
read_device_info_logged() {
  local attempt output rc
  for (( attempt = 1; attempt <= 4; attempt++ )); do
    wifi_diagnose "$DEVICE_AP_ADDRESS"
    output=$(node "$CLI" info --ip "$DEVICE_AP_ADDRESS" 2>&1)
    rc=$?
    print -r -- "  node info, try $attempt: exit $rc"
    (( rc == 0 )) && { print -r -- "$output"; return 0; }
    print -r -- "$output" | sed 's/^/    /'
    sleep 4
  done
  return 1
}

configure_device() {
  local ssid="$1" wifi_password="$2" friendly_name="$3"

  {
    print -r -- "Pairing report, $(date '+%Y-%m-%d %H:%M')"
    print -r -- "Target network: $ssid    Broker: $BROKER_HOST:$BROKER_PORT"
    print -r -- ""
    print -r -- "-- Device --"
    read_device_info_logged
    print -r -- ""
    print -r -- "-- Applying configuration --"
    node "$CLI" setup --ip "$DEVICE_AP_ADDRESS" \
      --wifi-ssid "$ssid" --wifi-pass "$wifi_password" \
      --mqtt "mqtts://$BROKER_HOST:$BROKER_PORT" \
      --key "$SHARED_KEY" --user "$USER_ID" --set-time --quiet 2>&1
    print -r -- "Exit code: $?"
    print -r -- ""
    print -r -- "-- Key check --"
    if node "$CLI" info --ip "$DEVICE_AP_ADDRESS" --key "$SHARED_KEY" >/dev/null 2>&1; then
      print -r -- "The device answers to the new key, so the registered password matches."
    else
      print -r -- "The device no longer answers, which is expected once it reboots."
    fi
    print -r -- ""
    print -r -- "Name chosen for this device: $friendly_name"
  } | tee "$REPORT"
}

# Asks for the device name, and in auto mode its room, before the Mac leaves
# the network, since nothing can be asked of the hook afterwards.
ask_device_identity() {
  ui_section "Device"
  if (( AUTO )) && ! hook_available; then
    ui_warn "No usable PAIRING_HOOK in $CONFIG_FILE: the room is not asked and nothing is added for you."
  fi
  if (( AUTO )) && hook_available; then
    hook_choose_area || exit 1
    printf "What is plugged into it (for example: kettle): "
    read APPLIANCE
    [[ -z "$APPLIANCE" ]] && { ui_error "A name is needed"; exit 1; }
    FRIENDLY_NAME="$AREA_LABEL $APPLIANCE"
  else
    printf "Friendly name for this device (used in your home automation): "
    read FRIENDLY_NAME
    FRIENDLY_NAME="${FRIENDLY_NAME:-Meross device}"
  fi
  ui_info "The device will be called: $FRIENDLY_NAME"
}

# Lets the user pick the 2.4 GHz network from a scan. Sets TARGET_SSID.
scan_for_network() {
  ui_info "Scanning. Everything is asked now, because the Mac has to leave this network later."
  local networks
  networks=$(wifi_scan_until "$SCANNER" 2 8)
  [[ -z "$networks" ]] && { ui_error "Scan returned nothing. Grant Location Services to your terminal."; exit 1; }

  local -a entries
  entries=("${(@f)$(print -r -- "$networks" | awk -F'\t' '{printf "%s\t%s dBm\n", $2, $1}')}")
  TARGET_SSID=$(ui_choose "Which network should the device join? It must be 2.4 GHz." "${entries[@]}") || exit 1
  ui_info "Chosen: $TARGET_SSID"
}

# Sets TARGET_SSID and WIFI_PASSWORD. In auto mode both are saved after the
# first run: the network in the settings file, the password in the keychain.
choose_network() {
  ui_section "Wi-Fi"
  if (( ! AUTO )); then
    scan_for_network
    WIFI_PASSWORD=$(ui_read_secret "Password for $TARGET_SSID (hidden):")
    (( ${#WIFI_PASSWORD} < 8 )) && { ui_error "A Wi-Fi password is at least 8 characters"; exit 1; }
    return 0
  fi

  if [[ -z "${WIFI_SSID:-}" ]]; then
    scan_for_network
    settings_save WIFI_SSID "$TARGET_SSID" "$CONFIG_FILE"
  else
    TARGET_SSID="$WIFI_SSID"
  fi
  WIFI_PASSWORD=$(settings_wifi_password "$TARGET_SSID") \
    || { ui_error "No password for $TARGET_SSID"; exit 1; }
  ui_ok "Using $TARGET_SSID, password from the keychain"
}

# Finds one device access point and pairs it, or stops the script.
pair_over_access_point() {
  ui_section "Pairing"
  ui_info "Plug the device in. A new one is ready; a used one needs its button held"
  ui_info "until it blinks amber and green."
  local access_point
  access_point=$(wifi_find_access_point "$SCANNER" "$DEVICE_AP_PATTERN" 30 6) \
    || { ui_error "No device access point appeared"; exit 1; }
  ui_ok "Found $access_point"
  pair_access_point "$access_point" "$(home_address_prefix)" \
    || [[ -n "$DEVICE_MAC" ]] || exit 1
}

# The first two octets of the current address, used to recognise home.
home_address_prefix() {
  /usr/sbin/ipconfig getifaddr "$WIFI_INTERFACE" 2>/dev/null | cut -d. -f1-2
}

# Joins one device access point, reads its identity, programs it, and returns
# to the home network. Sets DEVICE_MAC, DEVICE_UUID and DEVICE_PROGRAMMED.
# Fails only when the device was not programmed: a slow return home is a
# warning, because the caller still has to register the account.
# $1 access point name, $2 home address prefix
pair_access_point() {
  local access_point="$1" home_prefix="$2" identity
  DEVICE_MAC="" DEVICE_UUID="" DEVICE_PROGRAMMED=0

  ui_info "Joining $access_point. This machine loses internet for a minute."
  if ! wifi_join_device "$access_point" "10.10.10" "$DEVICE_AP_ADDRESS"; then
    ui_error "$access_point gave an address but the device does not answer"
    wifi_restore "$home_prefix" >/dev/null
    return 1
  fi

  # Read while still attached: the device is unreachable once it reboots.
  identity=$(node "$CLI" info --ip "$DEVICE_AP_ADDRESS" 2>/dev/null | sed $'s/\x1b\\[[0-9;]*m//g')
  DEVICE_MAC=$(print -r -- "$identity" | grep -oE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | head -1)
  DEVICE_UUID=$(print -r -- "$identity" | grep -oE '/appliance/[0-9a-z]+/publish' | head -1 | cut -d/ -f3)

  configure_device "$TARGET_SSID" "$WIFI_PASSWORD" "$FRIENDLY_NAME"
  grep -qx 'Exit code: 0' "$REPORT" && DEVICE_PROGRAMMED=1
  # The first read can time out; the report holds a second one.
  [[ -z "$DEVICE_MAC" ]] && DEVICE_MAC=$(sed $'s/\x1b\\[[0-9;]*m//g' "$REPORT" | grep -oE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | head -1)
  [[ -z "$DEVICE_UUID" ]] && DEVICE_UUID=$(sed $'s/\x1b\\[[0-9;]*m//g' "$REPORT" | grep -oE '/appliance/[0-9a-z]+/publish' | head -1 | cut -d/ -f3)

  ui_info "Returning to the usual network..."
  wifi_forget "$access_point"
  wifi_restore "$home_prefix" >/dev/null \
    || ui_warn "The Mac is slow to get its usual network back." >&2
  (( DEVICE_PROGRAMMED )) || { ui_error "$access_point did not accept its configuration"; return 1; }
}

main() {
  local batch=0
  case "${1:-}" in
    --auto) AUTO=1 ;;
    --batch) AUTO=1; batch=1 ;;
  esac
  print -r -- "Meross local MQTT pairing"
  check_requirements
  load_or_create_key
  if (( AUTO )); then
    settings_load "$CONFIG_FILE" || { settings_print_template "$CONFIG_FILE"; exit 1; }
    [[ -z "${BROKER_HOST:-}" ]] && { settings_print_template "$CONFIG_FILE"; exit 1; }
  fi

  if (( batch )); then
    [[ -n "${HA_GATEWAY:-}" ]] \
      || { ui_error "--batch creates each broker account on its own: set HA_GATEWAY in $CONFIG_FILE"; exit 1; }
    prepare_broker
    choose_network
    batch_run
    exit $?
  fi

  ask_device_identity
  prepare_broker
  choose_network
  pair_over_access_point

  [[ -n "$DEVICE_MAC" ]] && register_credentials "$DEVICE_MAC" "$FRIENDLY_NAME"

  ui_section "Result"
  ui_wait_for 120 "waiting for the network" \
    nc -z -G 3 "$BROKER_HOST" "$BROKER_PORT" >/dev/null 2>&1

  if (( AUTO )) && hook_available && [[ -n "$DEVICE_UUID" ]]; then
    hook_finish_device "$DEVICE_UUID" "$DEVICE_MAC" "$FRIENDLY_NAME"
  else
    wake_up_metering
    configure_home_assistant
  fi

  ui_info "Report written to $REPORT"
  ui_info "Shared key for your integration is in $KEY_FILE"
  print -r -- ""
}

# A metering device reports zeroes for everything, voltage included, until it
# has restarted once with its clock and timezone set. There is no reboot
# command in its ability list, so the power cycle has to be done by hand. The
# script at least confirms the result instead of leaving you guessing.
wake_up_metering() {
  ui_section "Metering"

  local address voltage
  address=$(node "$CLI" info --ip "$DEVICE_AP_ADDRESS" 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | tail -1)
  [[ -z "$address" ]] && { printf "Address the device took on your network (blank to skip): "; read address; }
  [[ -z "$address" ]] && return 0

  if device_metering_is_live "$address" "$SHARED_KEY"; then
    voltage=$(device_read_voltage "$address" "$SHARED_KEY")
    ui_ok "Metering already live, reading $voltage V"
    return 0
  fi

  ui_info "The device reports no voltage yet. This is expected on a first pairing."
  ui_info "Unplug it, wait a few seconds, and plug it back in."
  ui_confirm "Done?" y || { ui_warn "Skipped. Power cycle it later or readings stay at zero."; return 0; }

  if ui_wait_for 120 "waiting for metering" device_metering_is_live "$address" "$SHARED_KEY"; then
    voltage=$(device_read_voltage "$address" "$SHARED_KEY")
    ui_ok "Metering is live, reading $voltage V"
  else
    ui_warn "Still no reading. Give it a minute, then check the voltage sensor."
  fi
}

# Without this, the integration polls over HTTP and the broker stays idle while
# everything looks fine. See lib/homeassistant.sh for why.
configure_home_assistant() {
  ui_section "Home Assistant"

  if ! ui_confirm "Set the meross_lan connection protocol to mqtt now?" y; then
    ha_print_manual_steps
    return 0
  fi

  printf "Home Assistant URL [http://%s:8123]: " "$BROKER_HOST"
  read HA_URL
  HA_URL="${HA_URL:-http://$BROKER_HOST:8123}"
  HA_TOKEN=$(ui_read_secret "Long lived access token (hidden, blank to skip):")

  if [[ -z "$HA_TOKEN" ]] || ! ha_is_reachable; then
    ui_warn "No usable token, falling back to manual steps."
    ha_print_manual_steps
    return 0
  fi

  local entry_id
  entry_id=$(ha_find_entry "${DEVICE_UUID:-$FRIENDLY_NAME}")

  if [[ -z "$entry_id" ]]; then
    ui_warn "The device is not in meross_lan yet. Add it there, then set the protocol."
    ha_print_manual_steps
    return 0
  fi

  if ha_force_mqtt_protocol "$entry_id"; then
    ui_ok "Connection protocol set to mqtt"
  else
    ui_warn "Could not change it automatically."
    ha_print_manual_steps
  fi
}

main "$@"
