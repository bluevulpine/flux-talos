# tempest-relay

Forwards the WeatherFlow Tempest hub's UDP broadcasts from VLAN 50 to Home Assistant on VLAN 30.

## Why

- HA's `weatherflow` integration is local: it waits for the hub's broadcasts on UDP 50222.
  Broadcasts stay on their own VLAN, so the station went silent in HA on 2026-11-11, the hour HA
  moved from VLAN 50 to 30. A firewall rule cannot fix that, because nothing is routed.
- Moving the hub to VLAN 30 would also work, but puts a closed, cloud-connected device next to
  the Mac and HA.
- The general relays (`udp-broadcast-relay-redux` and its relatives) need root and raw sockets to
  keep the sender's address. HA ignores that address: it reads the serial numbers in the message.
  A plain socket is enough, so this runs unprivileged.

## How

- Listens on `net1` (Multus `vlan-50`) only. Sends from `eth0`, so nothing has to be opened from
  the IoT VLAN to the trusted one.
- Forwards only JSON messages that carry `HUB_SN`. UDP has no login, so another IoT device could
  still fake a weather reading. Don't let anything important depend on one.
- Looks up HA by name every 5 minutes, so HA can move again.

## Before it lands

Reserve `192.168.50.13` for `de:ad:be:ef:50:13` in UniFi. It did not answer a ping on 2027-01-01,
which does not prove it is free. To change either, change the annotation and the reservation.

## Checks

```bash
kubectl --context admin@home-kubernetes -n home logs deploy/tempest-relay
```

| Log line | Meaning |
|---|---|
| `hearing the hub at ...` | VLAN 50 side works |
| `forwarding to ...` | HA's name resolved |
| `nothing from the hub for ...` | Hub offline, moved VLAN, or replaced (`HUB_SN`) |
| `sent N, ignored N, failed N` | Hourly totals |

If packets are sent and HA still shows nothing, look at the UniFi rules from the servers' VLAN to HA.
