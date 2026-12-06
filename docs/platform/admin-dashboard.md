# Admin dashboard

The admin dashboard is one static HTML page that shows what the control plane holds: every
[`KubernetesCluster`](kubernetescluster.md), the [`Workload`](workload.md)s on each cluster, and the
pods of each Workload's target namespace. It is grouped by plane namespace, one per user. A script,
[`hack/admin-dashboard.sh`](../../hack/admin-dashboard.sh), writes the page when the admin runs it.

It is for the admin of the plane only, run on the admin's own machine with the plane's admin
kubeconfig. It is not a service: nothing is deployed, there is no login, and no new credential is
created. It is not a kind either; it only reads the two product APIs that the
[Platform APIs overview](overview.md) describes. The `kubectl get` columns of those two kinds
([KubernetesCluster](kubernetescluster.md#kubectl-columns), [Workload](workload.md#kubectl-columns))
are the other half of the same monitoring aid, and the cluster and Workload fields on the page
mirror those columns.

**Proof status.** The script is proven on the native harness and by its own self-test against a
stub kubectl. It has never been run against the Railway-hosted plane or a real DOKS cluster. See
[What is proven](#what-is-proven); whether it is merged is on the [roadmap](../roadmap.md).

## Requirements

- `bash`, `kubectl` and `jq`, and GNU coreutils (as the rest of `hack/` uses). jq 1.6 or later is
  believed to work; tested with 1.8.2.
- The plane's admin kubeconfig. How to download it is in
  [Deploy the control plane to Railway](../getting-started/deploy-to-railway.md#the-first-deploy-with-the-cli).
- A network path from the admin's machine to the plane and to the API endpoint of every target
  cluster.

## Running it

```console
hack/admin-dashboard.sh --kubeconfig .work/kubeconfig-external
```

The script prints one line with the path of the page and the totals, in this form:

```
admin dashboard: <repo>/.work/admin-dashboard/index.html (1 namespace, 1 cluster, 2 workloads, 3 pods, 0 clusters could not be read)
```

Open the file in a browser. The page is a snapshot: run the script again to refresh it.

| Flag | Default | Meaning |
|------|---------|---------|
| `--kubeconfig FILE` | `$KUBECONFIG`, then kubectl's default | The plane's admin kubeconfig. |
| `--output FILE` | `.work/admin-dashboard/index.html` under the repository root | The page, created with mode 600. `.work` is git-ignored. |
| `--namespace NS` | all namespaces that hold a `KubernetesCluster` or a `Workload` | Only this plane namespace. Repeatable. |
| `--help` | | The usage text. |

Three environment variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `KUBECTL` | `kubectl` | The kubectl binary. |
| `ADMIN_DASHBOARD_REQUEST_TIMEOUT` | `10s` | The `--request-timeout` of every read, on the plane and on a target cluster. |
| `ADMIN_DASHBOARD_FIXTURE_DIR` | unset | A rendering test: canned JSON from this directory is read instead of a plane. See [Fixture mode](#fixture-mode). |

| Exit status | When |
|-------------|------|
| 0 | The page was written. This includes a run in which some target clusters could not be read. |
| 1 | Any other failure: the plane could not be read, the file given with `--kubeconfig` is unreadable, `jq` or `kubectl` is missing, or a write or the rendering failed. No partial page is left under the final name. |
| 2 | A usage error. |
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
| `the value of Secret <namespace>/<name> key <key> is not a kubeconfig` | kubectl cannot parse it, or it names no cluster. |
| `refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)` | See [Security notes](#security-notes). |
| `refused: the server of the kubeconfig is not an https:// address` | As above. |
| `refused: the kubeconfig has a user field outside the allow-list (token, client-certificate-data, client-key-data)` | As above. |
| `refused: the kubeconfig has a context field outside the allow-list (cluster, user, namespace)` | As above. |
| `refused: the kubeconfig has a top-level field outside the allow-list (preferences or extensions content)` | As above. |
| `the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)` | For example after the cluster's credentials expired. |
| `the TLS certificate of the cluster API was not accepted` | |
| `the cluster API did not answer within <timeout>` | |
| `the cluster API could not be reached` | |
| `response too large` | The pod list is larger than 20 MiB. It is not parsed. |

Reasons that affect only the cards of one target namespace. The cluster is not counted as unread,
and its other target namespaces are still read.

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
3. The kubeconfig is checked against the allow-list in the [Security notes](#security-notes).
4. The script lists the pods of the Workload's target namespace on that cluster with that
   kubeconfig. The target namespace is `status.targetNamespace`, then `spec.targetNamespace`, then
   the Workload's name.

Because it goes through the `ProviderConfig`, the same path works for a cluster the plane created
and for the harness, where the `ProviderConfig` points back at the plane itself.

**What is read per cluster.** From the plane, the `ProviderConfig` and its Secret. From the
cluster, one `kubectl get pods` per target namespace. Each of these reads is bounded by the
timeout. The Workloads are walked cluster by cluster, so one target kubeconfig exists at a time.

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
  | per cluster | `server` (must be `https://`), `certificate-authority-data`, `tls-server-name` |
  | per context | `cluster`, `user`, `namespace` |

  Nothing else is accepted, at the top level either. A kubeconfig with any other field is refused
  and never used for a request; the reasons shown are the `refused:` rows of the table under
  [What the page shows](#what-the-page-shows). The shape of a DigitalOcean kubeconfig (a token, a
  server and CA data) is inside the list; that has not been checked against a real one.
- **The target kubeconfig is held in a private temporary file.** kubectl needs a kubeconfig as a
  file. The script writes it with mode 600 into a directory made with `mktemp -d` (mode 700, under
  `$XDG_RUNTIME_DIR`, else `/dev/shm`, else `$TMPDIR` or `/tmp`). The file is removed as soon as
  its cluster was read, and the directory is removed on exit, also after an interrupt.
- **The Secret is never shown.** It travels from kubectl to that file through a pipe. It is never
  printed, never an argument of a process and never written to the page.
- **What a cluster can answer is bounded.**
  - A pod list larger than 20 MiB is not read: the card says "response too large" and the list is
    deleted without being parsed.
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
- **The clusters are only read.** The only request the script makes to a target cluster is
  `kubectl get pods`, one per target namespace. Nothing is written to the plane or to a cluster.
- **The page has no JavaScript and no external asset.** A Content-Security-Policy on the page
  allows inline style only.
- **The page is private.** It is created with mode 600, and it appears complete or not at all. The
  default directory is set to mode 700 on every run; a directory given with `--output` is left as
  it is.

### Residual risks

- **The kubeconfigs are cluster-admin credentials.** Whoever runs the script reads the kubeconfig
  of every cluster on the plane. Run it as the admin only.
- **The server address in a kubeconfig Secret is contacted as written.** A user who can write that
  Secret chooses the host the admin's machine connects to, and that can be an internal address.
  kubectl follows redirects. The allow-list narrows this to an `https://` address and to a
  kubeconfig that sets no proxy; it does not stop the connection.
- **kubectl's own use of memory is not capped by size.** The 20 MiB cap applies to what the script
  reads from kubectl. What kubectl holds while it receives a response, and the discovery requests
  it makes before listing, are bounded by the timeout only.
- **The page lists cluster endpoints and pod names.** Keep it local and out of git. The default
  location is under the git-ignored `.work/`; a path given with `--output` is the admin's to
  protect.
- **A SIGKILL can leave the temporary directory behind**, with a kubeconfig in it if one was in
  use. It is named `admin-dashboard.XXXXXXXX` under the first of the three places above that
  exists. Remove it by hand after a kill.

## What is proven

**On the native harness.** `hack/native-cluster.sh verify` has five checks for the script, in its
Workload probe. Four run the script against the harness plane: they prove the path through the
`ProviderConfig`, the Secret and the allow-list end to end, and one pod row, of a Pod that stays
`Pending` because the plane has no scheduler. The fifth runs the script's self-test: 13 cases of
failure and refusal against a stub kubectl with canned fake answers, not against a real cluster.

What each check asserts is in step 8 of
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md). The self-test cases
and what the rendering fixtures must show are in
[`hack/fixtures/admin-dashboard/README.md`](../../hack/fixtures/admin-dashboard/README.md). The
runs and their results are recorded in the
[2026-12-06 report](../reports/2026-12-06.md#session-3-2026-12-06-admin-dashboard-script).

**Not proven:**

- **Nothing live.** The script has never been run against the Railway-hosted plane or a real DOKS
  cluster.
- **A row from a running pod.** The one pod row that was read from a plane is `Pending`. The other
  statuses were rendered from canned data only.
- **The failure reasons against real failures.** The self-test feeds the script the text a stub
  prints. A real expired credential, a real timeout and a real TLS error have not been seen.
- **The line for pods beyond the 500-pod cap.** No test produces it.
- **Any jq other than 1.8.2.**

## Limits

- **A snapshot.** The page does not refresh itself. Run the script again.
- **Pods by namespace, not by Workload.** See [Shared target namespaces](#shared-target-namespaces).
- **Sequential reads.** N unreachable clusters cost about N times the timeout.
- **No logs, no events, no exec.** For those, use `kubectl` or k9s with the cluster's kubeconfig
  ([KubernetesCluster, Credentials](kubernetescluster.md#credentials)), or the cluster's page on
  DigitalOcean, which the Console column links to.
- **No metrics.** Per-cluster metrics are not decided ([roadmap](../roadmap.md)).
- **DigitalOcean only for the Console link**, as for `KubernetesCluster` itself.
- **Admin only.** A live service that others could open is deferred, because the credential it
  would hold reads cluster-admin kubeconfigs. Such a service would reuse the data contract of this
  script (the resolution path above and the fixed reasons), not its bash.
