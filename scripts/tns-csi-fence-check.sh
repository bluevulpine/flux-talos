#!/usr/bin/env bash
# List tns-csi block volumes (NVMe-oF, iSCSI) in use by a pod that Kubernetes does NOT yet fence
# against a second node mounting them. Prints nothing when every one is fenced.
#
# Why: with CSIDriver attachRequired=true, the attach/detach controller waits for the old node to
# unstage a volume before attaching it elsewhere, but only if that node lists the volume in
# node.status.volumesInUse. The kubelet decides that when it first stages the volume and never
# re-checks, so a volume staged while attachRequired was false stays unfenced until it is fully
# unstaged once (or the kubelet restarts). See docs/runbooks/tns-csi-attach-required.md and
# upstream tns-csi docs/DEPLOYMENT.md#volumes-mounted-before-the-upgrade-are-not-yet-fenced, which
# this follows (written fresh here, scoped to block storage classes).
#
#   NOT ATTACHED  no attached VolumeAttachment for the pod's node. Expected for a couple of
#                 minutes after the CSIDriver is recreated (the controller's periodic rescan);
#                 re-run. If it persists, read the VolumeAttachment's status.attachError.
#   NOT FENCED    attached, but the node does not list it in volumesInUse: unstage it fully.
#
# Usage: scripts/tns-csi-fence-check.sh [kubectl args, e.g. --context admin@home-kubernetes]
set -euo pipefail

command -v jq >/dev/null || { echo "tns-csi-fence-check: jq is required" >&2; exit 1; }
k() { kubectl "$@" -o json; }

# One jq pass over the five lists (slurped in this order), rather than a lookup per volume.
jq -rn --arg driver tns.csi.io \
  --slurpfile pods <(k "$@" get pods -A) \
  --slurpfile pvcs <(k "$@" get pvc -A) \
  --slurpfile pvs <(k "$@" get pv) \
  --slurpfile vas <(k "$@" get volumeattachment) \
  --slurpfile nodes <(k "$@" get nodes) '
  # A kubectl failure inside <(...) does not stop the script, and an empty list would read as
  # "all fenced", so refuse to run on anything but five real lists.
  def items($l; $what): ($l[0].items // error("tns-csi-fence-check: could not list \($what)"));
  items($pods; "pods") as $_ | items($pvcs; "pvcs") as $_ | items($pvs; "pvs") as $_
  | items($vas; "volumeattachments") as $_ | items($nodes; "nodes") as $_
  | ($pvcs[0].items | map({key: "\(.metadata.namespace)/\(.metadata.name)", value: .spec.volumeName}) | from_entries) as $claim2pv
  # Block protocols only: NFS/SMB are multi-node by design and never at risk here.
  | ($pvs[0].items
      | map(select(.spec.csi.driver == $driver and ((.spec.storageClassName // "") | test("nvmeof|iscsi"))))
      | map({key: .metadata.name, value: .spec.csi.volumeHandle}) | from_entries) as $pv2handle
  | ($nodes[0].items | map({key: .metadata.name, value: (.status.volumesInUse // [])}) | from_entries) as $inuse
  | [ $pods[0].items[]
      | select(.spec.nodeName and .status.phase != "Succeeded" and .status.phase != "Failed")
      | .metadata.namespace as $ns | .spec.nodeName as $node
      | .spec.volumes[]? | select(.persistentVolumeClaim)
      | {ns: $ns, claim: .persistentVolumeClaim.claimName, node: $node} ] | unique[]
  | . + {pv: $claim2pv["\(.ns)/\(.claim)"]}
  | select(.pv and $pv2handle[.pv])
  | . as $v
  | if any($vas[0].items[]; .spec.source.persistentVolumeName == $v.pv and .spec.nodeName == $v.node and .status.attached == true) | not
    then "NOT ATTACHED: \(.pv) on \(.node) (\(.ns)/\(.claim))"
    elif ($inuse[.node] | index("kubernetes.io/csi/\($driver)^\($pv2handle[$v.pv])")) == null
    then "NOT FENCED: \(.pv) on \(.node) (\(.ns)/\(.claim))"
    else empty end'
