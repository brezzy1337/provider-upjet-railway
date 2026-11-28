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

| File                             | What it is                                                                                                                                                                                      |
|----------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `xrd.yaml`                       | Namespaced v2 XRD `kubernetesclusters.platform.railway.crossplane.io`, kind `KubernetesCluster`, version `v1alpha1`, `defaultCompositionRef: kubernetescluster-digitalocean`.                     |
| `composition-digitalocean.yaml`  | Composition `kubernetescluster-digitalocean`: `render` (function-go-templating, one `kubernetes.digitalocean.m.crossplane.io/v1alpha1 Cluster` and one `v1 Secret`, plus the XR status), `ready` (function-auto-ready). |
| `README.md`                      | This file.                                                                                                                                                                                      |

## API contract

`spec`:

| Field                  | Type    | Required | Default                      | Meaning                                                                                                     |
|------------------------|---------|----------|------------------------------|-------------------------------------------------------------------------------------------------------------|
| `provider`             | string  | yes      |                              | Cloud that hosts the cluster. Enum, only `digitalocean` so far; EKS and GKE are Phase 4.                   |
| `region`               | string  | yes      |                              | The cloud's region slug. DigitalOcean: a datacenter slug such as `sfo3`.                                  |
| `nodeSize`             | string  | yes      |                              | The cloud's node size slug for the default node pool. DigitalOcean: a Droplet size such as `s-1vcpu-2gb`. |
| `nodeCount`            | integer | no       | `1`                          | Nodes in the default node pool, minimum 1.                                                                 |
| `version`              | string  | no       | `latest`                     | Kubernetes version slug the cloud accepts (`doctl kubernetes options versions` on DigitalOcean). A lower version than the running one recreates the cluster. |
| `connectionSecretName` | string  | no       | `<metadata.name>-kubeconfig` | Name of the Secret, in the XR's namespace, that receives the kubeconfig and connection details.            |

`status` (filled by the Composition from the Cluster's `status.atProvider` once it is observed):

| Field       | Meaning                                                   |
|-------------|-----------------------------------------------------------|
| `clusterId` | The cloud's cluster identifier (DigitalOcean cluster UUID). |
| `endpoint`  | URL of the cluster's Kubernetes API server.               |

Crossplane adds `spec.crossplane.*` (composition selection) and `status.conditions` itself.

## What the Composition renders

`kubernetescluster-digitalocean` has two pipeline steps. `render` runs an inline Go template
through `function-go-templating`; `ready` runs `function-auto-ready`, which marks the composite
`Ready=True` once every composed resource is ready, so the XR is Ready when DOKS reports the
cluster running.

The template reads the composite (`$xr`), looks up the observed composed Cluster with
`getComposedResource . "cluster"` and its connection details with
`getComposedConnectionDetails . "cluster"` (both nil on the first pass, so every read of them is
guarded), and emits up to three documents:

1. **`Cluster`** (`kubernetes.digitalocean.m.crossplane.io/v1alpha1`, composition resource name
   `cluster`), inside `{{ if eq $spec.provider "digitalocean" }}`. `spec.forProvider.name` is the
   XR's `metadata.name`; `region` and `version` come from the XR; `nodePool` is one entry named
   `default` with `size: spec.nodeSize` and `nodeCount: spec.nodeCount`;
   `destroyAllAssociatedResources: true` so the load balancers and volumes the cluster created are
   deleted with it. `spec.writeConnectionSecretToRef.name` is `<metadata.name>-cluster-kubeconfig`.
   `providerConfigRef` is left to the CRD default `ClusterProviderConfig/default`, which the
   supervisor writes from `DIGITALOCEAN_TOKEN`. `kubeconfigExpireSeconds` is not set (see below).
2. **`Secret`** (`v1`, composition resource name `kubeconfig`), always emitted, named
   `spec.connectionSecretName` or `<metadata.name>-kubeconfig`. Its `data` copies every key and
   value of the Cluster's connection details as they arrive in the function request (already
   base64, which is what `Secret.data` expects); until the Cluster reports them it is `data: {}`.
3. **Status** of the composite: a document with the XR's own `apiVersion`/`kind`, no
   composition-resource-name annotation and only a `status`, which function-go-templating treats as
   a status update rather than a composed resource. Emitted once the Cluster is observed, with
   `clusterId` from `status.atProvider.id` and `endpoint` from `status.atProvider.endpoint` (empty
   strings until the provider fills them).

## Where the kubeconfig lands

Two Secrets, both in the XR's namespace:

