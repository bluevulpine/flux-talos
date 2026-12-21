# hermes

[Hermes Agent](https://hermes-agent.nousresearch.com/) (Nous Research) running as a
supervised gateway serving the browser Webapp, authenticated against Authentik
over standard OIDC.

## Why in-cluster and not the TrueNAS app

TrueNAS ships a one-click community-train app (`ix-dev/community/hermes-agent`), and
it is genuinely well maintained — the catalog tracks upstream within 0–1 days. It was
rejected on blast radius, not on quality.

TrueNAS is what this cluster *recovers from*: tns-csi serves every NFS/iSCSI/NVMe-oF
PV, and Garage holds Thanos, CNPG backups, the kopia backup repository (kopiur;
VolSync before 2026-10), and the Talos etcd
backups. An agent with a `terminal` tool does not belong on the recovery asset. The
availability argument for putting it on the NAS ("the cluster can't restart it") is
real but narrow — with 7 nodes it only matters when the agent reboots its *own* node,
which `approvals.deny` covers, or when the whole cluster is down, which is not a job
for an LLM agent.

## Decisions worth not re-litigating

**`strategy: Recreate`.** Upstream: *"Never run two Hermes gateway containers against
the same data directory simultaneously — session files and memory stores are not
designed for concurrent write access."* A RollingUpdate would briefly run two pods
against one RWO PVC.

**Runs as root, drops to uid 10000.** This is the one app here that does not use the
usual `runAsNonRoot: true`. The image entrypoint is an s6-overlay dispatcher that must
start as root to fix ownership on `/opt/data` before dropping. `CHOWN`, `DAC_OVERRIDE`,
`SETGID`, `SETUID` are exactly what that drop needs and everything else is dropped —
the same set the TrueNAS catalog app grants. `HERMES_ALLOW_ROOT_GATEWAY` is **not**
set, so the agent process itself never runs as root.

**API server on the pod IP, gated by Cilium.** The OpenAI-compatible API listens on 8642. Since Paperclip slice one
it binds `0.0.0.0` and the Service exposes it as port `api`, so Paperclip can POST
`/v1/runs` — and `ciliumnetworkpolicy.yaml` is what narrows the unattended-approval
surface (see below) instead of the bind address: ingress to 8642 is allowed from
`app.kubernetes.io/name=paperclip` pods in `ai` and no other pod; the Webapp's 9119
is re-allowed from the `internal` Gateway's Envoy pods. **Known gap:** Cilium's
`allow-localhost` default exempts the local node from policy, so `hostNetwork` pods on
whichever node runs hermes (cilium-agent, node-exporter) can still reach 8642;
`API_SERVER_KEY` is the guard there. Closing that means `allow-localhost: policy`
cluster-wide, which was judged too wide a change for this. The policy is ingress-only
on purpose (an egress block would cut every outbound platform). The liveness probe
stays `exec`+`curl` so it never depends on the policy.

**One hostname.** `webapp.public_url` adds its exact host to the Webapp's
Host / WebSocket-Origin guard, so a second entry point (a Tailscale MagicDNS name, say)
would be rejected at the WebSocket handshake. There is no `tailscale` GatewayClass in
this cluster anyway — only `envoy`. Tailnet clients reach the same internal HTTPRoute:
the `ts-exit-node` Connector advertises `172.16.8.0/24` and the internal gateway is
`172.16.8.2`.

**`longhorn-1-replica-local`.** `dataLocality: best-effort` keeps the single replica on
the pod's node without the hard pin of strict-local, so a Talos drain can still move the
agent and rebuild locally. kopiur provides the redundancy — `Snapshot` copyMethod,
because a `Direct` copy would read a live SQLite `state.db` mid-write. (Not because of
RWO: kopiur co-locates a `Direct` mover onto the volume's node, verified in W8.)

**A ServiceAccount token, with RBAC.** app-template defaults
`automountServiceAccountToken` to `false`; the HelmRelease sets
`defaultPodOptions.automountServiceAccountToken: true` and enables the chart-created
`serviceAccount.app` (`hermes`), so the pod gets a projected SA token and kubectl inside it
uses in-cluster config. That was chosen over a kubeconfig Secret: nothing to mint, store
in OpenBao or rotate by hand. The token is bound to the pod (invalid once the pod is
deleted) and rotated by the kubelet, but it is not short-lived: the apiserver's default
`--service-account-extend-token-expiration` gives it an expiry of up to a year, so a copy
that leaves the pod stays valid until the pod goes. The chart-created SA is required
because app-template's controller does not adopt a same-name SA declared outside the
chart. What the `hermes` SA can do is set in two places, and widening either is a
deliberate, reviewed change:

- `app/rbac.yaml`: cluster-wide **read-only** (`hermes-agent-reader`): workloads, events,
  PVCs, Flux, Gateway API, metrics, and backup state (kopiur). No Secret verbs.
- `kubernetes/apps/games/rbac.yaml`: a namespaced **operator** role in `games` only, for
  game-save resets: exec, pod delete, deployment patch/scale, Job create/delete, and
  creating kopiur Snapshots (a backup before a reset). Its jobs/exec rights can reach
  `games` Secrets; the file says so.

What it **cannot** do with the token: read any Secret outside `games` (inside it, see the
caveat above), or change anything outside `games`. It cannot apply, delete, patch or
reconcile workloads or Flux objects anywhere else, and it has no Talos access at all. A cluster change still goes through git
and Flux. If it needs more than this, widen the role in git; never hand-apply with an
admin kubeconfig.

## First boot is not zero-touch

The image ships `docker-cli`, `openssh-client`, node 26 and `uv`, but **no kubectl, helm,
or talosctl**, and `/opt/hermes` is read-only. The SA token is mounted regardless; a kubectl
binary the agent downloads (to `/tmp` or `/opt/data`) picks up in-cluster config with no
kubeconfig. There is also no provider config until you create one.

```sh
kubectl -n ai exec -it deploy/hermes -- hermes setup
```

Anything that must survive a restart goes under `/opt/data` (which is `HERMES_HOME`);
`/tmp` is an emptyDir and is not persisted.

## The LLM credential is deliberately NOT in the ExternalSecret

Both supported Anthropic paths establish the credential inside `/opt/data`, not via env:

- **OAuth (Claude Max)** writes a refreshable token to `auth.json`, which Hermes rewrites
  on every refresh. There is no env-var form of it, so an ExternalSecret cannot carry it.
- **API key** can come from env — but if `ANTHROPIC_API_KEY` is set, the credential-pool
  loader auto-seeds a pool entry from it. A placeholder or stale value therefore does not
  sit inert; it becomes a selectable credential that fails at call time.

So `hermes setup` (or the Webapp's settings, which edit the same `.env` on the
PVC) owns this, and the PVC is backed up by kopiur. This is a deliberate deviation from
the repo's usual "every secret via OpenBao" pattern — the alternative is an env var that
can silently poison the credential pool.

**Read the billing note before choosing OAuth.** Upstream is explicit: the Anthropic OAuth
path *"only works if you're on a Claude Max plan and have purchased extra usage credits.
The base Max plan allowance (the usage included in Claude Code by default) is not consumed
by Hermes — only the extra/overage credits you've added on top are."* Claude Pro cannot
use this path at all.

## Webapp

The browser UI at `https://hermes.derekjacobs.dev` is the gateway's Webapp (Hermes Desktop's
workspace in a browser), served by the gateway process on 9119. It replaced the deprecated
web dashboard (`HERMES_DASHBOARD=1`, an s6 slot running a second copy of Hermes) on
2026-12-21, after the image moved to v1.0.8 (the Webapp shipped in v0.23.0).

Its settings are in `/opt/data/config.yaml`, not the HelmRelease, because the gateway reads
them from there (set with `hermes config set`, as the gateway user):

| Key | Value | Why |
| --- | --- | --- |
| `webapp.enabled` | `true` | off by default |
| `webapp.host` | `0.0.0.0` | the default `127.0.0.1` is unreachable from Envoy |
| `webapp.port` | `9119` | the Service and HTTPRoute port, kept from the dashboard |
| `webapp.public_url` | `https://hermes.derekjacobs.dev` | OAuth callback and the Host/Origin guard. The Webapp ignores `HERMES_DASHBOARD_PUBLIC_URL` |
| `dashboard.trusted_proxies` | `["10.69.0.0/16"]` | lets Envoy's `X-Forwarded-Proto: https` mark session cookies `Secure` |

`trusted_proxies` is the whole pod CIDR because the `internal` Envoy pods can land on any
node. That is safe only because `ciliumnetworkpolicy.yaml` admits nothing but those Envoy
pods to 9119: change one, re-check the other. Hermes rejects `*` and `/0`.

Sign-in is unchanged: the gateway reads the same `HERMES_DASHBOARD_OIDC_*` variables (issuer
and scopes in the HelmRelease, client ID from `hermes-secret`) and the same Authentik
redirect URI, `/auth/callback`. The dashboard's own pages (Chat, Config, Keys, Models, System) are
gone. The Webapp's Settings and Capabilities replace them.

Settings apply on gateway start only. The deprecation banner's `hermes gateway migrate
--backends` cannot do this move by itself in a container: the dashboard slot is declared by
the image, so removing `HERMES_DASHBOARD` from the HelmRelease is the step it asks for.

**After a restore:** these keys exist only on the PVC. A kopiur restore from a snapshot
older than 2026-12-21, or a fresh PVC, starts the gateway with no Webapp: nothing listens on
9119, the route 503s, and nothing else signals it. Re-apply the table as the gateway user,
then restart the pod:

```bash
H=(kubectl -n ai exec deploy/hermes -- /command/s6-setuidgid hermes hermes)
"${H[@]}" config set webapp.enabled true
"${H[@]}" config set webapp.host 0.0.0.0
"${H[@]}" config set webapp.port 9119
"${H[@]}" config set webapp.public_url https://hermes.derekjacobs.dev
"${H[@]}" config set dashboard.trusted_proxies '["10.69.0.0/16"]'
```

**Undo:** first `hermes config set webapp.enabled false` (inert until the next start), then
revert the PR that removed `HERMES_DASHBOARD`. In the other order the reverted pod starts
with the Webapp and the dashboard both wanting 9119.

## Authentik

Register a **public** OIDC application with authorization-code + PKCE (S256) — the
`self_hosted` sign-in plugin does not support confidential clients, so there is
no client secret.

- Redirect URI: `https://hermes.${SECRET_DOMAIN}/auth/callback`
- Issuer: `https://sso.${SECRET_DOMAIN}/application/o/hermes/`

**`offline_access` is required, and is not the plugin default.** The bundled scopes are
`openid profile email`. Without `offline_access` Authentik issues no refresh token, and the
Webapp (the same sign-in code the old dashboard used), which stores the ID token as the
session credential and re-verifies it on every
request — expires at the ID token's `exp`. Authentik ties that to `access_token_validity`,
which defaults to **5 minutes**, so the symptom is a full interactive re-login every five
minutes. Raising `access_token_validity` is the wrong fix: Gitea and Grafana run the same
5-minute setting happily, because they mint their own app session after the handshake
instead of re-checking the IdP per request. The `offline_access` scope mapping must also be
assigned to the provider in Authentik for the request to be granted.

`groups` is requested too: the plugin fills `Session.org_id` from `org_id`/`organization`,
falling back to a joined `groups` claim, so without the scope that field is empty. It is
presentation only — there is still no authorization decision made from it.

**This trades a short expiry for a renewable one — know what that costs.** Before the scope
was requested, the 5-minute ID token put an incidental 5-minute ceiling on a stale session.
With a refresh token the session is silently renewable for up to `refresh_token_validity`,
**30 days** on this provider. Because the gate authenticates but does not authorize (below),
deprovisioning a user in Authentik no longer ends their Webapp session on its own —
revoke the token or the Authentik session too. That is the normal OIDC bargain and the
5-minute ceiling was never a real access control, but it was doing something, and this
removes it.

**The OIDC gate authenticates but does not authorize.** Hermes has no Webapp-side
user allowlist — any identity Authentik issues an ID token for gets in. Restrict access
with an Authentik policy/group binding on the application, not in this repo.

If the ExternalSecret has not synced, the Webapp **refuses to serve** rather than
serving unauthenticated: a non-loopback bind with no registered sign-in provider is a hard
fail-closed error. Unlike the old dashboard, which exited, the gateway itself keeps
running, so the agents stay up, and logs `Webapp unavailable: <reason>`. Nothing listens
on 9119 then, so the route should 503. `hermes webapp --status` in the pod prints the reason.

## Multiple users

Not in the way the word usually means. One gateway is one operator console: everyone who
logs in shares the same sessions, memory, API keys, Config and Skills pages. The OIDC
session carries `user_id` / `email` / `org_id` (from group claims), but nothing is
partitioned by it.

**Profiles** are the isolation unit — separate `config.yaml`, `.env`, `SOUL.md`, memory,
sessions, skills and cron per profile, with credentials never shared across them. They
are per-*agent*, not per-*person*; the Webapp has an agent switcher and anyone
logged in can use it. This pod runs several agents as profiles of one multiplexing
gateway. That is switched on by `GATEWAY_MULTIPLEX_PROFILES: "true"` in the
HelmRelease env, **not** left to the implicit default, which refuses under s6. See
"Adding an agent profile" below.

## Before giving it more cluster access

It already holds the read-only SA token above. This section is about anything beyond that:
a wider role, an admin kubeconfig, or a talosconfig.

`approvals.unattended_mode` defaults to `deny` for `api_server` / `webhook` sessions —
there is no human to answer, so dangerous commands are refused instantly. Interactive
surfaces (the Webapp, Telegram, Discord, Slack) route approvals to real buttons and
work normally. Do not flip `unattended_mode` to `approve` to "make automation work": that
is YOLO for anything that reaches the endpoint.

When you do hand it a kubeconfig or talosconfig, add `approvals.deny` globs for its own
node in both hostname and `10.0.10.x` form. That list is consulted **before** `--yolo`
and `approvals.mode: off`. It is a guardrail, not a boundary — glob matching on shell
strings is dodgeable — so it covers the accident, not the adversary.

## Matrix

Agents talk on the derekjacobs.dev homeserver (`kubernetes/apps/matrix`) as their own
users, via Hermes' built-in Matrix gateway with **E2EE required**. Bosun (the default
profile) is `@bosun:derekjacobs.dev`, device `BOSUNHERMES`. Wasp is `@wasp:derekjacobs.dev`,
device `WASPHERMES`. Design and evidence:
`docs/superpowers/specs/2026-10-03-hermes-matrix-pilot-design.md`.

