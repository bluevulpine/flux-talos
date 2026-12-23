#!/usr/bin/env python3
"""Write gpsd and chrony health as node_exporter textfile metrics.

Never exports coordinates or absolute altitude: the metrics reach shared
storage and dashboards, and this antenna is on a house. Only the offset from a
reference fix is written; the reference stays in a root-owned file on the host.

Usage: gpsd-metrics.py [OUTPUT.prom]   (no argument prints to stdout)
"""
import json, math, os, socket, subprocess, sys, time

CONF = os.environ.get("GPSD_METRICS_CONF", "/etc/gpsd-metrics.json")
out = []


def metric(name, help_, samples):
    samples = [(l, v) for l, v in samples if v is not None]
    if samples:
        out.append(f"# HELP {name} {help_}\n# TYPE {name} gauge")
        out.extend(f"{name}{l} {v}" for l, v in samples)


def read_gpsd(seconds=8):
    """Return the newest TPV, and the newest SKY with a satellite list (some carry only DOP)."""
    tpv = sky = None
    end = time.monotonic() + seconds
    with socket.create_connection(("127.0.0.1", 2947), timeout=3) as s:
        s.sendall(b'?WATCH={"enable":true,"json":true};\n')
        buf = b""
        while time.monotonic() < end and not (tpv and sky):
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
            *lines, buf = buf.split(b"\n")
            for line in lines:
                try:
                    m = json.loads(line)
                except ValueError:
                    continue
                if m.get("class") == "TPV":
                    tpv = m
                elif m.get("class") == "SKY" and "satellites" in m:  # empty list = none in view
                    sky = m
    return tpv, sky


tpv = sky = None
try:
    tpv, sky = read_gpsd()
except OSError as e:
    print(f"gpsd: {e}", file=sys.stderr)
metric("gpsd_up", "1 when gpsd returned a position report.", [("", int(tpv is not None))])

if tpv:
    metric("gpsd_fix_mode", "0 unknown, 1 no fix, 2 2D, 3 3D.", [("", tpv.get("mode", 0))])
    metric("gpsd_fix_status", "gpsd status code, 1 GPS, 2 DGPS.", [("", tpv.get("status"))])
    metric("gpsd_time_error_seconds", "Estimated time error.", [("", tpv.get("ept"))])
    metric("gpsd_position_error_metres", "Estimated position error.",
           [('{axis="horizontal"}', tpv.get("eph")), ('{axis="vertical"}', tpv.get("epv"))])
    try:
        with open(CONF) as f:
            ref = json.load(f)
        if tpv.get("mode", 0) >= 2:
            north = (tpv["lat"] - ref["lat"]) * 111200
            east = (tpv["lon"] - ref["lon"]) * 111200 * math.cos(math.radians(ref["lat"]))
            metric("gpsd_position_offset_metres", "Horizontal distance from the reference fix.",
                   [("", round(math.hypot(north, east), 2))])
        if tpv.get("mode", 0) == 3:
            metric("gpsd_altitude_offset_metres", "Altitude minus the reference altitude.",
                   [("", round(tpv["altMSL"] - ref["altMSL"], 2))])
    except (OSError, ValueError, KeyError) as e:
        print(f"no position offset: {type(e).__name__}", file=sys.stderr)

if sky:
    sats = sky["satellites"]
    used = [s for s in sats if s.get("used")]
    snr = [s["ss"] for s in used if s.get("ss")]
    metric("gpsd_satellites_visible", "Satellites in view.", [("", len(sats))])
    metric("gpsd_satellites_used", "Satellites used in the fix.", [("", len(used))])
    metric("gpsd_dop", "Dilution of precision.",
           [(f'{{type="{t}"}}', sky.get(t)) for t in ("gdop", "pdop", "hdop", "vdop", "tdop")])
    if snr:
        metric("gpsd_used_snr_dbhz", "Signal strength across used satellites.",
               [('{stat="min"}', min(snr)), ('{stat="mean"}', round(sum(snr) / len(snr), 1)), ('{stat="max"}', max(snr))])

try:
    c = subprocess.run(["/usr/local/bin/chronyc", "-c", "tracking"], capture_output=True, text=True, timeout=5, check=True)
    t = c.stdout.strip().split(",")
    metric("chrony_reference_info", "Selected time source.", [(f'{{source="{t[1]}"}}', 1)])
    metric("chrony_stratum", "Clock stratum.", [("", int(t[2]))])
    metric("chrony_last_offset_seconds", "Offset at the last update.", [("", float(t[5]))])
    metric("chrony_rms_offset_seconds", "Long-term average offset.", [("", float(t[6]))])
    metric("chrony_root_dispersion_seconds", "Root dispersion.", [("", float(t[11]))])
except (OSError, subprocess.SubprocessError, ValueError, IndexError) as e:
    print(f"chrony: {type(e).__name__}", file=sys.stderr)

text = "\n".join(out) + "\n"
if len(sys.argv) > 1:
    tmp = sys.argv[1] + ".tmp"  # node_exporter reads only *.prom, so a partial file is never scraped
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, sys.argv[1])
else:
    print(text, end="")
