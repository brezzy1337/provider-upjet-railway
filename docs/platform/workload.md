# Workload

A `Workload` runs something inside a cluster the control plane provisioned. `spec.clusterRef` names
the [`KubernetesCluster`](kubernetescluster.md) in the same namespace, `spec.preset` says what to
deploy, and exactly one block named after the preset carries its settings:

| Preset | What it deploys | Use it for |
|--------|-----------------|------------|
| [`hermes`](#hermes) | A [Hermes](https://hermes-agent.nousresearch.com) agent: Deployment, PersistentVolumeClaim, Service, a Secret copied from the plane, and an Ingress when `host` is set | An agent, with a small schema made for it |
| [`helm`](#helm) | One Helm chart, as a provider-helm `Release` | Anything that ships as a chart, such as an ingress controller |
| [`manifests`](#manifests) | The Kubernetes objects you list, one provider-kubernetes `Object` each | Anything else |

It is a namespaced composite resource in `platform.railway.crossplane.io/v1alpha1`, applied
directly (no claim). See the [Platform APIs overview](overview.md) for how it relates to the other
kinds.

**Proof status.** Proven on the native harness only, by applying Workloads onto the control plane's
own API server: `manifests` reaches `Ready=True`; the `hermes` objects are applied but no Pod runs
there, so its readiness is unproven; the `helm` Release is rendered and its spec checked. Nothing
has run on a live DOKS cluster yet, so the Hermes image, the Ingress and the endpoint answering are
not proven.

## Common fields

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `spec.clusterRef.name` | string | yes | | The `KubernetesCluster` in this namespace. A DNS-1123 label. |
| `spec.preset` | string | yes | | `hermes`, `helm` or `manifests`. Exactly the block of the same name must be set. |
| `spec.targetNamespace` | string | no | `metadata.name` | Namespace inside the target cluster that every rendered object gets; the Composition creates it. When you rely on the default, `metadata.name` must be a DNS-1123 label. |
| `spec.hermes`, `spec.helm`, `spec.manifests` | object | the one that matches `preset` | | The preset's settings, below. |
| `spec.publish` | object | no | | Write the endpoint to a Railway service. See [Publishing the endpoint](#publishing-the-endpoint). |

A `Workload` must sit in its cluster's namespace: `clusterRef` has no namespace field, and a
Workload elsewhere finds no `ProviderConfig` and stays `Synced=False`. Wait for the
`KubernetesCluster` to be `Ready=True` first.

## hermes

The agent reads its configuration from a Secret you create first, in the Workload's namespace. Its
keys are Hermes environment variables: at least `API_SERVER_KEY` and one model key such as
`ANTHROPIC_API_KEY` or `OPENROUTER_API_KEY`. Create it from files so no key is on a command line:

```console
kubectl -n platform create secret generic hermes-dev-env \
  --from-file=API_SERVER_KEY=./api-server-key \
  --from-file=ANTHROPIC_API_KEY=./anthropic-key
```

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: Workload
metadata:
  name: hermes-dev
  namespace: platform
spec:
  clusterRef:
    name: hermes-dev
  preset: hermes
  hermes:
    secretRef:
      name: hermes-dev-env
    host: hermes.example.com
    tlsSecretName: hermes-dev-tls
```

With `host`, the cluster needs an ingress controller of class `nginx` (the [`helm`](#helm) example
installs one). With `tlsSecretName`, a `kubernetes.io/tls` Secret of that name must exist in the
target namespace inside the cluster (here `hermes-dev`), from cert-manager or created by hand once
the Composition has made the namespace.

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `image` | string | no | `nousresearch/hermes-agent:v0.23.4` | The agent image. The default is a pinned release. |
| `replicas` | integer | no | `1` | Fixed at 1 (minimum 1, maximum 1): the data volume is ReadWriteOnce. |
| `volumeSize` | string | no | `10Gi` | Size of the data volume mounted at `/opt/data`. A Kubernetes quantity. |
| `storageClassName` | string | no | unset | StorageClass of the data volume; unset takes the cluster default (`do-block-storage` on DOKS). |
| `secretRef.name` | string | yes | | The Secret described above, in the Workload's namespace. |
| `host` | string | no | unset | Ingress host. No Ingress is rendered when unset. A bare DNS name of at most 253 characters: no scheme, user info, port, path or query. |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress (only used when `host` is set). |
| `tlsSecretName` | string | no | unset | Name of the TLS Secret in the target namespace. With `host`, the Ingress serves TLS for that host. Ignored without `host`. A DNS-1123 label. |
| `resources.cpu` | string | no | `"2"` | CPU, as both request and limit. |
| `resources.memory` | string | no | `4Gi` | Memory, as both request and limit. |

The agent's API authenticates with a bearer token (`API_SERVER_KEY`). With `host` and no
`tlsSecretName` the Ingress serves plain HTTP and that token travels in clear, so set both.

## helm

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: Workload
metadata:
  name: ingress-nginx
  namespace: platform
spec:
  clusterRef:
    name: hermes-dev
  preset: helm
  helm:
    chart:
      repository: https://kubernetes.github.io/ingress-nginx
      name: ingress-nginx
      version: 4.13.0
    values:
      controller:
        replicaCount: 1
```

`4.13.0` is the version the harness fixture pins; check the current chart version before applying.

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `chart.repository` | string | see below | | Helm repository URL. With `chart.name`, the chart to pull when `url` is unset. |
| `chart.name` | string | see below | | Chart name in the repository. |
| `chart.url` | string | see below | | URL of a chart package (`.tgz` or `oci://`); overrides `repository` and `name`. |
| `chart.version` | string | yes | | Chart version, an exact pin. |
| `values` | object | no | | Chart values, passed through to the Release. |
| `releaseName` | string | no | `metadata.name` | Helm release name. At most 53 characters. |
| `skipCreateNamespace` | boolean | no | `false` | `false`: the Composition owns `targetNamespace`. `true`: the Release creates the namespace on install if it is missing, and nothing deletes it with the Workload. |

CEL rules require `chart.url`, or both `chart.repository` and `chart.name` (`spec.helm.chart needs
url, or repository and name`), and always `chart.version` (`helm.chart.version is required (an
unpinned chart floats)`).

## manifests

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: Workload
metadata:
  name: hello
  namespace: platform
spec:
  clusterRef:
    name: hermes-dev
  preset: manifests
  targetNamespace: hello
  manifests:
    items:
    - apiVersion: v1
      kind: ConfigMap
      metadata:
        name: hello
      data:
        greeting: hi
```

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `items` | array | yes | | 1 to 50 Kubernetes objects. Every item needs `apiVersion` and `kind`. |
| `allowClusterScoped` | boolean | no | `false` | Allow the cluster-scoped kinds listed below in `items`. |

The preset applies what you give it with the cluster's admin credentials, so it comes with
restrictions:

- **The namespace is not yours to choose per item.** Every item's `metadata.namespace` is
  overwritten with `targetNamespace`.
- **Cluster-scoped kinds need a flag.** `Namespace`, `ClusterRole`, `ClusterRoleBinding`,
  `CustomResourceDefinition`, `PersistentVolume`, `StorageClass`, `Node`,
  `MutatingWebhookConfiguration`, `ValidatingWebhookConfiguration`, `APIService`, `PriorityClass`
  and `List` are refused at admission (`cluster-scoped kinds in spec.manifests.items need
  spec.manifests.allowClusterScoped`) unless `allowClusterScoped` is true. Items of those kinds get
  no namespace override.
- **Some pod settings are refused early.** A `hostPath` volume, a privileged container or init
  container, or `hostNetwork`, `hostPID` or `hostIPC` set to true in a Pod, a workload's pod
  template or a CronJob's job template stops the whole Workload: nothing is applied, and the
  `Synced` condition carries a message that names the item.
- **Pod Security Admission enforces the rest.** The namespace the Composition creates is labelled
  `pod-security.kubernetes.io/enforce: baseline`, so the target cluster refuses privileged
  containers, `hostPath` volumes, host namespaces, `hostPort` and dangerous capabilities for every
  Pod in it. This applies to the `helm` preset's namespace as well. A workload that needs more than
  baseline has to bring its own namespace (`allowClusterScoped` with a `Namespace` item, or
  `skipCreateNamespace` with a chart that creates the namespace).

## Status

| Field | Meaning |
|-------|---------|
| `status.targetNamespace` | The namespace inside the target cluster (`spec.targetNamespace` or `metadata.name`). |
| `status.providerConfig` | Name of the `ProviderConfig`s the composed resources use (`spec.clusterRef.name`). |
| `status.endpoint` | `hermes`: `https://<host>` when `host` and `tlsSecretName` are set, `http://<host>` with `host` alone, else `http://<name>.<targetNamespace>.svc:8642`. Empty for `helm` and `manifests`. |
| `status.objects` | Number of preset resources the Composition rendered: `1 + len(items)` for `manifests`, 1 or 2 for `helm`, 5 or 6 for `hermes`. |
| `status.publish`, `status.publishedVariable`, `status.publishedValue` | Only with `spec.publish`; see [Publish an endpoint to Railway](publish-to-railway.md#reading-the-result). |

The first four are set from the first reconcile. Crossplane adds `status.conditions`: `Synced`
carries the template's refusals, and `Ready` is true once every composed resource is ready. For
`hermes` that means the Deployment reports `Available`; for `helm`, that the chart's workloads are
up. With `spec.publish`, the published Secret and `Variable` count too.

```console
kubectl get workload -n platform
kubectl get workload hermes-dev -n platform -o jsonpath='{.status}'
```

## Publishing the endpoint

A `hermes` Workload with `host` and `tlsSecretName` can write its `https://` endpoint to an
existing Railway service as a variable, so the application that calls the agent reads the URL from
its own environment. It is optional, it needs a grant from the operator of the plane, and it has
its own page: [Publish an endpoint to Railway](publish-to-railway.md).

## Limits

- **`create workloads` is a powerful permission.** Every Workload runs with the cluster-admin
  kubeconfig of its cluster, the `helm` preset is admin-equivalent on the target cluster (a chart
  can create cluster-scoped objects), and `hermes.secretRef` can copy any Secret in the namespace
  into the cluster. Grant it to the operators of the cluster, not to tenants, and keep it apart
  from read access. A reduced-RBAC kubeconfig per workload is a follow-up, not built.
- **One Workload per `targetNamespace`.** Two Workloads naming the same target namespace both
  manage it, and the first one deleted removes the namespace under the other.
- **Delete Workloads before their `KubernetesCluster`.** Otherwise they hang on finalizers, because
  the credentials they need to clean up are gone.
- **The `hermes` source Secret is held while the Workload exists.** It carries a finalizer, so
  deleting it before the Workload hangs until the Workload is gone. If it is missing, the agent's
  pod waits in `CreateContainerConfigError` until it appears.
- **Creation is eventual.** All composed resources are created in one pass, so an object whose
  namespace does not exist yet fails its first apply and succeeds on a retry.
- **`hermes` runs one replica**, and `runAsNonRoot` and `readOnlyRootFilesystem` are not set on its
  container until a live run shows the image supports them.

The full contract, including what each preset renders object by object, the guardrails and what
was proven, is in
[`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md); the
design is in [The Workload API](../architecture/control-plane.md#the-workload-api).
