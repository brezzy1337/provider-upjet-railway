# KubernetesCluster

A `KubernetesCluster` is a request for a managed Kubernetes cluster. You name a cloud, a region and
a node size; the control plane provisions the cluster, writes its kubeconfig to a Secret beside the
object, and prepares the credentials a [`Workload`](workload.md) uses to deploy onto it. The only
cloud so far is DigitalOcean (DOKS); EKS and GKE are Phase 4 of the [roadmap](../roadmap.md).

It is a namespaced composite resource in `platform.railway.crossplane.io/v1alpha1`, applied
directly (no claim). See the [Platform APIs overview](overview.md) for how it relates to the other
kinds.

**Proof status.** Proven on the native harness only, with a fake DigitalOcean token: the object
renders into a DOKS `Cluster`, and the provider runs Terraform until the DigitalOcean API refuses
the token. No cluster has been created, so `Ready=True`, the kubeconfig Secret's contents,
`status.clusterId`, `status.endpoint` and deletion are not proven yet.

## Example

> **Warning.** With a real `DIGITALOCEAN_TOKEN` on the plane, applying this creates a billable DOKS
> cluster. Delete the object when you are done.

The examples on these pages use the namespace `platform`; create it first with
`kubectl create namespace platform`.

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
```

```console
kubectl apply -f kubernetescluster.yaml
kubectl get kubernetescluster hermes-dev -n platform
```

Put the object in a namespace that platform admins own, never `crossplane-system`: the kubeconfig
Secret lands in the same namespace (see [Credentials](#credentials)).

## Fields

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `spec.provider` | string | yes | | Cloud that hosts the cluster. Only `digitalocean` so far. |
| `spec.region` | string | yes | | The cloud's region slug. DigitalOcean: a datacenter slug such as `sfo3`. |
| `spec.nodeSize` | string | yes | | The cloud's node size slug for the default node pool. DigitalOcean: a Droplet size such as `s-1vcpu-2gb`. |
| `spec.nodeCount` | integer | no | `1` | Nodes in the default node pool, minimum 1. |
| `spec.version` | string | no | `latest` | Kubernetes version slug the cloud accepts (`doctl kubernetes options versions` on DigitalOcean). A lower version than the running one recreates the cluster. |
| `spec.connectionSecretName` | string | no | `<metadata.name>-kubeconfig` | Name of the Secret, in the object's namespace, that receives the kubeconfig. |

`connectionSecretName` is a DNS-1123 name (pattern `^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`, at most 253
characters). A CEL rule refuses `digitalocean-creds` and `railway-creds`, the provider credentials
Secrets, with the message `connectionSecretName must not name a provider credentials Secret`.

## Status and readiness

| Field | Meaning |
|-------|---------|
| `status.kubeconfigSecretName` | Name of the kubeconfig Secret in the object's namespace (`spec.connectionSecretName` or its default). Set from the first reconcile. |
| `status.providerConfig` | Name of the two namespaced `ProviderConfig`s (`kubernetes.m.crossplane.io` and `helm.m.crossplane.io`) composed in the object's namespace. It equals `metadata.name`, and it is what a `Workload`'s `spec.clusterRef.name` resolves to. Set from the first reconcile. |
| `status.clusterId` | The cloud's cluster identifier (the DigitalOcean cluster UUID). Empty until the provider reports it. |
| `status.endpoint` | URL of the cluster's Kubernetes API server. Empty until the provider reports it. |

Crossplane adds `status.conditions`. The object is `Ready=True` once DOKS reports the cluster
running: readiness is the composed `Cluster`'s alone, and the two `ProviderConfig`s count as ready
as soon as they exist. A `Workload` should wait for that, because the kubeconfig Secret is
expected to be filled only then (not observed on a live cluster yet).

## Credentials

- **The plane's DigitalOcean token.** The cluster is created with the `DIGITALOCEAN_TOKEN` set on
  the control-plane service, which the supervisor turns into the default provider configuration at
  boot ([Deploy the control plane to Railway](../getting-started/deploy-to-railway.md) lists the
  scopes). The object carries no credentials.
- **The kubeconfig Secret is cluster-admin.** The DigitalOcean provider writes the cluster's
  kubeconfig and connection details to the Secret named by `status.kubeconfigSecretName`. Anyone
  who can read Secrets in that namespace holds cluster-admin on the cluster. Two
  `KubernetesCluster`s in one namespace with the same `connectionSecretName` would fight over the
  Secret; the default name avoids that.
- **Credentials expire.** DOKS credentials expire seven days after they are issued. The provider
  re-reads them on every poll and rewrites the Secret; whether that refresh arrives before the old
  credentials expire has not been observed yet.

## Cost

The repository's README for this kind states DigitalOcean's prices as: Basic nodes from $12 per
month per node, billed hourly, about $0.02 per hour for one `s-1vcpu-2gb` node, with the DOKS
control plane itself free without HA. The cluster bills for as long as the object exists.

## Deleting

```console
kubectl delete kubernetescluster hermes-dev -n platform
```

- **Delete the namespace's Workloads first.** The two `ProviderConfig`s go with the cluster object,
  and a `Workload` deleted afterwards cannot reach the cluster to remove what it applied, so it
  hangs on its finalizers.
- **Data on the cluster is deleted with it.** The composed `Cluster` sets
  `destroyAllAssociatedResources: true`, so the load balancers and volumes created from inside the
  cluster (Services of type `LoadBalancer`, PersistentVolumeClaims) are deleted with the cluster.
  Nothing outlives it and keeps billing, and the data on those volumes is gone.

## Limits

- One cloud (`digitalocean`) and one node pool, named `default`.
- The name is reserved for the two composed `ProviderConfig`s: do not create a `ProviderConfig` of
  `kubernetes.m.crossplane.io` or `helm.m.crossplane.io` named after a `KubernetesCluster` by hand,
  and do not name a `KubernetesCluster` after an existing `ProviderConfig` of either kind.
- `spec.crossplane.writeConnectionSecretToRef` is accepted and never written: a Crossplane 2.x
  namespaced composite resource publishes no connection Secret of its own. The kubeconfig is in the
  Secret named by `status.kubeconfigSecretName`.
- The key the `ProviderConfig`s read from the kubeconfig Secret,
  `attribute.kube_config.0.raw_config`, is expected from the Upjet source and not yet observed on a
  live cluster. A wrong key would make a `Workload` fail loudly with "cannot get credentials".

The full contract, including what the Composition renders and what was proven, is in
[`cluster/compositions/kubernetescluster/README.md`](../../cluster/compositions/kubernetescluster/README.md);
the design is in [Cloud and target-cluster
providers](../architecture/control-plane.md#cloud-and-target-cluster-providers).
