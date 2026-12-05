# Workload

A `Workload` runs something inside a cluster the control plane provisioned. `spec.clusterRef` names
the [`KubernetesCluster`](kubernetescluster.md) in the same namespace, `spec.preset` says what to
deploy, and exactly one block named after the preset carries its settings:

| Preset | What it deploys | Use it for |
|--------|-----------------|------------|
| [`hermes`](#hermes) | A [Hermes](https://hermes-agent.nousresearch.com) agent: Deployment, PersistentVolumeClaim, Service, a Secret copied from the plane, and an Ingress when `host` is set | An agent, with a small schema made for it |
| [`openclaw`](#openclaw) | An [OpenClaw](https://github.com/openclaw/openclaw) Gateway: the same objects as `hermes`, plus a ConfigMap that seeds its configuration | A second ready-to-go agent |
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

The `openclaw` preset is in PR #30, which was open and not merged on 2026-12-05. It has not been
run on a cluster at all. It was rendered on the native harness that day: all seven objects were
applied to the harness plane. The harness has no nodes, so no pod started there. What is proven
and what is not is listed under [What is proven for openclaw](#what-is-proven-for-openclaw).

## Common fields

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `spec.clusterRef.name` | string | yes | | The `KubernetesCluster` in this namespace. A DNS-1123 label. |
| `spec.preset` | string | yes | | `hermes`, `openclaw`, `helm` or `manifests`. Exactly the block of the same name must be set. |
| `spec.targetNamespace` | string | no | `metadata.name` | Namespace inside the target cluster that every rendered object gets; the Composition creates it. When you rely on the default, `metadata.name` must be a DNS-1123 label. |
| `spec.hermes`, `spec.openclaw`, `spec.helm`, `spec.manifests` | object | the one that matches `preset` | | The preset's settings, below. |
| `spec.publish` | object | no | | Write the endpoint to a Railway service. Only with `preset: hermes`. See [Publishing the endpoint](#publishing-the-endpoint). |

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

## openclaw

[OpenClaw](https://github.com/openclaw/openclaw) is a self-hosted AI agent gateway. Third-party
comparison articles read on 2026-12-05 describe it as under the MIT license, stewarded by the
OpenClaw Foundation, and the closest peer of Hermes Agent; that is their account, not something
checked here. The user decided on 2026-12-05 to add it as another ready-to-go workload. The preset
follows the Kubernetes manifests OpenClaw publishes itself
([docs.openclaw.ai/install/kubernetes](https://docs.openclaw.ai/install/kubernetes)): one pod, a
state volume at `/home/node/.openclaw`, port 18789, a ConfigMap that seeds `openclaw.json`, and an
init container that copies it.

**Not run on a cluster yet.** Everything in this section describes what the Composition renders.
What it says about OpenClaw's own behaviour was read on 2026-12-05 from OpenClaw's Kubernetes and
Docker install pages and was not observed on a running Gateway. See
[What is proven](#what-is-proven-for-openclaw) below before relying on it.

The Gateway reads its credentials from a Secret you create first, in the Workload's namespace. It
must hold `OPENCLAW_GATEWAY_TOKEN` for clients to connect, and it should hold at least one model
provider key: `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY` or `OPENROUTER_API_KEY`. The
gateway token is a long random string you choose; it is what a client presents to the Gateway.
Every key of the Secret becomes an environment variable of the Gateway. Neither the token nor a
provider key is checked at admission: the schema cannot see which keys the Secret holds. A missing
token shows only when the pod runs (see the troubleshooting note below).

Create the Secret from files, as for [hermes](#hermes) and for the same reasons: `umask 077` so
that the files the shell writes are yours only, and `printf %s` so that no value ends with a
newline:

```console
umask 077
printf %s "$(cat ./saved-gateway-token)" > ./gateway-token
printf %s "$(cat ./downloaded-anthropic-key)" > ./anthropic-key

kubectl -n platform create secret generic openclaw-dev-env \
  --from-file=OPENCLAW_GATEWAY_TOKEN=./gateway-token \
  --from-file=ANTHROPIC_API_KEY=./anthropic-key

rm ./saved-gateway-token ./downloaded-anthropic-key ./gateway-token ./anthropic-key
```

Keep your own copy of the gateway token somewhere safe before the last line removes it: you need
it to sign in. Never type a token or a key as a literal argument.

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: Workload
metadata:
  name: openclaw-dev
  namespace: platform
spec:
  clusterRef:
    name: hermes-dev
  preset: openclaw
  openclaw:
    secretRef:
      name: openclaw-dev-env
    host: openclaw.example.com
    tlsSecretName: openclaw-dev-tls
```

This example needs an ingress controller of class `nginx` on the cluster (the [`helm`](#helm)
example installs one) and a `kubernetes.io/tls` Secret named `openclaw-dev-tls` in the target
namespace inside the cluster (here `openclaw-dev`).

Two rules apply to `host`, and both are enforced at admission:

- **`host` needs `tlsSecretName`.** An openclaw Workload with `host` and no `tlsSecretName` is
  refused (`spec.openclaw.host requires spec.openclaw.tlsSecretName ...`). Without TLS the gateway
  token and the Control UI would travel in clear.
- **`host` is fixed at creation.** Setting, changing or removing `host` on an existing Workload is
  refused (`spec.openclaw.host cannot be changed after creation ...`). See
  "`host` is fixed at creation" below for the reason and the remedy.

Leave out both `host` and `tlsSecretName` to run the Gateway with no public endpoint. That is the
safer way to start; see "What this exposes" below.

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `image` | string | no | `ghcr.io/openclaw/openclaw:2026.11.10-slim` | The Gateway image. The default is a pinned release; why this tag was chosen is in [The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the Composition README. Any image set here runs with the same securityContext (see [Security notes](#security-notes-for-openclaw)). |
| `volumeSize` | string | no | `10Gi` | Size of the state volume mounted at `/home/node/.openclaw`. A Kubernetes quantity. |
| `storageClassName` | string | no | unset | StorageClass of the state volume; unset takes the cluster default (`do-block-storage` on DOKS). OpenClaw needs local or block storage, not NFS. |
| `secretRef.name` | string | yes | | The Secret described above, in the Workload's namespace. |
| `host` | string | no | unset | Ingress host. No Ingress is rendered when unset. A bare DNS name of at most 253 characters: no scheme, user info, port, path or query. Requires `tlsSecretName`. Fixed at creation: it cannot be set, changed or removed on an existing Workload (see below). |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress (only used when `host` is set). |
| `tlsSecretName` | string | with `host` | unset | Name of the TLS Secret in the target namespace. Required when `host` is set: the Ingress serves TLS for that host. It can be changed later, but not removed while `host` is set. Allowed and ignored without `host`. A DNS-1123 label. |
| `resources.cpu` | string | no | unset: request `250m`, limit `1` | CPU of the Gateway container. A value set here is both request and limit. |
| `resources.memory` | string | no | unset: request `512Mi`, limit `2Gi` | Memory of the Gateway container. Same rule. |

There is no `replicas` field: the Deployment always has one replica, because two Gateways must
never share the state volume.

**Reaching the Gateway.** `status.endpoint` has two forms: `https://<host>` when `host` is set,
and otherwise the in-cluster URL `http://<name>.<targetNamespace>.svc:18789`. The Gateway serves
its Control UI, the web page you manage it from, on that endpoint. You sign in with the gateway
token, the value you stored as `OPENCLAW_GATEWAY_TOKEN`.

- **With `host`:** open `https://<host>` in a browser. The Composition allows the Control UI from
  exactly one origin, that endpoint.
- **Without `host`:** the Gateway is reachable inside the cluster only. From your machine, forward
  the port with the target cluster's kubeconfig (`kubectl -n openclaw-dev port-forward
  service/openclaw-dev 18789:18789`). No allowed origin is written in this case, and how the
  Control UI behaves through a port-forward was not tried.

**What this exposes.** OpenClaw is an AI agent that can run tools, and its model provider keys sit
in the pod's environment. With `host` set, it is reachable on a public endpoint behind one shared
bearer token, the gateway token. A leaked token, or a prompt injection (text the agent reads and
then follows as an instruction), can lead to the provider keys being read out and to the agent
acting inside the pod. The pod can reach the cluster network: the Composition applies no
NetworkPolicy. What to do about it:

- **Use a long random gateway token**, and treat it like a password.
- **To rotate the token**, change the source Secret and restart the pod (see "Changing the Secret"
  below). The old token stays valid until the pod restarts.
- **Scope the provider key and set a spend limit** at the model provider, so that a leaked key
  costs a bounded amount.
- **Prefer no `host`** and `kubectl port-forward` until you need the public endpoint. Remember that
  `host` is fixed at creation, so adding it later means recreating the Workload.

**What differs from OpenClaw's own manifest.** Three differences matter to a user:

- **TLS is required with `host`.** OpenClaw's manifest has no Ingress at all; the Composition
  renders one only with a TLS Secret.
- **The credentials come from your Secret**, through `secretRef`: every key in it becomes an
  environment variable. OpenClaw's manifest names its keys one by one, and there a missing token
  keeps the pod from starting; here it does not.
- **The image is pinned to `ghcr.io/openclaw/openclaw:2026.11.10-slim`**, not the tag in
  OpenClaw's manifest.

The full list, and the reason for the pin, are in
[The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the
Composition README.

**`host` is fixed at creation.** The init container copies `openclaw.json` from the ConfigMap to
the state volume only when the file is not there yet, and after the first boot OpenClaw reads and
edits the copy on the volume. The Control UI's allowed origin, `https://<host>`, is in that file,
so it is written once. A later `host` would move the Ingress while the Gateway still allowed the
old origin. That is why an update that sets, changes or removes `host` is refused. To change it,
delete the Workload and create it again with the new `host`. Deleting the Workload deletes the
volume claim too; whether the data on the volume survives depends on the StorageClass's reclaim
policy, and this was not run. Choose `host` before the first apply.

**Sizing.** Unset, the Gateway requests 250m CPU and 512Mi of memory under a limit of 1 CPU and
2Gi; these are OpenClaw's own values. The requests are meant to fit one `s-1vcpu-2gb` node, which
the hermes defaults do not. On paper the CPU request does: on 2026-12-05 such a node had 920m CPU
allocatable, of which the system pods plus ingress-nginx had requested 612m. Whether the pod
schedules and runs there has not been tried. A value set in `resources` is used as both request
and limit.

**Changing the Secret** works as for hermes: the copy reaches the cluster on provider-kubernetes's
next poll and the pod does not restart by itself (`kubectl -n openclaw-dev rollout restart
deployment openclaw-dev` on the target cluster). The delay was measured for hermes, not for
openclaw.

**Troubleshooting: the pod runs but no client can connect.** Check that the Secret holds
`OPENCLAW_GATEWAY_TOKEN`. Nothing checks the Secret's keys at admission, so a Workload whose
Secret lacks the token is accepted, its pod is started, and the fault shows only at runtime; no
status field names it. `kubectl -n platform describe secret openclaw-dev-env` lists the key names
and sizes without printing the values. Add the missing key to the Secret, wait for the copy to
reach the cluster, and restart the pod as above. What the Gateway does without a token was not
run.

### What is proven for openclaw

- **Rendered on the native harness, 2026-12-05.** All seven objects of an openclaw Workload with
  `host` and `tlsSecretName` (Namespace, Secret, ConfigMap, PersistentVolumeClaim, Deployment,
  Service and Ingress) were applied to the harness plane. The harness has no nodes, so no pod
  started.
- **The two `host` rules, tried by hand on the harness plane, 2026-12-05.** A Workload with `host`
  and no `tlsSecretName` was refused at admission, and so was an update that changed `host` on an
  existing Workload. Both refusals carry a readable message. The automated harness checks and
  their result are in the
  [2026-12-05 report](../reports/2026-12-05.md#session-4-2026-12-05-duplicate-test-and-the-openclaw-preset).
- **Not run on a real cluster.** Unproven live: that the pod starts, the init container under its
  hardened securityContext (see [Security notes](#security-notes-for-openclaw)), the three probes,
  the `lan` bind behind a Service, the Control UI through the Ingress, WebSocket connections
  through ingress-nginx, scheduling on an `s-1vcpu-2gb` node, recreating a Workload to change
  `host`, and a model call. The Ingress carries two nginx timeout annotations
  (`proxy-read-timeout` and `proxy-send-timeout`, both 3600 seconds) for WebSocket; the need for
  them comes from a third-party guide and is unverified.
- **Proving it live means creating a DOKS cluster**, which costs money. Whether and when to run
  it is the user's decision; it is not scheduled.

The contract is in
[The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the
Composition README.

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
| `status.endpoint` | `hermes`: `https://<host>` when `host` and `tlsSecretName` are set, `http://<host>` with `host` alone, else `http://<name>.<targetNamespace>.svc:8642`. `openclaw`: `https://<host>` when `host` is set (it requires `tlsSecretName`), else `http://<name>.<targetNamespace>.svc:18789`. Empty for `helm` and `manifests`. |
| `status.objects` | Number of preset resources the Composition rendered: `1 + len(items)` for `manifests`, 1 or 2 for `helm`, 5 or 6 for `hermes`, 6 or 7 for `openclaw`. |
| `status.publish`, `status.publishedVariable`, `status.publishedValue` | Only with `spec.publish`; see [Publish an endpoint to Railway](publish-to-railway.md#reading-the-result). |

The first four are set from the first reconcile. Crossplane adds `status.conditions`: `Synced`
carries the template's refusals, and `Ready` is true once every composed resource is ready. For
`hermes` and `openclaw` that means the Deployment reports `Available`; for `helm`, that the chart's
workloads are up. With `spec.publish`, the published Secret and `Variable` count too.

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

Publishing is for `hermes` only. A Workload of any other preset that sets `spec.publish` is refused
at admission, an `openclaw` Workload included, although it has an endpoint. Extending publishing to
`openclaw` is a possible follow-up; it is not decided.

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
- **Capabilities.** A capability is one slice of root's power, such as changing a file's owner. The
  container drops `ALL` capabilities and adds back five: `CHOWN`, `SETUID`, `SETGID`, `DAC_OVERRIDE`
  and `FOWNER`. These are the smallest set tried that worked, not a proven minimum. With `ALL`
  dropped and nothing added, which is what the Composition rendered before the fix in PR #28 (merged
  as `9153a8d` and deployed on 2026-12-05), the pod crash-looped at start-up. With only `CHOWN`,
  `SETUID` and `SETGID` the container ran but its API never listened. `DAC_OVERRIDE` and `FOWNER`
  were then added together and were not tried apart; finding out whether one of them is enough is a
  follow-up. `allowPrivilegeEscalation: false` and the `RuntimeDefault` seccomp profile stay set.
  The [2026-12-05 report](../reports/2026-12-05.md) has the errors, and [the Composition
  README](../../cluster/compositions/workload/README.md#the-hermes-containers-capabilities) the
  contract.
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

## Security notes for openclaw

These describe the rendered pod. None of it has been run on a cluster yet.

- **Read "What this exposes" first.** It is under [openclaw](#openclaw): what a public endpoint
  behind one shared token means for an agent that holds provider keys, and what to do about it.
- **Neither container runs as root.** The Gateway and the init container run as uid and gid 1000,
  and both set `runAsNonRoot: true`.
- **No capabilities.** Both containers drop `ALL` capabilities and add none back. The `hermes`
  container needs five.
- **The root filesystem is read-only**, in both containers. The manifest gives the Gateway two
  writable places: the state volume at `/home/node/.openclaw` and `/tmp`, which is a directory of
  an `emptyDir` volume. Whether the Gateway writes anywhere else has not been observed.
- **Also set:** `allowPrivilegeEscalation: false` in both containers, the `RuntimeDefault` seccomp
  profile, and no ServiceAccount token mounted in the pod.
- **The init container is restricted further than in OpenClaw's manifest.** OpenClaw's sets only
  the user and group there; the Composition gives it the same restrictions as the Gateway
  container. The init image has not been run under them, so this is unproven live.
- **A custom image gets the same securityContext.** An image set through `spec.openclaw.image` has
  to work as uid 1000 on a read-only root filesystem.
- **The Gateway listens on all interfaces of the pod** (`lan`), on purpose, so that the Service can
  reach it. The gateway token is what authenticates a caller. A `host` is served over TLS only,
  which the schema enforces. Keep the token server-side.
- **No NetworkPolicy is applied.** The Composition renders none, so the pod can reach the cluster
  network. Whether anything else on the cluster restricts traffic to or from the Workload's
  namespace was not checked.

[The openclaw container's security
context](../../cluster/compositions/workload/README.md#the-openclaw-containers-security-context) in
the Composition README has the contract.

## Limits

- **`create workloads` is a powerful permission.** Every Workload runs with the cluster-admin
  kubeconfig of its cluster, the `helm` preset is admin-equivalent on the target cluster (a chart
  can create cluster-scoped objects), and `hermes.secretRef` or `openclaw.secretRef` can copy any
  Secret in the namespace into the cluster. Grant it to the operators of the cluster, not to
  tenants, and keep it apart from read access. A reduced-RBAC kubeconfig per workload is a
  follow-up, not built.
- **One Workload per `targetNamespace`.** Two Workloads naming the same target namespace both
  manage it, and the first one deleted removes the namespace under the other.
- **Delete Workloads before their `KubernetesCluster`, and wait for the cleanup.** Otherwise they
  hang on finalizers, because the credentials they need to clean up are gone. See
  [Deleting](#deleting).
- **A changed `hermes` or `openclaw` Secret arrives late and restarts nothing.** See "Changing the
  Secret" under [hermes](#hermes).
- **The `hermes` or `openclaw` source Secret is held while the Workload exists.** It carries a
  finalizer, so deleting it before the Workload hangs until the Workload is gone. If it is missing,
  the agent's pod waits in `CreateContainerConfigError` until it appears.
- **An `openclaw` `host` needs `tlsSecretName` and is fixed at creation.** A Workload with `host`
  and no TLS Secret is refused, and so is setting, changing or removing `host` later; to change
  it, recreate the Workload. See [openclaw](#openclaw).
- **`openclaw` has not been run on a cluster.** See
  [What is proven](#what-is-proven-for-openclaw).
- **Only `hermes` can publish its endpoint to Railway.** See
  [Publishing the endpoint](#publishing-the-endpoint).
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
