# ntfy — Alert Notification Delivery

ntfy is the platform's notification-delivery layer: a self-hosted [ntfy](https://ntfy.sh) server that pushes alerts (initially Heimdall's AlertManager) to phones. It runs as a standalone Crossplane composition (not part of the Heimdall stack) so other sources — notably the future Knarr bridge — can reuse it.

Design + plan: [`docs/plans/2026-05-21-alert-notification-routing-design.md`](../docs/plans/2026-05-21-alert-notification-routing-design.md) and the companion `-plan.md`.

## What this deploys

- `xrd.yaml` / `composition.yaml` / `claim.yaml` — an `XNtfy`/`Ntfy` composite that renders the ntfy Deployment, Service, ConfigMap, and PVC via provider-kubernetes, env-aware off `EnvironmentConfig/cluster-identity`:
  - **GKE:** active (`replicas: 1`), Service exposed to the tailnet (device `ntfy-gke`).
  - **Homelab:** active too (`replicas: 1` everywhere; Alertmanager posts to the Service in every realm), tailnet-exposed only when the cluster identity has a `tailnetNode` (see Device naming).
- Deployed by ArgoCD via `../apps/ntfy-app.yaml` (sync-wave 6, after the Tailscale operator at wave 4).

## Reachability model

ntfy is reached over **Tailscale**, never a public endpoint. The Tailscale Kubernetes operator (`../apps/tailscale-operator-app.yaml`) joins the cluster to the tailnet and, for any Service annotated `tailscale.com/expose`, creates a proxy device with a MagicDNS name. Phones on the tailnet reach `http://ntfy-gke.<tailnet>.ts.net`; nothing is exposed publicly.

## Prerequisites: Tailscale setup

### 1. Install the Tailscale client (operator host / your devices)

Use the **official installer** from <https://tailscale.com/download> — Chocolatey/winget lag a few versions, and the official MSI bundles the GUI/tray components. After install, `tailscale up` opens a browser to log in.

**Login uses an external SSO provider (Google, GitHub, Microsoft) — Tailscale has no native account system, by design.** Sign in with whichever provider owns your tailnet (e.g. Google).

On Windows the CLI is added to PATH at install, but already-open shells won't see it until restarted; call it by full path (`"/c/Program Files/Tailscale/tailscale.exe"`) or open a new shell.

### 2. OAuth client for the operator

In the Tailscale admin console → Settings → OAuth clients, create a client with **both** of these scopes — both tagged `tag:k8s-operator`:

- **Devices → Core → write**
- **Auth Keys → write**  ← easy to miss; the operator mints its own auth key at startup, and without this scope it fails with `creating operator authkey: ... not enough permissions (403)`.

Save the client id/secret to the gitignored root `.env`:

```bash
export TS_OAUTH_CLIENT_ID=<id>
export TS_OAUTH_CLIENT_SECRET=<secret>
```

### 3. ACL: tag owners + access grant

In the policy editor:

```jsonc
"tagOwners": {
  "tag:k8s-operator": ["autogroup:admin"],
  "tag:ntfy":         ["tag:k8s-operator"]
},
"grants": [
  { "src": ["autogroup:member"], "dst": ["tag:ntfy"], "ip": ["80"] }
]
```

`tag:ntfy` must be owned by `tag:k8s-operator` so the operator may apply it to the ntfy proxy device. The grant lets your devices (incl. your phone) reach `tag:ntfy` on port 80. (Older tailnets use an `acls` block: `{"action":"accept","src":["autogroup:member"],"dst":["tag:ntfy:80"]}`.)

### 4. operator-oauth secret

The operator reads its creds from a Secret named `operator-oauth` in the `tailscale` namespace (keys `client_id` / `client_secret` — underscores). Create it from `.env`:

```bash
kubectl create namespace tailscale
kubectl create secret generic operator-oauth -n tailscale \
  --from-literal=client_id="$TS_OAUTH_CLIENT_ID" \
  --from-literal=client_secret="$TS_OAUTH_CLIENT_SECRET"
```

## Phone app

Install the **ntfy app** (iOS App Store / Google Play / F-Droid). The phone must be on the tailnet (Tailscale app installed + logged in). To subscribe:

