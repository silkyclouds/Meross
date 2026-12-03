#!/bin/zsh
# Saved answers for unattended pairing, and the Wi-Fi password kept in the
# macOS keychain, so a second device needs nothing typed but its name.

KEYCHAIN_SERVICE="meross-local-wifi"
SETTINGS_KEYS=(BROKER_HOST BROKER_PORT WIFI_SSID PAIRING_HOOK HA_GATEWAY)

# Reads KEY=value lines from the settings file into the known variables.
# The file is parsed, never sourced, so it cannot run anything.
# $1 settings file
settings_load() {
  local file="$1" line key value
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == \#* || "$line" != *=* ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    value="${value%%[[:space:]]\#*}"
    while [[ "$value" == *[[:space:]] ]]; do value="${value%?}"; done
    value="${value#\"}"
    value="${value%\"}"
    [[ "$value" == "~/"* ]] && value="$HOME/${value#\~/}"
    (( ${SETTINGS_KEYS[(Ie)$key]} )) && typeset -g "$key=$value"
  done < "$file"
  return 0
}

# Prints the saved settings file template, for the user to fill in.
settings_print_template() {
  cat <<TEMPLATE
   Create $1 with, one per line:

     BROKER_HOST=<broker IP>
     BROKER_PORT=8883
     WIFI_SSID=<2.4 GHz network the devices join>
     HA_GATEWAY=<Home Assistant WebSocket gateway URL, optional>
     PAIRING_HOOK=<executable run after pairing, optional>
TEMPLATE
}

# Prints the Wi-Fi password for $1 from the keychain. When it is missing,
# asks for it once through the keychain prompt so it never appears in argv.
settings_wifi_password() {
  local ssid="$1" password
  password=$(/usr/bin/security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$ssid" -w 2>/dev/null)
  if [[ -z "$password" ]]; then
    print -r -- "   The password for $ssid is not in the keychain yet. Type it twice:" >&2
    /usr/bin/security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$ssid" \
      -T /usr/bin/security -w >&2 || return 1
    password=$(/usr/bin/security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$ssid" -w 2>/dev/null)
  fi
  [[ -n "$password" ]] || return 1
  print -r -- "$password"
}

# Writes KEY=value into the settings file, replacing an existing line.
# $1 key, $2 value, $3 settings file
settings_save() {
  local key="$1" value="$2" file="$3" line
  local -a kept
  [[ -f "$file" ]] && while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == "$key="* ]] || kept+=("$line")
  done < "$file"
  kept+=("$key=$value")
  print -rl -- "${kept[@]}" > "$file"
  chmod 600 "$file"
}
