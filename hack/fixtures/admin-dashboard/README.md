# admin-dashboard fixtures

Two ways to test `hack/admin-dashboard.sh` without a plane. Both use fake data only.

| What | Tests | Run by |
|------|-------|--------|
| The three JSON files of this directory, through `ADMIN_DASHBOARD_FIXTURE_DIR` | The rendering: what the page shows, the escaping, the links. The script calls no `kubectl` and resolves no kubeconfig. | By hand (below). |
| `selftest.sh`, with `kubectl-stub.sh` and `cases/` | The failure and refusal paths: the ProviderConfig, Secret and kubeconfig path, the allow-list, the limits, the fixed reasons. | By hand, and by `hack/native-cluster.sh verify` as one check (`hack/fixtures/workload/README.md`, step 8). |

`hack/native-cluster.sh verify` also runs the script against the harness plane; that is the only
place the script talks to a real API server.

Every value here is fake: the hosts end in `.invalid`, the cluster ID is
`00000000-0000-4000-8000-0000000000aa`, and every credential-shaped field under `cases/` holds
the literal `FAKE`. Keep it that way. A real kubeconfig or token has no place in this directory.

## The rendering fixtures

```sh
ADMIN_DASHBOARD_FIXTURE_DIR=hack/fixtures/admin-dashboard hack/admin-dashboard.sh
# stderr: admin-dashboard: WARNING: ADMIN_DASHBOARD_FIXTURE_DIR is set; the page shows FIXTURE DATA, NOT THE PLANE (hack/fixtures/admin-dashboard)
# stdout: admin dashboard: <repo>/.work/admin-dashboard/index.html (FIXTURE DATA, NOT THE PLANE; 2 namespaces, 2 clusters, 6 workloads, 3 pods, 2 clusters could not be read, 1 pod list could not be read)
```

The summary line always ends in both counts: clusters that could not be read as a whole, and
pod lists (one target namespace of a cluster that did answer) that could not be read. Only
`0 clusters could not be read, 0 pod lists could not be read` means every pod list was read.

In this mode the three files stand for the script's three kinds of read, and the page says so:
a banner at the top (`data-fixture="true"`, "FIXTURE DATA, NOT THE PLANE"), the same words in the
page title and in the summary line, and a warning on stderr. A page made this way cannot pass
for the plane's.

| File                      | Stands for | What is in it |
|---------------------------|------------|---------------|
| `kubernetesclusters.json` | `kubectl get kubernetesclusters.platform.railway.crossplane.io -A -o json` | `user-alice/demo-cluster` (region `sfo3`, Ready, a UUID `clusterId`, so the DigitalOcean link is rendered) and `user-bob/pending-cluster` (region `nyc1`, not Ready, a `clusterId` that is not a UUID and carries markup, so no link). |
| `workloads.json`          | `kubectl get workloads.platform.railway.crossplane.io -A -o json` | Four in `user-alice` on `demo-cluster`: `agent` (hermes, https endpoint, `publish: published`), `tools` (manifests), `charts` (helm, no pods), `two-lines` (a `status.targetNamespace` that is not a namespace name and a two-line endpoint whose first line is `javascript:`). Two in `user-bob`: `gateway` (openclaw, `clusterRef` `gone-cluster`, which is no KubernetesCluster) and `hostile` (a `javascript:` endpoint, `<script>` in `status.publish`, markup in the Ready message). |
| `pods.json`               | `kubectl get --raw /api/v1/namespaces/<target namespace>/pods` on each target cluster | An object keyed `<namespace>/<clusterRef>/<target namespace>`. A value is a pod list or `{"error": "<reason>"}`, which stands for a cluster that could not be read. Pods: one `Running` 1/1, one `CrashLoopBackOff` 1/2 with 18 restarts, one `Pending` with no node; an empty list; two errors (one carries markup). |

What a run must show (checked by hand with `grep` on 2026-12-06, jq 1.8.2):

- exit 0, the warning on stderr, and the summary line above;
- the banner: `data-fixture="true"` and "FIXTURE DATA, NOT THE PLANE" on the page;
- both namespaces, `sfo3`, and one DigitalOcean link, for the UUID cluster only;
- the three pod rows with `data-status` `Running`, `CrashLoopBackOff` and `Pending`;
- `pods unavailable:` on three cards (two unreadable clusters, and one invalid target namespace,
  which is the 1 pod list of the summary line);
- `gone-cluster` marked "not a KubernetesCluster of this plane";
- the markup escaped (`&lt;script&gt;`), no `<script` and no `<img` in the page;
- no `href="javascript:`: both `javascript:` endpoints are plain text, the two-line one included
  (the link test anchors on the whole string, not on a line);
- the page with mode 600 in a directory of mode 700.

## The self-test

```sh
hack/fixtures/admin-dashboard/selftest.sh
# ok cluster-not-ready
# ... one line per case, `ok <case>` or `not ok <case>: <why>`
# selftest: 17 cases run, all ok
# exit status 1 if any failed
```