**The identity is a MAS account plus a compatibility token, not an Authentik user.**
Authentik login is browser-only, so agents use a token instead:
`mas-cli manage register-user` followed by `issue-compatibility-token <user> <DEVICE>`.
That gives one device per process, so a second consumer later only needs a second
token for a new device ID on the same account. CLI-issued compatibility tokens **do not
expire**: MAS stores `expires_at = NULL`, and Bosun's token was still valid after 28h
(checked 2026-10-05). They are revoked only by `kill-sessions` or `lock-user`, so there is
no refresh path to build. Never pass
`--yes-i-want-to-grant-synapse-admin-privileges`.

Where each setting must live. This is decided by the loader, not by preference:

| Setting | Where | Why |
| --- | --- | --- |
| `MATRIX_ACCESS_TOKEN`, `MATRIX_RECOVERY_KEY` | OpenBao → secret path | They are credentials. |
| `MATRIX_HOMESERVER`, `MATRIX_E2EE_MODE=required` | secret path too | The adapter's credential pass rewrites `extra.homeserver` from `MATRIX_HOMESERVER`, so a YAML-only homeserver is blanked to `""` and `connect()` aborts. |
| `MATRIX_RECOVERY_KEY_OUTPUT_FILE` | secret path, a **per-profile** path | It is read only through the scoped secret reader. The file is opened `O_EXCL`, so it must not exist when the profile first boots. |
| `platforms.matrix.device_id`, `platforms.matrix.allowed_users` | the profile's `config.yaml` | These survive the env pass. |