1. In the ntfy app → "Subscribe to topic".
2. Set the **server** to the self-hosted URL — `http://ntfy-gke.<tailnet>.ts.net` — **not** the default `ntfy.sh` (the default public server won't see our self-hosted topics).
3. Topic: subscribe to **all three** — `heimdall-watched`, `heimdall-workload`, `heimdall-info`. Alerts route by *function*, not severity, so a single topic sees only part of the picture. Subscribing to one and assuming it carries everything is how an empty topic gets mistaken for a broken alert pipeline.

Each topic is pinned to a fixed priority, so the tier is chosen by AlertManager routing rather than re-derived per alert: `heimdall-watched` → 4 (heads-up popup), `heimdall-workload` → 3 (sound), `heimdall-info` → 2 (drawer only). Set per-topic overrides in the app if you want a tier louder or quieter — that per-topic control is the whole reason the topics are split.

**Nothing is published at priority 5 today**, deliberately: 5 is reserved until these alerts have earned enough trust to wake someone at 3am. Since piercing Do Not Disturb requires priority 5 *and* an Android-side grant, that means **no alert currently pierces DND** — expected, not a misconfiguration.

If a tier is later promoted to 5, the DND override is a separate, Android-only step: **piercing Do Not Disturb is an Android-side grant, not something priority alone achieves** — verified during homelab testing (a backgrounded phone in DND received the push silently). Grant the ntfy app's max-priority channel the override: long-press an ntfy notification → Settings → the "Max priority (5)" channel → enable "Override Do Not Disturb" (or Settings → Notifications → Do Not Disturb → Apps → add ntfy). Only the max channel needs it, so lower tiers stay quiet. iOS apps can't bypass Focus/Do Not Disturb at all except via Apple's *Critical Alerts* entitlement (a special provisioning profile, not configured here). (How priority is set, and the auth model, are covered in [Alert formatting & auth](#alert-formatting--auth).)

### Android tuning (learned during homelab testing)

Android's notification controls have fanned out into per-channel sub-types, easy to lose in Settings. The reliable way in: **long-press a received ntfy notification → its gear/Settings**, rather than hunting blind through system Settings. Worth setting:

- **Set per-topic priority overrides** — the reason the topics are split at all. The server pins each tier (4/3/2), and the app lets you raise or lower any of them on the phone without touching the cluster. The max-priority "Override Do Not Disturb" grant described above only matters once something is actually published at 5, which nothing is today.
- **Disable notification "bundling"/grouping** for ntfy so alerts show individually rather than collapsed into a group.
- **Allow the app to run in the background** (exempt from battery optimization). Self-hosted ntfy has no Firebase/FCM path, so instant delivery relies on the app holding a persistent connection to the server; if Android sleeps the app, pushes are delayed until it next wakes.
- **Prefer WebSockets** for the subscription connection (the app suggests this) — the more efficient transport for that persistent connection. It passes through the Tailscale operator proxy fine (the WS upgrade is just HTTP over the forwarded TCP) and needs no server-side change; ntfy supports it natively.

## Alert formatting & auth

AlertManager can't set ntfy's `Priority` header (its webhook sends a fixed JSON body, no custom headers), so formatting and priority happen **server-side** via a named ntfy template. The `ntfy-templates` ConfigMap (`heimdall-template.yaml`) is mounted at ntfy's default `--template-dir` (`/etc/ntfy/templates`) and ships one template per tier — `heimdall-watched.yml`, `heimdall-workload.yml`, `heimdall-info.yml`. AlertManager posts to `…/<topic>?template=<topic>`, so the topic and its template share a name and move together. ntfy renders:

- **title** ← `alertname [status]`
- **message** ← one line per alert, preferring `annotations.description` and falling back to `annotations.summary`
- **priority** ← a constant baked into each template (`heimdall-watched` → 4, `heimdall-workload` → 3, `heimdall-info` → 2), *not* derived from `severity`. The tier is already decided by AlertManager routing; deriving it again here would be a second source of truth that can disagree with the first.

`heimdall.yml` is also still shipped, mapping `severity` to a priority the old way. It exists only so an environment still running the pre-tier AlertManager config renders rather than failing to publish; the two environments do not re-hydrate in lockstep. Remove it, and the matching `heimdall-alerts` topic, once nothing publishes to them.

The template ships as a plain manifest (not inside the composition) so its `{{ … }}` reach the cluster verbatim — the composition's body is itself go-templated, which would otherwise eat the braces.

Auth is **declarative**, set in `server.yml` by the composition — no manual `ntfy access` command. `auth-default-access: deny-all` blocks everything, and a single grant —

```yaml
auth-access:
  - "everyone:heimdall-*:rw"
```

— lets anonymous clients publish and subscribe to the whole `heimdall-*` topic namespace (verified against ntfy v2.23.0: the `everyone` identifier and `rw` code work; an anonymous publish to a `heimdall-` topic returns 200, any other topic 403). AlertManager and the phone both connect anonymously. The **tailnet remains the network perimeter** — only tailnet members reach port 80 (per the `tag:ntfy` ACL grant), so anonymous-but-tailnet-gated is the intended model; every topic outside the prefix stays denied.

The grant is a **wildcard rather than a single topic** because alerts route by function across `heimdall-info`, `heimdall-workload` and `heimdall-watched`. Naming each one individually meant that adding a tier silently produced a topic the phone could not subscribe to — which presents as "ntfy asks for a username and password" rather than as a missing grant.

> **`server.yml` is read at startup, so changing the ACL requires restarting ntfy.** Crossplane updates the `ntfy-server-config` ConfigMap in place, and the Deployment carries no checksum annotation over it, so nothing rolls the pod — the file on disk changes while the running server keeps enforcing the ACL it booted with. Until a config-checksum annotation is added to the pod template (worth doing; it needs `crossplane render` to verify the go-templating, which was not available when this was written), finish any ACL change with:
>
> ```bash
> kubectl --context <ctx> rollout restart deployment/ntfy -n ntfy
> ```
>
> The symptom of skipping it is indistinguishable from the bug the ACL change fixes: publishes keep returning 403 and the topic stays empty, while git, ArgoCD, and the ConfigMap all look correct.

## Device naming

- The exposed Service's proxy device is named from the cluster identity: `ntfy-<tailnetNode>`, where `tailnetNode` comes from EnvironmentConfig `cluster-identity`. GKE keeps `ntfy-gke` (prod clusters get the cluster name); lab clusters get no `tailnetNode` and are not exposed; only `tailnetNode: stamped` (test clusters) gets a stamped name. Exposure follows `tailnetNode` being non-empty, not the environment; with it empty the Service is not exposed and `base-url` is unset. Distinct names avoid MagicDNS collisions across clusters and during the active/passive failover window.
- The claim carries only `tailnet` (the realm-wide MagicDNS suffix), so `base-url` is `http://ntfy-<tailnetNode>.<tailnet>` and the claim file is identical on every cluster.
- The operator's own device lingers after a cluster is destroyed and is pruned by hand (the Task 19 script).

## Gotchas

- **Tagged nodes show "Expiry disabled"** in the console — expected. Tailscale disables key expiry for tagged (infrastructure) devices so they don't get logged out on the user-device expiry cycle.
- **The operator's own device does not auto-remove on `helm uninstall`** — proxy devices clean up when their Service is deleted, but the operator node lingers and needs manual deletion (admin console, or `DELETE /api/v2/device/<id>`). Matters only on teardown; the operator runs persistently in normal use.

## Testing

- **Validate the OAuth credential directly** (no redeploy) by exchanging client-credentials for a token and minting a throwaway `tag:k8s-operator` auth key via the API — this exercises the exact `auth_keys` operation the operator needs and surfaces scope/tag problems immediately.
- **Smoke test** the full path by exposing a throwaway Service tagged `tag:ntfy` with a unique `ntfy-test-<timestamp>` name and curling it over the tailnet from any tailnet device, then tearing down and verifying no lingering devices.
- For **automated tests**, use `ntfy-test-<unique>` names plus **ephemeral** Tailscale nodes (so crashed-test stragglers auto-expire) plus explicit teardown — belt and suspenders against dirty tailnet state.

## Secrets

`operator-oauth` (Tailscale) lives in a Kubernetes Secret per environment for now; migrate to OpenBAO when it ships, consistent with the Gitea-credentials trajectory. ntfy itself needs no secret today — the `heimdall-*` topics are anonymous and tailnet-gated (see [Alert formatting & auth](#alert-formatting--auth)); a future authenticated topic would add a token here.
