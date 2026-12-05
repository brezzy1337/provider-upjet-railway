# KubernetesCluster

A `KubernetesCluster` is a request for a managed Kubernetes cluster. You name a cloud, a region and
a node size; the control plane provisions the cluster, writes its kubeconfig to a Secret beside the
object, and prepares the credentials a [`Workload`](workload.md) uses to deploy onto it. The only
cloud so far is DigitalOcean (DOKS); EKS and GKE are Phase 4 of the [roadmap](../roadmap.md).

It is a namespaced composite resource in `platform.railway.crossplane.io/v1alpha1`, applied
directly (no claim). See the [Platform APIs overview](overview.md) for how it relates to the other
kinds.

**Proof status.** Proven live on 2026-12-05, once, from the Railway-hosted plane
([2026-12-05 report](../reports/2026-12-05.md)): the example below (`sfo3`, `s-1vcpu-2gb`, one
node, default version) was `Ready=True` about 7 minutes after DigitalOcean accepted the create, the
node ran Kubernetes v1.37.2, all four status fields were set, the kubeconfig Secret listed the node,
two Workloads deployed through the composed `ProviderConfig`s, and deleting the object removed the
cluster. Not proven live: the refresh of the 7-day credentials, a create from scratch with the
`latest` handling as it is now (see [The version field](#the-version-field)), an explicit version
slug, and what DigitalOcean still holds after a delete (not checked from DigitalOcean's side). The
native harness covers the rendering only, with a fake token.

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
| `spec.version` | string | no | `latest` | Kubernetes version slug the cloud accepts (`doctl kubernetes options versions` on DigitalOcean), or `latest`. With `latest` the cloud picks the version at create and the Composition asks for no upgrade afterwards (see [The version field](#the-version-field)). A lower version than the running one recreates the cluster. |
| `spec.connectionSecretName` | string | no | `<metadata.name>-kubeconfig` | Name of the Secret, in the object's namespace, that receives the kubeconfig. |

`connectionSecretName` is a DNS-1123 name (pattern `^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`, at most 253
characters). A CEL rule refuses `digitalocean-creds` and `railway-creds`, the provider credentials
Secrets, with the message `connectionSecretName must not name a provider credentials Secret`.

### The version field

A version slug is DigitalOcean's name for a Kubernetes release, such as `1.37.2-do.0`.

- **Unset or `latest`.** The create request sends `latest` and DigitalOcean resolves it to a real
  slug (`1.37.2-do.0` on 2026-12-05). As soon as the composed `Cluster` reports its version, the
  Composition renders that reported slug instead of `latest`. So `latest` means "the newest version
  at create", not "keep upgrading": the Composition never asks for a newer version afterwards.
- **Any other slug.** Rendered as given.

The reason is a bug found on the live run of 2026-12-05. With `latest` kept after the create, the
provider asked DigitalOcean to upgrade the cluster to the slug `latest` on every reconcile, and
DigitalOcean refused each time (`422 validation error: invalid version slug`). The composed
`Cluster` showed `Synced=False` while the cluster ran and the `KubernetesCluster` stayed Ready. The
fix was applied to that running cluster: the rendered version became `1.37.2-do.0`, the `Cluster`
went `Synced=True` and stayed so until it was deleted, and no further upgrade call was made. A
create from scratch with the fixed Composition and an explicit slug have not been run live.

## Status and readiness

| Field | Meaning |
|-------|---------|
| `status.kubeconfigSecretName` | Name of the kubeconfig Secret in the object's namespace (`spec.connectionSecretName` or its default). Set from the first reconcile. |
| `status.providerConfig` | Name of the two namespaced `ProviderConfig`s (`kubernetes.m.crossplane.io` and `helm.m.crossplane.io`) composed in the object's namespace. It equals `metadata.name`, and it is what a `Workload`'s `spec.clusterRef.name` resolves to. Set from the first reconcile. |
| `status.clusterId` | The cloud's cluster identifier (the DigitalOcean cluster UUID). Empty until the provider reports it. |
| `status.endpoint` | URL of the cluster's Kubernetes API server. Empty until the provider reports it. |

Crossplane adds `status.conditions`. The object is `Ready=True` once DOKS reports the cluster
running: readiness is the composed `Cluster`'s alone, and the two `ProviderConfig`s count as ready
as soon as they exist. On the live run of 2026-12-05 that took about 7 minutes from the accepted
create. A `Workload` should wait for it: the kubeconfig Secret was read, and worked, once the
object was Ready; whether it is filled any earlier was not checked.

## Credentials

- **The plane's DigitalOcean token.** The cluster is created with the `DIGITALOCEAN_TOKEN` set on
  the control-plane service, which the supervisor turns into the default provider configuration at
  boot ([Deploy the control plane to Railway](../getting-started/deploy-to-railway.md#the-digitalocean-tokens-scopes)
  lists the scopes; the list was corrected on 2026-12-05, a token without `tag:create` is refused
  at cluster create). The object carries no credentials.
- **The kubeconfig Secret is cluster-admin.** The DigitalOcean provider writes the cluster's
  kubeconfig and connection details to the Secret named by `status.kubeconfigSecretName`. Anyone
  who can read Secrets in that namespace holds cluster-admin on the cluster. Two
  `KubernetesCluster`s in one namespace with the same `connectionSecretName` would fight over the
  Secret; the default name avoids that.
- **What the Secret holds.** Seven keys, read off the live cluster on 2026-12-05:
  `attribute.kube_config.0.raw_config` (the whole kubeconfig as one document, and the key the two
  `ProviderConfig`s read) and beside it `attribute.kube_config.0.client_certificate`, `client_key`,
  `cluster_ca_certificate`, `expires_at`, `host` and `token`. A kubeconfig taken from `raw_config`
  listed the cluster's node.
- **Credentials expire.** DOKS credentials expire seven days after they are issued: on the live
  cluster, Ready at 18:02 UTC on 2026-12-05, `expires_at` read `2026-12-12T18:02:26Z`. The provider
  re-reads them on every poll and rewrites the Secret; whether that refresh arrives before the old
  credentials expire has not been observed, because the cluster lived about an hour.

## Cost

The repository's README for this kind states DigitalOcean's prices as: Basic nodes from $12 per
month per node, billed hourly, about $0.02 per hour for one `s-1vcpu-2gb` node, with the DOKS
control plane itself free without HA. The cluster bills for as long as the object exists.

The live run of 2026-12-05 kept the cluster for about 66 minutes, a load balancer for about 36
minutes and a 1 Gi volume for about 35 minutes. The estimate from list prices is under $0.05; it
was not read from the bill.

## Deleting

```console
kubectl delete kubernetescluster hermes-dev -n platform
```

- **Delete the namespace's Workloads first, and wait for them to finish.** The two
  `ProviderConfig`s go with the cluster object, and a `Workload` deleted afterwards cannot reach
  the cluster to remove what it applied, so it hangs on its finalizers. `kubectl delete workload`
  returns at once while the Workload's objects are still being removed in the background, so a
  finished command is not the signal. Wait until the composed objects are gone
  ([Workload, Deleting](workload.md#deleting) has the commands); on 2026-12-05 that took about 70
  to 90 seconds for two Workloads.
- **What the delete did live.** On 2026-12-05, 11 seconds after the delete the composed `Cluster`
  was gone, with the kubeconfig Secret and both `ProviderConfig`s, and the cluster's API endpoint
  had stopped answering.
- **Data on the cluster is deleted with it.** The composed `Cluster` sets
  `destroyAllAssociatedResources: true`, which asks DigitalOcean to delete the load balancers and
  volumes created from inside the cluster (Services of type `LoadBalancer`,
  PersistentVolumeClaims) with the cluster, so that nothing outlives it and keeps billing. The data
  on those volumes is gone. This setting was not put to the test on 2026-12-05: the Workloads were
  deleted first, which already removed the load balancer and the volume.
- **Check the DigitalOcean dashboard afterwards.** A token with the scopes in the runbook cannot
  list load balancers or volumes, so the live run could not confirm from DigitalOcean's side that
  none was left. Look in the dashboard for
  leftover load balancers and volumes after a delete.

## Limits

- One cloud (`digitalocean`) and one node pool, named `default`.
- The name is reserved for the two composed `ProviderConfig`s: do not create a `ProviderConfig` of
  `kubernetes.m.crossplane.io` or `helm.m.crossplane.io` named after a `KubernetesCluster` by hand,
  and do not name a `KubernetesCluster` after an existing `ProviderConfig` of either kind.
- `spec.crossplane.writeConnectionSecretToRef` is accepted and never written: a Crossplane 2.x
  namespaced composite resource publishes no connection Secret of its own. The kubeconfig is in the
  Secret named by `status.kubeconfigSecretName`.
- The key the `ProviderConfig`s read from the kubeconfig Secret,
  `attribute.kube_config.0.raw_config`, was confirmed on the live cluster of 2026-12-05 (see
  [Credentials](#credentials)).
- `latest` is resolved once, at create; the Composition asks for no upgrade afterwards (see
  [The version field](#the-version-field)).

The full contract, including what the Composition renders and what was proven, is in
[`cluster/compositions/kubernetescluster/README.md`](../../cluster/compositions/kubernetescluster/README.md);
the design is in [Cloud and target-cluster
providers](../architecture/control-plane.md#cloud-and-target-cluster-providers).