The "secret path" is a mounted `profile.env` read by `secrets.command`, for every profile.
The default profile (Bosun) also gets process env via `hermes-secret` (its only path
before the file; the file wins at startup when both are set). Its file (`externalsecret-profile-default.yaml`, read via `secrets.command`
in `/opt/data/config.yaml`) exists because under multiplexing the cron scheduler's secret
scope sees only `.env` and `secrets.command`, never process env. Without the file, the
cron preflight blocked every job delivering to `matrix` as "not connected". **Never put
`MATRIX_*` in `/opt/data/.env`.** In the launch scope `.env` beats process env, so it
would shadow OpenBao.

**First boot bootstraps cross-signing** and writes the recovery key to the output file.
Move it into OpenBao straight away; it is piped, never printed. Then delete the file and
force-sync the ExternalSecret. Until that happens, a second restart would try to bootstrap
again and fail on the existing file. Once the key is stored, restarts verify silently.

**Federation with bluevulpine.net needs three non-obvious pieces** (#2059, #2062):
- Synapse `hostAliases` pin both `matrix.*` hosts to the Pangolin VPS.
- CoreDNS answers the `bluevulpine.net.` zone from public DNS.
- Synapse runs with `ndots:1`.

All three exist because split-horizon DNS hands Synapse the internal gateway, and
Synapse's SSRF guard refuses it. **Do not** "fix" that with `ip_range_whitelist`:
`172.16.8.2` fronts every LAN-only route, and the whitelist also governs pushers.

**Known limits:**
- **Element's "Verify User" (interactive verification) cannot complete.** The adapter has
  no SAS handler. The device is still cross-signed by the agent's own key, which is what
  matters for encryption.
- **The first message of the very first DM between two servers that have never met can
  be undecryptable.** Element encrypts before it knows the remote device. This happens
  once per server pair, not once per DM.
- **Rotating any agent's credentials restarts every agent.** Reloader rolls the whole pod
  (`strategy: Recreate`), and Bosun drops too.

## Adding an agent profile

One pod, one multiplexing gateway, one Hermes profile per agent. Each profile gets its
own secret scope, `state.db`, memory, SOUL and adapters. Two worked examples: Wasp
(#2057, #2064) for a chat-platform agent (Buzz + Matrix) and Deckhand (#2161) for a
Paperclip-driven one. `<agent>` is lowercase (`pollen`); `<Agent>` is the OpenBao field
prefix (`Pollen`); `<DEVICE>` is uppercase alphanumeric (`POLLENHERMES`).

**OpenBao layout:** `secret/agents/<agent>/profile` holds the profile's credentials
(`<Agent>__ApiServerKey`, `<Agent>__Paperclip__APIKey`, `<Agent>__Matrix__*`, ...).
A GitHub App, if the agent commits, lives at `secret/github-apps/<app>` and is read by
`gh-as-bot.sh` directly, never through `profile.env`. Shared, non-secret values
(`PAPERCLIP_API_URL`, relay URLs) are literals in the template, not Bao fields. Wasp
predates this layout and still reads `secret/hermes-wasp`; it moves when convenient.

**Trust boundary:** the four profiles (Bosun, Wasp, Deckhand, Aurelia) share one process,
so each can read every mounted `profile.env` and, via `gh-as-bot.sh`, mint any GitHub
App token the pod's Bao policy allows. Commit authorship therefore records which profile
*chose* a credential, not a hard boundary. Accepted while all profiles are operator
agents of equal trust; see the last paragraph of this section for the alternative.

**Why a file and not env:** under multiplexing, the process environment is the *default*
profile's credentials only. A named profile resolves secrets from its own files and
never borrows. So its secrets arrive as a mounted `profile.env`, read by the profile's
own `secrets.command`. The mount is a directory, **not** a `subPath`, because a `subPath`
mount never receives Secret updates.

1. **Identity.** *Paperclip-only agent (Deckhand, Aurelia):* skip the Matrix steps.
   Create the agent's Paperclip API key in the Paperclip UI, then on the Mac with the
   key on the clipboard:
   ```zsh
   pbpaste | bao kv put -mount=secret agents/<agent>/profile \
     <Agent>__ApiServerKey="$(openssl rand -hex 32)" <Agent>__Paperclip__APIKey=-
   ```
   (`=-` reads stdin, so the key never touches disk, the screen or history.) An agent
   that is both Matrix and Paperclip does **one** `put` and then `patch`es the rest: a
   second `put` replaces every field. *Matrix agent:* the agent operating the cluster
   runs this itself. Derek
   decided this on 2026-10-03, reversing the pilot spec's "Derek runs the token step". It is
   safe because `bao kv` is an approval-gated ask rule, and the token goes straight from
   `mas-cli` into OpenBao; it is never printed:
   ```bash
   export BAO_ADDR=https://openbao.derekjacobs.dev   # only ~/.zshrc sets it; /bin/bash scripts do not
   kubectl -n matrix exec deploy/matrix-stack-matrix-authentication-service -- \
     mas-cli manage register-user -y -d <Agent> <agent>
   T=$(kubectl -n matrix exec deploy/matrix-stack-matrix-authentication-service -- \
     mas-cli manage issue-compatibility-token <agent> <DEVICE> 2>&1 | grep -o 'mct_[A-Za-z0-9_]*' | head -1)
   # NEW path → put, seeding EVERY field the agent's profile.env template references:
   [ -n "$T" ] && bao kv put -mount=secret agents/<agent>/profile <Agent>__Matrix__AccessToken="$T" \
     <Agent>__Matrix__RecoveryKey= <Agent>__ApiServerKey="$(openssl rand -hex 32)" \
     <Agent>__OtherField=…; unset T
   ```
   - **`put` only creates.** On an existing path it **replaces every field**, so every
     later write (recovery key, rotation, other credentials) uses `patch`. `patch` fails
     on a path that doesn't exist yet, which is why step 1 uses `put`. If the agent
     already has a path (Wasp did), use `patch` here too.
   - Seed every field the template references, even ones that are still empty. A
     missing field fails the v2 template, and with it the whole Secret.
2. **Git (one PR):**
   - `app/externalsecret-profile-<agent>.yaml` renders one key, `profile.env`. For a
     Paperclip-driven agent copy `externalsecret-profile-deckhand.yaml` and change the
     name and `<Agent>__` prefix. For a Matrix agent start from that file and add
     **only the `MATRIX_*` lines** from Wasp's, with `MATRIX_RECOVERY_KEY_OUTPUT_FILE`
     at `/opt/data/profiles/<agent>/…`. Everything else in Wasp's file (`BUZZ_*`,
     `GITEA_*`) is **Wasp's own** and must not be copied. `API_SERVER_KEY` is always present: a named profile fails closed on
     `/p/<agent>/v1/...` without it.
   - A `<agent>-secrets` persistence entry in `helmrelease.yaml`: `type: secret`,
     `defaultMode: 0440`, mounted at `/run/hermes-profiles/<agent>`, `readOnly`.
   - Add the ExternalSecret to `kustomization.yaml`.
3. **Merge, then confirm the file is in the pod** before `profile create`. A
   credential that arrives later is never retried, because the rescan signature only
   covers `config.yaml` and `.env`:
   `kubectl -n ai exec deploy/hermes -- cut -d= -f1 /run/hermes-profiles/<agent>/profile.env`
4. **Create and configure the profile as the gateway user.** `kubectl exec` is root, the
   CLI does not drop privileges, and a root-owned profile tree breaks the E2EE store:
   ```bash
   H=(kubectl -n ai exec deploy/hermes -- /command/s6-setuidgid hermes hermes)
   "${H[@]}" profile create <agent>        # no --clone: copies no credentials, and a clone of
                                         # default would inherit secrets.command -> Bosun's Matrix token
   # Gate and model FIRST. The token is already in the mounted file, and it reaches the
   # profile the moment secrets.command is enabled (every config set triggers a rescan).
   # Matrix agents only (both lines):
   "${H[@]}" -p <agent> config set platforms.matrix.device_id <DEVICE>
   "${H[@]}" -p <agent> config set platforms.matrix.allowed_users "@bluevulpine:bluevulpine.net"
   # Paperclip-driven agents: nobody answers approval prompts
   "${H[@]}" -p <agent> config set approvals.mode off
   # ...set the agent's own model:/provider here (see below)...
   "${H[@]}" -p <agent> config set secrets.command.command "/bin/cat /run/hermes-profiles/<agent>/profile.env"
   "${H[@]}" -p <agent> config set secrets.command.override_existing true
   "${H[@]}" -p <agent> config set secrets.command.enabled true   # LAST: this hands it the token
   ```
   - `profile create` seeds the *default* profile's `model:` block (Bosun's Anthropic),
     whose credential the new profile cannot reach. Set the agent's own model and
     provider key before enabling `secrets.command`.
   - `s6-setuidgid` lives in `/command`. It is not on the `kubectl exec` PATH.
   - The order matters: with `allowed_users` set before the token reaches the profile,
     the adapter comes up closed.
