# Pairing a Meross device with a private MQTT broker, from a Mac

This folder adds a guided script on top of the `meross` CLI. It takes one
Meross or Refoss device from the vendor cloud to your own MQTT broker, and it
does the parts that are easy to get wrong: the TLS listener, the certificates,
and the account the firmware expects.

No soldering, no reflashing. The device keeps its own firmware; only the broker
it reports to changes.

## Why a script

The CLI already does the hard work. What took a long afternoon was everything
around it:

- the broker needs a TLS listener, because the firmware only speaks `mqtts`;
- the certificate must carry the broker address as its common name, and its
  authority must use a different one, or Mosquitto rejects it;
- the firmware authenticates as its own MAC address, **colons included**, and
  a colon cannot be stored in a mosquitto password file, so the obvious way of
  declaring the account silently never works;
- a device that fails to authenticate wipes its Wi-Fi settings and goes back to
  pairing mode, which looks exactly like a hardware failure;
- pairing mode ends on its own after about ten minutes;
- macOS can no longer scan Wi-Fi from the command line the way guides assume.

Each of those costs a round trip to the device. The script removes them.

## What it does

1. Checks that the tools are present and the CLI is built.
2. Creates one shared signing key per household, stored in
   `~/.meross-local/shared-key`, and reuses it for every later device.
3. Asks for a friendly name for the device.
4. Tests the broker for a TLS listener. If there is none, it offers to create
   a local certificate authority and a server certificate, install them, and
   turn the listener on. This is optional and you can decline.
5. Scans for Wi-Fi networks and lets you pick the one the device should join,
   with signal strength shown. Everything is asked before the Mac leaves the
   network, because it cannot scan while attached to the device.
6. Waits for the device access point to appear, rescanning while you hold the
   button, instead of giving up if the device is not already in pairing mode.
7. Joins the device, reads its identity, writes the Wi-Fi settings, the broker
   address, and the device clock and timezone.
8. Verifies that the device accepted the new key, so you learn immediately
   whether the password you registered will match.
9. Returns the Mac to its usual network.
10. Registers the device account on the broker.
11. Shows a progress bar while waiting for the device to report, and writes a
    report to `~/.meross-local/last-pairing.txt`.

The Wi-Fi password is typed without echo, is never written to disk, and never
appears in the report.

## Requirements

- macOS, with Location Services granted to your terminal. Without it, Wi-Fi
  scanning returns nothing, and the script says so instead of failing oddly.
- `node` 18 or later, `openssl`, `swift`, `nc`. All but Node ship with macOS.
- The CLI built once at the repository root:

      npm install
      npm run build

- An MQTT broker you control, reachable from the device network.
- The device within reach, and its button accessible.

If your broker is the Mosquitto add-on of Home Assistant, the script can do the
TLS setup and the account for you over SSH. For any other broker it prints the
configuration to apply and stops, changing nothing.

## Usage

    ./local-mqtt/pair-device.sh

Answer the questions. Expect the Mac to lose its network for a minute or two
while it talks to the device.

To pair a second device, run it again. The shared key is reused, so every
device ends up with the same one and your integration only needs to know it
once.

## Unattended mode

Once the first device works, the next ones need only a room and a name:

    ./local-mqtt/pair-device.sh --auto

It reads `~/.meross-local/config`, one `KEY=value` per line. The file is
parsed, never sourced:

    BROKER_HOST=<broker IP>
    BROKER_PORT=8883
    WIFI_SSID=<2.4 GHz network>
    HA_GATEWAY=<WebSocket gateway URL>
    PAIRING_HOOK=<executable>

`WIFI_SSID` left empty is asked once and saved. `HA_GATEWAY` is optional and
creates the broker account. `PAIRING_HOOK` is optional, see below.

The Wi-Fi password is asked once through the macOS keychain prompt and read
from the keychain afterwards, so it is never written to a file. It is still
handed to the CLI as an argument while the device is programmed.

What is left to do by hand is physical: plug the device in (hold its button
if it was used before), and unplug it once at the end if the metering is
still asleep.

### A whole power strip at once

    ./local-mqtt/pair-device.sh --batch

