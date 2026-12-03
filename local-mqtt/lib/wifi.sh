#!/bin/zsh
# Wi-Fi scanning and joining on macOS.
#
# The `airport` binary was removed from macOS, and `system_profiler` redacts
# network names unless Location Services are granted, so scanning goes through
# CoreWLAN via a small Swift program. The device access point can only be
# reached by leaving the home network, which is why the caller must gather
# every answer it needs before switching.

WIFI_INTERFACE="${WIFI_INTERFACE:-en0}"

# Scans once. Prints "rssi<TAB>ssid" per line, strongest first.
wifi_scan() {
  local scanner="$1"
  timeout 60 /usr/bin/swift "$scanner" 2>/dev/null
}

# Scans until at least $2 networks are visible, because macOS returns partial
# results when scans run back to back.
# $1 scanner path, $2 minimum count, $3 attempts
wifi_scan_until() {
  local scanner="$1" minimum="${2:-2}" attempts="${3:-8}"
  local result count attempt

  for (( attempt = 1; attempt <= attempts; attempt++ )); do
    result=$(wifi_scan "$scanner")
    count=$(print -r -- "$result" | grep -c . )
    if (( count >= minimum )); then
      print -r -- "$result"
      return 0
    fi
    sleep 5
  done

  print -r -- "$result"
  return 1
}

# Looks for an access point whose name matches a pattern, rescanning until it
# shows up. Devices leave pairing mode on their own after about ten minutes,
# so the user often has to press the button while this runs.
# $1 scanner, $2 pattern, $3 attempts, $4 seconds between attempts
wifi_find_access_point() {
  local scanner="$1" pattern="$2" attempts="${3:-30}" delay="${4:-6}"
  local attempt found

  for (( attempt = 1; attempt <= attempts; attempt++ )); do
    found=$(wifi_scan "$scanner" | awk -F'\t' '{print $2}' | grep -iE "$pattern" | head -1)
    if [[ -n "$found" ]]; then
      print -r -- "$found"
      return 0
    fi
    printf "\r   scanning, attempt %d of %d..." "$attempt" "$attempts" >&2
    sleep "$delay"
  done

  print -r -- "" >&2
  return 1
}

# Prints every visible access point whose name matches a pattern, once each.
# $1 scanner, $2 pattern
wifi_list_access_points() {
  wifi_scan "$1" | awk -F'\t' '{print $2}' | grep -iE "$2" | sort -u
}

# Joins a network and waits for an address in the expected range.
# $1 ssid, $2 address prefix to wait for, $3 password (optional)
wifi_join() {
  local ssid="$1" expect="$2" password="${3:-}" attempt address

  if [[ -n "$password" ]]; then
    /usr/sbin/networksetup -setairportnetwork "$WIFI_INTERFACE" "$ssid" "$password" >/dev/null 2>&1
  else
    /usr/sbin/networksetup -setairportnetwork "$WIFI_INTERFACE" "$ssid" >/dev/null 2>&1
  fi

  for (( attempt = 1; attempt <= 20; attempt++ )); do
    address=$(/usr/sbin/ipconfig getifaddr "$WIFI_INTERFACE" 2>/dev/null)
    [[ "$address" == "$expect".* ]] && { print -r -- "$address"; return 0; }
    sleep 2
  done

  print -r -- "${address:-}"
  return 1
}

# Waits until a host answers on TCP. Every device access point uses the same
# subnet, so macOS can reuse the previous lease and report an address before
# the new link carries traffic.
# $1 host, $2 port, $3 seconds
wifi_wait_reachable() {
  local host="$1" port="$2" seconds="$3" waited
  for (( waited = 0; waited < seconds; waited += 2 )); do
    /usr/bin/nc -z -G 2 "$host" "$port" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# Prints what the Mac sees of the link to a device: address, network, ARP,
# route, and whether a system client (nc, ping, curl) reaches it. Comparing
# these with node tells a dead link from a block on node alone.
# $1 device address
wifi_diagnose() {
  local host="$1"
  print -r -- "[$(date '+%H:%M:%S')] link check for $host"
  print -r -- "  address: $(/usr/sbin/ipconfig getifaddr "$WIFI_INTERFACE" 2>&1)"
  /usr/sbin/ipconfig getsummary "$WIFI_INTERFACE" 2>/dev/null \
    | grep -E '^ *(SSID|Router|LinkStatusActive) ' | sed 's/^ */  /'
  print -r -- "  arp: $(/usr/sbin/arp -n "$host" 2>&1)"
  /sbin/route -n get "$host" 2>&1 | grep -E 'interface|gateway|flags' | sed 's/^ */  route /'
  /usr/bin/nc -z -G 2 "$host" 80 >/dev/null 2>&1 && print -r -- "  nc port 80: open" || print -r -- "  nc port 80: closed"
  /sbin/ping -c 1 -t 2 "$host" >/dev/null 2>&1 && print -r -- "  ping: answers" || print -r -- "  ping: silent"
  print -r -- "  curl /config: HTTP $(/usr/bin/curl -s -o /dev/null -m 4 -w '%{http_code}' -X POST "http://$host/config" 2>&1)"
}

# Joins a device access point and waits until the device itself answers,
# cycling the radio once when the first join leaves a dead link.
# $1 ssid, $2 expected prefix, $3 device address
wifi_join_device() {
  local ssid="$1" expect="$2" device="$3"
  wifi_join "$ssid" "$expect" >/dev/null && wifi_wait_reachable "$device" 80 20 && return 0
  /usr/sbin/networksetup -setairportpower "$WIFI_INTERFACE" off >/dev/null 2>&1
  sleep 3
  /usr/sbin/networksetup -setairportpower "$WIFI_INTERFACE" on >/dev/null 2>&1
  sleep 3
  wifi_join "$ssid" "$expect" >/dev/null && wifi_wait_reachable "$device" 80 30
}

# Removes a device access point from the preferred networks, so cycling the
# radio cannot rejoin it while other devices still broadcast. Best effort:
# some macOS versions want an administrator for this.
# $1 ssid
wifi_forget() {
  /usr/sbin/networksetup -removepreferredwirelessnetwork "$WIFI_INTERFACE" "$1" >/dev/null 2>&1
  return 0
}

# Returns to the usual network. Cycling the radio is more reliable than asking
# for a specific network, because macOS reconnects to its preferred one and we
# never hold the home Wi-Fi password.
# $1 address prefix that marks a successful return
wifi_restore() {
  local expect="$1" attempt address

  /usr/sbin/networksetup -setairportpower "$WIFI_INTERFACE" off >/dev/null 2>&1
  sleep 3
  /usr/sbin/networksetup -setairportpower "$WIFI_INTERFACE" on >/dev/null 2>&1

  for (( attempt = 1; attempt <= 30; attempt++ )); do
    address=$(/usr/sbin/ipconfig getifaddr "$WIFI_INTERFACE" 2>/dev/null)
    [[ "$address" == "$expect".* ]] && { print -r -- "$address"; return 0; }
    sleep 2
  done

  print -r -- "${address:-none}"
  return 1
}
