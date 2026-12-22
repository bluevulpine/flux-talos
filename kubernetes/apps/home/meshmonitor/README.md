# MeshMonitor

[yeraze/meshmonitor](https://github.com/yeraze/meshmonitor): a Meshtastic dashboard (map,
messages, telemetry, traceroutes) that is also the one client of the MQTT Gateway radio's
TCP API.

## Why it holds the radio

Meshtastic firmware (2.8.3) serves its TCP API (4403) to one client at a time; a second
connection knocks the first off. MeshMonitor keeps that slot and re-serves the radio as a
**Virtual Node** on `172.16.8.21:4404` (`SVC_MESHMONITOR_ADDR`), which several phone apps and Python
scripts can use at once. After this is deployed, point clients at the Virtual Node, not
at the radio (192.168.50.136), or they take MeshMonitor's connection.

The Virtual Node blocks admin messages unless "Allow admin commands" is turned on for the
source, but it has **no client authentication**: anything that reaches it can transmit on
every channel, including `pbridge` (fake alarm acks to the parsonage bridge). Hence
`loadBalancerSourceRanges` (VLAN 30 only). Keep it off any wider network.

## Settings live in the database

`MESHTASTIC_NODE_IP`, `ENABLE_VIRTUAL_NODE` and `VIRTUAL_NODE_PORT` only seed the first
source on an empty database, and `ADMIN_PASSWORD` only applies when the first admin is
created. After that, sources, the Virtual Node, automations and users are edited in the UI
and stored in SQLite on the `meshmonitor` claim (kopiur backs it up and restores it if the claim is re-created). Editing the env here
changes nothing.

Check after first start: Automation settings that transmit on their own (auto
acknowledge, auto traceroute, auto announce, auto responder) should be off; the
parsonage channel must not get replies from a dashboard.

## Login

Authentik OIDC: application slug `meshmonitor`, redirect URI (strict)
`https://meshmonitor.derekjacobs.dev/api/auth/oidc/callback`. The provider lives in
Authentik, not in this repo; its client id and secret are in OpenBao `meshmonitor`
(`Meshmonitor__OidcClientId`, `Meshmonitor__OidcClientSecret`). Only the Authentik group
`admins` may log in, and it gets admin; membership is re-read at each login.

The local admin (`admin`, `Meshmonitor__AdminPassword`) stays as the way in when Authentik
is down, so do not set `DISABLE_LOCAL_AUTH`. An SSO login makes its own account and never
takes over a local admin. If Authentik is unreachable when the pod starts, MeshMonitor
retries discovery for about five minutes and then stops: restart the pod.

Anonymous access is off (`DISABLE_ANONYMOUS`) because the map shows precise positions from
the private channels.

## Tailnet

Remote devices reach `172.16.8.0/24` through the in-cluster `ts-exit-node` Connector's
subnet route, so no exit node is needed. Whether the Virtual Node's source-range check
sees their tailnet address or the Connector pod's cluster address is not yet tested: if
tailnet clients are refused, find the source in Cilium's drops
(`cilium-dbg monitor --type drop` on the node holding the LB IP) and allow that, not the
whole pod network. If they get in without any entry, Cilium is not checking the in-cluster
path, and any pod in the cluster can reach the Virtual Node too.
