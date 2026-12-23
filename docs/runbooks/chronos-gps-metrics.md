# chronos GPS metrics

`chronos.funb.us` is the GPS-disciplined NTP server every Talos node syncs to. It is a
hand-managed Raspberry Pi (DietPi), not part of the cluster, so nothing here deploys to it:
**Flux applies the dashboard and alerts, but the collector is installed by hand** from
`scripts/chronos/`.

`gpsd-metrics.timer` runs the collector every 30 seconds. It reads gpsd (`127.0.0.1:2947`) and
`chronyc tracking`, then writes `/run/node_exporter/gpsd.prom`, which the existing node_exporter
scrape (`instance=chronos`) picks up. The kernel's `node_timex_pps_*` metrics read zero because
chrony takes the PPS signal itself, so they say nothing about GPS health.

## Never export the position

The antenna is on a house, and these metrics reach object storage and shareable dashboards. The
collector writes only the distance from a reference fix. The reference is in
`/etc/gpsd-metrics.json` on chronos (`root:node_exporter`, 0640) and must not be committed:

```json
{
  "lat": 0.0, "lon": 0.0, "altMSL": 0.0,
  "wingbits": {
    "url": "http://192.168.50.186:8088/device/status",
    "lat": 0.0, "lon": 0.0, "altMSL": 0.0
  }
}
```

`wingbits` is optional. It adds the Wingbits station's GPS (`wingbits_gps_*`) as a comparison: same
sky, better antenna. It is read here, not by a cluster exporter, because that page returns raw
coordinates. Each receiver has its own reference, so the graphs compare how much each one wanders,
not which is right.

Drift is written only during a 3D fix. For the reference, use the median of a day or more of 3D
fixes on chronos: on 2026-12-23 its altitude moved about 10 m within half an hour of a one-hour
recording. An hour is enough for the Wingbits station, which stayed within about 1 m. Without the
file, everything except the drift and Wingbits metrics still works.

## Install or update

```bash
cd scripts/chronos
scp gpsd-metrics.py gpsd-metrics.service gpsd-metrics.timer root@chronos.funb.us:/tmp/
ssh root@chronos.funb.us '
  install -m 755 /tmp/gpsd-metrics.py /usr/local/bin/gpsd-metrics
  install -m 644 /tmp/gpsd-metrics.service /tmp/gpsd-metrics.timer /etc/systemd/system/
  rm /tmp/gpsd-metrics.*
  systemctl daemon-reload && systemctl enable --now gpsd-metrics.timer'
```

Run `gpsd-metrics` with no argument to print the metrics without writing anything.

## When an alert fires

| Alert | Look at |
|---|---|
| `ChronosGpsFewSatellites` | Signal strength on the dashboard. A slow decline suggests the antenna or cable; a sudden one, snow, ice or an obstruction |
| `ChronosGpsNoFix` | `ssh root@chronos.funb.us cgps`, then the antenna and cable |
| `ChronosNotUsingGps` | `systemctl status chronyd` first; if it is down, the nodes have no time server. Then `chronyc sources`: `#* GPS` is normal. If the fix is good, the PPS signal is the suspect |
| `ChronosGpsMetricsStale` | Is chronos up? Then `systemctl status gpsd gpsd-metrics.timer` and `journalctl -u gpsd-metrics` |

While GPS is out, chrony falls back to internet servers, so time stays usable but less exact.
