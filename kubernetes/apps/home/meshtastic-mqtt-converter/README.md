# meshtastic-mqtt-converter

Turns the Meshtastic gateway's protobuf MQTT uplinks into JSON for Home Assistant, and JSON
commands back into downlinks. Part of the parsonage monitoring chain: Zigbee sensors at the
St. John's parsonage → bridge → Meshtastic radio → solar repeaters → the "MQTT Gateway" node
on the home LAN → mosquitto → this converter → Home Assistant.

## Why it exists

Meshtastic firmware 2.8.0 removed JSON output over MQTT (`mqtt.json_enabled` is ignored).
The project's replacement is [meshtastic/mqtt-converter](https://github.com/meshtastic/mqtt-converter),
which reproduces the old firmware JSON field for field.

| Direction | Reads | Writes |
|---|---|---|
| Uplink | `msh/US/2/e/<channel>/<gateway>` (protobuf) | `msh/US/2/json/<channel>/<gateway>` |
| Downlink | `msh/US/2/json/...` with `type` starting `send` | `msh/US/2/e/<channel>/<gateway_id from the JSON>` |

## Source and updates

Upstream publishes no container image, so:

- `app/meshtastic_protobuf_to_json.py` is vendored from upstream commit
  `8b17d3605181` (2026-11-21, GPL-3.0-or-later; see the upstream LICENSE) with one local
  patch, marked `LOCAL PATCH`: downlinks get `hop_start` (from the JSON, else equal to
  `hop_limit`). Firmware 2.8 silently drops a downlink whose `hop_start` is below its
  `hop_limit`, and upstream never sets it; re-apply the patch on update unless upstream
  has fixed it. To update,
  fetch the file at a newer commit, read the diff, and change the commit here.
- `app/requirements.txt` is hash-locked for Python 3.13 on Linux:
  `uv pip compile app/requirements.in --python-version 3.13 --python-platform linux --generate-hashes`
  with `paho-mqtt>=2.0.0`, `meshtastic>=2.7.3`, `cryptography>=41.0.0` (upstream's list).
  The init container installs it with `--require-hashes --only-binary=:all:`, so a
  tampered or source-only package fails the pod instead of building.

## Secrets

OpenBao `secret/meshtastic`: `Meshtastic__Mqtt__ConverterUser` and
`Meshtastic__Mqtt__ConverterPassword`, a mosquitto user with `topic readwrite msh/US/2/#`.
The gateway radio's own login is `Meshtastic__Mqtt__Gateway*` in the same item.

`Meshtastic__Mqtt__Church*` is the login for the second gateway at St. John's church
(see below). The broker side of every login here, `passwd.conf` and `acl.conf`, is in
OpenBao `secret/mosquitto`. Keep radio passwords to 31 characters: the firmware's field is
32 bytes including the terminator.

## The church gateway (2026-12)

The church has internet and is in easy radio range, so an ESP32 node there can skip the long
radio hop to the home gateway, which stays as the backup path.

| Setting | Value | Why |
|---|---|---|
| Server / TLS | the broker's public name, TLS on (8883) | The login crosses the internet. The RAK Ethernet gateway has no TLS; ESP32 does, but firmware 2.8.3 does not verify the certificate (`setInsecure()`), so TLS stops passive eavesdropping only. Someone on-path at the church or its ISP could pose as the broker and capture the login, then forge `pbridge` uplinks (alarms or clears in Home Assistant) and downlinks (fake acks), and read both channels. Rotate the password if the gateway ever sat on an untrusted network |
| Encryption enabled | **off** | The converter has no PSK: encrypted uplinks would be dropped, and a radio with this on ignores the converter's decoded downlinks, i.e. the alarm acks |
| Uplink and downlink | on for `pbridge` and `bluevulpine` | Its login is limited to `msh/US/2/e/pbridge/#` and `msh/US/2/e/bluevulpine/#`: the device is off site, so a lost or copied login must not reach anything else. `bluevulpine` (the owner's private channel) is bridged town to home on purpose; the public channel is not, because a hidden MQTT link would distort the shared mesh's hop counts and airtime |

Two gateways mean the same transmission can arrive twice, on
`msh/US/2/json/pbridge/<gateway>`. Both copies carry the radio's `from` and packet `id`;
consumers must drop repeats by that pair (the firmware's own duplicate key), or a late copy
of an old alarm looks like a new one.

Each gateway also downlinks what the other uplinked, so traffic heard at one end is
retransmitted at the other; radios drop packets whose (`from`, `id`) they have already seen.
That includes the converter's own downlinks, which both gateways transmit: give every
`send*` command a random non-zero `id` and an explicit `from` (the converter defaults both
to 0, which radios may not de-duplicate). Home Assistant's parsonage acks set both.

With encryption off, `bluevulpine` positions (precise on that channel) sit on the broker and on
`msh/US/2/json/bluevulpine/` in plain text, readable by the logins with `msh/US/2/#` or wider.

## Checking it

```sh
kubectl -n home logs deploy/meshtastic-mqtt-converter   # "Connected to ...", two "Subscribing" lines
```

A text sent on the `pbridge` channel should appear on `msh/US/2/json/pbridge/!163096ca` as
`{"type":"text","payload":{"text":"..."},...}`.

## Things to know

- **Downlinks echo back as JSON.** The converter subscribes to `msh/US/2/e/#` and publishes
  its own downlinks there, so every `sendtext` it sends is republished on
  `msh/US/2/json/<channel>/<gateway_id>` as an ordinary `type: text` message carrying the
  `from` the sender put in the command. It cannot loop (only `send*` types become downlinks),
  but a Home Assistant automation that answers `pbridge` texts (the app-level acks) sees its
  own replies too: filter on `from`, or on the packet `id` it sent.
- **Starting needs PyPI.** The init container runs `pip install` on every pod start, so a
  reschedule or node drain while the internet or PyPI is down leaves the pod in `Init`
  until it is reachable again. Running pods are unaffected. Building an image would remove
  this; not done yet because upstream ships none and the script changes rarely.
- **Downlinks need `hopLimit`.** Send `"hopLimit": 3` (enough for gateway → two repeaters →
  parsonage) plus a `gateway_id` that is not the gateway's own (e.g. `"!48410001"`, also
  used as `from`). Without `hopLimit` both hop fields stay 0, and firmware 2.8 treats the
  packet as coming from pre-2.3 firmware and drops it. With `gateway_id` equal to the
  gateway's id, the firmware ignores it as its own message.