5. **Checks:**
   - **Live add:** `/opt/data/gateway_state.json` `served_profiles` gains `<agent>`, and
     there is still exactly one gateway process.
   - **Adapter:** the log shows the agent's Matrix adapter connected as `@<agent>`, with
     no `duplicate_credential`. Paperclip-driven: a `POST /p/<agent>/v1/runs` with the
     profile's `API_SERVER_KEY` returns `run_id` (401 means the key did not reach it).
   - **Ownership:** `find /opt/data/profiles/<agent> ! -uid 10000` prints nothing.
   - **Recovery key:** move it into OpenBao at once, never printed, then delete the
     file and force-sync. A restart before this would re-bootstrap and fail on the
     existing file:
     ```bash
     F=/opt/data/profiles/<agent>/matrix-recovery-key.txt
     kubectl -n ai exec deploy/hermes -- cat "$F" | tr -d '\n' \
       | { read -r K; bao kv patch -mount=secret agents/<agent>/profile <Agent>__Matrix__RecoveryKey="$K" >/dev/null && echo stored; unset K; } \
       && kubectl -n ai exec deploy/hermes -- rm -f "$F" \
       && kubectl -n ai annotate externalsecret hermes-profile-<agent> force-sync="$(date +%s)" --overwrite
     ```
   - **Gating:** an encrypted DM from an allowed user gets a reply. A DM from anyone
     else logs `rejecting invite … from unauthorized user`.
6. **Rotating a token:**
   - Run `mas-cli manage kill-sessions <agent>` **first**. It revokes every session for
     the user, so running it after the re-issue would kill the new token too.
   - Then `issue-compatibility-token <agent> <DEVICE>` for the **same device**. A new
     device ID resets the agent's crypto store.
   - Then patch OpenBao and force-sync the ExternalSecret.
   - Reloader rolls the pod even though the Secret is volume-only (verified), and the
     adapter re-uploads keys and re-signs the device with the stored recovery key.
     Every agent restarts.

Isolation between profiles is Hermes's logical isolation, not a kernel boundary. The
process can read every mounted `profile.env`. That suits agents of equal trust. An agent
that needs a hard boundary gets its own Deployment, with its profile as that pod's
default profile and the same identity and OpenBao layout.
