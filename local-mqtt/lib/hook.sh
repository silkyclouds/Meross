#!/bin/zsh
# Hands a paired device over to a home automation hook: the script owns the
# device, the hook owns the home (rooms, integration, energy tracking).
#
# A hook is any executable answering four calls:
#   areas                          lines of "area_id<TAB>label"
#   integrate UUID MAC NAME AREA   add the device, exit 0 when done; a device
#                                  already known keeps its entity ids
#   voltage UUID                   print the mains voltage; exit 3 if the
#                                  device does not meter, 1 if no reading yet
#   finish UUID MAC NAME ROOM      energy tracking and bookkeeping (ROOM is
#                                  the room name, AREA above is its id)
# After a batch run, "name UUID NAME AREA" and "blink UUID" are called by hand
# to identify and name each device; this script does not use them.
# It receives HA_GATEWAY and MEROSS_SHARED_KEY_FILE in its environment.

hook_available() {
  [[ -n "${PAIRING_HOOK:-}" && -x "$PAIRING_HOOK" ]]
}

hook_call() {
  HA_GATEWAY="${HA_GATEWAY:-}" MEROSS_SHARED_KEY_FILE="$KEY_FILE" "$PAIRING_HOOK" "$@"
}

# Lets the user pick an existing room. Sets AREA_ID and AREA_LABEL.
hook_choose_area() {
  local listing chosen id label
  local -a ids labels

  listing=$(hook_call areas) || { ui_error "The hook could not list the rooms"; return 1; }
  while IFS=$'\t' read -r id label; do
    [[ -z "$id" ]] && continue
    ids+=("$id")
    labels+=("$label")
  done <<< "$listing"

  chosen=$(ui_choose "Which room is the device in?" "${labels[@]}") || return 1
  AREA_ID="${ids[${labels[(ie)$chosen]}]}"
  AREA_LABEL="$chosen"
}

# Waits for a plausible mains voltage reported through the hook.
hook_metering_is_live() {
  local voltage
  voltage=$(hook_call voltage "$1" 2>/dev/null) || return 1
  [[ -n "$voltage" ]] && (( ${voltage%.*} > 80 ))
}

# Runs integrate, the power cycle if metering is still asleep, then finish.
# $1 uuid, $2 mac, $3 device name
hook_finish_device() {
  local uuid="$1" mac="$2" name="$3" voltage rc

  ui_section "Home automation"
  ui_info "Adding $name to $AREA_LABEL..."
  hook_call integrate "$uuid" "$mac" "$name" "$AREA_ID" \
    || { ui_error "The hook could not add the device. See its output above."; return 1; }
  ui_ok "Device added"

  ui_section "Metering"
  hook_call voltage "$uuid" >/dev/null 2>&1
  rc=$?
  if (( rc == 3 )); then
    ui_info "This device does not meter energy, nothing to wake up."
  elif ui_wait_for 60 "waiting for a reading" hook_metering_is_live "$uuid"; then
    ui_ok "Metering already live"
  else
    ui_info "No voltage yet. Unplug the device, wait five seconds, plug it back in."
    ui_confirm "Done?" y
    if ui_wait_for 180 "waiting for metering" hook_metering_is_live "$uuid"; then
      voltage=$(hook_call voltage "$uuid" 2>/dev/null)
      ui_ok "Metering is live, reading $voltage V"
    else
      ui_warn "Still no reading. Check the voltage sensor in a few minutes."
    fi
  fi

  hook_call finish "$uuid" "$mac" "$name" "$AREA_LABEL" \
    && ui_ok "Bookkeeping done" \
    || ui_warn "The hook could not finish. See its output above."
}
