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

**Which kubeconfig.** A `Workload` is created, changed and deleted with the plane's applier
kubeconfig, `kubeconfig-applier`; the admin kubeconfig `kubeconfig-external` is refused by
[the one door](../getting-started/deploy-to-railway.md#the-one-door) (added 2026-12-10 and
exercised on the live plane that day,
[Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
The applier also creates the Secrets a `Workload` names, but it cannot
read Secrets: create them with `kubectl create secret`, as below, and read them, or the composed
`Object`s and `Release`s, with the admin kubeconfig
([Which kubeconfig for what](../getting-started/deploy-to-railway.md#which-kubeconfig-for-what)).
The commands below assume both were downloaded to `.work/`. Commands against a target cluster use
that cluster's own kubeconfig. The live runs of 2026-12-05 and 2026-12-06 predate the door and
used the admin kubeconfig.

**Proof status.** Two presets are proven live, once, on a DOKS cluster on 2026-12-05
([2026-12-05 report](../reports/2026-12-05.md)):

- **`helm`:** the ingress-nginx example below was `Ready=True` 42 seconds after it was applied, and
  DigitalOcean assigned the load balancer address about 20 seconds later.
- **`hermes`:** the agent ran, the Workload reached `Ready=True`, and the endpoint answered over
  HTTPS through the Ingress: `/health` returned 200, `/v1/models` returned 401 without the bearer
  key and 200 with it, and plain HTTP was redirected (308) to HTTPS. This needed a fix to the
  container's capabilities, found on that run (see [Security notes](#security-notes-for-hermes)).
  The fix was applied to the live plane by hand for the proof. It was then merged as `9153a8d`
  (PR #28) and deployed to Railway on 2026-12-05 (deployment `b90be3d3`); the next hermes
  Workload was created on 2026-12-10, without `host`, and reached `Ready=True` with its pod
  `1/1 Running`; no HTTPS endpoint and no model call in that run
  ([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
  The `helm` and `openclaw` Workloads of the openclaw run of 2026-12-05 used the PR #30 branch's
  Composition, loaded by hand.
- **Deleting** both Workloads: their composed objects were gone from the plane, the target
  namespaces and the PersistentVolume were gone from the cluster, and the load balancer's IP
  stopped answering. DigitalOcean's side was not checked by the session.

The `manifests` preset ran on a DOKS cluster once, on 2026-12-06, from the Railway-hosted plane
(deployment `21e070ea`): one Workload with a Deployment of two replicas of a pause image in its
target namespace was `Ready=True`, with both pods `Running`, and deleting it left no composed
Object on the plane
([2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)).
Only that one small manifest was tried.

Not proven live: a real model call (the model key was a placeholder), `readOnlyRootFilesystem` on
the hermes container, and [publishing the endpoint](#publishing-the-endpoint) to Railway.

The `openclaw` preset was merged on 2026-12-06 as `6260da7` (PR #30) and deployed to Railway the
same day (deployment `a654c8c5`). It was proven live on a DOKS cluster on 2026-12-05, once, from
the branch's build: the Gateway started, the endpoint answered over HTTPS through the Ingress and
served the Control UI page. No model call was made. No Workload has been created from the merged
image yet.
What is proven and what is not is listed under
[What is proven for openclaw](#what-is-proven-for-openclaw).

The optional block `spec.access`, a sign-in proxy in front of the Hermes Webapp, was built on a
branch on 2026-12-29. It is not merged, not deployed and has never run on a real cluster. It is
proven on the native harness only; see
[What is proven for the sign-in proxy](#what-is-proven-for-the-sign-in-proxy).

## Common fields

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `spec.clusterRef.name` | string | yes | | The `KubernetesCluster` in this namespace. A DNS-1123 label. |
| `spec.preset` | string | yes | | `hermes`, `openclaw`, `helm` or `manifests`. Exactly the block of the same name must be set. |
| `spec.targetNamespace` | string | no | `metadata.name` | Namespace inside the target cluster that every rendered object gets; the Composition creates it. When you rely on the default, `metadata.name` must be a DNS-1123 label. |
| `spec.hermes`, `spec.openclaw`, `spec.helm`, `spec.manifests` | object | the one that matches `preset` | | The preset's settings, below. |
| `spec.access` | object | no | | Put the Hermes Webapp behind an OpenID Connect sign-in, at an address of its own. Only with `preset: hermes`. Built on a branch, not merged. See [The sign-in proxy](#the-sign-in-proxy). |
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

kubectl --kubeconfig .work/kubeconfig-applier -n platform create secret generic hermes-dev-env \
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

```console
kubectl --kubeconfig .work/kubeconfig-applier apply -f workload.yaml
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
| `contextBundle` | object | no | unset | Fetch the agent's identity files from an HTTPS server at pod start, with the pod's own identity. Its one field, `url`, and what to register with the server first are under [The context bundle](#the-context-bundle). |
| `host` | string | no | unset | Ingress host. No Ingress is rendered when unset. A bare DNS name of at most 253 characters: no scheme, user info, port, path or query. |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress (only used when `host` is set). |
| `tlsSecretName` | string | no | unset | Name of the TLS Secret in the target namespace. With `host`, the Ingress serves TLS for that host. Ignored without `host`. A DNS-1123 label. |
| `resources.cpu` | string | no | `"2"` | CPU request of the agent container, and its CPU limit too unless `resources.cpuLimit` is set. The default does not fit a small node; see the sizing note below. |
| `resources.cpuLimit` | string | no | unset | CPU limit of the agent container. Unset, the limit equals `resources.cpu`. The plane does not refuse a value below `resources.cpu`; the target cluster is expected to refuse the Deployment then (not run). Harness-proven on 2026-12-21 for the unset case and for a value above `resources.cpu` only; not run on a real cluster. |
| `resources.memory` | string | no | `4Gi` | Memory, as both request and limit. Same note. |

The agent's API authenticates with a bearer token (`API_SERVER_KEY`). With `host` and no
`tlsSecretName` the Ingress serves plain HTTP and that token travels in clear, so set both.

**Sizing.** The default `resources` (cpu `"2"`, memory `4Gi`) do not fit the node size of the
[`KubernetesCluster` example](kubernetescluster.md#example). An `s-1vcpu-2gb` node has 920m CPU and
about 1.5 GB of memory allocatable (what Kubernetes leaves for pods), and on 2026-12-05 the system
pods plus ingress-nginx had already requested 612m of that CPU. A pod asking for 2 CPUs and 4Gi
cannot be scheduled there. The default does not fit one `s-2vcpu-4gb` node either: on 2026-12-10
such a node had 1900m CPU and about 2.9 GiB of memory allocatable, and the pod stayed unscheduled
until `resources` were set
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).
The live proof of 2026-12-05 set the values explicitly, with a 1Gi volume:

```yaml
  hermes:
    volumeSize: 1Gi
    resources:
      cpu: 250m
      memory: 512Mi
```

That was enough for the agent to start and answer `/health` and `/v1/models`. No model call was
made, so it says nothing about what real use needs. For the defaults, pick a larger `nodeSize`.

**Changing the Secret.** The applier cannot read the Secret, so `kubectl edit` and a plain
`kubectl apply` of it are refused. Delete it with the applier and create it again as above (the
delete needs no read), or overwrite it with `kubectl apply --server-side`; neither way has been run
with the applier yet. The Composition copies your Secret into the cluster, and a change takes
time to arrive: on 2026-12-05 a changed Secret reached the target cluster between 2 and 4.5 minutes
after it changed on the plane (provider-kubernetes polls; it does not watch). The agent's pod does
not restart by itself and keeps the old values until it does. After the copy has arrived, restart
it on the target cluster, with that cluster's kubeconfig:

```console
kubectl -n hermes-dev rollout restart deployment hermes-dev
```

### The context bundle

`spec.hermes.contextBundle` is optional. With it, the agent's identity files are not in the
`Workload`, in the rendered objects or in git: the pod fetches them at start from a context
bundle, an HTTPS server that serves four files to callers it knows. A hermes `Workload` without
the block renders as before. Whether it is merged and deployed, and what has been run of it, is
on the [roadmap](../roadmap.md).

You configure no credential for it. The pod proves who it is with its own identity: a
ServiceAccount token that the target cluster signs for this pod, valid for 10 minutes and meant
for this bundle's server. The server checks the token with the cluster's public keys, so register
the keys and the `Workload`'s subject with it before you apply the `Workload`:

1. **Print the cluster's public keys**, once the `KubernetesCluster` is `Ready=True`, with a
   kubeconfig of the target cluster, not the plane's
   ([KubernetesCluster, Credentials](kubernetescluster.md#credentials) says where it is):

   ```console
   hack/cluster-identity-keys.sh --kubeconfig ./hermes-dev-kubeconfig
   ```

   It prints one JSON object with the cluster's issuer and its public keys. It needs `kubectl`
   and `python3`, and reads no Secret.
2. **Register those keys with the bundle's server.** The keys are public, but registering them
   tells the server to trust every token that cluster signs, so check that they come from the
   cluster you mean. How to register them is up to the server.
3. **Authorise the subject there.** The token names its pod as
   `system:serviceaccount:<targetNamespace>:<name>`, where `<name>` is the `Workload`'s name. For
   the example below, which sets no `targetNamespace`, that is
   `system:serviceaccount:hermes-dev:hermes-dev`. Authorise it for that cluster's keys only: two
   clusters can hold the same namespace and name, and every cluster that keeps Kubernetes'
   default issuer shares that issuer, as the one DOKS cluster checked did (2026-12-17).
4. **Apply the `Workload`** with the bundle's URL:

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
    contextBundle:
      url: https://bundle.example.com/api/deploy/hermes-context-bundle
```

| Field | Type | Required | Rules |
|-------|------|----------|-------|
| `contextBundle.url` | string | yes, the block's one field | The bundle's base URL. `https://` only, then a public DNS name in lower case, an optional port and an optional path. No user info, no query string, no fragment and no whitespace, so no `@`, `?` or `#` anywhere. At most 2048 characters. A trailing slash is allowed and ignored. |

The rules are checked at admission. The `url` is not a secret and must not carry one: it is
readable in the `Workload` and in the rendered Deployment, and its SHA-256 is written to the data
volume after a fetch.

With the block set, three more things are refused at admission:

- **A host that is not a public DNS name:** one without a dot, `kubernetes.default`, a name that
  ends in `.svc` or `.cluster.local`, or an IPv4 address. A token meant for such an address could
  be valid for the cluster's own API. The check knows these shapes only: a short in-cluster name
  with one dot (`<service>.<namespace>`) passes, and whether a name resolves is not checked. Do not
  use such a name, or the address of the cluster's own API.
- **A `targetNamespace` that starts with `kube-`.**
- **A `Workload` named `default`.** Its ServiceAccount would be the namespace's own `default` one,
  which other pods use.

The token's audience, the server it is meant for, is the origin of the `url`: scheme, host and
the port if one is written. In the example it is `https://bundle.example.com`. This limits the
token to that server only if servers check the audience. Everything the bundle's server must
check is in
[The hermes context bundle](../../cluster/compositions/workload/README.md#the-hermes-context-bundle)
of the Composition README.

**What happens at pod start.** With the block, the Composition adds a ServiceAccount named after
the `Workload` in the target namespace, and one init container, `context-bundle`, which runs
before the agent on the same image. The kubelet puts the identity token in a file that only this
init container mounts. The container requests `SOUL.md`, `soul.md`, `system_prompt.md` and
`doctrine.md` under the URL with that token, and writes them to the data volume only when all
four were fetched: `SOUL.md` to `/opt/data/SOUL.md` and the other three to `/opt/data/context/`.
Stock Hermes reads only `SOUL.md`; the three files under `context/` are there for whatever else
reads them, and whether Hermes reads the files was not exercised. A redirect is not followed, so
the token goes to one host. The fetch rules in full (attempts, timeouts, the size cap) are in the
Composition README, under the link above.

**On a failed fetch.** A cluster key or a subject the server does not know is a failed fetch; which
status the server answers for it is up to the server. No file is replaced and no file is deleted.
What happens next depends on the server's answer and on where the files on the volume came from:

- **The server answers HTTP 403:** this is a deliberate refusal, and the agent is not started,
  even when files of an earlier fetch from the same URL are on the volume. The init container
  stops at the first 403 without a further attempt, logs
  `context-bundle: <file>: failed: HTTP 403 (attempt <n> of 3, not tried again)` (`<n>` is
  normally 1) and then
  `context-bundle: refused by the server (HTTP 403); the agent is not started and the files on
  the volume are left as they are`,
  and fails. The pod waits in `Init`: the kubelet restarts the init container, which asks again,
  and the agent starts once a fetch succeeds. Harness-proven on 2026-12-21, not run on a real
  cluster. Before this change a 403 kept the files like any other failure: seen live on
  2026-12-19, when a restarted pod got a 403 and the agent started on the kept files.
- **Another failure after a 403 in the same pod:** the refusal is remembered for the life of the
  pod. On a 403 the init container leaves an empty file in a small volume of the pod's own
  (`context-state`), which the agent container does not mount. While that file is there, a try
  that fails for any other reason (a 404, a 5xx, a timeout) does not start the agent on the kept
  files either. It logs
  `context-bundle: refused earlier in this pod (HTTP 403) and this fetch failed; the agent is not
  started and the files on the volume are left as they are`
  and fails. A fetch that answers 200 for all four files ends the refusal. It has two limits.
  It lasts only as long as the pod: a new pod (after a rollout, an eviction or a change of the
  pod template) remembers nothing, and a failure other than a 403 on its first try starts the
  agent on the kept files of the same URL again. And after a refusal, an outage keeps the agent
  down: if the server stops refusing and then cannot be reached, the pod still waits, until a
  fetch succeeds or the pod is replaced. Harness-proven on 2026-12-23 with the script run on the
  host: a 403, then a 404, then a successful fetch. Not run: the same in a pod, and a 5xx, a
  timeout or an unreadable token after the 403.
- **Any other failure** (a 404, a 429, a 5xx, a timeout) **with files written by an earlier fetch
  from the same URL,** and no 403 earlier in the same pod: they are kept and the agent starts
  with them (seen live on 2026-12-19, after a 404). The `Workload` still reports Ready. The only
  place that shows such a start is the init container's log, on the target cluster:
  `kubectl -n hermes-dev logs <pod> -c context-bundle`.
- **Any other failure with nothing to keep** (a first start, or the first fetch after
  `contextBundle.url` was changed): the init container fails and the kubelet restarts it until a
  fetch succeeds. The pod waits and the agent does not start meanwhile. After a change of `url`,
  the files of the earlier URL stay on the volume, and the agent is not started with them.

No condition on the `Workload` reports a failed fetch, whichever case it is; that is on the
[roadmap](../roadmap.md).

**If the pod stays in `Init:CrashLoopBackOff`** on a first boot, read the init container's log on
the target cluster (`kubectl -n hermes-dev logs <pod> -c context-bundle`). The 404 and
the token message were seen on the harness; a 401 takes the same path and was not tried, and the
pod state is expected Kubernetes behaviour, not run:

| The log shows | Likely cause |
|---------------|--------------|
| `SOUL.md: failed: HTTP 401` or `HTTP 404` | The server does not know the cluster's key or the subject (which status it answers is up to the server), or it has no such bundle. Check steps 2 and 3 above. |
| `refused by the server (HTTP 403)` | The server refused the request on purpose, for example because the agent was switched off there. The pod waits until a fetch succeeds. Harness-proven on 2026-12-21, not run on a real cluster. |
| `refused earlier in this pod (HTTP 403) and this fetch failed` | The server answered 403 on an earlier try in this pod, and this try failed for another reason; the lines above it in the log name that reason. The pod waits until a fetch succeeds or the pod is replaced. Harness-proven on 2026-12-23 with a 404 after the 403, not run in a pod. |
| `the identity token could not be read` | The token file is missing or not usable. No request was sent. |

Three consequences after a change of `url`, none of them run in a pod:

- **The agent is down while the pod waits.** The Deployment's strategy is `Recreate`, so the
  earlier pod is removed before the new one starts. While the new pod waits in `Init` after a
  change of `url`, no old pod is still serving.
- **A failing start with a slow server can take about a minute and a half before the init
  container exits** (a plain error answer such as a 404 fails within seconds). The first file
  that fails gets three attempts, each with a deadline of 30 seconds on the body, and the
  remaining files are not requested. Kubernetes' restart back-off between two starts of the
  init container comes on top. The figures are in the Composition README linked above.
- **Reverting `url` to its previous value restores the kept-files behaviour.** As long as no
  fetch from the new URL has succeeded, the files and the marker of the earlier URL are still
  on the volume, so a failed fetch from that URL, other than a 403, keeps them again and the
  agent starts.

The init container logs each file's outcome by HTTP status or error class. It logs neither the
token, the URL nor any file content.

**When a change arrives.** A changed bundle or a rotated key replaces no pod; a changed
`contextBundle.url` does.

- **A changed `contextBundle.url`** changes the Deployment's pod template, so the pod is
  replaced and the init container fetches from the new URL (expected Deployment behaviour, not
  run). A new origin is a new audience: the server there needs the cluster's keys and the subject
  registered before the change.
- **A changed bundle** (new files under the same URL) reaches the agent at the next pod start:
  the files are fetched at pod start only. Restart the Deployment on the target cluster to bring
  it forward (`kubectl -n hermes-dev rollout restart deployment hermes-dev`).
- **A recreated cluster, or a cluster whose signing key was rotated,** signs with keys the server
  does not know. Nothing alerts you: running agents go on, and new pod starts fail to fetch, with
  the outcomes above. Print the keys again with the script and register them.

**To take access away**, remove the subject's authorisation or the cluster's keys at the
bundle's server. It takes effect at the next fetch, which is the next pod start. What the pod
does then depends on the status the server answers:

- **With HTTP 403,** a restarted pod does not start the agent and waits in `Init` until a fetch
  succeeds. The files on the volume are left as they are. The pod remembers the refusal: a later
  try in the same pod that fails for another reason does not start the agent either. A new pod
  remembers nothing, so the server has to answer 403 to it again. Harness-proven on 2026-12-21
  (the 403) and 2026-12-23 (the remembered refusal), not run on a real cluster.
- **With any other status,** an agent that already has its files is not stopped: the fetch fails,
  the files are kept and the agent starts with them. This was seen live on 2026-12-19, after a
  404 and, before the 403 rule existed, after a 403.

So the server must answer 403 when it takes access away: a 401, a 404 or a redirect keeps the
files and starts the agent. Any HTTP 403 on a bundle file counts as a refusal, whoever produced
it, so the server and anything in front of it (a proxy, a firewall rule, a storage backend) must
answer 403 only for a deliberate refusal.

Neither stops an agent that is already running: the fetch runs at pod start only, so a running
pod goes on until it is replaced. The `Workload` API has no dedicated restart or stop control
yet (both are on the [roadmap](../roadmap.md)). Two things replace the pod, and a new pod runs
the fetch again:

- **A restart on the target cluster,** which needs that cluster's kubeconfig
  (`kubectl -n hermes-dev rollout restart deployment hermes-dev`).
- **A change to the pod template through the `Workload`:** `resources` (`cpuLimit` included),
  `image` or `contextBundle.url`. This is expected Deployment behaviour, not run.

Whether the agent then stops depends on the server's answer, as above. Deleting the `Workload`
is the only documented stop that does not depend on the server, and it deletes the data volume
too (see [Deleting](#deleting)).

**Security notes for the context bundle.**

- **The token is never on the plane.** It is in no Secret, not in etcd, not in an `Object` and not
  in the `Workload`. In the pod only the init container mounts it: the agent container does not,
  and no container gets a token for the cluster's own API.
- **Whoever chooses `spec.hermes.image` holds the token**, because the init container runs that
  image. Name only an image you trust with the bundle.
- **Whoever can create pods in the target namespace can obtain such a token**, by running one
  under the `Workload`'s ServiceAccount, and so can whoever administers the cluster. They can then
  read the bundle. This is one more reason to keep one `Workload` per `targetNamespace`.
- **It is a bearer token while it lives.** A copy works for anyone until it expires, at the
  bundle's server and at any other that trusts the cluster's keys and skips the audience check.
- **The init container runs as root** with two capabilities, `CHOWN` and `DAC_OVERRIDE`; its
  security context and the reason for it are under "The hermes context bundle" in
  [The Workload API](../architecture/control-plane.md#the-workload-api) on the Architecture page.
  An image set through `spec.hermes.image` must have `/usr/bin/python3` and start as root for the
  fetch to work.

### The sign-in proxy

`spec.access` is optional, and for the `hermes` preset only. With it, a browser reaches the
agent's Webapp at `https://<access.host>` after a sign-in. The sign-in is OpenID Connect, a
standard that lets one website (the issuer) sign users in for another. An off-the-shelf proxy,
[oauth2-proxy](https://github.com/oauth2-proxy/oauth2-proxy) v7.15.6, does it. The proxy runs as a
second container in the agent's pod. The plane holds no sign-in code of its own, and the block
names no particular issuer. A hermes `Workload` without the block renders as before.

**Status.** Built on a branch on 2026-12-29. Not merged, not deployed, never run on a real
cluster. What the native harness showed and what it cannot show is under
[What is proven for the sign-in proxy](#what-is-proven-for-the-sign-in-proxy).

Before you apply it, register a client with the issuer:

- **A public client with PKCE (S256) and no client secret.** A client with a secret is not
  supported yet.
- **The redirect address `https://<access.host>/oauth2/callback`**, written exactly so.

The block must say who is let in. Either `oidc.requiredClaims` holds one claim, or
`oidc.allowAnyAccount` is `true`. A block with neither is refused, and so is a block with both.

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
  access:
    host: agent.example.com
    tlsSecretName: agent-example-tls
    oidc:
      issuer: https://id.example.com
      clientId: agent-dev
      scopes: [openid, offline_access]
      requiredClaims:
        agent: agent-dev
      # or, in place of requiredClaims: allowAnyAccount: true
```

The hosts, the client and the claim are examples. Which scope yields a refresh token depends on
the issuer. The fields left out take their defaults: port 9120, the pinned proxy image, the
`nginx` class, a refresh every 2 minutes, a session of at most 12 hours and no public path.

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `host` | string | yes | | Host of the address. The address is always `https://<host>`. It must differ from `spec.hermes.host`. A bare DNS name of at most 253 characters. |
| `tlsSecretName` | string | no | unset | Name of the TLS Secret in the target namespace. Unset, the ingress controller's default certificate serves the host. A DNS-1123 label. |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress for this address. |
| `port` | integer | no | `9120` (in the Composition) | The port the proxy protects inside the pod. With `hermes` it must be 9120, where the Webapp listens. |
| `proxyImage` | string | no | `quay.io/oauth2-proxy/oauth2-proxy:v7.15.6` (in the Composition) | Image of the proxy, an exact tag or digest. The field has no stored default: the Composition supplies the pinned image, so a bump of the pin reaches every `Workload` that does not set the field. See the note on the pin below before changing it. |
| `oidc.issuer` | string | yes | | The issuer's URL, exactly as the issuer writes it. `https://` only. Not a secret. |
| `oidc.clientId` | string | yes | | The client registered with the issuer. |
| `oidc.scopes` | array of strings | no | `[openid]` | Scopes asked of the issuer. 1 to 10 entries; `openid` must be among them. |
| `oidc.requiredClaims` | map of strings | unless `oidc.allowAnyAccount` | unset | One entry: a claim name and the string value it must have. Only an account whose ID token carries that claim is let in. An empty map counts as unset. |
| `oidc.allowAnyAccount` | boolean | no | unset | `true` lets in every account the issuer admits for this client, with no required claim. Refused together with `requiredClaims`. |
| `session.refreshInterval` | string | no | `2m` | How old a session may get before the proxy asks the issuer to refresh it. A duration such as `2m`, `12h` or `1h30m`. Must be above zero and shorter than `maxLifetime`; anything else is refused at admission. It is not how soon a withdrawn right ends (see the limits below). |
| `session.maxLifetime` | string | no | `12h` | The longest life of a session. Same form. |
| `publicPaths` | array of strings | no | `[]` | Paths served without a sign-in. At most 16, each one exact path. Refused: an entry ending in `/`, `/api` and anything under `/api/`, an entry with `..` or `//`, and anything under `/oauth2/`. A request to a public path reaches Hermes with the deployment's token. |

The patterns and limits of each field, and the literal validation rules, are in
[`xrd.yaml`](../../cluster/compositions/workload/xrd.yaml).

**What gets created.** With the block, the Composition adds two objects on the plane and changes
the agent's Deployment and Service:

- **The Object `<name>-accessconfig`**, a ConfigMap with the proxy's configuration. It holds no
  secret.
- **The Object `<name>-accessingress`**, a second Ingress, for `access.host`. It sends everything
  to port 4180.
- **The container `access-proxy`** in the agent's pod, listening on port 4180.
- **The init container `access-setup`**, which runs before the agent. It writes the Webapp's
  settings to the data volume with Hermes's own command. It has the data volume and nothing else.
- **The init container `access-secrets`**, which runs after `access-setup`. It writes the token
  that Hermes accepts and the proxy's cookie secret. It has the two secret volumes and nothing
  else.
- **A second Service port**, 4180. Port 9120 is not exposed.

`status.objects` counts two more: the ConfigMap and the Ingress. `status.access.url` is
`https://<access.host>`, and the condition `AccessConfigured` is `True` with reason `Rendered`.
Both say the proxy was rendered. The plane cannot see whether the issuer answers or whether a
sign-in works. `kubectl get workloads -o wide` shows the address in the `ACCESS` column.

**How it is kept safe.**

- **The plane stores neither secret.** The token that Hermes accepts and the proxy's cookie secret
  are generated inside the pod at every start. They are in no `Workload`, no Secret and no status
  field.
- **A restart of the pod signs everyone out.** A new pod has a new cookie secret and a new token.
- **The container that runs Hermes's own command never has the secrets mounted.** That command
  may load code from the data volume, which the agent can write. So the set-up is split in two:
  `access-setup` runs the command and has only the data volume, and `access-secrets` writes the
  secrets afterwards and has only the two secret volumes.
- **For the Webapp, only the proxy's port is reachable.** Hermes serves the Webapp on loopback
  inside the pod, so nothing else in the cluster reaches it. The agent's API on port 8642 is
  reachable too, unchanged, with its own bearer key.
- **A public client with PKCE and no client secret**, so no secret of the issuer is in the
  cluster.
- **Who is let in is written out.** With `requiredClaims`, only an account with that claim is
  admitted. With `allowAnyAccount: true`, every account the issuer admits for the client reaches
  the agent, and everyone who signs in acts as the agent's owner. A block that says neither is
  refused, so an agent is never open to every account by omission.
- **The proxy's cookie** has a `__Host-` name and is set with `Secure` and `SameSite=Lax`.

**Limits and risks.**

- **`hermes` only.** The block is refused at admission with any other preset.
- **The issuer must answer when the pod starts.** The pod is Ready only when the proxy is. An
  issuer that cannot be reached at start keeps the whole `Workload` from becoming Ready, the
  agent's API included.
- **The rollback is to remove `spec.access`.** When the proxy keeps the pod from becoming Ready,
  removing the block renders the pod without the proxy and the two init containers, and the
  agent's API comes back at the next start (expected Deployment behaviour, not run). The Webapp
  settings stay on the volume; without the token Hermes is expected to keep the Webapp off (not
  run).
- **A public path is open to everyone, and Hermes treats it as signed in.** A request to a path
  in `publicPaths` reaches Hermes with the deployment's token. List only paths that are safe to
  expose to anyone. Nothing under `/api/` can be made public.
- **A withdrawn right may outlast `refreshInterval`.** That a refresh the issuer refuses ends the
  session is not proven. Until a probe shows it, a withdrawn right may last as long as the ID
  token is valid, bounded by `maxLifetime`.
- **The first start is slow, and so is the start after an image change.** `access-setup` writes
  three settings with Hermes's own command, and each call took about a minute when it was tried
  by hand. A change of `spec.hermes.image` or of `access.host` makes it write them again.
- **The proxy version must not change without a test.** Running without a client secret is a
  workaround that the proxy's maintainers do not support. The image is pinned to an exact tag in
  the Composition, and the sign-in probe of 2026-12-29 must be run again before the tag changes.
  A bump of the pin replaces the pod of every `Workload` that does not set `proxyImage`.

#### What is proven for the sign-in proxy

**Proven on the native harness, on the branch** (2026-12-29, `hack/native-cluster.sh verify`).
The run before the PR's review round gave 531 PASS, 0 FAIL, 7 SKIP, with the documented fake
tokens given to the run; the sign-in proxy part had 66 check lines in that run. The run after the
review round is in
[Session 2 of the 2026-12-29 report](../reports/2026-12-29.md#session-2-2026-12-29-specaccess-the-sign-in-proxy-in-the-agents-pod).
The harness has no kubelet, so no pod runs there. It shows:

- **Admission.** The validation rules refuse what they should.
- **The rendered objects**, for one full block and one minimal block, and that a `Workload`
  without the block gets none of them.
- **The status**, the `AccessConfigured` condition and the `ACCESS` column.
- **The two init scripts**, both run on the harness host, not as root: `access-setup` with a
  stand-in for Hermes's own command, and `access-secrets`.

**Proven on a real cluster on 2026-12-29, in a probe before the block was built**
([2026-12-29 report](../reports/2026-12-29.md)): the same proxy version, run as a pod of its own in
front of a test agent, completed a sign-in with PKCE and no client secret against a throwaway
issuer, and refused a user without the required claim. That was not this rendering.

**Not proven.** This is the one full list under `docs/`; the other `docs/` pages link here.

- **Any run on a real cluster:** the containers in one pod, a sign-in, the two init containers
  under a kubelet and their order, Hermes's own command writing the three Webapp settings in
  `access-setup`, the proxy with a read-only root filesystem, and the two Ingresses side by side.
- **The `access-secrets` container** as root with no capability on a read-only root filesystem.
  It has not run in a pod.
- **What a public path returns.** A public path that Hermes has no route for may be answered
  with the Webapp's own page. Whether that page carries the deployment's token was not checked.
  The first run on a real cluster must request a public path without a sign-in and look.
- **The Webapp starting with only the deployment token.** The probe's agent also had Hermes's
  password sign-in configured. That the Webapp starts with the token alone is read in the pinned
  Hermes v0.23.4 source, not run.
- **The `file:` form of the token variable**, which hands Hermes a path and not the token. Read
  in the same source, not run.
- **`emailClaim: sub`: identifying the user by the `sub` claim alone**, without an email claim.
  The probe asked the issuer for an email.
- **The two cookie settings**, `SameSite=Lax` and the `__Host-` name. Neither was part of the
  probe.
- **A refresh, and a refused refresh.** The probe's issuer stopped answering at every refresh
  request. See "A withdrawn right" under the limits above.
- **Whether a refused refresh closes an open WebSocket.**
- **A real browser**, cookies over HTTPS, and anything through a CDN.
- **The ingress controller.** No annotation is set on the Ingress. What an ingress controller
  needs for long WebSocket connections or for the proxy's large cookies was not tried.
- **A request whose path is not in its plain form against `publicPaths`** (`..`, a doubled `/`,
  percent-encoding). Whether the proxy matches the path before or after it is normalised was not
  checked. Entries that hold `..` or `//` are refused for that reason.
- **The two duration rules for every admitted value.** They rest on the rule language reading
  every duration the fields' pattern admits; the harness shows it for the values it tries.

The contract, with the path of a request, the proxy's settings and the trust boundaries, is in
[Access through a sign-in proxy](../../cluster/compositions/workload/README.md#access-through-a-sign-in-proxy)
of the Composition README. The harness checks are under "The sign-in proxy" in
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md).

## openclaw

[OpenClaw](https://github.com/openclaw/openclaw) is a self-hosted AI agent gateway. Third-party
comparison articles read on 2026-12-05 describe it as under the MIT license, stewarded by the
OpenClaw Foundation, and the closest peer of Hermes Agent; that is their account, not something
checked here. The user decided on 2026-12-05 to add it as another ready-to-go workload. The preset
follows the Kubernetes manifests OpenClaw publishes itself
([docs.openclaw.ai/install/kubernetes](https://docs.openclaw.ai/install/kubernetes)): one pod, a
state volume at `/home/node/.openclaw`, port 18789, a ConfigMap that seeds `openclaw.json`, and an
init container that copies it.

**Run once on a real cluster.** On 2026-12-05 the preset ran on a DOKS cluster: start-up, the
endpoint through the Ingress and the Control UI page, with no model call. The run changed the
preset in three places, which this section describes as they are now. The rest of what it says
about OpenClaw's own behaviour was read on 2026-12-05 from OpenClaw's Kubernetes and Docker
install pages. See [What is proven](#what-is-proven-for-openclaw) below before relying on it.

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

kubectl --kubeconfig .work/kubeconfig-applier -n platform create secret generic openclaw-dev-env \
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
    trustedProxies:
    - 10.150.0.0/16
```

This example needs an ingress controller of class `nginx` on the cluster (the [`helm`](#helm)
example installs one) and a `kubernetes.io/tls` Secret named `openclaw-dev-tls` in the target
namespace inside the cluster (here `openclaw-dev`). `10.150.0.0/16` is the pod range of the
cluster used on 2026-12-05; replace it with your own (see "Finding the range" below).

**The rules for `host`.** Three rules apply, and all are enforced at admission. This is the one
place on the page that explains them; other sections refer here.

- **`host` needs `tlsSecretName`.** A Workload with `host` and no `tlsSecretName` is refused
  (`spec.openclaw.host requires spec.openclaw.tlsSecretName ...`). Without TLS the gateway token
  and the Control UI would travel in clear.
- **`host` needs `trustedProxies`.** A Workload with `host` and no `trustedProxies` is refused
  (`spec.openclaw.host requires spec.openclaw.trustedProxies ...`). An ingress controller adds
  headers that say who the client is, and the Gateway refuses such requests from a proxy it does
  not trust. On the live run of 2026-12-05, before this field existed, `/healthz` answered 200
  through the Ingress while `/readyz`, `/` and the WebSocket upgrade answered 403.
- **`host` and `trustedProxies` are fixed at creation.** Setting, changing or removing either on
  an existing Workload is refused (`spec.openclaw.host cannot be changed after creation ...`,
  `spec.openclaw.trustedProxies cannot be changed after creation ...`). The init container copies
  `openclaw.json` from the ConfigMap to the state volume only when the file is not there yet, and
  after the first boot OpenClaw reads and edits the copy on the volume. The Control UI's allowed
  origin, `https://<host>`, and the trusted proxies are in that file, so they are written once. A
  later `host` would move the Ingress while the Gateway still allowed the old origin. To change
  either, delete the Workload and create it again. Deleting the Workload deletes the volume and
  its data (seen on 2026-12-05 with the default StorageClass on DOKS; another StorageClass may
  keep the volume). Choose both before the first apply.

  The rule holds while the preset stays `openclaw`. Nothing refuses switching `spec.preset` to
  another preset and back. That was not run. It is expected to remove the Workload's objects, the
  state volume included, and to create them again, which amounts to recreating the Workload. If
  the volume survived instead, `status.endpoint` and the Ingress would follow the new spec while
  the volume kept the old allowed origin and proxy list. Whether `spec.preset` should be
  immutable is an open design question on the [roadmap](../roadmap.md).

Leave out `host`, `tlsSecretName` and `trustedProxies` to run the Gateway with no public
endpoint. That is the safer way to start; see "What this exposes" below.

**Finding the range.** `trustedProxies` lists the addresses the ingress controller's pods connect
from, as addresses or CIDR ranges. On DigitalOcean the simplest value is the cluster subnet, which
is the cluster's pod range: it is shown on the cluster's page in the DigitalOcean dashboard and in
the status of the `Cluster` the `KubernetesCluster` composes. It was the value on the run of
2026-12-05, and the only one tried.

The trade-off: that range trusts every pod in the cluster. What a pod in a trusted range can do
is under "What this exposes" below. A narrower range that holds only the ingress controller is
better where the cluster has one.

Use a range that stays valid when the ingress controller's pods are replaced, not a single pod
address. A single address is the narrowest value, but a replaced pod is expected to get another
address (not run). The field is fixed at creation: the only repair for a stale list is to
recreate the Workload, which deletes its volume claim. Catch-all ranges such as `0.0.0.0/0` and
`::/0` are refused at admission.

| Field | Type | Required | Default | Meaning |
|-------|------|----------|---------|---------|
| `image` | string | no | `ghcr.io/openclaw/openclaw:2026.11.10-slim` | The Gateway image. The default is a pinned release; why this tag was chosen is in [The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the Composition README. An empty string is refused at admission. Any image set here runs with the same securityContext and receives every key of the Secret (see [Security notes](#security-notes-for-openclaw)). |
| `volumeSize` | string | no | `10Gi` | Size of the state volume. The Gateway mounts its `home` directory at `/home/node/.openclaw`. A Kubernetes quantity. |
| `storageClassName` | string | no | unset | StorageClass of the state volume; unset takes the cluster default (`do-block-storage` on DOKS). OpenClaw needs local or block storage, not NFS. |
| `secretRef.name` | string | yes | | The Secret described above, in the Workload's namespace. |
| `host` | string | no | unset | Ingress host. No Ingress is rendered when unset. A bare DNS name of at most 253 characters: no scheme, user info, port, path or query. Requires `tlsSecretName` and `trustedProxies`; fixed at creation (see "The rules for `host`" above). |
| `ingressClassName` | string | no | `nginx` | `ingressClassName` of the Ingress (only used when `host` is set). |
| `tlsSecretName` | string | with `host` | unset | Name of the TLS Secret in the target namespace. The Ingress declares TLS for the host with it. It can be changed later, but not removed while `host` is set. Allowed and ignored without `host`. A DNS-1123 label. |
| `trustedProxies` | array of strings | with `host` | unset | 1 to 8 values shaped like IPv4 or IPv6 addresses or CIDR ranges (a shape check, not an address check), each listed once, written to `gateway.trustedProxies` in `openclaw.json`. Catch-all ranges such as `0.0.0.0/0` are refused. Prefer a range over a single address. Fixed at creation. Allowed and ignored without `host`. See "Finding the range" above. |
| `resources.cpu` | string | no | unset: request `250m`, limit `1` | CPU of the Gateway container. A value set here is both request and limit. |
| `resources.memory` | string | no | unset: request `512Mi`, limit `2Gi` | Memory of the Gateway container. Same rule. See "Sizing" below: the Gateway uses more than the default request. |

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
NetworkPolicy. An image set in `spec.openclaw.image` receives every key of the Secret as
environment variables, so name only an image you trust with them.

A pod in a trusted range can forge the client address the Gateway sees. That address feeds rate
limits, audit logs and any exception the Gateway makes for local clients. Whether OpenClaw
relaxes its token or pairing checks for clients it treats as local was not checked. Such a pod
can also reach the Service directly on port 18789, without the Ingress. The gateway token is
then the only gate. A NetworkPolicy that admits only the ingress controller to port 18789 is
recommended; the preset does not render one.

What to do about it:

- **Use a long random gateway token**, and treat it like a password.
- **To rotate the token**, change the source Secret and restart the pod (see "Changing the Secret"
  below). The old token stays valid until the pod restarts.
- **Scope the provider key and set a spend limit** at the model provider, so that a leaked key
  costs a bounded amount.
- **Prefer no `host`** and `kubectl port-forward` until you need the public endpoint. Adding
  `host` later means recreating the Workload (see "The rules for `host`" above).
- **Keep `trustedProxies` narrow** (see "Finding the range" above).
- **Add a NetworkPolicy** in the target namespace that admits only the ingress controller to
  port 18789. This was not run.

**What differs from OpenClaw's own manifest.** Three differences matter to a user:

- **TLS is required with `host`.** OpenClaw's manifest has no Ingress at all; the Composition
  renders one only with a TLS Secret.
- **Trusted proxies are required with `host`.** OpenClaw's manifest sets none, because it has no
  Ingress in front of the Gateway.
- **The credentials come from your Secret**, through `secretRef`: every key in it becomes an
  environment variable. OpenClaw's manifest names its keys one by one, and there a missing token
  keeps the pod from starting; here it does not.

The image is also pinned to `ghcr.io/openclaw/openclaw:2026.11.10-slim`, not the tag in
OpenClaw's manifest. And the Gateway's state lives in a `home` directory inside the volume, not
at the volume's root; the troubleshooting entry on `CrashLoopBackOff` below has the reason. The
full list, and the reason for the pin, are in
[The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the
Composition README.

**Sizing.** Use a node with at least about 3 GiB of memory allocatable (what Kubernetes leaves
for pods). On 2026-12-05:

- **`s-1vcpu-2gb` is too small.** It has about 1.5 GiB allocatable. The Gateway pod was evicted
  while starting: the node ran low on memory with the Gateway container at about 1.0 GiB.
- **`s-2vcpu-4gb` worked.** It has about 2.9 GiB allocatable. The Gateway ran there with about
  1.2 GiB of resident memory when idle, and it logged a memory-pressure warning of its own, at
  1.67 GiB used against its 2Gi limit.

Unset, the Gateway requests 250m CPU and 512Mi of memory under a limit of 1 CPU and 2Gi; these
are OpenClaw's own values and were not changed after the run. The memory request is well below
what the Gateway uses. The scheduler places a pod by its request, so it is expected to accept a
node that cannot hold the Gateway; the eviction on the small node fits that. Whether to raise
the default request is open. A value set in `resources` is used as both request and limit;
setting `resources.memory` therefore makes the scheduler reserve that amount, which was not
tried on the run. No model call was made and the run was short, so this says nothing about
memory under real or long use.

**Changing the Secret** works as for hermes: the copy reaches the cluster on provider-kubernetes's
next poll and the pod does not restart by itself (`kubectl -n openclaw-dev rollout restart
deployment openclaw-dev` on the target cluster). The delay was measured for hermes, not for
openclaw.

**Troubleshooting.** The commands that look at pods run on the target cluster, with its
kubeconfig.

- **The pod is evicted, or stays `Pending`, for memory.** `kubectl -n openclaw-dev describe pod`
  shows an eviction with the node low on memory. That is what was seen on 2026-12-05. With
  `resources.memory` set above what the node has free, the pod is expected to stay `Pending`
  instead, with a scheduling event that names insufficient memory; that case was not seen. The
  node is too small: see "Sizing" above. On 2026-12-05 the remedy was a new cluster with
  `s-2vcpu-4gb` nodes.
- **The pod is in `CrashLoopBackOff` and the Gateway logs `No safe OpenClaw temp root is
  available ... "/home/node/.openclaw" is group/world writable without sticky protection`.** The
  Workload was rendered by the Composition as it was before the fix of 2026-12-05. With `fsGroup`,
  the root of a block volume is owned by root and writable by the group, and the Gateway refuses
  to start under such a directory. The fixed Composition has the init container create a `home`
  directory in the volume (mode 0700, owned by UID 1000) and mounts that at
  `/home/node/.openclaw`. Make sure the plane carries the fixed Composition. A Workload created
  before the fix keeps its files at the volume root, which the Gateway no longer reads. No
  migration is provided, because no such Workload exists outside the harness and the 2026-12-05
  proof. Delete it and create it again.
- **`/healthz` answers 200 but other paths answer 403 `Proxy client attribution is required.
  Configure gateway.trustedProxies narrowly ...`.** The ingress controller's pod address is not
  covered by `trustedProxies`. Compare the list with the controller pod's address
  (`kubectl -n ingress-nginx get pods -o wide`, with the namespace your controller runs in). The
  list is fixed at creation, so the expected remedy is to recreate the Workload with a list that
  covers it, which deletes its volume claim. Recreating an existing Workload for this was not
  run: on 2026-12-05 the 403 was seen before the field existed, and the only fix observed was a
  Workload created with the cluster's pod range.
- **The pod runs but no client can connect.** Check that the Secret holds
  `OPENCLAW_GATEWAY_TOKEN`. Nothing checks the Secret's keys at admission, so a Workload whose
  Secret lacks the token is accepted, its pod is started, and the fault shows only at runtime; no
  status field names it. `kubectl -n platform describe secret openclaw-dev-env`, on the plane and
  with the admin kubeconfig (the applier cannot read Secrets), lists the key names and sizes
  without printing the values. Add the missing key to the Secret,
  wait for the copy to reach the cluster, and restart the pod as above. What the Gateway does
  without a token was not run.

### What is proven for openclaw

**Proven live, once, on 2026-12-05**, on a DOKS cluster (`sfo3`, Kubernetes 1.37.2-do.0, one
`s-2vcpu-4gb` node) with ingress-nginx 4.13.0 and a self-signed certificate. The proof ran on
the branch build, before the merge: the plane ran `main`'s image of that day (deployment
`b90be3d3`) with the `Workload` XRD and Composition of the PR #30 branch loaded by hand with
`kubectl`. PR #30 was merged on 2026-12-06 as `6260da7` and `main` was deployed to Railway the
same day (deployment `a654c8c5`), so the image now carries the preset and the copies loaded by
hand are replaced. The last commit of the branch, made after the proof, changed only the
`trustedProxies` pattern and docs. No Workload has been created from the merged image yet. On
the run, the Workload was created fresh through the plane with the final template and no hand
edits:

- **Ready.** `Ready=True` 126 seconds after creation, with 7 objects and `status.endpoint`
  `https://<host>`.
- **The pod.** The init container completed under its hardened security context (`busybox:1.38`,
  read-only root filesystem, all capabilities dropped). The volume was bound on
  `do-block-storage`. The Gateway ran as UID 1000 on a read-only root filesystem with 0 restarts.
- **The endpoint, over HTTPS through the Ingress.** `/healthz` and `/readyz` answered 200, and
  `/` served the Control UI page ("OpenClaw Control"). A WebSocket upgrade through ingress-nginx
  answered 101, with and without a bearer header, so it says nothing about the token. Plain HTTP
  was redirected to HTTPS (308, ingress-nginx's default).
- **The seeded configuration.** `openclaw.json` on the volume held `bind: lan`, the allowed
  origin and the trusted proxies.
- **A restart.** After the pod was deleted, the new pod was ready in 50 seconds and a file in the
  workspace was still there.
- **Deletion.** Deleting the Workload removed its objects, the namespace and the volume from the
  cluster (DigitalOcean's side was not read).

The admission rules were tried on the native harness; its checks and results are in the
[2026-12-05 report](../reports/2026-12-05.md#session-5-2026-12-05-openclaw-live-proof-on-doks).

**Not proven:**

- **A model call.** The provider key in the Secret was a placeholder.
- **That the gateway token is enforced on the WebSocket protocol.** Only the upgrade was tried.
- **The Control UI in a browser.** The page was fetched; nobody signed in.
- **The variant without `host`** on a real cluster.
- **Memory over a long run.** See "Sizing" above.
- **The two nginx timeout annotations** on the Ingress (`proxy-read-timeout` and
  `proxy-send-timeout`, both 3600 seconds). The need for them comes from a third-party guide; no
  long-lived connection was held on the run.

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
| `status.endpoint` | `hermes`: `https://<host>` when `host` and `tlsSecretName` are set, `http://<host>` with `host` alone, else `http://<name>.<targetNamespace>.svc:8642`. `openclaw`: `https://<host>` when `host` is set (see [openclaw](#openclaw) for what `host` requires), else `http://<name>.<targetNamespace>.svc:18789`. Empty for `helm` and `manifests`. |
| `status.objects` | Number of preset resources the Composition rendered: `1 + len(items)` for `manifests`, 1 or 2 for `helm`, 5 to 9 for `hermes` (one more with `host`, one more with [`contextBundle`](#the-context-bundle), two more with [`spec.access`](#the-sign-in-proxy), which is on a branch), 6 or 7 for `openclaw`. |
| `status.publish`, `status.publishedVariable`, `status.publishedValue` | Only with `spec.publish`; see [Publish an endpoint to Railway](publish-to-railway.md#reading-the-result). |
| `status.access.url` | Only with `spec.access` (on a branch, not merged): `https://<spec.access.host>`. It says what was rendered, not that a sign-in works. See [The sign-in proxy](#the-sign-in-proxy). |

The first four are set from the first reconcile, and so is `status.access.url`. Crossplane adds
`status.conditions`: `Synced`
carries the template's refusals, and `Ready` is true once every composed resource is ready. For
`hermes` and `openclaw` that means the Deployment reports `Available`; for `helm`, that the chart's
workloads are up. With `spec.publish`, the published Secret and `Variable` count too. With
`spec.access`, the Composition adds the condition `AccessConfigured`: `True` with reason `Rendered`
while the block is set, and `False` with reason `NotRequested` on a `Workload` that had the block
and dropped it.

```console
kubectl get workload -n platform
kubectl get workload hermes-dev -n platform -o jsonpath='{.status}'
```

### kubectl columns

`kubectl get workloads` prints these columns. The first group is declared by the XRD; Crossplane
2.2.1 appends the second group after it.

| Output | Columns after `NAME` |
|--------|----------------------|
| default | `PRESET` (`spec.preset`), `CLUSTER` (`spec.clusterRef.name`), `ENDPOINT` (`status.endpoint`, empty for `helm` and `manifests`), then Crossplane's `SYNCED`, `READY`, `COMPOSITION`, `AGE` |
| `-o wide` adds | `TARGET-NAMESPACE` (`status.targetNamespace`), `OBJECTS` (`status.objects`), `PUBLISH` (`status.publish`, empty when `spec.publish` is unset), `ACCESS` (`status.access.url`, empty when `spec.access` is unset; on a branch, not merged), and Crossplane's `COMPOSITIONREVISION` |

A Workload has no region or version of its own. Those are on its cluster, so the table shows
`CLUSTER`; `kubectl get kubernetesclusters` shows the region and the version
([KubernetesCluster, kubectl columns](kubernetescluster.md#kubectl-columns)). There is no status
column of its own: readiness is Crossplane's `READY` and `SYNCED`.

**Proof status.** Merged on 2026-12-06
([PR #32](https://github.com/brezzy1337/provider-upjet-railway/pull/32)) and proven on the native
harness: the generated CRD lists the columns in this order, and `kubectl get` on a
`manifests` Workload prints the default table. The columns were deployed to Railway on 2026-12-06
(deployment `21e070ea`), and the live plane was read back: the CRD serves them in this order.

The columns were seen with real values on 2026-12-06, on one `manifests` Workload on a DOKS
cluster created from that plane
([report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)):

| Column | Value seen |
|--------|------------|
| `PRESET` | `manifests` |
| `CLUSTER` | `dash-test` |
| `ENDPOINT` | empty |
| `TARGET-NAMESPACE` (wide) | `hello` |
| `OBJECTS` (wide) | `2` |
| `PUBLISH` (wide) | empty |

The printed order of the wide table was observed in that run: the three wide-only columns follow
the three default ones and come before Crossplane's `SYNCED`, `READY`, `COMPOSITION`,
`COMPOSITIONREVISION` and `AGE`. A filled `ENDPOINT` or `PUBLISH` column has not been seen on the
live plane: the run had no `hermes` or `openclaw` Workload and nothing was published.

The `ACCESS` column was added on a branch on 2026-12-29 with `spec.access`. It is not merged and
not deployed, so the live plane does not serve it. On the native harness the generated CRD lists
it after `PUBLISH`, and `kubectl get -o wide` on a Workload with `spec.access` printed the address
in it; the default output does not show it
([What is proven for the sign-in proxy](#what-is-proven-for-the-sign-in-proxy)).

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
kubectl --kubeconfig .work/kubeconfig-applier delete workload hermes-dev -n platform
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
2. Wait until their composed objects are gone. On the plane, this lists what is left (with the
   admin kubeconfig: the applier cannot read the composed objects):

   ```console
   kubectl --kubeconfig .work/kubeconfig-external get object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io -n platform
   ```

   Then check on the target cluster, with its kubeconfig, that no Service of type `LoadBalancer`
   and no PersistentVolume from a Workload is left.

3. Only then the [`KubernetesCluster`](kubernetescluster.md#deleting). The removals in step 2 use
   the cluster's `ProviderConfig`s, which go away with the cluster object. A Workload whose cleanup
   is cut off that way hangs on its finalizers. This happened on 2026-12-05: a cluster deleted
   right after its Workloads left three `Object`s with a deletion timestamp, and they cleared only
   once a cluster with the same name existed again.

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

These describe the rendered pod. The pod ran with these settings on a DOKS cluster on 2026-12-05
(see [What is proven](#what-is-proven-for-openclaw)).

- **Read "What this exposes" first.** It is under [openclaw](#openclaw): what a public endpoint
  behind one shared token means for an agent that holds provider keys, and what to do about it.
- **Neither container runs as root.** The Gateway and the init container run as uid and gid 1000,
  and both set `runAsNonRoot: true`.
- **No capabilities.** Both containers drop `ALL` capabilities and add none back. The `hermes`
  container needs five.
- **The root filesystem is read-only**, in both containers. The Gateway has two writable places:
  the `home` directory of the state volume, mounted at `/home/node/.openclaw`, and `/tmp`, which
  is a directory of an `emptyDir` volume. On the run it started and served with these two, with
  no restart; no model call or tool was run, so other writes under real use are not ruled out.
- **Also set:** `allowPrivilegeEscalation: false` in both containers, the `RuntimeDefault` seccomp
  profile, and no ServiceAccount token mounted in the pod.
- **The init container is restricted further than in OpenClaw's manifest.** OpenClaw's sets only
  the user and group there; the Composition gives it the same restrictions as the Gateway
  container. It completed under them on the run.
- **A custom image gets the same securityContext and the whole Secret.** An image set through
  `spec.openclaw.image` has to work as uid 1000 on a read-only root filesystem, and it receives
  every key of the Secret as environment variables.
- **The Gateway listens on all interfaces of the pod** (`lan`), on purpose, so that the Service can
  reach it. The gateway token is what authenticates a caller. Keep the token server-side.
- **What the plane checks about TLS, and what it does not.** With a `host`, the Ingress always
  declares TLS for that host. The plane does not check that the TLS Secret exists, or that the
  ingress controller redirects plain HTTP to HTTPS. On the run of 2026-12-05 ingress-nginx did
  redirect (308).
- **A pod in a trusted range can forge the client address the Gateway sees**, and can reach the
  Service directly on port 18789; the gateway token is then the only gate. `trustedProxies`
  should hold as little as possible: the cluster's pod range trusts every pod in the cluster.
  "What this exposes" under [openclaw](#openclaw) has the detail and the recommended
  NetworkPolicy, which the preset does not render.
- **No NetworkPolicy is applied.** The Composition renders none, so the pod can reach the cluster
  network. Whether anything else on the cluster restricts traffic to or from the Workload's
  namespace was not checked.

[The openclaw container's security
context](../../cluster/compositions/workload/README.md#the-openclaw-containers-security-context) in
the Composition README has the contract.

## Limits

- **`create workloads` is a powerful permission.** Every Workload runs with the cluster-admin
  kubeconfig of its cluster, the `helm` preset is admin-equivalent on the target cluster (a chart
  can create cluster-scoped objects), and `hermes.secretRef` and `openclaw.secretRef` can copy any
  Secret in the namespace into the cluster. Grant it to the operators of the cluster, not to
  tenants, and keep it apart from read access. A reduced-RBAC kubeconfig per workload is a
  follow-up, not built.
- **One Workload per `targetNamespace`.** Two Workloads naming the same target namespace both
  manage it, and the first one deleted removes the namespace under the other. Sharing one also
  weakens the identity a [context bundle](#the-context-bundle) relies on.
- **Delete Workloads before their `KubernetesCluster`, and wait for the cleanup.** Otherwise they
  hang on finalizers, because the credentials they need to clean up are gone. See
  [Deleting](#deleting).
- **A changed `hermes` or `openclaw` Secret arrives late and restarts nothing.** See "Changing the
  Secret" under [hermes](#hermes).
- **The `hermes` or `openclaw` source Secret is held while the Workload exists.** It carries a
  finalizer, so deleting it before the Workload hangs until the Workload is gone. If it is missing,
  the agent's pod waits in `CreateContainerConfigError` until it appears.
- **The composed `Object` that copies a Secret holds that Secret's values**, in its spec on the
  plane; how it rests and who can read it is under
  [How a Secret is copied, and where the copy rests](../architecture/control-plane.md#the-workload-api)
  on the Architecture page.
- **An `openclaw` `host` needs `tlsSecretName` and `trustedProxies`, and is fixed at creation.**
  See "The rules for `host`" under [openclaw](#openclaw).
- **`openclaw` needs a node with about 3 GiB of memory allocatable.** `s-1vcpu-2gb` is too small.
  See "Sizing" under [openclaw](#openclaw).
- **`openclaw` is proven live once, without a model call, on the branch build of 2026-12-05;
  nothing has been created from the merged image (PR #30, `6260da7`, deployed 2026-12-06).** See [What is proven](#what-is-proven-for-openclaw).
- **Only `hermes` can publish its endpoint to Railway.** See
  [Publishing the endpoint](#publishing-the-endpoint).
- **Only `hermes` can have a sign-in proxy (`spec.access`), and it is on a branch.** Not merged,
  not deployed, never run on a real cluster. See
  [What is proven for the sign-in proxy](#what-is-proven-for-the-sign-in-proxy).
- **Creation is eventual.** All composed resources are created in one pass, so an object whose
  namespace does not exist yet fails its first apply and succeeds on a retry.
- **`hermes` runs one replica.** Its container starts as root and drops to uid 10000, so
  `runAsNonRoot` cannot be set, and `readOnlyRootFilesystem` is untested and not set (see
  [Security notes](#security-notes-for-hermes)).
- **The `hermes` default `resources` need a node larger than `s-2vcpu-4gb`.** See the sizing note
  under [hermes](#hermes).

The full contract, including what each preset renders object by object, the guardrails and what
was proven, is in
[`cluster/compositions/workload/README.md`](../../cluster/compositions/workload/README.md); the
design is in [The Workload API](../architecture/control-plane.md#the-workload-api).
