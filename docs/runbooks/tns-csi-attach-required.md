# Runbook: tns-csi `attachRequired: true` (fencing RWO NVMe-oF volumes across nodes)

One maintenance window, about 10 minutes of downtime per app: valheim, satisfactory and
esphome. Nothing else uses tns-csi block storage today (`kubectl get pvc -A` with storage class
`tns-csi-nvmeof`; there are no `tns-csi-iscsi` claims). NFS volumes on tns-csi are not at risk
and need nothing.

## Why

Until this change the tns-csi CSIDriver said `attachRequired: false`. Kubernetes then never
creates a VolumeAttachment for these volumes, so its attach/detach controller (and its
Multi-Attach check) never sees them. During a drain, the kubelet deletes the old pod as soon as
the pod's own bind mount is gone; the node-wide staging mount and the NVMe-oF disconnect come
after. `strategy: Recreate` and StatefulSet ordering wait for the pod, not the disconnect, so a
replacement on another node can mount the filesystem read-write while the old node still has it
mounted. Upstream [tns-csi #291](https://github.com/fenio/tns-csi/issues/291) has two clusters
that corrupted ext4 this way; one stayed hidden for six days. Our volumes are xfs, which is no
safer with two writers.

Our exposure (Thanos, `kube_pod_info` joined to the claims): from 2026-06-24, when NVMe-oF came
into use, to 2026-12-02 each of the four volumes changed nodes about 9 to 14 times, the last
during the 2026-11-07 Talos roll. esphome moved again between 2026-12-02 and 12-09.

With `attachRequired: true` the controller does not attach a volume to the new node until the
old node has unstaged and detached it. Two limits remain:

- **No NAS-side fencing for NVMe-oF.** tns-csi's `fencing.enabled` (v0.22.0) revokes a detached
  node's access on TrueNAS for iSCSI only ([#299](https://github.com/fenio/tns-csi/issues/299)).
  A node that is cut off from the API but still running can keep writing to an NVMe-oF volume if
  Kubernetes is told to let go of it (see "Node crash" below).
- **Volumes staged before the change are not fenced** until each is fully unstaged once. The
  kubelet decides whether a volume is attachable when it first stages it and never re-checks, and
  only attachable volumes go into `node.status.volumesInUse`, which is what the controller waits
  on. Step 3 does that unstage.

## Before the window

- **Pick the time:** outside 05:00 to 10:00 UTC (23:00 to 04:00 CST), when the kopiur backups of
  valheim and satisfactory run. Their movers mount the live volume (`copyMethod: Direct`). Nobody
  playing; no node drain or Talos roll planned for the same day.
- **Merge pending tns-csi bumps first** (e.g. Renovate's chart bump), so the window carries one
  change.
- **Read the PR's diff**, then confirm:

  ```bash
  kubectl get csidriver tns.csi.io -o jsonpath='{.spec.attachRequired}{"\n"}'    # false
  kubectl -n games get snapshots.kopiur.home-operations.com | grep -v Succeeded   # no Running
  scripts/tns-csi-fence-check.sh --context admin@home-kubernetes                  # 4 x NOT ATTACHED
  ```

  Note each volume's node from the last command; step 3 needs it.

## Step 1: delete the CSIDriver, then merge the PR

```bash
kubectl delete csidriver tns.csi.io
```

Running pods keep their mounts. While the object is gone Kubernetes treats the driver as
attach-required (the safe direction). Do not restart, scale or drain anything that uses a
tns-csi volume until step 2 checks out.

Now merge the PR. The Flux webhook reconciles it at once; helm-controller upgrades the release
and the chart creates the CSIDriver with `attachRequired: true`. Order matters only for noise: if
the PR lands first, the chart's guard fails the upgrade ("CSIDriver tns.csi.io has
attachRequired=false ...") and `RetryOnFailure` retries it after the delete.

## Step 2: confirm the driver and the attachments

```bash
kubectl get csidriver tns.csi.io -o jsonpath='{.spec.attachRequired}{"\n"}'    # true
kubectl -n kube-system get hr tns-csi                                           # Ready=True
kubectl get volumeattachment -o custom-columns=PV:.spec.source.persistentVolumeName,NODE:.spec.nodeName,ATTACHED:.status.attached
scripts/tns-csi-fence-check.sh --context admin@home-kubernetes
```

The attach/detach controller creates VolumeAttachments for volumes already in use on its periodic
rescan, typically within a couple of minutes (upstream measured about 80 s), so the check first
prints `NOT ATTACHED` and then `NOT FENCED` for all four. NFS volumes get VolumeAttachments too;
publishing them does nothing.

If the HelmRelease is not Ready, read its message (`kubectl -n kube-system describe hr tns-csi`).
Upstream warns that with Helm 4 and a server-side-apply owner the upgrade can fail after the new
CSIDriver is created; here helm-controller is the CSIDriver's only field manager, so this is not
expected (an inference, not tested). If it happens, new attaches fail until the release upgrades
cleanly; fix that before step 3. Because the release sets `cleanupOnFail: true`, a failed upgrade
also deletes the CSIDriver it had just created. That fails safe (no CSIDriver means
attach-required) but no VolumeAttachments appear, so check `kubectl get csidriver` before reading
the check's output as progress.

## Step 3: unstage each volume once, check it, start it again

Do one app at a time, esphome first: its NVMe-oF volume is only a regenerable build cache (the
device YAMLs and secrets are on NFS), so it is the cheap canary.

| App | Kind | Namespace | PVs |
| --- | --- | --- | --- |
| esphome | Deployment | home | `pvc-2e0b9706-8c0b-45aa-a756-de82bbabb1ba` |
| valheim | Deployment | games | `pvc-50f82a18-d91c-4034-a213-8265a052a1a9` |
| satisfactory | StatefulSet | games | `pvc-49445f90-eebb-469f-b72d-3b6722da8e9e` (satisfactory), `pvc-b75cbe7e-5b9b-4963-ada0-3b5a3895d101` (sf-gamedata) |

Re-check the PV names against `kubectl get pvc -n <ns>` if a claim was ever re-created.

**3a. Stop it.** Suspend the HelmRelease so Flux does not fight the scale, then scale to zero:

```bash
ns=games app=valheim kind=deployment node=brokkr03       # from the table and the pre-check
flux suspend hr "$app" -n "$ns"
kubectl -n "$ns" scale "$kind/$app" --replicas=0
kubectl -n "$ns" wait pod -l app.kubernetes.io/instance="$app" --for=delete --timeout=5m
```

**3b. Wait for the disconnect, not for the VolumeAttachment.** A `NOT FENCED` volume is exactly
one the controller does not wait on, so its VolumeAttachment can disappear while the node still
has the volume staged. The node plugin's log line is the signal:

```bash
plugin=$(kubectl -n kube-system get pod -l app.kubernetes.io/component=node \
  --field-selector spec.nodeName="$node" -o name)
kubectl -n kube-system logs "$plugin" -c tns-csi-plugin --since=10m | grep 'Disconnected NVMe-oF volume'
```

Wait until there is one line per PV of the app (two for satisfactory). If none comes within a
couple of minutes, a kopiur mover may still hold the volume:
`kubectl -n "$ns" get pods` and `get snapshots.kopiur.home-operations.com`. Delete a Running
Snapshot CR (not its Job, which kopiur recreates).

**3c. Check the filesystem (Derek, on the NAS).** The volume is now idle everywhere. The NAS has
no xfsprogs, so run them in a throwaway container. `sudo` needs your password, so do this in your
own terminal:

```bash
ssh -t bluevulpine@10.0.10.10
pv=pvc-50f82a18-d91c-4034-a213-8265a052a1a9
sudo docker run --rm --network host \
  --device "/dev/zvol/apps/tns-csi/nvmeof/$pv:/dev/vol:r" \
  docker.io/library/alpine:3.22 \
  sh -c 'apk add -q xfsprogs xfsprogs-extra && xfs_repair -n /dev/vol; echo "exit=$?"'
```

`-n` changes nothing; `:r` gives the container read access only. Exit 0 means clean; exit 1 means
it found damage and lists it. Tested 2026-12-09 on a scratch image with Apple `container` (xfsprogs
6.14.0); not yet run on the NAS itself, so if `docker` or the read-only device mapping refuses,
stop and work it out rather than dropping `:r`.

If it reports damage:

- **esphome:** delete the PVC (`kubectl -n home delete pvc esphome`; the chart names it after the
  release, and its PV's `claimRef` is `home/esphome`). Helm does not put a deleted resource back on
  `flux resume` (see 3d), so force an upgrade before scaling up:
  `flux resume hr esphome -n home && flux reconcile hr esphome -n home --force`. Check
  `kubectl -n home get pvc esphome` is `Bound`, then go on with 3d; esphome refills the cache on
  its next build.
- **valheim, satisfactory:** keep the app at zero. Take a ZFS snapshot of the zvol first
  (`sudo zfs snapshot apps/tns-csi/nvmeof/$pv@pre-repair-$(date +%Y%m%d)`), then decide between
  `xfs_repair` without `-n` (same container, without `:r`) and a kopiur restore of last night's
  backup (`docs/runbooks/kopiur-restore-verify`). That is a call for the moment, not this runbook.

**3d. Start it again and resume Flux.** helm-controller does not upgrade an unchanged release on
resume, so it will not restore the replica count by itself:

```bash
kubectl -n "$ns" scale "$kind/$app" --replicas=1
kubectl -n "$ns" rollout status "$kind/$app" --timeout=10m
flux resume hr "$app" -n "$ns"
scripts/tns-csi-fence-check.sh --context admin@home-kubernetes   # this app's PVs gone from the list
```

If a PV of this app is still listed as `NOT FENCED`, the replacement staged before the old node
had let go: repeat 3a to 3d for it. Also confirm the reconnect kept the ctrl-loss setting from
#1962 (`talosctl -n <node-ip> read /sys/class/nvme/<ctrl>/ctrl_loss_tmo` reads `off`).

## Done when

- `scripts/tns-csi-fence-check.sh` prints nothing.
- Every NVMe-oF PV has a VolumeAttachment with `ATTACHED=true` on the node its pod runs on.
- valheim loads its world; satisfactory and esphome are Ready.
- The outcome is in the vault: `decisions.md` plus `areas/cluster-storage.md`.

## Node crash: what changes afterwards

A pod on a node that stops answering stays `Terminating`, and its volumes stay attached to that
node, so the replacement waits with a `Multi-Attach error` instead of mounting. Before this change
it mounted at once (unsafely). It now starts when:

- the node comes back and its kubelet cleans up, or
- you have confirmed the node is **powered off** and add the non-graceful-shutdown taint:
  `kubectl taint node <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`
  (remove it once the node is back), or
- you force-delete the old pod; Kubernetes force-detaches about 6 minutes later.

Never use the last two on a node that may still be running: with no NAS-side fencing for
NVMe-oF, it could keep writing to a volume that is now mounted elsewhere.

## Rollback

Set `csiDriver.attachRequired: false` again, then the same delete-and-merge as step 1. Volumes
are unfenced again from that point, and the drain race comes back.
