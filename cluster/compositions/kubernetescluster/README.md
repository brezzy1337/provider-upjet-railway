# KubernetesCluster: the cluster product API

Phase 3, item 2. `KubernetesCluster` is what a user of the control plane applies to get a managed
Kubernetes cluster: a namespaced `apiextensions.crossplane.io/v2` composite resource in the group
`platform.railway.crossplane.io`, used directly (no claim). The first and so far only Composition
drives a DigitalOcean Kubernetes (DOKS) cluster through
[`provider-upjet-digitalocean`](https://github.com/crossplane-contrib/provider-upjet-digitalocean)
v1.0.2, which the supervisor runs as a process beside the Railway provider. Unlike
`hack/fixtures/functions-spike/` (group `harness.railway.crossplane.io`, a throwaway fixture) this
directory is part of the product: the supervisor applies everything under `cluster/compositions/`
at boot with server-side apply, and `hack/native-cluster.sh verify` applies the same directory.

| File                            | What it is                                                                                                                                                                                              |
|---------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `xrd.yaml`                      | Namespaced v2 XRD `kubernetesclusters.platform.railway.crossplane.io`, kind `KubernetesCluster`, version `v1alpha1`, `defaultCompositionRef: kubernetescluster-digitalocean`.                            |
| `composition-digitalocean.yaml` | Composition `kubernetescluster-digitalocean`: `render` (function-go-templating, one `kubernetes.digitalocean.m.crossplane.io/v1alpha1 Cluster`, two namespaced `ProviderConfig`s named after the XR for the `Workload` API, a `Role` and `RoleBinding` that let the admin dashboard read the kubeconfig Secret by name, plus the XR status), `ready` (function-auto-ready). |
| `README.md`                     | This file.                                                                                                                                                                                              |

## API contract

`spec`:

| Field                  | Type    | Required | Default                      | Meaning                                                                                                                                                                                                         |
|------------------------|---------|----------|------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `provider`             | string  | yes      |                              | Cloud that hosts the cluster. Enum, only `digitalocean` so far; EKS and GKE are Phase 4.                                                                                                                       |
| `region`               | string  | yes      |                              | The cloud's region slug. DigitalOcean: a datacenter slug such as `sfo3`.                                                                                                                                      |
| `nodeSize`             | string  | yes      |                              | The cloud's node size slug for the default node pool. DigitalOcean: a Droplet size such as `s-1vcpu-2gb`.                                                                                                     |
| `nodeCount`            | integer | no       | `1`                          | Nodes in the default node pool, minimum 1.                                                                                                                                                                     |
| `version`              | string  | no       | `latest`                     | Kubernetes version slug the cloud accepts (`doctl kubernetes options versions` on DigitalOcean). With `latest` or unset, DigitalOcean picks the version at create and the Composition then follows whatever version the cluster runs, including an upgrade made outside the plane: nothing is pinned after create. Any other slug is managed as given (see [The version field](#the-version-field)). **A slug lower than the running version recreates the cluster.** |
| `connectionSecretName` | string  | no       | `<metadata.name>-kubeconfig` | Name of the Secret, in the XR's namespace, that the DigitalOcean provider writes the kubeconfig and connection details to. DNS-1123 (`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`, at most 253 characters); a CEL rule refuses `digitalocean-creds` and `railway-creds`, the provider credentials Secrets. |

`status`:

| Field                  | Meaning                                                                                                       |
|------------------------|---------------------------------------------------------------------------------------------------------------|
| `kubeconfigSecretName` | Name of the kubeconfig Secret in the XR's namespace (`spec.connectionSecretName` or its default). Set from the first reconcile. |
| `providerConfig`       | Name of the two namespaced `ProviderConfig`s (`kubernetes.m.crossplane.io`, `helm.m.crossplane.io`) composed in the XR's namespace; what a `Workload`'s `spec.clusterRef.name` resolves to. Equals `metadata.name`; set from the first reconcile. |
| `clusterId`            | The cloud's cluster identifier (DigitalOcean cluster UUID); `""` until the Cluster's `status.atProvider` has it. |
| `endpoint`             | URL of the cluster's Kubernetes API server; `""` until the Cluster's `status.atProvider` has it.               |
| `version`              | Kubernetes version slug the cloud reports for the cluster (DigitalOcean: the Cluster's `status.atProvider.version`); `""` until the Cluster's `status.atProvider` has it. Unlike `spec.version`, never the literal `latest`. |

Crossplane adds `spec.crossplane.*` (composition selection) and `status.conditions` itself.

### kubectl columns

The XRD declares `additionalPrinterColumns`; Crossplane copies them into the generated CRD and
appends five of its own after them, so the XRD does not declare those: `SYNCED`, `READY`,
`COMPOSITION`, `COMPOSITIONREVISION` (priority 1, so `-o wide` only) and `AGE`. In Crossplane
v2.2.1 the list is `CompositeResourcePrinterColumns` in `internal/xcrd/schemas.go`, appended in
`internal/xcrd/crd.go`.

| Output                              | Columns after `NAME`                                                                                  |
|-------------------------------------|-------------------------------------------------------------------------------------------------------|
| `kubectl get kubernetesclusters`    | `PROVIDER` (`spec.provider`), `REGION` (`spec.region`), `VERSION` (`status.version`), `ENDPOINT` (`status.endpoint`), then `SYNCED`, `READY`, `COMPOSITION`, `AGE`. |
| `-o wide` adds                      | `NODE-SIZE` (`spec.nodeSize`), `NODES` (`spec.nodeCount`), `CLUSTER-ID` (`status.clusterId`), and Crossplane's `COMPOSITIONREVISION`. |

`VERSION` and `ENDPOINT` are empty until the cloud reports them. What is proven about the columns
is on the [KubernetesCluster page](../../../docs/platform/kubernetescluster.md#kubectl-columns).

## What the Composition renders

`kubernetescluster-digitalocean` has two pipeline steps. `render` runs an inline Go template
through `function-go-templating`; `ready` runs `function-auto-ready`, which marks the composite
`Ready=True` once every composed resource is ready, so the XR is Ready when DOKS reports the
cluster running.

The template reads the composite (`$xr`), looks up the observed composed Cluster with
`getComposedResource . "cluster"` (a nil map on the first pass; sprig's `dig` returns its default
for a nil map, so no guard is needed) and emits up to six documents (the Role and RoleBinding are skipped in the plane's own and the Kubernetes system namespaces):

1. **`Cluster`** (`kubernetes.digitalocean.m.crossplane.io/v1alpha1`, composition resource name
   `cluster`), inside `{{ if eq $spec.provider "digitalocean" }}`. `spec.forProvider.name` is the
   XR's `metadata.name`; `region` comes from the XR; `version` is always rendered under
   `spec.forProvider`: the XR's slug as given, or, when it is unset or `latest`, the version the
   observed Cluster reports in `status.atProvider.version` as soon as there is one and `latest`
   while it is absent or empty (see [The version field](#the-version-field)); `nodePool` is one
   entry named `default` with `size: spec.nodeSize` and `nodeCount: spec.nodeCount`;
   `destroyAllAssociatedResources: true` (see below). `spec.writeConnectionSecretToRef.name` is
   `spec.connectionSecretName` or `<metadata.name>-kubeconfig`. `providerConfigRef` is left to the
   CRD default `ClusterProviderConfig/default`, which the supervisor writes from
   `DIGITALOCEAN_TOKEN`. `kubeconfigExpireSeconds` is not set (see below).
2. **Two `ProviderConfig`s** for the `Workload` API (composition resource names
   `providerconfig-kubernetes` and `providerconfig-helm`): `kubernetes.m.crossplane.io/v1alpha1
   ProviderConfig` and `helm.m.crossplane.io/v1beta1 ProviderConfig` (the only version each CRD
   serves in provider-kubernetes v1.4.1 and provider-helm v1.5.0), both with an explicit
   `metadata.name` equal to the XR's name, in the XR's namespace, and `spec.credentials: {source:
   Secret, secretRef: {name: <kubeconfig Secret>, namespace: <XR namespace>, key:
   attribute.kube_config.0.raw_config}}`. A `Workload` with `spec.clusterRef.name: <this XR>` points
   every Object and Release at them. See [the key name](#the-providerconfig-key) and
   [readiness](#providerconfig-readiness) below. Inside the `digitalocean` branch, because the key
   name is this provider's.
3. **A `Role` and a `RoleBinding`** (`rbac.authorization.k8s.io/v1`, composition resource names
   `dashboard-reader-role` and `dashboard-reader-rolebinding`), both named
   `<metadata.name>-dashboard-reader` in the XR's namespace. The Role grants `get` on `secrets` with
   `resourceNames` set to the kubeconfig Secret's name above and nothing else; the RoleBinding gives
   it to the Group `control-plane:dashboard-readers`, the read-only identity the supervisor runs the
   admin dashboard generator as. That identity has no Secret access of its own (a cluster-wide read
   would include the Railway and DigitalOcean provider token Secrets), so this pair is how the
   dashboard reads one cluster's kubeconfig, by name. Both carry the
   `gotemplating.fn.crossplane.io/ready: "True"` annotation for the reason given under
   [readiness](#providerconfig-readiness): they are ready when they exist. Outside the
   `digitalocean` branch, because the Secret name is the XRD's contract, not the provider's.
   **Not rendered when the XR's namespace is `crossplane-system`**, the plane's own namespace,
   which holds the provider token Secrets and Crossplane's own: `spec.connectionSecretName` is the
   tenant's choice, so a grant there could name one of those Secrets. The template compares against
   the literal `crossplane-system`, the supervisor's default `CONTROL_PLANE_CROSSPLANE_NAMESPACE` (a
   Composition cannot read the supervisor's variables), and also skips `kube-system`,
   `kube-public`, `kube-node-lease` and `default`. The supervisor does not set the reader identity
   up at all when `CONTROL_PLANE_CROSSPLANE_NAMESPACE` is not `crossplane-system`, so a moved
   namespace cannot turn this guard into a grant. Everything else is rendered as usual in that namespace and the
   cluster works; only the admin dashboard cannot read its kubeconfig, and its page reports the
   cluster as one that could not be read. The Group name `control-plane:dashboard-readers` is a
   contract with the supervisor (step 12, `dashboard_rbac_apply`, `DASHBOARD_READER_GROUP`).
4. **Status** of the composite: a document with the XR's own `apiVersion`/`kind`, no
   composition-resource-name annotation and only a `status`, which function-go-templating treats as
   a status update rather than a composed resource (it merges the document's `status` into the
   desired composite's, creating it when absent). Emitted on every pass: `kubeconfigSecretName` is
   the Secret name above, `providerConfig` is the XR's name, `clusterId` is `status.atProvider.id`,
   `endpoint` is `status.atProvider.endpoint` and `version` is `status.atProvider.version` of the
   observed Cluster, `""` until the provider fills them.

### The version field

The template always renders `spec.forProvider.version` on the Cluster, and never
`spec.initProvider`. What `spec.version` means:

- **Unset or `latest`: the cloud picks the version at create, and nothing is pinned afterwards.**
  The create sends `latest`. From then on the template renders the composed Cluster's observed
  `status.atProvider.version`, so the Composition asks for exactly the version the cluster runs and
  follows it, including an upgrade made outside the plane. An unset version pins nothing after
  create.
- **If the observed version is absent or empty, the template renders `latest` again.** That is the
  state before the first observation. Were it to occur again on a running cluster, the refused
  upgrade call described below could recur until the version is back. This has not been observed;
  it is stated as a possibility.
- **An explicit slug is managed as given.** The provider asks DigitalOcean for that version.
  **A slug lower than the version the cluster runs recreates the cluster.** An explicit slug has
  not been tried live.

Why the observed version: on the live run of 2026-12-05, `latest` kept in `forProvider.version`
after create made the provider call the cluster upgrade endpoint on every reconcile, which
DigitalOcean refused with a 422, so the composed Cluster sat at `Synced=False` while the cluster
ran. Moving `latest` to `spec.initProvider.version` was tried on the same cluster and rejected: the
provider's refresh then fails because `version` is a required argument. With the observed version
in `forProvider.version` the Cluster was `Synced=True` and no further upgrade call was made. The
error strings and timings are in the report of
[2026-12-05](../../../docs/reports/2026-12-05.md).

### The ProviderConfig key

`attribute.kube_config.0.raw_config` is Upjet's flattening of the sensitive Terraform attribute
`kube_config[0].raw_config` (the full kubeconfig as one document) into a connection-detail key:
brackets become dots (`pkg/resource/sensitive.go` in upjet v2.2.0). It was **confirmed on a live
cluster** on 2026-12-05: the Secret had the keys
`attribute.kube_config.0.{client_certificate,client_key,cluster_ca_certificate,expires_at,host,raw_config,token}`,
and a kubeconfig read from `raw_config` listed the node. To read the keys off a Secret, use
`kubectl get secret ... -o jsonpath='{.data}' | jq keys`, never the values.

### ProviderConfig readiness

Neither ProviderConfig kind reports a `Ready` condition (their controllers only track usage), and
function-auto-ready v0.7.4 has no resource-specific health check for them (its registry covers
ConfigMap, Secret, Namespace, Deployment, Service and the other core kinds, which is why the
functions-spike ConfigMap reached Ready). A composed resource it cannot judge stays `Unspecified`,
which Crossplane counts as not ready, so the two ProviderConfigs would hold the `KubernetesCluster`
at `Ready=False` ("Unready resources") forever. The template therefore marks them ready itself with
the `gotemplating.fn.crossplane.io/ready: "True"` annotation (function-go-templating strips it and
sets the desired resource's readiness): a ProviderConfig is ready when it exists. The composite's
readiness is then the Cluster's alone, as before.

The ProviderConfig name is reserved. Both ProviderConfigs are named after the `KubernetesCluster`,
so a user-created `ProviderConfig` of either group with the cluster's name in that namespace
contends for ownership with the composed one (the Composition applies its version on every
reconcile, so the two fight over `spec.credentials`), and which credentials a `Workload` with that
`clusterRef.name` reaches is then undefined. Do not create ProviderConfigs named after a
`KubernetesCluster` by hand, and do not name a `KubernetesCluster` after an existing ProviderConfig.
The two ProviderConfigs also go with the cluster XR, so delete the namespace's `Workload`s first:
their Objects and Releases need the ProviderConfig to reach the cluster and finalize, and a
`Workload` deleted after its cluster hangs on those finalizers (see
[`../workload/README.md`](../workload/README.md), "Tenancy and ordering"). `kubectl delete
workload` returns before the composed Objects and Releases are gone (about 70 to 90 seconds for
two Workloads on the live run of 2026-12-05), so wait for them to be gone before deleting the
`KubernetesCluster`.

## Where the kubeconfig lands

In one Secret, the provider's own: `provider-upjet-digitalocean` writes the Cluster's connection
details to `spec.writeConnectionSecretToRef`, which the Composition points at
`spec.connectionSecretName` (default `<metadata.name>-kubeconfig`) in the XR's namespace. The
Terraform attribute `kube_config` (`raw_config`, `host`, `token`, `cluster_ca_certificate`,
`client_certificate`, `client_key`, `expires_at`) is sensitive, so Upjet keeps it out of
`status.atProvider` and writes it here, with keys in Upjet's `attribute.<path>` form:
`attribute.kube_config.0.raw_config` and its six siblings, as read off the live run of 2026-12-05
(see [The ProviderConfig key](#the-providerconfig-key)). This Secret is the contract: the two composed `ProviderConfig`s read
`attribute.kube_config.0.raw_config` from it, and that is how the `Workload` Composition
([`../workload/`](../workload/README.md)) reaches the cluster; `status.kubeconfigSecretName` names
it.

Nothing is copied. Crossplane 2.2.1 publishes composite connection secrets only for
`LegacyCluster` XRDs (`internal/controller/apiextensions/definition/reconciler.go` wires the secret
publisher for the legacy schema alone), so `spec.crossplane.writeConnectionSecretToRef` on a v2 XR
is accepted but never written. An earlier draft composed a second Secret that copied the Cluster's
connection details; it was dropped because a composed Secret re-emits `data: {}` on every pass in
which the details are absent and, applied server-side, drops keys the provider had written.

The Secret holds cluster-admin credentials: anyone who can read Secrets in the XR's namespace holds
cluster-admin on the DOKS cluster. Put `KubernetesCluster` resources in a namespace platform admins
own, never `crossplane-system` (where, besides, the dashboard gets no grant on the Secret; see
item 3 above). Two XRs in one namespace with the same `connectionSecretName`
would fight over the Secret; the default name avoids that.

**Credential expiry.** DOKS credentials expire seven days after they are issued
(`kubeconfigExpireSeconds` unset or 0 in the Terraform schema). The provider re-reads
`kube_config` on every poll of the Cluster and rewrites the Secret. The live run of 2026-12-05
showed the seven days (the Secret's `expires_at` was `2026-12-12T18:02:26Z` for a cluster that
became Ready at 18:02:27 UTC), but the cluster was deleted the same day, so whether that refresh
happens before the old credentials expire (poll interval against the seven days) is still not
proven; if it does not, the Composition can set `spec.forProvider.kubeconfigExpireSeconds` to
lengthen the validity. Not set today, so the default applies.

**Data loss on delete.** `destroyAllAssociatedResources: true` makes deleting the Cluster delete
the load balancers and volumes created from inside the cluster (Services of type `LoadBalancer`,
`PersistentVolumeClaims`) with it. That is the intended behaviour for a cluster the plane owns end
to end (nothing outlives it and keeps billing), and it means data on those volumes is gone with the
XR.

## Trying it

> **Warning.** On the live plane, with a real `DIGITALOCEAN_TOKEN`, applying a `KubernetesCluster`
> creates a billable DOKS cluster (Basic nodes from $12 per month per node, billed hourly, about
> $0.02 per hour for one `s-1vcpu-2gb` node; the control plane itself is free without HA). Delete the
> XR when done; `destroyAllAssociatedResources: true` takes the cluster's load balancers and volumes
> with it.

The XRD and the Composition are applied by the supervisor (or the harness). Then, in a namespace
platform admins own:

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: KubernetesCluster
metadata:
  name: hermes-dev
  namespace: platform
spec:
  provider: digitalocean
  region: sfo3
  nodeSize: s-1vcpu-2gb
  nodeCount: 1
  # version: latest            # the default
  connectionSecretName: hermes-dev-kubeconfig   # the default; shown for the contract
```

KubernetesClusters change only through the applier kubeconfig (the one door), so the `apply` and
`delete` below name it; the reads use the admin kubeconfig, as the applier cannot read the
composed Cluster or any Secret.

```sh
kubectl --kubeconfig .work/kubeconfig-applier apply -f kubernetescluster.yaml
kubectl get kubernetescluster hermes-dev -n platform            # SYNCED, READY
kubectl get cluster.kubernetes.digitalocean.m.crossplane.io -n platform -l crossplane.io/composite=hermes-dev
kubectl get providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io -n platform   # both named hermes-dev
kubectl get secret hermes-dev-kubeconfig -n platform -o jsonpath='{.data}' | head -c 200   # keys only; do not print values
kubectl --kubeconfig .work/kubeconfig-applier delete kubernetescluster hermes-dev -n platform   # the Cluster and its Secret go with it
```

No `spec.crossplane.compositionRef` is needed: the XRD's `defaultCompositionRef` selects
`kubernetescluster-digitalocean`.

## What is proven and what is not

The files were written on 2026-11-28 against the provider's CRD
(`kubernetes.digitalocean.m.crossplane.io_clusters.yaml` of v1.0.2), the function-go-templating
v0.13.3 source and README, and the Crossplane v2.2.1 source, all checked out under
`.work/native/src/`; their YAML was parsed, no live function rendered the template.

- **Hermetic render on the harness** (no DigitalOcean account involved): the `kubernetescluster_probe`
  of `hack/native-cluster.sh verify` asserts that the XRD is `Established`, that the
  CompositionRevision reports `ValidPipeline=True`, that the rendered Cluster carries the
  `spec.forProvider` and `spec.writeConnectionSecretToRef` the Composition promises, that the XR's
  `status.kubeconfigSecretName` is set on the first pass, and that the Cluster reaches
  `Synced=False` with the API's refusal of the fake token (so Terraform ran through the mirror and
  reached the API). Mechanics, the fake-token expectation and the finalizer cleanup are in
  [`hack/fixtures/kubernetescluster/README.md`](../../../hack/fixtures/kubernetescluster/README.md).
  With a fake token no Secret is written, the XR stays `Ready=False` and `clusterId` and `endpoint`
  are not proven here. The probe also asserts the two ProviderConfigs (added 2026-11-29 for the
  `Workload` API): both are fetched by the XR's name and must carry the composite label and read
  the kubeconfig Secret under the key `attribute.kube_config.0.raw_config`. It asserts that the
  composed Cluster has `forProvider.version: latest` and no `initProvider` (with the fake token the
  cloud never reports a version), then patches a fake version into the Cluster's
  `status.atProvider` and asserts that `forProvider.version` follows it. The `ready` annotation's
  effect on the composite does not show on the harness (the XR stays `Ready=False` because of the
  Cluster); on the live run the composite was observed Ready with both ProviderConfigs composed.

The live run of 2026-12-05 (plane deployed from main `5d26702`) is recorded with its timings and
error strings in the report of [2026-12-05](../../../docs/reports/2026-12-05.md). In short:

- **Live, proven**: a `KubernetesCluster` (`sfo3`, `s-1vcpu-2gb`, 1 node, default version) reached
  Cluster and composite `Ready` about 7 minutes after the create was accepted, with both
  ProviderConfigs composed, so the composite does become Ready with them. The four status fields
  that existed then were set (`status.version` did not exist yet), the Secret's key names were confirmed, a kubeconfig read from `raw_config` listed the
  node, and a helm-preset and a hermes-preset `Workload` ran through the two ProviderConfigs (see
  [`../workload/README.md`](../workload/README.md)).
- **Live, the version fix, proven on the running cluster only**: the final template was applied to
  the plane with `kubectl` (the plane's image still carried the old Composition); the Cluster then
  stayed `Synced=True` until it was deleted, with no further upgrade call. The fix has since been
  merged as `9153a8d` (PR #28) and deployed on 2026-12-05 (deployment `b90be3d3`); the Composition
  the plane loaded from the image was read back with it, and no cluster has been created from it.
- **Live, deletion, proven as far as the plane can see**: deleting the `KubernetesCluster` removed
  the composed Cluster, the kubeconfig Secret and both ProviderConfigs, and the cluster's API
  endpoint stopped answering. DigitalOcean's side was not checked by the session: leftover load
  balancers and volumes are to be checked in the DigitalOcean dashboard.
- **Live, 2026-12-06**: a create from scratch with the final template (one `sfo3` cluster,
  `s-1vcpu-2gb`, one node, Ready in about 8 minutes, version resolved to `1.37.2-do.0`, deleted
  after about 20 minutes; no upgrade loop was seen in that time).
- **Live, not proven**: an explicit version slug, and the 7-day kubeconfig credential refresh
  (see "Credential expiry" above).
- **Token scopes**: the DigitalOcean token needs more than the eight scopes first documented
  (`tag:create` was the one the create was refused for); the list is in
  [Deploy the control plane to Railway](../../../docs/getting-started/deploy-to-railway.md).