- `<metadata.name>-cluster-kubeconfig`: written by the DigitalOcean provider itself from the
  Cluster's `writeConnectionSecretToRef`. The Terraform attribute `kube_config` (`raw_config`,
  `host`, `token`, `cluster_ca_certificate`, `client_certificate`, `client_key`, `expires_at`) is
  sensitive, so Upjet keeps it out of `status.atProvider` and writes it here. Upjet names the keys
  `attribute.<path>`; the exact names (expected `attribute.kube_config.0.raw_config` and siblings)
  are unknown until a real cluster exists and are to be read off the live run.
- `<metadata.name>-kubeconfig` (or `spec.connectionSecretName`): the composite's connection Secret,
  composed by the template with the same keys and values. This is the one the `Workload`
  Composition (next item) will read.

Why the second Secret is composed rather than published by Crossplane: Crossplane 2.2.1 publishes
composite connection secrets only for `LegacyCluster` XRDs
(`internal/controller/apiextensions/definition/reconciler.go` wires the secret publisher for the
legacy schema alone; the composite reconciler's default publisher is a no-op). A v2 XR still
accepts `spec.crossplane.writeConnectionSecretToRef.name` in its schema, but nothing writes to it,
and function-go-templating v0.13.3 documents its `CompositeConnectionDetails` kind as "legacy v1 XRs
only" and the composed-`Secret` pattern as the v2 replacement. Two XRs in one namespace with the
same `connectionSecretName` would fight over the Secret; the default name avoids that.

**Credential expiry.** DOKS credentials expire seven days after they are issued
(`kubeconfigExpireSeconds` unset or 0 in the Terraform schema). The provider re-reads
`kube_config` on every poll of the Cluster and rewrites `<name>-cluster-kubeconfig`; the composed
`<name>-kubeconfig` follows on the next reconcile of the XR. Whether that refresh happens before
the old credentials expire (poll interval against the seven days) is to be observed on the live
run; if it does not, the Composition can set `spec.forProvider.kubeconfigExpireSeconds` to lengthen
the validity. Not set today, so the default applies.

## Trying it

> **Warning.** On the live plane, with a real `DIGITALOCEAN_TOKEN`, applying a `KubernetesCluster`
> creates a billable DOKS cluster (Basic nodes from $12 per month per node, billed hourly, about
> $0.02 per hour for one `s-1vcpu-2gb` node; the control plane itself is free without HA). Delete the
> XR when done; `destroyAllAssociatedResources: true` takes the cluster's load balancers and volumes
> with it.

The XRD and the Composition are applied by the supervisor (or the harness). Then, in any namespace:

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: KubernetesCluster
metadata:
  name: hermes-dev
  namespace: default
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
kubectl get kubernetescluster hermes-dev -n default            # SYNCED, READY
kubectl get cluster.kubernetes.digitalocean.m.crossplane.io -n default -l crossplane.io/composite=hermes-dev
kubectl get secret hermes-dev-kubeconfig -n default -o jsonpath='{.data}' | head -c 200   # keys only; do not print values
kubectl delete kubernetescluster hermes-dev -n default         # the Cluster and both Secrets go with it
```

No `spec.crossplane.compositionRef` is needed: the XRD's `defaultCompositionRef` selects
`kubernetescluster-digitalocean`.

## What is proven and what is not

Nothing in this directory has run yet. The files were written on 2026-11-28 against the
provider's CRD (`kubernetes.digitalocean.m.crossplane.io_clusters.yaml` of v1.0.2), the
function-go-templating v0.13.3 source and README, and the Crossplane v2.2.1 source, all checked out
under `.work/native/src/`; their YAML was parsed and the template rendered with stand-in template
functions, no live function.

- **Hermetic render on the harness** (next step, no DigitalOcean account involved):
  `hack/native-cluster.sh verify` applies this directory, waits for the XRD to be `Established` and
  the CompositionRevision to report `ValidPipeline=True`, applies a `KubernetesCluster` with a fake
  token, and checks that a `Cluster` labelled `crossplane.io/composite=<name>` exists with the
  expected `spec.forProvider` and that the `<name>-kubeconfig` Secret exists. With a fake token the
  Cluster never becomes Ready, so the XR stays `Ready=False`, the connection details stay empty and
  the status fields are not proven here.
- **Live cluster** (waits for the user to set `DIGITALOCEAN_TOKEN` on Railway): proves the
  connection-Secret keys, the status fields, `Ready=True`, `kubectl get nodes` against the composed
  kubeconfig, and the deletion. Costs money while the cluster exists.
