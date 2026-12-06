# admin-dashboard fixtures

Canned JSON for the rendering of `hack/admin-dashboard.sh`, so the page can be produced and
checked without a plane. Nothing reads this directory but that script, and only when
`ADMIN_DASHBOARD_FIXTURE_DIR` points at it; `hack/native-cluster.sh verify` does not use it (it
runs the script against the plane, see `hack/fixtures/workload/README.md`, step 8).

```sh
ADMIN_DASHBOARD_FIXTURE_DIR=hack/fixtures/admin-dashboard hack/admin-dashboard.sh
# admin dashboard: <repo>/.work/admin-dashboard/index.html (2 namespaces, 2 clusters, 6 workloads, 3 pods, 2 clusters could not be read)
```

In this mode the script calls no `kubectl` and resolves no kubeconfig: the three files stand for
its three kinds of read. The ProviderConfig, Secret and kubeconfig path is therefore **not**
exercised here; the harness check is what runs it.

| File                      | Stands for | What is in it |
|---------------------------|------------|---------------|
| `kubernetesclusters.json` | `kubectl get kubernetesclusters.platform.railway.crossplane.io -A -o json` | `user-alice/demo-cluster` (region `sfo3`, Ready, a UUID `clusterId`, so the DigitalOcean link is rendered) and `user-bob/pending-cluster` (region `nyc1`, not Ready, a `clusterId` that is not a UUID and carries markup, so no link). |
| `workloads.json`          | `kubectl get workloads.platform.railway.crossplane.io -A -o json` | Four in `user-alice` on `demo-cluster`: `agent` (hermes, https endpoint, `publish: published`), `tools` (manifests), `charts` (helm, no pods), `two-lines` (a `status.targetNamespace` that is not a namespace name and a two-line endpoint whose first line is `javascript:`). Two in `user-bob`: `gateway` (openclaw, `clusterRef` `gone-cluster`, which is no KubernetesCluster) and `hostile` (a `javascript:` endpoint, `<script>` in `status.publish`, markup in the Ready message). |
| `pods.json`               | `kubectl get pods -n <target namespace> -o json` on each target cluster | An object keyed `<namespace>/<clusterRef>/<target namespace>`. A value is a pod list or `{"error": "<reason>"}`, which stands for a cluster that could not be read. Pods: one `Running` 1/1, one `CrashLoopBackOff` 1/2 with 18 restarts, one `Pending` with no node; an empty list; two errors (one carries markup). |

Every value is fake: the hosts end in `.invalid`, the cluster ID is
`00000000-0000-4000-8000-0000000000aa`, and there is no credential of any kind in these files.
Keep it that way; a kubeconfig or a token has no place here, since the fixture mode never reads
one.

What a run must show (checked by hand with `grep` on 2026-12-06, jq 1.8.2):

- both namespaces, `sfo3`, and one DigitalOcean link, for the UUID cluster only;
- the three pod statuses `Running`, `CrashLoopBackOff` and `Pending`;
- `pods unavailable:` on three cards (two unreadable clusters, one invalid target namespace);
- `gone-cluster` marked "not a KubernetesCluster of this plane";
- the markup escaped (`&lt;script&gt;`), no `<script` and no `<img` in the page;
- no `href="javascript:`: both `javascript:` endpoints are plain text, the two-line one included
  (the link test anchors on the whole string, not on a line);
- the page with mode 600 in a directory of mode 700.