The cases are the files of `cases/`, run in file-name order; nothing lists them a second time.
The expectations of `cases/<a-b>.json` are the function `t_<a_b>` in `selftest.sh`. A file
without a function, or a function without a file, fails the self-test, so a case can neither be
added without expectations nor drop out of the run unnoticed.

`kubectl-stub.sh` stands in for `kubectl` (the script takes it through `KUBECTL=`). It answers
each read from `cases/<case>.json`, chosen by `ADMIN_DASHBOARD_STUB_CASE`, and opens no
connection of any kind. The layout of a case file is described at the top of the stub. With
`ADMIN_DASHBOARD_STUB_LOG` set it writes one line per request (the kind of read and the object's
name, never a value), which is how a case asserts that a read was not made, or made once.

The pod read the stub answers is the one the script makes: `get --raw
/api/v1/namespaces/<namespace>/pods` with `--server=<the address the script vetted>`. It logs
that read as `get pods <server host>/<namespace>`, which is what "`get pods`" means in the table
below. A pod read in the old form (`get pods`), or without `--server`, is an error of the stub;
it logs every such error and the self-test fails the case.

`SELFTEST_KUBECTL=<a real kubectl>` makes the stub hand `kubectl config view` to that binary.
`config view` only parses the kubeconfig file, so nothing is contacted, and the allow-list is
then tested on what kubectl really prints. `verify` passes the harness's kubectl this way.
Without it the stub imitates that output.

For every case the script must exit 0, must leave nothing in its kubeconfig directory, the stub
must have logged no error, and neither the page nor its output may contain `FAKE` (so no canned
credential and nothing the stub "printed" on stderr was forwarded). Then, per case (every "N
clusters could not be read" below is asserted together with the pod-list count that follows it
in the summary line, 0 unless stated):

| Case | Canned situation | Must show |
|------|------------------|-----------|
| `unauthorized` | The cluster answers `Unauthorized`. | "the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)"; 1 cluster could not be read. |
| `timeout` | Two Workloads, two target namespaces, one cluster that times out. | "the cluster API did not answer within 10s" on the cards; one `get pods` only (a timeout is paid once per cluster). |
| `kubeconfig-exec` | The user entry has `exec`. | "refused: the kubeconfig has a user field outside the allow-list (token, client-certificate-data, client-key-data)"; no `get pods`. |
| `kubeconfig-ca-path` | The cluster entry has `certificate-authority` (a path). | "refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)"; no `get pods`. |
| `kubeconfig-proxy-url` | The cluster entry has `proxy-url`. | The same cluster reason; no `get pods`. |
| `kubeconfig-http-server` | `server` is `http://`. | "refused: the server of the kubeconfig is not an https:// address"; no `get pods`. |
| `kubeconfig-no-current-context` | Every entry is inside the allow-list, but there is no `current-context`. | "refused: the kubeconfig has no current context that names one of its clusters and one of its users"; one `config view`, no `get pods`; 1 cluster could not be read. |
| `kubeconfig-context-no-cluster` | The current context names no cluster. | The same current-context reason; no `get pods`. |
| `kubeconfig-context-missing-cluster` | The current context names a cluster the kubeconfig does not hold. | The same current-context reason; no `get pods`. |
| `kubeconfig-context-no-user` | The current context names no user. | The same current-context reason; no `get pods`. |
| `secret-other-namespace` | The ProviderConfig names a Secret of another namespace, which exists and would work. | "refused: the kubeconfig Secret is outside the Workload's namespace"; no `get secret`, no `config view`, no `get pods`. |
| `missing-key` | The Secret lacks the key the ProviderConfig names. | "kubeconfig Secret tenant-a/fake-kubeconfig has no key kubeconfig". |
| `oversize` | The pod list is about 22 MB. | "response too large"; 1 cluster could not be read (the whole cluster, on purpose: a cluster that answers one namespace with more than the cap is not asked again in that run). |
| `malformed-pods` | `items` holds a number, a string, `null`, an array, pods whose `metadata`, `status` or container `state` are strings, and a pod name with a bidi override, a bell and a zero-width space. | The page is written; the well-formed pod's row; the odd name shown without those characters; nothing of a pod's env, annotations or managedFields; 4 pods, 0 clusters could not be read. |
| `forbidden-sibling` | Two Workloads on one cluster; `Forbidden` in one target namespace. | "the credentials may not list pods (Forbidden)" on one card, the sibling's pod row on the other; two `get pods`; 0 clusters could not be read, 1 pod list could not be read. |
| `shared-namespace` | Two Workloads with the same target namespace. | One `get pods`; the pod on both cards, each saying the namespace is shared; 1 pod in the totals. |
| `cluster-not-ready` | A `KubernetesCluster` that is not Ready and has no ProviderConfig yet. | "cluster not ready yet", no "pods unavailable"; 0 clusters could not be read. |

Run on 2026-12-06 with jq 1.8.2: 17 cases run, all `ok`, with the stub's own `config view` and
with kubectl 1.35.8 and 1.37.2 through `SELFTEST_KUBECTL`. (An earlier run that day, before the
four current-context cases and the raw pod read, had 13 of 13.) The stub answers the raw pod
read from a file; the read itself against an API server is run by `hack/native-cluster.sh
verify` only.
