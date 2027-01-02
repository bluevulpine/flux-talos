# LiveSync Bridge Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One always-on, headless bridge between the phone's LiveSync database and the Syncthing vault, so phone edits reach every device without a desktop Obsidian open, and the desktops drop the LiveSync plugin.

**Architecture:** Target topology: `phone ⇄ CouchDB (obsidian-bluevulpine) ⇄ livesync-bridge ⇄ vault-sync's Syncthing replica ⇄ aurelia, sindri, NAS, hermes pod` (and the git committer). The bridge is vrtmrz/livesync-bridge (Deno), built from a pinned commit into Gitea's registry, run as a third controller (`bridge`) in the existing `vault-sync` HelmRelease. It is pinned to the Syncthing pod's node by podAffinity, the way the committer already is, and mounts the same RWO `vault-sync-data` volume. It is proven first against a **shadow** copy (a CouchDB replica DB and an empty volume) for a week. Only then is the live peer switched, LiveSync disabled on the Macs, and the cluster Obsidian pod's LiveSync retired.

**Tech Stack:** livesync-bridge @ `fafcac298248` (2026-12-08, Deno 2.9.7 base image), Drone CI → `gitea.derekjacobs.dev/bvn-homelab/livesync-bridge`, Flux HelmRelease (app-template 5.4.0), External Secrets + OpenBao, CouchDB 5984 (`couchdb.database.svc.cluster.local`), Longhorn, Syncthing 2.2.0.

**Spec:** none separate; the design is this header plus `## Design` below, from the 2026-12-21 session (vault log `_agents/log/2026-12-21-claude-code.md`, 11:30 onward).

## Design

Why: since Derek moved daily notes to his phone (2026-12-08), only a desktop Obsidian with LiveSync open carried phone edits into the Syncthing vault. With no Mac open, 13 daily notes sat only in CouchDB and in the cluster `productivity/obsidian` pod. That pod runs LiveSync in live mode but is not a Syncthing peer. The weekly dream notice, which writes into the daily note, had nowhere to land.

Decisions (Derek, 2026-12-21):
- A dedicated bridge workload (livesync-bridge) over adding Syncthing to the GUI Obsidian pod.
- The bridge becomes the **only** CouchDB↔Syncthing path; desktops are Syncthing-only and drop the LiveSync plugin. The phone keeps LiveSync (Periodic + on-events mode, unchanged).

Known upstream limits this plan works around (vrtmrz/livesync-bridge, checked 2026-12-21):
- #59 open: a file missing on disk while the bridge was down is never turned into a deletion, so restarts must be rare and deletions made while it is down can come back. (Desktop LiveSync did exactly this on 2026-12-21: `inbox/2026-12-06-dreaming.md` returned.)
- #73 "sync to filesystem sometimes stops (restart helps)", #44 silent stall behind a reverse proxy: connect to CouchDB's ClusterIP Service, never the gateway; detect stalls with a canary (Task 4).
- README: `Deno.watchFs` can miss a file written right after its directory is created or renamed. Syncthing creates directories and renames temp files, so a new folder's first file can be missed. The daily restart in Task 4 runs `scanOfflineChanges`, which picks those up.
- README: storage-peer `ignore` only stops *sending*; incoming changes are still written at ignored paths.
- No releases, no licence file, no published image: build at a pinned commit; Renovate cannot track it.

## Global Constraints

