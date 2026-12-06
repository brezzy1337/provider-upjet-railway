# Admin dashboard

The admin dashboard is one static HTML page that shows what the control plane holds: every
[`KubernetesCluster`](kubernetescluster.md), the [`Workload`](workload.md)s on each cluster, and the
pods of each Workload. It is grouped by plane namespace, one per user. A script,
[`hack/admin-dashboard.sh`](../../hack/admin-dashboard.sh), writes the page when the admin runs it.

It is for the admin of the plane only, run on the admin's own machine with the plane's admin
kubeconfig. It is not a service: nothing is deployed, there is no login, and no new credential is
created. It is not a kind either; it only reads the two product APIs that the
[Platform APIs overview](overview.md) describes. The `kubectl get` columns of those two kinds
([KubernetesCluster](kubernetescluster.md#kubectl-columns), [Workload](workload.md#kubectl-columns))
are the other half of the same monitoring aid.

**Proof status.** Built on 2026-12-06 on the branch `phase-3/admin-dashboard`. It is not merged.
It is proven on the native harness and from fake fixtures only. It has never been run against the
Railway-hosted plane or a real DOKS cluster, so a real cluster row with its pods has not been seen.
See [What is proven](#what-is-proven).

## Requirements

- `bash`, `kubectl` and `jq` 1.6 or later, and GNU coreutils. Tested with jq 1.8.2 only.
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

Two environment variables: `KUBECTL` names the kubectl binary, and
`ADMIN_DASHBOARD_REQUEST_TIMEOUT` is the `--request-timeout` of every read (default `10s`).

| Exit status | When |
|-------------|------|
| 0 | The page was written. This includes a run in which some target clusters could not be read. |
| 1 | The plane itself could not be read, or `jq` or `kubectl` is missing. Nothing is written. |
| 2 | A usage error. |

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
`Ready` condition is shown too.

**The pod table.** Inside each card, one row per pod of the Workload's target namespace, in the
style of k9s: pod name, ready containers (for example `1/2`), status, restarts, age and node. The
status is close to kubectl's `STATUS` column: the pod's phase, replaced by the reason of the first
container that is waiting or terminated (`CrashLoopBackOff`, for example), by a failed init
container, or by `Terminating`.

**A cluster that is not a `KubernetesCluster` of this plane.** A Workload whose `clusterRef` matches
no `KubernetesCluster` in its namespace is shown under a group of that name, marked "not a
KubernetesCluster of this plane". This is the case for a cluster that was not created through the
plane and whose `ProviderConfig` was written by hand. Such a group has no row in the clusters table.

**Pods unavailable.** A cluster that cannot be read does not end the run. Its cards say `pods
unavailable:` followed by one of a fixed set of reasons, and the totals count the cluster as one
that could not be read. The reasons name:

- a `ProviderConfig` that is missing, unreadable, or does not take its credentials from a Secret;
- a kubeconfig Secret that is missing, unreadable, has no such key, or does not hold a kubeconfig;
- a kubeconfig that was refused (see [Security notes](#security-notes));
- credentials the cluster refused (Unauthorized, for example after the cluster's credentials
  expired) or that may not list pods (Forbidden);
- a TLS certificate that was not accepted;
- a cluster API that did not answer within the timeout, or could not be reached;
- a `clusterRef` or target namespace that is not a valid name.

A cluster that failed once is not asked again in the same run, so an unreachable cluster costs one
timeout, not one per Workload.

**Empty states.** A plane with no `KubernetesCluster` and no `Workload` gives a page that says so,
and names the selected namespaces when `--namespace` was given. A namespace with Workloads and no
cluster, with clusters and no Workloads, a cluster with no Workloads and a Workload with no pods
each get one line that says so.

## How the pods are found

The plane does not know pods. For each Workload the script follows the same path the plane's own
providers use:

1. `spec.clusterRef.name` names a namespaced `ProviderConfig` of `kubernetes.m.crossplane.io` in
   the Workload's namespace. A `KubernetesCluster` composes it
   ([KubernetesCluster](kubernetescluster.md)).
2. That `ProviderConfig`'s `spec.credentials.secretRef` names the Secret and the key that hold the
   target cluster's kubeconfig.
3. The script lists the pods of the Workload's target namespace on that cluster with that
   kubeconfig. The target namespace is `status.targetNamespace`, then `spec.targetNamespace`, then
   the Workload's name.

Because it goes through the `ProviderConfig`, the same path works for a cluster the plane created
and for the harness, where the `ProviderConfig` points back at the plane itself. The Workloads are
read cluster by cluster, so one target kubeconfig exists at a time.

## Security notes

The script's header comment is the full statement; this is the summary.

- **The target kubeconfig is held in a private temporary file.** kubectl needs a kubeconfig as a
  file. The script writes it with mode 600 into a directory made with `mktemp -d` (mode 700, under
  `$XDG_RUNTIME_DIR`, else `/dev/shm`, else `$TMPDIR` or `/tmp`). The file is removed as soon as
  its cluster was read, and the directory is removed on exit, also after an interrupt.
- **The Secret is never shown.** It travels from kubectl to that file through a pipe. It is never
  printed, never an argument of a process and never written to the page.
- **A kubeconfig that would run a command or read a local file is refused** before it is used:
  `exec`, `auth-provider`, `tokenFile`, and a client certificate or key given by path.
- **Failure reasons are fixed sentences.** What kubectl prints on stderr is never shown, on the
  page or in the terminal, because it can carry server addresses and request details.
- **The clusters are only read.** The one request per Workload is `kubectl get pods`, bounded by
  the timeout. Nothing is written to the plane or to a cluster.
- **The page has no JavaScript and no external asset.** Every value read from the plane or a
  cluster is HTML-escaped, and a Content-Security-Policy on the page allows inline style only.
- **The page is private.** It is created with mode 600, and it appears complete or not at all. The
  default directory is set to mode 700 on every run; a directory given with `--output` is left as
  it is.

### Residual risks

- **The kubeconfigs are cluster-admin credentials.** Whoever runs the script reads the kubeconfig
  of every cluster on the plane. Run it as the admin only.
- **The server address in a kubeconfig Secret is contacted as written.** A tenant who can write
  that Secret can make the admin's machine connect to a host of their choosing. The refusal above
  stops a command or a local file read; it does not stop the connection.
- **The page lists cluster endpoints and pod names.** Keep it local and out of git. The default
  location is under the git-ignored `.work/`; a path given with `--output` is the admin's to
  protect.
- **A SIGKILL can leave the temporary directory behind**, with a kubeconfig in it if one was in
  use. It is named `admin-dashboard.XXXXXXXX` under the first of the three places above that
  exists. Remove it by hand after a kill.

## What is proven

**On the native harness.** `hack/native-cluster.sh verify` runs the script against the plane in its
Workload probe, with four checks:

- The script exits 0.
- The page holds the probe namespace and the cards of the `manifests`, `hermes` and `openclaw`
  Workloads under the cluster group `local`, marked as not a `KubernetesCluster` of this plane.
  Every card's pods were read, and 0 clusters could not be read.
- Neither the page nor the script's output holds kubeconfig material, and no temporary kubeconfig
  directory is left.
- The page has mode 600.

The full run with the fake tokens on the branch, on 2026-12-06: 237 PASS, 0 FAIL, 2 SKIP. Before
the change it was 233 PASS, 0 FAIL, 2 SKIP. The two SKIPs are the opt-in live rounds.

**From fake fixtures, without a plane.** With `ADMIN_DASHBOARD_FIXTURE_DIR` set, the script
replaces every kubectl read with canned JSON
([`hack/fixtures/admin-dashboard/`](../../hack/fixtures/admin-dashboard/README.md)). Checked on
2026-12-06 with jq 1.8.2:

- two namespaces are rendered;
- a cluster whose ID is a UUID gets its DigitalOcean link, and one whose ID is not gets none;
- the pod statuses `Running`, `CrashLoopBackOff` and `Pending` are shown;
- unreadable clusters give "pods unavailable" cards;
- an empty plane gives the empty page;
- hostile values are HTML-escaped, and an endpoint that is not `http` or `https` is not a link;
- a usage error exits 2;
- an unreachable plane exits 1 and writes nothing.

The fixture mode calls no kubectl and resolves no kubeconfig, so it does not exercise the
`ProviderConfig`, Secret and kubeconfig path. The harness check is what runs that path.

**Not proven:**

- **Nothing live.** The script has never been run against the Railway-hosted plane or a real DOKS
  cluster. The live plane holds no cluster and no Workload, so a real cluster row with its pods has
  not been seen.
- **A pod row read from a plane.** On the harness the target cluster is the plane itself, which
  has no scheduler and no kubelet. No check requires a pod row: a card that says "No pods" passes
  like one with a pod table. The pod rows were rendered from the fixtures only.
- **The failure reasons against real failures.** The script sorts what kubectl reports into the
  fixed reasons by matching its text. That matching has not been tested against a real expired
  credential, a real timeout or a real TLS error.
- **Any jq other than 1.8.2.** The script needs 1.6 or later.

## Limits

- **A snapshot.** The page does not refresh itself. Run the script again.
- **No logs, no events, no exec.** For those, use `kubectl` or k9s with the cluster's kubeconfig
  ([KubernetesCluster, Credentials](kubernetescluster.md#credentials)), or the cluster's page on
  DigitalOcean, which the Console column links to.
- **No metrics.** Per-cluster metrics are not decided ([roadmap](../roadmap.md)).
- **DigitalOcean only for the Console link**, as for `KubernetesCluster` itself.
- **Admin only.** A live service that others could open is deferred, because the credential it
  would hold reads cluster-admin kubeconfigs.
