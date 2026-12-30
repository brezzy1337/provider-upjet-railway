# Workload: the workload product API

Phase 3, item 3. `Workload` is what a user of the control plane applies to run something inside a
cluster the plane provisioned: a namespaced `apiextensions.crossplane.io/v2` composite resource in
the group `platform.railway.crossplane.io`, used directly (no claim). `spec.clusterRef` names the
`KubernetesCluster` in the same namespace, `spec.preset` says what to render (`hermes`, `openclaw`,
`helm` or `manifests`) and exactly one block of the same name carries that preset's settings. One Composition,
`workload-presets`, branches on the preset and renders everything to two kinds:
[`provider-kubernetes`](https://github.com/crossplane-contrib/provider-kubernetes) v1.4.1
`Object`s and [`provider-helm`](https://github.com/crossplane-contrib/provider-helm) v1.5.0
`Release`s, both namespaced (`kubernetes.m.crossplane.io/v1alpha1`, `helm.m.crossplane.io/v1beta1`),
which the supervisor runs as processes beside the Railway and DigitalOcean providers. The
supervisor applies everything under `cluster/compositions/` at boot with server-side apply
(`kubectl apply -R`, so this README is skipped and the two YAML files are not); `hack/native-cluster.sh
verify` applies the same directory.

| File               | What it is                                                                                                                                                                   |
|--------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `xrd.yaml`         | Namespaced v2 XRD `workloads.platform.railway.crossplane.io`, kind `Workload`, version `v1alpha1`, `defaultCompositionRef: workload-presets`, CEL rules on `spec`, at the schema root, on `spec.hermes.contextBundle.url`, on `spec.openclaw`, on `spec.access.oidc`, on `spec.access.oidc.scopes`, on `spec.access.session`, on the items of `spec.access.publicPaths` and on `spec.publish.railway.variableName` (the file holds the literal rules). |
| `composition.yaml` | Composition `workload-presets` (label `platform.railway.crossplane.io/preset: all`): `render` (function-go-templating, one inline template with a branch per preset, the publish block and the XR status), `ready` (function-auto-ready). |
| `README.md`        | This file.                                                                                                                                                                   |

## API contract

`spec`:

| Field             | Type   | Required | Default         | Meaning                                                                                                                                                                                                                                 |
|-------------------|--------|----------|-----------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `clusterRef.name` | string | yes      |                 | The `KubernetesCluster` in this namespace, and the name of the two `ProviderConfig`s the composed resources use (see [How the target cluster is reached](#how-the-target-cluster-is-reached)). DNS-1123 label.                             |
| `preset`          | string | yes      |                 | `hermes`, `openclaw`, `helm` or `manifests`. Exactly the block of the same name must be set.                                                                                                                                           |
| `targetNamespace` | string | no       | `metadata.name` | Namespace inside the target cluster that every rendered object gets; the Composition creates it. The default is applied by the Composition, not the CRD, so a `Workload` that relies on it needs a `metadata.name` that is a DNS-1123 label. |
| `hermes`          | object | iff `preset: hermes` | | See below.                                                                                                                                                                                                                              |
| `openclaw`        | object | iff `preset: openclaw` | | See below.                                                                                                                                                                                                                            |
| `helm`            | object | iff `preset: helm`   | | See below.                                                                                                                                                                                                                              |
| `manifests`       | object | iff `preset: manifests` | | See below.                                                                                                                                                                                                                          |
| `access`          | object | no       |                 | Optional, `hermes` only: a browser reaches the workload at `https://<access.host>` through an OpenID Connect sign-in proxy in the workload's pod. See [Access through a sign-in proxy](#access-through-a-sign-in-proxy).                    |
| `publish`         | object | no       |                 | Optional: write the endpoint to an existing Railway service as a `Variable`, through an operator-owned `RailwayPublishTarget`. See [Publishing the endpoint to Railway](#publishing-the-endpoint-to-railway).                             |

`spec.hermes`:

| Field                          | Type    | Required | Default                              | Meaning                                                                                                                                                                                                                   |
|--------------------------------|---------|----------|--------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `image`                        | string  | no       | `nousresearch/hermes-agent:v0.23.4`  | The agent image. The default is a pinned release (v0.23.5 was pushed on 2026-11-28, inside the 7-day cooldown); bumping it is a deliberate change here.                                                                   |
| `replicas`                     | integer | no       | `1`                                  | Fixed at 1 (`minimum: 1`, `maximum: 1`): the data volume is ReadWriteOnce.                                                                                                                                                 |
| `volumeSize`                   | string  | no       | `10Gi`                               | Size of the data volume mounted at `/opt/data`. A Kubernetes quantity.                                                                                                                                                    |
| `storageClassName`             | string  | no       | unset                                | StorageClass of the data volume; unset takes the cluster default (`do-block-storage` on DOKS).                                                                                                                             |
| `secretRef.name`               | string  | yes      |                                      | A Secret in the XR's namespace whose keys are Hermes environment variables: at least `API_SERVER_KEY` and one model key (`ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`, ...), optionally channel tokens such as `TELEGRAM_BOT_TOKEN`. |
| `contextBundle.url`            | string  | no       | unset                                | The block `contextBundle` is optional; this is its one field, required inside it. The bundle's base URL: an init container fetches the agent's identity files from `<url>/SOUL.md`, `<url>/soul.md`, `<url>/system_prompt.md` and `<url>/doctrine.md` before the agent starts. Not a secret. At most 2048 characters, pattern `^https://[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*(:[0-9]{1,5})?(/[^\s?#@]*)?$`: `https://`, a host written as `host` below, an optional port and path; no user info, query string, fragment or whitespace. A CEL rule further requires a public DNS name. Its origin is the audience of the pod's identity token. A change restarts the pod. See [The hermes context bundle](#the-hermes-context-bundle). |
| `host`                         | string  | no       | unset                                | Ingress host. No Ingress is rendered when unset. With `host` and no `tlsSecretName` the Ingress serves plain HTTP and the bearer token travels in clear. A DNS-1123 subdomain of at most 253 characters (a bare host name: no scheme, user info, port, path or query), because the endpoint URL is built from it. |
| `ingressClassName`             | string  | no       | `nginx`                              | `ingressClassName` of the Ingress (only used when `host` is set).                                                                                                                                                         |
| `tlsSecretName`                | string  | no       | unset                                | Name of a `kubernetes.io/tls` Secret in `targetNamespace` inside the target cluster, created beforehand by the user or by cert-manager (the Composition never sees it). With `host`, the Ingress gets `spec.tls: [{hosts: [<host>], secretName: <tlsSecretName>}]` and `status.endpoint` is `https://<host>`. Ignored without `host`. DNS-1123 label. |
| `resources.cpu`                | string  | no       | `"2"`                                | CPU request of the `hermes` container, and its CPU limit too unless `resources.cpuLimit` is set. The default does not schedule on one `s-1vcpu-2gb` node (see [What the live run showed](#what-the-live-run-showed)).     |
| `resources.cpuLimit`           | string  | no       | unset                                | CPU limit of the `hermes` container. Unset or empty, the limit equals `resources.cpu`. The schema has no default for it. A value below `resources.cpu` is not refused by the plane; the target cluster is expected to refuse the Deployment then (not run). Harness-proven for the unset case and for a value above `resources.cpu` only. |
| `resources.memory`             | string  | no       | `4Gi`                                | Memory, as both request and limit. Same remark.                                                                                                                                                                           |

`spec.openclaw` (there is no `replicas` field: the Deployment always has one replica):

| Field              | Type   | Required | Default                                      | Meaning                                                                                                                                                                                                 |
|--------------------|--------|----------|----------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `image`            | string | no       | `ghcr.io/openclaw/openclaw:2026.11.10-slim`  | The Gateway image. The default is a pinned release (see [The openclaw preset](#the-openclaw-preset) for why it is not the tag in OpenClaw's own manifest); bumping it is a deliberate change here. Cannot be empty (`minLength: 1`): an explicit `""` is refused at admission. |
| `volumeSize`       | string | no       | `10Gi`                                       | Size of the state volume. Its `home` subdirectory is mounted at `/home/node/.openclaw`. A Kubernetes quantity.                                                                                          |
| `storageClassName` | string | no       | unset                                        | StorageClass of the state volume; unset takes the cluster default (`do-block-storage` on DOKS). OpenClaw needs local or block storage, not NFS.                                                         |
| `secretRef.name`   | string | yes      |                                              | A Secret in the XR's namespace whose keys are OpenClaw environment variables: `OPENCLAW_GATEWAY_TOKEN` and, to be of use, at least one model provider key (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY` or `OPENROUTER_API_KEY`). Nothing checks the keys at admission (see [The openclaw preset](#the-openclaw-preset)). |
| `host`             | string | no       | unset                                        | Ingress host. No Ingress is rendered when unset. Requires `tlsSecretName` and `trustedProxies` (two CEL rules), so the endpoint built from it is always `https://<host>`. Fixed at creation: it cannot be set, changed or removed on an existing `Workload` (the reasons are in [The openclaw preset](#the-openclaw-preset)). Same restriction as `hermes.host`: a DNS-1123 subdomain of at most 253 characters. |
| `ingressClassName` | string | no       | `nginx`                                      | `ingressClassName` of the Ingress (only used when `host` is set).                                                                                                                                       |
| `tlsSecretName`    | string | with `host` | unset                                     | As `hermes.tlsSecretName`: a `kubernetes.io/tls` Secret in `targetNamespace` inside the target cluster, created beforehand. Required when `host` is set (a CEL rule); the Ingress gets `spec.tls` and `status.endpoint` is `https://<host>`. Allowed and ignored without `host`. DNS-1123 label. |
| `trustedProxies`   | array of strings | with `host` | unset                           | The address ranges that hold the ingress controller's pods, written to `gateway.trustedProxies` in `openclaw.json`. 1 to 8 entries of at most 49 characters, no duplicates. Each is shaped like an IPv4 or IPv6 address or CIDR range; the pattern is a shape check, not an address check. Catch-all ranges are refused (an IPv4 prefix shorter than /8, an IPv6 prefix shorter than /16, so `0.0.0.0/0` and `::/0`). List a range that stays valid when the ingress controller's pods are replaced, not a single pod address. Required when `host` is set (a CEL rule) and fixed at creation, like `host`: a stale list is repaired only by recreating the `Workload`, which deletes the volume claim. Allowed and ignored without `host`. The cluster's pod range works (on DigitalOcean, the cluster subnet) but trusts every pod in the cluster; a range that holds only the ingress controller is better where the cluster has one (see [The openclaw preset](#the-openclaw-preset)). |
| `resources.cpu`    | string | no       | unset: request `250m`, limit `1`             | CPU of the `gateway` container. A value set here is both request and limit (`hermes` differs: it has a separate `resources.cpuLimit`). Unset, the Composition takes OpenClaw's own request and limit. The schema has no default for it. |
| `resources.memory` | string | no       | unset: request `512Mi`, limit `2Gi`          | Memory of the `gateway` container. Same rule. The node needs about 3 GiB allocatable (see "Sizing" in [The openclaw preset](#the-openclaw-preset)).                                                      |

`spec.helm`:

| Field                 | Type    | Required | Default         | Meaning                                                                                                                                                                                                                              |
|-----------------------|---------|----------|-----------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `chart.repository`    | string  | see rule |                 | Helm repository URL. With `chart.name`, the chart to pull when `url` is unset.                                                                                                                                                      |
| `chart.name`          | string  | see rule |                 | Chart name in the repository.                                                                                                                                                                                                        |
| `chart.url`           | string  | see rule |                 | URL of a chart package (`.tgz` or `oci://`); overrides `repository` and `name`.                                                                                                                                                      |
| `chart.version`       | string  | yes      |                 | Chart version, an exact pin. A CEL rule requires it: unset would let the provider late-initialise whatever the repository offers at reconcile time, so the installed chart would float.                                             |
| `values`              | object  | no       |                 | Chart values, passed through as `spec.forProvider.values`.                                                                                                                                                                           |
| `releaseName`         | string  | no       | `metadata.name` | Helm release name and `metadata.name` of the composed `Release` (the Release CRD has no release-name field). At most 53 characters.                                                                                                   |
| `skipCreateNamespace` | boolean | no       | `false`         | `false`: a Namespace `Object` owns `targetNamespace` and the Release is told `skipCreateNamespace: true` so the two do not race. `true`: no Namespace Object; the Release creates the namespace on install if it is missing and nothing deletes it with the Workload. |

`spec.manifests`:

| Field                | Type    | Required | Default | Meaning                                                                                                                                                                                                      |
|----------------------|---------|----------|---------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `items`              | array   | yes      |         | 1 to 50 Kubernetes objects, one `Object` each. Every item needs `apiVersion` and `kind`. `metadata.namespace` is overwritten with `targetNamespace` (except for the cluster-scoped kinds listed below).         |
| `allowClusterScoped` | boolean | no       | `false` | Allow `Namespace`, `ClusterRole`, `ClusterRoleBinding`, `CustomResourceDefinition`, `PersistentVolume`, `StorageClass`, `Node`, `MutatingWebhookConfiguration`, `ValidatingWebhookConfiguration`, `APIService`, `PriorityClass` and `List` (a wrapper around arbitrary objects) in `items`. |

`spec.access` (optional; only with `preset: hermes`; see
[Access through a sign-in proxy](#access-through-a-sign-in-proxy)):

| Field                     | Type             | Required | Default                                      | Meaning                                                                                                                                                                                                                   |
|---------------------------|------------------|----------|----------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `host`                    | string           | yes      |                                              | Host of the Ingress in front of the sign-in proxy. The address is always `https://<host>`, and the redirect address to register with the issuer is `https://<host>/oauth2/callback`. Must differ from `hermes.host`. A DNS-1123 subdomain of at most 253 characters. |
| `tlsSecretName`           | string           | no       | unset                                        | A `kubernetes.io/tls` Secret in `targetNamespace` inside the target cluster, created beforehand. Unset, the Ingress lists the host under `spec.tls` without a `secretName`, so the ingress controller's default certificate serves it. DNS-1123 label. |
| `ingressClassName`        | string           | no       | `nginx`                                      | `ingressClassName` of that Ingress.                                                                                                                                                                                       |
| `port`                    | integer          | no       | `9120` (in the Composition)                  | Port of the service inside the pod that the proxy protects, reached on `127.0.0.1`. 1 to 65535 in the schema, which has no default for it; with `hermes` it must be 9120, where the Hermes Webapp listens (this API has no field to move it). |
| `proxyImage`              | string           | no       | `quay.io/oauth2-proxy/oauth2-proxy:v7.15.6` (in the Composition) | Image of the sign-in proxy, an exact tag or digest. The default lives in the Composition, so a bump reaches every Workload that does not set the field; the sign-in probe must be re-run before the tag changes (see [Known limits](#known-limits)). Cannot be empty. |
| `oidc.issuer`             | string           | yes      |                                              | The issuer's URL, exactly as its discovery document writes it (a trailing slash counts). `https://`, a lower-case DNS name, an optional port and a path of letters, digits and `._~%-/`; no query string or fragment. At most 2048 characters. Not a secret. |
| `oidc.clientId`           | string           | yes      |                                              | The client id registered with the issuer: a public client with PKCE (S256). Letters, digits and `._-:`, at most 255 characters.                                                                                           |
| `oidc.scopes`             | array of strings | no       | `[openid]`                                   | Scopes asked of the issuer, sent joined by spaces. 1 to 10 entries matching `^[A-Za-z0-9._:/-]+$`, no duplicates; `openid` must be among them.                                                                            |
| `oidc.requiredClaims`     | map of strings   | unless `oidc.allowAnyAccount` | unset                   | One entry, claim name to required value. Required unless `oidc.allowAnyAccount` is true (a CEL rule on `oidc`); an empty map counts as unset. The proxy admits a visitor only when that claim of the ID token is a string equal to the value or an array of strings containing it. The plane does not interpret the claim. The name is 1 to 64 letters, digits, `_` or `-` (no dot or slash; checked by the Composition, not at admission); the value is 1 to 256 characters without quotes, backslashes, commas, dollar signs or control characters. |
| `oidc.allowAnyAccount`    | boolean          | no       | unset                                        | `true` admits every account the issuer admits for this client, without a required claim. It has no default: a block with neither this nor `requiredClaims` is refused, and so is one with both.                             |
| `session.refreshInterval` | string           | no       | `2m`                                         | How old a session may get before the proxy asks the issuer to refresh it. A duration of hours, minutes and seconds, each unit at most once and in that order, up to five digits each (`^([0-9]{1,5}h)?([0-9]{1,5}m)?([0-9]{1,5}s)?$`, 2 to 18 characters: `2m`, `90s`, `1h30m`). Must be above zero and shorter than `session.maxLifetime` (two CEL rules on `session`). It is not a bound on how long a withdrawn right lasts (see [Known limits](#known-limits)). |
| `session.maxLifetime`     | string           | no       | `12h`                                        | The longest life of the proxy's session cookie. Same form.                                                                                                                                                                |
| `publicPaths`             | array of strings | no       | `[]`                                         | Paths served without a sign-in, each one exact path. At most 16 entries matching `^/[A-Za-z0-9/_.-]*$`, no duplicates. Refused: an entry ending with `/` (and so `/` alone), `/api` and every path under `/api/`, an entry containing `..` or `//`, and paths under `/oauth2/`. A request to a public path reaches Hermes with the deployment's token, so list only paths that are safe to expose to anyone. |

`spec.publish.railway` (optional; only with `preset: hermes` and its `host` and `tlsSecretName`):

| Field            | Type   | Required | Default                    | Meaning                                                                                                                                                                                                                                                       |
|------------------|--------|----------|----------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `targetRef.name` | string | yes      |                            | Name of a [`RailwayPublishTarget`](../railwaypublishtarget/README.md), the cluster-scoped, operator-owned object that holds the Railway service and environment IDs and lists the namespaces and variable names allowed to publish to them. A DNS-1123 subdomain. The Workload carries no Railway ID of its own. |
| `variableName`   | string | no       | `<METADATA_NAME>_ENDPOINT` | Name of the variable. The default is `metadata.name` upper-cased with dashes replaced by underscores, plus `_ENDPOINT` (`hermes-dev` gives `HERMES_DEV_ENDPOINT`). Set or defaulted, the name must be listed in the target's `spec.variableNames`. Pattern `^[A-Z][A-Z0-9_]*(_ENDPOINT\|_URL)$`, at most 255 characters; a CEL rule refuses names starting with `RAILWAY_` and the database URLs (`DATABASE_URL`, `DATABASE_PUBLIC_URL`, `DATABASE_PRIVATE_URL`, `REDIS_URL`, `REDIS_PUBLIC_URL`, `REDIS_PRIVATE_URL`, `MONGO_URL`, `MONGO_PUBLIC_URL`, `MYSQL_URL`, `MYSQL_PUBLIC_URL`, `POSTGRES_URL`). |

The CEL rules on `spec` (copied by Crossplane into the generated CRD, evaluated after
defaulting), in words: `spec.hermes` is present if and only if `preset` is `hermes`; the same for
`openclaw` (`(self.preset == 'openclaw') == has(self.openclaw)`, message `spec.openclaw is
required when preset is openclaw and not allowed otherwise`), `helm` and `manifests`; every
`manifests.items` entry has `apiVersion` and `kind`; no item's `kind` is in the cluster-scoped
list above unless `manifests.allowClusterScoped` is true; `helm.chart` has `url`, or both
`repository` and `name`; `helm.chart.version` is set (`!has(self.helm) ||
has(self.helm.chart.version)`, message `helm.chart.version is required (an unpinned chart
floats)`); `spec.publish` is set only when `spec.hermes`, `spec.hermes.host` and
`spec.hermes.tlsSecretName` are (`!has(self.publish) || (has(self.hermes) && has(self.hermes.host)
&& has(self.hermes.tlsSecretName))`, message `spec.publish requires the hermes preset with
spec.hermes.host and spec.hermes.tlsSecretName (only a TLS-protected public hermes endpoint is
published; an openclaw endpoint is not, and helm and manifests workloads have no endpoint of their
own)`); `spec.openclaw.host` is set only with `spec.openclaw.tlsSecretName`
(`!has(self.openclaw) || !has(self.openclaw.host) || has(self.openclaw.tlsSecretName)`, message
`spec.openclaw.host requires spec.openclaw.tlsSecretName (without TLS the gateway token and the
Control UI would travel over plain HTTP); set tlsSecretName, or leave host unset and reach the
Gateway inside the cluster`); `spec.openclaw.host` is set only with
`spec.openclaw.trustedProxies` (`!has(self.openclaw) || !has(self.openclaw.host) ||
has(self.openclaw.trustedProxies)`, message `spec.openclaw.host requires
spec.openclaw.trustedProxies (the Gateway refuses requests through an ingress controller it does
not trust); list the ingress controller's pod addresses or the cluster's pod range, or leave host
unset`); and with `spec.hermes.contextBundle`, `spec.targetNamespace` does not start with `kube-`.
The rule on `spec.hermes.contextBundle.url` requires a public DNS name as its host (both are
explained under [The hermes context bundle](#the-hermes-context-bundle)). The rules on
`spec.openclaw` are transition rules (they read `oldSelf`, so they run on updates only, when the
block exists before and after). `host` is the same as before, an absent `host` counting as empty
(`(has(oldSelf.host) ? oldSelf.host : '') == (has(self.host) ? self.host : '')`, message
`spec.openclaw.host cannot be changed after creation: the Control UI's allowed origin is written
to the state volume on first boot only; recreate the Workload, or keep the host`).
`trustedProxies` is the same as before, an absent list counting as the empty list
(`(has(oldSelf.trustedProxies) ? oldSelf.trustedProxies : []) == (has(self.trustedProxies) ?
self.trustedProxies : [])`, message `spec.openclaw.trustedProxies cannot be changed after
creation: the list is written to the state volume on first boot only; recreate the Workload, or
keep the list`). The rule on `spec.publish.railway.variableName` refuses the reserved names. The
rules at the schema root are there because it is the only place that can read `metadata.name`. Two
apply when `spec.publish` is set without `variableName`: `metadata.name` must then match
`^[a-z]([-a-z0-9]*[a-z0-9])?$` (a name with a dot or a leading digit would derive an invalid
variable name) and must not start with `railway-` (it would derive a reserved one). One applies
when `spec.hermes.contextBundle` is set: `metadata.name` must not be `default`. Three rules on
`spec` are about `spec.access`: it is set only with `spec.hermes` (`!has(self.access) ||
has(self.hermes)`, message `spec.access requires the hermes preset: the sign-in proxy is not
implemented for the other presets yet; remove spec.access or use preset hermes`); with `hermes`
its `port` is 9120 (message `with the hermes preset spec.access.port must be 9120: that is the
port the Hermes Webapp listens on, and it is not configurable here; leave spec.access.port
unset`); and `access.host` differs from `hermes.host` when both are set (message
`spec.access.host must differ from spec.hermes.host: one host is the agent's API and the other the
sign-in proxy, each with its own Ingress; use two host names`). One rule on
`spec.access.oidc.scopes` requires `openid` in the list. Two rules on `spec.access.oidc` say who
is let in: `requiredClaims` has one entry or `allowAnyAccount` is true (message `spec.access.oidc
requires requiredClaims, or allowAnyAccount: true to admit every account the issuer admits for
this client`), and not both (message `spec.access.oidc.requiredClaims and
spec.access.oidc.allowAnyAccount: true cannot be set together: one admits only accounts with the
claim and the other every account; remove one`). Two rules on `spec.access.session` compare the
durations with CEL's `duration()`, after the defaults `2m` and `12h` have been filled in:
`refreshInterval` is above zero (message `spec.access.session.refreshInterval must be longer than
zero: with a zero interval the sign-in proxy never asks the issuer again; set a duration such as
2m`) and below `maxLifetime` (message `spec.access.session.refreshInterval must be shorter than
spec.access.session.maxLifetime (defaults 2m and 12h): the sign-in proxy refuses to start
otherwise; shorten refreshInterval or lengthen maxLifetime`). Four rules on each item of
`spec.access.publicPaths` refuse an entry that ends with `/`, `/api` and anything under `/api/`,
an entry containing `..` or `//`, and anything under `/oauth2/`. The literal rules, and so their number, are in `xrd.yaml`.

`status`:

| Field             | Meaning                                                                                                                                                  |
|-------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------|
| `targetNamespace` | The namespace inside the target cluster (`spec.targetNamespace` or `metadata.name`).                                                                   |
| `providerConfig`  | Name of the `ProviderConfig`s the composed resources use (`spec.clusterRef.name`).                                                                      |
| `endpoint`        | `hermes`: what the rendered Ingress serves: `https://<host>` when `spec.hermes.host` and `spec.hermes.tlsSecretName` are set, `http://<host>` with `host` alone, else `http://<name>.<targetNamespace>.svc:8642`. `openclaw`: `https://<host>` when `spec.openclaw.host` is set (it requires `spec.openclaw.tlsSecretName`), else `http://<name>.<targetNamespace>.svc:18789`; never `http://<host>`. Empty for `helm` and `manifests`. |
| `publish`         | The publish verdict in one line (see [the verdicts](#verdicts)); empty when `spec.publish` is unset.                                                     |
| `publishedVariable` | Name of the Railway variable the endpoint is written to (`spec.publish.railway.variableName`, default `<METADATA_NAME>_ENDPOINT`). Set only while the `Variable` is composed, freshly published or retained; empty otherwise. |
| `publishedValue`  | The URL last published, set by the Composition on every fresh publish and carried forward while the `Variable` is retained; empty when nothing is published. The frozen Secret is restored from it (see [the freeze](#verdicts)), so operators should not grant tenants write access to the `workloads/status` subresource. |
| `objects`         | Number of preset resources (Objects and Releases) the Composition rendered. The two publish resources are not counted.                                  |
| `access.url`      | `https://<spec.access.host>` while `spec.access` is set; absent on a `Workload` that never had the block. It says what was rendered, not that a sign-in works. |

`targetNamespace`, `providerConfig`, `endpoint` and `objects` are set from the first reconcile:
they derive from the spec and from what was rendered; so is `access.url`. `publish`, `publishedVariable` and
`publishedValue` also depend on the `RailwayPublishTarget` and on observed state (the Ingress
Object's readiness, an existing `Variable`). Crossplane adds `spec.crossplane.*` and `status.conditions` itself; with `spec.publish`
the Composition adds a `Published` condition to them, and with `spec.access` an `AccessConfigured`
condition (`True` with reason `Rendered`; `False` with reason `NotRequested` and the message
`spec.access is unset` on a `Workload` that had the block and dropped it).

### kubectl columns

The XRD declares `additionalPrinterColumns`; Crossplane copies them into the
generated CRD and appends five of its own after them, so the XRD does not declare those: `SYNCED`,
`READY`, `COMPOSITION`, `COMPOSITIONREVISION` (priority 1, so `-o wide` only) and `AGE` (Crossplane
v2.2.1: the list is `CompositeResourcePrinterColumns` in `internal/xcrd/schemas.go`, appended in
`internal/xcrd/crd.go`). `kubectl get workloads` shows, after `NAME`: `PRESET` (`spec.preset`),
`CLUSTER` (`spec.clusterRef.name`), `ENDPOINT` (`status.endpoint`, empty for `helm` and
`manifests`), then `SYNCED`, `READY`, `COMPOSITION`, `AGE`. `-o wide` adds `TARGET-NAMESPACE`
(`status.targetNamespace`), `OBJECTS` (`status.objects`), `PUBLISH` (`status.publish`, empty when
`spec.publish` is unset), `ACCESS` (`status.access.url`, empty when `spec.access` is unset; added
with `spec.access` and shown on the harness) and Crossplane's `COMPOSITIONREVISION`.
What is proven about the columns is on the
[Workload page](../../../docs/platform/workload.md#kubectl-columns).

## What each preset renders

`workload-presets` has two pipeline steps. `render` runs one inline Go template through
`function-go-templating`; `ready` runs `function-auto-ready`, which marks the composite `Ready=True`
once every composed resource is. Objects and Releases are managed resources with a `Ready`
condition, so auto-ready's condition pass covers them; an Object's own `Ready` follows its
`spec.readiness.policy`, which provider-kubernetes's CRD defaults to `SuccessfulCreate` (Ready once
the apply succeeded). Only the Deployment Object of `hermes` and of `openclaw` sets a readiness
block; every other Object takes the default.

Every composed resource gets `spec.providerConfigRef: {kind: ProviderConfig, name:
<clusterRef.name>}`. Objects get explicit names, `<xr name>-<composition resource name>`, so
`spec.references[].dependsOn` can point at them (see the guardrails for what `dependsOn` does and
does not order). The Release's `metadata.name` is `spec.helm.releaseName` or the XR's name.

| Preset      | Composition resource name | Kind      | What it manages in the target cluster                                                                                                                                                                                                  | Readiness                                                       |
|-------------|---------------------------|-----------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------|
| all         | `namespace`               | `Object`  | `v1 Namespace <targetNamespace>` with the Pod Security Admission labels `pod-security.kubernetes.io/enforce: baseline` and `pod-security.kubernetes.io/enforce-version: latest`. In `helm`, only when `skipCreateNamespace` is false.    | default (`SuccessfulCreate`)                                    |
| `manifests` | `manifest-<i>`            | `Object`  | `items[i]` with `metadata.namespace` set to `targetNamespace` (not for the cluster-scoped kinds above). `dependsOn` the Namespace Object.                                                                                               | default (`SuccessfulCreate`)                                    |
| `helm`      | `release`                 | `Release` | `forProvider.chart` with the keys present in `spec.helm.chart`, `namespace: <targetNamespace>`, `values`, `wait: true`, `skipCreateNamespace` = not `spec.helm.skipCreateNamespace`.                                                  | the provider's `Ready` (with `wait`, once the chart's workloads are up) |
| `hermes`    | `secret`                  | `Object`  | `v1 Secret <name>-env` (`type: Opaque`); its `data` is copied by provider-kubernetes from `spec.hermes.secretRef` (below). `dependsOn` the Namespace Object.                                                                              | default (`SuccessfulCreate`)                                    |
| `hermes`    | `serviceaccount`          | `Object`  | Only when `contextBundle` is set: `v1 ServiceAccount <name>` with `automountServiceAccountToken: false`, the pod's identity towards the bundle's server. `dependsOn` the Namespace Object. With it the Deployment gets `serviceAccountName: <name>`, the projected volume `context-identity`, the init container `context-bundle` and a `dependsOn` on this Object (see [The hermes context bundle](#the-hermes-context-bundle)). | default (`SuccessfulCreate`)                                    |
| `hermes`    | `pvc`                     | `Object`  | `PersistentVolumeClaim <name>-data`, ReadWriteOnce, `volumeSize`, `storageClassName` when set.                                                                                                                                         | default (`SuccessfulCreate`)                                    |
| `hermes`    | `deployment`              | `Object`  | `apps/v1 Deployment <name>`: 1 replica, strategy `Recreate`, labels `app.kubernetes.io/name: hermes-agent`, `app.kubernetes.io/instance: <name>`; pod spec with `automountServiceAccountToken: false` and `securityContext.seccompProfile.type: RuntimeDefault`; container `hermes` from `image` with `securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL], add: [CHOWN, SETUID, SETGID, DAC_OVERRIDE, FOWNER]}, seccompProfile: {type: RuntimeDefault}}` (the image starts as root and drops to uid 10000 through s6-overlay, so `runAsNonRoot` cannot be set; `readOnlyRootFilesystem` is untested and not set; see [The hermes container's capabilities](#the-hermes-containers-capabilities)), `args: [gateway, run]`, env `API_SERVER_ENABLED=true`, `API_SERVER_HOST=0.0.0.0`, `API_SERVER_PORT=8642`, `HERMES_HOME=/opt/data`, `envFrom` the Secret, port `api` 8642, `/opt/data` from the PVC, TCP readiness probe on 8642 (20 s initial delay, every 10 s), requests = limits from `resources`. `dependsOn` the Namespace, Secret and PVC Objects. | `DeriveFromCelQuery`: `object.?status.?conditions.orValue([]).exists(c, c.type == 'Available' && c.status == 'True')` |
| `hermes`    | `service`                 | `Object`  | `v1 Service <name>`, ClusterIP, port 8642 to 8642, selecting the labels.                                                                                                                                                              | default (`SuccessfulCreate`)                                    |
| `hermes`    | `ingress`                 | `Object`  | Only when `host` is set: `networking.k8s.io/v1 Ingress <name>`, `ingressClassName`, one rule `host` -> service `<name>:8642`, path `/` Prefix; with `tlsSecretName`, `spec.tls: [{hosts: [<host>], secretName: <tlsSecretName>}]`.      | default (`SuccessfulCreate`)                                    |
| `hermes`    | `accessconfig`            | `Object`  | Only when `spec.access` is set: `v1 ConfigMap <name>-access-proxy` with two keys, `oauth2-proxy.yaml` (the sign-in proxy's configuration) and `client-secret` (empty: the client is a public one). No secret in it. `dependsOn` the Namespace Object. With it the Deployment gets the pod-template annotation `checksum/access-config`, the init containers `access-setup` and `access-secrets`, the container `access-proxy` and three volumes, and the Service a second port, `access` 4180 (see [Access through a sign-in proxy](#access-through-a-sign-in-proxy)). | default (`SuccessfulCreate`)                                    |
| `hermes`    | `accessingress`           | `Object`  | Only when `spec.access` is set: `networking.k8s.io/v1 Ingress <name>-access`, `access.ingressClassName`, one rule `access.host` -> service `<name>:4180`, path `/` Prefix; always `spec.tls: [{hosts: [<access.host>]}]`, with `secretName: <access.tlsSecretName>` when that is set. `dependsOn` the Namespace Object. | default (`SuccessfulCreate`)                                    |
| `openclaw`  | `secret`                  | `Object`  | `v1 Secret <name>-env` (`type: Opaque`); its `data` is copied by provider-kubernetes from `spec.openclaw.secretRef`, by the same mechanism as the hermes Secret (below). `dependsOn` the Namespace Object.                               | default (`SuccessfulCreate`)                                    |
| `openclaw`  | `config`                  | `Object`  | `v1 ConfigMap <name>-config` with two keys: `openclaw.json` (OpenClaw's own Kubernetes config with `gateway.bind: "lan"` and, when `host` is set, `gateway.controlUi.allowedOrigins: ["https://<host>"]`, which is `status.endpoint`, and `gateway.trustedProxies` from `spec.openclaw.trustedProxies`) and `AGENTS.md` (OpenClaw's own text). The init container copies each to the state volume only when it is missing there. | default (`SuccessfulCreate`)                                    |
| `openclaw`  | `pvc`                     | `Object`  | `PersistentVolumeClaim <name>-data`, ReadWriteOnce, `volumeSize`, `storageClassName` when set.                                                                                                                                         | default (`SuccessfulCreate`)                                    |
| `openclaw`  | `deployment`              | `Object`  | `apps/v1 Deployment <name>`: 1 replica, strategy `Recreate`, labels `app.kubernetes.io/name: openclaw`, `app.kubernetes.io/instance: <name>`; pod spec with `automountServiceAccountToken: false` and `securityContext: {fsGroup: 1000, fsGroupChangePolicy: OnRootMismatch, seccompProfile: {type: RuntimeDefault}}`; init container `init-config` (`busybox:1.38`, `securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}`) that mounts the state volume at `/state-volume`, creates `/state-volume/home` with mode 0700, seeds `openclaw.json` and `workspace/AGENTS.md` there from the ConfigMap when missing and prepares `/tmp-volume/gateway-tmp` with mode 1777; container `gateway` from `image` with `command: [node, /app/dist/index.js, gateway, run]`, `securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}`, env `HOME=/home/node`, `OPENCLAW_CONFIG_DIR=/home/node/.openclaw`, `XDG_CACHE_HOME=/home/node/.openclaw/.cache`, `NODE_ENV=production`, `envFrom` the Secret, port `gateway` 18789, `/home/node/.openclaw` from the PVC (`subPath: home`), `/tmp` from an `emptyDir` (`subPath: gateway-tmp`), three exec probes that run `node` against `127.0.0.1:18789` and check the JSON answer (`/readyz` with `ready === true` for startup, up to 30 tries 10 s apart, and for readiness; `/healthz` with `ok === true` for liveness), resources from `resources`. `dependsOn` the Namespace, Secret, ConfigMap and PVC Objects. | `DeriveFromCelQuery`, the same query as `hermes`                |
| `openclaw`  | `service`                 | `Object`  | `v1 Service <name>`, ClusterIP, port `gateway` 18789 to 18789, selecting the labels.                                                                                                                                                  | default (`SuccessfulCreate`)                                    |
| `openclaw`  | `ingress`                 | `Object`  | Only when `host` is set: `networking.k8s.io/v1 Ingress <name>`, `ingressClassName`, one rule `host` -> service `<name>:18789`, path `/` Prefix; always `spec.tls: [{hosts: [<host>], secretName: <tlsSecretName>}]` (`host` requires `tlsSecretName`); annotations `nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"` and `nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"`. | default (`SuccessfulCreate`)                                    |

So `manifests` composes `1 + len(items)` resources, `helm` 1 or 2, `hermes` 5 to 9 (one more with
`host`, one more with `contextBundle`, two more with `spec.access`), `openclaw` 6 or 7;
`status.objects` says which. A last
document of the XR's own type with no composition-resource-name annotation updates the XR's status
(function-go-templating v0.13.3 README, "Updating status").

**The Hermes Secret.** The template writes no secret value, and the `Workload` holds only a
reference: the endpoint URL of
`spec.publish` is the only value the template writes itself, and it is not a credential (it is
already in `status.endpoint`). The `secret` Object's
manifest is rendered without `data`; its `spec.references[]` carries `patchesFrom: {apiVersion:
v1, kind: Secret, name: <spec.hermes.secretRef.name>, namespace: <XR namespace>, fieldPath:
data}` with `toFieldPath: data`. provider-kubernetes (`internal/controller/namespaced/object/object.go`,
`resolveReferencies`) reads the referenced Secret from the control plane with its local client on
every reconcile and sets `spec.forProvider.manifest.data` from it before applying the
Secret to the target cluster, so a key change in the source Secret reaches the cluster on the next
poll (between 2 and 4.5 minutes on the live run of 2026-12-05, and the pod is not restarted; see
[What the live run showed](#what-the-live-run-showed)). Three consequences: the source Secret
carries a finalizer (`kubernetes.crossplane.io/referred-by-object-<Object UID>`) while the Object
exists, so deleting it before the Workload hangs until the Workload is gone;
the Object on the plane holds the copied values once it has reconciled, because the provider
writes them, base64, into the Object's own `spec.forProvider.manifest.data` (seen on the harness),
so an Object that copies a Secret is to be treated as that Secret (see
[Tenancy and ordering](#tenancy-and-ordering));
and the copy would also be visible in the Object's `status.atProvider.manifest` if
provider-kubernetes ran without `--sanitize-secrets`; on this plane the supervisor passes that flag,
so Secret `data` is redacted from Object status, and from status only.
If the source Secret is missing, the Object stays `Synced=False` with `cannot get referenced
resource` and the Deployment's pod waits in `CreateContainerConfigError` until it appears.

**Hermes facts** the preset is built on, from the Hermes docs
([hermes-agent.nousresearch.com](https://hermes-agent.nousresearch.com), read 2026-11-28; what the
live run of 2026-12-05 showed is in the two sections that follow): image `nousresearch/hermes-agent`, command `gateway
run`, data directory `/opt/data` (`HERMES_HOME`), API server off by default and enabled with
`API_SERVER_ENABLED=true`, bound to `API_SERVER_HOST` (default 127.0.0.1, hence `0.0.0.0` here) on
`API_SERVER_PORT` (default 8642), `API_SERVER_KEY` required as the bearer token when the API is on,
no documented health URL (hence the TCP probe), recommended 4 GB memory and 2 CPU. Because the API
authenticates with that bearer token, an Ingress without `tlsSecretName` sends it in clear; the
preset does not assume an ingress controller with a default certificate, so `status.endpoint` says
`http://` in that case.

### The hermes container's capabilities

The container drops `ALL` capabilities and adds back five: `CHOWN`, `SETUID`, `SETGID`,
`DAC_OVERRIDE` and `FOWNER`. All five are in the set the Pod Security `baseline` profile allows, so
the namespace's `enforce: baseline` label admits the pod. `allowPrivilegeEscalation: false` and the
`RuntimeDefault` seccomp profile are unchanged.

The five are the smallest set tried that worked, not a proven minimum. The reason for adding any
is what `nousresearch/hermes-agent:v0.23.4` does at start, observed on a live DOKS cluster on
2026-12-05. The image is built on s6-overlay: it starts as root and drops to the user `hermes`
(uid 10000). With `drop: [ALL]` and nothing added, which is what the Composition rendered until
then, the pod crash-looped with exit code 111 and the log line `s6-applyuidgid: fatal: unable to
set supplementary group list: Operation not permitted`. Three variants were then tried on that
cluster with throwaway pods:

| Container `securityContext`                                              | Result                                                                                                                                   |
|--------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------|
| drop `ALL`, add `CHOWN`, `SETUID`, `SETGID`, `DAC_OVERRIDE`, `FOWNER`    | Starts. `/health` answers 200 on the pod IP, port 8642; `/v1/models` answers 401 without the bearer key and 200 with it.                 |
| drop `ALL`, add `CHOWN`, `SETUID`, `SETGID`                              | The container runs but the API never listens (`chmod: changing permissions of '/run/hermes-service': Operation not permitted`).          |
| drop `ALL`, with `runAsUser`, `runAsGroup` and `fsGroup` 10000           | Fails in s6 preinit (`/run belongs to uid 0 instead of 10000`).                                                                          |

So `CHOWN`, `SETUID` and `SETGID` alone did not serve, and adding `DAC_OVERRIDE` and `FOWNER`
together did. The two were not tried apart, so it is not known whether both are required.
`DAC_OVERRIDE` is the broad one: it bypasses file permission checks. Bisecting the two is a
follow-up for the next live cluster. `runAsNonRoot` is not possible with this image, and
`readOnlyRootFilesystem` is still untested.

The five capabilities were then run through the Composition on the same cluster: with the fixed
Composition applied to the live plane, the Deployment rolled, the pod ran 1/1 and the `Workload`
became Ready. An image set through `spec.hermes.image` gets the same `securityContext`.

### The hermes context bundle

`spec.hermes.contextBundle` is optional. With it, the agent's identity files are not in the
`Workload`, in the rendered objects or in git: the pod pulls them at start from a context bundle
served over HTTPS, and authenticates with its own identity: a short-lived ServiceAccount token
that the target cluster signs and the bundle's server verifies. No credential for the bundle is
configured on the plane or copied to the cluster. A hermes `Workload` without the block renders
exactly as before. This section is also the contract for whoever runs a bundle's server: see "What
the bundle's server must do" below.

**What has been run.** The block was written on 2026-12-11 from the image's source at tag v0.23.4,
with a static bearer token copied from a Secret; the rendering and the script of that version were
run on the native harness on 2026-12-14 and 2026-12-15 (the script on the host, against a local
HTTPS stub). The pod identity replaced the static token on 2026-12-17.

- **Proven on a live DOKS cluster on 2026-12-17, with a probe pod:** a projected token requested
  with `expirationSeconds: 600` was signed with RS256, carried the requested audience and the
  subject `system:serviceaccount:<namespace>:<serviceaccount>`, lived 600 seconds and verified with
  nothing but the cluster's public keys (its JWKS). A wrong audience, another subject, an edited
  token and an expired token (the checker's clock moved past `exp`) were each rejected.
- **On the harness, commit `04ad60a`:** 454 PASS, 0 FAIL, 6 SKIP on 2026-12-17 (`verify` with
  `VERIFY_SLOW_CONTEXT_BUNDLE=1`). The extracted script ran on the host against a local stub, and a
  token minted on the plane verified against the keys `hack/cluster-identity-keys.sh` prints.
- **On the harness, with the refusals below, which were added after that commit:** 458 PASS,
  0 FAIL, 6 SKIP on 2026-12-17, with the same option. The template's `kube-` refusal was tried by
  hand on that plane, outside `verify`.
- **Proven live on 2026-12-19, in a pod on a DOKS cluster, against a real bundle server:** the
  init container fetched the four files with HTTP 200 on the first attempt and the Workload
  became Ready. With the agent then refused by the server (404, later 403), a restarted pod
  kept the files of the earlier fetch and started, and the Workload stayed Ready
  ([2026-12-19 report](../../../docs/reports/2026-12-19.md)). That was before the 403 rule below
  existed: a 403 then kept the files like any other failure.
- **On the harness on 2026-12-21, with the 403 rule and `resources.cpuLimit`:** 461 PASS, 0 FAIL,
  7 SKIP. An HTTP 403 now stops the init container with exit 1 even when the marker matches (see
  "The failure rule" below). Neither has been run on a real cluster.
- **On the harness on 2026-12-23, with the remembered refusal** (the script on the host, with a
  state directory set): a 403 creates the flag file and leaves the home directory unchanged; the
  next run, answered 404, exits 1 with the "refused earlier" line and does not start on the kept
  files; the run after that, answered 200, exits 0 and the flag is gone. A 403 on a later file
  only (`system_prompt.md`) exits 1 with nothing written.
- **Not run:** the init container in a pod on the harness; whether Hermes reads the files; a
  change of `url` in a pod; a 403 after a failed attempt at the same file; a state directory that
  cannot be written; a remembered refusal followed by a 5xx, a timeout or an unreadable token;
  what the kubelet does with the `emptyDir`; a `cpuLimit` below `cpu`; an empty `cpuLimit`.

**The URL.** `contextBundle.url` is the bundle's base URL, a plain field, checked at admission.
It is not a secret and must not carry one: it is readable in the `Workload` and in the pod
template of the rendered Deployment, and its SHA-256 is in the marker on the data volume, which
the agent can read. The schema's pattern (in the field table above) admits `https://` only, a host
of lower-case DNS labels, an optional port and an optional path, at most 2048 characters in all;
user info, a query string, a fragment and whitespace are refused (no `@`, `?` or `#` anywhere), and
a trailing slash is allowed and ignored. The script checks the value again as a second layer: it
refuses one that does not start with `https://` or that holds `?` or `#`.

**What is refused.** The block is refused when the identity it would produce is unsafe. Each row
below is a CEL rule at admission. The template repeats the last two, and it alone covers a
`targetNamespace` that defaults to a name starting with `kube-`: its `fail` leaves the `Workload`
admitted but `Synced=False`, with the message.

| Refused                                                                                                                                  | Why                                                                                                                                                                                                                  |
|------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| A `url` whose host has no dot, is `kubernetes.default`, ends in `.svc` or `.cluster.local`, or is an IPv4 address (last label all digits) | The host becomes the token's audience. One that the cluster's own API server accepts would make the token a credential for that API, in the hands of the bundle's server. The port and the path play no part.          |
| `targetNamespace` starting with `kube-`                                                                                                  | Those namespaces are the cluster's, and the namespace is part of the identity. A `metadata.name` starting with `kube-` is refused by the template when `targetNamespace` is unset, because the namespace is then the name. |
| A `Workload` named `default`                                                                                                             | Its ServiceAccount would be the `default` one that every namespace has and that every pod naming none gets.                                                                                                           |

The rule on the host is a list of known shapes, not proof that a name is public: a short in-cluster
name with one dot (`<service>.<namespace>`) passes it, and so does a cluster's public API address or
an in-cluster name under another cluster domain. Do not use a `url` whose origin is an audience of
the target cluster's API. An existing ServiceAccount with the `Workload`'s name in the target
namespace is taken over, and deleted with the `Workload`. The template has one more guard, not
reachable through an admitted `Workload`: it refuses an empty audience, which Kubernetes would
replace with the API server's own.

**The identity token.** The kubelet requests it from the target cluster's API server when it sets
up the pod's projected volume, and refreshes it while the pod runs, which is why the script reads
the file again before every attempt. It is a JWT, signed with RS256 on the DOKS cluster checked,
and says:

| Claim         | Value                                                                                                                                                                    |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `iss`         | The cluster's issuer. The one DOKS cluster checked used the Kubernetes default, `https://kubernetes.default.svc.cluster.local`.                                          |
| `sub`         | `system:serviceaccount:<targetNamespace>:<name>`, `<name>` being the `Workload`'s name.                                                                                  |
| `aud`         | The origin of `contextBundle.url`: scheme, host and the port if one is written; no path, no trailing slash. `https://a.example:8443/x/y` gives `https://a.example:8443`. |
| `exp` - `iat` | 600 seconds (`expirationSeconds: 600`, the shortest Kubernetes issues).                                                                                                  |

**What the bundle's server must do.** Before the first fetch, the issuer and the public keys of the
target cluster are registered with the server, as one entry per cluster.
`hack/cluster-identity-keys.sh --kubeconfig FILE` prints both. The server cannot fetch them by
itself: the JWKS endpoint of the DOKS cluster of 2026-12-17 answered 403 without a credential. On
every request, the server must do all of this, and refuse the request when one check fails:

1. **Algorithm.** Accept RS256 only, whatever the token's header says. No `none`, no HMAC.
2. **Key.** Select the key by the header's `kid`, from the registered keys only. Never use a key or
   a URL that the token itself carries (`jwk`, `jku`, `x5c`, `x5u`). Verify the signature with it
   before trusting any claim.
3. **Issuer.** Compare `iss` with the issuer registered for that key's cluster. Identify the cluster
   by the key that verified, never by `iss`: every cluster that keeps the Kubernetes default issuer
   shares it, so the issuer cannot identify the cluster.
4. **Audience.** `aud` must contain the server's own origin, compared as an exact string:
   `https://h` and `https://h:443` are different audiences, so the `url` in the `Workload` has to be
   written the way the server expects. Never use an audience that is also an audience of a cluster's
   API: the token would then be a credential for that API.
5. **Time.** Check `exp` and `nbf` with a small clock skew, and refuse a token whose lifetime
   (`exp` - `iat`) is over 600 seconds plus that skew.
6. **Subject.** Authorise exact subjects, each tied to one cluster and to the bundle it may read.
   Two clusters can hold the same subject. Never authorise a namespace pattern or a prefix: whoever
   writes the `Workload` chooses its name and its `targetNamespace`, so a pattern would let them
   choose an identity it matches.

**What it adds.** One more composed `Object`, `<xr name>-serviceaccount` (resource name
`serviceaccount`), which manages `v1 ServiceAccount <name>` in the target namespace, with
`automountServiceAccountToken: false`. `status.objects` counts one more. The Deployment gets a
`dependsOn` on that Object, `serviceAccountName: <name>`, the projected volume `context-identity`
and one init container, `context-bundle`. The pod's own `automountServiceAccountToken: false`
stays, so no container gets a token for the cluster's API. The `hermes` container is unchanged and
does not mount `context-identity`. When the `Workload` is deleted, that `dependsOn` makes
provider-kubernetes hold the ServiceAccount Object, with a finalizer, until the Deployment Object is
gone.

**Its limits.**

- **Who can obtain such a token.** Whoever administers the target cluster, or can create pods in
  the target namespace under that ServiceAccount (or request a token for it), can obtain one and
  read the bundle. That is one more reason for one `Workload` per `targetNamespace` (see
  [Tenancy and ordering](#tenancy-and-ordering)).
- **Whoever chooses the image holds the token.** The init container runs `spec.hermes.image` as root
  with the token mounted, so the image can do with it what it likes, whatever the script does.
- **It is a bearer token while it lives.** Whoever holds a copy can use it until it expires, at most
  10 minutes later. It is for the bundle's server only as far as servers check the audience: one
  that trusts the cluster's keys and skips that check accepts it too.
- **A key rotation of the cluster** makes fetches fail until the server has the new key. Files
  already fetched from the same `url` are kept meanwhile, unless the server answers 403 for the
  unknown key (which status it answers is up to the server); a first boot waits.
- **Revocation is done at the server**, by no longer authorising the subject or by removing the
  cluster's key. It takes effect at the next fetch, that is at the next pod start, and what
  follows depends on the status the server answers. With HTTP 403 the init container exits 1 and
  the agent does not start, whatever the marker records (harness-proven on 2026-12-21, not run on
  a real cluster), and the refusal is remembered for the life of the pod (see "The failure rule"
  below). With any other status it does not stop an agent that already has files from the same
  URL: the fetch fails, the marker matches, and the agent starts on the files kept. So revoking
  access must answer 403: a 401, a 404 or a redirect keeps the files and starts the agent.
  Neither stops a pod that is already running: the fetch runs at pod start only, and the
  `Workload` API has no dedicated restart or stop control. A change to the pod template
  (`resources`, `image`, `contextBundle.url`) replaces the pod, which runs the fetch again
  (expected Deployment behaviour, not run).
- **Any HTTP 403 on a bundle file counts as a refusal, whoever produced it.** The script cannot
  tell the server's 403 from one that a proxy, a firewall rule or a storage backend in front of
  it answers. The server and everything in front of it must answer 403 only for a deliberate
  refusal.

**The init container.** Same image as the agent, so there is no second pin; `command:
[/usr/bin/python3, -I, -c, <script>]` replaces the image's entrypoint, and the script uses the
Python standard library only. The interpreter is named by its full path because a bare name is
looked up on `PATH`, which in this image also lists a directory of the agent's volume. `-I` is Python's isolated mode: no `PYTHON*` variable and no directory of the user
or the working directory can add code to the script. Four environment variables and no `envFrom`:
`HERMES_HOME=/opt/data`, `HERMES_CONTEXT_BUNDLE_URL` with the value of `contextBundle.url`,
`HERMES_CONTEXT_BUNDLE_IDENTITY_FILE=/var/run/secrets/context-bundle/token`, the token's path,
and `HERMES_CONTEXT_BUNDLE_STATE_DIR=/var/run/context-bundle-state`. The data volume is at
`/opt/data`, `context-identity`, read-only, at `/var/run/secrets/context-bundle`, and
`context-state` at `/var/run/context-bundle-state`. `context-state` is an `emptyDir` that only
the init container mounts: it is where a refusal is remembered (see "The failure rule" below),
it outlives a restart of the init container and goes with the pod, and nothing of it is on the
data volume. Requests are 50m CPU and 64Mi memory under limits of 250m and 128Mi. The token is
read from the file: it is not in an environment variable, in the container's
arguments or in the rendered manifest, and the script logs neither the token, the URL nor any file
content (errors are logged by class name or HTTP status only). A token that cannot be read, is
empty, is over 16 KiB or holds a character outside `A-Za-z0-9._-` is not sent: the script prints
`context-bundle: the identity token could not be read`, and the fetch has failed without a further
attempt.

**Its rights.** It runs as root, the image's default user, with `allowPrivilegeEscalation: false`,
the `RuntimeDefault` seccomp profile and `ALL` capabilities dropped but two: `DAC_OVERRIDE` and
`CHOWN`. The volume's top directory is root-owned on a fresh volume and owned by `hermes` (uid
10000) after the first boot, so root needs `DAC_OVERRIDE` to write into a used one; `CHOWN` gives
the files to 10000:10000, which the image's entrypoint does not do for `SOUL.md` or `context/`.
Both are allowed by Pod Security `baseline`. An image set through `spec.hermes.image` must have
`/usr/bin/python3` and start as root for this to work.

**What it fetches.** `GET <url>/<file>` with `Authorization: Bearer <token>` for `SOUL.md`,
`soul.md`, `system_prompt.md` and `doctrine.md`. Per file: up to 3 attempts 2 seconds apart; a
10 second timeout on each socket operation and a 30 second deadline on the body, by the clock from
the start of the attempt; only status 200 counts, a redirect is a failure (it is not followed, so
the token goes to one host), and so is a body over 1 MiB. The deadline is checked between two reads
of the body, each of which waits at most the 10 seconds, so a slow body cannot stretch an attempt
past about 40 seconds; an attempt past the deadline fails with the reason `deadline` in the file's
failure line (`<file>: failed: deadline (3 attempts)`) and counts as one of the three. The deadline
bounds the body only: connecting, TLS and the response headers are bounded by the 10 second
socket timeout on each operation, not by the deadline, which is first noticed at the first read
of the body. An HTTP 403 is the one status that is not tried again: the file fails at that
attempt (see "The failure rule" below). Once a file has failed, the remaining ones are not
requested, so a failing start costs at most one file's three attempts: with a slow body about a
minute and a half, two minutes at the outside (3 times 30 to 40 seconds, plus 2 pauses of
2 seconds), before the container exits. The kubelet's restart back-off comes on top of that.
`SOUL.md` goes to
`/opt/data/SOUL.md`, the other three to `/opt/data/context/`. `SOUL.md` and `soul.md` are two
different files of the bundle by design: both names are served by the bundle, and they are
written to different directories (`/opt/data/SOUL.md` and `/opt/data/context/soul.md`). Stock
Hermes reads only `SOUL.md`; the three files under `context/` are there for whatever else reads
them.

**The failure rule.** All or nothing for the download: the four files are downloaded into memory
first and written only when all four succeeded, each through a temporary file beside its
destination and a rename, mode 0644, never through a symlink (a symlinked destination or
`context` is refused). `context/` is created with mode 0755. Last comes the marker
`context/.bundle-fetched`, holding two lines: a UTC timestamp, and `url-sha256: <hex>`, the
SHA-256 of the bundle URL as the script requests from it (surrounding whitespace and trailing
slashes removed). Only the digest is written, never the URL. A failed download (a missing or
empty variable, an identity token that cannot be read, a URL that is not `https://`, a failed
fetch) and a refused write replace no file. A `url` the script itself rejects is a failed fetch like
any other, decided by the marker below; it cannot occur through admission, which refuses such a
value first. A failed write can leave a mixed set: the four renames and the marker's are five
separate steps, so a write that fails midway (a full volume) leaves the files renamed so far beside
the older ones; the marker is renamed last, so it still describes the earlier fetch.

One failure is decided before the marker: **HTTP 403**. The bundle's server answers 403 when it
refuses the agent on purpose (the agent was switched off there), which is a refusal and not an
outage. The script stops at the first 403 without a further attempt, prints `context-bundle:
<file>: failed: HTTP 403 (attempt <n> of 3, not tried again)` (`<n>` is normally 1) and then
`context-bundle: refused by the server (HTTP 403); the agent is not started and the files on the
volume are left as they are`, and exits 1, even when the marker records the digest of the current
URL. The files and the marker are neither deleted nor changed. The kubelet restarts the init
container, which asks again, so the pod waits in `Init` and the agent starts once a fetch
succeeds. A pod that is already running is not affected until it restarts. Harness-proven on
2026-12-21, not run on a real cluster; on 2026-12-19, before this rule, a 403 seen live kept the
files and the agent started.

**The refusal is remembered for the life of the pod.** On a 403 the script also leaves an empty
file, `refused-by-server`, in the directory `HERMES_CONTEXT_BUNDLE_STATE_DIR` names, the volume
`context-state`. The file records neither the URL nor the answer. The kubelet restarts the init
container in the same pod, and while the file is there a try that fails for any other reason
exits 1 as well, before the marker is looked at. It prints `context-bundle: refused earlier in
this pod (HTTP 403) and this fetch failed; the agent is not started and the files on the volume
are left as they are`. So a non-403 failure in the same pod does not start the agent on the kept
files. A fetch that answers 200 for all four files removes the file, whatever becomes of the
write. If the file cannot be written, the script still exits 1 for that run and prints
`context-bundle: the refusal could not be recorded for later tries in this pod`; a later failure
then goes by the marker (not run). It has two limits:

- **It lasts only as long as the pod.** A new pod has an empty `context-state`. After a rollout,
  an eviction or a change of the pod template, a failure other than a 403 on the first try
  starts the agent on the kept files of the same URL again.
- **After a refusal, an outage keeps the agent down.** Once a 403 is remembered, a server that
  cannot be reached no longer lets the agent start on the kept files. The pod waits until a
  fetch succeeds or the pod is replaced.

Harness-proven on 2026-12-23 with the script on the host, for a 404 after the 403 and a
successful fetch after that; not run in a pod, and not with a 5xx, a timeout or an unreadable
token after the 403.

For every other failure (a 404, a 429, a 5xx, a timeout, a URL error, a body over 1 MiB), with
no refusal remembered in the pod, the marker decides, and nothing is deleted in any case:

- **A marker that records the digest of the current URL.** The script prints `context-bundle:
  fetch failed; the files already on the volume are kept` and exits 0, so the agent starts with
  the files a previous fetch from the same URL wrote.
- **No marker.** A first boot with nothing to keep: the script prints `context-bundle: first
  fetch failed and there is nothing to keep`, exits 1, and the kubelet restarts the init
  container until a fetch succeeds.
- **A marker that records another digest or none, or that cannot be read safely.** The files
  belong to another bundle URL: the script prints `context-bundle: fetch failed and the files on
  the volume are from another bundle URL; nothing is kept`, exits 1 and leaves the files where
  they are; the pod waits in `Init` until a fetch from the current URL succeeds. A marker
  written before the digest existed (a timestamp alone) counts as recording none.

The marker is read as carefully as the files are written: opened with `O_NOFOLLOW`, refused
unless it is a regular file (and when `context` is a symlink), and only its first 4096 bytes
are read. It guards against a stale bundle after a change of `url`, not against the agent: the
agent owns `context/` and the marker file (the script gives both to uid 10000), so it can
rewrite the marker.

**Where a start on kept files shows.** Only in the init container's log: `kubectl logs <pod> -c
context-bundle` in the target cluster shows the "kept" line above. The init container exited 0,
so the pod runs and the `Workload` still reports Ready; nothing on the plane says the fetch
failed (seen live on 2026-12-19, after a 404 and, before the 403 rule existed, after a 403).
A refusal with HTTP 403 shows differently: the init container exits 1, so the pod stays in `Init`
and its log shows the "refused by the server" line, or the "refused earlier in this pod" line
when a later try in the same pod failed for another reason. No condition on the `Workload`
reports any of these cases.

**When a change arrives.** The files are fetched at pod start only: a changed bundle reaches the
agent at the pod's next restart (`kubectl rollout restart` on the target cluster). A changed
`contextBundle.url` changes the Deployment's pod template, so the pod is replaced and the init
container fetches from the new URL (expected Deployment behaviour, not run). A new origin is also a
new audience, which the server there has to accept. If that first fetch fails, the marker records
the old URL's digest, so nothing is kept and the pod waits in `Init`.
The Deployment's strategy is `Recreate`, so the old pod is already gone and the agent is down
for as long as the pod waits. To recover from a `url` that cannot be fetched, set `url` back to
its previous value: the pod is replaced once more, the marker matches again, and the agent
starts on a fresh fetch or, if that fails too with anything but a 403, on the files kept (what
the marker rule and a Deployment are expected to do; this recovery was not run as a whole).

### Access through a sign-in proxy

`spec.access` is optional. With it, a browser reaches the Hermes Webapp at `https://<access.host>`
after an OpenID Connect sign-in. The sign-in is done by an off-the-shelf proxy
([oauth2-proxy](https://github.com/oauth2-proxy/oauth2-proxy), pinned to v7.15.6) that runs as a
second container in the agent's pod. The plane holds no authentication code of its own, and the
block names no identity provider: any standard issuer with a public client works. A hermes
`Workload` without the block renders exactly as before.

**What has been run.** The block was written on 2026-12-29 from a probe of the same day on a real
cluster ([2026-12-29 report](../../../docs/reports/2026-12-29.md)). The probe ran the proxy as a
pod of its own in front of the agent's Service, against a throwaway issuer, with `curl` from
inside the cluster. It showed the parts: Hermes admits a provisioned token that the proxy
presents (page, API, the WebSocket ticket and the upgrade), the proxy starts with an empty client
secret file, a complete sign-in with PKCE passes, and a visitor without the required claim gets
403 at the callback. The rendering described here has run on the harness only, where no Pod
runs; see "What is not proven" below.

**What is rendered.** Two more composed `Object`s (`status.objects` counts two more) and
additions to the Deployment and the Service:

| Where                         | What                                                                                                                                                                                                                 |
|-------------------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `Object` `<xr name>-accessconfig`   | `v1 ConfigMap <name>-access-proxy`: `oauth2-proxy.yaml`, the proxy's configuration, and `client-secret`, an empty key mounted as the client secret file of a public client. No secret.                          |
| `Object` `<xr name>-accessingress`  | `networking.k8s.io/v1 Ingress <name>-access`: `access.host`, path `/`, to the Service port `access`. Always with `spec.tls` for the host; `secretName` only with `access.tlsSecretName`.                        |
| Service `<name>`              | A second port, `access` 4180. Port `api` 8642 is unchanged. Port 9120 is not exposed.                                                                                                                                 |
| Deployment, pod template      | The annotation `checksum/access-config`, the SHA-256 of the proxy's configuration: the proxy reads it at start only, so a change has to replace the pod. No `dependsOn` on the ConfigMap Object: provider-kubernetes keeps its finalizer on a referenced Object after the reference is dropped, so removing `spec.access` from a live Workload left that Object in deletion (seen on the harness, 2026-12-29). |
| Deployment, init container `access-setup` | The agent's image with `/usr/bin/python3 -I -c <script>`, after `context-bundle` when both exist. Mounts the data volume only. Seeds `config.yaml` and sets the Webapp's three settings (below).          |
| Deployment, init container `access-secrets` | The agent's image with `/usr/bin/python3 -I -c <script>`, after `access-setup`. Mounts `access-token` and `access-cookie` only. Generates the two secrets (below).                                      |
| Deployment, container `hermes` | One more variable, `HERMES_DASHBOARD_SESSION_TOKEN=file:/var/lib/access/token/session-token` (a path, not the token), and the volume `access-token`, read-only, at `/var/lib/access/token`. Nothing else changes; port 9120 is not listed. |
| Deployment, container `access-proxy` | `access.proxyImage`, port `access` 4180, readiness and liveness probes on `/ping`, requests of 20m CPU and 64Mi memory under a 128Mi memory limit, `securityContext: {runAsNonRoot: true, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}, seccompProfile: {type: RuntimeDefault}}`. Mounts, all read-only: `access-config` at `/etc/access-proxy`, `access-token` at `/var/lib/access/token`, `access-cookie` at `/var/lib/access/cookie`. |
| Deployment, volumes           | `access-config` (the ConfigMap), `access-token` and `access-cookie` (each an `emptyDir` with `medium: Memory` and `sizeLimit: 1Mi`).                                                                                  |

The two `Object`s are named without a dash in the resource name (`accessconfig`,
`accessingress`), so they cannot collide on the plane with an `Object` of another `Workload` in
the same namespace. Inside the target cluster one overlap remains: a `Workload` named
`<name>-access` with the same target namespace renders its own Ingress `<name>-access` (and one
named `<name>-access-proxy` could bring a ConfigMap of that name), which is one more reason for
one `Workload` per `targetNamespace` (see [Tenancy and ordering](#tenancy-and-ordering)).

`status.access.url` is `https://<access.host>` and the `AccessConfigured` condition is `True`
with reason `Rendered`. Both say what was rendered. The plane cannot see whether the issuer
answers, whether the client is registered or whether a sign-in works. `spec.publish` still
publishes the agent's API endpoint only (`https://<hermes.host>`), never this address.

**The path of a request.** Ingress `<name>-access` -> Service port 4180 -> `access-proxy` ->
`127.0.0.1:9120`, the Webapp. A visitor without a session is sent to the issuer
(`--skip-provider-button`), comes back to `https://<host>/oauth2/callback`, and gets the proxy's
session cookie (named `__Host-oauth2_proxy`, `Secure`, `SameSite=Lax`, at most
`session.maxLifetime` old). The proxy adds `Authorization:
Bearer <token>` to every request it passes on, and Hermes admits that token as its "deployment
session token". Hermes never sees the visitor's identity: for Hermes every admitted request is
the same deployment.

**The proxy's configuration**, as the probe used it, with the differences named:

- Arguments: `--alpha-config=/etc/access-proxy/oauth2-proxy.yaml`, `--email-domain=*`,
  `--redirect-url=https://<host>/oauth2/callback`, `--skip-provider-button=true`,
  `--cookie-secure=true`, `--cookie-samesite=lax`, `--cookie-name=__Host-oauth2_proxy`,
  `--cookie-refresh=<session.refreshInterval>`, `--cookie-expire=<session.maxLifetime>`,
  `--cookie-secret-file=/var/lib/access/cookie/cookie-secret`, and one `--skip-auth-route=<regex>`
  per entry of `publicPaths`, in that order.
- `oauth2-proxy.yaml`: the server on `0.0.0.0:4180`; one upstream, `/` to
  `http://127.0.0.1:9120`; `injectRequestHeaders` with `Authorization` read from the file
  `/var/lib/access/token/bearer`; one provider of type `oidc` with `clientID`, `clientSecretFile`
  (the empty file), `code_challenge_method: S256`, `scope` (the scopes joined by spaces) and
  `oidcConfig` with `issuerURL`, `userIDClaim: sub`, `emailClaim: sub`,
  `insecureAllowUnverifiedEmail: true` and `audienceClaims: [aud]`. With a required claim, its
  name is `oidcConfig.groupsClaim` and its value the one entry of `allowedGroups`; with
  `allowAnyAccount: true` neither key is written.
- **Different from the probe, and not proven:** `emailClaim: sub` with
  `insecureAllowUnverifiedEmail: true`. The probe asked the issuer for the email scope. Here the
  subject stands in for the address, so that an issuer needs no email claim at all. The two
  cookie flags `--cookie-samesite=lax` and `--cookie-name=__Host-oauth2_proxy` were not part of
  the probe either.

**Who is let in.** It has to be said in the block. Either `oidc.requiredClaims` holds one entry,
and only an account whose ID token carries that claim is admitted, or `oidc.allowAnyAccount` is
`true`, and every account the issuer admits for this client reaches the agent. A block with
neither is refused, and so is one with both (two CEL rules on `oidc`; the template repeats both
with a `fail`), so an agent is never open to every account of the issuer by omission.

**Public paths.** Every entry of `publicPaths` is one exact path and becomes the regex
`^<entry>$` with its dots escaped (`/healthz` gives `^/healthz$`, `/v1.0/ping` gives
`^/v1\.0/ping$`). There is no prefix form: an entry that ends with `/` is refused, and so are
`/api`, every path under `/api/` and every path under `/oauth2/` (CEL rules, repeated by the
template). Anyone on the internet reaches a public path, and a request to one reaches Hermes with
the deployment's token, as if it were signed in. So list only paths that are safe to expose to
anyone. The paths Hermes itself serves without a sign-in (`/api/health`, `/api/status` and
others, read in the image on 2026-12-29) are under `/api/`, so they cannot be made public here
and stay behind the proxy's sign-in.

**The two init containers.** The set-up runs before the agent in two init containers, after
`context-bundle` when that exists: `access-setup`, then `access-secrets`. They are two because of
what the first one runs. Hermes's own command may load code from the data volume, which the agent
can write, so that volume is treated as hostile. The container that runs Hermes's command never
has the secrets mounted: `access-setup` mounts the data volume and nothing else. The secrets are
written by a later container, `access-secrets`, which the kubelet starts only after
`access-setup` has exited 0, that is after every process of the first has ended; it mounts the
two secret volumes and nothing else, runs no other program and reads nothing from the data
volume. The second half of this, the order and the end of the first container's processes, is
how init containers work and has not been run for this pod.

**The init container `access-setup`.** It runs as root with `ALL` capabilities
dropped but four (`CHOWN`, `DAC_OVERRIDE`, `SETUID`, `SETGID`, all allowed by Pod Security
`baseline`), `allowPrivilegeEscalation: false` and the `RuntimeDefault` seccomp profile. Its
variables are `HERMES_HOME=/opt/data`, `HERMES_ACCESS_PUBLIC_URL=https://<access.host>`,
`HERMES_ACCESS_IMAGE=<the agent's image>`, `HERMES_ACCESS_HERMES_BIN=/opt/hermes/bin/hermes` and
`HERMES_ACCESS_CONFIG_EXAMPLE=/opt/hermes/cli-config.yaml.example`; it has no `envFrom`, so these
five are its whole environment and nothing of the tenant's Secret reaches it. The last two name
the two files of the image the script uses. They are fixed text in the Composition (no field of
the `Workload` reaches them), and the script has no default for them: it fails when one is unset
(`<variable> is missing or empty`) or does not start with `/` (`<variable> is not an absolute
path`), as the `context-bundle` script does for its own variables. They are variables only so
that the harness, which has no kubelet, can run the script on a host with stand-ins. Its one
mount is the data volume at `/opt/data`. Its limits are the agent's (`resources.cpuLimit` or
`resources.cpu`, and `resources.memory`), because the calls below load the whole agent; its
requests are 50m CPU and 64Mi memory, so a CPU limit (`cpuLimit`, or `cpu` when unset) below 50m,
or a `memory` below 64Mi, makes the pod invalid. In order:

1. **The volume's top directory.** On a fresh volume it is root-owned, and Hermes, as uid 10000,
   could not write its configuration into it. The script gives that one directory, not its
   content, to 10000:10000, as the image's start-up does at the first boot.
2. **`config.yaml`.** When `/opt/data/config.yaml` is missing it is copied from the image's
   `/opt/hermes/cli-config.yaml.example`, the file `HERMES_ACCESS_CONFIG_EXAMPLE` names (mode
   0644, owner 10000:10000), as the image's start-up
   would do. A symlink or anything but a regular file in its place is refused.
3. **The Webapp's settings.** Hermes v0.23.4 has no environment variable for them, so the script
   runs `/opt/hermes/bin/hermes config set` (the program `HERMES_ACCESS_HERMES_BIN` names) three
   times as uid and gid 10000, with `HERMES_HOME`
   and `HOME` on the volume: `webapp.enabled true`, `webapp.host 127.0.0.1` and
   `webapp.public_url https://<access.host>`. A call took about a minute at 250m CPU when it was
   tried by hand. So the script records a SHA-256 in `/opt/data/.access-config` (one line,
   `settings-sha256: <hex>`) and skips the calls when the marker matches and `config.yaml` was
   already there. The digest is of the agent's image and the three wanted values, as the text
   `image=<image>`, `webapp.enabled=true`, `webapp.host=127.0.0.1` and
   `webapp.public_url=https://<access.host>`, each line ended by a newline. So a change of
   `spec.hermes.image` or of `access.host` sets the three again. The marker is removed before the
   calls and written after the third. Each call is cut off after 300 seconds, so a start that
   sets everything ends within 15 minutes. The marker spares time and guards nothing: the agent
   owns the volume and can rewrite the marker and `config.yaml` (see
   [Known limits](#known-limits)).

Any failure prints one line, `access-setup: failed: <reason>`, and exits 1, so `access-secrets`
does not run and the agent does not start; the kubelet restarts the init container. An image set
through `spec.hermes.image` must have `/usr/bin/python3` (3.9 or later), `/opt/hermes/bin/hermes`
and the example file, and start as root.

**The init container `access-secrets`.** The agent's image again, with
`/usr/bin/python3 -I -c <script>` and the standard library only. Its variables are
`HERMES_ACCESS_TOKEN_DIR=/var/lib/access/token` and
`HERMES_ACCESS_COOKIE_DIR=/var/lib/access/cookie`, with no `envFrom`; its mounts are
`access-token` and `access-cookie` at those two paths, and nothing else. It writes a session
token (`secrets.token_urlsafe`, 48 random bytes) as `/var/lib/access/token/session-token` and,
with `Bearer ` before it and no newline, as `/var/lib/access/token/bearer`, and a cookie secret
of exactly 32 characters as `/var/lib/access/cookie/cookie-secret`. All three have mode 0444. It
runs as root (`runAsUser: 0`, `runAsGroup: 0`) with `ALL` capabilities dropped and none added,
`allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` and the `RuntimeDefault`
seccomp profile. Root, because the top directory of an `emptyDir` is root's and the pod has no
`fsGroup` (setting one would change the `hermes` container); no capability, because the owner of
a directory needs none to write into it. Requests are 20m CPU and 32Mi memory under limits of
250m and 64Mi, fixed. On success it prints `access-secrets: wrote a new session token and a new
cookie secret for this start of the pod`; any failure prints one line, `access-secrets: failed:
<reason>`, and exits 1, so the agent does not start. The script logs neither secret. This
container has not been run in a pod.

**The trust boundaries.**

- **The plane stores neither secret.** The session token and the cookie secret are generated in
  the pod at every start, in memory-backed volumes of the pod. They are in no `Workload`, no
  composed `Object`, no Secret and no status field, on the plane or in the target cluster's API.
  The ConfigMap holds the issuer, the client id and the claim, which the `Workload` shows as well.
- **A pod restart signs everyone out.** A new pod has a new cookie secret, so every session
  cookie is void, and a new token. This follows from not storing them.
- **The agent can read its own token.** The `hermes` container mounts `access-token`, because
  Hermes has to read the token; so does any code the agent runs. With it, a caller inside the pod
  is admitted by the Webapp, which the agent could reach without it too. The agent cannot read the
  cookie secret: `access-cookie` is mounted in `access-secrets`, which writes it, and in
  `access-proxy`, and nowhere else, so the agent cannot forge a session cookie for the proxy.
- **The container that runs Hermes's command never has the secrets mounted.** `access-setup`
  runs `hermes config set`, a program that may load code from the data volume, and the agent can
  write that volume. It mounts the data volume only. The secrets are written by a later
  container, `access-secrets`, after every process of the first has ended, and that container
  neither mounts the data volume nor starts another program. What remains is the image:
  `access-secrets` runs `spec.hermes.image`, so whoever chooses the image chooses what runs
  there.
- **Nothing else in the cluster reaches the Webapp.** Hermes listens on `127.0.0.1:9120`, so a pod
  that reaches the agent's pod IP on 9120 gets no answer. What the cluster can reach is the proxy
  on 4180, which demands the sign-in, and the agent's API on 8642 with its own bearer key, as
  before. This rests on the agent keeping `webapp.host` on loopback: the agent owns `config.yaml`,
  and one that set another host would be reachable on the pod IP, still only with the token.
- **File modes are 0444.** The token's readers are two different users (uid 10000 and the proxy
  image's own non-root user, whose id the Composition does not know). What bounds them is the
  mount: `access-token` is in `hermes` and `access-proxy`, `access-cookie` in `access-proxy` alone,
  both read-only there, and only `access-secrets` can write them.
- **Whoever administers the target cluster, or can exec into the pod, can read both.**
- **The claim is the Workload author's.** The plane does not interpret it. With
  `allowAnyAccount: true` in its place, every account the issuer admits for that client reaches
  the agent; that has to be written out, and a block that says neither is refused.

**What is not proven.**

- **Any run of this rendering on a real cluster**: the containers in one pod, the two init
  scripts under a kubelet (the first as root with Hermes's own command, the second as root
  without a capability on a read-only root filesystem; on the harness both ran on the host,
  not as root, the first with a stand-in for that command), the proxy under this security context with a
  read-only root filesystem, and the two Ingresses side by side. The harness, which runs no Pod,
  proves the CEL rules, the template's refusal of a claim name, the rendered objects and the
  status; see `hack/fixtures/workload/README.md`, "The sign-in proxy".
- **The probe's agent also had Hermes's password sign-in configured.** That the Webapp starts
  with only the deployment token (the public address set, no other sign-in provider) is read in
  the pinned Hermes v0.23.4 source, where the session-token provider registers whenever
  `HERMES_DASHBOARD_SESSION_TOKEN` is set. It has not been run.
- **The `file:` form of `HERMES_DASHBOARD_SESSION_TOKEN`** is likewise read in that source, not
  run.
- **`emailClaim: sub`** with `insecureAllowUnverifiedEmail: true` (above).
- **`--cookie-samesite=lax` and `--cookie-name=__Host-oauth2_proxy`.** Neither flag was part of
  the probe.
- **A refresh, and a refused refresh.** The probe's issuer stopped answering at every refresh
  request, so that a refused refresh ends the session is not proven. Until a probe shows
  otherwise, a withdrawn right may last as long as the ID token is valid, bounded by
  `maxLifetime`.
- **Whether a refused refresh closes an open WebSocket.**
- **A real browser**, cookies over HTTPS, and anything through a CDN.
- **The ingress controller.** No annotation is set on the Ingress. What ingress-nginx needs for
  long WebSocket connections or for the proxy's large cookies was not tried.
- **A request whose path is not in its plain form against `publicPaths`** (`..`, a doubled `/`,
  percent-encoding). Whether the proxy matches the path before or after it is normalised was not
  checked. An entry itself cannot contain `..` or `//` (a CEL rule), so the open question is the
  request's path, not the entry.
- **The two CEL rules on `session`** rest on CEL's `duration()` taking every string the fields'
  pattern admits. That is read from Go's duration syntax, which `duration()` uses; the harness is
  what shows it.

#### Known limits

- **One required claim**, matched as a string or as a member of an array of strings. No second
  claim, no pattern, no nested claim (no dot in the name).
- **No confidential client.** The client is a public one with PKCE; there is no `clientSecretRef`
  yet. The empty client secret file is a workaround that the proxy's maintainers do not support,
  and static header injection is an alpha setting of the proxy whose format may change. So the
  proxy's image is pinned, in the Composition, and the sign-in probe has to be run again before
  any version change: a break there stops every visitor. A bump of that pin reaches every
  `Workload` that does not set `proxyImage` and replaces its pod.
- **`hermes` only.** A CEL rule refuses the block with another preset, and `port` is fixed at
  9120.
- **Public paths are exact.** No prefix, no wildcard, no method, no regex of the user's, and
  nothing under `/api/`.
- **`refreshInterval` is not how soon a withdrawn right ends.** See "A refresh, and a refused
  refresh" above: until that is probed, count on `maxLifetime`.
- **The durations are compared at admission only.** Two CEL rules refuse a `refreshInterval` that
  is zero or not shorter than `maxLifetime`; the template does not repeat them. With the rules
  absent the proxy would refuse to start, and the pod would crash-loop.
- **The issuer has to answer when the pod starts.** The proxy fetches the discovery document at
  start and exits without it, which keeps the pod, and so the `Workload`, from becoming Ready (the
  agent's API included, since readiness is the pod's). While it runs, a request whose session is
  due for a refresh waits for the issuer (seen on the probe: about 20 seconds, then the sign-in
  redirect).
- **The rollback is to remove `spec.access`.** When the proxy keeps the pod not Ready (an issuer
  that does not answer, a proxy that does not start, an init container that keeps failing),
  removing the block renders the pod without the proxy and the two init containers, and the
  agent's API comes back at the next start (expected Deployment behaviour, not run).
- **A change of `access.host` or of `spec.hermes.image` costs three slow calls** at the next
  start, since the public address and the image are part of what the marker records.
- **A `webapp.*` setting the agent changes later is not set again while the marker matches.** The
  three settings are asserted when the marker is missing or records another digest, not at every
  start. The agent owns `config.yaml` and the marker, so it can change a setting and keep the
  marker; the next start then skips the calls.
- **Removing `spec.access` does not undo the settings on the volume.** `webapp.enabled` and the
  other two stay in `config.yaml`; without the token variable Hermes keeps the Webapp off
  (expected from the probe, not run).

The block on the Workload, on top of the `hermes` example under [Trying it](#trying-it):

```yaml
spec:
  preset: hermes
  hermes:
    secretRef: {name: hermes-dev-env}
  access:
    host: agent.example.com
    tlsSecretName: agent-example-tls      # unset: the ingress controller's default certificate
    oidc:
      issuer: https://id.example.com
      clientId: agent-dev
      scopes: [openid, offline_access]    # what yields a refresh token depends on the issuer
      requiredClaims:
        agent: agent-dev                  # one entry; the name and its meaning are the issuer's
      # or, in place of requiredClaims, allowAnyAccount: true (every account of the issuer)
    # port, proxyImage, ingressClassName, session and publicPaths take their defaults
    # (9120, the pinned proxy, nginx, refreshInterval 2m, maxLifetime 12h, no public path)
```

### What the live run showed

What the live run of 2026-12-05 (a DOKS cluster with one `s-1vcpu-2gb` node) means for a user of
the hermes preset, in short. The guidance is on the
[Workload page](../../../docs/platform/workload.md); the measurements are in the report of
[2026-12-05](../../../docs/reports/2026-12-05.md).

- **The default resources do not fit `s-1vcpu-2gb`.** `cpu: "2"`, `memory: 4Gi` cannot schedule on
  one such node; the proof set `resources: {cpu: 250m, memory: 512Mi}`.
- **A trailing newline in the env Secret breaks authentication.** `--from-file` keeps the file's
  trailing newline, and with one in `API_SERVER_KEY` every authenticated request got 401.
- **A changed Secret arrives late and does not restart the pod.** It reaches the target cluster on
  provider-kubernetes's next poll (minutes, not seconds), and the pod needs a `kubectl rollout
  restart` on the target cluster.
- **Deleting a `Workload` returns before its objects are gone.** Wait for the composed objects
  before deleting the `KubernetesCluster`; see [Tenancy and ordering](#tenancy-and-ordering).
- **Security note: Hermes warns about its own exposure at start.** It logs "API server is
  network-accessible (0.0.0.0) AND the terminal backend is 'local' (unsandboxed)". The preset sets
  `API_SERVER_HOST=0.0.0.0` (see "Hermes facts" above). The warning is recorded here and not
  acted on.

### The openclaw preset

[OpenClaw](https://github.com/openclaw/openclaw) is a self-hosted AI agent gateway. The
preset was added on 2026-12-05. It follows the Kubernetes manifests OpenClaw publishes. It is
proven on the harness and was run once on a DOKS cluster on 2026-12-05; what that run proved and
what it did not is in [What is proven and what is not](#what-is-proven-and-what-is-not).

**Where the facts come from.** Two sources. The first is OpenClaw's own pages
(docs.openclaw.ai/install/kubernetes and /install/docker, read on 2026-12-05): the state
directory needs local or block storage (not NFS); the reseed is to delete `openclaw.json` on the
volume and restart the pod; `"lan"` is the bind the Docker flow sets; images from 2026.8.1 have
`/startupz`; the Control UI asks for the gateway token. The second is the live run of
2026-12-05. Where this section says "seen on the live run", the Gateway did it on that cluster;
everything else about OpenClaw's behaviour is from the pages and was not observed. The registry
facts were checked by the session on 2026-12-05 against ghcr.io, Docker Hub
and the GitHub API: the `2026.11.10-slim` manifest is present on ghcr.io and `busybox:1.38` on
Docker Hub, 2026.11.10 was released on 2026-11-25, and the latest published high-severity
advisory is fixed in 2026.11.4. Tags are mutable: a pin by tag is not immutability, and pinning
both images by digest is a follow-up.

**What is OpenClaw's and what is ours.** The pod spec is OpenClaw's: one pod, strategy `Recreate`,
the init container's script, the pod's and the `gateway` container's security contexts, the four
environment variables, the three probes, the three volumes and the init container's resources.
The Composition differs from OpenClaw's manifest in these points, and in no other that is known:

- **Bind.** `openclaw.json` binds `"lan"`, not `"loopback"`. OpenClaw's manifest binds loopback
  because it expects a port-forward. A Service or an Ingress cannot reach a loopback bind.
- **Allowed origin.** With `host`, `openclaw.json` gets `gateway.controlUi.allowedOrigins` with
  one entry, the endpoint `https://<host>`. OpenClaw's Docker flow sets this list to the origins
  the Control UI is opened from. Without `host` the list is not written.
- **Trusted proxies.** With `host`, `openclaw.json` gets `gateway.trustedProxies` from
  `spec.openclaw.trustedProxies`, and a CEL rule requires the field with `host`. OpenClaw's
  manifest has no such list because it has no Ingress. Requests through an ingress controller
  carry forwarded-client headers, and the Gateway refuses them from a proxy it does not trust.
  Seen on the live run without the list: `/healthz` answered 200, but `/readyz`, `/` and the
  WebSocket upgrade answered 403 `Proxy client attribution is required. Configure
  gateway.trustedProxies narrowly ...`. Each value is shaped like an IPv4 or IPv6 address or CIDR
  range. The pattern is a shape check, not an address check: `999.1.1.1` passes, and an
  IPv4-mapped IPv6 address is refused. Catch-all ranges are refused: an IPv4 prefix shorter than
  /8 and an IPv6 prefix shorter than /16, so `0.0.0.0/0` and `::/0`. Keep the list narrow. A pod
  in a trusted range can forge the client address the Gateway sees. That touches rate limits,
  audit logs and any exception the Gateway makes for local clients. Whether OpenClaw relaxes
  token or pairing checks for clients it treats as local was not checked. Such a pod can also
  reach the Service on port 18789 directly. The gateway token is then the only gate. A
  NetworkPolicy that admits only the ingress controller is recommended; the Composition does not
  render one. List a range that stays valid when the ingress controller's pods are replaced (its
  node pool or pod subnet), not a single pod address, which changes on a restart. The list is
  fixed at creation: a stale list is repaired only by recreating the `Workload`, which deletes
  the volume claim. The run used the cluster's pod range (`10.150.0.0/16`, the DOKS cluster
  subnet). That works, and it trusts every pod in that cluster; a range that holds only the
  ingress controller is better where the cluster has one. The template repeats the rule with a
  `fail`. Without `host` the list is allowed, ignored and not written.
- **State directory.** The Gateway gets a child directory of the state volume, not its root. The
  init container mounts the volume at `/state-volume`, creates `/state-volume/home` with mode
  0700, owned by UID 1000, and seeds the two files there. The `gateway` container mounts the
  volume at `/home/node/.openclaw` with `subPath: home`. OpenClaw's manifest mounts the volume
  root in both containers. With `fsGroup`, the root of a block volume is owned by root and
  group-writable, and the Gateway refuses to start under it. Seen on the live run with the volume
  root: `No safe OpenClaw temp root is available ... Temp workspace ancestor
  "/home/node/.openclaw" is group/world writable without sticky protection`, and the pod went
  into CrashLoopBackOff. With the child directory it is `drwx------ node node` and the pod
  started with 0 restarts. A `Workload` created before this fix keeps its files at the volume
  root, which the Gateway no longer reads. No migration is provided, because no such `Workload`
  exists outside the harness and the proof of 2026-12-05. Recreate it.
- **Credentials.** The gateway token and the provider keys come from the copied env Secret with
  `envFrom`. OpenClaw's manifest names five keys one by one with `secretKeyRef`, and its token
  reference is not optional, so there a missing token keeps the pod from starting. Here a Secret
  without `OPENCLAW_GATEWAY_TOKEN` starts the pod and fails only at runtime, and every key of the
  Secret becomes an environment variable of the `gateway` container. That holds for any image:
  one set in `spec.openclaw.image` receives every key of the Secret as environment variables.
- **Image.** It comes from `spec.openclaw.image`, whose default is a newer pin than the tag in
  OpenClaw's manifest (see "The image pin" below).
- **Resources.** A field set in `spec.openclaw.resources` becomes both request and limit of the
  `gateway` container; an unset field gives OpenClaw's own split (see "Resources" below).
- **Names and labels.** The objects are named from the `Workload`: Deployment, Service and Ingress
  `<name>`, PersistentVolumeClaim `<name>-data`, ConfigMap `<name>-config`, Secret `<name>-env`.
  The labels are `app.kubernetes.io/name: openclaw` and `app.kubernetes.io/instance: <name>`.
- **Volume.** The size and the StorageClass of the state volume are fields (`volumeSize`,
  `storageClassName`).
- **Init container.** Its security context is hardened beyond OpenClaw's (see
  [The openclaw container's security context](#the-openclaw-containers-security-context)).
- **Ingress.** OpenClaw's manifest has none. With `host` the Composition renders one, with two
  nginx timeout annotations taken from a third-party guide and unverified (see "The Ingress
  timeouts" below).
- **TLS is required with `host`.** A CEL rule refuses `host` without `tlsSecretName`: the Control
  UI is opened on the endpoint and asks for the gateway token, so over plain HTTP both would
  travel in clear. The template repeats the refusal with a `fail`. The endpoint is therefore
  `https://<host>` or the in-cluster `http://<name>.<targetNamespace>.svc:18789`, never
  `http://<host>`. `tlsSecretName` without `host` is allowed and ignored.
- **`host` and `trustedProxies` are immutable.** Two CEL transition rules refuse setting,
  changing or removing either on an existing `Workload` (see "The config is seeded once" below).

**The Secret keys.** The Secret that `secretRef` names needs `OPENCLAW_GATEWAY_TOKEN` for the
Gateway to accept clients (`openclaw.json` sets `gateway.auth.mode: "token"`), and it should hold
at least one provider key: `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY` or
`OPENROUTER_API_KEY`. Nothing enforces either: the CRD cannot see which keys the Secret holds, so
neither the token nor a provider key is checked at admission, and the pod starts without them.
The copy works as for hermes (see "The Hermes Secret" above), with the same finalizer on the
source Secret and the same late arrival of a changed key. How to create the Secret, from files
and without a trailing newline, is on the
[Workload page](../../../docs/platform/workload.md#openclaw).

**The config is seeded once, so `host` and `trustedProxies` are fixed at creation.** The init
container copies `openclaw.json` and `AGENTS.md` from the ConfigMap to the state volume only when
the file is missing there. After the first boot the copy on the volume is the one OpenClaw reads
and edits, and a change of the ConfigMap neither reaches it nor restarts the pod. The allowed
origin and the trusted proxies are the only values in `openclaw.json` that come from the spec. A
later `host` would move the Ingress and `status.endpoint` while the Gateway still allowed the old
origin, and a later proxy list would never reach the Gateway. The contract is therefore that both
are set at creation or never: the two transition rules on `spec.openclaw` refuse an update that
sets, changes or removes either (the messages are with the rules under
[API contract](#api-contract)). "Fixed at creation" holds while the preset stays `openclaw`.
Switching the preset away and back is a recreate of the workload's objects, including the volume
claim, and is not guarded. After such a switch, `status.endpoint` and the Ingress follow the new
spec, while a surviving volume would keep the old allowed origin and proxy list (not run).
Recreating the `Workload` deletes the PersistentVolumeClaim with it.
On the live run, with the `do-block-storage` class, deleting the `Workload` removed the volume
from the cluster (DigitalOcean's side was not read); another StorageClass's reclaim policy may
keep it (not run). `tlsSecretName`
can change while `host` is set (the
origin stays `https://<host>`) but cannot be removed. As background: OpenClaw's own reseed is to
delete `openclaw.json` on the volume and restart the pod, which drops what OpenClaw wrote to the
file since; it is what a changed seed in a later version of this Composition would need.

**The image pin.** The default is `ghcr.io/openclaw/openclaw:2026.11.10-slim`. It is written
once, as the XRD's default of `spec.openclaw.image`. The field has `minLength: 1`, so an explicit
empty string is refused at admission; the Composition's `fail` naming `spec.openclaw.image` is a
backstop only. OpenClaw's own manifest pins the
older `2026.7.1-2-slim`. The preset does not follow it, because advisories were fixed after that
tag. The init image is `busybox:1.38`, as in OpenClaw's manifest; it is not a field of the API.
The probes use `/readyz` and `/healthz` as OpenClaw's manifest does. The JSON answer of
`/startupz` was not checked, so the preset does not use it.

**The Ingress timeouts.** The Gateway speaks WebSocket. The Ingress carries
`nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"` and
`nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"`. The need comes from a third-party guide
and is unverified: on the live run a WebSocket upgrade through ingress-nginx returned 101 with
the annotations in place, and nothing was tried without them or over a long connection. The
upgrade returned 101 with and without a bearer header, so it says nothing about the token. An
ingress controller of another class ignores both annotations.

**Resources.** Unset, the `gateway` container requests 250m CPU and 512Mi memory under a limit of
1 CPU and 2Gi memory, OpenClaw's values. The init container keeps OpenClaw's 50m and 32Mi under
100m and 64Mi. A value set in `resources` is both request and limit. `hermes` does the same for
memory only: its CPU limit can be set apart from the request, with `resources.cpuLimit`.

**Sizing.** The pod needs a node with at least about 3 GiB of memory allocatable. The 2 GB
DigitalOcean size is too small. Seen on the live run:

- On one `s-1vcpu-2gb` node (about 1.5 GiB allocatable) the Gateway pod was evicted while
  starting. The node ran low on memory with the `gateway` container at about 1.0 GiB, against
  its 512Mi request.
- On one `s-2vcpu-4gb` node (about 2.9 GiB allocatable) it runs. Idle, its resident memory was
  about 1.2 GiB, and the Gateway logged a memory-pressure warning against the 2Gi limit (1.67 GiB
  used of 2 GiB).

The defaults are unchanged: request 512Mi and limit 2Gi, as OpenClaw's manifest has them. The
request is well under what the Gateway used, so the scheduler is expected to accept a node that
cannot hold the pod. That is expected behaviour, not something the run showed: only the eviction
above was observed. Raising the default memory request to 1Gi (limit kept at 2Gi) is recommended
by the review of PR #30 and left to the user.

**Publishing.** `spec.publish` is not allowed with `openclaw`. The CEL rule admits it only with
`spec.hermes`, and the Composition refuses any other preset as well.

### The openclaw container's security context

Both containers run as uid and gid 1000, not root, and both set `runAsNonRoot: true`,
`allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` and drop `ALL` capabilities.
Neither adds one back, unlike hermes. The pod sets `fsGroup: 1000` with `fsGroupChangePolicy:
OnRootMismatch`, the `RuntimeDefault` seccomp profile and `automountServiceAccountToken: false`.

For the `gateway` container and the pod this is OpenClaw's manifest. For the init container it
goes beyond it: OpenClaw's sets only `runAsUser` and `runAsGroup` there, and the Composition adds
the other four fields. The init script writes to the state volume and to the `emptyDir` and
nowhere else, so it needs neither a writable root filesystem nor a capability. On the live run
of 2026-12-05 the init container (`busybox:1.38`) completed under this security context.

Nothing here needs more than the Pod Security `baseline` profile: no privileged container, no
host namespace, no `hostPath`, no `hostPort`, no added capability. So the namespace's `enforce:
baseline` label admits the pod. On the live run the pod started in the namespace the Composition
had created with that label.

The root filesystem is read-only, so the manifest gives the Gateway two writable places: the
`home` directory of the state volume at `/home/node/.openclaw` (`XDG_CACHE_HOME` points into it)
and `/tmp`. On the live run the Gateway started and served with these two; whether it writes
anywhere else in longer use has not been observed. `/tmp` is the `gateway-tmp` directory of an
`emptyDir`, which the init container creates with mode 1777. An image set through
`spec.openclaw.image` gets the same security context, so it has to work as uid 1000 on a
read-only root filesystem.

## Publishing the endpoint to Railway

With `spec.publish.railway`, the Composition writes the endpoint to an existing Railway service as
a [Railway `Variable`](../../../package/crds/railway.m.crossplane.io_variables.yaml)
(`railway.m.crossplane.io/v1alpha1`), so the application that calls the agent learns the endpoint
from its own Railway variables instead of from a human copying it. It is optional.

**The contract.** The Workload names a target and, optionally, a variable; it carries no Railway
ID. `targetRef.name` names a [`RailwayPublishTarget`](../railwaypublishtarget/README.md), a
cluster-scoped object the operator of the plane owns. The target holds the service and environment
IDs and two lists: the variable names that may be written there and the namespaces whose Workloads
may write them. The template asks Crossplane for the target with an `ExtraResources` document
(function-go-templating v0.13.3 README, "ExtraResources"); Crossplane fetches it and runs the
template again with it. The `ExtraResources` document and the `.extraResources` key are the
Crossplane v1 names of what v2 calls required resources; they work on the pinned v0.13.3, and the
next bump of the function should move to the newer form. Crossplane core reads the target with the
plane's admin identity here; an in-cluster install with the RBAC manager would need a ClusterRole
aggregated to Crossplane for the target kind. The variable is written only when all of this holds:

1. the workload is a `hermes` workload with an `https://` endpoint (already guaranteed by the CEL
   rule that allows publish only with `hermes.host` and `hermes.tlsSecretName`; an `openclaw`
   workload is not published, whatever its endpoint);
2. the target exists;
3. the Workload's namespace is in the target's `spec.allowedNamespaces` (absent or empty means
   nobody);
4. the variable name (`variableName`, or the default `<METADATA_NAME>_ENDPOINT`) is in the target's
   `spec.variableNames`;
5. the composed Ingress Object (`ingress`) reports `Ready=True`.

The published value is the endpoint computed from the spec in the same pass, `https://<host>`. It
is not read back from `status.endpoint`, so nobody who can patch the Workload's status can change
what is published, and `spec.hermes.host` is restricted to a DNS name at admission.

When all checks pass, two composed resources are rendered. Both are named from the target and the
variable, not from the Workload: `railway-publish-<suffix>`. `<suffix>` is
`<readable>-<hash>`: `<readable>` is `<targetRef.name>-<variable name, lower-cased, with
underscores replaced by dashes>`, cut to 228 characters with any trailing `-` or `.` trimmed, so
the longest name stays within 253 characters; `<hash>` is the first 8 hex characters of the sha256
of `<targetRef.name>/<VARIABLE_NAME>` (the variable name as written, upper-case). For example
`website-hermes-dev-endpoint-<hash>`. The hash is what makes the name unambiguous: target `a` with
`B_C_URL` and target `a-b` with `C_URL` read the same and hash differently.

| Composition resource name   | Kind        | What it is                                                                                                                                                                                                                       |
|-----------------------------|-------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `publish-secret-<suffix>`   | `v1 Secret` | `railway-publish-<suffix>` in the XR's namespace, `type: Opaque`, `data.value: <endpoint, base64-encoded by the template>`. `data` on every path, so the Secret has the same shape freshly published and frozen.                 |
| `publish-variable-<suffix>` | `Variable`  | `railway-publish-<suffix>` (`railway.m.crossplane.io/v1alpha1`) in the XR's namespace, `forProvider` with `name` (the variable name), `serviceId` and `environmentId` from the target, and `valueSecretRef: {name: railway-publish-<suffix>, key: value}`. |

### Verdicts

Every outcome is one line in `status.publish`, and the message of the `Published` condition
(`True` with reason `Published`, otherwise `False`):

| `status.publish`                                              | Condition reason | Meaning                                                                                                   |
|---------------------------------------------------------------|------------------|-----------------------------------------------------------------------------------------------------------|
| `published`                                                   | `Published`      | All checks passed; the Secret and the `Variable` are rendered from the spec and the target.              |
| `pending: target not fetched yet`                             | `Pending`        | The template ran before Crossplane fetched the target. Transient inside one reconcile.                   |
| `pending: ingress not ready`                                  | `Pending`        | The grant is fine, the Ingress Object is not `Ready=True` yet.                                            |
| `refused: no RailwayPublishTarget named <ref>`                | `Refused`        | `targetRef.name` names nothing.                                                                           |
| `refused: namespace <ns> may not use target <ref>`            | `Refused`        | The Workload's namespace is not in the target's `allowedNamespaces`.                                      |
| `refused: variable <VAR> is not permitted on target <ref>`    | `Refused`        | The variable name is not in the target's `variableNames`.                                                 |
| `refused: only the https endpoint of a hermes workload is published` | `Refused`  | The second guarantee behind the CEL rule; not reachable through an admitted Workload.                     |
| any `refused` line followed by `; existing variable retained, no further updates` | `Retained` | The grant was revoked but the `Variable` was published earlier: it is kept as it is (see the freeze below). |
| any `pending` line followed by `; existing variable retained, no further updates` | `Pending`  | Nothing was revoked: the target is not fetched yet or the Ingress Object is not Ready, and the `Variable` published earlier is kept as it is meanwhile. |
| either of the two above followed by `; its Secret could not be restored` | as above | The `Variable` is kept, but no valid URL is left to restore its Secret from (see the freeze below), so the Secret is not rendered. |

`status.publishedVariable` holds the variable name while the `Variable` is rendered (`published` or
retained) and is empty otherwise; `status.publishedValue` holds the URL last published over the
same span. A Workload that never set `spec.publish` has an empty
`status.publish` and no `Published` condition; one that had `spec.publish` and dropped it gets
`Published=False` with reason `NotRequested` and the message `spec.publish is unset`, which is
expected on a Workload that once published and no longer does. The composite's `Ready` condition does not reflect a
refusal: a refused Workload whose preset resources are ready is `Ready=True`, so read `Published`.

The `Variable`'s value never appears in its spec: its `value` is a sensitive Terraform attribute,
so the CRD requires `valueSecretRef` (a CEL rule on the `Variable` CRD: `spec.forProvider.valueSecretRef
is a required parameter`, unless the management policies exclude Create and Update) and takes the
value from that Secret's key. The Secret here holds a URL, not a credential. The two are handled by
Crossplane's composition engine: the Secret gets `function-auto-ready`'s "always ready if it exists"
health check, the `Variable` its provider's `Ready` condition. No `providerConfigRef` is set on the
`Variable`, so the CRD default `{kind: ClusterProviderConfig, name: default}` applies, and
the supervisor writes that ClusterProviderConfig from `RAILWAY_TOKEN` at boot. The token must be a
Railway **workspace or account** token covering the target service's project; project tokens are
refused by the supervisor, and the variable is written with whatever project the token can reach.

- **An unchanged endpoint is a no-op.** The names are fixed by the target and the variable, so a
  reconcile with the same endpoint is the same server-side apply; nothing changes on Railway.
- **Every write redeploys the target service.** The Railway Terraform provider redeploys the
  service after each create, update and delete of a variable. Publishing for the first time, a
  changed `spec.hermes.host` and removing the variable each restart the application, and whoever
  may publish to a service may therefore restart it. That is why the operator lists the service.
- **A listed name is taken over.** The provider's variable create is an unconditional upsert: a
  variable of that name that already exists on the service is overwritten without an error and is
  from then on the plane's. Listing the name on the target is the operator's consent to that; a
  name that is not listed cannot be touched.
- **Deletion contract.** Removing `spec.publish`, or deleting the `Workload`, deletes the `Variable`
  (the default management policies are `*`) and the Secret; the variable is removed from the
  Railway service and the service redeploys without it. Changing `targetRef.name` or the variable
  name does the same to the old pair and creates a new one, because the composed resources are
  named from them. This is the Workload author's deletion path and it stays open after a revoke:
  an author whose grant was revoked can still remove the variable, and so redeploy the service, in
  any of these ways. The freeze below protects against the operator's edit, not against the
  Workload's author.
- **A revoked grant freezes, it does not delete.** When a check fails for a `Variable` that was
  published earlier (the operator removed the namespace or the variable name from the target, or
  deleted the target, or the Ingress Object stopped being Ready), the Composition renders the
  `Variable` again from its observed `forProvider`, unchanged. Nothing is deleted in Railway and
  nothing is updated, whatever the spec says meanwhile; `status.publish` carries the reason
  followed by `; existing variable retained, no further updates` and `Published` is `False` with
  reason `Retained` after a refusal and `Pending` while the verdict is only pending. Updates resume
  when the checks pass again. The variable is deleted only because the Workload's owner removes
  `spec.publish` or the Workload, or changes the target or the variable name.
- **The frozen Secret is restored, not trusted.** While frozen, the Secret's `data.value` is
  rendered from `status.publishedValue`, not from the Secret in the namespace, so a Secret edited
  by someone with Secret write access there is put back on the next reconcile instead of being
  written to Railway. The value must match `^https://<DNS name>$` (the `spec.hermes.host`
  pattern); when `status.publishedValue` is empty or anything else, the Secret is not rendered,
  the `Variable` stays, and the verdict ends with `; its Secret could not be restored`. The
  Secret in the namespace is never read back.
- **One writer per variable.** Because the Secret and the `Variable` are named from the target and
  the variable, a second `Workload` in the same namespace that publishes the same variable to the
  same target renders the same two names; Crossplane does not let a composite take over resources
  another composite controls, so the second Workload stays `Synced=False` and the first keeps its
  value. Across namespaces nothing prevents two Workloads from publishing the same variable to the
  same target and overwriting each other, each write redeploying the service; the documented
  practice is one namespace per target, which the operator sets in `allowedNamespaces`.
- **The names are the Composition's.** Do not create a Secret or a `Variable` named
  `railway-publish-<suffix>` in a namespace that publishes; a `Workload` that then renders that
  name is refused in the same way as a second writer.
- **A target change is not instant.** It takes effect on the Workload's next reconcile (about a
  minute on the harness spike).
- **The service and environment must already exist.** The plane creates no service, environment
  or project, and Railway remains the source of truth for them. A target pointing at the wrong
  environment writes the variable there.
- **The URL contains no credential.** It is the public Ingress URL, and `status.endpoint` already
  shows it. Account protection for the agent is the OIDC gateway in front of Hermes (a later
  item); the URL alone does not authenticate anyone, so publishing it does not grant access, and
  the agent's bearer token (`API_SERVER_KEY`) is not part of it.
- **What the allowlist does not cover.** It guards the `Workload` path. Someone with RBAC to create
  a `railway.m.crossplane.io` `Variable` directly is not stopped by it; nobody but the operator has
  that RBAC today.
- **Not built (suggested, deliberately deferred):** an optional encryption or hardening key inside
  `publish.railway`, for a deployment where the variable's value should be protected beyond the
  Secret's etcd encryption. Today the value is the plain URL.

The operator creates the target once (the IDs are those of a service and environment that already
exist):

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: RailwayPublishTarget
metadata:
  name: website
spec:
  serviceId: <uuid of the service>
  environmentId: <uuid of the environment>
  variableNames: [HERMES_DEV_ENDPOINT]
  allowedNamespaces: [platform]
```

The block on the Workload, on top of the `hermes` example below (`hermes-dev` in namespace
`platform`):

```yaml
spec:
  preset: hermes
  hermes:
    secretRef: {name: hermes-dev-env}
    host: hermes.example.com
    tlsSecretName: hermes-dev-tls
  publish:
    railway:
      targetRef:
        name: website
      # variableName defaults to HERMES_DEV_ENDPOINT (<METADATA_NAME>_ENDPOINT)
```

This composes the Secret and the `Variable` `railway-publish-website-hermes-dev-endpoint-<hash>`
(`<hash>`: the first 8 hex characters of the sha256 of `website/HERMES_DEV_ENDPOINT`), and
`status.publish` reads `published` once the Ingress Object is Ready.

## How the target cluster is reached

Through the namespaced `ProviderConfig/<spec.clusterRef.name>` of `kubernetes.m.crossplane.io` and of
`helm.m.crossplane.io` in the XR's namespace, never the `ClusterProviderConfig/default` the two CRDs
default to (the plane writes none for these providers). The `KubernetesCluster` Composition
composes both ProviderConfigs, named after the cluster, from the kubeconfig Secret the DigitalOcean
provider writes (`credentials.source: Secret`, `secretRef.key: attribute.kube_config.0.raw_config`,
confirmed on a live cluster on 2026-12-05; see
[`../kubernetescluster/README.md`](../kubernetescluster/README.md)), and publishes the name in its
`status.providerConfig`. So `clusterRef.name` is the `KubernetesCluster`'s name, and a `Workload`
must sit in the cluster's namespace.

Any ProviderConfig of that name works. That is how the harness proves the presets without a
cluster: `hack/native-cluster.sh verify` writes a `ProviderConfig` named `local` for both groups in a
probe namespace whose credentials are a Secret holding the plane's own internal kubeconfig
(`InjectedIdentity` means in-cluster service-account credentials, which a provider running as a
process does not have), and applies `Workload`s with `clusterRef.name: local`, so the Objects land on
the plane's own API server. Harness only: see `hack/fixtures/workload/README.md`.

## Guardrails

The custom presets apply arbitrary manifests with the target cluster's admin credentials, so:

- **The namespace is the Composition's.** Every rendered object gets `targetNamespace`; a manifest's
  own `metadata.namespace` is overwritten. Only the twelve kinds the CEL deny list names are exempt
  (they get no namespace); a cluster-scoped custom resource the list does not know gets one and
  fails to apply, which is the safe failure.
- **Pod Security Admission on the namespace** is the enforceable control. The Namespace Object the
  Composition writes carries `pod-security.kubernetes.io/enforce: baseline` and
  `pod-security.kubernetes.io/enforce-version: latest`, so the target cluster's API server refuses
  privileged containers, `hostPath` volumes, host namespaces, `hostPort` and dangerous capabilities
  for every Pod created in it, whoever creates the Pod: a Deployment or Job from the `manifests`
  preset, a Helm chart's workloads (the `helm` preset installs into the same labelled namespace, so
  baseline applies to its pods too), a controller acting on a custom resource. The hermes and
  openclaw Deployments are written to pass it (see the table above). A `manifests` or `helm` workload that needs more than
  baseline has to bring its own namespace (`allowClusterScoped` with a Namespace item, or
  `skipCreateNamespace` with a chart that creates the namespace) and answers for that namespace.
- **CEL kind deny list** (`xrd.yaml`): the cluster-scoped kinds and `List` are refused at admission
  unless `manifests.allowClusterScoped` is true (`List` because it wraps arbitrary objects that
  neither the namespace override nor the pod-spec walk sees into). Deny lists are not complete by
  nature; the list covers the built-in cluster-scoped kinds a tenant could use to escalate.
- **Template `fail`** (`composition.yaml`) is a convenience check, not the control: the manifests
  branch walks each item's pod spec (a Pod's `spec`, a workload's `spec.template.spec`, a CronJob's
  `spec.jobTemplate.spec.template.spec`) and calls sprig's `fail` on a `hostPath` volume, a container
  or init container with `securityContext.privileged: true`, or `hostNetwork`, `hostPID` or `hostIPC`
  set to true, so that the user gets an early, readable error instead of an admission error on the
  Pod later. A `fail` makes function-go-templating return a fatal result: nothing is composed,
  nothing is applied, and the XR's `Synced` condition carries the message, which names the item
  (`spec.manifests.items[1] (Deployment web) mounts a hostPath volume (tmp); ...`). Pod specs nested
  anywhere else (inside a custom resource, for instance) are not walked; PSA catches those.
- **The `helm` preset is admin-equivalent on the target cluster.** A chart can create cluster-scoped
  objects (ClusterRoles, CRDs, webhooks) and privileged workloads in namespaces of its own; only PSA
  on the install namespace limits its pods. The deny list and the template `fail` do not look inside
  a chart. So `create workloads` must be granted only to operators of the target cluster, never to
  tenants (see [Tenancy and ordering](#tenancy-and-ordering)). The chart version is required by a
  CEL rule so that what was reviewed is what gets installed.
- **Follow-up, not built:** a reduced-RBAC kubeconfig per workload (a ServiceAccount bound in
  `targetNamespace` only, its token in a per-workload ProviderConfig) for tenants that differ from
  the operator. Today every Workload runs with the cluster-admin kubeconfig the DigitalOcean provider
  wrote.

## Tenancy and ordering

- **A `Workload` and its `KubernetesCluster` share a namespace.** `clusterRef` has no namespace
  field on purpose: the composed Objects and Releases resolve their `providerConfigRef` in the XR's
  own namespace, and that is where the `KubernetesCluster` Composition writes the per-cluster
  ProviderConfigs. A Workload in another namespace finds no ProviderConfig and stays `Synced=False`.
- **The namespace is the tenancy boundary.** `create workloads` in a namespace is, in effect, read
  of every Secret in it (`hermes.secretRef` and `openclaw.secretRef` make provider-kubernetes copy
  any Secret the provider can read in that namespace into the target cluster) and admin on every
  cluster whose ProviderConfigs live there (the Objects and Releases run with the cluster-admin
  kubeconfig). Keep
  Workload RBAC apart from view RBAC: a user who may only read Workloads must not be able to create
  them, and a namespace that holds a `KubernetesCluster` is for the operators of that cluster.
- **One `Workload` per `targetNamespace`.** Two Workloads naming the same target namespace each
  compose a Namespace Object (`<xr>-namespace`, distinct on the plane) that manages the one
  `v1 Namespace` in the target cluster; both applies succeed, and the first Workload deleted removes
  the namespace under the other, taking its objects with it. The default `targetNamespace` (the
  XR's name) avoids the clash within one XR namespace, since XR names are unique there. A shared
  target namespace also weakens the identity of a hermes context bundle: whoever can create pods in
  it can run one under the other Workload's ServiceAccount and obtain its token.
- **Delete Workloads before their `KubernetesCluster`.** Deleting the cluster XR removes the two
  ProviderConfigs; a Workload deleted afterwards has Objects and Releases that cannot reach the
  cluster to finalize (provider-kubernetes needs the ProviderConfig to delete what it applied), so
  they hang on their finalizers. The order is Workloads, then the cluster; the cluster's
  `destroyAllAssociatedResources` takes volumes and load balancers with it either way.
- **Wait for the composed objects, not for `kubectl delete`.** `kubectl delete workload` returns at
  once while its composed objects are removed in the background (about 70 to 90 seconds for a helm
  and a hermes Workload together on the live run of 2026-12-05). Delete the `KubernetesCluster`
  only once `kubectl get
  object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io -n <namespace>` shows none of the
  Workloads' resources: its ProviderConfigs are what those deletes use.
- **`dependsOn` orders deletion, not creation.** provider-kubernetes puts a finalizer on each
  referenced Object, so the Namespace Object is removed after the objects in it and the Secret
  Object after the Deployment. Crossplane creates all composed resources in one pass, so an Object
  whose namespace does not exist yet fails its first apply and succeeds on a retry; readiness is
  eventual.
- **Secret data stays out of Object status, not out of Object spec.** The supervisor runs
  provider-kubernetes with `--sanitize-secrets` on this plane, so the `data` of a Secret an
  Object manages (the `-env` Secret of a hermes or openclaw workload) is redacted from
  `status.atProvider.manifest`. The flag does not cover the spec: provider-kubernetes writes the
  copied values, base64, into the Object's `spec.forProvider.manifest.data` when it reconciles (seen
  on the harness), so reading such an Object reveals the copied Secret. Treat it as that Secret. It
  is encrypted at rest in etcd like every resource type, and reading it takes the right to read
  `objects.kubernetes.m.crossplane.io` in the namespace: the admin kubeconfig has it, the applier
  identity and the dashboard's read-only identity do not. Reading the source Secret itself still
  needs Secret read in the namespace.

## Trying it

The XRD and the Composition are applied by the supervisor (or the harness). The examples assume a
`KubernetesCluster` `hermes-dev` in namespace `platform` that has reached `Ready=True`, so
`ProviderConfig/hermes-dev` of both groups exist there and the kubeconfig Secret is filled.

`hermes`, with a TLS Ingress (the cluster needs an ingress controller of class `nginx`, which the
`helm` example installs, and a `kubernetes.io/tls` Secret `hermes-dev-tls` in the target namespace
`hermes-dev`, from cert-manager or created by hand once the Composition has made the namespace) and
an env Secret `hermes-dev-env` the user creates first, holding `API_SERVER_KEY` and a model key.
The commands that create it, from files and without a trailing newline, are on the
[Workload page](../../../docs/platform/workload.md#hermes):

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
    tlsSecretName: hermes-dev-tls   # status.endpoint: https://hermes.example.com; without it, http://
    # image, replicas, volumeSize, ingressClassName and resources take their defaults;
    # targetNamespace defaults to hermes-dev. On one s-1vcpu-2gb node the default
    # resources (cpu "2", memory 4Gi) do not schedule; the live run of 2026-12-05 set
    # resources: {cpu: 250m, memory: 512Mi}.
```

`openclaw`, with a TLS Ingress (the same needs as above: an ingress controller of class `nginx`
and a `kubernetes.io/tls` Secret `openclaw-dev-tls` in the target namespace `openclaw-dev`; the
node needs about 3 GiB allocatable, see "Sizing" in
[The openclaw preset](#the-openclaw-preset)) and an env Secret `openclaw-dev-env` the user
creates first, holding `OPENCLAW_GATEWAY_TOKEN` and a provider key. The commands that create it
are on the [Workload page](../../../docs/platform/workload.md#openclaw):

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
    tlsSecretName: openclaw-dev-tls   # required with host; endpoint: https://openclaw.example.com
    trustedProxies:                   # required with host
    - 10.244.0.0/16                   # example: a range that holds your ingress controller's pods
    # image, volumeSize, ingressClassName and resources take their defaults;
    # targetNamespace defaults to openclaw-dev. host and trustedProxies are fixed
    # at creation: they cannot be set, changed or removed later (see "The
    # openclaw preset").
```

`helm`, ingress-nginx from its chart repository (`chart.version` is required; `4.13.0` is a
plausible pin, check the current version before applying):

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

`manifests`, one ConfigMap (its namespace is replaced with `targetNamespace`):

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

Workloads change only through the applier kubeconfig (the one door), so the `apply` and
`delete` below name it; the reads use the admin kubeconfig, as the applier cannot read the
composed Objects and Releases.

```sh
kubectl --kubeconfig .work/kubeconfig-applier apply -f workload.yaml
kubectl get workload -n platform                                     # SYNCED, READY
kubectl get workload hermes-dev -n platform -o jsonpath='{.status}'  # targetNamespace, providerConfig, endpoint, publish, objects
kubectl get object.kubernetes.m.crossplane.io -n platform -l crossplane.io/composite=hermes-dev
kubectl get release.helm.m.crossplane.io -n platform -l crossplane.io/composite=ingress-nginx
kubectl --kubeconfig .work/kubeconfig-applier delete workload hermes-dev -n platform   # returns at once; the Objects, then the Namespace Object, go in the background
```

No `spec.crossplane.compositionRef` is needed: the XRD's `defaultCompositionRef` selects
`workload-presets`.

## What is proven and what is not

The files were written on 2026-11-29 against the CRDs of provider-kubernetes v1.4.1 and
provider-helm v1.5.0, the function-go-templating v0.13.3 and function-auto-ready v0.7.4 sources
and the Crossplane v2.2.1 source, all checked out under `.work/native/src/`. The `publish` block
was added on 2026-11-30 against this repository's own `Variable` CRD
(`package/crds/railway.m.crossplane.io_variables.yaml`) and `terraform-provider-railway`'s
`internal/provider/resource_variable.go`, and rewritten on 2026-12-04 around
`RailwayPublishTarget` (PR #26 review). The `openclaw` preset was added on 2026-12-05 from
OpenClaw's own Kubernetes manifests and install pages.

- **The openclaw preset on the harness** (2026-12-05). `hack/native-cluster.sh
  verify` checks its admission cases, the rendering and the applied objects: the seven Objects of
  a Workload with `host` and `tlsSecretName`, the Secret copied by key names, `openclaw.json`
  parsed, the Deployment's security context, image, environment and default resources, the Service
  and the Ingress. The harness has no kubelet, so no pod starts there and the Deployment Object and
  the XR stay `Ready=False`. The review fixes of PR #30 are covered too: the rule that requires
  `tlsSecretName` with `host`, the transition rule that fixes `host` (changing, removing and
  adding it are each refused), the init container's security context and a minimal variant
  without `host` (six objects, the in-cluster endpoint, no Ingress, no allowed origin). The
  fixes of the live run are covered as well: the rule that requires `trustedProxies` with `host`,
  the transition rule that fixes the list, an empty `image` refused, `gateway.trustedProxies` in
  `openclaw.json`, and the state volume's two mounts with the init script's `home` preparation.
  The refusal of catch-all ranges by the `trustedProxies` pattern is not an automated harness
  case: it was tried by hand on the harness plane on 2026-12-05 (a `/0` refused, a `/16`
  admitted).
  Not asserted: the probes, the whole init script, the template's three `fail`s (not reachable
  through an admitted Workload) and most explicit-field overrides (listed in the
  [fixtures README](../../../hack/fixtures/workload/README.md)). The harness result on
  `main` at `6260da7` (2026-12-06): 228 PASS, 0 FAIL, 2 SKIP; with the kubectl columns
  (2026-12-06): 233 PASS, 0 FAIL, 2 SKIP.
- **The openclaw preset, live, proven** (2026-12-05). One run on a DOKS cluster: region `sfo3`,
  Kubernetes 1.37.2, one `s-2vcpu-4gb` node, the default image
  `ghcr.io/openclaw/openclaw:2026.11.10-slim`, ingress-nginx chart 4.13.0 installed through a
  `helm` Workload, a self-signed certificate, a generated gateway token and a placeholder
  provider key. It ran on a branch build loaded onto the plane by hand, so not on an image built
  from `main`. PR #30 was merged on 2026-12-06 as `6260da7` and `main` was deployed to Railway
  the same day (deployment `a654c8c5`); no `Workload` has been created from that image yet.
  The run produced three fixes (the state subdirectory,
  `trustedProxies`, `minLength` on `image`; see [The openclaw preset](#the-openclaw-preset)).
  With the final template, the `Workload` was created fresh through the plane with no hand edits,
  and this was seen:
  - The `Workload` reached `Ready=True` 126 seconds after creation, with 7 objects.
  - The init container completed under its hardened security context (`busybox:1.38`, read-only
    root, all capabilities dropped).
  - The volume bound on `do-block-storage`. The pod ran as UID 1000 with a read-only root
    filesystem and 0 restarts.
  - `https://<host>/healthz` and `/readyz` returned 200, and `/` served the Control UI page
    ("OpenClaw Control").
  - A WebSocket upgrade through ingress-nginx returned 101, with and without a bearer header, so
    it says nothing about the token.
  - Plain HTTP redirected to HTTPS (308, ingress-nginx's default).
  - The seeded `openclaw.json` held `bind: lan`, the allowed origin and the trusted proxies.
  - After the pod was deleted, the new pod was ready in 50 seconds and a file written to the
    workspace was still there.
  - Deleting the `Workload` removed its objects, the namespace and the volume from the cluster
    (DigitalOcean's side was not read).
- **The openclaw preset, live, not proven**: a model call (the provider key was a placeholder);
  that the gateway token is enforced on the WebSocket protocol (only the upgrade was tried); the
  Control UI in a browser; the variant without `host` on a real cluster; a second ingress
  controller class; behaviour under memory pressure over time (see "Sizing" in
  [The openclaw preset](#the-openclaw-preset)).
- **No render test is in this repository.** The template and the CEL rules are proven by the
  harness only: the API server's CRD validation (CEL type-checking against the schema and the cost
  estimate) when the XRD becomes `Established`, the template when the fixtures reconcile.
- **`spec.access`, proven on the harness only** (2026-12-29). The schema, the CEL rules, the
  hermes branch's rendering and the init script (on the host, with a stand-in for Hermes's own
  command) were run on the harness; nothing of it has run on a real cluster. The changes of the
  PR #57 review were run on the harness too, in the same way (rendering, admission and the two scripts on the
  host): the
  second init container `access-secrets`, the rules on `spec.access.oidc` and
  `spec.access.session`, exact public paths, the two cookie flags, the image in the marker's
  digest, the renamed `Object`s and the proxy image's default in the Composition. What the probe
  of that day showed about the parts, and the list of what is open, are in
  [Access through a sign-in proxy](#access-through-a-sign-in-proxy).
- **Publish, mechanism run on the harness with stand-ins** (2026-12-03 and 2026-12-04, recorded in
  `docs/architecture/terraform-concepts.md`): a template that requests a cluster-scoped object by
  name through `ExtraResources` and renders only when the namespace and the variable name are
  listed, the four refusals, the one-writer naming and the freeze on revoke. The stand-ins were a
  spike CRD for the target and a ConfigMap for the `Variable`, so those runs show what Crossplane
  does, not what Railway does.
- **Publish, as written here, on the harness** (2026-12-04, `hack/native-cluster.sh verify` with
  the documented fake tokens): the `RailwayPublishTarget` CRD with its pattern and CEL rule, the
  XRD rules (the `host` pattern, `targetRef`, the variable-name rules, the root rules on
  `metadata.name` that the harness has cases for), the three refusals, the publish of a real
  Secret and `Variable`, tampering with `status.endpoint`, the freeze on revoke and the re-grant,
  the one-writer refusal, the removal, and the `Published` condition. The Ingress readiness gate
  is exercised implicitly: the pair appears once the Ingress Object is Ready, and no check samples
  `pending: ingress not ready`. The Railway API refuses the fake token, so nothing here shows what
  Railway does with the variable.
- **Also on the harness** (same day, final tree): the `<hash>` in the names, `status.publishedValue`,
  and a hand-edited frozen Secret being put back from it. **Not exercised**: the `Pending` reason
  on a frozen pair with a pending verdict, and the `; its Secret could not be restored` verdict.
- **On the harness**: `hack/native-cluster.sh verify` applies the `manifests`, `hermes`,
  `openclaw` and `helm` presets with
  `clusterRef.name: local` against the harness-only `local` ProviderConfig. `manifests` is proven
  to `Ready=True`. For `hermes` the Objects are applied onto the plane itself: the Deployment,
  Service, PVC and Ingress land in the target namespace and the Secret is copied by
  provider-kubernetes (the harness compares key names only); the plane has no nodes, so the
  Deployment never gets its `Available` condition and only readiness (Deployment Object
  `Ready=False`, XR `Ready=False`) is unproven there. The `helm` Release is rendered and its spec
  asserted; it is installed onto the plane only with `VERIFY_LIVE_HELM=1` (provider-helm then pulls
  the chart from the internet). Whether PSA on the plane admits the chart's pods under baseline is
  only exercised in that mode.

The first live run of 2026-12-05, for `helm` and `hermes` (plane deployed from main `5d26702`, a
DOKS cluster from a `KubernetesCluster`: `sfo3`, `s-1vcpu-2gb`, 1 node), is recorded with its
timings and error strings in the report of
[2026-12-05](../../../docs/reports/2026-12-05.md). In short:

- **Live, proven**: the ProviderConfig key name (`attribute.kube_config.0.raw_config`) and both
  per-cluster ProviderConfigs. A `helm` preset `Workload` installing ingress-nginx 4.13.0 reached
  `Ready`, its controller pod ran and DigitalOcean assigned the LoadBalancer IP.
- **Live, the hermes preset, proven through the Composition, applied by hand**: a hermes
  `Workload` with `host`, `tlsSecretName` (a self-signed certificate created by hand in the target
  namespace), `volumeSize: 1Gi` and `resources: {cpu: 250m, memory: 512Mi}`. With the fixed
  Composition (see [The hermes container's capabilities](#the-hermes-containers-capabilities))
  applied to the live plane with `kubectl` (the plane's image still carried the old one), the
  `Workload` became Ready with `status.endpoint` `https://<host>`. Through the Ingress over HTTPS:
  `GET /health` 200, `GET /v1/models` 401 without the bearer key and 200 with it, and plain HTTP
  answered 308 to the `https` URL. No model call was made (the model key was a placeholder). The
  fix has since been merged as `9153a8d` (PR #28) and deployed on 2026-12-05 (deployment
  `b90be3d3`); the Composition the plane loaded from the image was read back with the five
  capabilities. No hermes `Workload` has been created from the image-loaded Composition since
  that deploy. The `helm` and `openclaw` Workloads of the openclaw run of 2026-12-05 used the
  branch's Composition, loaded by hand.
- **Live, deletion, proven as far as the plane can see**: the behaviour and order described under
  [Tenancy and ordering](#tenancy-and-ordering) (the cluster's own deletion is in
  [`../kubernetescluster/README.md`](../kubernetescluster/README.md)). DigitalOcean's side was not
  checked by the session: leftover load balancers and volumes are to be checked in the
  DigitalOcean dashboard.
- **Live, not proven**: whether `DAC_OVERRIDE` and `FOWNER` are both required,
  `readOnlyRootFilesystem`, a real model call, and an Ingress
  without `tlsSecretName` (the run used TLS). The `manifests` preset ran on DOKS once, on
  2026-12-06 (one Deployment of two pods, both `Running`, then deleted). Publishing is not proven live either: it needs a
  real Railway service and environment (and an account token covering their project), so no
  `Variable` has been written to Railway from a `Workload` yet; the harness can only show the
  composition path (the composed Secret and `Variable` objects), not the write to Railway.