- Repo: flux-talos, in a git worktree (`superpowers:using-git-worktrees`), never the shared main checkout.
- Commits: Scoped (`<scope>: <description>`), scope `vault-sync` or `livesync-bridge`; commit only when Derek asks.
- Every manifest starts with `# yaml-language-server: $schema=…`, passes `yamlfmt`, and follows the existing `kubernetes/apps/productivity/vault-sync/app/helmrelease.yaml` style (YAML anchors, `defaultPodOptions` uid/gid 568).
- CouchDB URL: `http://couchdb.database.svc.cluster.local:5984` (ClusterIP); live database `obsidian-bluevulpine`; shadow `obsidian-bluevulpine-shadow`.
- Vault path inside `vault-sync-data`: `vault/` (the volume root holds ext4's `lost+found`).
- Bridge settings must match the vault's LiveSync settings (aurelia `data.json`, 1.0.44): `encrypt=true` (E2EE passphrase required), `usePathObfuscation=false` (leave `obfuscatePassphrase` empty), `customChunkSize=60`, `hashAlg=xxhash64`, `pathNormalizationVersion=0`, `idDerivationVersion=0` (no `idDerivationKey`), `handleFilenameCaseSensitive=false`. Set `useRemoteTweaks: true` so the bridge checks them against the database.
- Storage-peer ignore list: `["**/.git/**", "**/.obsidian/**", ".stfolder/**", ".stversions/**", "**/.syncthing.*.tmp", "**/*.sync-conflict-*", "**/~syncthing~*.tmp", ".trash/**"]`.
- Secrets live in OpenBao, read by ExternalSecret; never in git or a command line. Print names and lengths only, never values.
- `kubectl --context admin@home-kubernetes`.

## Review Focus

1. **A deletion made while the bridge is down comes back** (#59). Expected: the deletion stands. Pinned by Task 3's restart test: delete a file with the bridge scaled to 0, start it, and record whether the file returns. A failure doesn't block on its own, but cutover then needs Derek's explicit OK.
2. **Two writers at once** (desktop LiveSync and the bridge) during cutover, giving duplicate writes or Syncthing conflict copies. Expected: exactly one bridge at any time. Task 5 checks it: `community-plugins.json` has no `obsidian-livesync`, and the Obsidian pod is at 0, before the bridge points at the live DB.
3. **First live start rewrites newer Syncthing files with older DB versions.** Expected: files changed since the last desktop sync survive. Task 5 checks it: snapshot `git rev-parse HEAD` before the start, then `git status` / `git diff --stat` in the replica after the initial scan must show only intended changes.
4. **Silent stall:** the bridge is running but stops moving changes (#73). Expected: a stall is noticed within an hour. The Task 4 canary alert covers it.
5. **A new folder's first file is missed** by `Deno.watchFs`. Expected: it arrives by the next daily restart at the latest. Task 3 tests it: `mkdir` plus a file write in one command on the shadow volume, then check the shadow DB.

---

### Task 0: Prerequisites (Derek)

**Files:** none (OpenBao, CouchDB)

- [ ] **Step 1:** Derek adds the vault's E2EE passphrase to OpenBao: `bao kv patch secret/couchdb LiveSync__Passphrase=<from the phone or aurelia's LiveSync settings>` (`patch`, never `put`). Verify by names only: `bao kv get -format=json secret/couchdb | jq -r '.data.data|keys'` lists `LiveSync__Passphrase`.
- [ ] **Step 2:** Create a non-admin CouchDB user `livesync-bridge`, as a member of `obsidian-bluevulpine` and `obsidian-bluevulpine-shadow`, with its password at OpenBao `secret/couchdb` key `Bridge__Password`. The admin credentials stay out of the bridge.
- [ ] **Step 3 (optional, Derek's call):** rotate the CouchDB password the desktops use. On 2026-12-21 aurelia's LiveSync `encryptedCouchDBConnection` blob, encrypted with a device-local key, was printed into a session transcript. Rotation makes that blob worthless.

### Task 1: Image

**Files:**
- Create (Gitea): `bvn-homelab/livesync-bridge`, a pull mirror of `github.com/vrtmrz/livesync-bridge` plus a build branch `bvn` at `fafcac298248` carrying only `.drone.yml`.
- Reference: `~/Repositories/truenas-exporter/.drone.yml` (copy its registry login and tag scheme).

**Interfaces:**
- Produces: image `gitea.derekjacobs.dev/bvn-homelab/livesync-bridge:fafcac298248` and its digest. The container runs `deno task run` (`deno run -A main.ts`), reads `/app/dat/config.json`, and keeps scan state in `/deno-dir/location_data`.

- [ ] **Step 1:** Create the mirror and `bvn` branch; `.drone.yml` builds the upstream `Dockerfile` unchanged and pushes tag `fafcac298248`.
- [ ] **Step 2:** Verify: `crane digest gitea.derekjacobs.dev/bvn-homelab/livesync-bridge:fafcac298248` returns a digest. Locally, `container run --rm --user 568:568 -v $PWD/dat:/app/dat <image>` with a config holding one empty storage peer logs the peer starting and exits cleanly on SIGTERM.
- [ ] **Step 3:** Commit `.drone.yml` on `bvn` (scope `livesync-bridge`).

### Task 2: Shadow database and secret

**Files:**
- Create: `kubernetes/apps/productivity/vault-sync/app/externalsecret-bridge.yaml` (Secret `livesync-bridge-config`)
- Modify: `kubernetes/apps/productivity/vault-sync/app/kustomization.yaml`

**Interfaces:**
- Produces: Secret `livesync-bridge-config`, key `config.json`, from an ExternalSecret `target.template`. One `couchdb` peer: `name: couchdb`, `group: vault`, `url` per Global Constraints, `database` = `{{ .database }}`, username `livesync-bridge`, password `Bridge__Password`, passphrase `LiveSync__Passphrase`, `customChunkSize: 60`, `useRemoteTweaks: true`, `baseDir: ""`. One `storage` peer: `name: replica`, `group: vault`, `baseDir: "/vault/"`, `scanOfflineChanges: true`, `useChokidar: false`, ignore list per Global Constraints. The database name is a template value set to `obsidian-bluevulpine-shadow` in this task.

- [ ] **Step 1:** Create the shadow DB by one-shot replication: POST to `_replicator` `{source: obsidian-bluevulpine, target: obsidian-bluevulpine-shadow, create_target: true, continuous: true}`, via a port-forward plus curl, admin creds read inside the pod. Verify: `doc_count` of the two DBs differs by less than 1 % within 10 min.
  - **Then copy LiveSync's `_local` documents** (learned 2027-01-02): CouchDB replication never copies `_local/*`, and the bridge needs two of them. Without `_local/obsidian_livesync_sync_parameters` (the E2EE `pbkdf2salt`) the bridge writes a fresh salt and every decryption fails; without `_local/obsydian_livesync_milestone` (LiveSync's spelling; holds `created` and `tweak_values`) it logs "Remote database looks like empty" and never starts watching. PUT both from the live DB into the shadow (`del(._rev)`, plus the shadow's `_rev` if one exists) and compare hashes. If the bridge already ran without them, move aside its state under `/deno-dir/location_data` before restarting.
- [ ] **Step 2:** Write the ExternalSecret; `kubectl kustomize` renders; `flux-local test` passes (or the repo's usual render check).
- [ ] **Step 3:** Commit (scope `vault-sync`).

### Task 3: Shadow bridge (one-week trial)

**Files:**
- Modify: `kubernetes/apps/productivity/vault-sync/app/helmrelease.yaml`: add controller `bridge`.
- Modify: `kubernetes/apps/productivity/vault-sync/app/pvc.yaml`: add `vault-sync-bridge-shadow` (5Gi, longhorn-2-replica) and `vault-sync-bridge-state` (1Gi).

**Interfaces:**
- Consumes: the image (Task 1) and Secret `livesync-bridge-config` (Task 2).
- Produces: controller `bridge` (deployment, `strategy: Recreate`, 1 replica), with podAffinity to `app.kubernetes.io/controller: syncthing` copied from the committer. Mounts: the Secret at `/app/dat/config.json` (subPath), `vault-sync-bridge-state` at `/deno-dir/location_data`, `/tmp` emptyDir, and in **shadow** mode the `vault/` subdirectory of `vault-sync-bridge-shadow` at `/vault` (subPath `vault`, created as 568 by init container `shadow-dir`, because the volume root holds a root-owned `lost+found`; #2803). The container runs as 568:568, `readOnlyRootFilesystem: true`; requests 50m/256Mi, limit 2Gi (512Mi was OOMKilled during the initial fill).

- [ ] **Step 1:** Add the controller and PVCs; reconcile; the pod is Running and its log shows both peers started with no configuration-mismatch error from `useRemoteTweaks`.
- [ ] **Step 2:** Initial fill: within 30 min the shadow volume holds the vault. Verify: `diff -rq` between the shadow `/vault` and the Syncthing replica `vault/`, both ignore-listed, shows only paths changed since the last desktop LiveSync sync. List any others in the trial notes.
- [ ] **Step 3: Phone → storage test:** Derek edits a scratch note on the phone; it appears in the shadow volume within 2 min of the phone's sync.
- [ ] **Step 4: Storage → DB test:** `kubectl exec` writes `_bridge-test/new-dir/first.md` (new folder and file in one command) into the shadow volume. Its document appears in the shadow DB's `_changes` within 1 min, or after the next restart at the latest (Review Focus 5).
- [ ] **Step 5: Restart test:** scale `bridge` to 0, delete `_bridge-test/new-dir/first.md` from the shadow volume, scale to 1. Record whether the file returns (Review Focus 1).
- [ ] **Step 6:** Leave it running 7 days. On days 1, 3 and 7, check that the newest daily note is in the shadow volume within 5 min of its phone sync. Report to Derek with the trial notes before Task 5.

### Task 4: Stall detection and daily restart

**Files:**
- Modify: `kubernetes/apps/productivity/vault-sync/app/helmrelease.yaml`: add cronjob controller `bridge-canary`.
- Create: `kubernetes/apps/productivity/vault-sync/app/prometheusrule.yaml`
- Create: `tests/prometheus-rules/vault-sync-bridge.yaml` (promtool test; CI runs it via `scripts/check-prometheus-rules.sh`).

**Interfaces:**
- Produces: alert `LiveSyncBridgeStalled` (severity warning).
- Produces: the canary file `_agents/bridge-canary.txt`, in the replica's vault in live mode or the shadow volume in shadow mode.
  - Not a dot-file, because LiveSync and the bridge skip hidden files unless internal-file sync is on.
  - Not `.md`, so the agent index (`build_index.py`) ignores it.
  - Listed in the vault's `.gitignore` (add it in this task), so the committer does not commit it hourly.
  - With `usePathObfuscation=false` and case-insensitive IDs, its CouchDB document ID is `/_agents/bridge-canary.txt`: LiveSync prefixes `_`-leading IDs with `/` (bridge fix #52). Confirm the ID with `_all_docs?startkey="/_agents/b"` in Step 1.

- [ ] **Step 1: Canary CronJob, hourly.**
  - Writes the current epoch into the canary file through the storage volume (podAffinity, same as the committer).
  - Five minutes later, GETs the document from CouchDB with the bridge user and compares its `mtime` field with the write time. Metadata is not encrypted (`encryptInternalMetadata=false`), so no decryption step is needed.
  - Exposes success through a Pushgateway metric `livesync_bridge_canary_ok` (0 or 1) plus its timestamp.
  - If the cluster has no Pushgateway, it writes `lastSuccess` into a ConfigMap and the alert keys off kube-state-metrics instead. Use whichever the repo already has; grep `pushgateway` first.
  - This tests storage → DB only. DB → storage is covered by Derek's daily notes arriving, and by Task 3 Step 6 during the trial.
- [ ] **Step 2:** Rule: `LiveSyncBridgeStalled` fires when the canary has been not-ok, or stale, for 2 h. Write the promtool test with 5 m sample spacing (the ≤5 m lookback trap) and both cases: ok, then stalled. It must fail before the rule exists and pass after.
- [ ] **Step 3: Daily restart at 04:10 local.** Use an existing restart pattern in the repo if there is one (grep `rollout restart`); otherwise a CronJob with a ServiceAccount allowed only `patch` on `deployments/vault-sync-bridge`. This is the backstop for #73 and the watcher gaps; restarts trigger `scanOfflineChanges`.
- [ ] **Step 4:** Commit (scope `vault-sync`).

### Task 5: Cutover to the live vault (after Derek reviews the trial)

**Files:**
- Modify: the ExternalSecret database value → `obsidian-bluevulpine`; the `bridge` mount `/vault` → `vault-sync-data` subPath `vault`; remove the `shadow-dir` init container and the `bridge-shadow` persistence entry (otherwise deleting the shadow PVC in Step 5 leaves the bridge Pending on its next restart; Syncthing already created `vault/` on `vault-sync-data`).
- Modify (vault, through Syncthing, not git): `~/Obsidian/.obsidian/community-plugins.json`.
- Modify: `kubernetes/apps/productivity/obsidian/app/helmrelease.yaml` (replicas 0, or the ks `suspend: true`).

- [ ] **Step 1: Quiesce.**
  - Derek opens Obsidian on one Mac until LiveSync shows ↑0 ↓0, then closes Obsidian on both Macs.
  - Remove `obsidian-livesync` from `community-plugins.json`. Syncthing carries the change to both Macs; the phone's `.obsidian` is separate and keeps the plugin.
  - Scale the `obsidian` pod to 0.
  - Verify: no LiveSync client except the phone is connected (CouchDB `_active_tasks` and the `obsidian-bluevulpine` `_changes` feed are quiet for 5 min).
- [ ] **Step 2: Snapshot.** Record the replica's HEAD (`git -C ~/Obsidian log -1`) and take a Longhorn snapshot of `vault-sync-data`.
- [ ] **Step 3: Switch.** Point the bridge at the live DB and the live volume, with a fresh `vault-sync-bridge-state` (delete the shadow state), and reconcile.
- [ ] **Step 4: Verify (Review Focus 2 and 3).**
  - After the initial scan, `git status --short` in the replica shows nothing unexpected.
  - A phone edit reaches aurelia within 2 min.
  - A Mac edit reaches the phone on its next periodic sync.
  - No `*.sync-conflict-*` file appears in 24 h.
- [ ] **Step 5: Retire the shadow.** Delete the `_replicator` doc, the shadow DB and the shadow PVC. Commit (scope `vault-sync`).

### Task 6: Records

**Files:**
- Modify (vault `_agents/`): `shared/topics/obsidian-app.md` (the new topology replaces the "cluster-hosted LiveSync container" line); `projects/vault-sync.md`; `shared/decisions.md` (cutover line); `shared/context.md`.
- Create: `docs/runbooks/livesync-bridge.md` in flux-talos, covering: restart, stall alert, re-pin to a new upstream commit, and how to recover a deletion that came back.

- [ ] **Step 1:** Write the runbook and the vault lines; run `python3 _agents/scripts/build_index.py` and `lint_agents.py --json`: 0 errors.
- [ ] **Step 2:** Commit the runbook (scope `docs`).
