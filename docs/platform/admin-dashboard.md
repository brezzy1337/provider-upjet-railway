# Admin dashboard

The admin dashboard is one static HTML page that shows what the control plane holds: every
[`KubernetesCluster`](kubernetescluster.md), the [`Workload`](workload.md)s on each cluster, and the
pods of each Workload's target namespace. It is grouped by plane namespace, one per user. A script,
[`hack/admin-dashboard.sh`](../../hack/admin-dashboard.sh), writes the page when the admin runs it.

It is for the admin of the plane only. There are three ways to get the page:

- **On the admin's own machine**, with the plane's admin kubeconfig ([Running it](#running-it)).
  Nothing is deployed for this.
- **From the control plane itself, over SSH**, which reruns the script on a timer and serves the
  page on the container's loopback address, reached with an SSH port forward
  ([From the control plane, over SSH](#from-the-control-plane-over-ssh)). This was merged on
  2026-12-07 as `99fd1a2` and deployed to Railway the same day (deployment `3b54f47f`).
- **From the control plane itself, over a public Railway URL**, behind HTTP Basic auth with the
  user `admin` and one long password the owner sets as a Railway service variable, and with TLS
  terminated at Railway's edge ([Public URL](#public-url)). The owner decided this on 2026-12-07,
  the same day, which reverses the earlier decision that the dashboard would have no public
  address; the loopback listener and the SSH port forward stay as they are.

The loopback listener is unauthenticated: the page is reached through Railway's SSH, with the
access the admin already has. The public listener has one shared password, not per-person access.
The dashboard is not a kind either; it only reads the two product APIs that the [Platform APIs
overview](overview.md) describes. The `kubectl get` columns of those two kinds
([KubernetesCluster](kubernetescluster.md#kubectl-columns), [Workload](workload.md#kubectl-columns))
are the other half of the same monitoring aid, and the cluster and Workload fields on the page
mirror those columns.

**Proof status.** The script was merged on 2026-12-06 as `d0b4f68`
([PR #34](https://github.com/brezzy1337/provider-upjet-railway/pull/34)). It is proven on the
native harness and by its own self-test against a stub kubectl. It was run twice against the
Railway-hosted plane on 2026-12-06: once when that plane held no cluster and no Workload (the
empty page), and once with one real DOKS cluster in `sfo3` and one Workload on it (one cluster
row, one Workload card, two `Running` pod rows). On 2026-12-10 the in-plane page showed a cluster
DigitalOcean had refused as "Ready False, Synced True" with no reason, and a not-yet-Ready
Workload with the message "Unready resources: deployment"; the reason for a failed create or an
unschedulable pod is not on the page
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
The endpoint inside the control plane is proven on the native harness, and on
2026-12-07 its page was fetched from the Railway-hosted plane through the SSH port forward. That
plane held no cluster and no Workload then, so the page was the empty one; on 2026-12-10 the
endpoint's page, read from the loopback listener over `railway ssh`, showed one real DOKS cluster
in `nyc3`, a `hermes` Workload and its pod (`1/1 Running`)
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
The public listener, new on 2026-12-07, was proven live on 2026-12-09 (deployment `8347d055`: `/healthz` 200 and `/` 401 from outside, and a browser sign-in by the owner); the lockout has not been exercised on Railway; the rest is asserted by the harness checks and
the unit tests of `cmd/dashboard`. See
[What is proven](#what-is-proven) and
[What is proven for the endpoint](#what-is-proven-for-the-endpoint).

## Requirements

- `bash`, `kubectl` and `jq`, and GNU coreutils (as the rest of `hack/` uses). jq 1.6 or later is
  believed to work; tested with 1.8.2.
- The plane's admin kubeconfig. How to download it is in
  [Deploy the control plane to Railway](../getting-started/deploy-to-railway.md#the-first-deploy-with-the-cli).
  The applier kubeconfig `kubeconfig-applier` does not work here: it cannot read Secrets, and the
  script reads each cluster's kubeconfig Secret. The script only reads, so
  [the one door](../getting-started/deploy-to-railway.md#the-one-door) does not affect it.
- A network path from the admin's machine to the plane and to the API endpoint of every target
  cluster.

## Running it

```console
hack/admin-dashboard.sh --kubeconfig .work/kubeconfig-external
```

The script prints one line with the path of the page and the totals, in this form:

```
admin dashboard: <repo>/.work/admin-dashboard/index.html (1 namespace, 1 cluster, 2 workloads, 3 pods, 0 clusters could not be read, 0 pod lists could not be read)
```

The line always ends in two counts:

- **Clusters that could not be read**: target clusters that failed as a whole (the first table
  under [Pods unavailable](#what-the-page-shows)).
- **Pod lists that could not be read**: one target namespace of a cluster that did answer. That is
  a `Forbidden` answer for that namespace, another failure that concerns the namespace alone, an
  answer that is not a pod list, or a target namespace that is not a valid namespace name (the
  second table there).

Only `0 clusters could not be read, 0 pod lists could not be read` means every pod list was read.
A cluster that is still being provisioned ("cluster not ready yet") is in neither count.

Open the file in a browser. The page is a snapshot: run the script again to refresh it.

| Flag | Default | Meaning |
|------|---------|---------|
| `--kubeconfig FILE` | `$KUBECONFIG`, then kubectl's default | The plane's admin kubeconfig. |
| `--output FILE` | `.work/admin-dashboard/index.html` under the repository root | The page, created with mode 600. `.work` is git-ignored. |
| `--namespace NS` | all namespaces that hold a `KubernetesCluster` or a `Workload` | Only this plane namespace. Repeatable. A value that is not a DNS label is a usage error. |
| `--help` | | The usage text. |

Three environment variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `KUBECTL` | `kubectl` | The kubectl binary. |
| `ADMIN_DASHBOARD_REQUEST_TIMEOUT` | `10s` | The `--request-timeout` of every read, on the plane and on a target cluster. |
| `ADMIN_DASHBOARD_FIXTURE_DIR` | unset | A rendering test: canned JSON from this directory is read instead of a plane. See [Fixture mode](#fixture-mode). |

| Exit status | When |
|-------------|------|
| 0 | The page was written. This includes a run in which some target clusters or pod lists could not be read. |
| 1 | Any other failure: the plane could not be read, the file given with `--kubeconfig` is unreadable, `jq` or `kubectl` is missing, or a write or the rendering failed. No partial page is left under the final name. |
| 2 | A usage error: an unknown argument, a flag without its value, or a `--namespace` value that is not a DNS label. |
| 129, 130, 143 | The run was ended by a hangup, an interrupt or a termination signal. The temporary files are removed and no partial page is left. |

The reads are sequential, and each one is bounded by the timeout. A run over N unreachable
clusters therefore takes about N times the timeout.

## What the page shows

The header gives the time the page was generated (UTC) and the same totals as the line the script
prints. Below it there is one section per plane namespace.

**The clusters table.** One row per `KubernetesCluster` of the namespace:

| Column | From |
|--------|------|
| Cluster | `metadata.name` |
| Provider | `spec.provider` |
| Region | `spec.region` |
| Version | `status.version` |
| Nodes | `spec.nodeCount` |
| Node size | `spec.nodeSize` |
| Endpoint | `status.endpoint`, a link only when it is a plain `http` or `https` URL |
| Readiness | the `Ready` and `Synced` conditions |
| Age | `metadata.creationTimestamp` |
| Console | a link to the cluster's page on DigitalOcean, only when `status.clusterId` is a UUID |

**The Workload cards.** Under the table, each cluster has a group that names its provider and
region, with one card per Workload whose `spec.clusterRef.name` is that cluster. A card shows the
name, the preset, the `Ready` and `Synced` conditions, the age, the endpoint, the target namespace
and the publish verdict (`status.publish`). When the Workload is not Ready, the message of its
`Ready` condition is shown too. An endpoint is linked as it is written: an in-cluster address is a
link too, and it does not open from the admin's machine.

**The pod table.** Inside each card, one row per pod of the Workload's target namespace, in the
style of k9s: pod name, ready containers (for example `1/2`), status, restarts, age and node. The
pods are those of the whole target namespace, not of one Workload
(see [Shared target namespaces](#shared-target-namespaces)). At most 500 pods are shown per target
namespace; the rest is counted in a line under the table that says how many more pods are not
shown. The totals count those too.

**The status column.** It is close to kubectl's `STATUS` column, not equal to it:

1. A pod that is being deleted shows `Terminating`.
2. Otherwise the first init container that blocks the pod wins: `Init:<reason>` when it is waiting
   for a reason other than `PodInitializing`, or when it ended with an exit code other than 0. In
   the second case the reason is the one the container reports, or `Error` when it reports none.
3. Otherwise the reason of the first container that is waiting or terminated
   (`CrashLoopBackOff`, for example). When that reason is `Completed` and another container is
   running, the status is `Running`.
4. Otherwise the pod's own reason, then its phase, then `Unknown`.

Where it differs from kubectl: an init container that is still running gives the pod's phase, not
kubectl's `Init:1/2` progress; a container that ended without a reason is skipped, where kubectl
prints `ExitCode:<n>` or `Signal:<n>`; and a pod with a completed container beside a running one
is `Running` even when kubectl says `NotReady`.

**A cluster that is not a `KubernetesCluster` of this plane.** A Workload whose `clusterRef` matches
no `KubernetesCluster` in its namespace is shown under a group of that name, marked "not a
KubernetesCluster of this plane". This is the case for a cluster that was not created through the
plane and whose `ProviderConfig` was written by hand. Such a group has no row in the clusters table.
The script reads the `ProviderConfig` of `kubernetes.m.crossplane.io` only: a hand-written cluster
that has just a `helm.m.crossplane.io` one shows "ProviderConfig not found".

**Cluster not ready yet.** A `KubernetesCluster` of the namespace that is not Ready, and whose
`ProviderConfig`, kubeconfig Secret or Secret key does not exist yet, is still being provisioned.
Its cards say "cluster not ready yet". This is neutral: it is not a "pods unavailable" card and it
is not counted as a cluster that could not be read.

"Does not exist yet" is decided narrowly: the plane's API server answered NotFound for the
`ProviderConfig` or for the Secret, or the Secret was read and holds no value under the key. Any
other failed read of the plane is a failure. The rule is not symmetric, on purpose:

- A cluster that is not Ready and whose kubeconfig Secret already exists is read like any other.
  When its API does not answer yet, its cards say `pods unavailable:` with the reason, and it is
  counted as a cluster that could not be read.
- The neutral text has no time limit. A cluster that never becomes Ready and never gets its
  Secret shows "cluster not ready yet" on every run; its `Ready` condition in the clusters table
  is where to look.

**Pods unavailable.** A cluster or a target namespace that cannot be read does not end the run.
The cards say `pods unavailable:` followed by one of a fixed set of reasons. How far a reason
reaches depends on its kind.

Reasons that mark the whole cluster. Every card of the cluster shows the reason, the cluster
counts once in "N clusters could not be read", and it is not asked again in that run, so an
unreachable cluster costs one timeout, not one per target namespace. A target namespace that was
read before the failure keeps its pods.

| Reason on the page | When |
|--------------------|------|
| `spec.clusterRef.name is missing or not a valid name` | The Workload names no usable cluster. |
| `ProviderConfig <name> (kubernetes.m.crossplane.io) not found in namespace <namespace>` | No such `ProviderConfig` in the Workload's namespace. |
| `ProviderConfig <name> could not be read from the plane` | Any other failed read of it. |
| `ProviderConfig <name> does not take its credentials from a Secret` | `spec.credentials.source` is not `Secret`. |
| `ProviderConfig <name> names no valid Secret namespace, name and key` | The `secretRef` is incomplete or holds something that is not a name. |
| `refused: the kubeconfig Secret is outside the Workload's namespace` | See [Security notes](#security-notes). The Secret is not read. |
| `kubeconfig Secret <namespace>/<name> not found` | The Secret does not exist. |
| `kubeconfig Secret <namespace>/<name> could not be read` | Any other failed read of it. |
| `kubeconfig Secret <namespace>/<name> has no key <key>` | The key is absent or empty. |
| `the value of Secret <namespace>/<name> key <key> is not a kubeconfig` | kubectl cannot parse it, or it holds no cluster entry. |
| `refused: the kubeconfig has no current context that names one of its clusters and one of its users` | See [Security notes](#security-notes). |
| `refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)` | As above. |
| `refused: the server of the kubeconfig is not an https:// address` | As above. |
| `refused: the kubeconfig has a user field outside the allow-list (token, client-certificate-data, client-key-data)` | As above. |
| `refused: the kubeconfig has a context field outside the allow-list (cluster, user, namespace)` | As above. |
| `refused: the kubeconfig has a top-level field outside the allow-list (preferences or extensions content)` | As above. |
| `the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)` | For example after the cluster's credentials expired. |
| `the TLS certificate of the cluster API was not accepted` | |
| `the cluster API did not answer within <timeout>` | |
| `the cluster API could not be reached` | |
| `response too large` | The pod list of one target namespace is larger than 20 MiB. It is not parsed. The whole cluster is marked, on purpose: a cluster that exceeds the cap for one namespace is not asked again in that run, so the cap is not downloaded once per namespace. |
| `the cluster has no vetted address` | A safeguard inside the script: no pod list is requested without the address that was checked. It is not expected on a page. |

Reasons that affect only the cards of one target namespace. The cluster is not counted as unread,
and its other target namespaces are still read. Each such target namespace counts once in "N pod
lists could not be read".

| Reason on the page | When |
|--------------------|------|
| `the credentials may not list pods (Forbidden)` | The credentials work, but not for pods in this namespace. |
| `kubectl get pods failed` | A failure that matches none of the others. |
| `the answer was not a pod list` | The cluster answered something else. |
| `the target namespace is not a valid namespace name` | Nothing is asked of the cluster for it. |

**Empty states.** A plane with no `KubernetesCluster` and no `Workload` gives a page that says so,
and names the selected namespaces when `--namespace` was given. A namespace with Workloads and no
cluster, with clusters and no Workloads, a cluster with no Workloads and a target namespace with no
pods each get one line that says so.

## How the pods are found

The plane does not know pods. For each Workload the script follows the same path the plane's own
providers use:

1. `spec.clusterRef.name` names a namespaced `ProviderConfig` of `kubernetes.m.crossplane.io` in
   the Workload's namespace. A `KubernetesCluster` composes it
   ([KubernetesCluster](kubernetescluster.md)).
2. That `ProviderConfig`'s `spec.credentials.secretRef` names the Secret and the key that hold the
   target cluster's kubeconfig. The Secret must be in the Workload's own plane namespace; a
   `secretRef` that points anywhere else is refused, and that Secret is not read.
3. The kubeconfig is checked against the allow-list and the current-context rule in the
   [Security notes](#security-notes). The check yields the server address of the one cluster the
   current context names.
4. The script reads the pod list of the Workload's target namespace with that kubeconfig, at that
   address. The target namespace is `status.targetNamespace`, then `spec.targetNamespace`, then
   the Workload's name.

Because it goes through the `ProviderConfig`, the same path works for a cluster the plane created
and for the harness, where the `ProviderConfig` points back at the plane itself.

**What is read per cluster.** From the plane, the `ProviderConfig` and its Secret. From the
cluster, one raw GET of the pod list per target namespace:
`kubectl get --raw /api/v1/namespaces/<target namespace>/pods`, with the server address passed
explicitly, the request timeout, and compression disabled. A raw read of one path needs no
discovery, so kubectl is expected to ask a target cluster nothing else and to write no cache for
it (see [What is proven](#what-is-proven)). Each of these
reads is bounded by the timeout. The Workloads are walked cluster by cluster, so one target
kubeconfig exists at a time.

### Shared target namespaces

Each pair of cluster and target namespace is read once per run, however many Workloads name it.
Workloads that share a target namespace show the same pods, each card with a note that names the
others, and the totals count those pods once. The script lists a namespace, it does not select by
Workload: a card shows every pod of its target namespace, whoever created it.

### Fixture mode

With `ADMIN_DASHBOARD_FIXTURE_DIR` set, the script calls no kubectl and reads canned JSON instead
([`hack/fixtures/admin-dashboard/`](../../hack/fixtures/admin-dashboard/README.md)). It is a
rendering test. A page made this way cannot pass for the plane's: the script prints a warning on
stderr, the page opens with a banner that says "FIXTURE DATA, NOT THE PLANE", and the same words
are in the page title and in the summary line.

## From the control plane, over SSH

**Status.** Merged on 2026-12-07 as `99fd1a2`
([PR #36](https://github.com/brezzy1337/provider-upjet-railway/pull/36)) and deployed to Railway
the same day (deployment `3b54f47f`): the Railway-hosted plane has it. What was seen there, and
what is still open, is under [What is proven for the endpoint](#what-is-proven-for-the-endpoint).

The control plane can produce the page itself, so the admin needs no checkout, no `jq` and no
kubeconfig on the local machine to look at it. The user asked for a web endpoint on 2026-12-06 and
chose, of three options, the one without a public URL: the page is served on the loopback address
inside the control-plane container and reached through an SSH port forward. The plane's Railway
TCP proxy stays as it is: it carries the Kubernetes API on port 6443 and cannot serve a web page.
On 2026-12-07 the owner decided to add a public Railway URL behind HTTP Basic auth as well, which
is a separate listener with its own port ([Public URL](#public-url)); this section is the loopback
listener, which is unchanged and still has no public address of its own. The public URL has a
Railway domain; the loopback listener does not.

### How the endpoint works

The supervisor (`control-plane.sh`) starts the dashboard as its last boot step, step 12, after the
Compositions. It starts two processes:

| Process | What it does |
|---------|--------------|
| `dashboard` | A small web server, built from [`cmd/dashboard`](../../cmd/dashboard/main.go) with the Go standard library only. It serves one file on `127.0.0.1:8096` and, when `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true`, a second listener on `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` (`0.0.0.0:8097` by default) behind HTTP Basic auth (see [Public URL](#public-url)). |
| `dashboard-generator` | A loop that runs this page's script every interval, with the read-only identity `control-plane-dashboard-reader` (group `control-plane:dashboard-readers`, since 2026-12-09), over all namespaces. The script replaces the page file atomically. |

The interval and the other values named below are settings; their defaults are in the table under
[Endpoint settings](#endpoint-settings).

**What the generator holds.** Since 2026-12-09 it reads the plane with its own client
certificate, `control-plane-dashboard-reader` in the group `control-plane:dashboard-readers`,
through `${CONTROL_PLANE_HOME}/kubeconfig-dashboard` (mode 600, issued every boot, never
exported). The supervisor applies a ClusterRole and binding of the same name at step 12: `get` and
`list` on `kubernetesclusters` and `workloads`, `get` on `providerconfigs`
(`kubernetes.m.crossplane.io`), and nothing on Secrets. Since the one-door change (2026-12-10) the
two objects are a file, `cluster/images/control-plane/manifests/dashboard-reader.yaml`, which the
image copies to `CONTROL_PLANE_MANIFESTS_DIR`, instead of text inside the supervisor; when the file
is missing or does not bind the group `control-plane:dashboard-readers`, the dashboard is
unavailable with a `WARNING`. Each `KubernetesCluster` composes a Role
and RoleBinding `<name>-dashboard-reader` in its namespace that grant `get` on its own kubeconfig
Secret, by name. The identity can change nothing on the plane and cannot read the provider token
Secrets. **Its blast radius is still every target cluster:** whoever holds it can read each
cluster's kubeconfig, which is admin on that cluster, because the page needs those kubeconfigs to
list pods. It protects the plane, not the target clusters. The remedy is a requirement of the Go
collector that replaces the script: per-target read-only credentials (a ServiceAccount token the
cluster's Composition installs), not the target's admin kubeconfig. The per-cluster grant follows
the cluster's connection Secret name, which the tenant may choose (`spec.connectionSecretName`);
it never covers a Secret in the plane's own namespace, `crossplane-system`, or in `kube-system`,
`kube-public`, `kube-node-lease` or `default`, where the Composition renders no grant, and the
supervisor sets the identity up only while the plane's namespace is `crossplane-system`. The collector will poll, so `get` and `list` suffice; there is no `watch`. A `ProviderConfig` whose Secret is not a
`KubernetesCluster`'s connection Secret now shows as "could not be read". When the role cannot be
applied, the dashboard is reported unavailable; the generator never falls back to the admin
kubeconfig. Its
environment is not the supervisor's. It is started with `env -i` and holds only these names:

| Name | Value |
|------|-------|
| `PATH` | The supervisor's. |
| `HOME` | The supervisor's. |
| `KUBECTL` | The plane's kubectl. |
| `XDG_RUNTIME_DIR` | The generator's work directory (see below). |
| `ADMIN_DASHBOARD_REQUEST_TIMEOUT` | Only when it is set on the service. |
| `GOMEMLIMIT` | Only when the operator gave `dashboard-generator` a memory share (`CONTROL_PLANE_GOMEMLIMIT_PCT_DASHBOARD_GENERATOR`). |

Nothing else of the supervisor's environment reaches the script or the kubectl it runs: no proxy
variable and no `CONTROL_PLANE_*` variable.

**The work directory.** Each run of the script keeps the kubeconfig of the cluster it is reading
in a private directory (see [Security notes](#security-notes)). Inside the plane that directory is
always made under a directory the supervisor owns, which the script finds through
`XDG_RUNTIME_DIR`:

- `/dev/shm/control-plane-dashboard.XXXXXXXX`, mode 700, on tmpfs. This is the usual case, and
  nothing in it reaches a disk.
- `${CONTROL_PLANE_RUN_DIR}/dashboard/work`, mode 700, when `/dev/shm` is not a writable directory. The
  supervisor then logs one line that says so: the kubeconfigs of target clusters pass through the
  container's ephemeral disk there, never through the volume.

Who empties the work directory:

- The generator loop, after every run.
- The supervisor, when it finds the generator dead and again just before it restarts it.
- The supervisor, at shutdown: it removes the whole directory.

When neither directory can be made, the dashboard is unavailable, with a `WARNING`. A relative
`CONTROL_PLANE_RUN_DIR` that would give a work directory the supervisor cannot clean has the same result: the
dashboard is unavailable, with a `WARNING`, and the plane boots.

The image carries the server as `/usr/local/bin/dashboard`, the script as
`/usr/local/bin/admin-dashboard.sh`, `jq`, which the script needs, and GNU `timeout` (coreutils),
which bounds one run. Neither port is in the image's `EXPOSE` list, and neither has to be: a
Railway domain targets a port inside the container without one (see [Public URL](#public-url)).

**The page file.** `${CONTROL_PLANE_RUN_DIR}/dashboard/index.html`, which is
`/var/lib/control-plane/run/dashboard/index.html` in the image. The directory has mode 700 and the
file mode 600. It is under the run directory, not on the volume: the page is derived data. The
page of an earlier boot is removed at start, so the server answers 503 until the first run of the
script has finished, not something stale.

**What the server answers.** This table is the loopback listener; the public listener answers the
same way for an allowed `Host` and an accepted password, with the differences listed under
[Public URL](#public-url) (`/healthz` without a password, 401 for a missing or wrong password).
Requests other than these are refused:

| Request | Answer |
|---------|--------|
| `GET /` (or `HEAD`) | The page, as `text/html`. 503 while the page does not exist yet; 500 when the file cannot be served (not a regular file, or larger than 32 MiB). |
| `GET /healthz` | 200 with `ok`, whether or not the page exists. |
| A `Host` header other than `localhost`, `127.0.0.1` or `[::1]`, with or without a port | 421 |
| Any other method | 405 |
| Any other path | 404 |

Every answer carries `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`,
`X-Frame-Options: DENY`, `Referrer-Policy: no-referrer` and
`Cross-Origin-Resource-Policy: same-origin`. The page also carries a `Content-Security-Policy`
that allows inline style only, no weaker than the one inside the page.

**The dashboard never stops the plane.** It is an extra, not a component:

- A missing server binary, script, `jq` or `timeout`, or a setting that cannot be used, is one
  `WARNING` in the boot log. The plane boots without the dashboard.
- A problem that concerns only the public listener (a bad `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` or
  `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND`, a missing or invalid `RAILWAY_PUBLIC_DOMAIN`, a missing or unusable
  password, or a public port the server cannot bind) costs the public listener alone, with a
  `WARNING`. The loopback listener and the SSH port forward keep serving.
- When one of the two processes dies, the supervisor logs a `WARNING` and starts it again in
  place, after the restart delay (`CONTROL_PLANE_DASHBOARD_RESTART_DELAY`). The delay doubles, up to 3600 s,
  while the process keeps dying within ten minutes of its start. Every other supervised process
  still takes the container down when it dies.
  - The supervisor looks at its processes every 5 s, and a restart happens on one of those ticks.
    The effective delay is therefore the configured one rounded up to the next tick, plus up to
    5 s until the death is noticed.
  - When it notices the death, the supervisor kills the process group of the dead process and,
    with `pkill`, what is left in its session, so that a run of the script, its kubectl or its
    `jq` does not go on beside the next generator. For a dead generator it also empties the work
    directory then, and once more just before the restart, together with the temporary files
    beside the page.
  - When such a sweep stopped leftover processes, the supervisor logs one line that says so.
- A run of the script that fails leaves the previous page in place, and the loop goes on.
- A run of the script that takes longer than the run timeout (`CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT`) is
  stopped by `timeout -k 10`: a TERM at the deadline, and a KILL 10 s later if the run is still
  there. A warning goes to the generator log, the previous page stays, and the loop goes on.
- Each run sits in a process group of its own, which is how `timeout` reaches the script and
  everything it started. At shutdown the generator loop passes the TERM it receives on to the run
  in flight and exits.
- At shutdown the supervisor also kills what is left of each dashboard process's group and
  session, so a run under `timeout` does not outlive it. It logs the same one line when that
  sweep stopped leftover processes.

**Where to look.** The `control plane UP` banner has a `dashboard:` line. When the dashboard runs
with the public listener off, it reads:

```
dashboard:             http://127.0.0.1:8096 (loopback only, reach it with a port forward; page rewritten every 60s)
```

With the public listener on, the same line reads:

```
dashboard:             http://127.0.0.1:8096 (loopback; port forward) and https://<domain>/ (password); page rewritten every 60s
```

The last log line of the step (`admin dashboard: page ...`) gains `, public https://<domain>/
(password)` in the same case.

Otherwise the line says one of these:

- `off (CONTROL_PLANE_DASHBOARD=false)` when the dashboard was turned off with `false`.
- `off (CONTROL_PLANE_DASHBOARD is neither true nor false)` when the variable holds any other value. The
  supervisor's log then has a `WARNING` too.
- `unavailable (...)` with what is missing, or a `WARNING`.

The server logs to `dashboard.log` and the generator to `dashboard-generator.log`, both under
`${CONTROL_PLANE_LOG_DIR}` (`/var/lib/control-plane/log` in the image). The generator log holds one
timestamped summary line of the script per run, the same line as under [Running it](#running-it).

### Endpoint settings

Variables of the control-plane service. None is needed for the default behaviour.

| Variable | Default | Meaning |
|----------|---------|---------|
| `CONTROL_PLANE_DASHBOARD` | `true` | `true` turns the dashboard on, `false` turns it off. Any other value (for example `1` or `yes`) also leaves it off, with a `WARNING` in the supervisor's log and the banner `off (CONTROL_PLANE_DASHBOARD is neither true nor false)`. |
| `CONTROL_PLANE_DASHBOARD_PORT` | `8096` | The loopback port, from 1024 to 65535. It must not be a port the plane already uses or one in the function port range. |
| `CONTROL_PLANE_DASHBOARD_PUBLIC` | `false` | `true` turns on the public listener behind HTTP Basic auth ([Public URL](#public-url)). `false`, and any other value (for example `1` or `yes`), leaves it off; a value that is neither `true` nor `false` also logs one `WARNING`. The loopback listener is unaffected either way. |
| `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` | `8097` | The public port, from 1024 to 65535. It must differ from `CONTROL_PLANE_DASHBOARD_PORT`, must not be a port the plane already uses and must be outside the function port range. A value that cannot be used turns off the public listener alone, with a `WARNING`; the loopback listener keeps serving. Unused while `CONTROL_PLANE_DASHBOARD_PUBLIC` is `false`. |
| `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND` | `0.0.0.0` | The address the public listener binds on: `0.0.0.0` (the image default, needed behind Railway's edge) or `127.0.0.1` (the native harness). Any other value turns off the public listener alone, with a `WARNING`; the loopback listener keeps serving. Unused while `CONTROL_PLANE_DASHBOARD_PUBLIC` is `false`. |
| `CONTROL_PLANE_DASHBOARD_PASSWORD` | none | The public listener's password, at least 16 bytes with no control characters, set as a **sealed** Railway service variable. A missing, short or malformed value disables only the public listener, with one `WARNING` that names the problem; the loopback listener keeps serving. The value is never logged and never on a command line (see [Public URL](#public-url)). |
| `CONTROL_PLANE_DASHBOARD_INTERVAL` | `60` | Seconds between two runs of the script, an integer, 10 or more. |
| `CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT` | `300` | Seconds one run of the script may take, 30 or more. A run that takes longer is stopped by `timeout -k 10`: a warning goes to the generator log, the previous page stays, and the loop continues. |
| `CONTROL_PLANE_DASHBOARD_RESTART_DELAY` | `60` | Seconds before the first restart of a dashboard process that died, from 1 to 3600. The delay doubles while the process keeps dying within ten minutes of its start, capped at 3600. A restart happens on the supervisor's 5 s tick, so the effective delay is this value rounded up to the next tick, plus up to 5 s. |
| `CONTROL_PLANE_DASHBOARD_BIN` | `${CONTROL_PLANE_BIN_DIR}/dashboard` | The server binary. |
| `CONTROL_PLANE_DASHBOARD_SCRIPT` | `${CONTROL_PLANE_BIN_DIR}/admin-dashboard.sh` | The script. |
| `CONTROL_PLANE_MANIFESTS_DIR` | `${CONTROL_PLANE_HOME}/manifests` | The supervisor's own manifests, `dashboard-reader.yaml` among them (the generator's ClusterRole and binding). Shared with [the one door](../getting-started/deploy-to-railway.md#the-one-door); unset and empty both mean the default. The native harness points it at the repository's `cluster/images/control-plane/manifests`. |

`RAILWAY_PUBLIC_DOMAIN` is not set by hand: it is Railway's own variable for the service's public
domain. When it is empty, or not a valid DNS name, and `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true`, the
supervisor skips the public listener with a `WARNING` that names the fix, and the loopback listener
keeps serving.

A loopback or generator value that cannot be used (`CONTROL_PLANE_DASHBOARD_PORT`, an interval, a timeout or
a delay outside its range, a loopback port that clashes) costs the dashboard, not the boot: the
log names the variable. A public listener value that cannot be used costs the public listener
alone. The loopback listen
address is not a setting. It is always `127.0.0.1`, and the server binary refuses to start it on
anything that is not a loopback IP literal (exit status 2), a host name such as `localhost`
included. Exit status 2 is only for a refused loopback configuration or a usage error, and exit
status 1 only for a loopback listener or server failure. The public listener binds `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND`
(`0.0.0.0` by default) on `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT`, and its host names come from
`RAILWAY_PUBLIC_DOMAIN` ([Public URL](#public-url)). A refused public flag, or a public port the
server cannot bind, is logged and the server runs with the loopback listener alone.

**Prerequisites.** Besides the server binary and the script, the supervisor needs two programs on
its `PATH`, and the image carries both:

| Program | Needed for | When it is missing |
|---------|------------|--------------------|
| `jq` | The script. | The dashboard is unavailable, with a `WARNING` that names it. The plane boots. |
| GNU `timeout` (coreutils) | The deadline on one run (`CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT`). | The same. |

`pkill` is used when it is present: with it the supervisor kills what is left in the session of a
dead dashboard process, and of each dashboard process at shutdown. Without it only the process
group is killed, and a run that a killed generator left behind ends at its own deadline at the
latest.

The server takes these flags:

| Flag | Meaning |
|------|---------|
| `--listen IP:PORT` | The loopback listener, default `127.0.0.1:8096`. Only a loopback IP literal is accepted. |
| `--file FILE` | The page, required. |
| `--public-listen IP:PORT` | The public listener. Opt in; empty, the default, leaves it off. Any plain IP literal and port are accepted, and the supervisor passes `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT`. A value the server refuses, or a port it cannot bind, leaves the public listener off; the loopback listener serves alone. |
| `--public-host NAMES` | Comma-separated DNS names allowed in the public listener's `Host` header. Required with `--public-listen`; IP literals are refused. |
| `--password-file FILE` | The file whose first line is the public listener's password. Required with `--public-listen`. |

### Reaching the page

These steps reach the loopback listener, which keeps working with the public listener on or off.
To use the public URL instead, see [Public URL](#public-url).

Steps 1 and 2 were run against the Railway-hosted plane on 2026-12-07. In place of step 3 the
page was fetched with curl through the forward; it was not opened in a browser
(see [What is proven for the endpoint](#what-is-proven-for-the-endpoint)).

1. Once, write the SSH configuration for the service with the Railway CLI:

   ```console
   railway ssh config
   ```

   It writes an OpenSSH `Host` block, named `railway-control-plane` by default, for the host
   `ssh.railway.com`. It needs a Railway SSH key registered with the account.
2. Open the forward and leave it running:

   ```console
   ssh -N -L 127.0.0.1:8096:127.0.0.1:8096 railway-control-plane
   ```

   Keep the local side on `127.0.0.1`. Do not bind it to `0.0.0.0` or `*`, and do not use
   `GatewayPorts yes`: either one offers the page to the admin's network.
3. Open `http://localhost:8096/` in a browser. `http://127.0.0.1:8096/` works too. Another local
   port can be used in place of the first `8096`: the server accepts any port after those two
   host names.

While the forward is open, anything on the admin's machine that can reach `localhost:8096` can
read the page: other users of the machine, and containers that share its network. Close the
forward when done.

The page is rewritten every interval. The browser does not reload it: reload the page to see the
next version. The header of the page gives the time it was generated.

### Security notes for the endpoint

The rules of the script under [Security notes](#security-notes) apply unchanged to every run the
generator makes. These are the rules of the endpoint itself:

- **The loopback listener has no public address.** It listens on the container's loopback address
  only. Its port is not exposed by the image, no Railway domain points at it, and the Railway TCP
  proxy carries port 6443 only.
- **The loopback listener is unauthenticated.** The page is reached through Railway's SSH, with
  the access the admin already has. The public listener has one shared password; its rules are
  under [Public URL](#public-url).
- **Requests under a foreign host name are refused.** The server answers only when the `Host`
  header is `localhost`, `127.0.0.1` or `[::1]`. A browser that was led to the forwarded port
  under another name gets 421 and no page.
- **Read-only, one file.** The server reads the one file it was started with, on `GET` and `HEAD`
  only. The path of a request never selects a file.
- **No credential on a command line.** The generator's arguments are paths and numbers of
  seconds.
- **The generator's environment is emptied.** It starts under `env -i` with only `PATH`, `HOME`,
  `KUBECTL`, `XDG_RUNTIME_DIR` and, when they are set, `ADMIN_DASHBOARD_REQUEST_TIMEOUT` and
  `GOMEMLIMIT` (the table is under [How the endpoint works](#how-the-endpoint-works)). The
  provider tokens and the encryption key were already removed from the supervisor's environment
  before anything started; the generator now inherits nothing else of it either: no proxy
  variable and no `CONTROL_PLANE_*` variable.
- **Target kubeconfigs stay in a directory the supervisor owns and empties.** It is on tmpfs
  under `/dev/shm`, or in the run directory when `/dev/shm` is not writable, never on the volume
  (see [How the endpoint works](#how-the-endpoint-works)).
- **The generator holds a read-only identity** (since 2026-12-09): it reads the platform objects
  and `ProviderConfig`s, and each cluster's kubeconfig Secret by name, and can write nothing.
  The kubeconfig is passed as a path.
- **The page file is private** to the plane's user: mode 600 in a directory of mode 700, off the
  volume.

What the endpoint does not protect against is under [Residual risks](#residual-risks).

### What is proven for the endpoint

**By unit tests.** The nine loopback tests, run on 2026-12-06, cover the page and its headers, the
headers on every answer, a replaced file being picked up, the 503 and 500 cases, the `Host` rule,
methods and paths, `/healthz` without a page, and the refusal of a listen address that is not a
loopback IP literal. Ten more tests, added with the public listener on 2026-12-07, cover: the Basic
auth refusal, where missing and wrong credentials get the same 401 with `WWW-Authenticate`;
`/healthz` without auth; auth checked before the method; the `Host` allow-list, with a port and in
either case, and 421 for a foreign or an IP-literal `Host`; HSTS on the page, on the 401, on the
421 and on `/healthz`; the password file rules (first line, CRLF stripped, 16 bytes minimum, no
control character, and no value echoed in an error); the lockout after ten failures, `/healthz`
during it, its expiry, and the reset by a success; and the refusal of a malformed public
configuration. These tests are part of this PR; they are not a live proof. The fix round of
PR #38 on 2026-12-08 changed and added tests: `TestPublicThrottleLocksOutClient` now asserts that
a locked-out client gets 429 for a wrong, a missing and the right password alike, another client
is unaffected, and the right password answers 200 once the lockout has expired; `TestThrottleExpiredLockoutStartsAFreshWindow`,
`TestThrottleEvictsUnlockedEntriesFirst` and `TestClientKey` (the last `X-Forwarded-For` value)
are new; `TestBadPublicConfigurationKeepsLoopback` replaces
`TestRunRefusesBadPublicConfiguration` (a refused public flag keeps the loopback configuration);
and `TestPublicBindFailureKeepsLoopback` shows a public port that cannot be bound leaves the
loopback listener answering `/healthz`.

**On the native harness.** `hack/native-cluster.sh verify` has 21 checks for the dashboard
endpoint as the supervisor runs it, plus 4 checks on the supervisor's log lines. The loopback
listener is on port 18096 with an interval of 10 s and a restart delay of 2 s
(`CONTROL_PLANE_DASHBOARD_RESTART_DELAY=2`; the image default is 60). In the order they run:

- **The loopback endpoint as it stands (checks 1 to 7).** The server is a child of the supervisor
  and answers `/healthz`; the served page shows a namespace that holds Workloads, with its headers;
  the 421, 405 and 404 refusals; the listener is bound to `127.0.0.1` only; the binary refuses
  `0.0.0.0`; the file modes; the generator log, and no kubeconfig material in the log or the page.
- **The public listener (checks 8 to 14).** Described under the next heading. They are one SKIP
  line when the public listener is not configured; the harness always configures it.
- **The kill and the restart path (checks 15 to 21).** A killed server leaves the supervisor,
  `provider-helm` and the API server as they were (check 15), then, since the fix round of PR #36:
  - The killed server is restarted and answers `/healthz` again.
  - That server is killed in turn, a third one answers `/healthz`, and the plane's API server
    still answers.
  - The generator's start environment holds no name outside the allow-list (the names are read,
    never the values).
  - A killed generator is replaced, and no process is left in its session. The session is looked
    at once, at the moment the replacement is first seen.
  - The new generator rewrites the page, which still has mode 600.
  - Between two runs there is no temporary file beside the page and no run directory in the work
    directory.

Four more read the supervisor's own log lines: the banner, the `WARNING` for the killed server,
the `WARNING` for the second killed server with a restart delay twice the first one's, and the
`WARNING` for the killed generator. They are one SKIP line when the supervisor's stderr is not a
regular file.

Observed on 2026-12-07 with the fake tokens and the supervisor's stderr in a file: 256 PASS,
0 FAIL, 2 SKIP for the whole of `verify` (the two SKIPs are the opt-in live rounds). This proves
the restart of both processes with the 2 s delay, the emptied environment, and the cleanup after a
killed generator. What each check asserts is in step 9 of
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md). The run is recorded
in the
[2026-12-07 report](../reports/2026-12-07.md#session-1-2026-12-07-review-and-fix-round-of-pr-36);
the run before the fix round, when the step had 10 checks, is in the
[2026-12-06 report](../reports/2026-12-06.md#session-6-2026-12-06-dashboard-endpoint-inside-the-control-plane).

**The public listener, on the native harness.** The harness turns the public listener on
(`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND=127.0.0.1`, port 18097, Host `control-plane.test`, and a random
32-character password generated by each `up`, kept in a mode 600 file under `.work/native/home`
for `verify` and removed by `down`; no password is in the repository) and its checks assert: the
listener is bound on `127.0.0.1:18097` and nowhere else on that port, so a harness run on a shared
host does not show the page to the local network; `/healthz` there answers `ok` without a password when the Host matches,
and a foreign Host gets 421 even on `/healthz`; `GET /` without credentials gets one 401 with
`WWW-Authenticate: Basic realm="admin dashboard"`, a wrong password the same 401 with the same
body, and `admin` with the password 200 with the page, the CSP and HSTS; the password is in no
argv and in no component's environment, and the supervisor's file has mode 600; ten failures from
one client key (a made-up last `X-Forwarded-For` value that differs per run) answer 401 and the
client then gets 429 for a wrong and for the right password alike, while `/healthz` and the right
password from 127.0.0.1 still answer 200; and the UP banner names the public URL.
The supervisor's `WARNING` paths (a missing or invalid `RAILWAY_PUBLIC_DOMAIN`, a missing, short
or malformed password, a bad `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` or `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND`) are not
exercised by the harness, which always sets valid values; the removal of the password file at
shutdown was checked by hand after a `down`. The figures of the first run are in
[Session 3 of the 2026-12-07 report](../reports/2026-12-07.md#session-3-2026-12-07-public-url-for-the-admin-dashboard),
and the run after the fix round of PR #38 is in the
[2026-12-08 report](../reports/2026-12-08.md#session-1-2026-12-08-review-and-fix-round-of-pr-38).

**On Railway, 2026-12-06: the port forward only.** A standard local forward (`ssh -L`) through
the `Host` block that `railway ssh config` wrote reached the API server port inside the running
container: the API server answered HTTP 401, which shows that the forward works. The image
deployed that day did not carry the dashboard.

**On Railway, 2026-12-07.** PR #36 was merged as `99fd1a2`, and `main` `99fd1a2` was deployed to
the existing `control-plane` service as deployment `3b54f47f`. It was the first build of the
image with the `dashboard` binary, the script and `jq`, and the build succeeded. The plane held
no `KubernetesCluster` and no `Workload`, and no cluster was created. Times are UTC.

- **The boot.** Railway reported SUCCESS and the supervisor logged `control plane UP` at
  05:39:14. Its log had `starting dashboard`, `READY: dashboard /healthz`, the start of the
  generator, a work directory under `/dev/shm/control-plane-dashboard.<random>`, and the banner
  line as shown under [How the endpoint works](#how-the-endpoint-works), with port 8096 and
  60 s. There was no dashboard `WARNING`.
- **The page through the SSH forward.** `railway ssh config` wrote the `Host` block
  `railway-control-plane`, and `ssh -N -L 127.0.0.1:8096:127.0.0.1:8096 railway-control-plane`
  opened the forward. Through it:
  - `GET /healthz` answered 200 with `ok`.
  - `GET /` answered 200 with the page (3611 bytes) and the headers named under
    [How the endpoint works](#how-the-endpoint-works). The `Content-Security-Policy` read
    `default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`.
  - A foreign `Host` header got 421, a POST 405 and `/index.html` 404.
  - After the forward was closed, `localhost:8096` no longer answered.

  The page was fetched with curl, not opened in a browser.
- **The page was the empty one.** The generator's log line read `(0 namespaces, 0 clusters,
  0 workloads, 0 pods, 0 clusters could not be read, 0 pod lists could not be read)`.
- **Read inside the container, over SSH.**
  - The listener is on `127.0.0.1:8096` only.
  - The page directory has mode 700 and the page mode 600. The page is on the container's
    overlay filesystem, not on the volume, which is mounted at `/var/lib/control-plane/state`.
  - The generator's work directory in `/dev/shm` has mode 700 and was empty between runs.
  - `/dev/shm` is about 61 MB.
  - `timeout` is GNU coreutils'.
  - `pkill` and `pgrep` are BusyBox v1.37.0's. That `pkill` accepts `-s` (session), so the
    session kill is available in the image. That `pgrep` has no `-g` option, so in the image the
    supervisor's count of leftover processes comes from the session match alone.

The record is in the
[2026-12-07 report](../reports/2026-12-07.md#session-2-2026-12-07-merge-deploy-and-ssh-proof-of-pr-36).

**The public URL on Railway** (2026-12-09, deployment `8347d055` of `main` `e8f80e0`): with
`CONTROL_PLANE_DASHBOARD_PUBLIC=true`, the public listener on port 8096 behind the service's
Railway domain and the loopback listener on 8098 (the live service's overrides of the defaults
8097 and 8096; the domain targets 8096, the live public port), and a sealed `CONTROL_PLANE_DASHBOARD_PASSWORD`,
the boot logged no `WARNING` and its banner named the public URL. From outside, without
credentials, `/healthz` answered 200 and `/` answered 401. The owner then signed in from a browser
as `admin` and saw the page. The lockout has not been exercised on Railway. Record: [2026-12-09 report](../reports/2026-12-09.md).

**On Railway, 2026-12-10** (deployment `d3c005b0`). The page was read from the loopback listener
over `railway ssh` (`127.0.0.1:8098` on that deployment) at each stage of a live test with one
real DOKS cluster in `nyc3` and one `hermes` Workload. Times are UTC. The stages seen:

- the empty plane: "0 namespaces, 0 clusters, 0 workloads, 0 pods";
- the cluster row while DigitalOcean refused the create: "Ready False, Synced True", with no
  reason;
- the Workload row while its pod was unready, with the message "Unready resources: deployment";
- at 22:00:27Z: "1 namespace, 1 cluster, 1 workload, 1 pod", the pod row `1/1 Running`;
- empty again after the teardown.

The generator's read of a real target cluster from inside the plane is thereby shown, for one
healthy cluster. It is still not seen against a real failing target API (credentials, TLS,
timeout). The record is
[Session 6 of the 2026-12-10 report](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard).

**Not proven:**

- **The page in a browser through the SSH forward.** Through the forward it was fetched with curl
  only; through the public URL the owner opened it in a browser on 2026-12-09.
- **The run timeout firing.** No harness check makes a run of the script exceed
  `CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT`, so the stop by `timeout -k 10` and its warning have not been seen.
- **The work directory outside `/dev/shm`.** The fallback to `${CONTROL_PLANE_RUN_DIR}/dashboard/work` has
  not been run: no harness check makes `/dev/shm` unwritable, and on Railway `/dev/shm` was
  writable.
- **A restart of a dashboard process on Railway.** No dashboard process died or was killed
  there. The restart is proven on the harness only, with the 2 s delay. The image's `pkill` was
  read to accept `-s`; a session kill by the supervisor has not been seen in the image.
- **The line about stopped leftover processes.** The supervisor's log line for a sweep that
  stopped leftover processes has not been seen on Railway, and it was not logged in the one
  harness run made since the line exists (2026-12-07). The harness asserts it only when its kill
  catches a `sleep` the generator had just started. In the image the count behind the line comes
  from the session match alone, because BusyBox `pgrep` has no `-g`.
- **`/dev/shm` filling up.** It is about 61 MB on Railway, and the script may hold a pod list of
  up to 20 MiB per cluster there while it reads it. If it fills, runs fail, a `WARNING` is
  logged and the page goes stale. This was not tried.
- **The 60 s default delay, and the back-off beyond two deaths.** The harness restarts with a 2 s
  first delay and sees it double once.
- **How fast the two processes stop at shutdown.** They are stopped with the other processes, and
  are expected to stop at once; this was not measured, and they are not counted in the recommended
  drain window.
- **The public listener's lockout, and its behaviour under a failing generator, have not been
  exercised on Railway.**

## Public URL

**Status and decision.** The owner decided on 2026-12-07 that the admin dashboard gets a public
Railway URL behind HTTP Basic auth, with the user `admin`, one long password set as a Railway
service variable, and TLS terminated at Railway's edge. This reverses the 2026-12-06 decision that
the dashboard would have no public address. The loopback listener and the SSH port forward are
unchanged (see [From the control plane, over SSH](#from-the-control-plane-over-ssh)). The public
listener was proven live on 2026-12-09 (deployment `8347d055`: `/healthz` 200 and `/` 401 from outside, and a browser sign-in by the owner); the lockout has not been exercised on Railway; the rest is asserted by the harness checks and the unit tests of
`cmd/dashboard`.

### Public URL settings

The public listener adds these variables to the control-plane service. They are also in the table
under [Endpoint settings](#endpoint-settings).

| Variable | Default | Meaning |
|----------|---------|---------|
| `CONTROL_PLANE_DASHBOARD_PUBLIC` | `false` | `true` turns the public listener on. `false`, and any other value, leaves it off; a value that is neither `true` nor `false` also logs one `WARNING`. The loopback listener is unaffected. |
| `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` | `8097` | The port the public listener binds and the port the Railway domain must target. From 1024 to 65535, distinct from `CONTROL_PLANE_DASHBOARD_PORT`, not a port the plane uses and outside the function port range. A value that cannot be used turns off the public listener alone, with a `WARNING`; the loopback listener keeps serving. |
| `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND` | `0.0.0.0` | The address the public listener binds on. Only `0.0.0.0` (the image default; Railway's edge needs it) and `127.0.0.1` (what the native harness sets) are accepted. Any other value turns off the public listener alone, with a `WARNING`. Leave it unset on Railway. |
| `CONTROL_PLANE_DASHBOARD_PASSWORD` | none | The password for the user `admin`, at least 16 bytes (counted in bytes, not characters) with no control characters, set as a sealed Railway service variable ([Turning it on](#turning-it-on)). Missing, short or malformed, it disables only the public listener, with a `WARNING`, and the loopback listener keeps serving. |

`RAILWAY_PUBLIC_DOMAIN` is Railway's own variable for the service's public domain, not one set by
hand. When it is empty or not a valid DNS name and `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true`, the supervisor
skips the public listener with a `WARNING`, and the loopback listener keeps serving.

### How the public listener works

When `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true`, the public settings pass the supervisor's checks and
`RAILWAY_PUBLIC_DOMAIN` is a valid DNS name, the supervisor starts the same `dashboard` binary with
a second listener. The flags it adds are `--public-listen
CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT`, `--public-host RAILWAY_PUBLIC_DOMAIN` and
`--password-file ${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password`. The binary refuses the public
listener, and only the public listener, for a malformed public configuration: a listen address that
is not a plain IP literal and port, a host that is not a plain DNS name, or a password file that
cannot be read or is too short. It logs the refusal and serves on the loopback listener alone. A
public port that cannot be bound, or a public listener that stops, is logged the same way and
never ends the process, so the supervisor's restart backoff never takes the SSH path down for a
public-side fault. Only a refused loopback configuration or a usage error (exit status 2) or a
loopback listener or server failure (exit status 1) ends the server.

**The password.** The supervisor reads `CONTROL_PLANE_DASHBOARD_PASSWORD` in `main()` and removes it from the
environment before any component starts, the same path the provider tokens take. Just before the
server starts, `start_dashboard` writes it to `${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password` with
mode 600. The file is in the ephemeral run directory, never on the volume, and it is removed at
shutdown. The server reads its first line once at startup, with a trailing CR/LF stripped, and the
value must be at least 16 bytes with no control character. A value changed in Railway therefore
reaches the listener only after a redeploy, which restarts the container and the server. The
password is passed to the server as a file path only. It is never an argument and never a log line.

**The request path.** The public listener checks the `Host` header first, against the
comma-separated names in `RAILWAY_PUBLIC_DOMAIN`, case-insensitively and with an optional port. A
foreign `Host` gets 421, `/healthz` included. An allowed request for `/healthz` then gets 200 with
`ok`, without a password. Every other path requires HTTP Basic auth with the user `admin` and the
password. A missing password and a wrong password get the same 401 and the same
`WWW-Authenticate` header, so the refusal cannot tell them apart, and the comparison is constant
time.

**The lockout.** After ten failed attempts from one client within ten minutes, the client gets 429
for every request but `/healthz` for five minutes, the right password included, so a correct
guess cannot be told from a wrong one during the lockout; refusals during it are not counted. A
success resets the client's count. Other clients are unaffected: the key is an address a client coming
through Railway's edge cannot choose (below), so such a stranger cannot lock someone else's address
out; a request from the project's private network, which skips the edge, can. A failure
after a lockout has expired starts a fresh ten-minute window. The client key is the last
`X-Forwarded-For` value when present, otherwise the remote address: the last value is the one
Railway's edge appends, assuming exactly one trusted proxy hop in front of the listener; earlier
values come from the client and are ignored. The table holds at most 1024 clients; when it is
full, entries that are not locked out are evicted before locked ones, so flooding it with new keys
does not clear a lockout while unlocked entries remain. The throttle is best-effort and in memory;
it is not the defence, the long password is.

Every public response carries `Strict-Transport-Security: max-age=31536000`, and
the page carries the same Content-Security-Policy and the other headers as the loopback listener.
Requests for an allowed `Host` with accepted credentials answer as in the loopback table under
[How the endpoint works](#how-the-endpoint-works).

TLS ends at Railway's edge. The container speaks plain HTTP on
`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` (`0.0.0.0:8097` in the image) behind it, and
the domain targets exactly that port.

### Turning it on

These steps need the owner's yes at deploy time. None of them was run for this change.

1. In Railway, create a domain for the `control-plane` service that targets
   `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT`. On the CLI:
   `railway domain --port 8097 --service control-plane`. In the dashboard it is the service's
   Settings, then Networking.
2. Set `CONTROL_PLANE_DASHBOARD_PUBLIC=true` as a service variable.
3. Generate the password locally with `openssl rand -base64 24` and paste it into the Railway
   dashboard as `CONTROL_PLANE_DASHBOARD_PASSWORD` (service, Variables, add). Never pass it on a command line
   to `railway variables` or `railway variable set`: the value would land in the process list and
   the shell history.
4. **Seal** `CONTROL_PLANE_DASHBOARD_PASSWORD` in the Railway dashboard (the variable's menu, Seal). A sealed
   variable is write-only: Railway never shows its value again, in the UI, the API or the CLI, and
   the container still receives it. Confirm that the variable shows as sealed before deploying.
   If it was ever saved unsealed, rotate it: set a new value from `openssl rand -base64 24`, seal
   it, and redeploy.
5. Deploy, then open `https://<domain>/` and sign in as `admin`.

A domain created this way changes `RAILWAY_PUBLIC_DOMAIN`, which the container reads at boot, so a
domain added or changed later needs a redeploy. The domain targets exactly one port, so the
Kubernetes API's TCP proxy on 6443 is unaffected. The full deploy sequence is under
[Reaching the admin dashboard over a public URL](../getting-started/deploy-to-railway.md#reaching-the-admin-dashboard-over-a-public-url).

### Security notes for the public URL

- **The page is reachable over the internet behind one shared password.** There is no per-person
  access, and no audit of who viewed the page. Everyone who holds the password is `admin`.
- **The throttle is best-effort.** It keys a client on the last `X-Forwarded-For` value, which
  assumes exactly one trusted proxy hop (Railway's edge) in front of the listener; a request that
  reaches the port without passing the edge, from the project's private network, can set that
  value itself. It is held in memory, so it resets with the container. It caps one client at ten
  guesses per lockout period; the long password is what makes guessing impractical. Someone who
  shares the owner's public address (the same NAT) can lock the owner out for five minutes at a
  time; the SSH port forward still works then.
- **No cap on concurrent connections.** The server limits each connection with its read, header,
  write and idle timeouts, but not the number of connections open at once. A client that opens
  many connections is bounded by those timeouts and by the container's resources only.
- **TLS ends at Railway's edge.** The container speaks HTTP on `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` (`0.0.0.0:8097` in the image),
  so anything in the project's Railway private network can reach the login prompt. It cannot read
  the page without the password.
- **The password must be a sealed variable.** Sealed, it cannot be read back from Railway's UI,
  API or CLI; unsealed, anyone with access to the project's variables can read it. A value that
  was ever saved unsealed is rotated: a new value, sealed, then a redeploy. It is generated
  locally and pasted into the dashboard, never passed on a command line.
- **The password lives in a Railway variable and in the supervisor's exec-time environment block.**
  As with the provider tokens, `unset` does not scrub `/proc/<supervisor pid>/environ`, so that copy
  stays for the life of the container. Only `main()` and `start_dashboard` read the value, and no
  component inherits it.
- **Rotation needs a redeploy.** The server reads the password once at startup, so a changed
  variable reaches it only when the container restarts.
- **`/healthz` is public and unauthenticated.** It answers the fixed body `ok` and reveals nothing
  else.

What the endpoint does not protect against is under [Residual risks](#residual-risks). The run of
this PR is described under
[What is proven for the endpoint](#what-is-proven-for-the-endpoint).

## Security notes

Users of the plane write Workloads, `ProviderConfig`s and Secrets in their namespace, and they
control their target cluster. A kubeconfig and everything a target cluster answers are therefore
untrusted input to this script. This section is the full statement of the rules; the script's
header comment is the summary.

- **The kubeconfig Secret must be in the Workload's own namespace.** A `ProviderConfig` is written
  by the user of its namespace. The admin's read must not reach a Secret that user could not read,
  so a `secretRef` to another namespace is refused before any Secret is requested.
- **A kubeconfig is used only when it holds nothing outside an allow-list.** kubectl obeys a
  kubeconfig, and some of its fields make kubectl do more than connect. The script accepts only
  the fields needed to reach a cluster with inline credentials:

  | Entry | Accepted fields |
  |-------|-----------------|
  | per user | `token`, `client-certificate-data`, `client-key-data` |
  | per cluster | `server`, `certificate-authority-data`, `tls-server-name` |
  | per context | `cluster`, `user`, `namespace` |

  Nothing else is accepted, at the top level either. A kubeconfig with any other field is refused
  and never used for a request; the reasons shown are the `refused:` rows of the table under
  [What the page shows](#what-the-page-shows). The shape of a DigitalOcean kubeconfig (a token, a
  server and CA data; one cluster, one user, one context, `current-context` set) is inside the
  rules. One real kubeconfig, of the DOKS cluster of 2026-12-06, passed them
  (see [What is proven](#what-is-proven)).
- **Every server address is `https://` followed by printable ASCII without blanks.** This holds
  for every cluster entry of the kubeconfig, not only the one that is used.
- **The current context decides which entry is used, and it must be unambiguous.** The allow-list
  covers every entry; this rule pins the one kubectl uses. `current-context` must name exactly one
  context of the kubeconfig, and that context exactly one of its clusters and exactly one of its
  users. A kubeconfig without a `current-context`, with a context that names no cluster or a
  cluster the kubeconfig does not hold, or with a context without a user is refused.
- **The pods are read from the vetted address.** The server of the cluster the current context
  names is passed to kubectl explicitly with the request. The pods are never read from an address
  kubectl would choose itself.
- **The target kubeconfig is held in a private temporary file.** kubectl needs a kubeconfig as a
  file. The script writes it with mode 600 into a directory made with `mktemp -d` (mode 700). The
  directory is made under the first of three places that exists and is writable:
  `$XDG_RUNTIME_DIR`, then `/dev/shm`, then `$TMPDIR` or `/tmp`. The file is removed as soon as
  its cluster was read, and the directory is removed on exit, also after an interrupt. When the
  control plane runs the script, the lookup always ends at the first place: the supervisor sets
  `XDG_RUNTIME_DIR` to a work directory it owns and empties (see
  [How the endpoint works](#how-the-endpoint-works)).
- **The Secret is never shown.** It travels from kubectl to that file through a pipe. It is never
  printed, never an argument of a process and never written to the page.
- **What a cluster can answer is bounded.**
  - A pod list larger than 20 MiB is not read: the cards of that cluster say "response too large",
    the list is deleted without being parsed, and the cluster is not asked again in that run.
    Compression is disabled for the request, so the bytes counted are the bytes received.
  - At most 500 pods are kept and shown per target namespace.
  - At most 64 container statuses are kept per pod.
  - Every string of a pod is cut to 253 characters.
  - Each request is bounded by the timeout.
- **Only the rendered pod fields are kept.** A pod list is reduced to the typed fields the page
  shows (name, timestamps, node, phase, reason, container states and counts). The list as the
  cluster sent it stays in the private directory only until that reduction and is then deleted.
  Nothing else of a pod, such as its environment or its annotations, is kept or shown.
- **Every value is sanitised.** Control and format characters are removed from every value read
  from the plane or a cluster, which includes the characters that reorder displayed text. The
  value is then HTML-escaped.
- **Failure reasons are fixed sentences.** What kubectl prints on stderr is never shown, on the
  page or in the terminal, because it can carry server addresses and request details, and a target
  cluster chooses part of it.
- **The clusters are only read.** The only request the script asks of a target cluster is one
  GET of the pod list per target namespace
  (`kubectl get --raw /api/v1/namespaces/<target namespace>/pods`), which starts at the vetted
  address; a redirect in the answer can add requests (see [Residual risks](#residual-risks)). It
  is a raw read of one path, for which kubectl is expected to need no discovery request and to
  keep no cache about a target cluster. Nothing is written to the plane or to a cluster.
- **The page has no JavaScript and no external asset.** A Content-Security-Policy on the page
  allows inline style only.
- **The page is private.** It is created with mode 600, and it appears complete or not at all. The
  default directory is set to mode 700 on every run. A directory given with `--output` that
  already exists is left as it is; one the script has to create is set to mode 700.

### Residual risks

- **The kubeconfigs are cluster-admin credentials.** Whoever runs the script reads the kubeconfig
  of every cluster on the plane. Run it as the admin only.
- **The server address in a kubeconfig Secret is contacted as written.** It is an `https://`
  address chosen by whoever can write that Secret, and it can be an internal address. The rules
  above narrow the request to that one address and to a kubeconfig that sets no proxy; they do not
  stop the connection. Proxy and kubectl settings in the environment of whoever runs the script
  (`HTTPS_PROXY`, `NO_PROXY` and the like) still apply.
- **Redirects are followed by kubectl.** An answer from that address can lead kubectl to another
  host or to plain `http`, including an address on the admin's own machine or network. Such a
  request is a GET that can carry the credential of that target cluster's kubeconfig. kubectl has
  no setting to turn redirects off, and the script does not prevent it. What limits it:
  - Only the tenant kubeconfig's own credential travels with a redirected request, never the
    plane's. The script never adds the admin's plane kubeconfig to it (a target kubeconfig that is
    itself a plane credential, as on the harness, would be sent).
  - A response is used only if it parses as a JSON pod list, and then only through the typed
    projection and the escaping described above. A redirected response therefore cannot
    realistically reach the page.
  - The request is a blind GET: whoever caused it does not see the answer.
- **The size cap is on what the script reads, not on what kubectl holds.** The 20 MiB cap counts
  the bytes as received, with compression disabled. kubectl holds a response in memory while it
  reads it; that is bounded by the timeout and by the machine's memory, not by the cap.
- **A response that stalls was not tested.** The timeout is expected to end a request whose body
  stops after the headers; no test produces that case.
- **The page lists cluster endpoints and pod names.** Keep it local and out of git. The default
  location is under the git-ignored `.work/`; a path given with `--output` is the admin's to
  protect.
- **A SIGKILL can leave the temporary directory behind**, with a kubeconfig in it if one was in
  use. It is named `admin-dashboard.XXXXXXXX` under the first of the three places above that
  exists and is writable. Remove it by hand after a kill.

**When the control plane runs the script itself**
([From the control plane, over SSH](#from-the-control-plane-over-ssh); merged and deployed on
2026-12-07), every risk above still holds, and the script now runs unattended, every interval,
inside the plane's container instead of on the admin's machine. That changes where the risks land:

- **Whoever can SSH into the service can read the page.** That is anyone with a Railway SSH key
  registered with an account that has access to the service. Such a person can already read the
  plane's admin kubeconfig inside the container, and the service's variables, so the endpoint
  gives them nothing they did not have. It is still one more place where the data is.
- **Every process inside the container can read the page over loopback.** The loopback listener
  is unauthenticated. The page file is mode 600, but that port answers any local client. The
  public listener has one password, which any process in the container can also read from
  `${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password` while the server runs.
- **Anyone on the internet can reach the public login prompt.** With the public listener on, the
  page is reachable without SSH, behind one shared password (see
  [Security notes for the public URL](#security-notes-for-the-public-url)).
- **The page holds data of every tenant.** The generator runs over all namespaces: the page lists
  the cluster endpoints, the namespaces and the pod names of every user of the plane.
- **The addresses a target cluster can make kubectl contact are now the container's.** The server
  address in a kubeconfig Secret, and any redirect a target cluster answers with, are followed
  from inside the control-plane container. The realistic targets are plaintext services on the
  container's loopback and on the Railway private network. As above, such a request is a blind
  GET that can carry the credential of that target cluster's kubeconfig, never the plane's own,
  and its response reaches the page only if it parses as a JSON pod list. The script does not
  prevent the request. Inside the plane the run is unattended, so a tenant can trigger it at no
  cost: a Workload, a `ProviderConfig` and a kubeconfig Secret in the tenant's namespace are
  enough, and the next run follows them.
- **The generator can read every cluster's kubeconfig.** Its identity is read-only on the plane
  since 2026-12-09, but the page needs each target cluster's kubeconfig, and those are admin
  credentials for the target clusters. Its environment is emptied to `PATH`, `HOME`, `KUBECTL`,
  `XDG_RUNTIME_DIR` and, when they are set, `ADMIN_DASHBOARD_REQUEST_TIMEOUT` and `GOMEMLIMIT`, so
  no other variable of the supervisor reaches the script or kubectl.
- **The kubeconfigs are read on every run.** The generator reads the kubeconfig Secret of every
  cluster each interval and holds one at a time in a private temporary file inside the container.
  - The file is in the supervisor's work directory: on tmpfs under `/dev/shm`, or on the
    container's ephemeral disk when `/dev/shm` is not writable, never on the volume.
  - A run that is killed cannot remove its own directory. It is removed for it: by the generator
    loop after every run, and by the supervisor when it finds the generator dead (within one 5 s
    tick), again before the restart, and at shutdown.
  - What remains: a supervisor that is itself killed with SIGKILL removes nothing, and a
    kubeconfig is left only if a run was in flight at that moment. In a container the tmpfs and
    the run directory go with the container.

## What is proven

**On the native harness.** `hack/native-cluster.sh verify` has five checks for the script, in its
Workload probe. Four run the script against the harness plane: they prove the path through the
`ProviderConfig`, the Secret, the allow-list and the current-context rule end to end, the raw pod
read at the vetted address, and one pod row, of a Pod that stays `Pending` because the plane has
no scheduler. The page check passes only when the summary line ends in
`0 clusters could not be read, 0 pod lists could not be read`. The fifth runs the script's
self-test: cases of failure and refusal against a stub kubectl with canned fake answers, not
against a real cluster. The self-test derives its cases from the files of
`hack/fixtures/admin-dashboard/cases/` (17 cases on 2026-12-06), and it fails when a case file has
no expectations or expectations have no case file.

What each check asserts is in step 8 of
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md). The self-test cases
and what the rendering fixtures must show are in
[`hack/fixtures/admin-dashboard/README.md`](../../hack/fixtures/admin-dashboard/README.md). The
runs and their results are recorded in the
[2026-12-06 report](../reports/2026-12-06.md#session-3-2026-12-06-admin-dashboard-script).

**On the Railway-hosted plane, once, empty.** On 2026-12-06, after `main` `d0b4f68` was deployed
(deployment `21e070ea`), the script was run against the live plane with the external admin
kubeconfig. The plane held no `KubernetesCluster` and no `Workload`. The script exited with
status 0, wrote the page with mode 600 and printed the summary "0 namespaces, 0 clusters,
0 workloads, 0 pods, 0 clusters could not be read, 0 pod lists could not be read". This shows
the script reading the live plane and writing the empty page; it says nothing about target
clusters. The run is recorded in the
[2026-12-06 report](../reports/2026-12-06.md#session-4-2026-12-06-deploy-of-main-and-read-back).

**On the Railway-hosted plane, once, with one real DOKS cluster.** Later on 2026-12-06, the same
plane (deployment `21e070ea`) held one `KubernetesCluster` (DigitalOcean, region `sfo3`,
`s-1vcpu-2gb`, one node) and one `manifests` Workload on it, a Deployment of two replicas. The
script was run with the external admin kubeconfig:

- It exited with status 0 and printed the summary "1 namespace, 1 cluster, 1 workload, 2 pods,
  0 clusters could not be read, 0 pod lists could not be read".
- The page had two pod rows, both `Running`. They were read from the DOKS cluster through the
  `ProviderConfig` and its kubeconfig Secret, with the raw pod read.
- The cluster row had one DigitalOcean console link.
- The page had mode 600 and held no kubeconfig material, and no temporary directory was left.

This is one run against one healthy cluster. The run is recorded in the
[2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean).

**The endpoint inside the control plane** has its own list:
[What is proven for the endpoint](#what-is-proven-for-the-endpoint).

**Not proven:**

- **More than one real cluster, and any cloud's API server other than one DOKS cluster.** The raw
  pod read is proven against the harness plane's own API server and against that one DOKS
  cluster; the self-test's stub answers it from a file.
- **Redirects and stalled responses.** See [Residual risks](#residual-risks).
- **No discovery, no cache, bytes as received.** That the raw read makes no discovery request and
  writes no cache, and that the cap counts the bytes as the server sent them, rests on how kubectl
  is documented to behave and on the reads above. No test observes the requests kubectl makes.
- **A pod status other than `Running` and `Pending` from a real read.** The harness row is
  `Pending` and the two DOKS rows were `Running`. The other statuses were rendered from canned
  data only.
- **The failure reasons against real failures.** The self-test feeds the script the text a stub
  prints. A real expired credential, a real timeout and a real TLS error have not been seen, and
  the live run of 2026-12-06 had no failing cluster; the 2026-12-10 run showed a cluster that was
  still being created, not a failing target API.
- **The line for pods beyond the 500-pod cap.** No test produces it.
- **Any jq other than 1.8.2.**

## Limits

- **A snapshot.** The page does not refresh itself. Run the script again. The page the control
  plane serves is rewritten every interval, and the browser still has to reload it.
- **Pods by namespace, not by Workload.** See [Shared target namespaces](#shared-target-namespaces).
- **Sequential reads.** N unreachable clusters cost about N times the timeout.
- **No logs, no events, no exec.** For those, use `kubectl` or k9s with the cluster's kubeconfig
  ([KubernetesCluster, Credentials](kubernetescluster.md#credentials)), or the cluster's page on
  DigitalOcean, which the Console column links to.
- **No metrics.** Per-cluster metrics are not decided ([roadmap](../roadmap.md)).
- **DigitalOcean only for the Console link**, as for `KubernetesCluster` itself.
- **Admin only.** A live service that others could open, with per-person access, is deferred,
  because the credential it would hold reads cluster-admin kubeconfigs. Such a service would reuse
  the data contract of this script (the resolution path above and the fixed reasons), not its bash.
  The endpoint inside the control plane is not that service. Its loopback listener has no public
  address and is unauthenticated, and only someone with SSH access to the plane reaches it. Its
  public listener, decided on 2026-12-07, is reachable over the internet but behind one shared
  password for `admin`, with no per-person access and no audit (see
  [Security notes for the public URL](#security-notes-for-the-public-url)).
