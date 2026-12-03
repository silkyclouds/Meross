#!/bin/zsh
# Pairs every device in pairing mode, one after another, so a whole power
# strip of freshly reset devices can be converted in one run.
#
# Each device gets its broker account as soon as the Mac is back home,
# because a device refused by the broker wipes its Wi-Fi after a few minutes.
# Naming and rooms come later, through the hook, once every device is online.

BATCH_IDLE_SECONDS="${BATCH_IDLE_SECONDS:-600}"
BATCH_MAX_ATTEMPTS=3

# Pairs one access point and registers its broker account. Succeeds only when
# both are confirmed. Every device whose MAC was read gets a line
# "access point<TAB>mac<TAB>uuid<TAB>status" in $BATCH_FILE, status being
# ok, no-account or unconfirmed, so none is lost from sight.
# $1 access point, $2 home address prefix
batch_pair_one() {
  local access_point="$1" home_prefix="$2"
  ui_section "Device $access_point"
  FRIENDLY_NAME="Meross ${access_point##*_}"
  REPORT="$BATCH_DIR/$access_point-$(date +%H%M%S).txt"

  pair_access_point "$access_point" "$home_prefix"
  if [[ "$(home_address_prefix)" != "$home_prefix" ]] \
    && ! wifi_restore "$home_prefix" >/dev/null; then
    ui_error "The Mac did not get its usual network back. Stopping."
    return 2
  fi
  [[ -n "$DEVICE_MAC" ]] || { batch_sound Basso; ui_warn "Could not read the identity of $access_point"; return 1; }

  # The account is harmless if programming failed, and vital if it worked
  # without saying so: create it whenever the MAC is known.
  ui_wait_for 120 "waiting for the network" \
    nc -z -G 3 "$BROKER_HOST" "$BROKER_PORT" >/dev/null 2>&1 \
    || ui_warn "The broker is not reachable yet, trying the account anyway."
  if ! register_credentials "$DEVICE_MAC" "$FRIENDLY_NAME"; then
    batch_record "$access_point" no-account
    ui_warn "$access_point has no account: it will drop off and blink again, it is retried then."
    return 1
  fi
  if (( ! DEVICE_PROGRAMMED )); then
    batch_record "$access_point" unconfirmed
    ui_warn "$access_point may not be programmed, retried if it still blinks."
    return 1
  fi
  [[ -z "$DEVICE_UUID" ]] && ui_warn "UUID not read for $DEVICE_MAC, find it by its MAC later."
  batch_record "$access_point" ok
  ui_ok "$access_point paired as $DEVICE_MAC"
}

# Records the outcome and plays a sound, so the user can leave the Mac: one
# chime when a device is done, a low tone when it must be reset again.
# $1 access point, $2 status
batch_record() {
  print -r -- "$1"$'\t'"$DEVICE_MAC"$'\t'"$DEVICE_UUID"$'\t'"$2" >> "$BATCH_FILE"
  batch_sound "$([[ "$2" == ok ]] && print Glass || print Basso)"
}

# $1 system sound name; silent where the sound is missing
batch_sound() {
  local file="/System/Library/Sounds/$1.aiff"
  [[ -f "$file" ]] && /usr/bin/afplay "$file" &!
}

# Picks, among the access points given, the one tried least so far, so a
# failing device does not hold the others back while their pairing mode runs
# out. Done devices and those out of attempts are skipped.
batch_next() {
  local candidate best="" best_tries=$BATCH_MAX_ATTEMPTS tries
  for candidate in "$@"; do
    [[ -z "$candidate" ]] && continue
    tries=${BATCH_ATTEMPTS[$candidate]:-0}
    (( tries < best_tries )) && { best="$candidate"; best_tries=$tries; }
  done
  [[ -n "$best" ]] && print -r -- "$best"
}

# Watches for access points until none has appeared for BATCH_IDLE_SECONDS.
batch_run() {
  typeset -gA BATCH_ATTEMPTS=()
  local home_prefix next last_seen=$SECONDS paired=0 outcome=0
  local -a visible

  home_prefix=$(home_address_prefix)
  if [[ -z "$home_prefix" || "$home_prefix" == 10.10 ]]; then
    ui_error "Connect the Mac to the usual Wi-Fi network first."
    return 1
  fi
  BATCH_DIR="$STATE_DIR/batch-$(date +%Y%m%d-%H%M)"
  BATCH_FILE="$BATCH_DIR/paired.tsv"
  mkdir -p "$BATCH_DIR"
  # Interrupted while attached to a device, the Mac must not stay off the network.
  # Subshells inherit the trap; only the main shell brings the Mac home.
  trap '(( ZSH_SUBSHELL )) && exit 130; print -r -- ""; wifi_restore "$home_prefix" >/dev/null; exit 130' INT TERM HUP

  ui_section "Batch"
  ui_info "Plug the devices in and hold each button until it blinks amber and green."
  ui_info "A device stays in pairing mode about ten minutes: reset it again if it stops blinking."

  while (( SECONDS - last_seen < BATCH_IDLE_SECONDS )); do
    visible=("${(@f)$(wifi_list_access_points "$SCANNER" "$DEVICE_AP_PATTERN")}")
    if ! next=$(batch_next "${visible[@]}"); then
      printf "\r   %d paired, waiting for another device (Ctrl-C to stop)..." "$paired" >&2
      sleep 10
      continue
    fi
    print -r -- "" >&2
    last_seen=$SECONDS
    (( BATCH_ATTEMPTS[$next]++ ))
    # A device that lost its account comes back under the same name and is
    # retried, until the attempts run out.
    batch_pair_one "$next" "$home_prefix"
    case $? in
      0) BATCH_ATTEMPTS[$next]=$BATCH_MAX_ATTEMPTS; (( paired++ )) ;;
      2) outcome=1; break ;;
    esac
    last_seen=$SECONDS
  done

  print -r -- "" >&2
  if [[ "$(home_address_prefix)" != "$home_prefix" ]]; then
    wifi_restore "$home_prefix" >/dev/null || ui_warn "The Mac is not back on its usual network."
  fi
  ui_section "Done"
  ui_info "$paired device(s) paired, listed in $BATCH_FILE"
  return $outcome
}
