# Runbook: grow the brokkr system partition (EPHEMERAL) to 500 GiB

**Status: planned, not run.** One maintenance window, one node at a time.

## Why

`EPHEMERAL` (`/var`: images, logs, emptyDirs, `openebs-hostpath`) is capped at 100 GiB on a
1 TB drive whose other ~916 GB (`u-data-1`) has been idle since Longhorn left it
(#2136-#2141). On 2026-12-27 the three nodes sat at 56-70 % used without any bulk data, and
taking in one node's pods pushed brokkr02 to ~84 % and into DiskPressure. The nodes cannot
absorb a neighbour's failure at this size.

`u-data-1` starts right after `EPHEMERAL`, so growing one means recreating both.

| Partition (AirDisk) | Now | After |
| --- | --- | --- |
| `EPHEMERAL` (p4) | 107 GB | ~537 GB (500 GiB) |
| `u-data-1` (p5) | 916 GB | ~486 GB (the rest) |

**Erased on each node:** `EPHEMERAL` and `u-data-1`. **Not touched:** the 2 TB `u-data-2`
drive (all Longhorn replicas), `META`, `STATE`, boot.

The mechanism, and why both labels go through `--system-labels-to-wipe`, is explained in
[brokkr03-airdisk-reprovision.md](brokkr03-airdisk-reprovision.md) Step 2, which worked on
2026-07-14 (Talos v1.13.5). Do not follow that runbook's Step 5: `data-1` is no longer a
Longhorn disk.

## Before the window

1. **brokkr01's 2 TB drive must be cool.** On 2026-12-27 its WD SN770 read 87 °C against an
   84 °C limit with a SMART critical warning (temperature). It holds the only copy of dozens
   of volumes, and this procedure adds rebuild load. Fix the cooling first and check:

   ```promql
   smartctl_device_temperature{temperature_type="current"}
   smartctl_device_critical_warning
   ```

2. **Back up or write off the `openebs-hostpath` volumes.** They live on `EPHEMERAL` and are
   erased. The July run lost `develop/dev-shell-0`'s data this way. As of 2026-12-27 all three
   persistent ones are on **brokkr01**: `develop/dev-storage-dev-shell-0`,
   `develop/dev-storage-dev-ubuntu-0`, `default/dev-storage-dev-ubuntu-0`. Re-check:

   ```bash
   kubectl get pv -o json | jq -r '.items[] | select(.spec.storageClassName | test("^openebs-")?) | "\(.spec.claimRef.namespace)/\(.spec.claimRef.name) \(.spec.storageClassName) \(.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0])"'
   ```

   `openebs-scratch-data-1` volumes are scratch and need no backup.

3. **Know what goes offline.** A Longhorn volume whose only replica is on the node is
   unavailable until it is back, wherever its pod runs. On 2026-12-27 that was 46 volumes on
   brokkr01 and 40 each on brokkr02 and brokkr03 (detached ones included). For anything that
   must stay up, set `numberOfReplicas: 2` beforehand and wait for the rebuild.

4. **Fresh backups:** check that the last kopiur snapshots succeeded.

5. **Prepare the config PR, but do not merge it yet:** in
   `talos/patches/worker/07-brokkr-volumes.yaml.tpl`, set `EPHEMERAL` to `maxSize: 500GiB`.
   Leave `grow: false` and leave `data-1` as it is (`grow: true` takes the remainder).

6. **Console access** to the node, in case it does not come back.

## Window start

1. Pause the descheduler, so it does not refill or drain nodes behind you:

   ```bash
   kubectl -n kube-system scale deploy/descheduler --replicas=0
   ```

2. Merge the config PR and apply it to the three nodes (`just talos apply-node <host>`). With
   `grow: false` this should not change a partition that already exists; confirm the sizes
   are unchanged before going on.

## Per node

Order: brokkr03, brokkr02, brokkr01 (last: it has the hostpath volumes and the warm drive).
**Do not start a node until the previous one passes every check in step 6.**

| Node | IP |
| --- | --- |
| brokkr01 | 10.0.10.38 |
| brokkr02 | 10.0.10.39 |
| brokkr03 | 10.0.10.40 |

```bash
NODE=brokkr03
IP=10.0.10.40
export TALOSCONFIG=./talos/talosconfig
```

1. **Move the Postgres primary** if it, or its only replica, is on this node:

   ```bash
   kubectl -n database get cluster postgres18 -o wide
   kubectl cnpg promote postgres18 <instance> -n database
   ```

2. **Check OpenBao:** all three pods Ready and unsealed. It needs two of three.

3. **Drain:**

   ```bash
   kubectl cordon $NODE
   kubectl drain $NODE --ignore-daemonsets --delete-emptydir-data --timeout=10m
   ```

   The Longhorn `instance-manager` pod is held by its PodDisruptionBudget, so the drain can
   time out on it. That is expected; anything else left over is not.

4. **Confirm the targets.** `EPHEMERAL` and `u-data-1` must both be on the AirDisk, and
   `u-data-2` on the other drive:

   ```bash
   talosctl -n $IP get volumestatus | grep -E 'EPHEMERAL|u-data'
   talosctl -n $IP get disks | grep -E 'AirDisk|nvme0n1|nvme1n1'
   ```

5. **Wipe the two partitions and reboot. This erases them.**

   ```bash
   talosctl reset -n $IP \
     --system-labels-to-wipe=EPHEMERAL \
     --system-labels-to-wipe=u-data-1 \
     --wipe-mode=system-disk \
     --graceful=true \
     --reboot=true
   ```

   Never `--wipe-mode=all`, and do not add `--user-disks-to-wipe`.

6. **Verify, then uncordon:**

   ```bash
   kubectl get node $NODE
   talosctl -n $IP get volumestatus | grep -E 'EPHEMERAL|u-data'   # ~537 GB, ~486 GB, 2.0 TB
   talosctl -n $IP mounts | grep /var/mnt                          # data-1 and data-2 mounted
   kubectl uncordon $NODE
   ```

   Then wait until no volume is degraded or faulted, and OpenBao and Postgres are fully
   Ready. After a wipe every image is pulled again, so allow for that.

   ```bash
   kubectl -n longhorn-system get volumes.longhorn.io | grep -E 'degraded|faulted'
   ```

If `EPHEMERAL` comes back at ~107 GB, the new `maxSize` was not on the node at reset time.
Check the applied config before wiping again.

## Afterwards

- Scale the descheduler back to 1 and watch one cycle (5 minutes). Evictions are capped.
- Return any temporarily raised `numberOfReplicas`.
- Consider relaxing `image-gc-*-threshold` in `talos/patches/all/07-kubelet.yaml`: its 65/70
  was chosen for the 100 GiB size.
- Update this file's status, the sizes in that comment, and the vault-side notes.
