# Workload: the workload product API

Phase 3, item 3. `Workload` is what a user of the control plane applies to run something inside a
cluster the plane provisioned: a namespaced `apiextensions.crossplane.io/v2` composite resource in
the group `platform.railway.crossplane.io`, used directly (no claim). `spec.clusterRef` names the
`KubernetesCluster` in the same namespace, `spec.preset` says what to render (`hermes`, `helm` or
`manifests`) and exactly one block of the same name carries that preset's settings. One Composition,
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
| `xrd.yaml`         | Namespaced v2 XRD `workloads.platform.railway.crossplane.io`, kind `Workload`, version `v1alpha1`, `defaultCompositionRef: workload-presets`, eight CEL rules on `spec`.         |
| `composition.yaml` | Composition `workload-presets` (label `platform.railway.crossplane.io/preset: all`): `render` (function-go-templating, one inline template with a branch per preset plus the XR status), `ready` (function-auto-ready). |
| `README.md`        | This file.                                                                                                                                                                   |

## API contract

`spec`:

| Field             | Type   | Required | Default         | Meaning                                                                                                                                                                                                                                 |
|-------------------|--------|----------|-----------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `clusterRef.name` | string | yes      |                 | The `KubernetesCluster` in this namespace, and the name of the two `ProviderConfig`s the composed resources use (see [How the target cluster is reached](#how-the-target-cluster-is-reached)). DNS-1123 label.                             |
| `preset`          | string | yes      |                 | `hermes`, `helm` or `manifests`. Exactly the block of the same name must be set.                                                                                                                                                       |
| `targetNamespace` | string | no       | `metadata.name` | Namespace inside the target cluster that every rendered object gets; the Composition creates it. The default is applied by the Composition, not the CRD, so a `Workload` that relies on it needs a `metadata.name` that is a DNS-1123 label. |
| `hermes`          | object | iff `preset: hermes` | | See below.                                                                                                                                                                                                                              |
| `helm`            | object | iff `preset: helm`   | | See below.                                                                                                                                                                                                                              |
| `manifests`       | object | iff `preset: manifests` | | See below.                                                                                                                                                                                                                          |
| `publish`         | object | no       |                 | Optional: write `status.endpoint` back to an existing Railway service as a `Variable`. See [Publishing the endpoint to Railway](#publishing-the-endpoint-to-railway).                                                                    |

`spec.hermes`:

| Field              | Type    | Required | Default                              | Meaning                                                                                                                                                                                                                   |
|--------------------|---------|----------|--------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `image`            | string  | no       | `nousresearch/hermes-agent:v0.23.4`  | The agent image. The default is a pinned release (v0.23.5 was pushed on 2026-11-28, inside the 7-day cooldown); bumping it is a deliberate change here.                                                                   |
| `replicas`         | integer | no       | `1`                                  | Fixed at 1 (`minimum: 1`, `maximum: 1`): the data volume is ReadWriteOnce.                                                                                                                                                 |
| `volumeSize`       | string  | no       | `10Gi`                               | Size of the data volume mounted at `/opt/data`. A Kubernetes quantity.                                                                                                                                                    |
| `storageClassName` | string  | no       | unset                                | StorageClass of the data volume; unset takes the cluster default (`do-block-storage` on DOKS).                                                                                                                             |
| `secretRef.name`   | string  | yes      |                                      | A Secret in the XR's namespace whose keys are Hermes environment variables: at least `API_SERVER_KEY` and one model key (`ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`, ...), optionally channel tokens such as `TELEGRAM_BOT_TOKEN`. |
| `host`             | string  | no       | unset                                | Ingress host. No Ingress is rendered when unset. With `host` and no `tlsSecretName` the Ingress serves plain HTTP and the bearer token travels in clear.                                                                  |
| `ingressClassName` | string  | no       | `nginx`                              | `ingressClassName` of the Ingress (only used when `host` is set).                                                                                                                                                         |
| `tlsSecretName`    | string  | no       | unset                                | Name of a `kubernetes.io/tls` Secret in `targetNamespace` inside the target cluster, created beforehand by the user or by cert-manager (the Composition never sees it). With `host`, the Ingress gets `spec.tls: [{hosts: [<host>], secretName: <tlsSecretName>}]` and `status.endpoint` is `https://<host>`. Ignored without `host`. DNS-1123 label. |
| `resources.cpu`    | string  | no       | `"2"`                                | CPU, as both request and limit.                                                                                                                                                                                           |
| `resources.memory` | string  | no       | `4Gi`                                | Memory, as both request and limit.                                                                                                                                                                                        |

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

`spec.publish.railway` (optional; only with `preset: hermes` and its `host` and `tlsSecretName`):

| Field           | Type   | Required | Default                       | Meaning                                                                                                                                                                                                                                                       |
|-----------------|--------|----------|-------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `serviceId`     | string | yes      |                               | UUID of the Railway service that receives the variable. The service must already exist, in a project the plane's `RAILWAY_TOKEN` covers; the plane creates nothing. The UUID pattern is the one the Terraform provider validates (`uuidRegex()` in `resource_variable.go`). |
| `environmentId` | string | yes      |                               | UUID of the Railway environment the service runs in. Must already exist. Same pattern.                                                                                                                                                                         |
| `variableName`  | string | no       | `<METADATA_NAME>_ENDPOINT`    | Name of the variable. Railway's Terraform provider accepts any non-empty name (it validates only UTF-8 length >= 1), but this API narrows it to a portable environment-variable name, upper-case by convention: `^[A-Z][A-Z0-9_]*$` (a letter, then letters, digits and underscores). |

The CEL rules on `spec` (copied by Crossplane into the generated CRD, evaluated after defaulting),
in words: `spec.hermes` is present if and only if `preset` is `hermes`; the same for `helm` and
`manifests`; every `manifests.items` entry has `apiVersion` and `kind`; no item's `kind` is in the
cluster-scoped list above unless `manifests.allowClusterScoped` is true; `helm.chart` has `url`, or
both `repository` and `name`; `helm.chart.version` is set (`!has(self.helm) ||
has(self.helm.chart.version)`, message `helm.chart.version is required (an unpinned chart
floats)`); and `spec.publish` is set only when `spec.hermes`, `spec.hermes.host` and
`spec.hermes.tlsSecretName` are (`!has(self.publish) || (has(self.hermes) && has(self.hermes.host)
&& has(self.hermes.tlsSecretName))`, message `spec.publish requires the hermes preset with
spec.hermes.host and spec.hermes.tlsSecretName (only a TLS-protected public endpoint is published;
helm and manifests workloads have no endpoint of their own)`). The literal rules are in `xrd.yaml`.

`status`:

| Field             | Meaning                                                                                                                                                  |
|-------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------|
| `targetNamespace` | The namespace inside the target cluster (`spec.targetNamespace` or `metadata.name`).                                                                   |
| `providerConfig`  | Name of the `ProviderConfig`s the composed resources use (`spec.clusterRef.name`).                                                                      |
| `endpoint`        | `hermes`: what the rendered Ingress serves: `https://<host>` when `spec.hermes.host` and `spec.hermes.tlsSecretName` are set, `http://<host>` with `host` alone, else `http://<name>.<targetNamespace>.svc:8642`. Empty for `helm` and `manifests`. |
| `publishedVariable` | Name of the Railway `Variable` `spec.publish` writes the endpoint to (`spec.publish.railway.variableName`, default `<METADATA_NAME>_ENDPOINT`). Set as soon as `spec.publish` is set, even before `endpoint` exists; empty when `spec.publish` is unset. |
| `objects`         | Number of preset resources (Objects and Releases) the Composition rendered. The two publish resources are not counted.                                  |

All five are set from the first reconcile: they derive from the spec and from what was rendered,
not from observed state (`publishedVariable` names what will be published before the `Variable`
itself is composed). Crossplane adds `spec.crossplane.*` and `status.conditions` itself.

## What each preset renders

`workload-presets` has two pipeline steps. `render` runs one inline Go template through
`function-go-templating`; `ready` runs `function-auto-ready`, which marks the composite `Ready=True`
once every composed resource is. Objects and Releases are managed resources with a `Ready`
condition, so auto-ready's condition pass covers them; an Object's own `Ready` follows its
`spec.readiness.policy`, which provider-kubernetes's CRD defaults to `SuccessfulCreate` (Ready once
the apply succeeded). Only the Deployment Object sets a readiness block; every other Object takes
the default.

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
| `hermes`    | `pvc`                     | `Object`  | `PersistentVolumeClaim <name>-data`, ReadWriteOnce, `volumeSize`, `storageClassName` when set.                                                                                                                                         | default (`SuccessfulCreate`)                                    |
| `hermes`    | `deployment`              | `Object`  | `apps/v1 Deployment <name>`: 1 replica, strategy `Recreate`, labels `app.kubernetes.io/name: hermes-agent`, `app.kubernetes.io/instance: <name>`; pod spec with `automountServiceAccountToken: false` and `securityContext.seccompProfile.type: RuntimeDefault`; container `hermes` from `image` with `securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}, seccompProfile: {type: RuntimeDefault}}` (`runAsNonRoot` and `readOnlyRootFilesystem` are not set: the image's uid and write paths are unconfirmed until a live run), `args: [gateway, run]`, env `API_SERVER_ENABLED=true`, `API_SERVER_HOST=0.0.0.0`, `API_SERVER_PORT=8642`, `HERMES_HOME=/opt/data`, `envFrom` the Secret, port `api` 8642, `/opt/data` from the PVC, TCP readiness probe on 8642 (20 s initial delay, every 10 s), requests = limits from `resources`. `dependsOn` the Namespace, Secret and PVC Objects. | `DeriveFromCelQuery`: `object.?status.?conditions.orValue([]).exists(c, c.type == 'Available' && c.status == 'True')` |
| `hermes`    | `service`                 | `Object`  | `v1 Service <name>`, ClusterIP, port 8642 to 8642, selecting the labels.                                                                                                                                                              | default (`SuccessfulCreate`)                                    |
| `hermes`    | `ingress`                 | `Object`  | Only when `host` is set: `networking.k8s.io/v1 Ingress <name>`, `ingressClassName`, one rule `host` -> service `<name>:8642`, path `/` Prefix; with `tlsSecretName`, `spec.tls: [{hosts: [<host>], secretName: <tlsSecretName>}]`.      | default (`SuccessfulCreate`)                                    |

So `manifests` composes `1 + len(items)` resources, `helm` 1 or 2, `hermes` 5 or 6; `status.objects`
says which. A last document of the XR's own type with no composition-resource-name annotation
updates the XR's status (function-go-templating v0.13.3 README, "Updating status").

**The Hermes Secret.** Nothing sensitive passes through the Composition: the endpoint URL of
`spec.publish` is the only value the template writes itself, and it is not a credential (it is
already in `status.endpoint`). The `secret` Object's
manifest has no `data`; its `spec.references[]` carries `patchesFrom: {apiVersion: v1, kind: Secret,
name: <spec.hermes.secretRef.name>, namespace: <XR namespace>, fieldPath: data}` with
`toFieldPath: data`. provider-kubernetes (`internal/controller/namespaced/object/object.go`,
`resolveReferencies`) reads the referenced Secret from the control plane with its local client on
every reconcile and sets `spec.forProvider.manifest.data` from it in memory before applying the
Secret to the target cluster, so a key change in the source Secret reaches the cluster on the next
poll. Two consequences: the source Secret carries a finalizer
(`kubernetes.crossplane.io/referred-by-object-<Object UID>`) while the Object exists, so deleting it
before the Workload hangs until the Workload is gone;
and the copy would be visible on the plane in the Object's `status.atProvider.manifest` if
provider-kubernetes ran without `--sanitize-secrets`; on this plane the supervisor passes that flag,
so Secret `data` is redacted from Object status (see [Tenancy and ordering](#tenancy-and-ordering)).
If the source Secret is missing, the Object stays `Synced=False` with `cannot get referenced
resource` and the Deployment's pod waits in `CreateContainerConfigError` until it appears.

**Hermes facts** the preset is built on, from the Hermes docs
([hermes-agent.nousresearch.com](https://hermes-agent.nousresearch.com), read 2026-11-28; the
preset spike on a live cluster confirms them): image `nousresearch/hermes-agent`, command `gateway
run`, data directory `/opt/data` (`HERMES_HOME`), API server off by default and enabled with
`API_SERVER_ENABLED=true`, bound to `API_SERVER_HOST` (default 127.0.0.1, hence `0.0.0.0` here) on
`API_SERVER_PORT` (default 8642), `API_SERVER_KEY` required as the bearer token when the API is on,
no documented health URL (hence the TCP probe), recommended 4 GB memory and 2 CPU. Because the API
authenticates with that bearer token, an Ingress without `tlsSecretName` sends it in clear; the
preset does not assume an ingress controller with a default certificate, so `status.endpoint` says
`http://` in that case.

## Publishing the endpoint to Railway

With `spec.publish.railway`, the Composition writes `status.endpoint` back to an existing Railway
service as a [Railway `Variable`](../../../package/crds/railway.m.crossplane.io_variables.yaml)
(`railway.m.crossplane.io/v1alpha1`), so the application that calls the agent learns the endpoint
from its own Railway variables instead of from a human copying it. It is optional, and publishing
starts on the second reconcile: on the first pass `status.endpoint` is still empty and nothing is
rendered for publish (the Composition reads the endpoint it observed, not the one it computes). Once
the endpoint is known (a non-empty `https://` URL; the CEL rule allows publish only with
`hermes.host` and `hermes.tlsSecretName`), two composed resources are rendered:

| Composition resource name | Kind                     | What it is                                                                                                                                                                                                                     |
|---------------------------|--------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `endpoint-secret`         | `v1 Secret`              | `<METADATA_NAME>_ENDPOINT` in the XR's namespace, `type: Opaque`, `stringData.value: <endpoint>`. `stringData`, not `data`, so the URL stays readable in the template; the API server base64-encodes it into `data` as usual.    |
| `endpoint-variable`       | `Variable`               | `<metadata.name>-endpoint-var` (`railway.m.crossplane.io/v1alpha1`), `forProvider` with `name` (`variableName` or `<METADATA_NAME>_ENDPOINT`), `serviceId`, `environmentId` and `valueSecretRef: {name: <metadata.name>-endpoint, key: value}`. |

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

- **An unchanged endpoint is a no-op.** The Secret name is fixed (`<METADATA_NAME>_ENDPOINT`), so a
  reconcile with the same endpoint is the same server-side apply; nothing changes on Railway.
- **A changed endpoint redeploys the target service.** A change in the Secret changes the
  `Variable`'s value, and Railway redeploys a service when its variables change (the `Variable`
  CRD's own description: "Any changes in collection triggers service redeployment"). A new endpoint
  therefore rolls the application, which is the point: it restarts against the new URL.
- **Deleting the `Workload` deletes the `Variable`** (the default management policies are `*`), and
  the Secret goes with the XR; Railway redeploys the application without the variable. If the
  endpoint is unset, the two resources are not rendered and are removed.
- **The service and environment must already exist.** `serviceId` and `environmentId` are supplied
  by the user and validated only as UUIDs; the plane creates no service, environment or project,
  and Railway remains the source of truth for them. Pointing at the wrong environment writes the
  variable there.
- **The two names are the Composition's.** The Secret is `<METADATA_NAME>_ENDPOINT` and the
  `Variable` `<metadata.name>-endpoint-var`, both in the XR's namespace; do not create objects with
  those names there, or Crossplane adopts and updates them.
- **The URL contains no credential.** It is the public Ingress URL, and `status.endpoint` already
  publishes it. Account protection for the agent is the OIDC gateway in front of Hermes (a later
  item); the URL alone does not authenticate anyone, so publishing it does not grant access, and
  the agent's bearer token (`API_SERVER_KEY`) is not part of it.
- **Not built (suggested, deliberately deferred):** an optional encryption or hardening key inside
  `publish.railway`, for a deployment where the variable's value should be protected beyond the
  Secret's etcd encryption. Today the value is the plain URL.

The block, on top of the `hermes` example below (both IDs are UUIDs of resources that already
exist; the values shown are the upstream provider's test IDs, not a real project):

```yaml
spec:
  preset: hermes
  hermes:
    secretRef: {name: hermes-dev-env}
    host: hermes.example.com
    tlsSecretName: hermes-dev-tls
  publish:
    railway:
      serviceId: 39da7e07-fa3a-42fd-b695-d229319f2993
      environmentId: d0519b29-5d12-4857-a5dd-76fa7418336c
      # variableName defaults to <metadata.name>-endpoint
```

## How the target cluster is reached

Through the namespaced `ProviderConfig/<spec.clusterRef.name>` of `kubernetes.m.crossplane.io` and of
`helm.m.crossplane.io` in the XR's namespace, never the `ClusterProviderConfig/default` the two CRDs
default to (the plane writes none for these providers). The `KubernetesCluster` Composition
composes both ProviderConfigs, named after the cluster, from the kubeconfig Secret the DigitalOcean
provider writes (`credentials.source: Secret`, `secretRef.key: attribute.kube_config.0.raw_config`,
expected and not yet observed live; see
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
  baseline applies to its pods too), a controller acting on a custom resource. The hermes Deployment
  is written to pass it (see the table above). A `manifests` or `helm` workload that needs more than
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
  of every Secret in it (`hermes.secretRef` makes provider-kubernetes copy any Secret the provider
  can read in that namespace into the target cluster) and admin on every cluster whose
  ProviderConfigs live there (the Objects and Releases run with the cluster-admin kubeconfig). Keep
  Workload RBAC apart from view RBAC: a user who may only read Workloads must not be able to create
  them, and a namespace that holds a `KubernetesCluster` is for the operators of that cluster.
- **One `Workload` per `targetNamespace`.** Two Workloads naming the same target namespace each
  compose a Namespace Object (`<xr>-namespace`, distinct on the plane) that manages the one
  `v1 Namespace` in the target cluster; both applies succeed, and the first Workload deleted removes
  the namespace under the other, taking its objects with it. The default `targetNamespace` (the
  XR's name) avoids the clash within one XR namespace, since XR names are unique there.
- **Delete Workloads before their `KubernetesCluster`.** Deleting the cluster XR removes the two
  ProviderConfigs; a Workload deleted afterwards has Objects and Releases that cannot reach the
  cluster to finalize (provider-kubernetes needs the ProviderConfig to delete what it applied), so
  they hang on their finalizers. The order is Workloads, then the cluster; the cluster's
  `destroyAllAssociatedResources` takes volumes and load balancers with it either way.
- **`dependsOn` orders deletion, not creation.** provider-kubernetes puts a finalizer on each
  referenced Object, so the Namespace Object is removed after the objects in it and the Secret
  Object after the Deployment. Crossplane creates all composed resources in one pass, so an Object
  whose namespace does not exist yet fails its first apply and succeeds on a retry; readiness is
  eventual.
- **Secret data stays out of Object status.** The supervisor runs provider-kubernetes with
  `--sanitize-secrets` on this plane, so the `data` of a Secret an Object manages (the hermes `-env`
  Secret) is redacted from `status.atProvider.manifest`. Reading Objects therefore does not reveal
  the copied Secret; reading the source Secret itself still needs Secret read in the namespace.

## Trying it

The XRD and the Composition are applied by the supervisor (or the harness). The examples assume a
`KubernetesCluster` `hermes-dev` in namespace `platform` that has reached `Ready=True`, so
`ProviderConfig/hermes-dev` of both groups exist there and the kubeconfig Secret is filled.

`hermes`, with a TLS Ingress (the cluster needs an ingress controller of class `nginx`, which the
`helm` example installs, and a `kubernetes.io/tls` Secret `hermes-dev-tls` in the target namespace
`hermes-dev`, from cert-manager or created by hand once the Composition has made the namespace) and
an env Secret the user creates first:

```sh
kubectl -n platform create secret generic hermes-dev-env \
  --from-file=API_SERVER_KEY=./api-server-key \
  --from-file=ANTHROPIC_API_KEY=./anthropic-key          # from files, never on a command line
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
    tlsSecretName: hermes-dev-tls   # status.endpoint: https://hermes.example.com; without it, http://
    # image, replicas, volumeSize, ingressClassName and resources take their defaults;
    # targetNamespace defaults to hermes-dev.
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

```sh
kubectl apply -f workload.yaml
kubectl get workload -n platform                                     # SYNCED, READY
kubectl get workload hermes-dev -n platform -o jsonpath='{.status}'  # targetNamespace, providerConfig, endpoint, objects
kubectl get object.kubernetes.m.crossplane.io -n platform -l crossplane.io/composite=hermes-dev
kubectl get release.helm.m.crossplane.io -n platform -l crossplane.io/composite=ingress-nginx
kubectl delete workload hermes-dev -n platform                       # the Objects, then the Namespace Object, go with it
```

No `spec.crossplane.compositionRef` is needed: the XRD's `defaultCompositionRef` selects
`workload-presets`.

## What is proven and what is not

The files were written on 2026-11-29 against the CRDs of provider-kubernetes v1.4.1 and
provider-helm v1.5.0, the function-go-templating v0.13.3 and function-auto-ready v0.7.4 sources
and the Crossplane v2.2.1 source, all checked out under `.work/native/src/`. The `publish` block
was added on 2026-11-30 against this repository's own `Variable` CRD
(`package/crds/railway.m.crossplane.io_variables.yaml`) and `terraform-provider-railway`'s
`internal/provider/resource_variable.go`.

- **Rendered offline** with the function's own template engine (a throwaway test against
  `GetNewTemplateWithFunctionMaps`, deleted afterwards): all three presets, `hermes` with and
  without `host`, `helm` with and without `skipCreateNamespace`, `manifests` with a cluster-scoped
  item under `allowClusterScoped`, and the five `fail` paths (hostPath, privileged container,
  privileged init container, `hostNetwork`, a Pod with `hostPID`). Every rendered document parses as
  YAML and the status fields and counts match the table above. The review changes of the same day
  (PR #25) were rendered the same way: `hermes` with `host` and `tlsSecretName`, with `host` alone
  and without `host` (the PSA labels on the Namespace, the pod and container `securityContext`,
  `automountServiceAccountToken: false`, the Deployment's `celQuery`, no `readiness` block on any
  other Object, `spec.tls` only with `tlsSecretName`, the three endpoint forms), `helm` with a
  pinned chart, `manifests` with a `List` item under `allowClusterScoped` (no namespace override)
  and one `fail` path. The seven CEL rules compile with cel-go and evaluate as intended on sample
  specs (a `helm` spec without `chart.version` fails exactly the new rule); the Deployment readiness
  query compiles to a boolean and evaluates false without a status, false with `Available=False`
  and true with `Available=True` in an environment identical to provider-kubernetes's. Not run
  offline: the API server's own CRD validation of the XRD (CEL type-checking against the schema and
  the cost estimate); the harness proves it when the XRD becomes `Established`.
- **Publish rendered offline** on 2026-11-30 (a throwaway `text/template` render with stand-ins for
  the function-go-templating and sprig functions it uses, every document parsed with
  `gopkg.in/yaml.v3`, deleted afterwards): `hermes` with `host`, `tlsSecretName` and `publish` on a
  second pass (an observed `status.endpoint` of `https://hermes.example.com`) renders the Secret
  `<name>-endpoint` (`type: Opaque`, `stringData.value`) and the `Variable`
  `<name>-endpoint-var` (`forProvider.name`, `serviceId`, `environmentId`,
  `valueSecretRef: {name, key: value}`, no `providerConfigRef`), and `status.publishedVariable` is
  the default name; on a first pass (no observed status) neither document is rendered while
  `status.publishedVariable` is already set; an explicit `variableName` replaces the default; a
  plain-http endpoint and a `manifests` workload with `publish` render neither document. The new
  CEL rule is a `has()` formula and was not separately compiled with cel-go here (cel-go is not a
  module of this repository); the API server's type-check proves it when the XRD becomes
  `Established`, and the two negative cases above are its intended admissions: `hermes` with
  `publish` but no `tlsSecretName`, and `manifests` (or `helm`) with `publish`.
- **On the harness**: `hack/native-cluster.sh verify` applies each preset with
  `clusterRef.name: local` against the harness-only `local` ProviderConfig. `manifests` is proven
  to `Ready=True`. For `hermes` the Objects are applied onto the plane itself: the Deployment,
  Service, PVC and Ingress land in the target namespace and the Secret is copied by
  provider-kubernetes (the harness compares key names only); the plane has no nodes, so the
  Deployment never gets its `Available` condition and only readiness (Deployment Object
  `Ready=False`, XR `Ready=False`) is unproven there. The `helm` Release is rendered and its spec
  asserted; it is installed onto the plane only with `VERIFY_LIVE_HELM=1` (provider-helm then pulls
  the chart from the internet). Whether PSA on the plane admits the chart's pods under baseline is
  only exercised in that mode.
- **Live** (waits for a DOKS cluster from a real `DIGITALOCEAN_TOKEN`): the ProviderConfig key name,
  the Hermes image, command, port and data directory, whether the image runs under the container
  `securityContext` above (and whether `runAsNonRoot` and `readOnlyRootFilesystem` can be added),
  the Ingress with and without TLS, the endpoint answering with `API_SERVER_KEY`, and the deletion
  order. Nothing live has run yet. Publishing is not proven live either: it needs a real Railway
  service and environment (and an account token covering their project), so no `Variable` has been
  written to Railway from a `Workload` yet; the harness can only show the composition path (the
  composed Secret and `Variable` objects), not the write to Railway.
