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

**Proof status.** Two presets are proven live, once, on a DOKS cluster on 2026-12-05
([2026-12-05 report](../reports/2026-12-05.md)):

- **`helm`:** the ingress-nginx example below was `Ready=True` 42 seconds after it was applied, and
  DigitalOcean assigned the load balancer address about 20 seconds later.
- **`hermes`:** the agent ran, the Workload reached `Ready=True`, and the endpoint answered over
  HTTPS through the Ingress: `/health` returned 200, `/v1/models` returned 401 without the bearer
  key and 200 with it, and plain HTTP was redirected (308) to HTTPS. This needed a fix to the
  container's capabilities, found on that run (see [Security notes](#security-notes-for-hermes)).
  The fix was applied to the live plane by hand for the proof. It was then merged as `9153a8d`
  (PR #28) and deployed to Railway on 2026-12-05 (deployment `b90be3d3`); no Workload has been
  created since that deploy.
- **Deleting** both Workloads: their composed objects were gone from the plane, the target
  namespaces and the PersistentVolume were gone from the cluster, and the load balancer's IP
  stopped answering. DigitalOcean's side was not checked by the session.

Not proven live: the `manifests` preset on DOKS (on the native harness it reaches `Ready=True`
against the control plane's own API server), a real model call (the model key was a placeholder),
`readOnlyRootFilesystem` on the hermes container, and
[publishing the endpoint](#publishing-the-endpoint) to Railway.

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
`ANTHROPIC_API_KEY` or `OPENROUTER_API_KEY`. Create it from files so no key is on a command line.

**The key files must not end with a newline.** `kubectl create secret --from-file` stores the file
byte for byte, so a trailing newline becomes part of the value. On the live run of 2026-12-05 a
newline at the end of `API_SERVER_KEY` made every authenticated request fail with 401: the bearer
token a client sends can never match a key that ends in a newline. Text editors usually add
one. Rewrite each file with `printf %s`, which prints its argument with nothing after it; the
`$(cat ...)` drops the trailing newline and keeps the key itself off the command line. Run
`umask 077` first, so that the files the shell creates are readable by your user only (it holds
for the rest of that shell session):

```console
umask 077
printf %s "$(cat ./downloaded-api-server-key)" > ./api-server-key
printf %s "$(cat ./downloaded-anthropic-key)" > ./anthropic-key

kubectl -n platform create secret generic hermes-dev-env \
  --from-file=API_SERVER_KEY=./api-server-key \
  --from-file=ANTHROPIC_API_KEY=./anthropic-key

rm ./downloaded-api-server-key ./downloaded-anthropic-key ./api-server-key ./anthropic-key
```

Never type a key as a literal argument: it would land in the shell history. Once the Secret
exists, remove the downloaded source files as well as the written key files, as the last line
does. `umask` does not change files that already exist, so the downloaded files keep whatever
permissions they were saved with until they are removed.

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
| `image` | string | no | `nousresearch/hermes-agent:v0.23.4` | The agent image. The default is a pinned release. Any image set here runs with the same securityContext as the default, including the five added capabilities, whether or not it needs them (see [Security notes](#security-notes-for-hermes)). |
| `replicas` | integer | no | `1` | Fixed at 1 (minimum 1, maximum 1): the data volume is ReadWriteOnce. |
| `volumeSize` | string | no | `10Gi` | Size of the data volume mounted at `/opt/data`. A Kubernetes quantity. |
| `storageClassName` | string | no | unset | StorageClass of the data volume; unset takes the cluster default (`do-block-storage` on DOKS). |
| `secretRef.name` | string | yes | | The Secret described above, in the Workload's namespace. |
| `host` | string | no | unset | Ingress host. No Ingress is rendered when unset. A bare DNS name of at most 253 characters: no scheme, user info, port, path or query. |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress (only used when `host` is set). |
| `tlsSecretName` | string | no | unset | Name of the TLS Secret in the target namespace. With `host`, the Ingress serves TLS for that host. Ignored without `host`. A DNS-1123 label. |
| `resources.cpu` | string | no | `"2"` | CPU, as both request and limit. The default does not fit a small node; see the sizing note below. |
| `resources.memory` | string | no | `4Gi` | Memory, as both request and limit. Same note. |

The agent's API authenticates with a bearer token (`API_SERVER_KEY`). With `host` and no
`tlsSecretName` the Ingress serves plain HTTP and that token travels in clear, so set both.

**Sizing.** The default `resources` (cpu `"2"`, memory `4Gi`) do not fit the node size of the
[`KubernetesCluster` example](kubernetescluster.md#example). An `s-1vcpu-2gb` node has 920m CPU and
about 1.5 GB of memory allocatable (what Kubernetes leaves for pods), and on 2026-12-05 the system
pods plus ingress-nginx had already requested 612m of that CPU. A pod asking for 2 CPUs and 4Gi
cannot be scheduled there. The live proof set the values explicitly, with a 1Gi volume:

```yaml
  hermes:
    volumeSize: 1Gi
    resources:
      cpu: 250m
      memory: 512Mi
```

That was enough for the agent to start and answer `/health` and `/v1/models`. No model call was
made, so it says nothing about what real use needs. For the defaults, pick a larger `nodeSize`.

**Changing the Secret.** The Composition copies your Secret into the cluster, and a change takes
time to arrive: on 2026-12-05 a changed Secret reached the target cluster between 2 and 4.5 minutes
after it changed on the plane (provider-kubernetes polls; it does not watch). The agent's pod does
not restart by itself and keeps the old values until it does. After the copy has arrived, restart
it on the target cluster, with that cluster's kubeconfig:

```console
kubectl -n hermes-dev rollout restart deployment hermes-dev
```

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
its own page: [Publish an endpoint to Railway](publish-to-railway.md). Publishing has not been run
against Railway yet; it is proven on the native harness only.

## Deleting

```console
kubectl delete workload hermes-dev -n platform
```

Deletion is asynchronous. The command returns at once and the `Workload` object is gone within
about a second, but the objects it composed are removed in the background: the provider-kubernetes
`Object`s and the provider-helm `Release` on the plane, and through them the namespace, the volume
and the load balancer on the target cluster. On 2026-12-05, for the two example Workloads
together, all of that was gone within about 70 to 90 seconds: every `Object` and the `Release`,
the target namespaces, the PersistentVolume (its reclaim policy is `Delete`, so the data goes with
it), and the load balancer address had stopped answering. That is what the plane and the cluster
showed; DigitalOcean's side was not checked by the session, so look in the DigitalOcean dashboard
for a leftover load balancer or volume.

Delete in this order:

1. The Workloads.
2. Wait until their composed objects are gone. On the plane, this lists what is left:

   ```console
   kubectl get object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io -n platform
   ```

3. Only then the [`KubernetesCluster`](kubernetescluster.md#deleting). The removals in step 2 use
   the cluster's `ProviderConfig`s, which go away with the cluster object. A Workload whose cleanup
   is cut off that way hangs on its finalizers.

## Security notes for hermes

- **The container starts as root.** The default image (`nousresearch/hermes-agent:v0.23.4`, built
  on s6-overlay, a small init system for containers) starts as root, prepares its directories, and
  then drops to the user `hermes`, uid 10000. So `runAsNonRoot` cannot be set: on 2026-12-05 a pod
  forced to run as uid 10000 failed during start-up.
- **Capabilities.** A capability is one slice of root's power, such as changing a file's owner.
  The container drops `ALL` capabilities and adds back five: `CHOWN`, `SETUID`, `SETGID`,
  `DAC_OVERRIDE` and `FOWNER`. These are the smallest set tried that worked, not a proven minimum.
  With `ALL` dropped and nothing added, which is what the Composition rendered before the fix in
  PR #28 (merged as `9153a8d` and deployed on 2026-12-05), the pod crash-looped at start-up. With only `CHOWN`, `SETUID` and `SETGID` the container
  ran but its API never listened. `DAC_OVERRIDE` and `FOWNER` were then added together and were
  not tried apart; finding out whether one of them is enough is a follow-up.
  `allowPrivilegeEscalation: false` and the `RuntimeDefault` seccomp profile stay set. The
  [2026-12-05 report](../reports/2026-12-05.md) has the errors, and
  [the Composition README](../../cluster/compositions/workload/README.md#the-hermes-containers-capabilities)
  the contract.
- **`DAC_OVERRIDE` and `FOWNER` are the broad ones.** `DAC_OVERRIDE` bypasses file permission
  checks (read, write and execute). `FOWNER` bypasses the ownership checks on operations such as
  `chmod`.
- **A custom image gets the same capabilities.** An image set through `spec.hermes.image` runs
  with the same securityContext, these five capabilities included, whether or not it needs them.
  There is no field to turn them off.
- **`readOnlyRootFilesystem` is not set** and has not been tested.
- **Hermes warns about an unsandboxed terminal.** At start the agent logs: "API server is
  network-accessible (0.0.0.0) AND the terminal backend is 'local' (unsandboxed)". The preset binds
  the API to `0.0.0.0` on purpose, so that the Service can reach it, and does not configure the
  terminal backend. In plain words: the agent's `local` terminal backend runs commands inside this
  container, which starts as root and carries the capabilities above. There is no sandbox between
  those commands and the container. The warning is recorded here as seen on 2026-12-05; nothing was
  changed because of it. Until that is looked at, set `host` together with `tlsSecretName` and keep
  `API_SERVER_KEY` server-side.
- **NetworkPolicy: not checked.** Whether a NetworkPolicy restricts traffic to or from the
  Workload's namespace was not checked.

## Limits

- **`create workloads` is a powerful permission.** Every Workload runs with the cluster-admin
  kubeconfig of its cluster, the `helm` preset is admin-equivalent on the target cluster (a chart
  can create cluster-scoped objects), and `hermes.secretRef` can copy any Secret in the namespace
  into the cluster. Grant it to the operators of the cluster, not to tenants, and keep it apart
  from read access. A reduced-RBAC kubeconfig per workload is a follow-up, not built.
- **One Workload per `targetNamespace`.** Two Workloads naming the same target namespace both
  manage it, and the first one deleted removes the namespace under the other.
- **Delete Workloads before their `KubernetesCluster`, and wait for the cleanup.** Otherwise they
  hang on finalizers, because the credentials they need to clean up are gone. See
  [Deleting](#deleting).
- **A changed `hermes` Secret arrives late and restarts nothing.** See "Changing the Secret" under
  [hermes](#hermes).
- **The `hermes` source Secret is held while the Workload exists.** It carries a finalizer, so
  deleting it before the Workload hangs until the Workload is gone. If it is missing, the agent's
  pod waits in `CreateContainerConfigError` until it appears.
- **Creation is eventual.** All composed resources are created in one pass, so an object whose
  namespace does not exist yet fails its first apply and succeeds on a retry.
- **`hermes` runs one replica.** Its container starts as root and drops to uid 10000, so
  `runAsNonRoot` cannot be set, and `readOnlyRootFilesystem` is untested and not set (see
  [Security notes](#security-notes-for-hermes)).
- **The `hermes` default `resources` need a node larger than `s-1vcpu-2gb`.** See the sizing note
  under [hermes](#hermes).

The full contract, including what each preset renders object by object, the guardrails and what
was proven, is in
[`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md); the
design is in [The Workload API](../architecture/control-plane.md#the-workload-api).