Plug several devices in and reset each one. The script watches for their
access points and pairs them one after another, returning home between two
devices to register the broker account straight away: a device the broker
refuses wipes its Wi-Fi after a few minutes. It stops after ten minutes with
no new device (`BATCH_IDLE_SECONDS`), or on Ctrl-C, which brings the Mac back
home first. Each device is listed in
`~/.meross-local/batch-<date>/paired.tsv`; nothing is added to Home Assistant
yet. A device whose account could not be created drops off, blinks again and
is retried, up to three attempts.

Pairing mode lasts about ten minutes per device, so a device reset early may
give up before its turn: reset it again, the script is still watching.

Naming comes afterwards, one device at a time: the hook's `blink` makes it
click so you can tell which one it is, and `name` gives it its room and name.
Moving the device from the strip to its appliance is the power cycle that
wakes the metering up.

### The pairing hook

Your home automation side is a separate executable, so this script knows
nothing about your rooms or your dashboards. It is called with:

    areas                          print "area_id<TAB>name" lines
    integrate UUID MAC NAME AREA   add the device to your integration
    voltage UUID                   print the mains voltage; exit 3 if the
                                   device does not meter, 1 if no reading yet
    finish UUID MAC NAME ROOM      energy tracking and bookkeeping
    name UUID NAME AREA            rename and place a device already added
    blink UUID                     switch the outlet off and on to find it

`AREA` is the id printed by `areas`, `ROOM` its name. A device the
integration already knows keeps its entity ids, so a re-paired device does
not break automations that use them.

The room is asked before the Mac leaves the network, from the `areas` list,
and the device is named "<room> <appliance>". The hook receives `HA_GATEWAY`
and `MEROSS_SHARED_KEY_FILE` in its environment.

## The colon problem

This is the part worth knowing even if you never run the script.

The firmware connects with:

    username = MAC address with colons, for example 48:e1:e9:27:b7:06
    password = "<userId>_" + md5(MAC + shared key)

Mosquitto keeps accounts in a file where the colon separates the name from the
hash. A username containing colons cannot be represented there, so declaring it
through the add-on login list, or with `mosquitto_passwd`, produces an account
that never matches. The broker answers `not authorised` and the log line looks
like a wrong password:

    Client fmware:<uuid>_XXXX [<ip>:<port>] disconnected: not authorised

On Home Assistant the way out is to register the credentials as a Home
Assistant user, which the add-on also validates and which accepts colons. The
script does that. On another broker, use an authentication backend that allows
colons in usernames.

A device refused this way wipes its Wi-Fi configuration after a few attempts
and returns to pairing mode. Nothing is broken; run the script again once the
account is right.

## Two traps after pairing, both handled by the script

These are the ones that make a working setup look broken, or a broken one look
fine. The script walks through both at the end.

**A metering device reports zeroes until it has been power cycled.** Current,
energy, power and voltage all sit at `0.0`, voltage included, which is the
giveaway: a plug that is really measuring never reports zero volts. Setting the
clock and timezone is not enough on its own, and there is no reboot command in
the ability list, so the device has to be unplugged and plugged back in by
hand. The script asks you to do it, then reads the voltage back and tells you
whether it worked.

**The integration must be told to use MQTT.** `meross_lan` defaults its
connection protocol to `auto`, and auto prefers HTTP whenever it knows the
device address. The device still connects to your broker, still authenticates,
still shows up as a connected client, and publishes nothing, while the entities
keep updating over HTTP. Everything looks healthy and the broker is unused. Set
the protocol to `mqtt` in the device options. The script can do it through the
Home Assistant API with a long lived access token, and prints the manual steps
if you would rather not hand one over.

You can tell the difference by subscribing to `/appliance/#` on your broker.
On MQTT you see `Appliance.Control.Electricity`, `Appliance.Control.ConsumptionX`
and `Appliance.System.Runtime` going past. On HTTP you see nothing at all.

## After pairing

The device now publishes to your broker on
`/appliance/<uuid>/publish`. That topic is derived from the device UUID and
built into the firmware, so it cannot be renamed; the friendly name you chose
is for your home automation to display.

What travels on that topic is not plain MQTT. It is the Meross application
protocol: `Appliance.*` namespaces, MD5 signed messages, and readings that have
to be polled. Home Assistant will not discover a switch on its own. Use
[meross_lan](https://github.com/krahabb/meross_lan), which speaks that protocol
and turns it into a switch plus current, voltage, power and energy. It asks for
a device key: that is the shared key this script generated.

If the readings all sit at zero, including voltage, power cycle the device once.
The metering starts after the clock and timezone have been applied and the
device has restarted.
