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
| `composition-digitalocean.yaml` | Composition `kubernetescluster-digitalocean`: `render` (function-go-templating, one `kubernetes.digitalocean.m.crossplane.io/v1alpha1 Cluster` plus the XR status), `ready` (function-auto-ready).      |
| `README.md`                     | This file.                                                                                                                                                                                              |

## API contract

`spec`:

| Field                  | Type    | Required | Default                      | Meaning                                                                                                                                                                                                         |
|------------------------|---------|----------|------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `provider`             | string  | yes      |                              | Cloud that hosts the cluster. Enum, only `digitalocean` so far; EKS and GKE are Phase 4.                                                                                                                       |
| `region`               | string  | yes      |                              | The cloud's region slug. DigitalOcean: a datacenter slug such as `sfo3`.                                                                                                                                      |
| `nodeSize`             | string  | yes      |                              | The cloud's node size slug for the default node pool. DigitalOcean: a Droplet size such as `s-1vcpu-2gb`.                                                                                                     |
| `nodeCount`            | integer | no       | `1`                          | Nodes in the default node pool, minimum 1.                                                                                                                                                                     |
| `version`              | string  | no       | `latest`                     | Kubernetes version slug the cloud accepts (`doctl kubernetes options versions` on DigitalOcean). A lower version than the running one recreates the cluster.                                                   |
| `connectionSecretName` | string  | no       | `<metadata.name>-kubeconfig` | Name of the Secret, in the XR's namespace, that the DigitalOcean provider writes the kubeconfig and connection details to. DNS-1123 (`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`, at most 253 characters); a CEL rule refuses `digitalocean-creds` and `railway-creds`, the provider credentials Secrets. |

`status`:

| Field                  | Meaning                                                                                                       |
|------------------------|---------------------------------------------------------------------------------------------------------------|
| `kubeconfigSecretName` | Name of the kubeconfig Secret in the XR's namespace (`spec.connectionSecretName` or its default). Set from the first reconcile. |
| `clusterId`            | The cloud's cluster identifier (DigitalOcean cluster UUID); `""` until the Cluster's `status.atProvider` has it. |
| `endpoint`             | URL of the cluster's Kubernetes API server; `""` until the Cluster's `status.atProvider` has it.               |

Crossplane adds `spec.crossplane.*` (composition selection) and `status.conditions` itself.

## What the Composition renders

`kubernetescluster-digitalocean` has two pipeline steps. `render` runs an inline Go template
through `function-go-templating`; `ready` runs `function-auto-ready`, which marks the composite
`Ready=True` once every composed resource is ready, so the XR is Ready when DOKS reports the
cluster running.

The template reads the composite (`$xr`), looks up the observed composed Cluster with
`getComposedResource . "cluster"` (a nil map on the first pass; sprig's `dig` returns its default
for a nil map, so no guard is needed) and emits two documents:

1. **`Cluster`** (`kubernetes.digitalocean.m.crossplane.io/v1alpha1`, composition resource name
   `cluster`), inside `{{ if eq $spec.provider "digitalocean" }}`. `spec.forProvider.name` is the
   XR's `metadata.name`; `region` and `version` come from the XR; `nodePool` is one entry named
   `default` with `size: spec.nodeSize` and `nodeCount: spec.nodeCount`;
   `destroyAllAssociatedResources: true` (see below). `spec.writeConnectionSecretToRef.name` is
   `spec.connectionSecretName` or `<metadata.name>-kubeconfig`. `providerConfigRef` is left to the
   CRD default `ClusterProviderConfig/default`, which the supervisor writes from
   `DIGITALOCEAN_TOKEN`. `kubeconfigExpireSeconds` is not set (see below).
2. **Status** of the composite: a document with the XR's own `apiVersion`/`kind`, no
   composition-resource-name annotation and only a `status`, which function-go-templating treats as
   a status update rather than a composed resource (it merges the document's `status` into the
   desired composite's, creating it when absent). Emitted on every pass: `kubeconfigSecretName` is
   the Secret name above, `clusterId` is `status.atProvider.id` and `endpoint` is
   `status.atProvider.endpoint` of the observed Cluster, `""` until the provider fills them.

## Where the kubeconfig lands

In one Secret, the provider's own: `provider-upjet-digitalocean` writes the Cluster's connection
details to `spec.writeConnectionSecretToRef`, which the Composition points at
`spec.connectionSecretName` (default `<metadata.name>-kubeconfig`) in the XR's namespace. The
Terraform attribute `kube_config` (`raw_config`, `host`, `token`, `cluster_ca_certificate`,
`client_certificate`, `client_key`, `expires_at`) is sensitive, so Upjet keeps it out of
`status.atProvider` and writes it here, with keys in Upjet's `attribute.<path>` form (expected
`attribute.kube_config.0.raw_config` and siblings); the exact names are to be read off the first
live run and recorded here. This Secret is the contract the `Workload` Composition (next item)
reads; `status.kubeconfigSecretName` names it.

Nothing is copied. Crossplane 2.2.1 publishes composite connection secrets only for
`LegacyCluster` XRDs (`internal/controller/apiextensions/definition/reconciler.go` wires the secret
publisher for the legacy schema alone), so `spec.crossplane.writeConnectionSecretToRef` on a v2 XR
is accepted but never written. An earlier draft composed a second Secret that copied the Cluster's
connection details; it was dropped because a composed Secret re-emits `data: {}` on every pass in
which the details are absent and, applied server-side, drops keys the provider had written.

The Secret holds cluster-admin credentials: anyone who can read Secrets in the XR's namespace holds
cluster-admin on the DOKS cluster. Put `KubernetesCluster` resources in a namespace platform admins
own, never `crossplane-system`. Two XRs in one namespace with the same `connectionSecretName`
would fight over the Secret; the default name avoids that.

**Credential expiry.** DOKS credentials expire seven days after they are issued
(`kubeconfigExpireSeconds` unset or 0 in the Terraform schema). The provider re-reads
`kube_config` on every poll of the Cluster and rewrites the Secret. Whether that refresh happens
before the old credentials expire (poll interval against the seven days) is to be observed on the
live run; if it does not, the Composition can set `spec.forProvider.kubeconfigExpireSeconds` to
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

```sh
kubectl apply -f kubernetescluster.yaml
kubectl get kubernetescluster hermes-dev -n platform            # SYNCED, READY
kubectl get cluster.kubernetes.digitalocean.m.crossplane.io -n platform -l crossplane.io/composite=hermes-dev
kubectl get secret hermes-dev-kubeconfig -n platform -o jsonpath='{.data}' | head -c 200   # keys only; do not print values
kubectl delete kubernetescluster hermes-dev -n platform         # the Cluster and its Secret go with it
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
  are not proven here.
- **Live cluster** (waits for the user to set `DIGITALOCEAN_TOKEN` on Railway): proves the
  Secret's key names, the status fields, `Ready=True`, `kubectl get nodes` against the kubeconfig,
  the credential refresh and the deletion. Costs money while the cluster exists.
