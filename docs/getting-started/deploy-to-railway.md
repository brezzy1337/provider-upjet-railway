# Deploy the control plane to Railway

_Last updated 2026-12-14 ([Wrapped plane keys](#wrapped-plane-keys) added: `CONTROL_PLANE_PKI_KEY`,
its rotation, the way back, the order before going back to an earlier image and the refusal
messages; its status is on the [roadmap](../roadmap.md); earlier that day the Railway timing of the rewrite); before that 2026-12-13 ([Encryption at rest and key rotation](#encryption-at-rest-and-key-rotation)
added: the key covers every resource type and a rotation rewrites every stored object, with the
steps before the upgrade and the recovery switch `CONTROL_PLANE_ENCRYPTION_REWRITE`; its status is
on the [roadmap](../roadmap.md)); before that 2026-12-10 (the applier kubeconfig `kubeconfig-applier`, which kubeconfig to use for
what, and [The one door](#the-one-door) with its recovery switch `CONTROL_PLANE_ONE_DOOR`, merged
as `7c0a52a` (PR #43) and deployed as `1a1d8df0`; then
the applier's publish allowlist policy (PR #45, merged as `a88c2d5` and deployed as `d3c005b0`),
its banner note and refusals, proven on the native harness only; then the live test of the door
and the applier that day, and how `kubeconfig-applier` was downloaded in it); before that 2026-12-09 (every `CP_` setting renamed `CONTROL_PLANE_`, the live service renamed
and the old names no longer read; the GitHub App's repository access added to the connection step; Later deploys rewritten around the GitHub connection,
Wait for CI and watch paths); before that 2026-12-08 (the public URL runbook: seal `CONTROL_PLANE_DASHBOARD_PASSWORD`, the fourth and
optional secret, and the public listener's failure isolation, from the PR #38 fix round); before
that 2026-12-07 (`main` `99fd1a2` deployed, with the admin dashboard endpoint, the SSH
path to its page run, and the public URL added to the runbook); before that 2026-12-06 (the section on reaching the admin dashboard
over SSH added); before that 2026-12-05 (the `DIGITALOCEAN_TOKEN` scopes corrected after the first live cluster,
the live service's drain window set to 100 s, `main` `5d26702` deployed and then `main` `9153a8d`
deployed; on 2026-11-28 the `DIGITALOCEAN_TOKEN` variable and the drain window at 100 s now that
three more providers run in the container; on 2026-11-26 the window went to 70 s for the composition
functions and the two deploys of that day are noted under Later deploys); otherwise written after
the first deploy, 2026-11-25. The deploy and the `Project` smoke test over the internet passed that
day (the [2026-11-25 report](../reports/2026-11-25.md) has every number); what the page states about
Railway's behaviour was observed on it, read from the service's own configuration, or carries the
date it was checked in Railway's documentation, unless marked **to confirm**._

The control plane is one Railway service built from this repository's Dockerfile, with one volume
and one TCP proxy. Everything the service needs to know about its network, Railway tells it; the
only secrets a person supplies are three, plus three ordinary settings. A fourth secret,
`CONTROL_PLANE_DASHBOARD_PASSWORD`, is optional and needed only with `CONTROL_PLANE_DASHBOARD_PUBLIC=true` (see
[Reaching the admin dashboard over a public URL](#reaching-the-admin-dashboard-over-a-public-url)).
A fifth, `CONTROL_PLANE_PKI_KEY`, is optional as well: it wraps the plane's own keys on the volume
(see [Wrapped plane keys](#wrapped-plane-keys)).

### Setting names: `CONTROL_PLANE_`, formerly `CP_`

Every setting of the image is named `CONTROL_PLANE_<NAME>` since 2026-12-09; before, it was
`CP_<NAME>`. The old spelling is **no longer read**: it was, for one day, until the live service was
renamed (deployment `00516c80` booted without the `NOTE`) and the fallback was removed (PR #41). A `CP_<NAME>` still set is removed from the environment before any
component starts (a leftover `CP_ENCRYPTION_KEY` is still a secret), and the supervisor names it,
never its value, in one `WARNING`. A service set up from an older copy of this page renames each
`CP_` variable to `CONTROL_PLANE_` with the same value; `CONTROL_PLANE_ENCRYPTION_KEY` is entered
again from the backup made at the first deploy, since a sealed variable cannot be read back, and a
different value is not a rename but a new key: the boot is refused by the key's fingerprint, and
without the original key nothing that is encrypted in etcd can be read (see
[Encryption at rest and key rotation](#encryption-at-rest-and-key-rotation)).

## What the service needs

| Item | Value | Notes |
|------|-------|-------|
| Source | this repository, `main`, `RAILWAY_DOCKERFILE_PATH=cluster/images/control-plane/Dockerfile` | the build needs the repository root as its context, so the root directory stays `/`; the Dockerfile is written for Railway's validator, see [The control-plane image on Railway's builder](../architecture/control-plane-image.md) |
| Volume | mounted at `/var/lib/control-plane/state`; a few GB is plenty | the [state root](../architecture/control-plane.md#the-state-root); root-owned mounts are handled by the image; the etcd quota sizes itself to half the volume ([Capacity](../architecture/control-plane.md#capacity-etcd-quota-snapshots-and-memory)); snapshots live on the same volume and are not a backup |
| TCP proxy | application port `6443`, created **before the first deploy** | the API server serves its own TLS; Railway assigns the public `domain:port` |
| `RAILWAY_TOKEN` | a Railway workspace (team) or account token, **sealed** | see [Authentication](authentication.md); project tokens are rejected |
| `CONTROL_PLANE_ENCRYPTION_KEY` | `openssl rand -base64 32`, **sealed**, and backed up elsewhere | the image refuses to boot without it; a sealed variable cannot be read back, and losing the key makes everything it encrypts in etcd unreadable ([Encryption at rest and key rotation](#encryption-at-rest-and-key-rotation)) |
| `DIGITALOCEAN_TOKEN` | a DigitalOcean personal access token, **sealed**, custom scopes (listed under [The DigitalOcean token's scopes](#the-digitalocean-tokens-scopes)), 30-day expiry | handled like `RAILWAY_TOKEN` (same character set, same removal from the environment, same Secret and ProviderConfig shape; see [Cloud and target-cluster providers](../architecture/control-plane.md#cloud-and-target-cluster-providers)); without it the DigitalOcean provider starts and every reconcile fails. Not Full Access and not `api:write`, which is every scope. With a real token a `KubernetesCluster` creates a billable DOKS cluster |
| `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` | `100` recommended | Railway's default SIGTERM-to-SIGKILL window is 0 s; a clean stop takes about 10 s, the worst case 10 components x `CONTROL_PLANE_SHUTDOWN_TIMEOUT` 10 s = 100 s (eight core processes, the four providers included, plus one per composition function in `CONTROL_PLANE_FUNCTIONS`, two by default; see [Composition functions](../architecture/control-plane.md#composition-functions)). It was 60 before the functions and 70 before the three providers of Phase 3 item 2; the live service was raised to 70 on 2026-11-26 with `--skip-deploys` and set to 100 before the deploy of 2026-12-05, which logged no drain warning (below 100 the supervisor warns `100 is recommended`) |
| `CONTROL_PLANE_MEMORY_LIMIT_BYTES` | not needed | Railway exposes the limit through cgroup v2 (`memory.max`); the boot line read `memory limit 22888 MiB (cgroup v2 memory.max)` on a Pro workspace |
| `CONTROL_PLANE_ONE_DOOR` | not needed (default `true`) | `true` keeps [the one door](#the-one-door) shut: only `kubeconfig-applier` changes `KubernetesCluster`s and `Workload`s. `false` is the recovery switch, which removes the admission policy at the next boot. Any other value fails the boot with a `FATAL` line that names the variable |
| `CONTROL_PLANE_MANIFESTS_DIR` | not needed (default `${CONTROL_PLANE_HOME}/manifests`, `/var/lib/control-plane/manifests` in the image) | Where the supervisor reads its own manifests: the one door's `applier-guard.yaml`, `applier-publish.yaml`, `applier.yaml` and `one-door.yaml`, and the dashboard's `dashboard-reader.yaml`. The image ships them there; unset and empty both mean the default. A missing file costs the door or the dashboard with a `WARNING`, never the boot. See [The one door](../architecture/control-plane.md#the-one-door) on the Architecture page |
| `CONTROL_PLANE_ENCRYPTION_REWRITE` | not needed (default `auto`) | `auto` rewrites the stored objects at boot whenever a rewrite is due. Any other value fails the boot. `skip` is the recovery switch for a coverage rewrite that cannot complete: the plane boots without rewriting and logs a `WARNING` ([If the rewrite fails](#encryption-at-rest-and-key-rotation)). `skip` fails the boot with a `FATAL` line on a key rotation, and is ignored with a `WARNING` on a state root that has no key stamp yet |
| `CONTROL_PLANE_PKI_KEY` | optional; `openssl rand -base64 32`, **sealed**, and backed up elsewhere, beside the encryption key and where a backup of the volume cannot reach it | Wraps the plane's own keys (the CAs, `sa.key`, the serving and exported certificates) into one encrypted file on the volume, `pki.sealed`. It must be a different value from `CONTROL_PLANE_ENCRYPTION_KEY`; the same value fails the boot. Unset, the keys are plain files under `pki/` and the boot logs a `WARNING` that says so. Once `pki.sealed` exists the plane does not boot without this key, and losing it loses the plane's CAs ([Wrapped plane keys](#wrapped-plane-keys)) |
| `CONTROL_PLANE_PKI_KEY_PREVIOUS` | not needed, except for the one boot that rotates the wrap key; **sealed** | The key `pki.sealed` is currently under, while `CONTROL_PLANE_PKI_KEY` holds the new one. Set without `CONTROL_PLANE_PKI_KEY` on a plane that has no `pki.sealed`, it is ignored with a `WARNING` |
| `CONTROL_PLANE_PKI_UNWRAP` | not needed (default `false`) | `true` is the way back: with the key set, the boot unpacks `pki.sealed` into plain files on the volume and removes it, and the plane stays unwrapped while the value is `true`. Any other value than `true` or `false` fails the boot with a `FATAL` line that names the variable |

The supervisor reads `RAILWAY_TCP_PROXY_DOMAIN` and `RAILWAY_TCP_PROXY_PORT` and puts the proxy
hostname into the API server's serving certificate and `domain:port` into the exported kubeconfig.
It warns if the volume is mounted somewhere other than `CONTROL_PLANE_STATE_DIR`, if the drain window is
shorter than the shutdown, and if the service has no TCP proxy yet. No Railway healthcheck is
configured, deliberately: Railway's check is HTTP against the service port, and the API server's
`/readyz` needs a client certificate (D6 of the Phase 1 review). One replica only: the plane has one
etcd, and a volume pins a service to one instance (**to confirm**; the service ran with one replica
throughout). The restart policy can stay at Railway's default (`ON_FAILURE` with 10 retries, as the
service's manifest showed); the
supervisor exits when a component dies and relies on being restarted (the one exception is the
two admin dashboard processes, which are not components: the supervisor restarts them in place
and keeps running, see [Reaching the admin dashboard over SSH](#reaching-the-admin-dashboard-over-ssh)). A boot that fails its
configuration checks therefore restarts about every two seconds until the retry cap, and the
deployment's status stays `SUCCESS` the whole time, because that status means the container
started, not that the application is up: read the deploy log, not the status. A boot that fails in
a component instead cycles more slowly: on 2026-11-26 the first deploy of the composition functions
crash-looped because `crossplane core start` could not bind its metrics port 8080 (`listen tcp
:8080: bind: address already in use`; the functions' SDK had taken it), and the supervisor's 180 s
readiness gate restarted the container each time (the start order was then fixed; see
[Composition functions](../architecture/control-plane.md#composition-functions)).

### The DigitalOcean token's scopes

A DigitalOcean personal access token carries either Full Access or a list of custom scopes. A scope
is one permission, written `resource:action`. Use custom scopes, not Full Access and not
`api:write`, which is every scope. Seal the variable and give the token a 30-day expiry. The list
below comes from the first live cluster, on 2026-12-05 ([report](../reports/2026-12-05.md)).

**Grant these eleven.** They are the baseline: each is either proven or documented as required.

| Scopes | Why |
|--------|-----|
| `kubernetes:create`, `kubernetes:read`, `kubernetes:update`, `kubernetes:delete`, `kubernetes:access_cluster`, `regions:read`, `sizes:read`, `vpc:read` | The eight scopes this page listed until 2026-12-05. They are not enough alone: a token with only these was refused at cluster create with `401 ... tagging requires tag:create permission`. DOKS tags every cluster |
| `tag:create` | Named by DigitalOcean in the error above |
| `tag:read` | Listed in DigitalOcean's API reference for cluster create |
| `actions:read` | Listed by DigitalOcean as required by every `kubernetes` scope |

**These four are optional.** `vpc:create`, `tag:delete`, `project:read` and `registry:read` were
added as a precaution and were on the token that worked. None of them is individually proven
necessary. Leave them out, and add one only when DigitalOcean names it in a refusal, as it named
`tag:create`.

Leaving the four out is itself untested: the token the plane held when it created and deleted the
cluster on 2026-12-05 had all fifteen, and no token with exactly the eleven has been tried.

Neither set has load balancer or volume scopes, so the token cannot be used to list what a
cluster's Services and volume claims created; check those in the DigitalOcean dashboard.

## The first deploy, with the CLI

Install the CLI (Railway's script is curl-to-shell; the GitHub release binaries, Homebrew and npm
are the alternatives) and sign in; the codespace has no browser, so use the device-code flow:

```bash
bash <(curl -fsSL railway.com/install.sh)
railway login --browserless
```

Create the project and an empty service, then give the service its volume and proxy before the
first build, so the first boot already sees them (the first deploy on 2026-11-25 reused a project
and service that already existed, so `init` and `add` were not run; the volume was moved with
`railway volume update --mount-path` and the proxy already existed):

```bash
railway init --name crossplane-control-plane
railway add --service control-plane \
  --variables RAILWAY_DOCKERFILE_PATH=cluster/images/control-plane/Dockerfile \
  --variables RAILWAY_DEPLOYMENT_DRAINING_SECONDS=100
railway volume add --service control-plane --mount-path /var/lib/control-plane/state
railway tcp-proxy create --service control-plane --port 6443
```

Set the three secrets in the dashboard (service, Variables, add, then seal them). Generate the key
locally and paste it; a `railway variable set` on a command line would put it in the process list
and shell history, and a variable created by the CLI is not sealed until sealed in the dashboard.
Paste the token alone: a current Railway token is not a UUID and contains underscores, and the image
checks its character set at boot (see [Authentication](authentication.md)). Keep a copy of the key
in a password manager. Never paste `railway logs` or `railway variable list` output into a report.
Two things seen on the first deploy: a variable edited or deleted, by the dashboard or the CLI, did
not redeploy the service by itself (`railway service redeploy --yes` reuses the built image and
takes about a minute to a running container), and a `railway ssh` shell receives every service
variable, sealed ones included, in its environment, so SSH access to the service is access to all
three secrets (four with `CONTROL_PLANE_DASHBOARD_PASSWORD`).

Deploy the working tree from a clean, committed checkout, so the deployed code is a known commit
(the build compiles Crossplane, the provider and the patched Terraform provider from source; the
first one on Railway took under three minutes with no cache, see
[The control-plane image on Railway's builder](../architecture/control-plane-image.md), which also
records what Railway's Dockerfile validator rejects). Then watch the boot:

```bash
git status --short            # must be empty
railway up --service control-plane --detach
railway logs --service control-plane
```

The boot log ends with `control plane UP` and the external URL. Pull the two exported kubeconfigs
out of the container into the gitignored `.work/` directory and use them:

```bash
railway service files download /var/lib/control-plane/kubeconfig-external .work/kubeconfig-external \
  --service control-plane
railway service files download /var/lib/control-plane/kubeconfig-applier .work/kubeconfig-applier \
  --service control-plane
kubectl --kubeconfig .work/kubeconfig-external get --raw=/version
```

`kubeconfig-external` is a 90-day cluster-admin credential (B3). `kubeconfig-applier` is a client
certificate with the same lifetime and renewal (`CONTROL_PLANE_CLIENT_CERT_DAYS`, reissued at boot
past the midpoint), for the same external URL, but it is not cluster-admin (see
[Which kubeconfig for what](#which-kubeconfig-for-what)). Download both again after a boot that
renewed them. `.gitignore` and `.dockerignore` exclude `kubeconfig-external*`,
`kubeconfig-applier*`, `*.kubeconfig`, `*.key`, `*.pem` and `.env*`, so neither git nor a build
context picks them up; `railway ssh -- cat /var/lib/control-plane/kubeconfig-external` (and the
same for `kubeconfig-applier`) is the fallback if the file download is not available. On
2026-12-10, with Railway CLI 5.75.0, `railway service files download
/var/lib/control-plane/kubeconfig-applier ...` failed with a CLI usage error (the exact text was
not kept), and the SSH form is the one that worked:
`railway ssh --service control-plane -- cat /var/lib/control-plane/kubeconfig-applier`, with its
output redirected to a file (keep it in the gitignored `.work/`). Whether the `files download` of
`kubeconfig-external` still works with that CLI was not established
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).

### Which kubeconfig for what

| Kubeconfig | Identity | Use it for |
|------------|----------|------------|
| `kubeconfig-applier` | `control-plane-applier`, group `control-plane:appliers` | Creating, changing and deleting `KubernetesCluster`s and `Workload`s, the only external identity [the one door](#the-one-door) lets through; the namespaces they live in; creating the Secrets a `Workload` names. It can read `RailwayPublishTarget`s, `ProviderConfig`s (`kubernetes.m.crossplane.io`, `helm.m.crossplane.io`) and Events (`kubectl describe`) as well |
| `kubeconfig-external` | `control-plane-admin`, group `system:masters` | Everything else: creating and editing `RailwayPublishTarget`s, reading Secrets (a cluster's kubeconfig Secret, a `Workload`'s env Secret), the composed managed resources (`Object`, `Release`, `Variable`, `Cluster`), Crossplane's own objects, the [admin dashboard script](../platform/admin-dashboard.md), the [smoke test](#the-smoke-test-over-the-internet), and repairing plane internals. It is refused by the door for `KubernetesCluster`s and `Workload`s |

What `kubeconfig-applier` cannot do:

- **Read Secrets.** Secrets are write-only for it, so it cannot read the provider tokens or any
  kubeconfig Secret. Create a Secret with `kubectl create secret`, which needs no read. Plain
  `kubectl apply` of a Secret does not work, because client-side apply reads the object first;
  `kubectl apply --server-side` needs no read (from the RBAC; not run on the harness).
- **Write in the plane's own or the Kubernetes system namespaces** (`crossplane-system`,
  `kube-system`, `kube-public`, `kube-node-lease`, `default`): no Secret written there, no such
  Namespace changed or deleted, and no `KubernetesCluster` or `Workload` created or changed there.
  Deleting a product object left in one of them still works. Use a namespace of your own, such as
  the `platform` of the examples.
- **Edit `RailwayPublishTarget`s.** The publish allowlist is operator-owned; change it with
  `kubeconfig-external`.
- **Publish outside a target's allowlist.** The `Workload` Composition refuses that for every
  writer. A `Workload` the applier creates, or whose `spec.publish` it changes, is also refused
  early, at admission, when the target it names exists and does not list the Workload's namespace
  and variable ([The applier](../platform/applier.md)).
- **Change RBAC, the admission policies, CRDs, Compositions or the providers.**

The full statement of what the applier may and may not do is [The applier](../platform/applier.md);
why each rule is there is under [The one door](../architecture/control-plane.md#the-one-door) on
the Architecture page.

**What `kubeconfig-applier` can do that matters if it leaks.** Outside the protected namespaces
it can overwrite, replace or delete any Secret without reading it, a cluster's kubeconfig Secret
or a `Workload`'s env Secret included. That is expected of an owner credential; keep it like the
admin kubeconfig. There is no revocation: a leaked `kubeconfig-applier` stays valid until it
expires (`CONTROL_PLANE_CLIENT_CERT_DAYS`, default 90 days, renewed at boot past the midpoint),
because every certificate is checked only against the cluster CA, and the supervisor has no
procedure for rotating that CA. Deleting `/var/lib/control-plane/state/pki/applier.crt` on the
volume makes the next boot issue a new certificate, but the old one stays valid (with
[wrapped plane keys](#wrapped-plane-keys) that file is inside `pki.sealed`, not a file on the
volume: see **Deleting a file under `pki/` on a wrapped plane** in that section). Deleting the
ClusterRoleBinding `control-plane-applier` with the admin kubeconfig removes the rights of every
applier certificate, the new one included, until the next boot applies it again. Neither has
been run.

## The smoke test over the internet

```bash
kubectl --kubeconfig ./kubeconfig-external apply -f
examples-generated/cluster/railway/v1alpha1/project.yaml
kubectl --kubeconfig ./kubeconfig-external get project.railway.crossplane.io example -w   # until
READY
# the project appears in the Railway dashboard, then:
kubectl --kubeconfig ./kubeconfig-external delete project.railway.crossplane.io example      # and
it is gone
```

That is the Phase 2 exit criterion. Record the result in the day's report.

## Later deploys

Later deploys come from GitHub: once the service is connected to this repository, every merge to
`main` that changes a watched path (step 3) is built and deployed, and nobody runs `railway up`. Until it is
connected, a merge deploys nothing, and the dashboard's Redeploy rebuilds the code of the last
upload, not `main` (seen on 2026-12-08, when PR #38 was merged but the running image was still the
previous day's until a `railway up` deployed it as `0f0ce77b`;
[2026-12-08 report](../reports/2026-12-08.md#session-2-2026-12-08-merge-and-deploy-of-pr-38)).

1. **Connect the repository** (once). In the dashboard, the service's Settings, Source, Connect
   Repo, branch `main`; or with the CLI:

   ```bash
   railway service source connect --service control-plane \
     --repo brezzy1337/provider-upjet-railway --branch main
   ```

   At least one project member needs a GitHub account connected to Railway with contributor
   access to the repository, and **Railway's GitHub App needs access to it** (GitHub, Settings,
   Applications, Railway, Configure, Repository access). Without the app, the CLI connection
   still succeeds and its first build runs, but the branch list shows "could not load branches"
   and merges to `main` start no deployment (seen on 2026-12-09). Expect the connection to start
   a deploy of `main` at once: a short outage of the plane, as with any redeploy.
2. **Turn on Wait for CI** (Settings, next to the branch). Railway then holds each deployment in
   `WAITING` until every GitHub Actions workflow on the commit has finished, and skips it if one
   fails; the repository's `ci.yml` runs on push to `main`, which the setting requires. After a
   skipped deploy (a flaky job, say), re-run the workflow until it is green, then deploy the
   commit from the dashboard.
3. **Set the watch paths** (Settings, Build, Watch Paths), so a merge that changes only docs or
   pipeline configuration does not restart the plane. The image is built from the whole
   repository (`COPY . .`), so the list watches everything and excludes what never reaches it:

   ```gitignore
   **
   !/docs/**
   !/*.md
   !/.github/**
   !/.claude/**
   ```

   If the Dockerfile ever starts reading an excluded path (a `COPY` or a `go:embed` of a top-level
   Markdown file, say), change the watch paths with it, or a merge that changes that file will not
   deploy.

The build settings stay where the first deploy put them: the root directory `/` and the service
variable `RAILWAY_DOCKERFILE_PATH`. No `railway.toml` is used. Railway's Config as Code
(`railway.toml`, `railway.json`) is deprecated and stops being read on 2027-01-01, and new services
cannot opt into it; its replacement, Infrastructure as Code (`.railway/railway.ts`, with Go in
beta), describes the whole project, including the volume and the TCP proxy, and an apply deletes
what the file omits, so adopting it is a separate decision
([Railway: Config as Code](https://docs.railway.com/reference/config-as-code),
[Infrastructure as Code](https://docs.railway.com/infrastructure-as-code)).

`railway up` still works on a connected service, for a branch that is not merged yet: it deploys
the local tree once, and the next merge to `main` replaces it.

A redeploy keeps the volume, so the cluster identity and data survive (B1); the supervisor's
`VERSION` stamp refuses an older image on newer state. Railway stops the old container before it
starts the new one: on the 2026-11-25 redeploy the old supervisor logged `shutting down` ten seconds
before the new container mounted the volume, and the API server answered again fourteen seconds
after the shutdown began, with the same kubeconfig (same CA) and the state root reused. Two
containers never shared the etcd directory. A failed replacement does not keep the old container
either: when a build failed after a volume change, Railway removed the running deployment anyway,
so a redeploy on a live plane is a short outage at best and a longer one if the build breaks.
The two deploys of 2026-11-26 (the composition functions) give the timings for a later deploy: the
first, deployment `f9cc19bd` at 19:26 UTC, built in 2 min 50 s cold with the new Go image and
crash-looped on port 8080 (above); the second, deployment `1ff06fe8` of the start-order fix,
`railway up` at 19:38:12 UTC, started its container at 19:39:31, 79 s from upload to container
start with a warm layer cache, and logged `control plane UP` at 19:39:45, a 14 s boot, both
functions READY on 127.0.0.1:9450 and 9451 and no drain warning with
`RAILWAY_DEPLOYMENT_DRAINING_SECONDS` at 70. Those numbers were taken before the review fixes of
the same PR (root CA key removal, the registration prune, the boot validation); the fixes first
ran on Railway in deployment `48536ea7` on 2026-11-28, 14 s boot again
([2026-11-28 report](../reports/2026-11-28.md)). The first Railway deploy after the Phase 3 item 2
change (three more providers, 201 CRDs applied at boot) was deployment `1fb4c961` of `main`
`5d26702` on 2026-12-05: uploaded at 17:32:53 UTC, `control plane UP` at 17:38:49, with
`RAILWAY_DEPLOYMENT_DRAINING_SECONDS` at 100 and no drain warning. That is just under six minutes
from upload to up, build included; the boot alone was not timed separately (on the harness it took
59 s on the fix-round run of 2026-11-28). A redeploy at 17:54 the same day (`f3c46c39`) made the
plane read a replaced `DIGITALOCEAN_TOKEN` ([2026-12-05 report](../reports/2026-12-05.md)).
`main` `9153a8d` (PR #28, the two Composition fixes from the live run) was deployed later that day
as deployment `b90be3d3`: uploaded at 20:13:09 UTC, `control plane UP` at 20:15:02, no warnings in
the boot log.
Read the plane back only after the supervisor logs `control plane UP`: it applies the XRDs and the
Compositions at the end of boot, after Railway already reports the deployment SUCCESS. On the
deploy of `main` `d0b4f68` on 2026-12-06 (deployment `21e070ea`: uploaded at 20:29:53 UTC, SUCCESS
by 20:31:35, `control plane UP` at 20:31:52), a read made about 15 s before `control plane UP`
still showed the old CRD columns ([2026-12-06 report](../reports/2026-12-06.md)).
`main` `99fd1a2` (PR #36, the admin dashboard endpoint) was deployed on 2026-12-07 as deployment
`3b54f47f`: Railway reported SUCCESS, `control plane UP` at 05:39:14 UTC, no dashboard `WARNING`
in the boot log, and the previous deployment `21e070ea` was removed. It was the first build of
the image with the `dashboard` binary, the script and `jq`
([2026-12-07 report](../reports/2026-12-07.md#session-2-2026-12-07-merge-deploy-and-ssh-proof-of-pr-36)).
Changing the volume's mount path also redeploys, from the service's stored code snapshot rather
than a new upload. The encryption-key rotation is under
[Encryption at rest and key rotation](#encryption-at-rest-and-key-rotation) below, and the
rotation of the other credentials is described in the
[Architecture](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes) page; an etcd snapshot is taken on the volume at
boot and every six hours (B5), and `etcdutl snapshot restore` works in the image (drilled offline
into a scratch directory on 2026-11-25; a live restore still needs the service stopped and has not
been done).

**If the proxy changes.** A proxy added, deleted or recreated after a boot changes the hostname or
port the service is told about. The serving certificate carries the new hostname only after the next
boot, which reissues it because the SAN set changed; until then clients through the new proxy see a
certificate name mismatch. Redeploy, then download the kubeconfig again: the CA is unchanged, so an
existing kubeconfig only needs its server URL updated.

## Encryption at rest and key rotation

_Added 2026-12-13. These are the operator's steps. Whether the image with this coverage is merged
and deployed is on the [roadmap](../roadmap.md); why each step is as it is, under **Encryption at
rest** in
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes)
on the Architecture page; what was run and what was not, with the figures, in the
[2026-12-13 report](../reports/2026-12-13.md)._

**What the key covers.** `CONTROL_PLANE_ENCRYPTION_KEY` encrypts every resource type the API
server stores in etcd, with secretbox, except Events, Leases and two bookkeeping keys of the API
server (the list and the reasons are on the Architecture page, linked above).

**Before the upgrade.** For a plane that already runs an image from before this coverage:

1. **Take a manual volume backup in Railway first**, in the dashboard (Railway CLI 5.75.0 has no
   backup command). It is the only way back: see step 4.
2. **Check the health check, if the service has one.** This page documents none: no Railway
   healthcheck is configured, deliberately ([What the service needs](#what-the-service-needs)).
   If one has been added since, its timeout must allow a boot that is longer by the rewrite
   (**How long the rewrite takes**, below).
3. **Upgrade first, rotate later.** Leave `CONTROL_PLANE_ENCRYPTION_KEY` as it is for the deploy
   that brings the new image, and rotate the key on a later boot, once a boot has logged the
   `rewrote ...` line.
4. **After the first boot with this image, do not go back to an earlier deployment** with
   Railway's redeploy or rollback. The earlier image cannot read the rewritten state root: it
   would fail on every resource type but Secrets. Going back means restoring the backup of step 1.
   The `VERSION` stamp does not cover this case.
5. **With `CONTROL_PLANE_ENABLE_WEBHOOKS=true`**, expect a `WARNING` on a boot that has a rewrite
   due: webhooks are not served yet at that point of the boot, so a write that needs one can fail
   the rewrite. The default is `false`, and the combination is in the report's not-run list.

**The line to look for at every boot:**

```
encryption at rest: every resource type (all but events, leases.coordination.k8s.io), secretbox, key <fingerprint>
```

The fingerprint is 16 hex characters derived from the key; the key itself is never logged. During
a rotation the line ends with `(+ previous <fingerprint> for reading)`.

**The first boot with the new image.** Beyond the steps above nothing is asked of the operator,
and the key stays as it is. The supervisor finds that the state root has not been rewritten under
the new coverage yet, logs that once the rewrite completes an image from before this coverage can
no longer read the state root, and once the API server
is up rewrites every stored object: Secrets first, then every other type, each object read through
the API and written back unchanged. When it is done the boot logs:

```
encryption at rest: rewrote <M> object(s) across <N> resource type(s) under key <fingerprint> in <s>s, 0 failures; coverage all-v1 recorded
```

Two stamps in the state root record the result: `ENCRYPTION` (the key's fingerprint, as before)
and the new `ENCRYPTION_SCOPE` (`all-v1`). A later boot with the same key and both stamps in
place rewrites nothing and does not log the second line.

**How long the rewrite takes.** It runs inside the boot, before any controller starts, so it adds
to the time until `control plane UP`: under 20 s on a fresh state root and about 35 to 70 s on an
installed one, on the harness (the 70 s end is one run made before the fix round; the runs are in the
[2026-12-13 report](../reports/2026-12-13.md)). On Railway, the upgrade of 2026-12-14 rewrote 492 objects in 18 s ([report](../reports/2026-12-14.md)).

**Rotating the key.** The steps are the same as before; what changed is that the boot now
re-encrypts every stored object, not only Secrets, so it takes longer on an installed plane.

1. Generate the new key locally with `openssl rand -base64 32` and back it up beside the old one.
2. In the Railway dashboard (service, Variables), set `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS` to
   the old key, from the backup made at the first deploy, since a sealed variable cannot be read
   back. Set `CONTROL_PLANE_ENCRYPTION_KEY` to the new key. Seal both. Never pass either on a
   command line.
3. Redeploy and read the boot log. It names the two fingerprints (`rotating the encryption key
   (<old> -> <new>); every stored object is re-encrypted once the API server is up`) and, after
   the rewrite, the `rewrote ... 0 failures; coverage all-v1 recorded` line above with the new
   fingerprint.
4. Only after a boot has logged that line, remove `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS`. Keep
   the old key in the backup for as long as a volume backup or snapshot from before the rotation
   may still be restored.

Do not rotate the key in the same deploy that first brings the new image: let one boot complete
the rewrite under the existing key first (step 3 of **Before the upgrade**).

**If the rewrite fails.** The boot fails with a `FATAL` line, neither stamp is moved, and the
next boot runs the whole rewrite again; objects the failed run already rewrote cost the next one
a read and no write. Each failure is a `WARNING` above the `FATAL` line that names the resource
type and the object, never its content. Typical causes: an object the API server no longer
accepts back, an admission webhook whose backend is not running yet, etcd out of space. Railway
restarts the failed boot up to its retry cap, and every restart tries the rewrite again. When the
key is unchanged (the first boot with the new image, or any other coverage rewrite), the recovery
switch gets a running plane on which to remove the cause:

1. Set the service variable `CONTROL_PLANE_ENCRYPTION_REWRITE` to `skip` and redeploy. The boot
   does not rewrite, moves neither stamp and logs a `WARNING` that starts `encryption at rest:
   CONTROL_PLANE_ENCRYPTION_REWRITE=skip, so the stored objects were not rewritten and coverage
   all-v1 is not recorded`. Objects written from then on are encrypted; earlier ones stay as they
   were.
2. Remove the cause through the API (the `WARNING` lines of the failed boot name the objects that
   could not be written back).
3. Remove the variable and redeploy. That boot runs the rewrite; look for the `rewrote ... 0
   failures; coverage all-v1 recorded` line.

Do not leave `skip` set: while it is, the state root is not brought under the coverage. `skip`
does not apply to a key rotation, where it fails the boot with a `FATAL` line (use the key swap
below), and it is ignored with a `WARNING` on a state root that has no key stamp yet.

**A rotation that is stuck.** When the failing boot is a key rotation, the way to a running plane
before the cause is removed is to swap the two keys, and the `FATAL` message names the swap. If
the rotation was made on the same boot as the upgrade, so that the coverage is also still to
record, the swapped boot needs `CONTROL_PLANE_ENCRYPTION_REWRITE=skip` as well (the `FATAL` says
so), and the setting is removed again in step 3: one more reason to rotate on a later boot than
the upgrade.

1. Swap the two keys: the old key as `CONTROL_PLANE_ENCRYPTION_KEY`, the new one as
   `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS`, and redeploy. The stamp matches the current key
   again, so that boot does not rewrite; it writes under the old key and still reads what the
   failed run already stored under the new one.
2. Remove the cause on the running plane (the `WARNING` lines name the objects that could not be
   written back).
3. Swap the keys back and redeploy to finish the rotation. Keep both keys set until a boot logs
   the `rewrote ...` line.

While the keys are swapped, new writes go under the old key again. When the rotation was made
because the old key may be known to someone else, do not stay swapped: remove the cause and
complete the rotation.

**After restoring an etcd snapshot.** Before the service starts, always remove
`state/ENCRYPTION_SCOPE`; when the snapshot predates a key rotation, also set the old key as
`CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS` and remove `state/ENCRYPTION`. The stamps live on the
volume and not in the snapshot, so without this a restored older snapshot would be taken as
covered. The restore steps themselves are under **Restore** in
[Capacity](../architecture/control-plane.md#capacity-etcd-quota-snapshots-and-memory).

**Old backups and snapshots.** A rewrite does not go back over what was stored earlier: volume
backups and etcd snapshots taken before the upgrade, and earlier bytes inside etcd's own files,
keep the data as it was stored then. What that covers, and what to rotate and age out afterwards,
is under **What a rewrite does not remove** in
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes).

## Wrapped plane keys

_Added 2026-12-14. These are the operator's steps. Whether the image with this feature is merged
and deployed is on the [roadmap](../roadmap.md); how it works and what it does not protect
against, under **Wrapped plane keys** in
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes)
on the Architecture page; what was run on the harness and what was not, in
[Session 2 of the 2026-12-14 report](../reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys),
and the run on Railway in
[Session 3](../reports/2026-12-14.md#session-3-2026-12-14-pr-49-merged-the-keys-wrapped-on-railway)._

**What the key covers.** `CONTROL_PLANE_PKI_KEY` wraps the plane's own keys: its certificate
authorities, the service-account signing key, and the certificates and identities that must
survive a restart (the list is on the Architecture page, linked above). With it set, the volume
holds them as one encrypted file, `/var/lib/control-plane/state/pki.sealed`, and no plain key
file; the working keys are unpacked into the container's ephemeral run directory at each boot.
It is a second key beside `CONTROL_PLANE_ENCRYPTION_KEY`, which covers the objects in etcd, and
it must be a different value.

**Before going back to an earlier image: unwrap first.** An image from before this change does
not know `pki.sealed`. On a wrapped state root it refuses to start, and its message suggests
moving the etcd data away (`etcd data exists under ... but .../pki/ca.crt is missing. Restore
the pki/ directory from backup, or move the etcd data away to start a fresh cluster`). **Do not
do that.** Nothing is lost: the keys are in `pki.sealed`. The order is:

1. Boot **this** image with `CONTROL_PLANE_PKI_UNWRAP=true` and `CONTROL_PLANE_PKI_KEY` still
   set.
2. Confirm the line that starts `plane keys: unwrapped (CONTROL_PLANE_PKI_UNWRAP=true)` in the
   boot log.
3. Only then deploy the earlier image.

This applies to Railway's redeploy or rollback of an earlier deployment as well. The steps in
full are under **Going back**, below.

**The line to look for at every boot.** One of three, with the key's 16-hex fingerprint and never
the key:

```
plane keys: stored wrapped on the volume (pki.sealed), key <fingerprint>
WARNING: plane keys: stored unwrapped on the volume; set CONTROL_PLANE_PKI_KEY to wrap them
plane keys: stored unwrapped on the volume (CONTROL_PLANE_PKI_UNWRAP=true, nothing to unwrap); unset CONTROL_PLANE_PKI_UNWRAP to wrap them under CONTROL_PLANE_PKI_KEY
```

The first is a wrapped plane. The second is a plane without the key. The third is a plane that
has the key and is left on `CONTROL_PLANE_PKI_UNWRAP=true`: its keys are plain files on the
volume, and the line is a plain one, not a `WARNING`, so nothing else in the log points at it.
The one boot that does the unwrapping logs the `plane keys: unwrapped (...)` line of **Going
back** instead.

**Turning it on.**

1. Deploy the image that has the feature. Its first boot changes nothing and logs the `WARNING`
   line above. The variable can be set before or after that deploy, and the wrap happens on the
   first boot that has both; setting it afterwards is the better order, because an image from
   before this change does not know the variable and leaves it in the environment of every
   component it starts.
2. Generate the key locally with `openssl rand -base64 32`, and in no other way: the supervisor
   checks the value's shape, not its randomness. Do not reuse the encryption key: the same value
   in both variables fails the boot.
3. Keep a copy outside Railway, beside the copy of the encryption key, and where a backup of the
   volume cannot reach it: a backup that holds both `pki.sealed` and the key is a backup of
   plain keys. A sealed variable cannot be read back, and without this key the plane's CAs
   cannot be recovered (see **If the key is lost**, below).
4. In the Railway dashboard (service, Variables), add `CONTROL_PLANE_PKI_KEY` with that value and
   seal it. Never pass it on a command line.
5. Redeploy and read the boot log. The first boot with the key wraps the existing keys in place
   and removes the plain copies, with nothing else asked of the operator:

   ```
   plane keys: wrapped the existing keys under key <fingerprint>; the plain copies were removed from the volume
   plane keys: stored wrapped on the volume (pki.sealed), key <fingerprint>
   ```

6. Nothing has to be downloaded again. The keys are the same ones, so `kubeconfig-external` and
   `kubeconfig-applier` issued before the change keep working.
7. From here on, do not redeploy an earlier deployment without unwrapping first (the order at
   the top of this section).

The plain files that were removed can remain in freed blocks of the volume, and volume backups
taken before step 5 hold them until they age out or are deleted
([limits](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes)).

**Rotating the wrap key.** The plane's keys themselves do not change; only the key `pki.sealed`
is under does.

1. Generate the new key with `openssl rand -base64 32` and back it up beside the old one.
2. Set `CONTROL_PLANE_PKI_KEY_PREVIOUS` to the old key, from the owner's copy, and
   `CONTROL_PLANE_PKI_KEY` to the new one. Seal both.
3. Redeploy and read the boot log. It names the two fingerprints (`rotating the plane-key wrap
   (<old> -> <new>); pki.sealed is written again under the new key before anything starts`) and
   then logs the `stored wrapped` line with the new fingerprint.
4. Keep both keys set until a boot has logged the `stored wrapped` line with the new
   fingerprint: a rotation that was interrupted leaves `pki.sealed` under the old key, which the
   next boot needs once more. Only then remove `CONTROL_PLANE_PKI_KEY_PREVIOUS`. Keep the old
   key in the backup for as long as a volume backup from before the rotation may still be
   restored: its `pki.sealed` is under the old key.

**Going back.** `CONTROL_PLANE_PKI_UNWRAP=true` returns the keys to plain files. Do this before
redeploying a deployment from before this change, never after (the order at the top of this
section).

1. Leave `CONTROL_PLANE_PKI_KEY` set (the boot needs it to read `pki.sealed`), set
   `CONTROL_PLANE_PKI_UNWRAP` to `true`, and redeploy the current image.
2. Look for the line that starts `plane keys: unwrapped (CONTROL_PLANE_PKI_UNWRAP=true); they are
   plain files under /var/lib/control-plane/state/pki again, and pki.sealed and its key record
   were removed`.
3. The earlier deployment can now be redeployed. The plane stays unwrapped for as long as the
   variable is `true`, and later boots of the current image log the third line of **The line to
   look for at every boot**, which is not a `WARNING`: do not leave the variable set by
   accident.
4. To wrap again, remove `CONTROL_PLANE_PKI_UNWRAP` (or set it to `false`) with the key still
   set, and redeploy: that boot wraps the keys as in **Turning it on**, step 5.

**Deleting a file under `pki/` on a wrapped plane.** Two procedures delete a file under
`/var/lib/control-plane/state/pki` so that the next boot reissues it: a new `applier` certificate
([Which kubeconfig for what](#which-kubeconfig-for-what)) and the rotation of the etcd CA (under
**etcd client authentication** in
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes)).
On a wrapped plane those files are inside `pki.sealed`, and a file deleted from the working
directory comes back from it at the next boot. So the deletion is made on plain files:

1. Unwrap: **Going back**, steps 1 and 2.
2. Delete the file under `/var/lib/control-plane/state/pki`.
3. Redeploy, with `CONTROL_PLANE_PKI_UNWRAP` still `true`. That boot reissues what is missing.
4. Wrap again: **Going back**, step 4.

Between steps 1 and 4 the keys are plain files on the volume, and a volume backup taken then
holds them. The sequence is in the not-run list of the
[report](../reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys).

**When the boot is refused.** Each of these is a `FATAL` line, logged before any component
starts. A boot that fails this way
restarts until Railway's retry cap, so read the deploy log, not the deployment status.

| The `FATAL` line starts | Meaning | What to do |
|-------------------------|---------|------------|
| `plane keys: stored wrapped under key <fingerprint>, in /var/lib/control-plane/state/pki.sealed, but CONTROL_PLANE_PKI_KEY is unset.` When the `PKI_KEY` record is missing or unreadable, `key <fingerprint>` reads `a key this state root holds no usable record of (/var/lib/control-plane/state/PKI_KEY)` | The volume holds `pki.sealed` and the service has no wrap key. | Set `CONTROL_PLANE_PKI_KEY` to the key with that fingerprint (without a fingerprint, the key last used), from the owner's copy, and redeploy. |
| `plane keys: stored wrapped under key <fingerprint>, in /var/lib/control-plane/state/pki.sealed, but CONTROL_PLANE_PKI_KEY has fingerprint <fingerprint>` | The key that is set is not the one the state root recorded. | Set the recorded key. If this is a rotation, pass the old key as `CONTROL_PLANE_PKI_KEY_PREVIOUS`. |
| `plane keys: /var/lib/control-plane/state/pki.sealed does not verify under CONTROL_PLANE_PKI_KEY (fingerprint <fingerprint>)` | The file's tag matches no key that is set: either it was wrapped under another key, or the file was changed after it was written. The message cannot tell which. | Set the right key; if the key is right, restore the volume from a backup. |
| `plane keys: /var/lib/control-plane/state/pki.sealed is not a pki-seal-v1 file` | The file is cut short, or in a format this image does not know. | Restore the volume from a backup, or start the image that wrote the file. |
| `plane keys: /var/lib/control-plane/state/pki.sealed verifies but holds an unexpected entry; nothing was unpacked.` | The file was written with the wrap key, but it holds something this image does not accept: a name outside its list of persistent files, a link or a directory, or a name twice. | If an image with a different list wrote it, start that image. Otherwise something else holds the key: restore `pki.sealed` from a backup of the volume and rotate the wrap key. |
| `plane keys: /var/lib/control-plane/state/pki.sealed and the plain files under /var/lib/control-plane/state/pki hold two different cluster CAs` | Both forms are on the volume and they are not the same plane's keys; the boot does not choose. | Keep one, as the message says: move the plain files out of `pki/`, or remove `pki.sealed` and `PKI_KEY`. |
| `plane keys: /var/lib/control-plane/state/PKI_KEY records wrapped keys but /var/lib/control-plane/state/pki.sealed is missing.` | The state root recorded wrapped keys and `pki.sealed` is gone. The boot adopts neither the plain files that may be under `pki/` nor new keys. | Restore `pki.sealed` from a backup of the volume. Or, to accept the plain files now under `pki/` (or new keys, on an empty state root), remove the `PKI_KEY` file and boot again. |
| `etcd data exists under /var/lib/control-plane/state/etcd but /var/lib/control-plane/state/pki.sealed is missing` | The same loss, met by a boot without a wrap key or with `CONTROL_PLANE_PKI_UNWRAP=true`: the state root recorded wrapped keys (`PKI_KEY`) and holds neither `pki.sealed` nor `pki/ca.crt`. | Restore `pki.sealed` from a backup. Moving the etcd data away, which the message also names, starts a fresh cluster and gives up this one. |
| `plane keys: could not write /var/lib/control-plane/state/pki.sealed:` | The new file could not be written or did not read back as written; what was on the volume before the boot is unchanged. | Follow the reason the line gives (free space, the volume). |
| `plane keys: CONTROL_PLANE_PKI_KEY and CONTROL_PLANE_ENCRYPTION_KEY hold the same value.` The two names are those of the pair that matches: either wrap key, current or `_PREVIOUS`, against either encryption key, current or `_PREVIOUS` | One key was pasted into two variables. | Set each variable to its own key. When turning the feature on, generate a new key for `CONTROL_PLANE_PKI_KEY` with its own `openssl rand -base64 32`; never change `CONTROL_PLANE_ENCRYPTION_KEY` to fix this. |
| `plane keys: CONTROL_PLANE_PKI_KEY must be exactly the base64 of 32 random bytes (openssl rand -base64 32)` | The value is not a key (`plane keys: CONTROL_PLANE_PKI_KEY_PREVIOUS must be exactly the base64 of 32 random bytes` for the other variable). The value is not printed. | Paste the key again, alone. |
| `CONTROL_PLANE_PKI_UNWRAP must be true or false` | A typo in the way-back switch. | Set it to `true` or `false`, or remove it. |
| `plane keys: CONTROL_PLANE_RUN_DIR (<path>) is on the volume; wrapped keys need their working copy off it.` | The run directory resolves to a path under the state root, or, in the image, is on the same filesystem as the state root, so the unpacked keys would land on the volume. | Leave `CONTROL_PLANE_RUN_DIR` at its default, or point it at a directory on the container's own disk, outside the state root. |
| `plane keys: <name> in <run directory>/pki is neither in PKI_PERSISTENT nor PKI_PER_BOOT` | A file in the working directory that the image's two lists do not name; it would be lost at the next boot. Nothing was written. | Not a setting: the image's lists in `control-plane.sh` need the name. Deploy an image that names it. |
| `plane keys: refusing to run traced (set -x) with CONTROL_PLANE_PKI_KEY set.` | The supervisor was started under a shell trace, which would print the key. | Turn tracing off (no `bash -x`, no `xtrace` in `SHELLOPTS`) and start again. |
| Any other line that starts `plane keys:` | The host or a tool could not do its part: an `openssl` without SHA3-256, `tar` not on `PATH`, a `CONTROL_PLANE_RUN_DIR` or `CONTROL_PLANE_PKI_DIR` the wrap cannot use, a copy, an unpack or a removal that failed, or unwrapped keys that did not read back as written. | Follow the message: each names its cause and what to check. |

**If the key is lost.** With `pki.sealed` on the volume and no copy of the wrap key, the plane's
keys cannot be recovered from that volume (why, and what remains readable, is under the limits of
**Wrapped plane keys** on the
[Architecture page](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes)).
The choices:

- **Restore a volume backup that holds the keys as plain files**, if one still exists: one from
  before the keys were wrapped, or from a time the plane ran unwrapped.
- **Otherwise start a fresh cluster**: move the etcd data, `pki.sealed` and `PKI_KEY` away and
  boot (with `pki.sealed` left in place the boot is still refused). The plane gets new CAs, what
  the old etcd data declared is no longer on the plane, and every kubeconfig issued before is
  void.

Both are in the report's not-run list.

## The one door

_Added 2026-12-10, step 2 of the plan to make the plane act like Terraform (see the
[roadmap](../roadmap.md)). The door and the applier (PR #43) are merged as `7c0a52a` and deployed
to Railway (deployment `1a1d8df0`: every component READY and the applier kubeconfig line in the
boot log). The door, the applier and its guard were exercised on the live plane on 2026-12-10:
the admin was refused, the applier was refused in `default` and `crossplane-system` and admitted
in a namespace of its own, and a cluster and a `Workload` were declared through it
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard));
the other cases below are proven on the native harness only. The applier's publish
allowlist policy (PR #45) is merged as `a88c2d5` and deployed (deployment `d3c005b0`, whose
banner read `one door: enforced`): applied at boot, with no refusal on the live plane,
harness-proven only. The recovery switch has been driven on the
harness, not through a real restart and not on Railway. The design, the identities and the guard's
rules are under [The one door](../architecture/control-plane.md#the-one-door) on the Architecture
page._

`KubernetesCluster`s and `Workload`s change only through `kubeconfig-applier`. Any other identity
from outside the container, the admin kubeconfig `kubeconfig-external` and its token variant
`kubeconfig-external-token` included, is refused a create, change or delete of either kind with
this message:

```
changes to KubernetesClusters and Workloads go through the applier identity (kubeconfig-applier); see docs/getting-started/deploy-to-railway.md
```

**When you are refused.** Run the same command with `--kubeconfig .work/kubeconfig-applier`
(downloaded as under [The first deploy, with the CLI](#the-first-deploy-with-the-cli)); a
`KubernetesCluster` or `Workload` stuck on a finalizer is patched with it too. Reading is not
affected: the admin can still `get` and `describe` everything. The door covers no other kind and
does not match status writes. If the applier is refused as well, read the `one door:` banner line
below. If the applier is refused with `the applier may not write ...` or `the applier may not
create or change ...`, the object or Secret is in one of the protected namespaces (see
[Which kubeconfig for what](#which-kubeconfig-for-what)); use a namespace of your own. If it is
refused with `the applier may not publish ...`, the `RailwayPublishTarget` the `Workload` names
does not list its namespace or its variable; the message names which, and
[The applier](../platform/applier.md#when-you-are-refused) gives the fix for each message.

**The publish allowlist policy cannot refuse on an error.** It has `failurePolicy: Ignore` (since
the second review of PR #45): when one of its expressions fails, or while the
`RailwayPublishTarget` CRD it reads its parameters from is missing or not established, the API
server admits the write and the `Workload` Composition still decides. The behaviour with the CRD
missing has not been run on the harness; it is stated in the header of `applier-publish.yaml`.
**If a publishing `Workload` write is refused by `control-plane-applier-publish` unexpectedly**
(repair not run): with the admin kubeconfig, delete the binding with
`kubectl delete validatingadmissionpolicybinding control-plane-applier-publish`, which leaves the
Composition as the only check until the next boot applies the binding again; or re-apply the CRD
(`cluster/compositions/railwaypublishtarget/crd.yaml`), or redeploy.

**The banner line to look for.** The door is re-applied at every boot, before Crossplane starts,
so a hand edit lasts until the next boot; a failure never stops the boot and is a `WARNING` in the
log that names the cause. The `control plane UP` banner names the applier kubeconfig and, after
the `dashboard:` line, the door's state:

```
  kubeconfig (applier):  /var/lib/control-plane/kubeconfig-applier       (client cert; the one identity that may change KubernetesClusters and Workloads)
  one door: enforced
```

| Banner | Meaning |
|--------|---------|
| `one door: enforced` | The door, the applier's guard, its publish allowlist policy and its permissions were applied. |
| `one door: enforced; the applier publish allowlist is not enforced at admission (the Composition still checks, see log)` | Everything else applied, but the publish allowlist policy `control-plane-applier-publish` (`applier-publish.yaml`) was not applied on this boot: its file missing, not naming `control-plane:appliers` outside a comment, or the apply failed. The applier keeps its permissions, and the `Workload` Composition still checks every publish; only the early refusal at admission is missing, and a policy an earlier boot applied is left in place. Fix the cause the log names and redeploy. |
| `one door: enforced, but the applier RBAC is missing (withheld: its guard did not apply, see log)` | The guard `control-plane-applier-guard` could not be applied (its file missing, not naming `control-plane:appliers`, or the apply failed), so the applier's permissions were withheld and its ClusterRoleBinding deleted: no external identity can change the two kinds. Fix the cause the log names and redeploy, or use the recovery switch. |
| `one door: enforced, but the applier RBAC is missing (withheld: CONTROL_PLANE_CROSSPLANE_NAMESPACE is not crossplane-system, see log)` | As above, because the guard protects `crossplane-system` by name. Unset `CONTROL_PLANE_CROSSPLANE_NAMESPACE` or set it back to `crossplane-system`, and redeploy. |
| `one door: enforced, but the applier RBAC is missing (see log)` | The guard applied, but `applier.yaml` was missing, did not bind `control-plane:appliers`, or could not be applied. |
| `one door: NOT ENFORCED (one-door.yaml missing, see log)` | The door's manifest is not in `CONTROL_PLANE_MANIFESTS_DIR`. A door applied by an earlier boot, if any, is still in place. |
| `one door: NOT ENFORCED (one-door.yaml does not name control-plane:appliers, see log)` | The manifest would lock the applier out, so it was not applied. A door from an earlier boot, if any, is still in place. |
| `one door: NOT ENFORCED (apply failed, see log)` | The apply failed three times. A door from an earlier boot, if any, is still in place. |
| `one door: off (CONTROL_PLANE_ONE_DOOR=false)` | The recovery switch is on and the door was removed. |
| `one door: off requested (CONTROL_PLANE_ONE_DOOR=false) but the policy could not be removed, see log` | The switch is on but the delete failed; the log gives the admin command that removes the door by hand. |

A `NOT ENFORCED` or `off` line can end with `; the applier RBAC is missing (...)`, with one of the
three reasons above (the guard did not apply, `CONTROL_PLANE_CROSSPLANE_NAMESPACE` is not
`crossplane-system`, or plain `see log` for `applier.yaml` itself), when the applier's permissions
are missing as well. Only the guard and that setting withhold the permissions; the publish
allowlist policy never does. Its note, `; the applier publish allowlist is not enforced at
admission (the Composition still checks, see log)`, comes last on any of the lines above, after
the door's state and any RBAC reason.

**The recovery switch.** Set the service variable `CONTROL_PLANE_ONE_DOOR` to `false` (service,
Variables) and make sure a deployment follows: `railway variable set` redeploys by itself (seen on
2026-12-09), and a variable edited in the dashboard may need a redeploy. At boot the supervisor
then deletes the door's binding and policy instead of applying them, logs a `WARNING`, and the
banner reads `one door: off (CONTROL_PLANE_ONE_DOOR=false)`; the admin kubeconfig can then change
the two kinds directly. The applier's guard, its publish allowlist policy and its permissions are
applied either way, so `kubeconfig-applier` keeps working. To shut the door again, set the
variable to `true` or delete it, and redeploy. Any value other than `true` or `false` fails the
boot with a `FATAL` line, so a typo neither turns the door off nor leaves it on unnoticed. The
switch has been driven on the harness only, not through a real restart and not on Railway.

**The limit.** The admin kubeconfig is `system:masters`: it can remove the door or impersonate the
applier group, so the door guards against mistakes and stray writes, not against the plane's own
superuser. The full statement is under [Limits](../platform/applier.md#limits) on the applier's
page.

## Reaching the admin dashboard over SSH

_Added 2026-12-06. Merged on 2026-12-07 as `99fd1a2` (PR #36) and in the deployed image since
that day (deployment `3b54f47f`)._

The control plane can serve the [Admin dashboard](../platform/admin-dashboard.md) page itself, on
the container's loopback address. That listener has no Railway domain of its own, and the TCP proxy
does not carry it. The page is reached with an SSH port forward. A separate, opt-in public URL is
described under [Reaching the admin dashboard over a public URL](#reaching-the-admin-dashboard-over-a-public-url).

- **On by default.** No setting is needed, and `CONTROL_PLANE_DASHBOARD=false` turns it off. After a boot,
  the `dashboard:` line of the `control plane UP` banner says whether it runs. A dashboard that
  cannot start is a `WARNING` in the boot log, never a failed boot.
- **The steps**, and what was run of them on Railway on 2026-12-07, are under
  [From the control plane, over SSH](../platform/admin-dashboard.md#from-the-control-plane-over-ssh).
- **The settings** and their defaults are in the table under
  [Endpoint settings](../platform/admin-dashboard.md#endpoint-settings).
- **Who can read the page**, and what the endpoint does not protect against, is under
  [Residual risks](../platform/admin-dashboard.md#residual-risks).

## Reaching the admin dashboard over a public URL

_Added 2026-12-07, from the owner's decision the same day. The loopback listener and the SSH path
above are unchanged. The public listener was proven live on 2026-12-09 (deployment `8347d055`: `/healthz` 200 and `/` 401 from outside, and a browser sign-in by the owner); the lockout has not been exercised on Railway._

The public listener adds a second, opt-in listener to the same `dashboard` binary. It binds
`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` (`0.0.0.0:8097` in the image; leave
`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND` unset on Railway, the edge needs all interfaces) and serves the page only for the `Host` in
`RAILWAY_PUBLIC_DOMAIN`, behind HTTP Basic auth with the user `admin` and one password. Railway
terminates TLS at its edge and forwards plain HTTP to the container. The full statement of how it
works, its settings and its security notes is under
[Public URL](../platform/admin-dashboard.md#public-url).

1. Create a domain for the `control-plane` service that targets `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT`. On the
   CLI:

   ```console
   railway domain --port 8097 --service control-plane
   ```

   In the Railway dashboard it is the service's Settings, then Networking. The domain targets
   exactly one port, so the Kubernetes API's TCP proxy on 6443 is unaffected.
2. Set `CONTROL_PLANE_DASHBOARD_PUBLIC=true` as a service variable.
3. Generate the password locally with `openssl rand -base64 24` (32 characters) and paste it into
   the Railway dashboard as `CONTROL_PLANE_DASHBOARD_PASSWORD` (service, Variables, add). Never pass it on a
   command line to `railway variables` or `railway variable set`: the value would land in the
   process list and the shell history. The value must be at least 16 bytes with no control
   characters.
4. **Seal** `CONTROL_PLANE_DASHBOARD_PASSWORD` in the Railway dashboard (the variable's menu, Seal). A sealed
   variable is write-only: Railway never shows its value again, in the UI, the API or the CLI, and
   the container still receives it. Confirm the variable shows as sealed before deploying. If it
   was ever saved unsealed, even briefly, treat the value as exposed and rotate it: set a new
   value from `openssl rand -base64 24`, seal it, and redeploy.
5. Deploy, then open `https://<domain>/` and sign in as `admin`.

Changing the domain later changes `RAILWAY_PUBLIC_DOMAIN`, which the container reads at boot, so it
needs a redeploy. A domain that is added, changed or removed also means the public listener's Host
allow-list changes with it. Rotation of the password needs a redeploy too: the server reads the
password once at startup, and the supervisor writes it from the service variable just before the
server starts.

If `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true` but the domain or the password is missing or unusable, or
`CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` or `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND` is invalid, the public listener stays off
with one `WARNING` in the boot log, and the loopback listener keeps serving. The same holds when
the public port cannot be bound at run time: only the public listener is lost. The `dashboard:` line of the `control plane UP` banner says whether the public URL is on
(see [Where to look](../platform/admin-dashboard.md#how-the-endpoint-works)).

## Publishing it as a template

Deferred until Phase 3 is built and tested (decided 2026-11-25; the
[Introduction](../architecture/introduction.md) says why). The mechanics below stay for that day.
The Railway CLI can also do the dashboard's part: `railway templates create --project` clones a
project into an unpublished draft, `railway templates publish` sets the category, description,
overview and image.

A Railway template is composed in the dashboard (Workspace settings, Templates, New Template, or
"Generate Template from Project" on a working project) and has the same shape as the table above,
with three differences:

- `RAILWAY_TOKEN` is left for the deployer to fill, with a description saying which token kinds work.
- `CONTROL_PLANE_ENCRYPTION_KEY` is generated at deploy time by a template function. Railway's own example for
  the base64 of 32 bytes is `secret(43, <base64 alphabet>)` followed by `=`, but a random 43rd
  character is canonical base64 only one time in four; decoders still yield the 32 bytes and the
  image accepts the key (checked), so prefer the strictly canonical form anyway:

```
${{secret(42, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/")}}${{secret(1, "AEIMQUYcgkosw048")}}=
```

- `CONTROL_PLANE_MEMORY_LIMIT_BYTES` is not needed: the cgroup supplies the limit (a deployer may still override
  it).

**To confirm** on the composer: that a template can carry the TCP proxy (if not, creating it is the
deployer's one post-deploy step and the next boot picks it up), and that `RAILWAY_DOCKERFILE_PATH`
as a plain variable is honoured for a GitHub source. Publishing adds the template to the marketplace
and provides a `Deploy on Railway` button for the README; open-source templates with support
engagement earn a kickback.

Railway's newer Infrastructure as Code (`.railway/railway.ts`, applied with `railway config apply`)
describes services, volumes and variables. As of 2026-11-24 its reference documents neither a TCP
proxy nor a Dockerfile path, and the generally available TypeScript path needs Node.js for its SDK
(Python and Go authoring are in beta). The CLI steps above need none of that; revisit when the
reference covers the proxy and the Dockerfile path.
